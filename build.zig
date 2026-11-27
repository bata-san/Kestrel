const zig_version = @import("builtin").zig_version;

comptime {
    if (zig_version.major != 0 or zig_version.minor != 16 or zig_version.patch != 0 or
        zig_version.pre != null or zig_version.build != null)
    {
        @compileError("Kestrel requires Zig 0.16.0");
    }
}

const std = @import("std");

const modules = [_]struct { name: []const u8, path: []const u8 }{
    .{ .name = "platform", .path = "src/platform/root.zig" },
    .{ .name = "core", .path = "src/core/root.zig" },
    .{ .name = "asset", .path = "src/asset/root.zig" },
    .{ .name = "rhi", .path = "src/rhi/root.zig" },
    .{ .name = "rendergraph", .path = "src/rendergraph/root.zig" },
    .{ .name = "renderer", .path = "src/renderer/root.zig" },
    .{ .name = "engine", .path = "src/engine/root.zig" },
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
    const build_options = b.addOptions();
    build_options.addOption(bool, "tracy", b.option(bool, "tracy", "Reserve the Tracy backend switch") orelse false);
    const update_golden = b.option(bool, "update-golden", "Update both golden hashes during gpu-test") orelse false;
    const app_options = b.addOptions();
    app_options.addOption(bool, "update_golden", update_golden);
    const shader_step = b.step("shaders", "Compile and validate scene SPIR-V");
    const vulkan_options = b.addOptions();
    vulkan_options.addOption(bool, "vk_validation", b.option(bool, "vk-validation", "Enable Vulkan validation") orelse (optimize == .Debug));

    const headers = "src/platform/third_party/vulkan-headers";
    const translate_vulkan = b.addTranslateC(.{
        .root_source_file = b.path(headers ++ "/vulkan/vulkan.h"),
        .target = target,
        // Optimized MinGW headers expose CRT inline wrappers that Zig 0.16 cannot translate.
        .optimize = .Debug,
    });
    translate_vulkan.addIncludePath(b.path(headers));
    translate_vulkan.defineCMacro("WIN32_LEAN_AND_MEAN", null);
    translate_vulkan.defineCMacro("VK_USE_PLATFORM_WIN32_KHR", null);
    translate_vulkan.defineCMacro("VK_NO_PROTOTYPES", null);
    const vulkan_c = translate_vulkan.createModule();
    vulkan_c.link_libc = false; // The declarations only need libc headers during translation.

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
            if (!std.mem.eql(u8, entry.name, "rendergraph") or std.mem.eql(u8, lower.name, "rhi"))
                module.addImport(lower.name, lower_module);
        }
        if (std.mem.eql(u8, entry.name, "core")) module.addOptions("build_options", build_options);
        if (std.mem.eql(u8, entry.name, "asset")) addAssetCSources(b, module);
        if (std.mem.eql(u8, entry.name, "rhi")) {
            module.addImport("vulkan_c", vulkan_c);
            module.addOptions("build_options", vulkan_options);
        }
        if (std.mem.eql(u8, entry.name, "renderer")) addShaders(b, module, shader_step);
        if (std.mem.eql(u8, entry.name, "app")) {
            module.addOptions("app_options", app_options);
            if (!update_golden) {
                module.addAnonymousImport("triangle_golden", .{ .root_source_file = b.path("tests/golden/triangle_256.hash") });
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

    const run_step = b.step("run", "Run Kestrel");
    const run = b.addRunArtifact(executable);
    if (b.args) |args| run.addArgs(args);
    run_step.dependOn(&run.step);

    const smoke_step = b.step("smoke", "Check for frame allocations over 600 headless frames");
    const smoke = b.addRunArtifact(executable);
    smoke.addArgs(&.{ "--headless", "--frames", "600", "--check-zero-alloc", "--metrics-out", "zig-out/metrics" });
    smoke_step.dependOn(&smoke.step);

    const gpu_test = b.addRunArtifact(executable);
    gpu_test.addArgs(&.{ "--headless", "--frames", "5", "--gpu-test" });
    gpu_test.setCwd(b.path("."));
    gpu_test.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
    const cubes_test = b.addRunArtifact(executable);
    cubes_test.addArgs(&.{ "--headless", "--frames", "5", "--gpu-test", "--scene", "cubes", "--check-zero-alloc" });
    cubes_test.setCwd(b.path("."));
    cubes_test.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
    cubes_test.step.dependOn(&gpu_test.step);
    const graph_test = b.addRunArtifact(executable);
    graph_test.addArgs(&.{ "--headless", "--frames", "5", "--gpu-test", "--scene", "graph10", "--check-zero-alloc" });
    graph_test.setCwd(b.path("."));
    graph_test.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
    graph_test.step.dependOn(&cubes_test.step);
    b.step("gpu-test", "Verify golden images, graph barriers, and deferred destruction on a GPU").dependOn(&graph_test.step);

    const smoke_gpu = b.step("smoke-gpu", "Verify 300 windowed and 300 headless frames with Vulkan validation");
    const windowed_gpu = b.addRunArtifact(executable);
    windowed_gpu.setCwd(b.path("."));
    windowed_gpu.addArgs(&.{ "--smoke-gpu", "--frames", "300", "--check-zero-alloc", "--metrics-out", "zig-out/metrics-gpu", "--screenshot", "zig-out/triangle.png" });
    const headless_gpu = b.addRunArtifact(executable);
    headless_gpu.setCwd(b.path("."));
    headless_gpu.addArgs(&.{ "--smoke-gpu", "--headless", "--frames", "300", "--check-zero-alloc", "--metrics-out", "zig-out/metrics-gpu-headless", "--screenshot", "zig-out/triangle-headless.png" });
    headless_gpu.step.dependOn(&windowed_gpu.step);
    const cubes_gpu = b.addRunArtifact(executable);
    cubes_gpu.setCwd(b.path("."));
    cubes_gpu.addArgs(&.{ "--smoke-gpu", "--scene", "cubes", "--frames", "300", "--check-zero-alloc", "--metrics-out", "zig-out/metrics-cubes", "--fps-cap", "0", "--screenshot", "zig-out/cubes.png" });
    cubes_gpu.step.dependOn(&headless_gpu.step);
    smoke_gpu.dependOn(&cubes_gpu.step);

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
    if (b.args) |args| gltf_info_run.addArgs(args);
    b.step("gltf-info", "Load a glTF file and print scene statistics and load timings (-- <path>)").dependOn(&gltf_info_run.step);
}

/// stb_image and MikkTSpace, compiled against Kestrel's libc shim (no C runtime is linked).
/// Built as a static library so modules that import `asset` without using it
/// do not pull in the objects (and their references to the Zig-side allocator).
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
    c_module.addIncludePath(b.path(third_party ++ "/mikktspace"));
    const flags: []const []const u8 = &.{"-std=c99"};
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/stb/stb_image.c"), .flags = flags });
    c_module.addCSourceFile(.{ .file = b.path(third_party ++ "/mikktspace/mikktspace.c"), .flags = flags });
    asset.linkLibrary(b.addLibrary(.{ .name = "kestrel-asset-c", .root_module = c_module }));
}

fn sdkTool(b: *std.Build, name: []const u8) ?[]const u8 {
    const sdk = b.graph.environ_map.get("VULKAN_SDK") orelse "";
    if (sdk.len != 0) {
        const path = b.pathJoin(&.{ sdk, "Bin", b.fmt("{s}.exe", .{name}) });
        if (!std.fs.path.isAbsolute(path)) return null;
        std.Io.Dir.accessAbsolute(b.graph.io, path, .{}) catch return null;
        return path;
    }
    return b.findProgram(&.{ b.fmt("{s}.exe", .{name}), name }, &.{}) catch null;
}

fn addShaders(b: *std.Build, renderer: *std.Build.Module, step: *std.Build.Step) void {
    const slang = sdkTool(b, "slangc") orelse {
        step.dependOn(&b.addFail("slangc was not found. Set VULKAN_SDK to an installed Vulkan SDK or, if unset, put slangc on PATH.").step);
        return;
    };
    const validator = sdkTool(b, "spirv-val") orelse {
        step.dependOn(&b.addFail("spirv-val was not found. Set VULKAN_SDK to an installed Vulkan SDK or, if unset, put spirv-val on PATH.").step);
        return;
    };
    const stages = [_]struct { stage: []const u8, entry: []const u8 }{
        .{ .stage = "vertex", .entry = "vertexMain" },
        .{ .stage = "fragment", .entry = "fragmentMain" },
        .{ .stage = "compute", .entry = "computeMain" },
    };
    for ([_][]const u8{ "triangle", "cubes", "graph10" }) |scene| {
        const triangle = std.mem.eql(u8, scene, "triangle");
        const cubes = std.mem.eql(u8, scene, "cubes");
        const graph = std.mem.eql(u8, scene, "graph10");
        for (stages[0..if (graph) stages.len else 2]) |stage| {
            const compile = b.addSystemCommand(&.{slang});
            compile.addFileArg(b.path(b.fmt("shaders/{s}.slang", .{scene})));
            if (cubes) compile.addFileInput(b.path("shaders/resource.slang"));
            // Slang's texture interface advertises this capability set.
            const profile = if (!triangle and !std.mem.eql(u8, stage.stage, "vertex"))
                "spirv_1_5+SPV_KHR_non_semantic_info+SPV_GOOGLE_user_type+spvDerivativeControl+spvImageQuery+spvImageGatherExtended+spvSparseResidency+spvMinLod+spvFragmentFullyCoveredEXT"
            else
                "spirv_1_5";
            compile.addArgs(&.{ "-target", "spirv", "-profile", profile, "-stage", stage.stage, "-entry", stage.entry, "-o" });
            const spirv = compile.addOutputFileArg(b.fmt("{s}.{s}.spv", .{ scene, stage.stage }));
            const validate = b.addSystemCommand(&.{ validator, "--target-env", "vulkan1.3" });
            validate.addFileArg(spirv);
            step.dependOn(&validate.step);
            const import = if (triangle) stage.stage else b.fmt("{s}_{s}", .{ scene, stage.stage });
            renderer.addAnonymousImport(import, .{ .root_source_file = spirv });
        }
    }
}
