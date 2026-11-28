const std = @import("std");
const core = @import("core");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("../gpu_types.zig");
const data = @import("data.zig");
const pipelines = @import("../shader_pipelines.zig");

pub const grid_x: u32 = 128;
pub const grid_y: u32 = 64;
pub const grid_z: u32 = 128;
pub const total_voxels: u64 = @as(u64, grid_x) * grid_y * grid_z;
pub const mip1_x: u32 = 64;
pub const mip1_y: u32 = 32;
pub const mip1_z: u32 = 64;
pub const total_mip1: u64 = @as(u64, mip1_x) * mip1_y * mip1_z;

const accum_desc: rhi.BufferDesc = .{
    .size = total_voxels * 4 * @sizeOf(u32),
    .usage = .{ .storage = true },
    .device_address = true,
    .name = "GI voxel albedo accum",
};

const emissive_accum_desc: rhi.BufferDesc = .{
    .size = total_voxels * 4 * @sizeOf(u32),
    .usage = .{ .storage = true },
    .device_address = true,
    .name = "GI voxel emissive accum",
};

// The logical grid dimensions stay the same. giRelight and giBuildMip each
// write a zero float4 after the last real cell. The cone tracer uses that
// address for out-of-grid filter taps instead of branching per buffer load.
// Keep both allocation sizes, GPU writers and sampling indices in sync.
const mip0_desc: rhi.BufferDesc = .{
    .size = (total_voxels + 1) * @sizeOf([4]f32),
    .usage = .{ .storage = true },
    .device_address = true,
    .name = "GI voxel radiance mip0",
};

const mip1_desc: rhi.BufferDesc = .{
    .size = (total_mip1 + 1) * @sizeOf([4]f32),
    .usage = .{ .storage = true },
    .device_address = true,
    .name = "GI voxel radiance mip1",
};

pub const State = struct {
    // Geometry, radiance and screen-space GI have different lifetimes:
    // these three buffers persist with the scene. The half/full screen
    // textures below are graph transients and follow the render extent.
    // Moving the camera should retrace screen GI without voxelizing again.
    albedo_accum: rhi.Buffer = .none,
    emissive_accum: rhi.Buffer = .none,
    voxel_mip0: rhi.Buffer = .none,
    voxel_mip1: rhi.Buffer = .none,
    grid_origin: [3]f32 = .{ -16, -2, -16 },
    voxel_size: f32 = 0.25,
    voxelized: bool = false,
    lit_sun: [3]f32 = .{ 0, -2, 0 },

    pub fn init(bounds: core.math.Aabb) !State {
        var self: State = .{};
        errdefer self.retire();
        self.albedo_accum = try rhi.createBuffer(accum_desc);
        self.emissive_accum = try rhi.createBuffer(emissive_accum_desc);
        self.voxel_mip0 = try rhi.createBuffer(mip0_desc);
        self.voxel_mip1 = try rhi.createBuffer(mip1_desc);

        // Fit cubic 128x64x128 voxel grid around scene bounds with a small safety margin.
        const min_p = bounds.min;
        const max_p = bounds.max;
        const span_x = @max(max_p.x - min_p.x, 2.0) + 2.0;
        const span_y = @max(max_p.y - min_p.y, 2.0) + 2.0;
        const span_z = @max(max_p.z - min_p.z, 2.0) + 2.0;
        const vs = @max(span_x / @as(f32, @floatFromInt(grid_x)), @max(span_y / @as(f32, @floatFromInt(grid_y)), span_z / @as(f32, @floatFromInt(grid_z))));
        self.voxel_size = std.math.clamp(vs, 0.05, 0.5);
        const cx = 0.5 * (min_p.x + max_p.x);
        const cy = 0.5 * (min_p.y + max_p.y);
        const cz = 0.5 * (min_p.z + max_p.z);
        self.grid_origin = .{
            cx - 0.5 * @as(f32, @floatFromInt(grid_x)) * self.voxel_size,
            cy - 0.5 * @as(f32, @floatFromInt(grid_y)) * self.voxel_size,
            cz - 0.5 * @as(f32, @floatFromInt(grid_z)) * self.voxel_size,
        };
        return self;
    }

    pub fn retire(self: State) void {
        if (self.voxel_mip1.bits != 0) rhi.destroyBuffer(self.voxel_mip1) catch {};
        if (self.voxel_mip0.bits != 0) rhi.destroyBuffer(self.voxel_mip0) catch {};
        if (self.emissive_accum.bits != 0) rhi.destroyBuffer(self.emissive_accum) catch {};
        if (self.albedo_accum.bits != 0) rhi.destroyBuffer(self.albedo_accum) catch {};
    }
};

const ClearBindings = struct {
    accum: rg.Ref(.compute_storage_write),
    emissive: rg.Ref(.compute_storage_write),
    mip0: rg.Ref(.compute_storage_write),
};

const VoxelizeBindings = struct {
    scene: rg.Ref(.compute_storage_read),
    indices: rg.Ref(.compute_storage_read),
    accum: rg.Ref(.compute_storage_read_write),
    emissive: rg.Ref(.compute_storage_read_write),
};

const RelightBindings = struct {
    lighting: rg.Ref(.compute_storage_read),
    environment: rg.Ref(.compute_storage_read),
    accum: rg.Ref(.compute_storage_read),
    emissive: rg.Ref(.compute_storage_read),
    mip0: rg.Ref(.compute_storage_write),
};

const MipBindings = struct {
    mip0: rg.Ref(.compute_storage_read),
    mip1: rg.Ref(.compute_storage_write),
};

const TraceBindings = struct {
    depth: rg.Ref(.compute_sampled),
    normal: rg.Ref(.compute_sampled),
    lighting: rg.Ref(.compute_storage_read),
    environment: rg.Ref(.compute_storage_read),
    mip0: rg.Ref(.compute_storage_read),
    mip1: rg.Ref(.compute_storage_read),
    output: rg.Ref(.compute_storage_write),
};

const UpsampleBindings = struct {
    depth: rg.Ref(.compute_sampled),
    normal: rg.Ref(.compute_sampled),
    source: rg.Ref(.compute_sampled),
    lighting: rg.Ref(.compute_storage_read),
    output: rg.Ref(.compute_storage_write),
};

const BuildArgs = struct {
    state: *State,
    draws: []const data.Draw,
    sun: [3]f32,
    pipeline: rhi.Pipeline,
};

const TraceArgs = struct {
    state: *const State,
    pipeline: rhi.Pipeline,
    full: rhi.Extent2D,
    half: rhi.Extent2D,
};

fn sunChanged(state: *const State, sun: [3]f32) bool {
    // The cached radiance is keyed on sun direction. If another lighting
    // input becomes dynamic independently of direction, include it in the
    // invalidation key here. Leaving radiance stale changes both the local
    // bounce and the sky/voxel blend seen by the forward shade.
    return @abs(sun[0] - state.lit_sun[0]) > 1e-4 or
        @abs(sun[1] - state.lit_sun[1]) > 1e-4 or
        @abs(sun[2] - state.lit_sun[2]) > 1e-4;
}

pub const Output = struct {
    texture: rg.Resource,
    mip0: rg.Resource,
    mip1: rg.Resource,
};

pub fn add(
    state: *State,
    builder: *rg.Builder,
    extent: rhi.Extent2D,
    scene: rg.Resource,
    indices: rg.Resource,
    depth: rg.Resource,
    normal: rg.Resource,
    lighting: rg.Resource,
    environment: rg.Resource,
    draws: []const data.Draw,
    sun: [3]f32,
    handles: pipelines.Handles,
) !Output {
    const accum = try builder.import(.{ .buffer = accum_desc }, .{ .buffer = state.albedo_accum }, .after(.compute_storage_read_write));
    const emissive = try builder.import(.{ .buffer = emissive_accum_desc }, .{ .buffer = state.emissive_accum }, .after(.compute_storage_read_write));
    const mip0 = try builder.import(.{ .buffer = mip0_desc }, .{ .buffer = state.voxel_mip0 }, .after(.compute_storage_write));
    const mip1 = try builder.import(.{ .buffer = mip1_desc }, .{ .buffer = state.voxel_mip1 }, .after(.compute_storage_write));

    // Keep the same pass topology across frames so Graph.prepare can reuse
    // the compiled schedule. Records may skip dispatches when their inputs
    // have not changed. The state flags are published by recordMip, after
    // it records the final build command, never during dry-run prepare.
    // Imported radiance buffers persist while these dispatches are skipped.
    try builder.addPass("GI clear", ClearBindings{
        .accum = accum.bind(.compute_storage_write),
        .emissive = emissive.bind(.compute_storage_write),
        .mip0 = mip0.bind(.compute_storage_write),
    }, BuildArgs{
        .state = state,
        .draws = draws,
        .sun = sun,
        .pipeline = handles.get("pbr_gi_clear"),
    }, recordClear);

    try builder.addPass("GI voxelize", VoxelizeBindings{
        .scene = scene.bind(.compute_storage_read),
        .indices = indices.bind(.compute_storage_read),
        .accum = accum.bind(.compute_storage_read_write),
        .emissive = emissive.bind(.compute_storage_read_write),
    }, BuildArgs{
        .state = state,
        .draws = draws,
        .sun = sun,
        .pipeline = handles.get("pbr_gi_voxelize"),
    }, recordVoxelize);

    try builder.addPass("GI relight", RelightBindings{
        .lighting = lighting.bind(.compute_storage_read),
        .environment = environment.bind(.compute_storage_read),
        .accum = accum.bind(.compute_storage_read),
        .emissive = emissive.bind(.compute_storage_read),
        .mip0 = mip0.bind(.compute_storage_write),
    }, BuildArgs{
        .state = state,
        .draws = draws,
        .sun = sun,
        .pipeline = handles.get("pbr_gi_relight"),
    }, recordRelight);

    try builder.addPass("GI mip", MipBindings{
        .mip0 = mip0.bind(.compute_storage_read),
        .mip1 = mip1.bind(.compute_storage_write),
    }, BuildArgs{
        .state = state,
        .draws = draws,
        .sun = sun,
        .pipeline = handles.get("pbr_gi_mip"),
    }, recordMip);

    const half: rhi.Extent2D = .{
        .width = @max(1, (extent.width + 1) / 2),
        .height = @max(1, (extent.height + 1) / 2),
    };
    const gi_raw = try builder.create(.{ .image = .{
        .width = half.width,
        .height = half.height,
        .format = .rgba16_float,
        .usage = .{ .storage = true, .sampled = true },
        .name = "GI raw half-res",
    } });
    const gi_full = try builder.create(.{ .image = .{
        .width = extent.width,
        .height = extent.height,
        .format = .rgba16_float,
        .usage = .{ .storage = true, .sampled = true },
        .name = "GI upsampled",
    } });

    // GI reconstructs its normals from depth. The opaque pass consumes
    // both GI and GTAO, but the GI tracer never reads the GTAO texture.
    // Declaring GTAO here would unnecessarily serialize those passes.
    try builder.addPass("GI trace (half-res)", TraceBindings{
        .depth = depth.bind(.compute_sampled),
        .normal = normal.bind(.compute_sampled),
        .lighting = lighting.bind(.compute_storage_read),
        .environment = environment.bind(.compute_storage_read),
        .mip0 = mip0.bind(.compute_storage_read),
        .mip1 = mip1.bind(.compute_storage_read),
        .output = gi_raw.bind(.compute_storage_write),
    }, TraceArgs{
        .state = state,
        .pipeline = handles.get("pbr_gi_trace"),
        .full = extent,
        .half = half,
    }, recordTrace);

    try builder.addPass("GI bilateral upsample", UpsampleBindings{
        .depth = depth.bind(.compute_sampled),
        .normal = normal.bind(.compute_sampled),
        .source = gi_raw.bind(.compute_sampled),
        .lighting = lighting.bind(.compute_storage_read),
        .output = gi_full.bind(.compute_storage_write),
    }, TraceArgs{
        .state = state,
        .pipeline = handles.get("pbr_gi_upsample"),
        .full = extent,
        .half = half,
    }, recordUpsample);

    return .{ .texture = gi_full, .mip0 = mip0, .mip1 = mip1 };
}

fn basePush(state: *const State) gpu.GiPush {
    return .{
        .streams = .{ .value = 0 },
        .indices = .{ .value = 0 },
        .frame = .{ .value = 0 },
        .albedo_accum = .{ .value = 0 },
        .emissive_accum = .{ .value = 0 },
        .voxel_mip0 = .{ .value = 0 },
        .voxel_mip1 = .{ .value = 0 },
        .grid_origin = state.grid_origin,
        .voxel_size = state.voxel_size,
        .full_size = .{ .width = 1, .height = 1 },
        .half_size = .{ .width = 1, .height = 1 },
    };
}

fn recordClear(ctx: rg.Context(ClearBindings), args: BuildArgs) anyerror!void {
    if (args.state.voxelized) return;
    var push = basePush(args.state);
    push.albedo_accum.value = try rhi.bufferDeviceAddress(ctx.buffer(.accum, 0));
    push.emissive_accum.value = try rhi.bufferDeviceAddress(ctx.buffer(.emissive, 0));
    push.voxel_mip0.value = try rhi.bufferDeviceAddress(ctx.buffer(.mip0, 0));
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, @intCast((total_voxels + 255) / 256), 1, 1);
}

fn recordVoxelize(ctx: rg.Context(VoxelizeBindings), args: BuildArgs) anyerror!void {
    if (args.state.voxelized) return;
    var push = basePush(args.state);
    push.streams.value = try rhi.bufferDeviceAddress(ctx.buffer(.scene, 0));
    push.indices.value = try rhi.bufferDeviceAddress(ctx.buffer(.indices, 0));
    push.albedo_accum.value = try rhi.bufferDeviceAddress(ctx.buffer(.accum, 0));
    push.emissive_accum.value = try rhi.bufferDeviceAddress(ctx.buffer(.emissive, 0));
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    for (args.draws) |entry| {
        if (entry.count < 3) continue;
        const tris = entry.count / 3;
        push.first_index = entry.first;
        push.tri_count = tris;
        push.vertex_base = entry.base;
        push.instance_id = entry.placement;
        push.material_id = entry.material;
        try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
        try rhi.dispatch(ctx.cmd, (tris + 63) / 64, 1, 1);
    }
}

fn recordRelight(ctx: rg.Context(RelightBindings), args: BuildArgs) anyerror!void {
    if (args.state.voxelized and !sunChanged(args.state, args.sun)) return;
    var push = basePush(args.state);
    push.frame.value = try rhi.bufferDeviceAddress(ctx.buffer(.lighting, 0));
    push.albedo_accum.value = try rhi.bufferDeviceAddress(ctx.buffer(.accum, 0));
    push.emissive_accum.value = try rhi.bufferDeviceAddress(ctx.buffer(.emissive, 0));
    push.voxel_mip0.value = try rhi.bufferDeviceAddress(ctx.buffer(.mip0, 0));
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, grid_x / 4, grid_y / 4, grid_z / 4);
}

fn recordMip(ctx: rg.Context(MipBindings), args: BuildArgs) anyerror!void {
    if (args.state.voxelized and !sunChanged(args.state, args.sun)) return;
    var push = basePush(args.state);
    push.voxel_mip0.value = try rhi.bufferDeviceAddress(ctx.buffer(.mip0, 0));
    push.voxel_mip1.value = try rhi.bufferDeviceAddress(ctx.buffer(.mip1, 0));
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, mip1_x / 4, mip1_y / 4, mip1_z / 4);
    // These are recording-time flags, so a steady-state frame can skip
    // relight and mip while still declaring their resource accesses.
    args.state.voxelized = true;
    args.state.lit_sun = args.sun;
}

fn recordTrace(ctx: rg.Context(TraceBindings), args: TraceArgs) anyerror!void {
    // Use the completed radiance rather than adding a second copy for each
    // frame in flight. The graph has both physical buffer reads declared,
    // including the zero tap stored at the end of each buffer.
    var push = basePush(args.state);
    push.frame.value = try rhi.bufferDeviceAddress(ctx.buffer(.lighting, 0));
    push.voxel_mip0.value = try rhi.bufferDeviceAddress(ctx.buffer(.mip0, 0));
    push.voxel_mip1.value = try rhi.bufferDeviceAddress(ctx.buffer(.mip1, 0));
    push.depth_image = ctx.image(.depth, 0).sampled.?;
    push.normal_image = ctx.image(.normal, 0).sampled.?;
    push.destination_image = ctx.image(.output, 0).storage.?;
    push.full_size = .{ .width = args.full.width, .height = args.full.height };
    push.half_size = .{ .width = args.half.width, .height = args.half.height };
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    // Match giTrace's 8x8 workgroup. Ceil division keeps odd-sized
    // viewports covered. The shader checks the half-resolution bounds.
    try rhi.dispatch(ctx.cmd, (args.half.width + 7) / 8, (args.half.height + 7) / 8, 1);
}

fn recordUpsample(ctx: rg.Context(UpsampleBindings), args: TraceArgs) anyerror!void {
    var push = basePush(args.state);
    push.frame.value = try rhi.bufferDeviceAddress(ctx.buffer(.lighting, 0));
    push.depth_image = ctx.image(.depth, 0).sampled.?;
    push.normal_image = ctx.image(.normal, 0).sampled.?;
    push.source_image = ctx.image(.source, 0).sampled.?;
    push.destination_image = ctx.image(.output, 0).storage.?;
    push.full_size = .{ .width = args.full.width, .height = args.full.height };
    push.half_size = .{ .width = args.half.width, .height = args.half.height };
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (args.full.width + 7) / 8, (args.full.height + 7) / 8, 1);
}
