const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("../gpu_types.zig");
const data = @import("data.zig");
const hiz = @import("hiz.zig");
const pipelines = @import("../shader_pipelines.zig");

const GtaoBindings = struct {
    hiz: [hiz.hiz_levels]rg.Ref(.compute_sampled),
    normal: rg.Ref(.compute_sampled),
    lighting: rg.Ref(.compute_storage_read),
    output: rg.Ref(.compute_storage_write),
};

const FilterBindings = struct {
    hiz0: rg.Ref(.compute_sampled),
    normal: rg.Ref(.compute_sampled),
    source: rg.Ref(.compute_sampled),
    lighting: rg.Ref(.compute_storage_read),
    output: rg.Ref(.compute_storage_write),
};

const DispatchState = struct {
    pipeline: rhi.Pipeline,
    extent: rhi.Extent2D,
    vp: gpu.Matrix,
};

pub fn add(
    builder: *rg.Builder,
    extent: rhi.Extent2D,
    hiz_levels: [hiz.hiz_levels]rg.Resource,
    normal: rg.Resource,
    lighting: rg.Resource,
    view: data.View,
    handles: pipelines.Handles,
) !rg.Resource {
    const raw = try builder.create(.{ .image = .{
        .width = extent.width,
        .height = extent.height,
        .format = .rgba16_float,
        .usage = .{ .storage = true, .sampled = true },
        .name = "GTAO raw",
    } });
    const filtered = try builder.create(.{ .image = .{
        .width = extent.width,
        .height = extent.height,
        .format = .rgba16_float,
        .usage = .{ .storage = true, .sampled = true },
        .name = "GTAO filtered",
    } });
    const aspect = @as(f32, @floatFromInt(extent.width)) / @as(f32, @floatFromInt(extent.height));
    const vp = gpu.Matrix.from(view.camera.viewProjection(aspect).m);

    var hiz_refs: [hiz.hiz_levels]rg.Ref(.compute_sampled) = undefined;
    for (&hiz_refs, hiz_levels) |*dst, src| dst.* = src.bind(.compute_sampled);

    try builder.addPass("GTAO + Bent Normal", GtaoBindings{
        .hiz = hiz_refs,
        .normal = normal.bind(.compute_sampled),
        .lighting = lighting.bind(.compute_storage_read),
        .output = raw.bind(.compute_storage_write),
    }, DispatchState{
        .pipeline = handles.get("pbr_gtao"),
        .extent = extent,
        .vp = vp,
    }, recordGtao);

    try builder.addPass("GTAO spatial filter", FilterBindings{
        .hiz0 = hiz_levels[0].bind(.compute_sampled),
        .normal = normal.bind(.compute_sampled),
        .source = raw.bind(.compute_sampled),
        .lighting = lighting.bind(.compute_storage_read),
        .output = filtered.bind(.compute_storage_write),
    }, DispatchState{
        .pipeline = handles.get("pbr_gtao_filter"),
        .extent = extent,
        .vp = vp,
    }, recordFilter);

    return filtered;
}

fn recordGtao(ctx: rg.Context(GtaoBindings), state: DispatchState) anyerror!void {
    const push: gpu.GtaoPush = .{
        .vp = state.vp,
        .frame = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.lighting, 0)) },
        .hiz = .{
            ctx.image(.hiz, 0).sampled.?,
            ctx.image(.hiz, 1).sampled.?,
            ctx.image(.hiz, 2).sampled.?,
            ctx.image(.hiz, 3).sampled.?,
        },
        .hiz4 = ctx.image(.hiz, 4).sampled.?,
        .source_image = 0,
        .destination_image = ctx.image(.output, 0).storage.?,
        .normal_image = ctx.image(.normal, 0).sampled.?,
        .size = .{ .width = state.extent.width, .height = state.extent.height },
    };
    try rhi.bindComputePipeline(ctx.cmd, state.pipeline);
    try rhi.pushConstants(ctx.cmd, state.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (state.extent.width + 7) / 8, (state.extent.height + 7) / 8, 1);
}

fn recordFilter(ctx: rg.Context(FilterBindings), state: DispatchState) anyerror!void {
    const hiz0 = ctx.image(.hiz0, 0).sampled.?;
    const push: gpu.GtaoPush = .{
        .vp = state.vp,
        .frame = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.lighting, 0)) },
        .hiz = .{ hiz0, hiz0, hiz0, hiz0 },
        .hiz4 = hiz0,
        .source_image = ctx.image(.source, 0).sampled.?,
        .destination_image = ctx.image(.output, 0).storage.?,
        .normal_image = ctx.image(.normal, 0).sampled.?,
        .size = .{ .width = state.extent.width, .height = state.extent.height },
    };
    try rhi.bindComputePipeline(ctx.cmd, state.pipeline);
    try rhi.pushConstants(ctx.cmd, state.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (state.extent.width + 7) / 8, (state.extent.height + 7) / 8, 1);
}
