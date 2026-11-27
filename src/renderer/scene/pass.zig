const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("../gpu_types.zig");
const data = @import("data.zig");
const pipelines = @import("../shader_pipelines.zig");
const Arena = @import("core").memory.Arena;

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
    textures: []Texture,
    scene: rhi.Buffer = .none,
    indices: rhi.Buffer = .none,
    dfg: rhi.Buffer = .none,
    scene_desc: rhi.BufferDesc = undefined,
    index_desc: rhi.BufferDesc = undefined,
    draws: []const data.Draw,
    transparent: []data.Transparent,
    view: data.View,
    line_count: u32,
    srgb_attachment: bool,

    pub fn init(persistent: *Arena, scratch: *Arena, source: data.Data, view: data.View, handles: pipelines.Handles, format: rhi.Format) !Pass {
        if (!try rhi.graphicsQueueSupportsCompute()) return error.GraphicsQueueDoesNotSupportCompute;
        const textures = try persistent.allocSlice(Texture, source.images.len);
        @memset(textures, .{});
        const draws = try persistent.allocSlice(data.Draw, source.draws.len);
        @memcpy(draws, source.draws);
        const transparent = try persistent.allocSlice(data.Transparent, source.transparent.len);
        @memcpy(transparent, source.transparent);
        var self: Pass = .{
            .pipelines = handles,
            .view = view,
            .textures = textures,
            .draws = draws,
            .transparent = transparent,
            .line_count = @intCast(source.lines.len),
            .srgb_attachment = format == .rgba8_srgb or format == .bgra8_srgb,
        };
        errdefer self.retire();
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
            const maps = .{ &surface.base_map, &surface.mr_map, &surface.normal_map, &surface.ao_map, &surface.emission_map };
            inline for (maps) |map| {
                if (map.image != 0xffffffff) map.image = try rhi.bindingIndex(textures[map.image].slot);
            }
        }
        const arrays = .{ source.positions, source.normals, source.tangents, source.uv0, source.uv1, source.colors, surfaces, source.placements, source.lights, source.lines };
        var offsets: [arrays.len]u64 = undefined;
        var bytes: u64 = @sizeOf(gpu.SceneStreams);
        inline for (arrays, &offsets) |items, *offset| {
            offset.* = std.mem.alignForward(u64, bytes, 16);
            bytes = offset.* + std.mem.sliceAsBytes(items).len;
        }
        self.scene_desc = .{
            .size = bytes,
            .usage = .{ .transfer_dst = true, .storage = true },
            .device_address = true,
            .name = "Scene streams",
        };
        self.index_desc = .{
            .size = @max(4, source.indices.len * @sizeOf(u32)),
            .usage = .{ .transfer_dst = true, .storage = true, .index = true },
            .name = "Scene indices",
        };
        self.scene = try rhi.createBuffer(self.scene_desc);
        self.indices = try rhi.createBuffer(self.index_desc);
        const base = try rhi.bufferDeviceAddress(self.scene);
        const header: gpu.SceneStreams = .{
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
            .light_count = @intCast(source.lights.len),
        };
        try uploadBuffer(self.scene, 0, std.mem.asBytes(&header));
        inline for (arrays, offsets) |items, offset| {
            try uploadBuffer(self.scene, offset, std.mem.sliceAsBytes(items));
        }
        try uploadBuffer(self.indices, 0, std.mem.sliceAsBytes(source.indices));
        self.dfg = try rhi.createBuffer(dfg_desc);
        try self.generateDfg();
        self.sortTransparent();
        return self;
    }

    pub fn retire(self: Pass) void {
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
    fn ColorBindings(comptime access: rg.Access) type {
        return struct {
            scene: rg.Ref(.graphics_storage_read),
            indices: rg.Ref(.vertex_index_storage_read),
            depth: rg.Ref(.depth_read),
            dfg: rg.Ref(.graphics_storage_read),
            color: rg.Ref(access),
        };
    }
    const LineBindings = struct {
        scene: rg.Ref(.graphics_storage_read),
        depth: rg.Ref(.depth_read),
        color: rg.Ref(.color_load),
    };
    const ToneBindings = struct { hdr: rg.Ref(.fragment_sampled), color: rg.Ref(.color_output) };
    const Frame = struct { pass: *const Pass, extent: rhi.Extent2D };

    pub fn add(self: *const Pass, builder: *rg.Builder, extent: rhi.Extent2D, output: rg.Resource, depth: rg.Resource) !void {
        const scene = try builder.import(.{ .buffer = self.scene_desc }, .{ .buffer = self.scene }, .after(.graphics_storage_read));
        const indices = try builder.import(.{ .buffer = self.index_desc }, .{ .buffer = self.indices }, .after(.vertex_index_storage_read));
        const dfg = try builder.import(.{ .buffer = dfg_desc }, .{ .buffer = self.dfg }, .after(.compute_storage_write));
        const hdr = try builder.create(.{ .image = .{
            .width = extent.width,
            .height = extent.height,
            .format = .rgba16_float,
            .usage = .{ .color_attachment = true, .sampled = true },
            .name = "PBR HDR scene color",
        } });
        const frame: Frame = .{ .pass = self, .extent = extent };
        try builder.addPass("Depth prepass", DepthBindings{
            .scene = scene.bind(.graphics_storage_read),
            .indices = indices.bind(.vertex_index_storage_read),
            .depth = depth.bind(.depth_output),
        }, frame, recordDepth);
        try builder.addPass("Forward opaque", ColorBindings(.color_output){
            .scene = scene.bind(.graphics_storage_read),
            .indices = indices.bind(.vertex_index_storage_read),
            .depth = depth.bind(.depth_read),
            .dfg = dfg.bind(.graphics_storage_read),
            .color = hdr.bind(.color_output),
        }, frame, recordColor(.color_output));
        try builder.addPass("Forward transparent", ColorBindings(.color_load){
            .scene = scene.bind(.graphics_storage_read),
            .indices = indices.bind(.vertex_index_storage_read),
            .depth = depth.bind(.depth_read),
            .dfg = dfg.bind(.graphics_storage_read),
            .color = hdr.bind(.color_load),
        }, frame, recordColor(.color_load));
        try builder.addPass("Debug lines", LineBindings{
            .scene = scene.bind(.graphics_storage_read),
            .depth = depth.bind(.depth_read),
            .color = hdr.bind(.color_load),
        }, frame, recordLines);
        try builder.addPass("Tone mapping", ToneBindings{
            .hdr = hdr.bind(.fragment_sampled),
            .color = output.bind(.color_output),
        }, frame, recordTone);
    }

    pub fn updateView(self: *Pass, view: data.View) void {
        self.view = view;
        self.sortTransparent();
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

    fn makePush(frame: Frame, scene: rhi.Buffer, dfg_address: u64) !gpu.ScenePush {
        const aspect = @as(f32, @floatFromInt(frame.extent.width)) / @as(f32, @floatFromInt(frame.extent.height));
        return .{
            .vp = .from(frame.pass.view.camera.viewProjection(aspect).m),
            .streams = .{ .value = try rhi.bufferDeviceAddress(scene) },
            .dfg = .{ .value = dfg_address },
            .eye = data.xyz(frame.pass.view.camera.eye),
            .orthographic = @intFromBool(frame.pass.view.camera.xmag > 0),
            .view_direction = data.xyz(frame.pass.view.camera.direction),
            .debug_view = @intFromEnum(frame.pass.view.debug_view),
        };
    }

    fn recordDepth(ctx: rg.Context(DepthBindings), frame: Frame) anyerror!void {
        try rhi.beginRenderingWithDepth(ctx.cmd, frame.extent, null, .{ .view = ctx.image(.depth, 0).view, .store = true });
        try drawGeometry(ctx.cmd, frame, ctx.buffer(.indices, 0), try makePush(frame, ctx.buffer(.scene, 0), 0), frame.pass.pipelines.get("pbr_depth"), false);
        try rhi.endRendering(ctx.cmd);
    }

    fn recordColor(comptime access: rg.Access) fn (rg.Context(ColorBindings(access)), Frame) anyerror!void {
        return struct {
            fn call(ctx: rg.Context(ColorBindings(access)), frame: Frame) anyerror!void {
                const blend = access == .color_load;
                if (blend and frame.pass.transparent.len == 0) return;
                try rhi.beginRenderingWithDepth(ctx.cmd, frame.extent, .{
                    .view = ctx.image(.color, 0).view,
                    .layout = .color_attachment,
                    .clear = if (frame.pass.view.debug_view == .shaded or frame.pass.view.debug_view == .lighting)
                        .{ 90.0 / @as(f32, gpu.hdr_unit), 140.0 / @as(f32, gpu.hdr_unit), 230.0 / @as(f32, gpu.hdr_unit), 1 }
                    else
                        .{ 0, 0, 0, 1 },
                    .load = blend,
                }, .{ .view = ctx.image(.depth, 0).view, .load = true });
                const address = try rhi.bufferDeviceAddress(ctx.buffer(.dfg, 0));
                try drawGeometry(ctx.cmd, frame, ctx.buffer(.indices, 0), try makePush(frame, ctx.buffer(.scene, 0), address), frame.pass.pipelines.get(if (blend) "pbr_blend" else "pbr_opaque"), blend);
                try rhi.endRendering(ctx.cmd);
            }
        }.call;
    }

    fn drawGeometry(cmd: rhi.CommandBuffer, frame: Frame, indices: rhi.Buffer, base: gpu.ScenePush, pipeline: rhi.Pipeline, blend: bool) !void {
        try rhi.bindGraphicsPipeline(cmd, pipeline);
        try rhi.setViewportAndScissor(cmd, frame.extent);
        try rhi.bindIndices32(cmd, indices);
        var push = base;
        var raster_state: ?u2 = null;
        if (blend) {
            for (frame.pass.transparent) |entry| try drawOne(cmd, pipeline, frame.pass.draws[entry.draw], &push, &raster_state);
        } else {
            for (frame.pass.draws) |entry| {
                if (entry.alpha != .blend) try drawOne(cmd, pipeline, entry, &push, &raster_state);
            }
        }
    }

    fn drawOne(cmd: rhi.CommandBuffer, pipeline: rhi.Pipeline, entry: data.Draw, push: *gpu.ScenePush, raster_state: *?u2) !void {
        const key = @as(u2, @intFromBool(entry.two_sided)) | (@as(u2, @intFromBool(entry.mirrored)) << 1);
        if (raster_state.* != key) {
            try rhi.setCullAndWinding(cmd, entry.two_sided, entry.mirrored);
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
        const push = try makePush(frame, ctx.buffer(.scene, 0), 0);
        try rhi.pushConstants(ctx.cmd, pipeline, std.mem.asBytes(&push));
        try rhi.draw(ctx.cmd, frame.pass.line_count);
        try rhi.endRendering(ctx.cmd);
    }

    fn recordTone(ctx: rg.Context(ToneBindings), frame: Frame) anyerror!void {
        const pipeline = frame.pass.pipelines.get("pbr_tone");
        const push: gpu.TonePush = .{
            .image = ctx.image(.hdr, 0).sampled.?,
            .ev100 = frame.pass.view.ev100,
            .aces = @intFromBool(frame.pass.view.tone_map == .aces),
            .srgb_attachment = @intFromBool(frame.pass.srgb_attachment),
            .debug_view = @intFromEnum(frame.pass.view.debug_view),
        };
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
