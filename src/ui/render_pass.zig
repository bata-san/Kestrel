const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("renderer").gpu_types;

pub const UiBindings = struct {
    instances: rg.Ref(.graphics_storage_read),
    backdrop: rg.Ref(.fragment_sampled),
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

fn recordUi(ctx: rg.Context(UiBindings), args: UiPassArgs) anyerror!void {
    const vp = [2]f32{
        @floatFromInt(args.viewport.width),
        @floatFromInt(args.viewport.height),
    };

    try rhi.beginRendering(ctx.cmd, args.viewport, .{
        .view = ctx.image(.color, 0).view,
        .layout = .color_attachment,
        .load = true,
    });
    defer rhi.endRendering(ctx.cmd) catch {};

    try rhi.setViewportAndScissor(ctx.cmd, args.viewport);

    if (args.instance_count > 0) {
        const push: gpu.UiSdfPush = .{
            .instances = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.instances, 0)) },
            .viewport = vp,
            .backdrop_image = ctx.image(.backdrop, 0).sampled.?,
            .sampler_index = args.sampler_index,
        };
        try rhi.bindGraphicsPipeline(ctx.cmd, args.sdf_pipeline);
        try rhi.pushConstants(ctx.cmd, args.sdf_pipeline, std.mem.asBytes(&push));
        // 6 vertices per instanced SDF quad (2 triangles), fetched from BDA in vertex shader.
        try rhi.draw(ctx.cmd, 6 * args.instance_count);
    }

    if (args.vector_index_count > 0 and args.vector_pipeline.bits != 0) {
        const vpush: gpu.UiVectorPush = .{
            .vertices = .{ .value = try rhi.bufferDeviceAddress(args.vector_vertex_buffer) },
            .viewport = vp,
            .pad = .{ 0, 0 },
        };
        try rhi.bindGraphicsPipeline(ctx.cmd, args.vector_pipeline);
        try rhi.pushConstants(ctx.cmd, args.vector_pipeline, std.mem.asBytes(&vpush));
        try rhi.bindIndices32(ctx.cmd, args.vector_index_buffer);
        try rhi.drawIndexedRange(ctx.cmd, 0, args.vector_index_count, 0);
    }
}
