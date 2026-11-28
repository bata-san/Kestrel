const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");

const gpu = @import("gpu_types.zig");
const Mode = gpu.Mode;
const Push = gpu.PostPush;

const ComputeBindings = struct {
    source: rg.Ref(.compute_sampled),
    base: rg.Ref(.compute_sampled),
    destination: rg.Ref(.compute_storage_write),
};
const ToneBindings = struct { source: rg.Ref(.fragment_sampled), color: rg.Ref(.color_output) };
const Dispatch = extern struct { pipeline: rhi.Pipeline, input: rhi.Extent2D, output: rhi.Extent2D, mode: Mode };
const Draw = extern struct { pipeline: rhi.Pipeline, extent: rhi.Extent2D };

pub const Post = struct {
    compute_pipeline: rhi.Pipeline,
    tone_pipeline: rhi.Pipeline,

    pub fn add(self: Post, builder: *rg.Builder, extent: rhi.Extent2D, scene_color: rg.Resource, output: rg.Resource) !void {
        const levels = [4]rhi.Extent2D{
            extent, reduced(extent, 1), reduced(extent, 2), reduced(extent, 3),
        };
        var source = try self.computePass(builder, "Extract highlights", .extract, scene_color, scene_color, extent, extent, .rgba8_unorm);
        const down = [_][:0]const u8{ "Downsample 1", "Downsample 2", "Downsample 3" };
        for (down, 1..) |name, i| {
            source = try self.computePass(builder, name, .downsample, source, source, levels[i - 1], levels[i], .rgba8_unorm);
        }
        const up = [_][:0]const u8{ "Upsample 1", "Upsample 2", "Upsample 3" };
        for (up, 0..) |name, i| {
            const level = levels.len - 1 - i;
            source = try self.computePass(builder, name, .upsample, source, source, levels[level], levels[level - 1], .rgba8_unorm);
        }
        source = try self.computePass(builder, "Composite bloom", .composite, source, scene_color, extent, extent, .rgba8_unorm);
        _ = try self.computePass(builder, "Unused highlights", .extract, scene_color, scene_color, extent, extent, .rgba8_unorm);
        try builder.addPass("Tone map", ToneBindings{
            .source = source.bind(.fragment_sampled),
            .color = output.bind(.color_output),
        }, Draw{ .pipeline = self.tone_pipeline, .extent = extent }, recordToneMap);
    }

    pub fn addHdr(self: Post, builder: *rg.Builder, extent: rhi.Extent2D, scene: rg.Resource) !rg.Resource {
        const levels = [6]rhi.Extent2D{
            extent,
            reduced(extent, 1),
            reduced(extent, 2),
            reduced(extent, 3),
            reduced(extent, 4),
            reduced(extent, 5),
        };
        const down = [_][:0]const u8{
            "Bloom downsample 1",
            "Bloom downsample 2",
            "Bloom downsample 3",
            "Bloom downsample 4",
            "Bloom downsample 5",
        };
        var chain: [levels.len]rg.Resource = undefined;
        chain[0] = scene;
        for (down, 1..) |name, i| {
            // Mip 1 uses Karis-weighted 13-tap filter (.extract) to suppress specular fireflies.
            const mode: Mode = if (i == 1) .extract else .downsample;
            chain[i] = try self.computePass(builder, name, mode, chain[i - 1], chain[i - 1], levels[i - 1], levels[i], .rgba16_float);
        }
        var source = chain[5];
        const up = [_][:0]const u8{
            "Bloom upsample 4",
            "Bloom upsample 3",
            "Bloom upsample 2",
            "Bloom upsample 1",
        };
        for (up, 0..) |name, i| {
            const level = 5 - i;
            source = try self.computePass(builder, name, .upsample, source, chain[level - 1], levels[level], levels[level - 1], .rgba16_float);
        }
        return source;
    }

    fn computePass(self: Post, builder: *rg.Builder, name: [:0]const u8, mode: Mode, source: rg.Resource, base: rg.Resource, input: rhi.Extent2D, output: rhi.Extent2D, format: rhi.Format) !rg.Resource {
        const destination = try builder.create(.{ .image = .{
            .width = output.width,
            .height = output.height,
            .format = format,
            .usage = .{ .sampled = true, .storage = true },
            .name = name.ptr,
        } });
        try builder.addPass(name, ComputeBindings{
            .source = source.bind(.compute_sampled),
            .base = base.bind(.compute_sampled),
            .destination = destination.bind(.compute_storage_write),
        }, Dispatch{ .pipeline = self.compute_pipeline, .input = input, .output = output, .mode = mode }, recordCompute);
        return destination;
    }
};

fn reduced(extent: rhi.Extent2D, shift: u5) rhi.Extent2D {
    const scale = @as(u32, 1) << shift;
    return .{ .width = (extent.width - 1) / scale + 1, .height = (extent.height - 1) / scale + 1 };
}

fn recordCompute(ctx: rg.Context(ComputeBindings), data: Dispatch) anyerror!void {
    const push: Push = .{
        .source = ctx.image(.source, 0).sampled orelse return error.MissingSampledBinding,
        .base = ctx.image(.base, 0).sampled orelse return error.MissingSampledBinding,
        .destination = ctx.image(.destination, 0).storage orelse return error.MissingStorageBinding,
        .mode = data.mode,
        .input_size = .{ .width = data.input.width, .height = data.input.height },
        .output_size = .{ .width = data.output.width, .height = data.output.height },
    };
    if (!try rhi.pipelineReady(data.pipeline)) return;
    try rhi.bindComputePipeline(ctx.cmd, data.pipeline);
    try rhi.pushConstants(ctx.cmd, data.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (data.output.width - 1) / 8 + 1, (data.output.height - 1) / 8 + 1, 1);
}

fn recordToneMap(ctx: rg.Context(ToneBindings), data: Draw) anyerror!void {
    const push: Push = .{
        .source = ctx.image(.source, 0).sampled orelse return error.MissingSampledBinding,
        .input_size = .{ .width = data.extent.width, .height = data.extent.height },
        .output_size = .{ .width = data.extent.width, .height = data.extent.height },
    };
    try rhi.beginRendering(ctx.cmd, data.extent, .{
        .view = ctx.image(.color, 0).view,
        .layout = .color_attachment,
        .clear = .{ 0, 0, 0, 1 },
    });
    if (!try rhi.pipelineReady(data.pipeline)) {
        try rhi.endRendering(ctx.cmd);
        return;
    }
    try rhi.bindGraphicsPipeline(ctx.cmd, data.pipeline);
    try rhi.setViewportAndScissor(ctx.cmd, data.extent);
    try rhi.pushConstants(ctx.cmd, data.pipeline, std.mem.asBytes(&push));
    try rhi.draw(ctx.cmd, 3);
    try rhi.endRendering(ctx.cmd);
}
