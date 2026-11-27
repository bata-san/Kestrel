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
