const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const renderer = @import("renderer");
const engine = @import("engine");
const ui = @import("ui");
const asset = @import("asset");
const app_options = @import("app_options");
const windowed = @import("windowed.zig");
const headless = @import("headless.zig");
const viewer = @import("camera.zig");
const input_runtime = @import("input_runtime.zig");
const input_map = @import("engine").input;
const scene_data = @import("scene_data.zig");
const updater = @import("updater.zig");
const flight_helmet = "assets/external/FlightHelmet/glTF/FlightHelmet.gltf";
const png = @import("png.zig");
const log = core.log;
const profiler = core.profiler;
const ns_per_second: u64 = 1_000_000_000;
const max_sim_steps: u32 = 8;

const Model = struct {
    path: []const u8,
    two_sided: bool = false,
    fbx_exclude_node_prefix: ?[]const u8 = null,
};

const Options = struct {
    headless: bool = false,
    scene: renderer.SceneKind = .triangle,
    models: []const Model = &.{},
    assets: asset.SceneOptions = .{},
    camera: viewer.Options = .{},
    debug_view: renderer.render_scene.DebugView = .shaded,
    tone_map: renderer.render_scene.ToneMap = .agx,
    upscaler: renderer.render_scene.Upscaler = .taa,
    upscaler_quality: renderer.render_scene.UpscalerQuality = .quality,
    sharpness: f32 = 0.72,
    rt_mode: renderer.render_scene.RtMode = .auto,
    ev100: f32 = 14,
    debug_lines: bool = false,
    ui_demo: bool = false,
    game_dll: ?[]const u8 = null,
    extent: rhi.Extent2D = headless.extent,
    frames: ?u64 = null,
    exposure: ?renderer.render_scene.Exposure = null,
    ev100_explicit: bool = false,
    exposure_compensation: f32 = 0,
    sun_elevation: f32 = 45,
    sun_azimuth: f32 = -35,
    shadow_distance: f32 = 80,
    metrics_out: ?[]const u8 = null,
    gpu_info: ?[]const u8 = null,
    screenshot: ?[]const u8 = null,
    gpu_test: bool = false,
    gpu_test_sky: bool = false,
    rg_async: rg.AsyncCompute = .auto,
    rg_no_alias: bool = false,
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
    record_input: ?[]const u8 = null,
    replay_input: ?[]const u8 = null,
    show_version: bool = false,
    check_update: bool = false,
    apply_update: bool = false,
    relaunch_after_update: bool = false,
    no_update_check: bool = false,
    hub_mode: bool = app_options.default_hub,
    hub_home: ?[]const u8 = null,
    project_dir: ?[]const u8 = null,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    return run(init.args) catch |err| {
        log.write(.err, .app, .{ .event = .run_failed, .reason = err });
        return 1;
    };
}

fn parseOptions(iter: *std.process.Args.Iterator, allocator: std.mem.Allocator) !Options {
    _ = iter.skip();

    var opts: Options = .{};
    var models: std.ArrayList(Model) = .empty;
    var texture_dirs: std.ArrayList([]const u8) = .empty;
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--headless")) {
            opts.headless = true;
        } else if (std.mem.eql(u8, arg, "--scene")) {
            const value = iter.next() orelse return error.MissingScene;
            opts.scene = std.meta.stringToEnum(renderer.SceneKind, value) orelse return error.InvalidScene;
        } else if (std.mem.eql(u8, arg, "--model")) {
            const value = iter.next() orelse return error.MissingModelPath;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingModelPath;
            try models.append(allocator, .{ .path = value });
        } else if (std.mem.eql(u8, arg, "--two-sided")) {
            if (models.items.len == 0) return error.TwoSidedRequiresModelPath;
            models.items[models.items.len - 1].two_sided = true;
        } else if (std.mem.eql(u8, arg, "--texture-dir")) {
            const value = iter.next() orelse return error.MissingTextureDirectory;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingTextureDirectory;
            try texture_dirs.append(allocator, value);
        } else if (std.mem.eql(u8, arg, "--asset-cache")) {
            const value = iter.next() orelse return error.MissingAssetCacheDirectory;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingAssetCacheDirectory;
            opts.assets.cache_dir = value;
        } else if (std.mem.eql(u8, arg, "--compress")) {
            const value = iter.next() orelse return error.MissingCompression;
            opts.assets.compress = std.meta.stringToEnum(asset.texture.Compression, value) orelse return error.InvalidCompression;
        } else if (std.mem.eql(u8, arg, "--texture-max-size")) {
            opts.assets.max_texture_size = try std.fmt.parseUnsigned(u32, iter.next() orelse return error.MissingTextureMaxSize, 10);
        } else if (std.mem.eql(u8, arg, "--camera-index")) {
            opts.camera.index = try std.fmt.parseUnsigned(usize, iter.next() orelse return error.MissingCameraIndex, 10);
        } else if (std.mem.eql(u8, arg, "--camera-eye")) {
            opts.camera.eye = try viewer.parsePosition(iter.next() orelse return error.MissingCameraEye);
        } else if (std.mem.eql(u8, arg, "--camera-target")) {
            opts.camera.target = try viewer.parsePosition(iter.next() orelse return error.MissingCameraTarget);
        } else if (std.mem.eql(u8, arg, "--camera-fov")) {
            const fov = try viewer.parseFinite(iter.next() orelse return error.MissingCameraFov);
            if (fov <= 0 or fov >= 179) return error.InvalidCameraFov;
            opts.camera.fov = fov;
        } else if (std.mem.eql(u8, arg, "--sun-elevation")) {
            opts.sun_elevation = try viewer.parseFinite(iter.next() orelse return error.MissingSunElevation);
            if (@abs(opts.sun_elevation) > 90) return error.InvalidSunElevation;
        } else if (std.mem.eql(u8, arg, "--sun-azimuth")) {
            opts.sun_azimuth = @mod(try viewer.parseFinite(iter.next() orelse return error.MissingSunAzimuth), 360);
        } else if (std.mem.eql(u8, arg, "--shadow-distance")) {
            opts.shadow_distance = try viewer.parseFinite(iter.next() orelse return error.MissingShadowDistance);
            if (opts.shadow_distance <= 0) return error.InvalidShadowDistance;
        } else if (std.mem.eql(u8, arg, "--exposure")) {
            opts.exposure = std.meta.stringToEnum(renderer.render_scene.Exposure, iter.next() orelse return error.MissingExposure) orelse return error.InvalidExposure;
        } else if (std.mem.eql(u8, arg, "--exposure-compensation")) {
            opts.exposure_compensation = try viewer.parseFinite(iter.next() orelse return error.MissingExposureCompensation);
            if (@abs(opts.exposure_compensation) > 16) return error.InvalidExposureCompensation;
        } else if (std.mem.eql(u8, arg, "--ev100")) {
            opts.ev100 = try viewer.parseFinite(iter.next() orelse return error.MissingEv100);
            opts.ev100_explicit = true;
            if (opts.ev100 < -24 or opts.ev100 > 32) return error.InvalidEv100;
        } else if (std.mem.eql(u8, arg, "--tone-map")) {
            const value = iter.next() orelse return error.MissingToneMap;
            opts.tone_map = std.meta.stringToEnum(renderer.render_scene.ToneMap, value) orelse return error.InvalidToneMap;
        } else if (std.mem.eql(u8, arg, "--upscaler")) {
            const value = iter.next() orelse return error.MissingUpscaler;
            opts.upscaler = std.meta.stringToEnum(renderer.render_scene.Upscaler, value) orelse return error.InvalidUpscaler;
        } else if (std.mem.eql(u8, arg, "--upscaler-quality")) {
            const value = iter.next() orelse return error.MissingUpscalerQuality;
            opts.upscaler_quality = std.meta.stringToEnum(renderer.render_scene.UpscalerQuality, value) orelse return error.InvalidUpscalerQuality;
        } else if (std.mem.eql(u8, arg, "--sharpness")) {
            opts.sharpness = try viewer.parseFinite(iter.next() orelse return error.MissingSharpness);
            if (opts.sharpness < 0 or opts.sharpness > 1) return error.InvalidSharpness;
        } else if (std.mem.eql(u8, arg, "--rt-mode")) {
            const value = iter.next() orelse return error.MissingRtMode;
            opts.rt_mode = std.meta.stringToEnum(renderer.render_scene.RtMode, value) orelse return error.InvalidRtMode;
        } else if (std.mem.eql(u8, arg, "--debug-view")) {
            const value = iter.next() orelse return error.MissingDebugView;
            opts.debug_view = std.meta.stringToEnum(renderer.render_scene.DebugView, value) orelse return error.InvalidDebugView;
        } else if (std.mem.eql(u8, arg, "--debug-lines")) {
            opts.debug_lines = true;
        } else if (std.mem.eql(u8, arg, "--ui-demo")) {
            opts.ui_demo = true;
        } else if (std.mem.eql(u8, arg, "--game-dll")) {
            opts.game_dll = iter.next() orelse return error.MissingGameDllPath;
        } else if (std.mem.eql(u8, arg, "--width")) {
            opts.extent.width = try std.fmt.parseUnsigned(u32, iter.next() orelse return error.MissingWidth, 10);
        } else if (std.mem.eql(u8, arg, "--height")) {
            opts.extent.height = try std.fmt.parseUnsigned(u32, iter.next() orelse return error.MissingHeight, 10);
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
        } else if (std.mem.eql(u8, arg, "--rg-async")) {
            const value = iter.next() orelse return error.MissingGraphAsyncMode;
            opts.rg_async = std.meta.stringToEnum(rg.AsyncCompute, value) orelse return error.InvalidGraphAsyncMode;
        } else if (std.mem.eql(u8, arg, "--rg-no-alias")) {
            opts.rg_no_alias = true;
        } else if (std.mem.eql(u8, arg, "--rg-paranoid")) {
            opts.rg_paranoid = true;
        } else if (std.mem.eql(u8, arg, "--rg-dump")) {
            const value = iter.next() orelse return error.MissingGraphDumpPath;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingGraphDumpPath;
            opts.rg_dump = value;
        } else if (std.mem.eql(u8, arg, "--gpu-test")) {
            opts.gpu_test = true;
        } else if (std.mem.eql(u8, arg, "--gpu-test-sky")) {
            opts.gpu_test_sky = true;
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
        } else if (std.mem.eql(u8, arg, "--record-input")) {
            opts.record_input = iter.next() orelse return error.MissingInputPath;
        } else if (std.mem.eql(u8, arg, "--replay-input")) {
            opts.replay_input = iter.next() orelse return error.MissingInputPath;
        } else if (std.mem.eql(u8, arg, "--sim-hz")) {
            const value = iter.next() orelse return error.MissingSimulationRate;
            opts.sim_hz = try std.fmt.parseUnsigned(u32, value, 10);
            if (opts.sim_hz == 0) return error.InvalidSimulationRate;
        } else if (std.mem.eql(u8, arg, "--fps-cap")) {
            const value = iter.next() orelse return error.MissingFrameRateCap;
            opts.fps_cap = try std.fmt.parseUnsigned(u32, value, 10);
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            opts.show_version = true;
        } else if (std.mem.eql(u8, arg, "--check-update")) {
            opts.check_update = true;
        } else if (std.mem.eql(u8, arg, "--update")) {
            opts.apply_update = true;
        } else if (std.mem.eql(u8, arg, "--relaunch")) {
            opts.relaunch_after_update = true;
        } else if (std.mem.eql(u8, arg, "--no-update-check")) {
            opts.no_update_check = true;
        } else if (std.mem.eql(u8, arg, "--hub")) {
            opts.hub_mode = true;
        } else if (std.mem.eql(u8, arg, "--no-hub")) {
            opts.hub_mode = false;
        } else if (std.mem.eql(u8, arg, "--hub-home")) {
            const value = iter.next() orelse return error.MissingHubHome;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingHubHome;
            opts.hub_home = value;
        } else if (std.mem.eql(u8, arg, "--project")) {
            const value = iter.next() orelse return error.MissingProjectPath;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingProjectPath;
            opts.project_dir = value;
            opts.hub_mode = false;
        } else {
            return error.UnknownArgument;
        }
    }
    if (opts.project_dir != null and !opts.hub_mode) {
        if (ui.hub.store_mod.loadProjectManifest(allocator, opts.project_dir.?)) |manifest| {
            if (opts.scene == .triangle and models.items.len == 0) {
                if (manifest.template == .model_viewer and manifest.model_path.len > 0) {
                    const dup_model = try allocator.dupe(u8, manifest.model_path.slice());
                    try models.append(allocator, .{ .path = dup_model });
                    opts.scene = .model;
                } else {
                    opts.scene = std.meta.stringToEnum(renderer.SceneKind, manifest.template.sceneArg()) orelse .spheres;
                }
            }
            if (opts.rt_mode == .auto) {
                opts.rt_mode = switch (manifest.rt_mode) {
                    .auto => .auto,
                    .rtx => .rtx,
                    .gtx => .gtx,
                };
            }
            if (opts.upscaler == .taa) {
                opts.upscaler = switch (manifest.upscaler) {
                    .taa => .taa,
                    .dlaa => .dlaa,
                    .off => .off,
                };
            }
        } else |_| {}
    }
    if (opts.hub_mode) {
        opts.scene = .triangle;
        opts.ui_demo = false;
    }
    if (opts.record_input != null and opts.replay_input != null) return error.ConflictingInputModes;
    if ((opts.record_input != null and opts.record_input.?.len == 0) or
        (opts.replay_input != null and opts.replay_input.?.len == 0)) return error.MissingInputPath;
    opts.models = models.items;
    opts.assets.texture_search_dirs = texture_dirs.items;
    if (opts.gpu_test_shader_reload and (!opts.headless or opts.scene != .triangle or
        opts.shader_dir == null or opts.gpu_info != null or opts.frames == 0))
        return error.ShaderReloadTestRequiresHeadlessTriangleAndShaderDirectory;
    if (opts.extent.width == 0 or opts.extent.height == 0) return error.InvalidExtent;
    if (opts.gpu_test and (opts.extent.width != headless.extent.width or opts.extent.height != headless.extent.height))
        return error.GpuTestRequiresGoldenExtent;
    if (opts.scene == .model and opts.models.len == 0 and !opts.gpu_test) return error.MissingModelPath;
    if (opts.models.len != 0 and opts.scene != .model) return error.ModelSceneRequired;
    if (opts.gpu_test and !opts.headless) return error.HeadlessRenderingRequired;
    if (opts.gpu_test_sky and (!opts.headless or opts.scene != .spheres or opts.gpu_test))
        return error.SkyTestRequiresHeadlessSpheres;
    if (opts.screenshot != null or opts.gpu_test or opts.gpu_test_sky or opts.smoke_gpu or opts.rg_dump != null) {
        if (opts.gpu_info != null) return error.RenderingRequired;
        if (opts.frames == 0) return error.NoScreenshotFrame;
    }
    if ((opts.gpu_test or opts.gpu_test_sky or opts.gpu_test_shader_reload or opts.smoke_gpu) and !rhi.validation_enabled) return error.GpuTestRequiresValidation;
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
    const opts = parseOptions(&iter, allocator) catch |err| {
        log.write(.err, .app, .{
            .event = .invalid_arguments,
            .reason = err,
            .usage = "kestrel [--gpu-info PATH] [--headless] [--scene triangle|cubes|graph10|spheres|model] [--model PATH [--two-sided]]... [--texture-dir DIR]... [--asset-cache DIR] [--compress bc|none] [--texture-max-size N] [--camera-index N] [--camera-eye X,Y,Z] [--camera-target X,Y,Z] [--camera-fov DEG] [--exposure auto|manual] [--exposure-compensation EV] [--ev100 EV] [--sun-elevation DEG --sun-azimuth DEG] [--shadow-distance METERS] [--tone-map agx|aces] [--rt-mode auto|rtx|gtx] [--debug-view NAME] [--debug-lines] [--width W --height H] [--rg-async auto|on|off] [--rg-no-alias] [--rg-paranoid] [--rg-dump PATH] [--frames N] [--metrics-out DIR] [--screenshot PATH] [--present-mode mailbox|immediate|fifo] [--check-zero-alloc] [--check-no-sync-pipeline] [--shader-dir DIR] [--shader-debug-printf] [--record-input PATH] [--replay-input PATH] [--sim-hz N] [--fps-cap N]",
        });
        return 1;
    };

    if (opts.show_version) {
        var out_buf: [256]u8 = undefined;
        const app_name = if (app_options.default_hub) "Kestrel Hub" else "Kestrel";
        const line = try std.fmt.bufPrint(&out_buf, "{s} v{s} ({s})\n", .{ app_name, app_options.version, app_options.release_repo });
        platform.console.write(line);
        return 0;
    }
    if (opts.check_update or opts.apply_update) {
        updater.cleanupOldBinary();
        return runCliUpdate(allocator, opts.apply_update, opts.relaunch_after_update);
    }

    if (opts.gpu_test and opts.scene == .model and opts.models.len == 0) {
        const fixture = platform.file.File.openRead(flight_helmet) catch |err| {
            if (err != error.FileNotFound) return err;
            log.write(.info, .app, .{ .event = .flight_helmet_skipped, .path = flight_helmet });
            return 0;
        };
        fixture.close();
    }
    const window: ?platform.window.Window = if (opts.headless or opts.gpu_info != null) null else try platform.window.Window.create(.{
        .title = if (opts.hub_mode)
            std.unicode.utf8ToUtf16LeStringLiteral("Kestrel Hub")
        else
            std.unicode.utf8ToUtf16LeStringLiteral("Kestrel"),
        .client_size = if (opts.hub_mode) .{ .width = 1280, .height = 800 } else .{ .width = 1280, .height = 720 },
    });
    defer if (window) |win| win.destroy();
    var bg_updater: updater.BackgroundUpdater = .{};
    defer bg_updater.deinit();
    if (!opts.headless and opts.gpu_info == null and !opts.no_update_check) {
        updater.cleanupOldBinary();
        bg_updater.startCheck();
    }
    var restart_requested = false;

    const gpu = try rhi.initWithOptions(if (window) |win| win.nativeHandle() else null, .{ .shader_debug_printf = opts.shader_debug_printf });
    var golden_update: ?[64]u8 = null;
    const run_result = result: {
        defer rhi.deinit();
        if (opts.gpu_info) |path| break :result writeGpuInfo(path, gpu);
        if ((opts.gpu_test or opts.gpu_test_sky or opts.gpu_test_shader_reload or opts.smoke_gpu) and !rhi.synchronizationValidationEnabled())
            break :result error.SynchronizationValidationUnavailable;
        break :result runFrames(opts, window, gpu, &persistent_arena, &counting, &golden_update, &bg_updater, &restart_requested);
    };
    const counts = rhi.validationCounts();
    log.write(.info, .vulkan, .{ .event = .validation_summary, .errors = counts.errors, .warnings = counts.warnings, .info = counts.info });
    const status = try run_result;
    if (counts.errors != 0 or ((opts.gpu_test or opts.gpu_test_sky or opts.gpu_test_shader_reload or opts.smoke_gpu) and counts.warnings != 0)) return 1;
    if (restart_requested) {
        bg_updater.deinit();
        try updater.relaunchSelf();
        return 0;
    }
    if (opts.gpu_test and status == 0) {
        if (golden_update) |hash| {
            const file = try platform.file.File.create(switch (opts.scene) {
                .triangle => "tests/golden/triangle_256.hash",
                .cubes => "tests/golden/cubes_256.hash",
                .spheres => "tests/golden/spheres_256.hash",
                .graph10, .model => unreachable,
            });
            defer file.close();
            try file.writeAll(&hash);
            try file.writeAll("\n");
        }
        log.write(.info, .app, .{ .event = .gpu_test_passed, .pixels = headless.pixel_count });
    }
    return status;
}

fn launchKestrelHub() void {
    var cur_buf: [512]u8 = undefined;
    const cur_exe = platform.process.currentExecutablePath(&cur_buf) catch return;
    if (ui.hub.store_mod.parentDir(cur_exe)) |pdir| {
        var hub_buf: [544]u8 = undefined;
        if (std.fmt.bufPrint(&hub_buf, "{s}\\kestrel-hub.exe", .{pdir})) |hub_exe| {
            if (platform.file.exists(hub_exe)) {
                platform.process.spawnDetached(&.{hub_exe}) catch {};
                return;
            }
        } else |_| {}
    }
    platform.process.spawnDetached(&.{ cur_exe, "--hub" }) catch {};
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

fn runCliUpdate(allocator: std.mem.Allocator, do_apply: bool, relaunch: bool) !u8 {
    var msg_buf: [512]u8 = undefined;
    const res = updater.checkLatest(allocator, 10_000) catch |err| {
        const line = try std.fmt.bufPrint(&msg_buf, "Kestrel v{s}: update check failed ({s})\n", .{ app_options.version, @errorName(err) });
        platform.console.write(line);
        return if (err == error.NoReleasesPublished) 0 else 1;
    };
    if (res.outcome == .up_to_date) {
        const line = try std.fmt.bufPrint(&msg_buf, "Kestrel v{s} is up to date (latest: {s}).\n", .{ app_options.version, res.release.tagSlice() });
        platform.console.write(line);
        return 0;
    }
    const avail = try std.fmt.bufPrint(&msg_buf, "Update available: v{s} -> {s}\n", .{ app_options.version, res.release.tagSlice() });
    platform.console.write(avail);
    if (!do_apply) {
        platform.console.write("Run `kestrel --update` to download, verify SHA-256, and install automatically.\n");
        return 0;
    }
    var prog: platform.http.Progress = .{};
    updater.applyUpdate(allocator, &res.release, &prog) catch |err| {
        const line = try std.fmt.bufPrint(&msg_buf, "Update failed: {s}\n", .{@errorName(err)});
        platform.console.write(line);
        return 1;
    };
    const done = try std.fmt.bufPrint(&msg_buf, "Updated Kestrel to {s} (SHA-256 verified).\n", .{res.release.tagSlice()});
    platform.console.write(done);
    if (relaunch) {
        try updater.relaunchSelf();
    }
    return 0;
}

fn runFrames(opts: Options, window: ?platform.window.Window, gpu: rhi.GpuInfo, persistent: *core.memory.Arena, counting: *core.memory.CountingAllocator, golden_update: *?[64]u8, bg_updater: *updater.BackgroundUpdater, restart_requested: *bool) !u8 {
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
    var fly: viewer.Fly = undefined;
    var view: renderer.render_scene.View = undefined;
    var pass = if (opts.scene.isPbr())
        try loadRenderScene(opts, persistent, pipelines, format, &fly, &view)
    else
        try renderer.Scene.init(opts.scene, pipelines);
    defer pass.retire() catch {};
    const scene_label: []const u8 = if (opts.project_dir) |pdir|
        ui.hub.store_mod.pathBasename(pdir)
    else if (opts.scene == .model and opts.models.len > 0)
        std.fs.path.basename(opts.models[0].path)
    else
        @tagName(opts.scene);
    var ui_scratch = try core.memory.Arena.init(16 * 1024 * 1024);
    defer ui_scratch.deinit() catch {};
    var ui_overlay: ?ui.editor.KestrelEditor = if (opts.ui_demo and !opts.hub_mode)
        try ui.editor.KestrelEditor.init(persistent, &ui_scratch, pipelines, scene_label)
    else
        null;
    defer if (ui_overlay) |*overlay| overlay.retire();

    var hub_overlay: ?ui.hub.KestrelHub = if (opts.hub_mode)
        try ui.hub.KestrelHub.init(
            persistent,
            &ui_scratch,
            pipelines,
            opts.hub_home,
            app_options.version,
            app_options.release_repo,
            !opts.headless and !opts.no_update_check,
        )
    else
        null;
    defer if (hub_overlay) |*hub| hub.retire();

    var script_host = try engine.script.ScriptHost.init(persistent, 16 * 1024);
    defer script_host.shutdown();
    if (ui_overlay) |*ov| script_host.attachRuntime(&ov.runtime);
    if (opts.game_dll) |dll_path| {
        script_host.loadDll(dll_path, "zig-out/bin") catch |err| {
            log.write(.err, .app, .{ .event = .script_load_failed, .reason = err });
        };
    }
    var script_ticks: u64 = 0;
    var dropped_files: u32 = 0;
    var last_frame_ns: u64 = 16_666_667;
    var last_cpu_ms: f64 = 0;
    var live_vram_mb: f64 = 0;
    if (rhi.memoryStats()) |mem| {
        var total_bytes: u64 = 0;
        for (mem.heaps[0..mem.heap_count]) |heap| {
            if (heap.device_local) total_bytes += heap.occupied_bytes;
        }
        live_vram_mb = @as(f64, @floatFromInt(total_bytes)) / (1024.0 * 1024.0);
    } else |_| {}

    var graph: renderer.FrameGraph = .{};
    defer graph.retire() catch {};
    if (ui_overlay) |*overlay| graph.overlay = overlay.hook();
    if (hub_overlay) |*hub| graph.overlay = hub.hook();
    // The graph10 glow workload is faster on graphics on the RTX 2080. Keep the dedicated
    // compute path available for diagnostics, and leave the tier default for other scenes.
    graph.graph.async_compute = if (opts.scene == .graph10 and opts.rg_async == .auto) .off else opts.rg_async;
    graph.graph.aliasing = !opts.rg_no_alias;
    graph.graph.paranoid = opts.rg_paranoid;
    var gpu_timings: ?rg.GpuTimings = if (opts.metrics_out != null or opts.ui_demo) try .init(allocator, core.metrics.default_capacity) else null;
    defer if (gpu_timings) |*timings| timings.deinit(allocator);
    if (gpu_timings) |*timings| graph.graph.timings = timings;
    var offscreen: ?headless.Offscreen = if (opts.headless) try .init(opts.extent) else null;
    var on_screen: windowed.Windowed = .{};
    if (window) |win| {
        if (try on_screen.configure(win.clientSize(), opts.present_mode, opts.screenshot != null)) |extent|
            try on_screen.prepare(&pass, &graph, extent, format);
    } else if (offscreen) |*target| {
        try target.prepare(&pass, &graph);
    }
    if (opts.scene == .model) {
        const memory = try rhi.memoryStats();
        for (memory.heaps[0..memory.heap_count], 0..) |heap, index| {
            if (heap.occupied_bytes == 0) continue;
            log.write(.info, .vulkan, .{
                .event = .model_gpu_memory,
                .heap = index,
                .device_local = heap.device_local,
                .buffer_bytes = heap.buffer_bytes,
                .image_bytes = heap.image_bytes,
            });
        }
    }
    const fps_cap = opts.fps_cap orelse if (opts.headless) @as(u32, 0) else 250;
    const frame_budget_ns = if (fps_cap == 0) 0 else (ns_per_second + fps_cap - 1) / fps_cap;
    if (frame_budget_ns != 0) platform.time.initSleep();
    defer if (frame_budget_ns != 0) platform.time.deinitSleep();

    log.write(.info, .app, .{ .event = .startup, .headless = opts.headless });
    var input = try input_runtime.Runtime.init(opts.record_input, opts.replay_input, opts.sim_hz, window != null);
    defer input.deinit();
    var bindings = try viewer.defaultBindings();
    const frame_limit: ?u64 = opts.frames orelse input.frame_count orelse if (opts.headless) @as(?u64, 10) else null;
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
                const esc_blocked = if (hub_overlay) |*hub| hub.hasFocusedInput() else false;
                if (win.shouldClose() or (!esc_blocked and opts.replay_input == null and win.inputState().keys[platform.input.escape_key].pressed != 0)) break :frame true;
            }

            const measured_ns = platform.time.ticksToNs(start - (previous_start orelse start));
            previous_start = start;
            const raw_input = if (window) |win| win.inputState() else platform.input.InputState{};
            const packet = (try input.next(raw_input, measured_ns)) orelse break :frame true;
            const elapsed_ns = packet.elapsed_ns;
            bindings.beginFrame(&packet.sample);
            if ((window != null or opts.replay_input != null) and opts.scene.isPbr()) {
                const seconds = @as(f32, @floatFromInt(elapsed_ns)) / @as(f32, ns_per_second);
                fly.update(&bindings, @min(seconds, 0.1));
                view.camera = fly.camera;
                updateViewer(&view, &packet.sample);
            }
            const step = advanceSimulation(remainder, elapsed_ns, opts.sim_hz);
            remainder = step.remainder;
            {
                const sim_zone = profiler.zone("Simulation");
                defer sim_zone.end();
                const run_sim = if (ui_overlay) |*ov| blk: {
                    if (ov.step_requested) {
                        ov.step_requested = false;
                        break :blk true;
                    }
                    break :blk ov.runtime.mode == .play;
                } else true;
                for (0..step.count) |_| {
                    simulate(sim_step_seconds);
                    if (run_sim) {
                        if (ui_overlay) |*ov| ov.runtime.fixedUpdate(@floatCast(sim_step_seconds));
                        script_host.fixedUpdate(@floatCast(sim_step_seconds));
                        script_ticks += 1;
                    }
                }
                if (run_sim) {
                    script_host.update(@as(f32, @floatCast(@as(f64, @floatFromInt(elapsed_ns)) / ns_per_second)));
                }
            }
            if (ui_overlay) |*overlay| {
                if (window) |win| {
                    var drop_path_buf: [platform.drop.max_path_bytes]u8 = undefined;
                    while (win.popDroppedFile(&drop_path_buf)) |dropped| {
                        ui_scratch.reset();
                        _ = ui.drop_bridge.handleDroppedPath(
                            &overlay.doc,
                            &ui_scratch,
                            .none,
                            dropped.path,
                            .{ dropped.x, dropped.y },
                            ui.model.invalid_slot,
                            .{ 256, 256 },
                        ) catch {};
                        dropped_files += 1;
                    }
                }
                const rg_stats = graph.stats();
                const fps_val = if (last_frame_ns > 0) @as(f64, ns_per_second) / @as(f64, @floatFromInt(last_frame_ns)) else 0.0;
                const live_gpu_ms = if (gpu_timings) |*t| (if (t.summarizeFrames()) |fs| fs.p50_ms else 0.0) else 0.0;
                const ui_extent: rhi.Extent2D = if (window) |win| blk: {
                    const cs = win.clientSize();
                    break :blk .{ .width = cs.width, .height = cs.height };
                } else opts.extent;
                const cursor = if (window) |win| win.cursorClientPos() else platform.window.Window.CursorPos{ .x = -1, .y = -1 };
                const in_state = if (window) |win| win.inputState() else platform.input.InputState{};
                overlay.update(
                    ui_extent,
                    &view,
                    &graph,
                    .{
                        .scene_name = scene_label,
                        .fps = fps_val,
                        .cpu_ms = last_cpu_ms,
                        .gpu_ms = live_gpu_ms,
                        .vram_mb = live_vram_mb,
                        .rg_hits = rg_stats.hits,
                        .rg_misses = rg_stats.misses,
                        .rg_aliasing = graph.graph.aliasing,
                        .rg_async = graph.graph.async_compute,
                        .script_ticks = script_ticks,
                        .script_reloads = script_host.reload_count,
                        .script_dll_loaded = script_host.dll != null,
                        .dropped_files = dropped_files,
                        .frame_index = drawn,
                        .mouse_x = cursor.x,
                        .mouse_y = cursor.y,
                        .mouse_down = in_state.mouse_buttons[0].down != 0,
                        .mouse_pressed = in_state.mouse_buttons[0].pressed != 0,
                        .mouse_released = in_state.mouse_buttons[0].released != 0,
                        .wheel_y = @floatFromInt(in_state.wheel_vertical),
                        .app_version = app_options.version,
                        .update_status = @intFromEnum(bg_updater.currentStatus()),
                        .update_tag = bg_updater.latestTag(),
                        .update_progress = bg_updater.progressPercent(),
                    },
                );
                if (overlay.update_requested) {
                    overlay.update_requested = false;
                    bg_updater.startDownload();
                }
                if (overlay.restart_requested) {
                    overlay.restart_requested = false;
                    restart_requested.* = true;
                    break :frame true;
                }
                if (overlay.reload_dll_requested) {
                    overlay.reload_dll_requested = false;
                    if (script_host.dll != null) {
                        script_host.reloadDll() catch |err| {
                            overlay.console.pushFmt(.err, "DLL reload failed: {s}", .{@errorName(err)});
                        };
                    }
                }
                if (overlay.hub_requested) {
                    overlay.hub_requested = false;
                    launchKestrelHub();
                }
            }
            if (hub_overlay) |*hub| {
                if (window) |win| {
                    var drop_path_buf: [platform.drop.max_path_bytes]u8 = undefined;
                    while (win.popDroppedFile(&drop_path_buf)) |dropped| {
                        hub.handleDroppedPath(dropped.path);
                    }
                }
                const fps_val = if (last_frame_ns > 0) @as(f64, ns_per_second) / @as(f64, @floatFromInt(last_frame_ns)) else 0.0;
                const ui_extent: rhi.Extent2D = if (window) |win| blk: {
                    const cs = win.clientSize();
                    break :blk .{ .width = cs.width, .height = cs.height };
                } else opts.extent;
                const cursor = if (window) |win| win.cursorClientPos() else platform.window.Window.CursorPos{ .x = -1, .y = -1 };
                const in_state = if (window) |win| win.inputState() else platform.input.InputState{};
                var chars: [32]u32 = @splat(0);
                const char_count: u8 = if (window) |win| win.typedChars(&chars) else 0;
                const ctrl_down = in_state.keys[0x11].down != 0 or in_state.keys[0xA2].down != 0 or in_state.keys[0xA3].down != 0;
                var ctrl_v = ctrl_down and in_state.keys[0x56].pressed != 0;
                for (chars[0..char_count]) |cp| {
                    if (cp == 0x16) ctrl_v = true;
                }
                var clip_buf: [512]u8 = undefined;
                const paste_text: []const u8 = if (ctrl_v and window != null) window.?.readClipboardUtf8(&clip_buf) else "";
                hub.update(ui_extent, .{
                    .fps = fps_val,
                    .gpu_name = std.mem.sliceTo(&gpu.caps.device_name, 0),
                    .app_version = app_options.version,
                    .update_status = @intFromEnum(bg_updater.currentStatus()),
                    .update_tag = bg_updater.latestTag(),
                    .update_progress = bg_updater.progressPercent(),
                    .input = .{
                        .mouse_x = cursor.x,
                        .mouse_y = cursor.y,
                        .mouse_down = in_state.mouse_buttons[0].down != 0,
                        .mouse_pressed = in_state.mouse_buttons[0].pressed != 0,
                        .mouse_released = in_state.mouse_buttons[0].released != 0,
                        .wheel_y = @floatFromInt(in_state.wheel_vertical),
                        .typed_chars = chars,
                        .typed_count = char_count,
                        .paste_text = paste_text,
                        .ctrl_v_pressed = ctrl_v,
                    },
                });
                if (hub.update_requested) {
                    hub.update_requested = false;
                    bg_updater.startDownload();
                }
                if (hub.restart_requested) {
                    hub.restart_requested = false;
                    restart_requested.* = true;
                    break :frame true;
                }
                if (hub.close_requested) {
                    hub.close_requested = false;
                    break :frame true;
                }
            }
            if (opts.scene.isPbr()) {
                if (ui_overlay) |*overlay| {
                    overlay.runtime.syncMeshPlacements(&pass);
                }
                view.delta_seconds = if (opts.headless) 1.0 / 60.0 else @min(@as(f32, @floatFromInt(elapsed_ns)) / ns_per_second, 0.25);
                pass.updateView(view);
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
        last_frame_ns = frame_ns;
        last_cpu_ms = @as(f64, @floatFromInt(frame_ns)) / 1_000_000.0;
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
    var timing_summaries: [rg.max_passes]rg.GpuTimings.Summary = undefined;
    const gpu_passes = if (gpu_timings) |*timings| try timings.summarize(&timing_summaries) else &.{};
    const gpu_frame = if (gpu_timings) |*timings| timings.summarizeFrames() else null;
    graph.graph.timings = null;
    const graph_stats = graph.stats();
    const gpu_memory = if (opts.metrics_out != null) try rhi.memoryStats() else null;
    if (offscreen) |*target| {
        if (opts.screenshot != null or opts.gpu_test or opts.gpu_test_sky) {
            const pixels = try allocator.alloc(u8, @as(usize, opts.extent.width) * opts.extent.height * headless.pixel_size);
            defer allocator.free(pixels);
            try target.readback(pixels, opts.rg_paranoid);
            if (opts.gpu_test and opts.scene == .graph10) {
                var comparison = try headless.Offscreen.init(opts.extent);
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
            } else if ((opts.gpu_test or opts.smoke_gpu) and opts.scene == .model) {
                _ = try verifyScenePixels(pixels);
            } else if (opts.gpu_test) {
                const hash = switch (opts.scene) {
                    .triangle => try headless.verifyPixels(pixels),
                    .cubes => headless.pixelHash(pixels),
                    .spheres => try verifyScenePixels(pixels),
                    .graph10, .model => unreachable,
                };
                if (app_options.update_golden) {
                    golden_update.* = hash;
                } else {
                    const expected = std.mem.trim(u8, switch (opts.scene) {
                        .triangle => @embedFile("triangle_golden"),
                        .cubes => @embedFile("cubes_golden"),
                        .spheres => @embedFile("spheres_golden"),
                        .graph10, .model => unreachable,
                    }, " \t\r\n");
                    if (!std.mem.eql(u8, &hash, expected)) {
                        log.write(.err, .app, .{ .event = .golden_hash_mismatch, .scene = opts.scene, .expected = expected, .actual = &hash });
                        return error.GoldenHashMismatch;
                    }
                }
            }
            if (opts.screenshot) |path| try png.write(path, opts.extent.width, opts.extent.height, pixels);
            if (opts.gpu_test_sky) {
                const image_check = headless.verifySkyPixels(pixels, opts.extent);
                const lut_check = pass.verifyAtmosphere();
                try image_check;
                try lut_check;
            }
        }
        try target.retire();
        if (opts.gpu_test) switch (opts.scene) {
            .triangle => try headless.verifyDeferredDestruction(&pass),
            .cubes => try headless.verifyBindingRetirement(),
            .spheres => {
                try headless.verifyBcUploads();
                try pass.verifyAtmosphere();
            },
            .graph10, .model => {},
        };
    } else {
        if (opts.screenshot) |path| try on_screen.writeScreenshot(allocator, path, format);
        try on_screen.retire();
    }
    const pipeline_stats = rhi.pipelineStats();
    if (opts.metrics_out) |dir| try metrics.writeOutput(dir, opts.headless, .{
        .scene = opts.scene,
        .gpu_memory_heaps = gpu_memory.?,
        .rendergraph_compile = graph_stats,
        .pipelines = pipeline_stats,
        .gpu_frame = gpu_frame,
        .gpu_passes = gpu_passes,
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

fn loadRenderScene(opts: Options, persistent: *core.memory.Arena, pipelines: renderer.ShaderPipelines.Handles, format: rhi.Format, fly: *viewer.Fly, view: *renderer.render_scene.View) !renderer.Scene {
    var scratch = try core.memory.Arena.init(if (opts.scene == .model) 32 << 30 else null);
    defer scratch.deinit() catch {};
    const extracted = if (opts.scene == .spheres)
        try scene_data.extract(&scratch, try scene_data.spheres(&scratch))
    else
        try loadModels(&scratch, opts);
    fly.* = try viewer.Fly.init(extracted, opts.scene == .spheres, opts.camera);
    view.* = .{
        .camera = fly.camera,
        .exposure = opts.exposure orelse if (opts.ev100_explicit) .manual else .auto,
        .exposure_compensation = opts.exposure_compensation,
        .sun_elevation = opts.sun_elevation,
        .sun_azimuth = opts.sun_azimuth,
        .shadow_distance = opts.shadow_distance,
        .ev100 = opts.ev100,
        .debug_view = opts.debug_view,
        .tone_map = opts.tone_map,
        .upscaler = opts.upscaler,
        .upscaler_quality = opts.upscaler_quality,
        .sharpness = opts.sharpness,
        .rt_mode = opts.rt_mode,
        .draw_lines = opts.debug_lines,
    };
    const upload_start = platform.time.now();
    const pass = try renderer.Scene.initRenderScene(opts.scene, persistent, &scratch, extracted, view.*, pipelines, format);
    errdefer pass.retire() catch {};
    if (opts.scene == .model) {
        try rhi.waitIdle();
        log.write(.info, .app, .{
            .event = .model_upload,
            .elapsed_ns = platform.time.ticksToNs(platform.time.now() - upload_start),
            .draws = extracted.draws.len,
        });
    }
    return pass;
}

fn loadModels(scratch: *core.memory.Arena, opts: Options) !renderer.render_scene.Data {
    var models: []const Model = if (opts.models.len != 0) opts.models else &.{.{ .path = flight_helmet }};
    var bistro_models: [2]Model = undefined;
    if (models.len == 1 and std.ascii.eqlIgnoreCase(std.fs.path.basename(models[0].path), "BistroExterior.fbx")) {
        // ORCA ships the room in exterior-world coordinates as a sibling asset.
        // Explicit multi-model lists retain their composition and camera order.
        const dir = std.fs.path.dirname(models[0].path) orelse ".";
        const interior_path = try std.fs.path.join(scratch.allocator(), &.{ dir, "BistroInterior.fbx" });
        if (platform.file.File.openRead(interior_path)) |file| {
            file.close();
            bistro_models = .{
                models[0],
                .{
                    .path = interior_path,
                    .two_sided = models[0].two_sided,
                    // The standalone room includes a second storefront for its
                    // own camera. The exterior FBX already supplies those meshes.
                    .fbx_exclude_node_prefix = "Bistro_Research_Exterior_",
                },
            };
            models = &bistro_models;
        } else |err| {
            if (err != error.FileNotFound) return err;
        }
    }
    var options = opts.assets;
    const scheduler = try core.jobs.Scheduler.init(scratch, .{});
    defer scheduler.deinit();
    options.scheduler = scheduler;
    const parts = try scratch.allocSlice(renderer.render_scene.Data, models.len);
    for (models, parts) |model, *part| {
        options.fbx_exclude_node_prefix = model.fbx_exclude_node_prefix;
        const source = try asset.loadScene(scratch, model.path, options);
        if (model.two_sided) {
            for (source.materials) |*material| material.double_sided = 1;
        }
        const timing = source.stats.timings;
        log.write(.info, .app, .{
            .event = .model_loaded,
            .path = model.path,
            .two_sided = model.two_sided,
            .parse_ns = if (asset.sceneFormat(model.path) == .fbx) timing.parse_ns else timing.json_ns,
            .geometry_ns = timing.meshes_ns,
            .texture_ns = timing.image_read_ns + timing.image_process_ns,
            .total_ns = timing.total_ns,
            .cache_hits = source.stats.cache_hits,
            .missing_textures = source.stats.missing_textures.len,
            .triangles = source.triangleCount(),
        });
        part.* = try scene_data.extract(scratch, source);
    }
    return scene_data.merge(scratch, parts);
}

fn updateViewer(view: *renderer.render_scene.View, input: *const input_map.Sample) void {
    for ('0'..'9') |key| {
        if (input.keys[key].pressed != 0) view.debug_view = @fromBackingInt(@intCast(key - '0'));
    }
    if (input.keys['I'].pressed != 0) view.sun_elevation = @min(90, view.sun_elevation + 2);
    if (input.keys['K'].pressed != 0) view.sun_elevation = @max(-90, view.sun_elevation - 2);
    if (input.keys['J'].pressed != 0) view.sun_azimuth = @mod(view.sun_azimuth - 5, 360);
    if (input.keys['U'].pressed != 0) view.sun_azimuth = @mod(view.sun_azimuth + 5, 360);
    if (input.keys['X'].pressed != 0) view.exposure = if (view.exposure == .auto) .manual else .auto;
    if (input.keys['T'].pressed != 0) view.tone_map = switch (view.tone_map) {
        .agx => .agx_punchy,
        .agx_punchy => .tony,
        .tony => .aces,
        .aces => .agx,
    };
    if (input.keys['L'].pressed != 0) view.draw_lines = !view.draw_lines;
    const ev_delta = 0.5 * (@as(f32, @floatFromInt(input.keys[0xbb].pressed)) - @as(f32, @floatFromInt(input.keys[0xbd].pressed)));
    if (view.exposure == .auto) {
        view.exposure_compensation = std.math.clamp(view.exposure_compensation + ev_delta, -16, 16);
    } else {
        view.ev100 = std.math.clamp(view.ev100 + ev_delta, -24, 32);
    }
}

fn verifyScenePixels(pixels: []const u8) ![64]u8 {
    // Center pixels must vary significantly from the top-left background.
    var distinct: usize = 0;
    var offset: usize = 0;
    while (offset < pixels.len) : (offset += 4) {
        const diff = @abs(@as(i16, pixels[offset]) - pixels[0]) +
            @abs(@as(i16, pixels[offset + 1]) - pixels[1]) +
            @abs(@as(i16, pixels[offset + 2]) - pixels[2]);
        distinct += @intFromBool(diff > 15);
    }
    if (distinct < pixels.len / 4 / 50) return error.UniformSceneImage;
    return headless.pixelHash(pixels);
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

test {
    _ = scene_data;
    _ = updater;
}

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
