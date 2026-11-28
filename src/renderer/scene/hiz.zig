const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("../gpu_types.zig");
const pipelines = @import("../shader_pipelines.zig");

pub const hiz_levels = 5;
pub const hdr_mip_levels = 3;

pub const Output = struct {
    /// Level 0 = full-res linear view-Z, Levels 1..4 = 2x2 conservative min/max/avg Hi-Z pyramid.
    levels: [hiz_levels]rg.Resource,
    /// Mip 0 = prev_hdr (full-res raw HDR), Mips 1..3 = Karis-weighted HDR color pyramid for SSR Contact Hardening.
    hdr_mips: [hdr_mip_levels + 1]rg.Resource,
};

const InitBindings = struct {
    depth: rg.Ref(.compute_sampled),
    lighting: rg.Ref(.compute_storage_read),
    output: rg.Ref(.compute_storage_write),
};

const DownBindings = struct {
    source: rg.Ref(.compute_sampled),
    output: rg.Ref(.compute_storage_write),
};

const DispatchArgs = struct {
    pipeline: rhi.Pipeline,
    input_size: rhi.Extent2D,
    output_size: rhi.Extent2D,
    skip: bool = false,
};

fn halfExtent(e: rhi.Extent2D) rhi.Extent2D {
    return .{
        .width = @max(1, (e.width + 1) / 2),
        .height = @max(1, (e.height + 1) / 2),
    };
}

pub fn addBackdrop(builder: *rg.Builder, extent: rhi.Extent2D, source: rg.Resource, pipeline: rhi.Pipeline) !rg.Resource {
    const backdrop = try builder.create(.{ .image = .{
        .width = extent.width,
        .height = extent.height,
        .format = .rgba16_float,
        .usage = .{ .storage = true, .sampled = true },
        .name = "Opaque transmission backdrop",
    } });
    try builder.addPass("Snapshot opaque transmission backdrop", DownBindings{
        .source = source.bind(.compute_sampled),
        .output = backdrop.bind(.compute_storage_write),
    }, DispatchArgs{ .pipeline = pipeline, .input_size = extent, .output_size = extent }, recordDownsample);
    return backdrop;
}

pub fn add(
    builder: *rg.Builder,
    extent: rhi.Extent2D,
    depth: rg.Resource,
    prev_hdr: rg.Resource,
    history_valid: bool,
    lighting: rg.Resource,
    handles: pipelines.Handles,
) !Output {
    const hiz_names = [_][:0]const u8{
        "Hi-Z depth L0",
        "Hi-Z depth L1",
        "Hi-Z depth L2",
        "Hi-Z depth L3",
        "Hi-Z depth L4",
    };
    var levels: [hiz_levels]rg.Resource = undefined;
    var sizes: [hiz_levels]rhi.Extent2D = undefined;
    sizes[0] = extent;
    for (1..hiz_levels) |i| sizes[i] = halfExtent(sizes[i - 1]);

    for (0..hiz_levels) |i| {
        levels[i] = try builder.create(.{
            .image = .{
                .width = sizes[i].width,
                .height = sizes[i].height,
                // L0 is full-precision R32F (half the bandwidth of RGBA16F and zero FP16 depth staircase contours);
                // L1..L4 are RGBA32F (min/max/avg/validFrac) so GTAO and SSR have sub-millimeter precision everywhere.
                .format = if (i == 0) .r32_float else .rgba32_float,
                .usage = .{ .storage = true, .sampled = true },
                .name = hiz_names[i].ptr,
            },
        });
    }

    try builder.addPass(hiz_names[0], InitBindings{
        .depth = depth.bind(.compute_sampled),
        .lighting = lighting.bind(.compute_storage_read),
        .output = levels[0].bind(.compute_storage_write),
    }, DispatchArgs{
        .pipeline = handles.get("pbr_hiz_init"),
        .input_size = sizes[0],
        .output_size = sizes[0],
    }, recordInit);

    const hiz_down = handles.get("pbr_hiz_downsample");
    for (1..hiz_levels) |i| {
        try builder.addPass(hiz_names[i], DownBindings{
            .source = levels[i - 1].bind(.compute_sampled),
            .output = levels[i].bind(.compute_storage_write),
        }, DispatchArgs{
            .pipeline = hiz_down,
            .input_size = sizes[i - 1],
            .output_size = sizes[i],
        }, recordDownsample);
    }

    const hdr_names = [_][:0]const u8{
        "SSR HDR mip 1",
        "SSR HDR mip 2",
        "SSR HDR mip 3",
    };
    var hdr_mips: [hdr_mip_levels + 1]rg.Resource = undefined;
    hdr_mips[0] = prev_hdr;
    const hdr_down = handles.get("pbr_hdr_mip");
    for (0..hdr_mip_levels) |i| {
        const lvl = i + 1;
        hdr_mips[lvl] = try builder.create(.{ .image = .{
            .width = sizes[lvl].width,
            .height = sizes[lvl].height,
            .format = .rgba16_float,
            .usage = .{ .storage = true, .sampled = true },
            .name = hdr_names[i].ptr,
        } });
        try builder.addPass(hdr_names[i], DownBindings{
            .source = hdr_mips[lvl - 1].bind(.compute_sampled),
            .output = hdr_mips[lvl].bind(.compute_storage_write),
        }, DispatchArgs{
            .pipeline = hdr_down,
            .input_size = sizes[lvl - 1],
            .output_size = sizes[lvl],
            .skip = !history_valid,
        }, recordDownsample);
    }

    return .{ .levels = levels, .hdr_mips = hdr_mips };
}

fn recordInit(ctx: rg.Context(InitBindings), args: DispatchArgs) anyerror!void {
    const push: gpu.HizPush = .{
        .frame = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.lighting, 0)) },
        .source = ctx.image(.depth, 0).sampled.?,
        .destination = ctx.image(.output, 0).storage.?,
        .input_size = .{ .width = args.input_size.width, .height = args.input_size.height },
        .output_size = .{ .width = args.output_size.width, .height = args.output_size.height },
    };
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (args.output_size.width + 7) / 8, (args.output_size.height + 7) / 8, 1);
}

fn recordDownsample(ctx: rg.Context(DownBindings), args: DispatchArgs) anyerror!void {
    if (args.skip) return;
    const push: gpu.HizPush = .{
        .frame = .{ .value = 0 },
        .source = ctx.image(.source, 0).sampled.?,
        .destination = ctx.image(.output, 0).storage.?,
        .input_size = .{ .width = args.input_size.width, .height = args.input_size.height },
        .output_size = .{ .width = args.output_size.width, .height = args.output_size.height },
    };
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (args.output_size.width + 7) / 8, (args.output_size.height + 7) / 8, 1);
}
