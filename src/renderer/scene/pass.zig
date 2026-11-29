const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("../gpu_types.zig");
const data = @import("data.zig");
const pipelines = @import("../shader_pipelines.zig");
const atmosphere = @import("atmosphere.zig");
const exposure = @import("exposure.zig");
const shadows = @import("shadows.zig");
const hiz = @import("hiz.zig");
const gtao = @import("gtao.zig");
const gi = @import("gi.zig");
const ssr = @import("ssr.zig");
const emissive = @import("emissive.zig");
const upscaler = @import("upscaler.zig");
const Post = @import("../graph10.zig").Post;
const core = @import("core");
const Arena = core.memory.Arena;

const dfg_size = 64;
const dfg_desc: rhi.BufferDesc = .{
    .size = dfg_size * dfg_size * @sizeOf([2]f32),
    .usage = .{ .storage = true },
    .device_address = true,
    .name = "GGX DFG",
};

const Texture = struct {
    image: rhi.Texture = .none,
    view: rhi.TextureView = .none,
    slot: rhi.BindingSlot = .none,

    fn retire(self: Texture) void {
        if (self.slot != .none) rhi.retireBinding(self.slot) catch {};
        if (self.view.bits != 0) rhi.destroyTextureView(self.view) catch {};
        if (self.image.bits != 0) rhi.destroyTexture(self.image) catch {};
    }
};

pub const Pass = struct {
    pipelines: pipelines.Handles,
    atmosphere_state: *atmosphere.State,
    gi_state: *gi.State,
    ssr_state: *ssr.State,
    upscaler_state: *upscaler.State,
    shadow_cache: *atmosphere.ShadowCache,
    shadow_maps: [shadows.count]Texture = @splat(.{}),
    adapted: rhi.Buffer = .none,
    textures: []Texture,
    scene: rhi.Buffer = .none,
    indices: rhi.Buffer = .none,
    rt_instances: rhi.Buffer = .none,
    rt_as: rhi.AccelerationStructure = .{},
    dfg: rhi.Buffer = .none,
    scene_desc: rhi.BufferDesc = undefined,
    index_desc: rhi.BufferDesc = undefined,
    rt_instances_desc: rhi.BufferDesc = undefined,
    draws: []const data.Draw,
    transparent: []data.Transparent,
    has_transmission: bool,
    placements_offset: u64 = 0,
    placement_count: u32 = 0,
    pending_placements: [64]PendingPlacement = undefined,
    pending_placement_count: u32 = 0,
    view: data.View,
    line_count: u32,
    srgb_attachment: bool,

    pub const PendingPlacement = struct {
        index: u32,
        placement: gpu.Placement,
    };

    pub fn init(persistent: *Arena, scratch: *Arena, source: data.Data, view: data.View, handles: pipelines.Handles, format: rhi.Format) !Pass {
        if (!try rhi.graphicsQueueSupportsCompute()) return error.GraphicsQueueDoesNotSupportCompute;
        const textures = try persistent.allocSlice(Texture, source.images.len);
        @memset(textures, .{});
        const draws = try persistent.allocSlice(data.Draw, source.draws.len);
        @memcpy(draws, source.draws);
        const transparent = try persistent.allocSlice(data.Transparent, source.transparent.len);
        @memcpy(transparent, source.transparent);
        const atmosphere_state = try persistent.create(atmosphere.State);
        atmosphere_state.* = try .init();
        const gi_state = try persistent.create(gi.State);
        gi_state.* = try gi.State.init(source.bounds);
        const ssr_state = try persistent.create(ssr.State);
        ssr_state.* = try ssr.State.init();
        const upscaler_state = try persistent.create(upscaler.State);
        upscaler_state.* = upscaler.State.init(view.upscaler);
        const shadow_cache = try persistent.create(atmosphere.ShadowCache);
        shadow_cache.* = .{};
        var self: Pass = .{
            .atmosphere_state = atmosphere_state,
            .gi_state = gi_state,
            .ssr_state = ssr_state,
            .upscaler_state = upscaler_state,
            .shadow_cache = shadow_cache,
            .pipelines = handles,
            .view = view,
            .textures = textures,
            .draws = draws,
            .transparent = transparent,
            .has_transmission = for (source.transparent) |entry| {
                const surface = source.surfaces[source.draws[entry.draw].material];
                if (surface.transmission > 0) break true;
            } else false,
            .line_count = @intCast(source.lines.len),
            .srgb_attachment = format == .rgba8_srgb or format == .bgra8_srgb,
        };
        errdefer self.retire();
        const shadow_names = [_][:0]const u8{ "Sun shadow 1", "Sun shadow 2", "Sun shadow 3", "Sun shadow 4" };
        for (&self.shadow_maps, shadow_names) |*map, name| {
            map.image = try rhi.createTexture(.{
                .width = shadows.size,
                .height = shadows.size,
                .format = .d32_float,
                .usage = .{ .depth_stencil_attachment = true, .sampled = true },
                .name = name.ptr,
            });
            map.view = try rhi.createTextureView(.{
                .texture = map.image,
                .range = .{ .aspect = .{ .depth = true } },
                .name = name.ptr,
            });
            map.slot = try rhi.registerTexture(map.view, .sampled_image);
        }
        var largest_mip: u64 = 0;
        for (source.images) |image| {
            for (image.mips) |mip| largest_mip = @max(largest_mip, mip.size);
        }
        try rhi.prepareUploadSized(largest_mip);
        for (textures, source.images) |*texture, image| {
            texture.image = try rhi.createTexture(.{
                .width = image.width,
                .height = image.height,
                .mip_count = @intCast(image.mips.len),
                .format = image.format,
                .usage = .{ .sampled = true, .transfer_dst = true },
                .name = "Scene texture",
            });
            texture.view = try rhi.createTextureView(.{
                .texture = texture.image,
                .range = .{ .mip_count = @intCast(image.mips.len) },
                .name = "Scene texture view",
            });
            try uploadTexture(texture.image, image, source.pixels, @max(rhi.upload_capacity, largest_mip));
            texture.slot = try rhi.registerTexture(texture.view, .sampled_image);
        }
        const surfaces = try scratch.allocSlice(gpu.Surface, source.surfaces.len);
        @memcpy(surfaces, source.surfaces);
        for (surfaces) |*surface| {
            const maps = .{ &surface.base_map, &surface.mr_map, &surface.normal_map, &surface.ao_map, &surface.emission_map, &surface.transmission_map, &surface.thickness_map };
            inline for (maps) |map| {
                if (map.image != 0xffffffff) map.image = try rhi.bindingIndex(textures[map.image].slot);
            }
        }
        const emissive_lights = try emissive.extractEmissiveLights(scratch, source);
        const emissive_grid = try emissive.buildEmissiveGrid(scratch, source.bounds, emissive_lights);
        const arrays = .{ source.positions, source.normals, source.tangents, source.uv0, source.uv1, source.colors, surfaces, source.placements, source.lights, source.lines, emissive_lights, emissive_grid.cells };
        var offsets: [arrays.len]u64 = undefined;
        var bytes: u64 = @sizeOf(gpu.SceneStreams);
        inline for (arrays, &offsets) |items, *offset| {
            offset.* = std.mem.alignForward(u64, bytes, 16);
            bytes = offset.* + std.mem.sliceAsBytes(items).len;
        }
        const rt_input = rhi.rtSupported();
        self.scene_desc = .{
            .size = bytes,
            .usage = .{ .transfer_dst = true, .storage = true },
            .device_address = true,
            .acceleration_structure_build_input = rt_input,
            .name = "Scene streams",
        };
        self.index_desc = .{
            .size = @max(4, source.indices.len * @sizeOf(u32)),
            .usage = .{ .transfer_dst = true, .storage = true, .index = true },
            .device_address = true,
            .acceleration_structure_build_input = rt_input,
            .name = "Scene indices",
        };
        self.placements_offset = offsets[7];
        self.placement_count = @intCast(source.placements.len);
        self.pending_placement_count = 0;
        self.scene = try rhi.createBuffer(self.scene_desc);
        self.indices = try rhi.createBuffer(self.index_desc);
        const base = try rhi.bufferDeviceAddress(self.scene);
        const indices_addr = try rhi.bufferDeviceAddress(self.indices);
        var header: gpu.SceneStreams = .{
            .positions = .{ .value = base + offsets[0] },
            .normals = .{ .value = base + offsets[1] },
            .tangents = .{ .value = base + offsets[2] },
            .uv0 = .{ .value = base + offsets[3] },
            .uv1 = .{ .value = base + offsets[4] },
            .colors = .{ .value = base + offsets[5] },
            .surfaces = .{ .value = base + offsets[6] },
            .placements = .{ .value = base + offsets[7] },
            .lights = .{ .value = base + offsets[8] },
            .lines = .{ .value = base + offsets[9] },
            .indices = .{ .value = indices_addr },
            .emissive_lights = .{ .value = if (emissive_lights.len != 0) base + offsets[10] else 0 },
            .emissive_grid = .{ .value = if (emissive_lights.len != 0) base + offsets[11] else 0 },
            .emissive_grid_min = emissive_grid.min,
            .emissive_grid_inv_size = emissive_grid.inv_size,
            .light_count = @intCast(source.lights.len),
            .emissive_count = @intCast(emissive_lights.len),
        };
        try uploadBuffer(self.scene, 0, std.mem.asBytes(&header));
        inline for (arrays, offsets) |items, offset| {
            try uploadBuffer(self.scene, offset, std.mem.sliceAsBytes(items));
        }
        try uploadBuffer(self.indices, 0, std.mem.sliceAsBytes(source.indices));

        // Build deduplicated BLAS/TLAS on RTX-capable devices and upload RtInstance lookup table.
        const rt_scene = try emissive.buildSceneRt(persistent, scratch, source, self.scene, offsets[0], self.indices);
        self.rt_as = rt_scene.as;
        const rt_inst_bytes: u64 = @max(@sizeOf(gpu.RtInstance), rt_scene.instances.len * @sizeOf(gpu.RtInstance));
        self.rt_instances_desc = .{
            .size = rt_inst_bytes,
            .usage = .{ .transfer_dst = true, .storage = true },
            .device_address = true,
            .name = "RT instance table",
        };
        self.rt_instances = try rhi.createBuffer(self.rt_instances_desc);
        if (rt_scene.instances.len != 0) {
            try uploadBuffer(self.rt_instances, 0, std.mem.sliceAsBytes(rt_scene.instances));
            header.rt_instances = .{ .value = try rhi.bufferDeviceAddress(self.rt_instances) };
            header.rt_instance_count = @intCast(rt_scene.instances.len);
            try uploadBuffer(self.scene, 0, std.mem.asBytes(&header));
        } else {
            const zero_inst: gpu.RtInstance = .{ .first_index = 0, .vertex_base = 0, .material_id = 0, .placement_id = 0 };
            try uploadBuffer(self.rt_instances, 0, std.mem.asBytes(&zero_inst));
        }
        self.adapted = try rhi.createBuffer(exposure.storage);
        try uploadBuffer(self.adapted, 0, std.mem.asBytes(&[2]f32{ 0, 0 }));
        self.dfg = try rhi.createBuffer(dfg_desc);
        try self.generateDfg();
        self.sortTransparent();
        return self;
    }

    pub fn retire(self: Pass) void {
        var rt_as = self.rt_as;
        rt_as.retire();
        self.upscaler_state.retire();
        self.ssr_state.retire();
        self.gi_state.retire();
        self.atmosphere_state.retire();
        for (self.shadow_maps) |map| map.retire();
        if (self.rt_instances.bits != 0) rhi.destroyBuffer(self.rt_instances) catch {};
        if (self.adapted.bits != 0) rhi.destroyBuffer(self.adapted) catch {};
        if (self.dfg.bits != 0) rhi.destroyBuffer(self.dfg) catch {};
        if (self.indices.bits != 0) rhi.destroyBuffer(self.indices) catch {};
        if (self.scene.bits != 0) rhi.destroyBuffer(self.scene) catch {};
        for (self.textures) |texture| texture.retire();
    }

    const DfgBindings = struct { destination: rg.Ref(.compute_storage_write) };

    fn generateDfg(self: *const Pass) !void {
        var graph: rg.Graph = .{};
        const destination = try graph.builder.import(.{ .buffer = dfg_desc }, .{ .buffer = self.dfg }, .{});
        try graph.builder.addPass("Generate GGX DFG", DfgBindings{ .destination = destination.bind(.compute_storage_write) }, self.pipelines.get("pbr_dfg"), recordDfg);
        try graph.builder.exportResource(destination);
        _ = try graph.compile();
        try graph.provision();
        try rhi.beginFrame();
        defer rhi.endFrame();
        const cmd = try rhi.beginCommands(.graphics, 0);
        try graph.execute(cmd);
        try rhi.endCommands(cmd);
        const value = try rhi.submit(.graphics, &.{cmd}, &.{});
        graph.submitted();
        try rhi.waitValue(.graphics, value);
    }

    fn recordDfg(ctx: rg.Context(DfgBindings), pipeline: rhi.Pipeline) anyerror!void {
        const push: gpu.DfgPush = .{ .destination = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.destination, 0)) } };
        try rhi.bindComputePipeline(ctx.cmd, pipeline);
        try rhi.pushConstants(ctx.cmd, pipeline, std.mem.asBytes(&push));
        try rhi.dispatch(ctx.cmd, dfg_size / 8, dfg_size / 8, 1);
    }

    const DepthBindings = struct {
        scene: rg.Ref(.graphics_storage_read),
        indices: rg.Ref(.vertex_index_storage_read),
        depth: rg.Ref(.depth_output),
    };
    const PrepassBindings = struct {
        scene: rg.Ref(.graphics_storage_read),
        indices: rg.Ref(.vertex_index_storage_read),
        normal: rg.Ref(.color_output),
        depth: rg.Ref(.depth_output),
    };
    const ColorBindings = struct {
        scene: rg.Ref(.graphics_storage_read),
        indices: rg.Ref(.vertex_index_storage_read),
        rt_instances: rg.Ref(.graphics_storage_read),
        depth: rg.Ref(.depth_read),
        dfg: rg.Ref(.graphics_storage_read),
        lighting: rg.Ref(.graphics_storage_read),
        environment: rg.Ref(.graphics_storage_read),
        aerial: rg.Ref(.graphics_storage_read),
        voxel_mip0: rg.Ref(.graphics_storage_read),
        voxel_mip1: rg.Ref(.graphics_storage_read),
        reflection_info: rg.Ref(.graphics_storage_read),
        shadow_maps: [shadows.count]rg.Ref(.fragment_sampled),
        gtao_or_backdrop: rg.Ref(.fragment_sampled),
        gi_map: rg.Ref(.fragment_sampled),
        ssr_map: rg.Ref(.fragment_sampled),
        ssr_color: rg.Ref(.fragment_sampled),
        ssr_depth: rg.Ref(.fragment_sampled),
        color: rg.Ref(.color_load),
    };
    const PlacementUploadBindings = struct {
        scene: rg.Ref(.transfer_dst),
    };
    const PlacementUploadArgs = struct {
        pass: *const Pass,
    };
    const LineBindings = struct {
        scene: rg.Ref(.graphics_storage_read),
        depth: rg.Ref(.depth_read),
        color: rg.Ref(.color_load),
    };
    const ToneBindings = struct {
        hdr: rg.Ref(.fragment_sampled),
        bloom: rg.Ref(.fragment_sampled),
        shadow_maps: [shadows.count]rg.Ref(.fragment_sampled),
        adapted: rg.Ref(.graphics_storage_read),
        histogram: rg.Ref(.graphics_storage_read),
        sky: rg.Ref(.graphics_storage_read),
        color: rg.Ref(.color_output),
    };
    const Frame = struct {
        pass: *const Pass,
        extent: rhi.Extent2D,
        jitter: [2]f32 = .{ 0, 0 },

        fn aspect(self: Frame) f32 {
            return @as(f32, @floatFromInt(self.extent.width)) / @as(f32, @floatFromInt(self.extent.height));
        }
    };
    const ShadowFrame = struct { frame: Frame, cascade: usize };
    const ColorFrame = struct { frame: Frame, blend: bool };

    pub fn useRayQuery(self: *const Pass) bool {
        return switch (self.view.rt_mode) {
            .gtx => false,
            .auto, .rtx => self.rt_as.valid(),
        };
    }

    pub fn renderExtent(self: *const Pass, display: rhi.Extent2D) rhi.Extent2D {
        return upscaler.renderExtent(display, self.view.upscaler, self.view.upscaler_quality);
    }

    pub fn add(self: *const Pass, builder: *rg.Builder, display_extent: rhi.Extent2D, output: rg.Resource, depth: rg.Resource) !void {
        const extent = self.renderExtent(display_extent);
        const temporal = upscaler.isTemporal(self.view.upscaler);
        const jitter = upscaler.jitterPixels(self.upscaler_state.frame_index, self.view.upscaler);
        const scene = try builder.import(.{ .buffer = self.scene_desc }, .{ .buffer = self.scene }, .after(.graphics_storage_read));
        if (self.pending_placement_count > 0) {
            try builder.addPass("ECS placement upload", PlacementUploadBindings{
                .scene = scene.bind(.transfer_dst),
            }, PlacementUploadArgs{ .pass = self }, recordPlacementUpload);
        }
        const indices = try builder.import(.{ .buffer = self.index_desc }, .{ .buffer = self.indices }, .after(.vertex_index_storage_read));
        const rt_instances = try builder.import(.{ .buffer = self.rt_instances_desc }, .{ .buffer = self.rt_instances }, .after(.graphics_storage_read));
        const dfg = try builder.import(.{ .buffer = dfg_desc }, .{ .buffer = self.dfg }, .after(.compute_storage_write));
        const hdr_hist = try builder.history(.{ .image = .{
            .width = extent.width,
            .height = extent.height,
            .format = .rgba16_float,
            .usage = .{ .color_attachment = true, .sampled = true },
            .name = "PBR HDR scene color",
        } });
        const hdr = hdr_hist.current;
        const frame: Frame = .{ .pass = self, .extent = extent, .jitter = jitter };
        const display_frame: Frame = .{ .pass = self, .extent = display_extent, .jitter = .{ 0, 0 } };
        const mip_bias: f32 = if (!temporal)
            0.0
        else if (extent.width == display_extent.width and extent.height == display_extent.height)
            -0.35
        else
            @log2(@as(f32, @floatFromInt(extent.width)) / @as(f32, @floatFromInt(display_extent.width))) - 0.35;
        const frame_index: u32 = if (temporal) self.upscaler_state.frame_index else 0;
        const refl_refs: atmosphere.ReflectionRefs = .{
            .voxel_mip0 = self.gi_state.voxel_mip0,
            .voxel_mip1 = self.gi_state.voxel_mip1,
            .reflection_info = self.ssr_state.info_buffer,
            .shadow_cache = self.shadow_cache,
            .grid_origin = self.gi_state.grid_origin,
            .voxel_size = self.gi_state.voxel_size,
            .prev_vp = self.ssr_state.prev_vp,
            .has_prev_vp = self.ssr_state.has_prev_vp,
        };
        const air = try self.atmosphere_state.add(builder, self.view, extent, mip_bias, frame_index, refl_refs, self.pipelines);
        const shadow_names = [_][:0]const u8{ "Sun shadow 1", "Sun shadow 2", "Sun shadow 3", "Sun shadow 4" };
        var shadow_resources: [shadows.count]rg.Resource = undefined;
        var shadow_maps: [shadows.count]rg.Ref(.fragment_sampled) = undefined;
        for (shadow_names, &shadow_resources, &shadow_maps, self.shadow_maps, 0..) |name, *res, *sampled, tex, cascade| {
            const desc: rg.Desc = .{ .image = .{
                .width = shadows.size,
                .height = shadows.size,
                .format = .d32_float,
                .usage = .{ .depth_stencil_attachment = true, .sampled = true },
                .name = name.ptr,
            } };
            const initial: rg.State = if (self.shadow_cache.valid[cascade]) .after(.fragment_sampled) else .{};
            const map = try builder.import(desc, .{ .image = .{
                .texture = tex.image,
                .view = tex.view,
                .sampled = try rhi.bindingIndex(tex.slot),
            } }, initial);
            try builder.addPass(name, DepthBindings{
                .scene = scene.bind(.graphics_storage_read),
                .indices = indices.bind(.vertex_index_storage_read),
                .depth = map.bind(.depth_output),
            }, ShadowFrame{ .frame = frame, .cascade = cascade }, recordShadow);
            res.* = map;
            sampled.* = map.bind(.fragment_sampled);
        }
        const normal_buf = try builder.create(.{ .image = .{
            .width = extent.width,
            .height = extent.height,
            .format = .rgba16_float,
            .usage = .{ .color_attachment = true, .sampled = true },
            .name = "Prepass smooth world normals",
        } });
        try builder.addPass("Depth prepass", PrepassBindings{
            .scene = scene.bind(.graphics_storage_read),
            .indices = indices.bind(.vertex_index_storage_read),
            .normal = normal_buf.bind(.color_output),
            .depth = depth.bind(.depth_output),
        }, frame, recordPrepass);
        const hiz_out = try hiz.add(builder, extent, depth, hdr_hist.previous, hdr_hist.valid, air.frame, self.pipelines);
        const gtao_tex = try gtao.add(builder, extent, hiz_out.levels, normal_buf, air.frame, self.view, self.pipelines);
        const sun_dir = atmosphere.sunDirection(self.view);
        const gi_out = try gi.add(self.gi_state, builder, extent, scene, indices, depth, normal_buf, air.frame, air.environment, self.draws, .{ sun_dir.x, sun_dir.y, sun_dir.z }, self.pipelines);
        const use_rt = self.useRayQuery();
        const ssr_out = try ssr.add(
            self.ssr_state,
            builder,
            extent,
            scene,
            indices,
            rt_instances,
            gi_out.mip0,
            gi_out.mip1,
            air.environment,
            shadow_resources,
            hiz_out,
            normal_buf,
            hdr_hist.valid,
            use_rt,
            air.frame,
            self.view.camera.viewProjection(frame.aspect()),
            self.pipelines,
        );
        try atmosphere.addSky(builder, air, hdr, depth, self.view, extent, self.pipelines.get("sky_draw"));
        var color: ColorBindings = .{
            .scene = scene.bind(.graphics_storage_read),
            .indices = indices.bind(.vertex_index_storage_read),
            .rt_instances = rt_instances.bind(.graphics_storage_read),
            .depth = depth.bind(.depth_read),
            .dfg = dfg.bind(.graphics_storage_read),
            .lighting = air.frame.bind(.graphics_storage_read),
            .environment = air.environment.bind(.graphics_storage_read),
            .aerial = air.aerial.bind(.graphics_storage_read),
            .voxel_mip0 = gi_out.mip0.bind(.graphics_storage_read),
            .voxel_mip1 = gi_out.mip1.bind(.graphics_storage_read),
            .reflection_info = ssr_out.info.bind(.graphics_storage_read),
            .shadow_maps = shadow_maps,
            .gtao_or_backdrop = gtao_tex.bind(.fragment_sampled),
            .gi_map = gi_out.texture.bind(.fragment_sampled),
            .ssr_map = ssr_out.ssr.bind(.fragment_sampled),
            .ssr_color = hdr_hist.previous.bind(.fragment_sampled),
            .ssr_depth = hiz_out.levels[0].bind(.fragment_sampled),
            .color = hdr.bind(.color_load),
        };
        try builder.addPass("Forward opaque", color, ColorFrame{ .frame = frame, .blend = false }, recordColor);
        if (self.transparent.len != 0) {
            // A separate HDR snapshot breaks the attachment feedback loop and
            // includes the scene behind clear, tinted and frosted materials.
            // Reserve no image or dispatch at all for coverage-only scenes.
            if (self.has_transmission) {
                const backdrop = try hiz.addBackdrop(builder, extent, hdr, self.pipelines.get("pbr_hdr_mip"));
                color.gtao_or_backdrop = backdrop.bind(.fragment_sampled);
            }
            try builder.addPass("Forward transparent", color, ColorFrame{ .frame = frame, .blend = true }, recordColor);
        }
        if (self.view.draw_lines and self.line_count != 0)
            try builder.addPass("Debug lines", LineBindings{
                .scene = scene.bind(.graphics_storage_read),
                .depth = depth.bind(.depth_read),
                .color = hdr.bind(.color_load),
            }, frame, recordLines);
        const display_hdr = if (temporal)
            try upscaler.add(
                self.upscaler_state,
                builder,
                extent,
                display_extent,
                hdr,
                depth,
                air.frame,
                self.view.camera.viewProjection(display_frame.aspect()),
                jitter,
                self.view,
                self.pipelines,
            )
        else
            hdr;
        const meter = try exposure.add(builder, display_hdr, self.adapted, display_extent, self.view, self.pipelines);
        const post: Post = .{ .compute_pipeline = self.pipelines.get("pbr_bloom"), .tone_pipeline = self.pipelines.get("pbr_tone") };
        const bloom = try post.addHdr(builder, display_extent, display_hdr, meter.adapted, self.view.ev100, self.view.exposure_compensation, self.view.exposure == .auto);
        try builder.addPass("Tone mapping", ToneBindings{
            .hdr = display_hdr.bind(.fragment_sampled),
            .bloom = bloom.bind(.fragment_sampled),
            .shadow_maps = shadow_maps,
            .adapted = meter.adapted.bind(.graphics_storage_read),
            .histogram = meter.histogram.bind(.graphics_storage_read),
            .sky = air.sky_view.bind(.graphics_storage_read),
            .color = output.bind(.color_output),
        }, display_frame, recordTone);
    }

    pub fn verifyAtmosphere(self: *const Pass) !void {
        try atmosphere.verify(self.atmosphere_state, self.pipelines.get("atmosphere_probe"));
    }

    pub fn updateView(self: *Pass, view: data.View) void {
        self.view = view;
        self.sortTransparent();
    }

    pub fn clearPendingPlacements(self: *Pass) void {
        self.pending_placement_count = 0;
    }

    pub fn updatePlacement(self: *Pass, index: u32, world: core.math.Mat4, normal: core.math.Mat4, flags: u32) void {
        if (index >= self.placement_count) return;
        const p: gpu.Placement = .{
            .world = .from(world.m),
            .normal = .from(normal.m),
            .flags = flags,
        };
        for (self.pending_placements[0..self.pending_placement_count]) |*slot| {
            if (slot.index == index) {
                slot.placement = p;
                return;
            }
        }
        if (self.pending_placement_count < self.pending_placements.len) {
            self.pending_placements[self.pending_placement_count] = .{ .index = index, .placement = p };
            self.pending_placement_count += 1;
        }
    }

    fn recordPlacementUpload(ctx: rg.Context(PlacementUploadBindings), args: PlacementUploadArgs) anyerror!void {
        const dst = ctx.buffer(.scene, 0);
        for (args.pass.pending_placements[0..args.pass.pending_placement_count]) |item| {
            const off = args.pass.placements_offset + @as(u64, item.index) * @sizeOf(gpu.Placement);
            try rhi.updateBuffer(ctx.cmd, dst, off, std.mem.asBytes(&item.placement));
        }
    }

    fn sortTransparent(self: *Pass) void {
        for (self.transparent) |*item| item.depth = item.center.sub(self.view.camera.eye).dot(self.view.camera.direction);
        std.mem.sortUnstable(data.Transparent, self.transparent, {}, farther);
    }

    fn farther(_: void, a: data.Transparent, b: data.Transparent) bool {
        if (a.depth == b.depth) {
            if (a.placement == b.placement) return a.draw < b.draw;
            return a.placement < b.placement;
        }
        return a.depth > b.depth;
    }

    fn makePush(frame: Frame, scene: rhi.Buffer) !gpu.ScenePush {
        const unjittered = frame.pass.view.camera.viewProjection(frame.aspect());
        const vp = upscaler.jitteredViewProjection(unjittered, frame.extent, frame.jitter);
        return .{
            .vp = .from(vp.m),
            .streams = .{ .value = try rhi.bufferDeviceAddress(scene) },
            .dfg = .{ .value = 0 },
            .frame = .{ .value = 0 },
            .debug_view = @backingInt(frame.pass.view.debug_view),
        };
    }

    fn recordPrepass(ctx: rg.Context(PrepassBindings), frame: Frame) anyerror!void {
        try rhi.beginRenderingWithDepth(ctx.cmd, frame.extent, .{
            .view = ctx.image(.normal, 0).view,
            .layout = .color_attachment,
            .clear = .{ 0, 0, 0, 0 },
        }, .{ .view = ctx.image(.depth, 0).view, .store = true });
        try drawGeometry(ctx.cmd, frame, ctx.buffer(.indices, 0), try makePush(frame, ctx.buffer(.scene, 0)), frame.pass.pipelines.get("pbr_prepass"), false, false);
        try rhi.endRendering(ctx.cmd);
    }

    fn recordShadow(ctx: rg.Context(DepthBindings), draw: ShadowFrame) anyerror!void {
        const sc = draw.frame.pass.shadow_cache;
        if (!sc.pending_render[draw.cascade]) return;
        const sun = atmosphere.sunDirection(draw.frame.pass.view);
        const extent: rhi.Extent2D = .{ .width = shadows.size, .height = shadows.size };
        try rhi.beginRenderingWithDepth(ctx.cmd, extent, null, .{ .view = ctx.image(.depth, 0).view, .store = true });
        if (sun.y > 0) {
            var push = try makePush(draw.frame, ctx.buffer(.scene, 0));
            push.vp = .from(sc.cascades[draw.cascade].matrix.m);
            // Cast shadows two-sided so single-sided architectural roofs and interior walls never leak sunlight.
            try drawGeometry(ctx.cmd, .{ .pass = draw.frame.pass, .extent = extent }, ctx.buffer(.indices, 0), push, draw.frame.pass.pipelines.get("pbr_depth"), false, true);
        }
        try rhi.endRendering(ctx.cmd);
        sc.valid[draw.cascade] = true;
    }

    fn recordColor(ctx: rg.Context(ColorBindings), draw: ColorFrame) anyerror!void {
        const frame = draw.frame;
        try rhi.beginRenderingWithDepth(ctx.cmd, frame.extent, .{
            .view = ctx.image(.color, 0).view,
            .layout = .color_attachment,
            .load = true,
        }, .{ .view = ctx.image(.depth, 0).view, .load = true });
        var push = try makePush(frame, ctx.buffer(.scene, 0));
        push.dfg.value = try rhi.bufferDeviceAddress(ctx.buffer(.dfg, 0));
        push.frame.value = try rhi.bufferDeviceAddress(ctx.buffer(.lighting, 0));
        for (&push.shadows, 0..) |*slot, i| slot.* = ctx.image(.shadow_maps, i).sampled.?;
        if (!draw.blend or frame.pass.has_transmission) {
            push.gtao_or_backdrop_image = ctx.image(.gtao_or_backdrop, 0).sampled.?;
        }
        push.gi_image = ctx.image(.gi_map, 0).sampled.?;
        const use_rt = frame.pass.useRayQuery();
        const pipeline = if (draw.blend)
            (if (use_rt) frame.pass.pipelines.get("pbr_blend_rt") else frame.pass.pipelines.get("pbr_blend"))
        else
            (if (use_rt) frame.pass.pipelines.get("pbr_opaque_rt") else frame.pass.pipelines.get("pbr_opaque"));
        try drawGeometry(ctx.cmd, frame, ctx.buffer(.indices, 0), push, pipeline, draw.blend, false);
        try rhi.endRendering(ctx.cmd);
    }

    fn drawGeometry(cmd: rhi.CommandBuffer, frame: Frame, indices: rhi.Buffer, base: gpu.ScenePush, pipeline: rhi.Pipeline, blend: bool, force_two_sided: bool) !void {
        try rhi.bindGraphicsPipeline(cmd, pipeline);
        try rhi.setViewportAndScissor(cmd, frame.extent);
        try rhi.bindIndices32(cmd, indices);
        var push = base;
        var raster_state: ?u2 = null;
        if (blend) {
            for (frame.pass.transparent) |entry| try drawOne(cmd, pipeline, frame.pass.draws[entry.draw], &push, &raster_state, force_two_sided);
        } else {
            for (frame.pass.draws) |entry| {
                if (entry.alpha != .blend) try drawOne(cmd, pipeline, entry, &push, &raster_state, force_two_sided);
            }
        }
    }

    fn drawOne(cmd: rhi.CommandBuffer, pipeline: rhi.Pipeline, entry: data.Draw, push: *gpu.ScenePush, raster_state: *?u2, force_two_sided: bool) !void {
        const two_sided = force_two_sided or entry.two_sided;
        const key = @as(u2, @intFromBool(two_sided)) | (@as(u2, @intFromBool(entry.mirrored)) << 1);
        if (raster_state.* != key) {
            try rhi.setCullAndWinding(cmd, two_sided, entry.mirrored);
            raster_state.* = key;
        }
        push.instance_id = entry.placement;
        push.material_id = entry.material;
        push.vertex_base = entry.base;
        try rhi.pushConstants(cmd, pipeline, std.mem.asBytes(push));
        try rhi.drawIndexedRange(cmd, entry.first, entry.count, 0);
    }

    fn recordLines(ctx: rg.Context(LineBindings), frame: Frame) anyerror!void {
        if (!frame.pass.view.draw_lines or frame.pass.line_count == 0) return;
        try rhi.beginRenderingWithDepth(ctx.cmd, frame.extent, .{
            .view = ctx.image(.color, 0).view,
            .layout = .color_attachment,
            .load = true,
        }, .{ .view = ctx.image(.depth, 0).view, .load = true });
        const pipeline = frame.pass.pipelines.get("pbr_lines");
        try rhi.bindGraphicsPipeline(ctx.cmd, pipeline);
        try rhi.setViewportAndScissor(ctx.cmd, frame.extent);
        const push = try makePush(frame, ctx.buffer(.scene, 0));
        try rhi.pushConstants(ctx.cmd, pipeline, std.mem.asBytes(&push));
        try rhi.draw(ctx.cmd, frame.pass.line_count);
        try rhi.endRendering(ctx.cmd);
    }

    fn recordTone(ctx: rg.Context(ToneBindings), frame: Frame) anyerror!void {
        const pipeline = frame.pass.pipelines.get("pbr_tone");
        var push: gpu.TonePush = .{
            .adapted = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.adapted, 0)) },
            .histogram = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.histogram, 0)) },
            .sky = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.sky, 0)) },
            .size = .{ .width = frame.extent.width, .height = frame.extent.height },
            .shadows = undefined,
            .bloom = ctx.image(.bloom, 0).sampled.?,
            .compensation = frame.pass.view.exposure_compensation,
            .automatic = @intFromBool(frame.pass.view.exposure == .auto),
            .image = ctx.image(.hdr, 0).sampled.?,
            .ev100 = frame.pass.view.ev100,
            .tone_map = @backingInt(frame.pass.view.tone_map),
            .srgb_attachment = @intFromBool(frame.pass.srgb_attachment),
            .debug_view = @backingInt(frame.pass.view.debug_view),
        };
        for (&push.shadows, 0..) |*slot, i| slot.* = ctx.image(.shadow_maps, i).sampled.?;
        try rhi.beginRendering(ctx.cmd, frame.extent, .{ .view = ctx.image(.color, 0).view, .layout = .color_attachment });
        try rhi.bindGraphicsPipeline(ctx.cmd, pipeline);
        try rhi.setViewportAndScissor(ctx.cmd, frame.extent);
        try rhi.pushConstants(ctx.cmd, pipeline, std.mem.asBytes(&push));
        try rhi.draw(ctx.cmd, 3);
        try rhi.endRendering(ctx.cmd);
    }
};

fn uploadBuffer(buffer: rhi.Buffer, offset: u64, bytes: []const u8) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const finish = @min(bytes.len, pos + rhi.upload_capacity);
        try rhi.beginFrame();
        defer rhi.endFrame();
        var batch = try rhi.UploadBatch.start();
        errdefer batch.cancel();
        try batch.bufferRange(buffer, offset + pos, bytes[pos..finish]);
        _ = try batch.finish();
        pos = finish;
    }
}

fn uploadTexture(texture: rhi.Texture, image: data.Image, pixels: []const u8, capacity: u64) !void {
    var first: usize = 0;
    while (first < image.mips.len) {
        const offset = image.mips[first].offset;
        var size: u64 = 0;
        var end = first;
        while (end < image.mips.len) : (end += 1) {
            const mip = image.mips[end];
            const shift: u5 = @intCast(end);
            if (mip.width != @max(1, image.width >> shift) or mip.height != @max(1, image.height >> shift) or
                mip.size != try rhi.mipByteSize(image.format, mip.width, mip.height, 1, 1)) return error.InvalidSceneMip;
            if (mip.offset != offset + size or size + mip.size > capacity) break;
            size += mip.size;
        }
        if (end == first or offset > pixels.len or size > pixels.len - offset) return error.InvalidSceneMip;
        try rhi.beginFrame();
        defer rhi.endFrame();
        var batch = try rhi.UploadBatch.start();
        errdefer batch.cancel();
        try batch.textureMips(texture, @intCast(first), @intCast(end - first), pixels[offset..][0..size], .shader_read);
        _ = try batch.finish();
        first = end;
    }
}
