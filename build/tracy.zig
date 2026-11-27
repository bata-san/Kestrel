const std = @import("std");

pub fn client(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const root = "src/platform/third_party/tracy/public";
    const module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .sanitize_c = .off,
    });
    module.addIncludePath(b.path(root));
    module.addCSourceFile(.{ .file = b.path(root ++ "/TracyClient.cpp"), .flags = &.{
        "-std=c++17",
        "-DTRACY_ENABLE",
        "-DTRACY_ON_DEMAND",
        "-DTRACY_NO_BROADCAST",
        "-DTRACY_ONLY_LOCALHOST",
        "-DTRACY_NO_CODE_TRANSFER",
        "-DTRACY_NO_SYSTEM_TRACING",
        "-DTRACY_NO_SAMPLING",
        "-DTRACY_NO_CALLSTACK",
    } });
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "ws2_32", "dbghelp", "advapi32", "user32" }) |name| module.linkSystemLibrary(name, .{});
    }
    return b.addLibrary(.{ .name = "kestrel-tracy", .root_module = module });
}

pub fn addTests(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, options: *std.Build.Step.Options, lib: ?*std.Build.Step.Compile) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/core/profiler.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addOptions("build_options", options);
    if (lib) |library| module.linkLibrary(library);
    const tests = b.addTest(.{ .name = "profiler-test", .root_module = module });
    b.step("test-tracy", "Exercise the profiler API without a server").dependOn(&b.addRunArtifact(tests).step);
}
