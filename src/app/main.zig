const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const rhi = @import("rhi");
const headless = @import("headless.zig");
const png = @import("png.zig");
const log = core.log;
const profiler = core.profiler;
const ns_per_second: u64 = 1_000_000_000;
const max_sim_steps: u32 = 8;

const Options = struct {
    headless: bool = false,
    frames: ?u64 = null,
    metrics_out: ?[]const u8 = null,
    gpu_info: ?[]const u8 = null,
    screenshot: ?[]const u8 = null,
    gpu_test: bool = false,
    check_zero_alloc: bool = false,
    sim_hz: u32 = 120,
    fps_cap: ?u32 = null,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    return run(init.args) catch |err| {
        log.write(.err, .app, .{ .event = .run_failed, .reason = err });
        return 1;
    };
}

fn parseOptions(iter: *std.process.Args.Iterator) !Options {
    _ = iter.skip();

    var opts: Options = .{};
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--headless")) {
            opts.headless = true;
        } else if (std.mem.eql(u8, arg, "--frames")) {
            const value = iter.next() orelse return error.MissingFrameCount;
            opts.frames = try std.fmt.parseUnsigned(u64, value, 10);
        } else if (std.mem.eql(u8, arg, "--metrics-out")) {
            const value = iter.next() orelse return error.MissingMetricsDirectory;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingMetricsDirectory;
            opts.metrics_out = value;
        } else if (std.mem.eql(u8, arg, "--gpu-info")) {
            const value = iter.next() orelse return error.MissingGpuInfoPath;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingGpuInfoPath;
            opts.gpu_info = value;
        } else if (std.mem.eql(u8, arg, "--screenshot")) {
            const value = iter.next() orelse return error.MissingScreenshotPath;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingScreenshotPath;
            opts.screenshot = value;
        } else if (std.mem.eql(u8, arg, "--gpu-test")) {
            opts.gpu_test = true;
        } else if (std.mem.eql(u8, arg, "--check-zero-alloc")) {
            opts.check_zero_alloc = true;
        } else if (std.mem.eql(u8, arg, "--sim-hz")) {
            const value = iter.next() orelse return error.MissingSimulationRate;
            opts.sim_hz = try std.fmt.parseUnsigned(u32, value, 10);
            if (opts.sim_hz == 0) return error.InvalidSimulationRate;
        } else if (std.mem.eql(u8, arg, "--fps-cap")) {
            const value = iter.next() orelse return error.MissingFrameRateCap;
            opts.fps_cap = try std.fmt.parseUnsigned(u32, value, 10);
        } else {
            return error.UnknownArgument;
        }
    }
    if (opts.screenshot != null or opts.gpu_test) {
        if (!opts.headless or opts.gpu_info != null) return error.HeadlessRenderingRequired;
        if (opts.frames == 0) return error.NoScreenshotFrame;
    }
    if (opts.gpu_test and !rhi.validation_enabled) return error.GpuTestRequiresValidation;
    return opts;
}

fn run(args: std.process.Args) !u8 {
    var persistent_arena = try core.memory.Arena.init(null);
    defer persistent_arena.deinit() catch |err| {
        log.write(.err, .app, .{ .event = .arena_release_failed, .arena = .persistent, .reason = err });
    };
    var counting = core.memory.CountingAllocator.init(persistent_arena.allocator());
    const allocator = counting.allocator();
    var iter = try std.process.Args.Iterator.initAllocator(args, allocator);
    defer iter.deinit();
    const opts = parseOptions(&iter) catch |err| {
        log.write(.err, .app, .{
            .event = .invalid_arguments,
            .reason = err,
            .usage = "kestrel [--gpu-info PATH] [--headless] [--frames N] [--metrics-out DIR] [--screenshot PATH] [--check-zero-alloc] [--sim-hz N] [--fps-cap N]",
        });
        return 1;
    };

    const gpu = try rhi.init(!opts.headless and opts.gpu_info == null);
    const run_result = result: {
        defer rhi.deinit();
        if (opts.gpu_info) |path| break :result writeGpuInfo(path, gpu);
        break :result runFrames(opts, &counting);
    };
    const counts = rhi.validationCounts();
    log.write(.info, .vulkan, .{ .event = .validation_summary, .errors = counts.errors, .warnings = counts.warnings, .info = counts.info });
    const status = try run_result;
    if (counts.errors != 0 or (opts.gpu_test and counts.warnings != 0)) return 1;
    if (opts.gpu_test and status == 0)
        log.write(.info, .app, .{ .event = .gpu_test_passed, .pixels = headless.pixel_count });
    return status;
}

fn writeGpuInfo(path: []const u8, gpu: rhi.GpuInfo) !u8 {
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(gpu, .{ .whitespace = .indent_2 }, &writer);
    try writer.writeByte('\n');
    const file = try platform.file.File.create(path);
    defer file.close();
    try file.writeAll(writer.buffered());
    return 0;
}

fn runFrames(opts: Options, counting: *core.memory.CountingAllocator) !u8 {
    const allocator = counting.allocator();
    var frame_arena = try core.memory.Arena.init(null);
    defer frame_arena.deinit() catch |err| {
        log.write(.err, .app, .{ .event = .arena_release_failed, .arena = .frame, .reason = err });
    };
    var metrics = try core.metrics.Metrics.init(allocator, core.metrics.default_capacity);
    defer metrics.deinit(allocator);
    const window: ?platform.window.Window = if (opts.headless) null else try platform.window.Window.create(.{
        .title = std.unicode.utf8ToUtf16LeStringLiteral("Kestrel"),
        .client_size = .{ .width = 1280, .height = 720 },
    });
    defer if (window) |win| win.destroy();

    var clear_pass: ?headless.ClearPass = if (opts.headless) try .init() else null;
    const fps_cap = opts.fps_cap orelse if (opts.headless) @as(u32, 0) else 250;
    const frame_budget_ns = if (fps_cap == 0) 0 else (ns_per_second + fps_cap - 1) / fps_cap;
    if (frame_budget_ns != 0) platform.time.initSleep();
    defer if (frame_budget_ns != 0) platform.time.deinitSleep();

    log.write(.info, .app, .{ .event = .startup, .headless = opts.headless });
    const frame_limit: ?u64 = opts.frames orelse if (opts.headless) @as(?u64, 10) else null;
    const sim_step_seconds = 1.0 / @as(f64, @floatFromInt(opts.sim_hz));
    var remainder: u64 = 0;
    var previous_start: ?platform.time.Ticks = null;
    var status: u8 = 0;
    while (metrics.frame_count != frame_limit) {
        const allocations_before = counting.allocationCount();
        const start = platform.time.now();
        const closing = frame: {
            const frame_zone = profiler.zone("Frame");
            defer frame_zone.end();
            frame_arena.reset();
            if (window) |win| {
                win.pumpEvents();
                if (win.shouldClose() or win.inputState().keys[platform.input.escape_key].pressed != 0) break :frame true;
            }

            const elapsed_ns = platform.time.ticksToNs(start - (previous_start orelse start));
            previous_start = start;
            const step = advanceSimulation(remainder, elapsed_ns, opts.sim_hz);
            remainder = step.remainder;
            {
                const sim_zone = profiler.zone("Simulation");
                defer sim_zone.end();
                for (0..step.count) |_| simulate(sim_step_seconds);
            }
            {
                const render_zone = profiler.zone("Render");
                defer render_zone.end();
                if (clear_pass) |*pass| try pass.draw() else render(step.alpha);
            }

            if (frame_budget_ns != 0) {
                const work_ns = platform.time.ticksToNs(platform.time.now() - start);
                platform.time.sleepPrecise(frame_budget_ns -| work_ns);
            }
            break :frame false;
        };
        profiler.frameMark();
        const frame_ns = platform.time.ticksToNs(platform.time.now() - start);
        const allocations = counting.allocationCount() -% allocations_before;
        metrics.record(frame_ns, allocations);
        if (opts.check_zero_alloc and allocations != 0) {
            log.write(.err, .app, .{
                .event = .frame_allocation_detected,
                .frame = metrics.frame_count,
                .allocations = allocations,
            });
            status = 1;
            break;
        }
        if (closing) break;
    }
    if (clear_pass) |*pass| {
        if (opts.screenshot != null or opts.gpu_test) {
            const pixels = try allocator.alloc(u8, headless.pixel_count * headless.pixel_size);
            defer allocator.free(pixels);
            try pass.readback(pixels);
            if (opts.gpu_test) try headless.verifyPixels(pixels);
            if (opts.screenshot) |path| try png.write(path, headless.extent.width, headless.extent.height, pixels);
        }
        try pass.retire();
        if (opts.gpu_test) try headless.verifyDeferredDestruction();
    }
    if (opts.metrics_out) |dir| try metrics.writeOutput(dir, opts.headless);
    log.write(.info, .app, .{ .event = .shutdown, .frames = metrics.frame_count });
    return status;
}

const SimulationStep = extern struct {
    remainder: u64,
    alpha: f64,
    count: u32,
};

fn advanceSimulation(remainder: u64, elapsed_ns: u64, hz: u32) SimulationStep {
    // Scale by Hz so the accumulator does not round the tick period to whole nanoseconds.
    const accumulated = @as(u128, elapsed_ns) * hz + remainder;
    const fraction: u64 = @intCast(accumulated % ns_per_second);
    return .{
        .remainder = fraction,
        .alpha = @as(f64, @floatFromInt(fraction)) / ns_per_second,
        // Drop whole steps beyond the catch-up limit, keeping the fractional tick.
        .count = @intCast(@min(accumulated / ns_per_second, max_sim_steps)),
    };
}

fn simulate(_: f64) void {}
fn render(_: f64) void {}

test "fixed step carries fractions and discards excess whole steps" {
    const testing = std.testing;
    const half = advanceSimulation(0, 12_500_000, 120);
    try testing.expectEqual(1, half.count);
    try testing.expectEqual(0.5, half.alpha);
    const next = advanceSimulation(half.remainder, 12_500_000, 120);
    try testing.expectEqual(2, next.count);
    try testing.expectEqual(0, next.alpha);

    const stalled = advanceSimulation(0, 512_500_000, 120);
    try testing.expectEqual(max_sim_steps, stalled.count);
    try testing.expectEqual(0.5, stalled.alpha);
    const idle = advanceSimulation(stalled.remainder, 0, 120);
    try testing.expectEqual(0, idle.count);
    try testing.expectEqual(stalled.remainder, idle.remainder);
}
