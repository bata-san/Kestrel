const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const math = @import("core").math;
const gpu = @import("../gpu_types.zig");
const data = @import("data.zig");
const pipelines = @import("../shader_pipelines.zig");
const shadows = @import("shadows.zig");

const Table = enum { transmittance, scattering, sky_view, ibl_sky, sky_cube, environment, aerial, frame };

fn desc(comptime table: Table) rhi.BufferDesc {
    const spec = switch (table) {
        .transmittance => .{ 256 * 64 * 16, "Atmosphere transmittance LUT" },
        .scattering => .{ 32 * 32 * 16, "Atmosphere multiple scattering LUT" },
        .sky_view => .{ 192 * 108 * 16, "Sky-view LUT" },
        .ibl_sky => .{ 192 * 108 * 16, "Ground sky-view LUT" },
        .sky_cube => .{ 6 * 64 * 64 * 16, "Sky cubemap" },
        .environment => .{ (10 + 6 * (64 * 64 * 4 - 1) / 3) * 16, "Sky SH and GGX cubemap mips" },
        .aerial => .{ 32 * 24 * 24 * @sizeOf(gpu.AerialSample), "Aerial perspective froxels" },
        .frame => .{ @sizeOf(gpu.LightingFrame), "Scene lighting and camera" },
    };
    return .{
        .size = spec[0],
        .name = spec[1],
        .usage = .{ .storage = true, .transfer_dst = table == .frame },
        .device_address = true,
    };
}

pub fn sunDirection(view: data.View) math.Vec3 {
    const elevation = view.sun_elevation * std.math.rad_per_deg;
    const azimuth = view.sun_azimuth * std.math.rad_per_deg;
    return .{ .x = @cos(elevation) * @sin(azimuth), .y = @sin(elevation), .z = -@cos(elevation) * @cos(azimuth) };
}

pub const Resources = struct {
    transmittance: rg.Resource,
    scattering: rg.Resource,
    sky_view: rg.Resource,
    ibl_sky: rg.Resource,
    sky_cube: rg.Resource,
    environment: rg.Resource,
    aerial: rg.Resource,
    frame: rg.Resource,
};

const SkyKey = struct { sun: math.Vec3, altitude: f32 };
const AerialKey = struct { sun: math.Vec3, camera: data.Camera, aspect: f32 };

pub const ShadowCache = struct {
    valid: [shadows.count]bool = @splat(false),
    pending_render: [shadows.count]bool = @splat(true),
    cascades: [shadows.count]shadows.Cascade = undefined,
    sun: [3]f32 = .{ 0, -2, 0 },
    rr_frame: u32 = 0,
};

pub const ReflectionRefs = struct {
    voxel_mip0: rhi.Buffer = .none,
    voxel_mip1: rhi.Buffer = .none,
    reflection_info: rhi.Buffer = .none,
    shadow_cache: ?*ShadowCache = null,
    grid_origin: [3]f32 = .{ 0, 0, 0 },
    voxel_size: f32 = 0.25,
    prev_vp: gpu.Matrix = gpu.Matrix.from(math.Mat4.identity.m),
    has_prev_vp: bool = false,
};

pub const State = struct {
    buffers: [@typeInfo(Table).@"enum".field_names.len]rhi.Buffer = @splat(.none),
    transmittance_ready: bool = false,
    scattering_ready: bool = false,
    sky_key: ?SkyKey = null,
    ibl_key: ?math.Vec3 = null,
    cube_key: ?math.Vec3 = null,
    sh_key: ?math.Vec3 = null,
    prefilter_key: ?math.Vec3 = null,
    aerial_key: ?AerialKey = null,
    refs: ReflectionRefs = .{},

    pub fn init() !State {
        var state: State = .{};
        errdefer state.retire();
        inline for (comptime std.meta.tags(Table)) |table|
            state.buffers[@backingInt(table)] = try rhi.createBuffer(desc(table));
        return state;
    }

    pub fn retire(self: State) void {
        for (self.buffers) |buffer| if (buffer.bits != 0) {
            rhi.destroyBuffer(buffer) catch {};
        };
    }

    pub fn invalidate(self: *State) void {
        self.transmittance_ready = false;
        self.scattering_ready = false;
        self.sky_key = null;
        self.ibl_key = null;
        self.cube_key = null;
        self.sh_key = null;
        self.prefilter_key = null;
        self.aerial_key = null;
    }

    pub fn add(self: *State, builder: *rg.Builder, view: data.View, extent: rhi.Extent2D, mip_bias: f32, frame_index: u32, refs: ReflectionRefs, handles: pipelines.Handles) !Resources {
        // These buffers persist across submissions to the same graphics queue.
        const initial: rg.State = .{
            .scope = .{
                .stages = rhi.Stage.compute | rhi.Stage.fragment | rhi.Stage.vertex | rhi.Stage.copy,
                .access = rhi.Access.storage_read | rhi.Access.storage_write | rhi.Access.transfer_write,
            },
            .layout = .general,
            .reads = true,
            .writes = true,
        };
        var resources: Resources = undefined;
        inline for (comptime std.meta.tags(Table)) |table|
            @field(resources, @tagName(table)) = try builder.import(.{ .buffer = desc(table) }, .{ .buffer = self.buffers[@backingInt(table)] }, initial);

        self.refs = refs;
        const params: Params = .{ .state = self, .sun = sunDirection(view), .view = view, .extent = extent, .mip_bias = mip_bias, .frame_index = frame_index };
        try addUpdate(builder, "Transmittance LUT", .{ .transmittance = resources.transmittance.bind(.compute_storage_write) }, params, handles.get("transmittance"), .transmittance);
        try addUpdate(builder, "Multiple scattering LUT", .{
            .transmittance = resources.transmittance.bind(.compute_storage_read),
            .scattering = resources.scattering.bind(.compute_storage_write),
        }, params, handles.get("scattering"), .scattering);
        const lookup = .{
            .transmittance = resources.transmittance.bind(.compute_storage_read),
            .scattering = resources.scattering.bind(.compute_storage_read),
            .sky = resources.sky_view.bind(.compute_storage_write),
        };
        try addUpdate(builder, "Sky-view LUT", lookup, params, handles.get("sky_view"), .sky);
        var ground = lookup;
        ground.sky = resources.ibl_sky.bind(.compute_storage_write);
        try addUpdate(builder, "IBL sky-view LUT", ground, params, handles.get("sky_view"), .ibl_sky);
        try addUpdate(builder, "Sky cubemap", .{
            .transmittance = resources.transmittance.bind(.compute_storage_read),
            .sky = resources.ibl_sky.bind(.compute_storage_read),
            .cube = resources.sky_cube.bind(.compute_storage_write),
        }, params, handles.get("sky_cube"), .cube);
        try addUpdate(builder, "Sky SH projection", .{
            .transmittance = resources.transmittance.bind(.compute_storage_read),
            .cube = resources.sky_cube.bind(.compute_storage_read),
            .environment = resources.environment.bind(.compute_storage_write),
        }, params, handles.get("sky_sh"), .sh);
        try addUpdate(builder, "Sky GGX prefilter", .{
            .cube = resources.sky_cube.bind(.compute_storage_read),
            .environment = resources.environment.bind(.compute_storage_read_write),
        }, params, handles.get("sky_prefilter"), .prefilter);
        try builder.addPass("Lighting frame upload", FrameBindings{
            .frame = resources.frame.bind(.transfer_dst),
        }, params, recordFrame);
        try addUpdate(builder, "Aerial perspective", .{
            .transmittance = resources.transmittance.bind(.compute_storage_read),
            .scattering = resources.scattering.bind(.compute_storage_read),
            .frame = resources.frame.bind(.compute_storage_read),
            .aerial = resources.aerial.bind(.compute_storage_write),
        }, params, handles.get("aerial"), .aerial);
        return resources;
    }
};

const Params = struct {
    state: *State,
    sun: math.Vec3,
    view: data.View,
    extent: rhi.Extent2D,
    mip_bias: f32 = 0,
    frame_index: u32 = 0,

    fn aspect(self: Params) f32 {
        return @as(f32, @floatFromInt(self.extent.width)) / @as(f32, @floatFromInt(self.extent.height));
    }
};

const Update = struct { params: Params, pipeline: rhi.Pipeline };
const Stage = enum { transmittance, scattering, sky, ibl_sky, cube, sh, prefilter, aerial };

fn altitude(camera: data.Camera) f32 {
    return std.math.clamp(@round(camera.eye.y) * 0.001, 0.002, 99.9);
}

fn same(last: anytype, current: @typeInfo(@TypeOf(last)).optional.child) bool {
    return if (last) |value| std.meta.eql(value, current) else false;
}

fn addUpdate(builder: *rg.Builder, name: [:0]const u8, bindings: anytype, params: Params, pipeline: rhi.Pipeline, comptime stage: Stage) !void {
    const Bindings = @TypeOf(bindings);
    try builder.addPass(name, bindings, Update{ .params = params, .pipeline = pipeline }, struct {
        fn record(ctx: rg.Context(Bindings), update: Update) anyerror!void {
            const p = update.params;
            const state = p.state;
            const height = altitude(p.view.camera);
            const sky_key: SkyKey = .{ .sun = p.sun, .altitude = height };
            const aerial_key: AerialKey = .{ .sun = p.sun, .camera = p.view.camera, .aspect = p.aspect() };
            if (switch (stage) {
                .transmittance => state.transmittance_ready,
                .scattering => state.scattering_ready,
                .sky => same(state.sky_key, sky_key),
                .ibl_sky => same(state.ibl_key, p.sun),
                .cube => same(state.cube_key, p.sun),
                .sh => same(state.sh_key, p.sun),
                .prefilter => same(state.prefilter_key, p.sun),
                .aerial => same(state.aerial_key, aerial_key),
            }) return;
            var push: gpu.AtmospherePush = .{ .sun = data.xyz(p.sun), .altitude = if (stage == .ibl_sky) 0.002 else height };
            inline for (@typeInfo(Bindings).@"struct".field_names) |field|
                @field(push, field).value = try rhi.bufferDeviceAddress(ctx.buffer(comptime std.meta.stringToEnum(std.meta.FieldEnum(Bindings), field).?, 0));
            const groups = switch (stage) {
                .transmittance => .{ 32, 8, 1 },
                .scattering => .{ 4, 4, 1 },
                .sky, .ibl_sky => .{ 24, 27, 1 },
                .cube => .{ 8, 8, 6 },
                .sh => .{ 9, 1, 1 },
                .prefilter => .{ 8, 8, 42 },
                .aerial => .{ 4, 3, 24 },
            };
            try rhi.bindComputePipeline(ctx.cmd, update.pipeline);
            try rhi.pushConstants(ctx.cmd, update.pipeline, std.mem.asBytes(&push));
            try rhi.dispatch(ctx.cmd, groups[0], groups[1], groups[2]);
            // A recording error aborts the frame and the app; the next submission on
            // this queue can otherwise reuse the just-recorded contents.
            switch (stage) {
                .transmittance => state.transmittance_ready = true,
                .scattering => state.scattering_ready = true,
                .sky => state.sky_key = sky_key,
                .ibl_sky => state.ibl_key = p.sun,
                .cube => state.cube_key = p.sun,
                .sh => state.sh_key = p.sun,
                .prefilter => state.prefilter_key = p.sun,
                .aerial => state.aerial_key = aerial_key,
            }
        }
    }.record);
}

const FrameBindings = struct {
    frame: rg.Ref(.transfer_dst),
};

fn recordFrame(ctx: rg.Context(FrameBindings), p: Params) anyerror!void {
    const camera = p.view.camera;
    const unjittered_vp = camera.viewProjection(p.aspect());
    var split = shadows.cascades(camera, p.aspect(), p.sun, p.view.shadow_distance);
    if (p.state.refs.shadow_cache) |sc| {
        const sun_arr = data.xyz(p.sun);
        const sun_changed = @abs(sun_arr[0] - sc.sun[0]) > 1e-4 or
            @abs(sun_arr[1] - sc.sun[1]) > 1e-4 or
            @abs(sun_arr[2] - sc.sun[2]) > 1e-4;
        // Cascade 0 (near camera) updates every frame; far cascades 1..3 reuse cached shadow maps
        // when unchanged and update round-robin (1 per frame) during camera motion.
        sc.pending_render[0] = true;
        sc.cascades[0] = split[0];
        const rr_slot: usize = 1 + (sc.rr_frame % (shadows.count - 1));
        for (1..shadows.count) |c| {
            if (!sc.valid[c] or sun_changed) {
                sc.pending_render[c] = true;
                sc.cascades[c] = split[c];
            } else if (std.mem.eql(f32, &split[c].matrix.m, &sc.cascades[c].matrix.m)) {
                sc.pending_render[c] = false;
            } else if (c == rr_slot) {
                sc.pending_render[c] = true;
                sc.cascades[c] = split[c];
            } else {
                sc.pending_render[c] = false;
            }
        }
        sc.sun = sun_arr;
        sc.rr_frame +%= 1;
        split = sc.cascades;
    }
    const constants: gpu.LightingFrame = .{
        .environment = .{ .value = try rhi.bufferDeviceAddress(p.state.buffers[@backingInt(Table.environment)]) },
        .aerial = .{ .value = try rhi.bufferDeviceAddress(p.state.buffers[@backingInt(Table.aerial)]) },
        .voxel_mip0 = .{ .value = if (p.state.refs.voxel_mip0.bits != 0) try rhi.bufferDeviceAddress(p.state.refs.voxel_mip0) else 0 },
        .voxel_mip1 = .{ .value = if (p.state.refs.voxel_mip1.bits != 0) try rhi.bufferDeviceAddress(p.state.refs.voxel_mip1) else 0 },
        .reflection = .{ .value = if (p.state.refs.reflection_info.bits != 0) try rhi.bufferDeviceAddress(p.state.refs.reflection_info) else 0 },
        .vp = .from(unjittered_vp.m),
        .prev_vp = if (p.state.refs.has_prev_vp) p.state.refs.prev_vp else .from(unjittered_vp.m),
        .inverse_vp = .from((unjittered_vp.inverse() orelse return error.InvalidCameraProjection).m),
        .shadow0 = .from(split[0].matrix.m),
        .shadow1 = .from(split[1].matrix.m),
        .shadow2 = .from(split[2].matrix.m),
        .shadow3 = .from(split[3].matrix.m),
        .splits = .{ split[0].end, split[1].end, split[2].end, split[3].end },
        .texels = .{ split[0].texel, split[1].texel, split[2].texel, split[3].texel },
        .eye = data.xyz(camera.eye),
        .orthographic = @intFromBool(camera.xmag > 0),
        .view_direction = data.xyz(camera.direction),
        .near_plane = camera.near,
        .sun = data.xyz(p.sun),
        .shadow_size = shadows.size,
        .grid_origin = p.state.refs.grid_origin,
        .voxel_size = p.state.refs.voxel_size,
        .viewport = .{ .width = p.extent.width, .height = p.extent.height },
        .mip_bias = p.mip_bias,
        .frame_index = p.frame_index,
    };
    try rhi.updateBuffer(ctx.cmd, ctx.buffer(.frame, 0), 0, std.mem.asBytes(&constants));
}

const SkyBindings = struct {
    frame: rg.Ref(.graphics_storage_read),
    sky: rg.Ref(.graphics_storage_read),
    transmittance: rg.Ref(.graphics_storage_read),
    color: rg.Ref(.color_output),
    depth: rg.Ref(.depth_read),
};

pub fn addSky(builder: *rg.Builder, resources: Resources, hdr: rg.Resource, depth: rg.Resource, view: data.View, extent: rhi.Extent2D, pipeline: rhi.Pipeline) !void {
    try builder.addPass("Draw sky", SkyBindings{
        .frame = resources.frame.bind(.graphics_storage_read),
        .sky = resources.sky_view.bind(.graphics_storage_read),
        .transmittance = resources.transmittance.bind(.graphics_storage_read),
        .color = hdr.bind(.color_output),
        .depth = depth.bind(.depth_read),
    }, SkyDraw{ .view = view, .extent = extent, .pipeline = pipeline }, recordSky);
}

const SkyDraw = struct { view: data.View, extent: rhi.Extent2D, pipeline: rhi.Pipeline };

fn recordSky(ctx: rg.Context(SkyBindings), draw: SkyDraw) anyerror!void {
    const push: gpu.AtmospherePush = .{
        .frame = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.frame, 0)) },
        .transmittance = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.transmittance, 0)) },
        .sky = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.sky, 0)) },
        .sun = data.xyz(sunDirection(draw.view)),
        .altitude = altitude(draw.view.camera),
        .debug_view = @backingInt(draw.view.debug_view),
    };
    try rhi.beginRenderingWithDepth(ctx.cmd, draw.extent, .{ .view = ctx.image(.color, 0).view, .layout = .color_attachment }, .{ .view = ctx.image(.depth, 0).view, .load = true });
    try rhi.bindGraphicsPipeline(ctx.cmd, draw.pipeline);
    try rhi.setViewportAndScissor(ctx.cmd, draw.extent);
    try rhi.pushConstants(ctx.cmd, draw.pipeline, std.mem.asBytes(&push));
    try rhi.draw(ctx.cmd, 3);
    try rhi.endRendering(ctx.cmd);
}

const ProbeBindings = struct {
    lut: rg.Ref(.compute_storage_read),
    sky: rg.Ref(.compute_storage_read),
    readback: rg.Ref(.compute_storage_write),
};
const ReadBindings = struct { readback: rg.Ref(.host_read) };

pub fn verify(self: *const State, pipeline: rhi.Pipeline) !void {
    const sample_desc: rhi.BufferDesc = .{
        .size = @sizeOf([5][4]f32),
        .memory = .readback,
        .usage = .{ .storage = true },
        .device_address = true,
        .name = "Atmosphere LUT test readback",
    };
    const readback = try rhi.createBuffer(sample_desc);
    defer rhi.destroyBuffer(readback) catch {};
    var graph: rg.Graph = .{};
    const lut = try graph.builder.import(.{ .buffer = desc(.transmittance) }, .{ .buffer = self.buffers[@backingInt(Table.transmittance)] }, .after(.compute_storage_write));
    const sky = try graph.builder.import(.{ .buffer = desc(.sky_view) }, .{ .buffer = self.buffers[@backingInt(Table.sky_view)] }, .after(.compute_storage_write));
    const samples = try graph.builder.import(.{ .buffer = sample_desc }, .{ .buffer = readback }, .{});
    try graph.builder.addPass("Probe atmosphere LUT", ProbeBindings{
        .lut = lut.bind(.compute_storage_read),
        .sky = sky.bind(.compute_storage_read),
        .readback = samples.bind(.compute_storage_write),
    }, pipeline, recordProbe);
    try graph.builder.addPass("Read atmosphere LUT probe", ReadBindings{ .readback = samples.bind(.host_read) }, {}, readProbe);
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
    var colors: [5][4]f32 = undefined;
    try rhi.readBuffer(readback, std.mem.asBytes(&colors));
    for (colors[0][0..3], colors[1][0..3], colors[2][0..3]) |zenith, horizon, night|
        if (!(zenith > horizon and horizon >= 0 and zenith <= 1 and night < 0.01 and night >= 0))
            return error.InvalidAtmosphereTransmittance;
    const lux = colors[3][0] * 0.2126 + colors[3][1] * 0.7152 + colors[3][2] * 0.0722;
    if (!(lux > 85_000 and lux < 125_000)) return error.InvalidAtmosphereSunIlluminance;
    const sky_probe = colors[4];
    @import("core").log.write(.info, .app, .{
        .event = .sky_lut_slope,
        .relative_jump = sky_probe[0],
        .x = sky_probe[1],
        .y = sky_probe[2],
        .luminance = sky_probe[3],
    });
    if (!(sky_probe[0] < 0.005)) return error.SkyLutSlopeDiscontinuity;
    @import("core").log.write(.info, .app, .{ .event = .atmosphere_lut_test_passed, .zenith_lux = lux });
}

fn recordProbe(ctx: rg.Context(ProbeBindings), pipeline: rhi.Pipeline) anyerror!void {
    const push: gpu.AtmospherePush = .{
        .transmittance = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.lut, 0)) },
        .sky = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.sky, 0)) },
        .environment = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.readback, 0)) },
    };
    try rhi.bindComputePipeline(ctx.cmd, pipeline);
    try rhi.pushConstants(ctx.cmd, pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, 1, 1, 1);
}

fn readProbe(_: rg.Context(ReadBindings), _: void) anyerror!void {}

test "sun direction has unit length and crosses the horizon" {
    var view: data.View = .{ .camera = .{ .eye = .zero, .direction = .forward }, .sun_elevation = 0, .sun_azimuth = 55 };
    const horizon = sunDirection(view);
    try std.testing.expectEqual(@as(f32, 0), horizon.y);
    try std.testing.expectApproxEqAbs(@as(f32, 1), horizon.lengthSq(), 0.00001);
    view.sun_elevation = -5;
    try std.testing.expect(sunDirection(view).y < 0);
}
