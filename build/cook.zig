const std = @import("std");

pub fn addTests(b: *std.Build, optimize: std.builtin.OptimizeMode) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/asset/cook/root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .name = "cook-host", .root_module = module });
    b.step("test-cook", "Run portable project and pak tests").dependOn(&b.addRunArtifact(tests).step);
}
