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
    .{ .name = "engine", .path = "src/engine/root.zig" },
    .{ .name = "rhi", .path = "src/rhi/root.zig" },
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
            module.addImport(lower.name, lower_module);
        }
        if (std.mem.eql(u8, entry.name, "core")) module.addOptions("build_options", build_options);
        if (std.mem.eql(u8, entry.name, "rhi")) {
            module.addImport("vulkan_c", vulkan_c);
            module.addOptions("build_options", vulkan_options);
        }
        built_modules[index] = module;

        const unit_tests = b.addTest(.{ .name = entry.name, .root_module = module });
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }

    const executable = b.addExecutable(.{
        .name = "kestrel",
        .root_module = built_modules[modules.len - 1],
    });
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
    gpu_test.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
    b.step("gpu-test", "Verify headless rendering and deferred destruction on a GPU").dependOn(&gpu_test.step);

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
}
