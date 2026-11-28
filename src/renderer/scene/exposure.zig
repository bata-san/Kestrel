const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("../gpu_types.zig");
const data = @import("data.zig");
const pipelines = @import("../shader_pipelines.zig");

const bins = 256;
pub const storage: rhi.BufferDesc = .{
    .size = @sizeOf([2]f32),
    .usage = .{ .storage = true, .transfer_dst = true },
    .device_address = true,
    .name = "Adapted exposure EV100",
};

pub const Resources = struct { histogram: rg.Resource, adapted: rg.Resource };
const Clear = struct { histogram: rg.Ref(.compute_storage_write) };
const Build = struct { histogram: rg.Ref(.compute_storage_read_write), hdr: rg.Ref(.compute_sampled) };
const Adapt = struct { histogram: rg.Ref(.compute_storage_read), adapted: rg.Ref(.compute_storage_read_write) };
const Dispatch = struct { extent: rhi.Extent2D, pipeline: rhi.Pipeline, delta: f32 };

pub fn add(builder: *rg.Builder, hdr: rg.Resource, buffer: rhi.Buffer, extent: rhi.Extent2D, view: data.View, handles: pipelines.Handles) !Resources {
    const histogram = try builder.create(.{ .buffer = .{
        .size = bins * @sizeOf(u32),
        .usage = .{ .storage = true },
        .device_address = true,
        .name = "Log luminance histogram",
    } });
    const adapted = try builder.import(.{ .buffer = storage }, .{ .buffer = buffer }, .{
        .scope = .{
            .stages = rhi.Stage.copy | rhi.Stage.compute | rhi.Stage.fragment,
            .access = rhi.Access.transfer_write | rhi.Access.storage_read | rhi.Access.storage_write,
        },
        .layout = .general,
        .reads = true,
        .writes = true,
    });
    try builder.addPass("Clear luminance histogram", Clear{ .histogram = histogram.bind(.compute_storage_write) }, Dispatch{ .extent = extent, .pipeline = handles.get("histogram_clear"), .delta = 0 }, record(Clear));
    try builder.addPass("Build luminance histogram", Build{ .histogram = histogram.bind(.compute_storage_read_write), .hdr = hdr.bind(.compute_sampled) }, Dispatch{ .extent = extent, .pipeline = handles.get("histogram_build"), .delta = 0 }, record(Build));
    try builder.addPass("Adapt exposure", Adapt{ .histogram = histogram.bind(.compute_storage_read), .adapted = adapted.bind(.compute_storage_read_write) }, Dispatch{ .extent = extent, .pipeline = handles.get("histogram_exposure"), .delta = view.delta_seconds }, record(Adapt));
    return .{ .histogram = histogram, .adapted = adapted };
}

fn record(comptime Bindings: type) fn (rg.Context(Bindings), Dispatch) anyerror!void {
    return struct {
        fn call(ctx: rg.Context(Bindings), d: Dispatch) anyerror!void {
            var push: gpu.ExposurePush = .{
                .histogram = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.histogram, 0)) },
                .size = .{ .width = d.extent.width, .height = d.extent.height },
                .delta_seconds = d.delta,
            };
            if (Bindings == Build) push.image = ctx.image(.hdr, 0).sampled.?;
            if (Bindings == Adapt) push.adapted.value = try rhi.bufferDeviceAddress(ctx.buffer(.adapted, 0));
            try rhi.bindComputePipeline(ctx.cmd, d.pipeline);
            try rhi.pushConstants(ctx.cmd, d.pipeline, std.mem.asBytes(&push));
            const x = if (Bindings == Build) (d.extent.width - 1) / 16 + 1 else 1;
            const y = if (Bindings == Build) (d.extent.height - 1) / 16 + 1 else 1;
            try rhi.dispatch(ctx.cmd, x, y, 1);
        }
    }.call;
}

test "trimmed log histogram rejects synthetic HDR outliers" {
    const dark: [5]f32 = @splat(0.0001);
    const bright: [5]f32 = @splat(1000000);
    const pairs: [45][2]f32 = @splat(.{ 64, 256 });
    const midtones: [90]f32 = @bitCast(pairs);
    const values = dark ++ midtones ++ bright;
    var histogram: [bins]u32 = @splat(0);
    for (values) |value| {
        const normalized = std.math.clamp((@log2(value) + 12) / 32, 0, 1);
        histogram[@min(@as(usize, @intFromFloat(normalized * bins)), bins - 1)] += 1;
    }
    var prefix: u32 = 0;
    var sum: f32 = 0;
    for (histogram, 0..) |count, i| {
        const kept = @min(prefix + count, 95) -| @max(prefix, 5);
        prefix += count;
        sum += @as(f32, @floatFromInt(kept)) * (-12 + (@as(f32, @floatFromInt(i)) + 0.5) * (32.0 / @as(f32, bins)));
    }
    try std.testing.expectApproxEqAbs(@log2(@as(f32, 128)) - @log2(@as(f32, 1.2 * 0.18)), sum / 90 - @log2(@as(f32, 1.2 * 0.18)), 0.063);
}
