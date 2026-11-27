const std = @import("std");

const sources = [_][]const u8{
    "Detour/Source/DetourAlloc.cpp",
    "Detour/Source/DetourAssert.cpp",
    "Detour/Source/DetourCommon.cpp",
    "Detour/Source/DetourNavMesh.cpp",
    "Detour/Source/DetourNavMeshBuilder.cpp",
    "Detour/Source/DetourNavMeshQuery.cpp",
    "Detour/Source/DetourNode.cpp",
    "DetourCrowd/Source/DetourCrowd.cpp",
    "DetourCrowd/Source/DetourLocalBoundary.cpp",
    "DetourCrowd/Source/DetourObstacleAvoidance.cpp",
    "DetourCrowd/Source/DetourPathCorridor.cpp",
    "DetourCrowd/Source/DetourPathQueue.cpp",
    "DetourCrowd/Source/DetourProximityGrid.cpp",
    "DetourTileCache/Source/DetourTileCache.cpp",
    "DetourTileCache/Source/DetourTileCacheBuilder.cpp",
    "Recast/Source/Recast.cpp",
    "Recast/Source/RecastAlloc.cpp",
    "Recast/Source/RecastArea.cpp",
    "Recast/Source/RecastAssert.cpp",
    "Recast/Source/RecastContour.cpp",
    "Recast/Source/RecastFilter.cpp",
    "Recast/Source/RecastLayers.cpp",
    "Recast/Source/RecastMesh.cpp",
    "Recast/Source/RecastMeshDetail.cpp",
    "Recast/Source/RecastRasterization.cpp",
    "Recast/Source/RecastRegion.cpp",
};

pub fn add(b: *std.Build, engine: *std.Build.Module) void {
    const root = "src/platform/third_party/recastnavigation";
    const module = b.createModule(.{
        .target = engine.resolved_target.?,
        .optimize = .ReleaseFast,
        .link_libc = true,
        .link_libcpp = true,
        .sanitize_c = .off,
    });
    const flags: []const []const u8 = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti", "-DNDEBUG" };
    for ([_][]const u8{ "Recast", "Detour", "DetourCrowd", "DetourTileCache" }) |part| {
        module.addIncludePath(b.path(b.fmt("{s}/{s}/Include", .{ root, part })));
    }
    module.addCSourceFiles(.{ .root = b.path(root), .files = &sources, .flags = flags });
    module.addCSourceFile(.{ .file = b.path("src/platform/recast_c/nav.cpp"), .flags = flags });
    const lib = b.addLibrary(.{ .name = "kestrel-recast", .root_module = module });
    engine.linkLibrary(lib);

    const portable = b.createModule(.{
        .root_source_file = b.path("src/engine/nav/root.zig"),
        .target = engine.resolved_target.?,
        .optimize = engine.optimize,
    });
    portable.linkLibrary(lib);
    const test_exe = b.addTest(.{ .name = "nav-test", .root_module = portable });
    b.step("test-nav", "Run Recast / Detour navigation tests").dependOn(&b.addRunArtifact(test_exe).step);
}
