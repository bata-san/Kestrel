const std = @import("std");
const core = @import("core");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("../gpu_types.zig");
const hiz = @import("hiz.zig");
const pipelines = @import("../shader_pipelines.zig");

pub const reflection_info_desc: rhi.BufferDesc = .{
    .size = @sizeOf(gpu.ReflectionInfo),
    .usage = .{ .storage = true, .transfer_dst = true },
    .device_address = true,
    .name = "Reflection bindless slots",
};

pub const State = struct {
    info_buffer: rhi.Buffer = .none,
    prev_vp: gpu.Matrix = gpu.Matrix.from(core.math.Mat4.identity.m),
    has_prev_vp: bool = false,

    pub fn init() !State {
        return .{
            .info_buffer = try rhi.createBuffer(reflection_info_desc),
        };
    }

    pub fn retire(self: State) void {
        if (self.info_buffer.bits != 0) rhi.destroyBuffer(self.info_buffer) catch {};
    }
};

pub const Output = struct {
    ssr: rg.Resource,
    info: rg.Resource,
};

const SsrBindings = struct {
    scene: rg.Ref(.compute_storage_read),
    indices: rg.Ref(.compute_storage_read),
    rt_instances: rg.Ref(.compute_storage_read),
    voxel_mip0: rg.Ref(.compute_storage_read),
    voxel_mip1: rg.Ref(.compute_storage_read),
    environment: rg.Ref(.compute_storage_read),
    shadows: [4]rg.Ref(.compute_sampled),
    hiz: [hiz.hiz_levels]rg.Ref(.compute_sampled),
    hdr_mips: [hiz.hdr_mip_levels + 1]rg.Ref(.compute_sampled),
    normal: rg.Ref(.compute_sampled),
    lighting: rg.Ref(.compute_storage_read),
    ssr_out: rg.Ref(.compute_storage_write),
};

const InfoBindings = struct {
    ssr: rg.Ref(.fragment_sampled),
    prev_hdr: rg.Ref(.fragment_sampled),
    linear_depth: rg.Ref(.fragment_sampled),
    info: rg.Ref(.transfer_dst),
};

const SsrArgs = struct {
    state: *State,
    pipeline: rhi.Pipeline,
    extent: rhi.Extent2D,
    unjittered_vp: gpu.Matrix,
    history_valid: bool,
    use_ray_query: bool,
};

const InfoArgs = struct {
    history_valid: bool,
    use_ray_query: bool,
};

pub fn add(
    state: *State,
    builder: *rg.Builder,
    extent: rhi.Extent2D,
    scene: rg.Resource,
    indices: rg.Resource,
    rt_instances: rg.Resource,
    voxel_mip0: rg.Resource,
    voxel_mip1: rg.Resource,
    environment: rg.Resource,
    shadow_maps: [4]rg.Resource,
    hiz_out: hiz.Output,
    normal: rg.Resource,
    history_valid: bool,
    use_ray_query: bool,
    lighting: rg.Resource,
    unjittered_vp: core.math.Mat4,
    handles: pipelines.Handles,
) !Output {
    const ssr_out = try builder.create(.{ .image = .{
        .width = extent.width,
        .height = extent.height,
        .format = .rgba16_float,
        .usage = .{ .storage = true, .sampled = true },
        .name = "Selective RT reflections",
    } });
    const info = try builder.import(.{ .buffer = reflection_info_desc }, .{ .buffer = state.info_buffer }, .after(.graphics_storage_read));

    var hiz_refs: [hiz.hiz_levels]rg.Ref(.compute_sampled) = undefined;
    for (&hiz_refs, hiz_out.levels) |*dst, src| dst.* = src.bind(.compute_sampled);
    var hdr_refs: [hiz.hdr_mip_levels + 1]rg.Ref(.compute_sampled) = undefined;
    for (&hdr_refs, hiz_out.hdr_mips) |*dst, src| dst.* = src.bind(.compute_sampled);
    var shadow_refs: [4]rg.Ref(.compute_sampled) = undefined;
    for (&shadow_refs, shadow_maps) |*dst, src| dst.* = src.bind(.compute_sampled);

    const reflect_pipeline = if (use_ray_query) handles.get("pbr_ssr_rt") else handles.get("pbr_ssr");
    try builder.addPass("Selective RT reflections", SsrBindings{
        .scene = scene.bind(.compute_storage_read),
        .indices = indices.bind(.compute_storage_read),
        .rt_instances = rt_instances.bind(.compute_storage_read),
        .voxel_mip0 = voxel_mip0.bind(.compute_storage_read),
        .voxel_mip1 = voxel_mip1.bind(.compute_storage_read),
        .environment = environment.bind(.compute_storage_read),
        .shadows = shadow_refs,
        .hiz = hiz_refs,
        .hdr_mips = hdr_refs,
        .normal = normal.bind(.compute_sampled),
        .lighting = lighting.bind(.compute_storage_read),
        .ssr_out = ssr_out.bind(.compute_storage_write),
    }, SsrArgs{
        .state = state,
        .pipeline = reflect_pipeline,
        .extent = extent,
        .unjittered_vp = gpu.Matrix.from(unjittered_vp.m),
        .history_valid = history_valid,
        .use_ray_query = use_ray_query,
    }, recordSsr);

    try builder.addPass("Reflection slot upload", InfoBindings{
        .ssr = ssr_out.bind(.fragment_sampled),
        .prev_hdr = hiz_out.hdr_mips[0].bind(.fragment_sampled),
        .linear_depth = hiz_out.levels[0].bind(.fragment_sampled),
        .info = info.bind(.transfer_dst),
    }, InfoArgs{
        .history_valid = history_valid,
        .use_ray_query = use_ray_query,
    }, recordInfo);

    return .{ .ssr = ssr_out, .info = info };
}

fn recordSsr(ctx: rg.Context(SsrBindings), args: SsrArgs) anyerror!void {
    const use_history = args.history_valid and args.state.has_prev_vp;
    const flags: u32 = @as(u32, @intFromBool(use_history)) | (@as(u32, @intFromBool(args.use_ray_query)) << 2);
    const push: gpu.SsrPush = .{
        .frame = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.lighting, 0)) },
        .streams = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.scene, 0)) },
        .hiz = .{
            ctx.image(.hiz, 0).sampled.?,
            ctx.image(.hiz, 1).sampled.?,
            ctx.image(.hiz, 2).sampled.?,
            ctx.image(.hiz, 3).sampled.?,
        },
        .hdr_mips = .{
            ctx.image(.hdr_mips, 0).sampled.?,
            ctx.image(.hdr_mips, 1).sampled.?,
            ctx.image(.hdr_mips, 2).sampled.?,
            ctx.image(.hdr_mips, 3).sampled.?,
        },
        .shadows = .{
            ctx.image(.shadows, 0).sampled.?,
            ctx.image(.shadows, 1).sampled.?,
            ctx.image(.shadows, 2).sampled.?,
            ctx.image(.shadows, 3).sampled.?,
        },
        .normal_image = ctx.image(.normal, 0).sampled.?,
        .ssr_output = ctx.image(.ssr_out, 0).storage.?,
        .flags = flags,
        .size = .{ .width = args.extent.width, .height = args.extent.height },
    };
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (args.extent.width + 7) / 8, (args.extent.height + 7) / 8, 1);

    // Advance previous-frame VP only when recording actual commands (never during prepare() dry-run).
    args.state.prev_vp = args.unjittered_vp;
    args.state.has_prev_vp = true;
}

fn recordInfo(ctx: rg.Context(InfoBindings), args: InfoArgs) anyerror!void {
    const data: gpu.ReflectionInfo = .{
        .ssr_image = ctx.image(.ssr, 0).sampled.?,
        .color_image = ctx.image(.prev_hdr, 0).sampled.?,
        .depth_image = ctx.image(.linear_depth, 0).sampled.?,
        // bit 0 = has_prev_hdr, bit 1 = has_voxels, bit 2 = has_rt_tlas
        .flags = @as(u32, @intFromBool(args.history_valid)) | 2 | (@as(u32, @intFromBool(args.use_ray_query)) << 2),
    };
    try rhi.updateBuffer(ctx.cmd, ctx.buffer(.info, 0), 0, std.mem.asBytes(&data));
}
