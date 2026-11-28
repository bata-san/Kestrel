const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("renderer").gpu_types;

pub const UiBindings = struct {
    instances: rg.Ref(.graphics_storage_read),
    backdrop: rg.Ref(.fragment_sampled),
    color: rg.Ref(.color_load),
};
const VectorBindings = struct {
    vertices: rg.Ref(.graphics_storage_read),
    indices: rg.Ref(.vertex_index_storage_read),
    color: rg.Ref(.color_load),
};
const SimpleBindings = struct {
    instances: rg.Ref(.graphics_storage_read),
    color: rg.Ref(.color_load),
};

const VectorArgs = struct { pipeline: rhi.Pipeline, viewport: rhi.Extent2D, index_count: u32 };

pub const UiPassArgs = struct {
    sdf_pipeline: rhi.Pipeline,
    vector_pipeline: rhi.Pipeline = .none,
    viewport: rhi.Extent2D,
    instance_count: u32,
    sampler_index: u32,
    vector_vertices: ?rg.Resource = null,
    vector_indices: ?rg.Resource = null,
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
    try addUiComposite(builder, output, backdrop_image, instance_buffer, args);
}

pub fn addUiPassSimple(builder: *rg.Builder, output: rg.Resource, instance_buffer: rg.Resource, args: UiPassArgs) !void {
    try addUiComposite(builder, output, null, instance_buffer, args);
}

fn addUiComposite(builder: *rg.Builder, output: rg.Resource, backdrop: ?rg.Resource, instance_buffer: rg.Resource, args: UiPassArgs) !void {
    if (args.instance_count == 0 and args.vector_index_count == 0) return;
    if (args.instance_count != 0) if (backdrop) |image| {
        if (std.meta.eql(output, image)) return error.UiBackdropAliasesOutput;
    };
    if (args.instance_count != 0 and args.sdf_pipeline.bits == 0) return error.MissingUiPipeline;
    if (args.vector_index_count != 0 and (args.vector_pipeline.bits == 0 or args.vector_vertices == null or args.vector_indices == null))
        return error.MissingUiVectorResources;

    if (args.instance_count != 0) {
        if (backdrop) |image| {
            try builder.addPass("UI composite", UiBindings{
                .instances = instance_buffer.bind(.graphics_storage_read),
                .backdrop = image.bind(.fragment_sampled),
                .color = output.bind(.color_load),
            }, args, recordUi);
        } else {
            try builder.addPass("UI composite", SimpleBindings{
                .instances = instance_buffer.bind(.graphics_storage_read),
                .color = output.bind(.color_load),
            }, args, recordSimple);
        }
    }
    if (args.vector_index_count != 0) try builder.addPass("UI vectors", VectorBindings{
        .vertices = args.vector_vertices.?.bind(.graphics_storage_read),
        .indices = args.vector_indices.?.bind(.vertex_index_storage_read),
        .color = output.bind(.color_load),
    }, VectorArgs{ .pipeline = args.vector_pipeline, .viewport = args.viewport, .index_count = args.vector_index_count }, recordVector);
}

fn recordUi(ctx: rg.Context(UiBindings), args: UiPassArgs) anyerror!void {
    try recordSdf(ctx.cmd, ctx.image(.color, 0).view, ctx.buffer(.instances, 0), ctx.image(.backdrop, 0).sampled.?, args);
}

fn recordSimple(ctx: rg.Context(SimpleBindings), args: UiPassArgs) anyerror!void {
    try recordSdf(ctx.cmd, ctx.image(.color, 0).view, ctx.buffer(.instances, 0), 0xffffffff, args);
}

fn recordSdf(cmd: rhi.CommandBuffer, color_view: rhi.TextureView, instances: rhi.Buffer, backdrop_slot: u32, args: UiPassArgs) !void {
    const vp = [2]f32{
        @floatFromInt(args.viewport.width),
        @floatFromInt(args.viewport.height),
    };

    try rhi.beginRendering(cmd, args.viewport, .{
        .view = color_view,
        .layout = .color_attachment,
        .load = true,
    });
    errdefer rhi.endRendering(cmd) catch {};

    try rhi.setViewportAndScissor(cmd, args.viewport);

    if (args.instance_count > 0) {
        const push: gpu.UiSdfPush = .{
            .instances = .{ .value = try rhi.bufferDeviceAddress(instances) },
            .viewport = vp,
            .backdrop_image = backdrop_slot,
            .sampler_index = args.sampler_index,
        };
        try rhi.bindGraphicsPipeline(cmd, args.sdf_pipeline);
        try rhi.pushConstants(cmd, args.sdf_pipeline, std.mem.asBytes(&push));
        // 6 vertices per instanced SDF quad (2 triangles), fetched from BDA in vertex shader.
        try rhi.draw(cmd, 6 * args.instance_count);
    }

    try rhi.endRendering(cmd);
}

fn recordVector(ctx: rg.Context(VectorBindings), args: VectorArgs) anyerror!void {
    try rhi.beginRendering(ctx.cmd, args.viewport, .{
        .view = ctx.image(.color, 0).view,
        .layout = .color_attachment,
        .load = true,
    });
    errdefer rhi.endRendering(ctx.cmd) catch {};
    try rhi.setViewportAndScissor(ctx.cmd, args.viewport);
    const push: gpu.UiVectorPush = .{
        .vertices = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.vertices, 0)) },
        .viewport = .{ @floatFromInt(args.viewport.width), @floatFromInt(args.viewport.height) },
        .pad = .{ 0, 0 },
    };
    try rhi.bindGraphicsPipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.bindIndices32(ctx.cmd, ctx.buffer(.indices, 0));
    try rhi.drawIndexedRange(ctx.cmd, 0, args.index_count, 0);
    try rhi.endRendering(ctx.cmd);
}

test "UI pass rejects attachment feedback" {
    var builder: rg.Builder = .{};
    const target: rg.Resource = .{ .index = 0, .generation = 0 };
    const instances: rg.Resource = .{ .index = 1, .generation = 0 };
    try std.testing.expectError(error.UiBackdropAliasesOutput, addUiPass(&builder, target, target, instances, .{
        .sdf_pipeline = .none,
        .viewport = .{ .width = 256, .height = 256 },
        .instance_count = 1,
        .sampler_index = 0,
    }));
}
