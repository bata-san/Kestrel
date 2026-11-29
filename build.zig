const std = @import("std");

comptime {
    const expected = std.mem.trim(u8, @embedFile(".zig-version"), "\r\n");
    if (!std.mem.eql(u8, @import("builtin").zig_version_string, expected)) {
        @compileError("Kestrel requires Zig " ++ expected);
    }
}

const shaders = @import("shaders/manifest.zig");
const gpu_types = @import("src/renderer/gpu_types.zig");

const modules = [_]struct { name: []const u8, path: []const u8 }{
    .{ .name = "platform", .path = "src/platform/root.zig" },
    .{ .name = "core", .path = "src/core/root.zig" },
    .{ .name = "bvh", .path = "src/bvh/root.zig" },
    .{ .name = "asset", .path = "src/asset/root.zig" },
    .{ .name = "rhi", .path = "src/rhi/root.zig" },
    .{ .name = "rendergraph", .path = "src/rendergraph/root.zig" },
    .{ .name = "renderer", .path = "src/renderer/root.zig" },
    .{ .name = "engine", .path = "src/engine/root.zig" },
    .{ .name = "ui", .path = "src/ui/root.zig" },
    .{ .name = "app", .path = "src/app/main.zig" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_arch = .x86_64,
        .os_tag = .windows,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 },
    } });
    const optimize = b.standardOptimizeOption(.{});
    const test_step = b.step("test", "Run all module unit tests");
    @import("build/bvh.zig").addTests(b, optimize);
    @import("build/input.zig").addTests(b, optimize);
    @import("build/cook.zig").addTests(b, optimize);
    const build_options = b.addOptions();
    const tracy = b.option(bool, "tracy", "Enable the Tracy client (on-demand)") orelse false;
    build_options.addOption(bool, "tracy", tracy);
    const tracy_build = @import("build/tracy.zig");
    const tracy_lib = if (tracy) tracy_build.client(b, target, optimize) else null;
    tracy_build.addTests(b, target, optimize, build_options, tracy_lib);
    const update_golden = b.option(bool, "update-golden", "Update golden hashes during gpu-test") orelse false;
    const default_version = std.mem.trim(u8, @embedFile("VERSION"), " \t\r\n");
    const app_version = b.option([]const u8, "version", "Embedded Kestrel semantic version (defaults to VERSION)") orelse default_version;
    const release_repo = b.option([]const u8, "release-repo", "GitHub repository owner/name for auto-updates") orelse "bata-san/Kestrel";
    const app_options = b.addOptions();
    app_options.addOption(bool, "update_golden", update_golden);
    app_options.addOption([]const u8, "version", app_version);
    app_options.addOption([]const u8, "release_repo", release_repo);
    app_options.addOption(bool, "default_hub", false);

    const hub_app_options = b.addOptions();
    hub_app_options.addOption(bool, "update_golden", update_golden);
    hub_app_options.addOption([]const u8, "version", app_version);
    hub_app_options.addOption([]const u8, "release_repo", release_repo);
    hub_app_options.addOption(bool, "default_hub", true);
    const shader_step = b.step("shaders", "Compile and validate scene SPIR-V");
    const shader_debug_info = b.option(bool, "shader-debug-info", "Include SPIR-V debug information for RenderDoc") orelse false;
    const shader_reload = b.option(bool, "shader-reload", "Enable development shader hot reload") orelse (optimize == .debug);
    const shader_tool = b.addExecutable(.{ .name = "shader-build", .root_module = b.createModule(.{
        .root_source_file = b.path("src/renderer/shader_build.zig"),
        .target = b.graph.host,
    }) });
    shader_tool.root_module.addAnonymousImport("shader_manifest", .{ .root_source_file = b.path("shaders/manifest.zig") });
    shader_tool.root_module.addAnonymousImport("platform", .{ .root_source_file = b.path("src/platform/root.zig") });
    const manifest_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("shaders/manifest.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(manifest_tests).step);
    const vulkan_options = b.addOptions();
    vulkan_options.addOption(bool, "vk_validation", b.option(bool, "vk-validation", "Enable Vulkan validation") orelse (optimize == .debug));

    const headers = "src/platform/third_party/vulkan-headers";
    const translate_vulkan = b.addTranslateC(.{
        .root_source_file = b.path(headers ++ "/vulkan/vulkan.h"),
        .target = target,
        .optimize = optimize,
    });
    translate_vulkan.addIncludePath(b.path(headers));
    translate_vulkan.defineCMacro("WIN32_LEAN_AND_MEAN", null);
    translate_vulkan.defineCMacro("VK_USE_PLATFORM_WIN32_KHR", null);
    translate_vulkan.defineCMacro("VK_NO_PROTOTYPES", null);
    // This translator cannot parse the bundled Clang AVX-512 BMM intrinsics.
    translate_vulkan.defineCMacro("_AVX512BMMINTRIN_H", null);
    translate_vulkan.defineCMacro("__BMMVLINTRIN_H", null);
    const vulkan_c = translate_vulkan.createModule();
    vulkan_c.link_libc = null; // Require libc headers only during translation.

    // Order modules from lowest to highest. Each module can import only earlier
    // entries. Insert new layers in dependency order before the app entry.
    var built_modules: [modules.len]*std.Build.Module = undefined;
    for (modules, 0..) |entry, index| {
        const module = b.createModule(.{
            .root_source_file = b.path(entry.path),
            .target = target,
            .optimize = optimize,
        });
        for (modules[0..index], built_modules[0..index]) |lower, lower_module| {
            if ((!std.mem.eql(u8, entry.name, "rendergraph") or std.mem.eql(u8, lower.name, "rhi")) and
                (!std.mem.eql(u8, entry.name, "bvh") or std.mem.eql(u8, lower.name, "core")))
                module.addImport(lower.name, lower_module);
        }
        if (std.mem.eql(u8, entry.name, "core")) {
            module.addOptions("build_options", build_options);
            if (tracy_lib) |lib| module.linkLibrary(lib);
        }
        if (std.mem.eql(u8, entry.name, "asset")) addAssetCSources(b, module);
        if (std.mem.eql(u8, entry.name, "ui")) addUiCSources(b, module);
        if (std.mem.eql(u8, entry.name, "engine")) @import("build/jolt.zig").add(b, module);
        if (std.mem.eql(u8, entry.name, "engine")) @import("build/recast.zig").add(b, module);
        if (std.mem.eql(u8, entry.name, "rhi")) {
            module.addImport("vulkan_c", vulkan_c);
            module.addOptions("build_options", vulkan_options);
        }
        if (std.mem.eql(u8, entry.name, "renderer")) addShaders(b, module, shader_step, shader_tool, shader_debug_info, shader_reload);
        if (std.mem.eql(u8, entry.name, "app")) {
            module.addOptions("app_options", app_options);
            if (!update_golden) {
                module.addAnonymousImport("triangle_golden", .{ .root_source_file = b.path("tests/golden/triangle_256.hash") });
                module.addAnonymousImport("spheres_golden", .{ .root_source_file = b.path("tests/golden/spheres_256.hash") });
                module.addAnonymousImport("cubes_golden", .{ .root_source_file = b.path("tests/golden/cubes_256.hash") });
            }
        }
        built_modules[index] = module;

        const unit_tests = b.addTest(.{ .name = entry.name, .root_module = module });
        if (std.mem.eql(u8, entry.name, "renderer") or std.mem.eql(u8, entry.name, "app"))
            unit_tests.step.dependOn(shader_step);
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }

    const executable = b.addExecutable(.{
        .name = "kestrel",
        .root_module = built_modules[modules.len - 1],
    });
    executable.step.dependOn(shader_step);
    b.installArtifact(executable);

    // Dedicated Kestrel Hub executable (opens directly into Kestrel Hub project & version manager)
    const hub_module = b.createModule(.{
        .root_source_file = b.path("src/app/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (modules[0 .. modules.len - 1], built_modules[0 .. modules.len - 1]) |lower, lower_module| {
        hub_module.addImport(lower.name, lower_module);
    }
    hub_module.addOptions("app_options", hub_app_options);
    if (!update_golden) {
        hub_module.addAnonymousImport("triangle_golden", .{ .root_source_file = b.path("tests/golden/triangle_256.hash") });
        hub_module.addAnonymousImport("spheres_golden", .{ .root_source_file = b.path("tests/golden/spheres_256.hash") });
        hub_module.addAnonymousImport("cubes_golden", .{ .root_source_file = b.path("tests/golden/cubes_256.hash") });
    }
    const hub_executable = b.addExecutable(.{
        .name = "kestrel-hub",
        .root_module = hub_module,
    });
    hub_executable.step.dependOn(shader_step);
    b.installArtifact(hub_executable);
    b.installFile("src/platform/third_party/xxhash/LICENSE", "licenses/xxhash.txt");
    b.installFile("src/platform/third_party/nanosvg/LICENSE.txt", "licenses/nanosvg.txt");
    b.installFile("src/platform/third_party/earcut/LICENSE", "licenses/earcut.txt");
    b.installFile("src/platform/third_party/clay/LICENSE.md", "licenses/clay.txt");
    b.installFile("assets/fonts/OFL.txt", "licenses/ibm-plex-sans-jp-ofl.txt");
    b.installFile("assets/fonts/IBMPlexSansJP-Regular.ttf", "assets/fonts/IBMPlexSansJP-Regular.ttf");
    b.installFile("VERSION", "VERSION");

    const game_dll_mod = b.createModule(.{
        .root_source_file = b.path("src/game/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (modules, built_modules) |entry, module| {
        if (std.mem.eql(u8, entry.name, "core") or
            std.mem.eql(u8, entry.name, "platform") or
            std.mem.eql(u8, entry.name, "engine"))
            game_dll_mod.addImport(entry.name, module);
    }
    const game_dll = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "kestrel_game",
        .root_module = game_dll_mod,
    });
    const game_dll_step = b.step("game-dll", "Build the hot-reloadable Zig game/script DLL");
    game_dll_step.dependOn(&b.addInstallArtifact(game_dll, .{}).step);

    const run_step = b.step("run", "Run Kestrel");
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    run_step.dependOn(&run.step);

    const hub_step = b.step("hub", "Run Kestrel Hub (Project & Engine Version Manager)");
    const run_hub = b.addRunArtifact(hub_executable);
    run_hub.addPassthruArgs();
    hub_step.dependOn(&run_hub.step);

    const smoke_step = b.step("smoke", "Check frame allocations and synchronous pipeline creation over 600 headless frames");
    const smoke = b.addRunArtifact(executable);
    smoke.addArgs(&.{ "--headless", "--frames", "600", "--check-zero-alloc", "--check-no-sync-pipeline", "--metrics-out", "zig-out/metrics" });
    smoke_step.dependOn(&smoke.step);

    const gpu_test = b.addRunArtifact(executable);
    gpu_test.addArgs(&.{ "--headless", "--frames", "5", "--gpu-test", "--check-zero-alloc", "--check-no-sync-pipeline" });
    gpu_test.step.dependOn(@import("build/input.zig").addGpuTests(b, executable, built_modules[0], built_modules[1]));
    gpu_test.setCwd(b.path("."));
    gpu_test.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
    const cubes_test = b.addRunArtifact(executable);
    cubes_test.addArgs(&.{ "--headless", "--frames", "5", "--gpu-test", "--scene", "cubes", "--check-zero-alloc", "--check-no-sync-pipeline" });
    cubes_test.setCwd(b.path("."));
    cubes_test.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
    cubes_test.step.dependOn(&gpu_test.step);
    const graph_test = b.addRunArtifact(executable);
    graph_test.addArgs(&.{ "--headless", "--frames", "5", "--gpu-test", "--scene", "graph10", "--check-zero-alloc", "--check-no-sync-pipeline" });
    graph_test.setCwd(b.path("."));
    graph_test.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
    graph_test.step.dependOn(&cubes_test.step);
    const spheres_test = b.addRunArtifact(executable);
    spheres_test.addArgs(&.{ "--headless", "--frames", "5", "--gpu-test", "--scene", "spheres", "--screenshot", "zig-out/spheres-256.png", "--check-zero-alloc", "--check-no-sync-pipeline" });
    spheres_test.setCwd(b.path("."));
    spheres_test.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
    spheres_test.step.dependOn(&graph_test.step);
    const helmet_test = b.addRunArtifact(executable);
    helmet_test.addArgs(&.{ "--headless", "--frames", "5", "--gpu-test", "--scene", "model", "--screenshot", "zig-out/flight-helmet.png", "--check-zero-alloc", "--check-no-sync-pipeline" });
    if (b.option([]const u8, "flight-helmet", "GPU test FlightHelmet glTF path")) |path| helmet_test.addArgs(&.{ "--model", path });
    helmet_test.setCwd(b.path("."));
    helmet_test.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
    helmet_test.step.dependOn(&spheres_test.step);
    const gpu_test_step = b.step("gpu-test", "Verify golden images, graph barriers, deferred destruction, and shader reload on a GPU");
    var last_test = &helmet_test.step;
    // Aim at the bright gradients above the sun, keeping the sun disk out of view.
    const sky_views = [_]struct { elevation: []const u8, azimuth: []const u8, target: []const u8 }{
        .{ .elevation = "45", .azimuth = "80", .target = "1,4.03553,0" },
        .{ .elevation = "5", .azimuth = "82", .target = "1,3.27959,0" },
    };
    for (sky_views) |shot| {
        const sky = b.addRunArtifact(executable);
        sky.setCwd(b.path("."));
        sky.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
        sky.addArgs(&.{ "--headless", "--scene", "spheres", "--gpu-test-sky", "--frames", "5", "--width", "768", "--height", "512" });
        sky.addArgs(&.{ "--camera-eye", "0,3,0", "--camera-target", shot.target, "--camera-fov", "8", "--sun-elevation", shot.elevation, "--sun-azimuth", shot.azimuth });
        sky.addArgs(&.{ "--exposure", "manual", "--ev100", "13", "--check-zero-alloc", "--check-no-sync-pipeline" });
        sky.addArgs(&.{ "--screenshot", b.fmt("zig-out/sky-{s}.png", .{shot.elevation}) });
        sky.step.dependOn(last_test);
        last_test = &sky.step;
    }
    const sponza_dir = b.option([]const u8, "sponza-dir", "Intel New Sponza FBX and texture directory for gpu-test");
    const sponza_cache = b.option([]const u8, "sponza-cache", "New Sponza KTX2 cache directory (defaults to cache next to sponza-dir)");
    if (sponza_dir) |dir| last_test = addSponzaTests(b, executable, dir, sponza_cache, last_test);
    if (shader_reload) {
        const reload_test = b.addRunArtifact(shader_tool);
        reload_test.addArg("reload-test");
        reload_test.addArtifactArg(executable);
        reload_test.setCwd(b.path("."));
        reload_test.step.dependOn(last_test);
        gpu_test_step.dependOn(&reload_test.step);
    } else {
        gpu_test_step.dependOn(last_test);
    }

    // Verification runs headless so it never opens windows on the developer's desktop.
    const smoke_gpu = b.step("smoke-gpu", "Verify 300 headless frames per scene with Vulkan validation (no windows)");
    const headless_gpu = b.addRunArtifact(executable);
    headless_gpu.setCwd(b.path("."));
    headless_gpu.addArgs(&.{ "--smoke-gpu", "--headless", "--frames", "300", "--check-zero-alloc", "--check-no-sync-pipeline", "--metrics-out", "zig-out/metrics-gpu-headless", "--screenshot", "zig-out/triangle-headless.png" });
    const cubes_headless = b.addRunArtifact(executable);
    cubes_headless.setCwd(b.path("."));
    cubes_headless.addArgs(&.{ "--smoke-gpu", "--headless", "--scene", "cubes", "--frames", "300", "--check-zero-alloc", "--check-no-sync-pipeline", "--metrics-out", "zig-out/metrics-cubes-headless", "--screenshot", "zig-out/cubes-headless.png" });
    cubes_headless.step.dependOn(&headless_gpu.step);
    const graph10_headless = b.addRunArtifact(executable);
    graph10_headless.setCwd(b.path("."));
    graph10_headless.addArgs(&.{ "--smoke-gpu", "--headless", "--scene", "graph10", "--frames", "300", "--check-zero-alloc", "--check-no-sync-pipeline", "--metrics-out", "zig-out/metrics-graph10-headless", "--screenshot", "zig-out/graph10-headless.png" });
    graph10_headless.step.dependOn(&cubes_headless.step);
    const spheres_headless = b.addRunArtifact(executable);
    spheres_headless.setCwd(b.path("."));
    spheres_headless.addArgs(&.{ "--smoke-gpu", "--headless", "--scene", "spheres", "--frames", "300", "--check-zero-alloc", "--check-no-sync-pipeline", "--metrics-out", "zig-out/metrics-spheres-headless", "--screenshot", "zig-out/spheres-headless.png" });
    spheres_headless.step.dependOn(&graph10_headless.step);
    smoke_gpu.dependOn(&spheres_headless.step);

    // Swapchain coverage needs a real window; run it only on request.
    const smoke_window = b.step("smoke-window", "Verify 300 windowed frames (opens windows; not part of routine verification)");
    const windowed_gpu = b.addRunArtifact(executable);
    windowed_gpu.setCwd(b.path("."));
    windowed_gpu.addArgs(&.{ "--smoke-gpu", "--frames", "300", "--check-zero-alloc", "--check-no-sync-pipeline", "--metrics-out", "zig-out/metrics-gpu", "--screenshot", "zig-out/triangle.png" });
    const cubes_gpu = b.addRunArtifact(executable);
    cubes_gpu.setCwd(b.path("."));
    cubes_gpu.addArgs(&.{ "--smoke-gpu", "--scene", "cubes", "--frames", "300", "--check-zero-alloc", "--check-no-sync-pipeline", "--metrics-out", "zig-out/metrics-cubes", "--fps-cap", "0", "--screenshot", "zig-out/cubes.png" });
    cubes_gpu.step.dependOn(&windowed_gpu.step);
    smoke_window.dependOn(&cubes_gpu.step);

    @import("build/bvh.zig").addBench(b, target, built_modules[0], built_modules[1], built_modules[2]);

    const bench_jobs_module = b.createModule(.{
        .root_source_file = b.path("src/core/jobs/bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_jobs_module.addImport("platform", built_modules[0]);
    bench_jobs_module.addImport("core", built_modules[1]);
    const bench_jobs_exe = b.addExecutable(.{
        .name = "bench-jobs",
        .root_module = bench_jobs_module,
    });
    const bench_jobs_step = b.step("bench-jobs", "Run job system parallelFor benchmark");
    bench_jobs_step.dependOn(&b.addRunArtifact(bench_jobs_exe).step);

    const bench_ecs_module = b.createModule(.{
        .root_source_file = b.path("src/engine/bench_ecs.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (modules, built_modules) |entry, module| {
        if (std.mem.eql(u8, entry.name, "platform") or std.mem.eql(u8, entry.name, "core") or std.mem.eql(u8, entry.name, "engine")) {
            bench_ecs_module.addImport(entry.name, module);
        }
    }
    const bench_ecs_exe = b.addExecutable(.{
        .name = "bench-ecs",
        .root_module = bench_ecs_module,
    });
    const bench_ecs_step = b.step("bench-ecs", "Run ECS transform hierarchy benchmark (100k entities)");
    bench_ecs_step.dependOn(&b.addRunArtifact(bench_ecs_exe).step);

    const gltf_info_module = b.createModule(.{
        .root_source_file = b.path("src/asset/gltf_info.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (modules, built_modules) |entry, module| {
        if (std.mem.eql(u8, entry.name, "platform") or std.mem.eql(u8, entry.name, "core") or std.mem.eql(u8, entry.name, "asset")) {
            gltf_info_module.addImport(entry.name, module);
        }
    }
    const gltf_info_exe = b.addExecutable(.{
        .name = "gltf-info",
        .root_module = gltf_info_module,
    });
    const gltf_info_run = b.addRunArtifact(gltf_info_exe);
    gltf_info_run.addPassthruArgs();
    b.step("gltf-info", "Load a glTF file and print scene statistics and load timings (-- <path>)").dependOn(&gltf_info_run.step);

    const asset_info_exe = b.addExecutable(.{
        .name = "asset-info",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/asset/asset_info.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    for (modules, built_modules) |entry, module| {
        if (std.mem.eql(u8, entry.name, "platform") or std.mem.eql(u8, entry.name, "core") or std.mem.eql(u8, entry.name, "asset")) {
            asset_info_exe.root_module.addImport(entry.name, module);
        }
    }
    const asset_info_run = b.addRunArtifact(asset_info_exe);
    asset_info_run.addPassthruArgs();
    b.step("asset-info", "Load an FBX or glTF scene and print statistics and load timings (-- <path> [options])").dependOn(&asset_info_run.step);
}

/// ufbx configuration header (next to ufbx.h): no libc, no stdio, allocation only
/// through Kestrel's callbacks, unused features compiled out.
const ufbx_config = "\"kestrel_ufbx_config.h\"";

/// stb_image, MikkTSpace and ufbx, compiled against Kestrel's libc shim (no C runtime is linked).
/// Built as a static library so modules that import `asset` without using it
/// do not pull in the objects (and their references to the Zig-side allocator).
fn addSponzaTests(b: *std.Build, executable: *std.Build.Step.Compile, dir: []const u8, cache_dir: ?[]const u8, previous: *std.Build.Step) *std.Build.Step {
    b.graph.poisonCache();
    const handle = (if (std.Io.Dir.path.isAbsolute(dir))
        std.Io.Dir.openDirAbsolute(b.graph.io, dir, .{})
    else
        b.root.openDir(b.graph.io, dir, .{})) catch |err| switch (err) {
        error.FileNotFound => {
            std.log.info("Skipping optional Intel New Sponza GPU test: directory '{s}' is missing", .{dir});
            return previous;
        },
        else => @panic(b.fmt("Cannot open sponza-dir '{s}': {s}", .{ dir, @errorName(err) })),
    };
    handle.close(b.graph.io);
    const Shot = struct { name: []const u8, eye: []const u8, target: []const u8, fov: []const u8 };
    const shots = [_]Shot{
        .{ .name = "courtyard", .eye = "-11,1.7,0", .target = "4,3,0", .fov = "58" },
        .{ .name = "gallery", .eye = "-9,1.6,-4", .target = "10,2,-4", .fov = "56" },
        .{ .name = "curtains", .eye = "-3,3.2,-2", .target = "0,3,-4", .fov = "57" },
        .{ .name = "overhead", .eye = "-4,10,0", .target = "4,0,0", .fov = "65" },
    };
    const body = b.pathJoin(&.{ dir, "New_Sponza_001_fbx", "New_Sponza_001.fbx" });
    const curtains = b.pathJoin(&.{ dir, "NewSponza_Curtains_FBX", "NewSponza_Curtains_FBX.fbx" });
    const cache = cache_dir orelse b.pathJoin(&.{ dir, "..", "cache" });
    var last = previous;
    for (shots, 0..) |shot, index| {
        const run = b.addRunArtifact(executable);
        run.setCwd(b.path("."));
        run.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
        run.addArgs(&.{ "--headless", "--smoke-gpu", "--scene", "model", "--frames", "8", "--width", "960", "--height", "540", "--check-zero-alloc", "--check-no-sync-pipeline" });
        run.addArgs(&.{ "--model", body, "--model", curtains, "--two-sided", "--compress", "bc", "--asset-cache", cache });
        for ([_][]const u8{ "textures_01", "textures_02", "textures_03", "curtain_textures" }) |folder|
            run.addArgs(&.{ "--texture-dir", b.pathJoin(&.{ dir, folder }) });
        run.addArgs(&.{ "--camera-eye", shot.eye, "--camera-target", shot.target, "--camera-fov", shot.fov, "--shadow-distance", "44" });
        run.addArgs(&.{ "--sun-elevation", "65", "--sun-azimuth", "105", "--screenshot", b.fmt("zig-out/sponza-{s}.png", .{shot.name}) });
        if (index == 0) run.addArgs(&.{ "--metrics-out", "zig-out/metrics-sponza-gpu-test" });
        run.step.dependOn(last);
        last = &run.step;
    }
    return last;
}

fn addAssetCSources(b: *std.Build, asset: *std.Build.Module) void {
    const third_party = "src/platform/third_party";
    const c_module = b.createModule(.{
        .target = asset.resolved_target,
        .optimize = asset.optimize,
        // stb_image relies on behavior UBSan flags (e.g. shifts of negative values).
        .sanitize_c = .off,
    });
    c_module.addIncludePath(b.path(third_party ++ "/libc-shim"));
    c_module.addIncludePath(b.path(third_party ++ "/stb"));
    c_module.addIncludePath(b.path(third_party ++ "/clay"));
    c_module.addIncludePath(b.path(third_party ++ "/mikktspace"));
    const flags: []const []const u8 = &.{"-std=c99"};
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/stb/stb_image.c"), .flags = flags });
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/mikktspace/mikktspace.c"), .flags = flags });
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/xxhash/kestrel_xxhash.c"), .flags = &.{"-std=c11"} });
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/ufbx/ufbx.c"), .flags = &.{ "-std=c11", "-DUFBX_CONFIG_HEADER=" ++ ufbx_config } });
    asset.linkLibrary(b.addLibrary(.{ .name = "kestrel-asset-c", .root_module = c_module }));

    // Zig declarations of the ufbx API, translated with the same configuration.
    const translate_ufbx = b.addTranslateC(.{
        .root_source_file = b.path(third_party ++ "/ufbx/ufbx.h"),
        .target = asset.resolved_target.?,
        .optimize = .debug,
    });
    translate_ufbx.defineCMacro("UFBX_CONFIG_HEADER", ufbx_config);
    const ufbx_c = translate_ufbx.createModule();
    ufbx_c.link_libc = null;
    asset.addImport("ufbx_c", ufbx_c);
}

fn addUiCSources(b: *std.Build, ui: *std.Build.Module) void {
    const third_party = "src/platform/third_party";
    const c_module = b.createModule(.{
        .target = ui.resolved_target,
        .optimize = ui.optimize,
        .link_libc = true,
        .link_libcpp = true,
        .sanitize_c = .off,
    });
    c_module.addIncludePath(b.path(third_party ++ "/nanosvg"));
    c_module.addIncludePath(b.path(third_party ++ "/earcut"));
    c_module.addIncludePath(b.path(third_party ++ "/stb"));
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/nanosvg/kestrel_nanosvg.c"), .flags = &.{"-std=c11"} });
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/stb/kestrel_stb_truetype.c"), .flags = &.{"-std=c11"} });
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/clay/kestrel_clay.c"), .flags = &.{"-std=c99"} });
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/earcut/kestrel_earcut.cpp"), .flags = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti" } });
    ui.linkLibrary(b.addLibrary(.{ .name = "kestrel-ui-c", .root_module = c_module }));

    const translate_nanosvg = b.addTranslateC(.{
        .root_source_file = b.path(third_party ++ "/nanosvg/nanosvg.h"),
        .target = ui.resolved_target.?,
        .optimize = .debug,
    });
    const nanosvg_c = translate_nanosvg.createModule();
    nanosvg_c.link_libc = null;
    ui.addImport("nanosvg_c", nanosvg_c);

    const translate_earcut = b.addTranslateC(.{
        .root_source_file = b.path(third_party ++ "/earcut/kestrel_earcut.h"),
        .target = ui.resolved_target.?,
        .optimize = .debug,
    });
    const earcut_c = translate_earcut.createModule();
    earcut_c.link_libc = null;
    ui.addImport("earcut_c", earcut_c);

    const translate_stbtt = b.addTranslateC(.{
        .root_source_file = b.path(third_party ++ "/stb/kestrel_stb_truetype.h"),
        .target = ui.resolved_target.?,
        .optimize = .debug,
    });
    const stbtt_c = translate_stbtt.createModule();
    stbtt_c.link_libc = null;
    ui.addImport("stb_truetype_c", stbtt_c);

    const translate_clay = b.addTranslateC(.{
        .root_source_file = b.path(third_party ++ "/clay/clay.h"),
        .target = ui.resolved_target.?,
        .optimize = .debug,
    });
    translate_clay.defineCMacro("CLAY_DISABLE_SIMD", "1");
    const clay_c = translate_clay.createModule();
    clay_c.link_libc = null;
    ui.addImport("clay_c", clay_c);
}

fn sdkTool(b: *std.Build, name: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    const sdk = b.graph.environ_map.get("VULKAN_SDK") orelse "";
    if (sdk.len != 0) {
        const path = b.pathJoin(&.{ sdk, "Bin", b.fmt("{s}.exe", .{name}) });
        if (!std.fs.path.isAbsolute(path)) return null;
        return b.findProgram(.{ .names = &.{path} });
    }
    return b.findProgram(.{ .names = &.{ b.fmt("{s}.exe", .{name}), name } });
}

fn addShaders(b: *std.Build, renderer: *std.Build.Module, step: *std.Build.Step, checker: *std.Build.Step.Compile, debug_info: bool, reload: bool) void {
    const slang = sdkTool(b, "slangc") orelse {
        step.dependOn(&b.addFail("slangc was not found. Set VULKAN_SDK to an installed Vulkan SDK or, if unset, put slangc on PATH.").step);
        return;
    };
    const validator = sdkTool(b, "spirv-val") orelse {
        step.dependOn(&b.addFail("spirv-val was not found. Set VULKAN_SDK to an installed Vulkan SDK or, if unset, put spirv-val on PATH.").step);
        return;
    };
    _ = shaders.permutationCount(shaders.manifest) catch {
        step.dependOn(&b.addFail("Shader manifest permutation limit exceeded").step);
        return;
    };
    const generated = b.addWriteFiles();
    const declarations = generated.add("gpu_types.slang", gpu_types.declarations);
    const probe = generated.add("layout_probe.slang", gpu_types.reflection_probe);
    const reflect = b.addSystemCommand(&.{slang});
    reflect.addFileInput(.{ .cwd_relative = slang });
    reflect.addFileInput(declarations);
    reflect.addFileArg(probe);
    reflect.addArgs(&.{ "-target", "spirv", "-profile", "spirv_1_5", shaders.scalar_flag, "-entry", "computeMain", "-reflection-json" });
    const layout = reflect.addOutputFileArg("gpu_layout.json");
    reflect.addArg("-o");
    _ = reflect.addOutputFileArg("gpu_layout.spv");
    const check_layout = b.addRunArtifact(checker);
    check_layout.addFileArg(layout);
    step.dependOn(&check_layout.step);

    renderer.addAnonymousImport("shader_manifest", .{ .root_source_file = b.path("shaders/manifest.zig") });
    const options = b.addOptions();
    options.addOption(bool, "debug_info", debug_info);
    options.addOption(bool, "reload", reload);
    options.addOption([]const u8, "slang", slang);
    options.addOption([]const u8, "validator", validator);
    renderer.addOptions("shader_options", options);

    for (shaders.permutations) |variant| {
        addShader(b, renderer, step, checker, slang, validator, declarations, debug_info, variant.shader, variant.name, variant.defines);
    }
}

fn addShader(
    b: *std.Build,
    renderer: *std.Build.Module,
    step: *std.Build.Step,
    checker: *std.Build.Step.Compile,
    slang: []const u8,
    validator: []const u8,
    declarations: std.Build.LazyPath,
    debug_info: bool,
    shader: shaders.Shader,
    name: []const u8,
    defines: []const shaders.Define,
) void {
    const compile = b.addRunArtifact(checker);
    compile.addArg("compile");
    _ = compile.addDepFileOutputArg("inputs.d");
    compile.addFileArg(.{ .cwd_relative = slang });
    compile.addFileArg(b.path(b.fmt("shaders/{s}", .{shader.file})));
    if (shader.gpu_types) {
        compile.addFileInput(declarations);
        compile.addPrefixedDirectoryArg("-I", declarations.dirname());
    }
    compile.addArgs(&.{ "-target", "spirv", "-profile", shaders.profile(shader), "-stage", @tagName(shader.stage), "-entry", shader.entry, shaders.scalar_flag });
    if (debug_info) compile.addArg("-g");
    for (shader.defines) |constant| compile.addArg(b.fmt("-D{s}={s}", .{ constant.name, constant.value }));
    for (defines) |constant| compile.addArg(b.fmt("-D{s}={s}", .{ constant.name, constant.value }));
    compile.addArg("-o");
    const spirv = compile.addOutputFileArg(b.fmt("{s}.spv", .{name}));
    const validate = b.addSystemCommand(&.{validator});
    validate.addFileInput(.{ .cwd_relative = validator });
    validate.expectExitCode(0);
    validate.addArgs(&shaders.validator_args);
    validate.addFileArg(spirv);
    step.dependOn(&validate.step);
    renderer.addAnonymousImport(name, .{ .root_source_file = spirv });
}
