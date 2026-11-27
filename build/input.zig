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

pub fn addGpuTests(b: *std.Build, executable: *std.Build.Step.Compile, platform: *std.Build.Module, core: *std.Build.Module) *std.Build.Step {
    const tool = b.addExecutable(.{
        .name = "input-replay-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/app/input_replay_test.zig"),
            .target = executable.root_module.resolved_target.?,
            .optimize = executable.root_module.optimize,
        }),
    });
    tool.root_module.addImport("platform", platform);
    tool.root_module.addImport("core", core);
    tool.root_module.addAnonymousImport("input", .{ .root_source_file = b.path("src/engine/input/root.zig") });
    const fixture = b.addRunArtifact(tool);
    fixture.addArg("fixture");
    const recording = fixture.addOutputFileArg("replay.bin");

    const first = b.addRunArtifact(executable);
    configureReplay(b, first);
    first.addArg("--replay-input");
    first.addFileArg(recording);
    first.addArg("--screenshot");
    const image_a = first.addOutputFileArg("replay-a.png");

    const second = b.addRunArtifact(executable);
    configureReplay(b, second);
    second.addArg("--replay-input");
    second.addFileArg(recording);
    second.addArg("--screenshot");
    const image_b = second.addOutputFileArg("replay-b.png");
    second.step.dependOn(&first.step);

    const still = b.addRunArtifact(executable);
    configureReplay(b, still);
    still.addArgs(&.{ "--frames", "60", "--screenshot" });
    const image_still = still.addOutputFileArg("unmoved.png");
    still.step.dependOn(&second.step);

    const compare = b.addRunArtifact(tool);
    compare.addArg("compare");
    compare.addFileArg(image_a);
    compare.addFileArg(image_b);
    compare.addFileArg(image_still);
    const step = b.step("gpu-test-input", "Verify that repeated headless input playback produces identical moved camera screenshots");
    step.dependOn(&compare.step);
    return &compare.step;
}

fn configureReplay(b: *std.Build, run: *std.Build.Step.Run) void {
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.addArgs(&.{ "--headless", "--scene", "spheres", "--check-zero-alloc", "--check-no-sync-pipeline" });
    run.setEnvironmentVariable("VK_LAYER_GPUAV_ENABLE", "true");
}
