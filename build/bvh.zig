const std = @import("std");

pub fn addTests(b: *std.Build, optimize: std.builtin.OptimizeMode) void {
    const math_only = b.createModule(.{
        .root_source_file = b.path("src/core/math/bvh_core.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const module = b.createModule(.{
        .root_source_file = b.path("src/bvh/root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    module.addImport("core", math_only);
    const tests = b.addTest(.{ .name = "bvh-host", .root_module = module });
    b.step("test-bvh", "Run portable BVH reference tests").dependOn(&b.addRunArtifact(tests).step);
}

pub fn addBench(b: *std.Build, target: std.Build.ResolvedTarget, platform: *std.Build.Module, core: *std.Build.Module, bvh: *std.Build.Module) void {
    if (target.result.os.tag != .windows) return;
    const module = b.createModule(.{
        .root_source_file = b.path("src/bvh/bench.zig"),
        .target = target,
        .optimize = bvh.optimize,
    });
    module.addImport("platform", platform);
    module.addImport("core", core);
    module.addImport("bvh", bvh);
    const exe = b.addExecutable(.{ .name = "bench-bvh", .root_module = module });
    b.step("bench-bvh", "Measure procedural BLAS and TLAS build, refit and CPU ray traversal").dependOn(&b.addRunArtifact(exe).step);
}
