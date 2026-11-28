const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("renderer").gpu_types;

pub const UiBindings = struct {
    instances: rg.Ref(.graphics_storage_read),
    backdrop: rg.Ref(.fragment_sampled),
    color: rg.Ref(.color_load),
};

pub const UiBindingsSimple = struct {
    instances: rg.Ref(.graphics_storage_read),
    color: rg.Ref(.color_load),
};

pub const UiPassArgs = struct {
    sdf_pipeline: rhi.Pipeline,
    vector_pipeline: rhi.Pipeline = .none,
    viewport: rhi.Extent2D,
    instance_count: u32,
    sampler_index: u32,
    vector_vertex_buffer: rhi.Buffer = .none,
    vector_index_buffer: rhi.Buffer = .none,
    vector_index_count: u32 = 0,
};

/// Connects the 2D SDF + vector UI pass directly after Kestrel's `"Tone mapping"` pass
/// via `output.bind(.color_load)` with zero per-frame allocations.
pub fn addUiPass(
    builder: *rg.Builder,
    output: rg.Resource,
    backdrop_image: rg.Resource,
    instance_buffer: rg.Resource,
    args: UiPassArgs,
) !void {
    if (args.instance_count == 0 and args.vector_index_count == 0) return;

    try builder.addPass("UI composite", UiBindings{
        .instances = instance_buffer.bind(.graphics_storage_read),
        .backdrop = backdrop_image.bind(.fragment_sampled),
        .color = output.bind(.color_load),
    }, args, recordUi);
}

pub fn addUiPassSimple(
    builder: *rg.Builder,
    output: rg.Resource,
    instance_buffer: rg.Resource,
    args: UiPassArgs,
) !void {
    if (args.instance_count == 0 and args.vector_index_count == 0) return;

    try builder.addPass("UI composite", UiBindingsSimple{
        .instances = instance_buffer.bind(.graphics_storage_read),
        .color = output.bind(.color_load),
    }, args, recordUiSimple);
}

fn recordUiSimple(ctx: rg.Context(UiBindingsSimple), args: UiPassArgs) anyerror!void {
    try recordUiCommon(ctx.cmd, ctx.buffer(.instances, 0), ctx.image(.color, 0).view, 0xffff_ffff, args);
}

fn recordUi(ctx: rg.Context(UiBindings), args: UiPassArgs) anyerror!void {
    try recordUiCommon(ctx.cmd, ctx.buffer(.instances, 0), ctx.image(.color, 0).view, ctx.image(.backdrop, 0).sampled.?, args);
}

fn recordUiCommon(
    cmd: rhi.CommandBuffer,
    inst_buf: rhi.Buffer,
    color_view: rhi.TextureView,
    backdrop_slot: u32,
    args: UiPassArgs,
) anyerror!void {
    const vp = [2]f32{
        @floatFromInt(args.viewport.width),
        @floatFromInt(args.viewport.height),
    };

    try rhi.beginRendering(cmd, args.viewport, .{
        .view = color_view,
        .layout = .color_attachment,
        .load = true,
    });
    defer rhi.endRendering(cmd) catch {};

    try rhi.setViewportAndScissor(cmd, args.viewport);

    if (args.instance_count > 0) {
        const push: gpu.UiSdfPush = .{
            .instances = .{ .value = try rhi.bufferDeviceAddress(inst_buf) },
            .viewport = vp,
            .backdrop_image = backdrop_slot,
            .sampler_index = args.sampler_index,
        };
        try rhi.bindGraphicsPipeline(cmd, args.sdf_pipeline);
        try rhi.pushConstants(cmd, args.sdf_pipeline, std.mem.asBytes(&push));
        try rhi.draw(cmd, 6 * args.instance_count);
    }

    if (args.vector_index_count > 0 and args.vector_pipeline.bits != 0) {
        const vpush: gpu.UiVectorPush = .{
            .vertices = .{ .value = try rhi.bufferDeviceAddress(args.vector_vertex_buffer) },
            .viewport = vp,
            .pad = .{ 0, 0 },
        };
        try rhi.bindGraphicsPipeline(cmd, args.vector_pipeline);
        try rhi.pushConstants(cmd, args.vector_pipeline, std.mem.asBytes(&vpush));
        try rhi.bindIndices32(cmd, args.vector_index_buffer);
        try rhi.drawIndexedRange(cmd, 0, args.vector_index_count, 0);
    }
}

