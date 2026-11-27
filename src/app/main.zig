const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const rhi = @import("rhi");
const renderer = @import("renderer");
const app_options = @import("app_options");
const windowed = @import("windowed.zig");
const headless = @import("headless.zig");
const png = @import("png.zig");
const log = core.log;
const profiler = core.profiler;
const ns_per_second: u64 = 1_000_000_000;
const max_sim_steps: u32 = 8;

const Options = struct {
    headless: bool = false,
    scene: renderer.SceneKind = .triangle,
    frames: ?u64 = null,
    metrics_out: ?[]const u8 = null,
    gpu_info: ?[]const u8 = null,
    screenshot: ?[]const u8 = null,
    gpu_test: bool = false,
    rg_paranoid: bool = false,
    rg_dump: ?[]const u8 = null,
    smoke_gpu: bool = false,
    present_mode: rhi.PresentMode = .fifo,
    check_zero_alloc: bool = false,
    check_no_sync_pipeline: bool = false,
    shader_dir: ?[]const u8 = null,
    shader_debug_printf: bool = false,
    gpu_test_shader_reload: bool = false,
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
        } else if (std.mem.eql(u8, arg, "--scene")) {
            const value = iter.next() orelse return error.MissingScene;
            opts.scene = std.meta.stringToEnum(renderer.SceneKind, value) orelse return error.InvalidScene;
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
        } else if (std.mem.eql(u8, arg, "--rg-paranoid")) {
            opts.rg_paranoid = true;
        } else if (std.mem.eql(u8, arg, "--rg-dump")) {
            const value = iter.next() orelse return error.MissingGraphDumpPath;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingGraphDumpPath;
            opts.rg_dump = value;
        } else if (std.mem.eql(u8, arg, "--gpu-test")) {
            opts.gpu_test = true;
        } else if (std.mem.eql(u8, arg, "--smoke-gpu")) {
            opts.smoke_gpu = true;
        } else if (std.mem.eql(u8, arg, "--present-mode")) {
            const value = iter.next() orelse return error.MissingPresentMode;
            opts.present_mode = std.meta.stringToEnum(rhi.PresentMode, value) orelse return error.InvalidPresentMode;
        } else if (std.mem.eql(u8, arg, "--check-zero-alloc")) {
            opts.check_zero_alloc = true;
        } else if (std.mem.eql(u8, arg, "--check-no-sync-pipeline")) {
            opts.check_no_sync_pipeline = true;
        } else if (std.mem.eql(u8, arg, "--shader-dir")) {
            const value = iter.next() orelse return error.MissingShaderDirectory;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingShaderDirectory;
            if (!renderer.shader_reload.enabled) return error.ShaderReloadDisabled;
            opts.shader_dir = value;
        } else if (std.mem.eql(u8, arg, "--gpu-test-shader-reload")) {
            opts.gpu_test_shader_reload = true;
        } else if (std.mem.eql(u8, arg, "--shader-debug-printf")) {
            if (!rhi.validation_enabled) return error.ShaderDebugPrintfRequiresValidation;
            opts.shader_debug_printf = true;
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
    if (opts.gpu_test_shader_reload and (!opts.headless or opts.scene != .triangle or
        opts.shader_dir == null or opts.gpu_info != null or opts.frames == 0))
        return error.ShaderReloadTestRequiresHeadlessTriangleAndShaderDirectory;
    if (opts.gpu_test and !opts.headless) return error.HeadlessRenderingRequired;
    if (opts.screenshot != null or opts.gpu_test or opts.smoke_gpu or opts.rg_dump != null) {
        if (opts.gpu_info != null) return error.RenderingRequired;
        if (opts.frames == 0) return error.NoScreenshotFrame;
    }
    if ((opts.gpu_test or opts.gpu_test_shader_reload or opts.smoke_gpu) and !rhi.validation_enabled) return error.GpuTestRequiresValidation;
    if (opts.smoke_gpu and opts.frames == null) return error.MissingFrameCount;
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
            .usage = "kestrel [--gpu-info PATH] [--headless] [--scene triangle|cubes|graph10] [--rg-paranoid] [--rg-dump PATH] [--frames N] [--metrics-out DIR] [--screenshot PATH] [--present-mode mailbox|immediate|fifo] [--check-zero-alloc] [--check-no-sync-pipeline] [--shader-dir DIR] [--shader-debug-printf] [--sim-hz N] [--fps-cap N]",
        });
        return 1;
    };

    const window: ?platform.window.Window = if (opts.headless or opts.gpu_info != null) null else try platform.window.Window.create(.{
        .title = std.unicode.utf8ToUtf16LeStringLiteral("Kestrel"),
        .client_size = .{ .width = 1280, .height = 720 },
    });
    defer if (window) |win| win.destroy();
    const gpu = try rhi.initWithOptions(if (window) |win| win.nativeHandle() else null, .{ .shader_debug_printf = opts.shader_debug_printf });
    var golden_update: ?[64]u8 = null;
    const run_result = result: {
        defer rhi.deinit();
        if (opts.gpu_info) |path| break :result writeGpuInfo(path, gpu);
        if ((opts.gpu_test or opts.gpu_test_shader_reload or opts.smoke_gpu) and !rhi.synchronizationValidationEnabled())
            break :result error.SynchronizationValidationUnavailable;
        break :result runFrames(opts, window, &counting, &golden_update);
    };
    const counts = rhi.validationCounts();
    log.write(.info, .vulkan, .{ .event = .validation_summary, .errors = counts.errors, .warnings = counts.warnings, .info = counts.info });
    const status = try run_result;
    if (counts.errors != 0 or ((opts.gpu_test or opts.gpu_test_shader_reload or opts.smoke_gpu) and counts.warnings != 0)) return 1;
    if (opts.gpu_test and status == 0) {
        if (golden_update) |hash| {
            const file = try platform.file.File.create(switch (opts.scene) {
                .triangle => "tests/golden/triangle_256.hash",
                .cubes => "tests/golden/cubes_256.hash",
                .graph10 => unreachable,
            });
            defer file.close();
            try file.writeAll(&hash);
            try file.writeAll("\n");
        }
        log.write(.info, .app, .{ .event = .gpu_test_passed, .pixels = headless.pixel_count });
    }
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

fn runFrames(opts: Options, window: ?platform.window.Window, counting: *core.memory.CountingAllocator, golden_update: *?[64]u8) !u8 {
    const allocator = counting.allocator();
    var frame_arena = try core.memory.Arena.init(null);
    defer frame_arena.deinit() catch |err| {
        log.write(.err, .app, .{ .event = .arena_release_failed, .arena = .frame, .reason = err });
    };
    var metrics = try core.metrics.Metrics.init(allocator, core.metrics.default_capacity);
    defer metrics.deinit(allocator);
    const format = if (opts.headless) .rgba8_unorm else try rhi.swapchainFormat();
    if (opts.scene == .graph10 and !try rhi.graphicsQueueSupportsCompute()) return error.GraphicsQueueDoesNotSupportCompute;
    var shader_arena: ?core.memory.Arena = if (renderer.shader_reload.enabled) try .init(null) else null;
    defer if (shader_arena) |*arena| arena.deinit() catch |err| {
        log.write(.err, .app, .{ .event = .arena_release_failed, .arena = .shaders, .reason = err });
    };
    const reload: ?*renderer.shader_reload.Reload = if (shader_arena) |*arena|
        renderer.shader_reload.Reload.init(arena, opts.shader_dir orelse "shaders") catch |err| reload: {
            if (opts.shader_dir != null or err != error.ShaderDirectoryOpenFailed) return err;
            break :reload null;
        }
    else
        null;
    defer if (reload) |active| active.deinit();
    const codes = if (reload != null and opts.shader_dir != null) try reload.?.initialCodes() else renderer.ShaderPipelines.embedded;
    var pipelines = try renderer.ShaderPipelines.prewarm(format, codes);
    defer pipelines.retire();
    var pass = try renderer.Scene.init(opts.scene, pipelines);
    var graph: renderer.FrameGraph = .{};
    graph.graph.paranoid = opts.rg_paranoid;
    var offscreen: ?headless.Offscreen = if (opts.headless) try .init() else null;
    var on_screen: windowed.Windowed = .{};
    if (window) |win| {
        if (try on_screen.configure(win.clientSize(), opts.present_mode, opts.screenshot != null)) |extent|
            try on_screen.prepare(&pass, &graph, extent, format);
    } else if (offscreen) |*target| {
        try target.prepare(&pass, &graph);
    }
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
    var drawn: u64 = 0;
    while (metrics.frame_count != frame_limit) {
        const allocations_before = counting.allocationCount();
        const start = platform.time.now();
        const closing = frame: {
            rhi.markMainFrame(true);
            defer rhi.markMainFrame(false);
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
                if (reload) |active| {
                    if (try active.poll(format, &pipelines)) pass.usePipelines(pipelines);
                }
                if (offscreen) |*target| {
                    try target.draw(&pass, &graph);
                    drawn += 1;
                } else {
                    if (try on_screen.configure(window.?.clientSize(), opts.present_mode, opts.screenshot != null)) |extent| {
                        if (try on_screen.draw(&pass, &graph, extent, format)) drawn += 1;
                    }
                }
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
    if (opts.smoke_gpu and drawn != opts.frames.?) {
        log.write(.err, .app, .{ .event = .incomplete_gpu_smoke, .expected = opts.frames.?, .rendered = drawn });
        return error.IncompleteGpuSmoke;
    }
    if (opts.rg_dump) |path| {
        if (drawn == 0) return error.NoGraphFrame;
        var writer = std.Io.Writer.Allocating.init(allocator);
        defer writer.deinit();
        try graph.graph.writeJson(&writer.writer);
        const file = try platform.file.File.create(path);
        defer file.close();
        try file.writeAll(writer.written());
    }
    if (opts.gpu_test_shader_reload) try headless.verifyShaderReload(
        opts.shader_dir.?,
        reload orelse return error.ShaderReloadDisabled,
        &pipelines,
        &pass,
        &offscreen.?,
        &graph,
        counting,
    );
    const graph_stats = graph.stats();
    const gpu_memory = if (opts.metrics_out != null) try rhi.memoryStats() else null;
    if (offscreen) |*target| {
        if (opts.screenshot != null or opts.gpu_test) {
            const pixels = try allocator.alloc(u8, headless.pixel_count * headless.pixel_size);
            defer allocator.free(pixels);
            try target.readback(pixels, opts.rg_paranoid);
            if (opts.gpu_test and opts.scene == .graph10) {
                var comparison = try headless.Offscreen.init();
                defer comparison.retire() catch {};
                const other = try allocator.alloc(u8, pixels.len);
                defer allocator.free(other);
                graph.graph.paranoid = !opts.rg_paranoid;
                for (0..drawn) |_| try comparison.draw(&pass, &graph);
                try comparison.readback(other, !opts.rg_paranoid);
                if (!std.mem.eql(u8, pixels, other)) return error.ParanoidImageMismatch;
                var varied = false;
                var offset: usize = headless.pixel_size;
                while (offset < pixels.len) : (offset += headless.pixel_size) {
                    if (!std.mem.eql(u8, pixels[0..headless.pixel_size], pixels[offset..][0..headless.pixel_size])) {
                        varied = true;
                        break;
                    }
                }
                if (!varied) return error.UniformGraphImage;
                const hash = headless.pixelHash(pixels);
                log.write(.info, .app, .{ .event = .paranoid_images_match, .sha256 = &hash });
            } else if (opts.gpu_test) {
                const hash = switch (opts.scene) {
                    .triangle => try headless.verifyPixels(pixels),
                    .cubes => headless.pixelHash(pixels),
                    .graph10 => unreachable,
                };
                if (app_options.update_golden) {
                    golden_update.* = hash;
                } else {
                    const expected = std.mem.trim(u8, switch (opts.scene) {
                        .triangle => @embedFile("triangle_golden"),
                        .cubes => @embedFile("cubes_golden"),
                        .graph10 => unreachable,
                    }, " \t\r\n");
                    if (!std.mem.eql(u8, &hash, expected)) {
                        log.write(.err, .app, .{ .event = .golden_hash_mismatch, .scene = opts.scene, .expected = expected, .actual = &hash });
                        return error.GoldenHashMismatch;
                    }
                }
            }
            if (opts.screenshot) |path| try png.write(path, headless.extent.width, headless.extent.height, pixels);
        }
        try target.retire();
        if (opts.gpu_test) switch (opts.scene) {
            .triangle => try headless.verifyDeferredDestruction(&pass),
            .cubes => try headless.verifyBindingRetirement(),
            .graph10 => {},
        };
    } else {
        if (opts.screenshot) |path| try on_screen.writeScreenshot(allocator, path, format);
        try on_screen.retire();
    }
    try graph.retire();
    try pass.retire();
    const pipeline_stats = rhi.pipelineStats();
    if (opts.metrics_out) |dir| try metrics.writeOutput(dir, opts.headless, .{
        .scene = opts.scene,
        .gpu_memory_heaps = gpu_memory.?,
        .rendergraph_compile = graph_stats,
        .pipelines = pipeline_stats,
    });
    log.write(.info, .vulkan, .{
        .event = .pipeline_summary,
        .synchronous_in_frame = pipeline_stats.synchronous_in_frame,
        .skipped = pipeline_stats.skipped,
    });
    if (opts.check_no_sync_pipeline and pipeline_stats.synchronous_in_frame != 0) return error.SynchronousPipelineCreationDuringFrame;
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
