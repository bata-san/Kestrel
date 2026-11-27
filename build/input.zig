const std = @import("std");

pub fn addTests(b: *std.Build, optimize: std.builtin.OptimizeMode) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/engine/input/root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .name = "input-host", .root_module = module });
    b.step("test-input", "Run portable input mapping and replay tests").dependOn(&b.addRunArtifact(tests).step);
}
