//! FBX loader tests on the Blender-generated fixture (src/asset/testdata/fbx,
//! see generate.py there), plus a New Sponza integration test when present.

const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const fbx = @import("root.zig");
const types = @import("../gltf/types.zig");

const math = core.math;
const Arena = core.memory.Arena;
const Vec3 = math.Vec3;
const testing = std.testing;
const none = types.none;

const dir = "src/asset/testdata/fbx";
const scene_path = dir ++ "/scene_cm_zup.fbx";
const scene_bytes = @embedFile("../testdata/fbx/scene_cm_zup.fbx");

const Fixture = struct {
    arena: Arena,

    fn init() !Fixture {
        return .{ .arena = try Arena.init(256 << 20) };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit() catch unreachable;
    }
};

fn expectVec3(expected: Vec3, actual: Vec3) !void {
    try testing.expectApproxEqAbs(expected.x, actual.x, 1e-4);
    try testing.expectApproxEqAbs(expected.y, actual.y, 1e-4);
    try testing.expectApproxEqAbs(expected.z, actual.z, 1e-4);
}

fn meshTriangles(scene: *const types.Scene, mesh: u32) u64 {
    var total: u64 = 0;
    const m = scene.meshes[mesh];
    for (scene.primitives[m.first_primitive..][0..m.primitive_count]) |p| total += p.index_count / 3;
    return total;
}

/// Half extent of the first primitive of a mesh (mesh-local bounds).
fn halfExtent(scene: *const types.Scene, mesh: u32) Vec3 {
    const b = scene.primitives[scene.meshes[mesh].first_primitive].bounds;
    return b.max.sub(b.min).scale(0.5);
}

test "centimeters and Z up become meters and Y up" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try fbx.loadFile(&f.arena, scene_path, .{ .load_images = false });
    // Offset cube: 100 cm at Blender (300, 400, 200) cm; parent-rotated instances
    // at (0, 0, -1) and (-1, 0, 0) m; three-material cube (50 cm) at (-3, 0, 0) m.
    try expectVec3(Vec3.init(-3.25, -0.25, -4.5), scene.bounds.min);
    try expectVec3(Vec3.init(3.5, 2.5, 0.25), scene.bounds.max);
    var found = false;
    for (scene.instances) |inst| {
        const half = halfExtent(&scene, inst.mesh);
        if (@abs(half.x - 0.5) > 1e-4) continue;
        found = true;
        try expectVec3(Vec3.init(0.5, 0.5, 0.5), half);
        try expectVec3(Vec3.init(3, 2, -4), inst.world.getTranslation());
        try testing.expectEqual(@as(u32, 0), inst.flags);
    }
    try testing.expect(found);
    // Normals stay unit length and are mapped with the axes: some face points up (+Y).
    var up = false;
    for (scene.normals) |n| {
        try testing.expectApproxEqAbs(@as(f32, 1), n.length(), 1e-4);
        if (n.y > 0.999) up = true;
    }
    try testing.expect(up);
}

test "hierarchy and instances share one mesh" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try fbx.loadFile(&f.arena, scene_path, .{ .load_images = false });
    try testing.expectEqual(@as(usize, 4), scene.instances.len);
    try testing.expectEqual(@as(usize, 3), scene.meshes.len);
    try testing.expectEqual(@as(u64, 36), scene.triangleCount());
    var shared: [2]types.Instance = undefined;
    var count: usize = 0;
    for (scene.instances) |inst| {
        if (@abs(halfExtent(&scene, inst.mesh).x - 0.1) < 1e-4) {
            shared[count] = inst;
            count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqual(shared[0].mesh, shared[1].mesh);
    try testing.expect(shared[0].node != shared[1].node);
    const a = shared[0].world.getTranslation();
    const b = shared[1].world.getTranslation();
    // Root rotates 90 degrees about Blender Z (Kestrel Y): local +X 1 m -> -Z, local +Y 1 m -> -X.
    const first_is_a = a.z < -0.5;
    try expectVec3(Vec3.init(0, 0, -1), if (first_is_a) a else b);
    try expectVec3(Vec3.init(-1, 0, 0), if (first_is_a) b else a);
}

test "excluding an FBX layer preserves meshes with retained instances" {
    var f = try Fixture.init();
    defer f.deinit();

    const shared = try fbx.loadFile(&f.arena, scene_path, .{ .load_images = false, .exclude_node_prefix = "InstA" });
    try testing.expectEqual(@as(usize, 3), shared.instances.len);
    try testing.expectEqual(@as(u64, 36), shared.triangleCount());
    for (shared.instances) |inst| {
        if (@abs(halfExtent(&shared, inst.mesh).x - 0.1) < 1e-4) {
            try expectVec3(Vec3.init(-1, 0, 0), inst.world.getTranslation());
            break;
        }
    } else return error.TestExpectedSharedMesh;

    const unique = try fbx.loadFile(&f.arena, scene_path, .{ .load_images = false, .exclude_node_prefix = "Offset" });
    try testing.expectEqual(@as(usize, 3), unique.instances.len);
    try testing.expectEqual(@as(u64, 24), unique.triangleCount());
}

test "FBX material sidecar applies optical data by index" {
    var f = try Fixture.init();
    defer f.deinit();
    var temp_buf: [512]u8 = undefined;
    const temp = try platform.file.tempPath(&temp_buf);
    var path_buf: [640]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/kestrel-optics-{d}-{d}.fbx", .{ temp, platform.file.processId(), platform.time.now() });
    var sidecar_buf: [672]u8 = undefined;
    const sidecar = try std.fmt.bufPrint(&sidecar_buf, "{s}.materials.json", .{path});
    {
        const file = try platform.file.File.create(path);
        defer file.close();
        try file.writeAll(scene_bytes);
    }
    defer platform.file.delete(path);
    {
        const file = try platform.file.File.create(sidecar);
        defer file.close();
        try file.writeAll("[{\"material\":0,\"transmission\":0.85,\"roughness\":0.2,\"ior\":1.45,\"thickness\":0.03}]");
    }
    defer platform.file.delete(sidecar);
    const scene = try fbx.loadFile(&f.arena, path, .{ .load_images = false });
    const m = scene.materials[0];
    try testing.expectEqual(@as(f32, 0.85), m.transmission);
    try testing.expectEqual(@as(f32, 0.2), m.roughness_factor);
    try testing.expectEqual(@as(f32, 1.45), m.ior);
    try testing.expectEqual(@as(f32, 0.03), m.thickness);
    try testing.expect(m.needsTransparentPass());
    try testing.expectEqual(@as(f32, 0), scene.materials[1].transmission);
}

test "face materials split primitives; textures found by file name" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try fbx.loadFile(&f.arena, scene_path, .{ .texture_search_dirs = &.{dir ++ "/textures"} });
    var multi: ?u32 = null;
    for (scene.meshes, 0..) |m, i| {
        if (m.primitive_count == 3) multi = @intCast(i);
    }
    const mesh = scene.meshes[multi orelse return error.TestExpectedMultiMaterialMesh];
    const prims = scene.primitives[mesh.first_primitive..][0..3];
    // 3, 2 and 1 quads.
    try testing.expectEqual(@as(u32, 18), prims[0].index_count);
    try testing.expectEqual(@as(u32, 12), prims[1].index_count);
    try testing.expectEqual(@as(u32, 6), prims[2].index_count);
    for (prims) |p| try testing.expect(p.attributes & types.Attribute.generated_tangent != 0);

    const crate = scene.materials[prims[0].material];
    const stone = scene.materials[prims[1].material];
    const ghost = scene.materials[prims[2].material];
    // "CRATE_BaseColor.png" / "Crate_Normal.PNG" in other directories -> textures/crate_*.png.
    try testing.expect(crate.base_color.texture != none);
    try testing.expect(crate.normal.texture != none);
    try testing.expectEqual(@as(f32, 1), crate.base_color_factor.x);
    // "stone_usd" has no texture; the naming rule finds stone_BaseColor.png.
    try testing.expect(stone.base_color.texture != none);
    // "ghost_BaseColor.png" does not exist: slot left empty, reported as missing.
    try testing.expectEqual(none, ghost.base_color.texture);
    try testing.expectEqual(@as(usize, 1), scene.stats.missing_textures.len);
    try testing.expectEqualStrings("ghost_BaseColor.png", scene.stats.missing_textures[0]);

    try testing.expectEqual(@as(usize, 3), scene.images.len);
    const base = scene.images[scene.textures[crate.base_color.texture].image];
    const normal = scene.images[scene.textures[crate.normal.texture].image];
    try testing.expectEqual(types.ColorSpace.srgb, base.color_space);
    try testing.expectEqual(types.ImageKind.normal, normal.kind);
    try testing.expectEqual(types.ColorSpace.linear, normal.color_space);
    try testing.expectEqualSlices(u8, &.{ 200, 120, 40, 255 }, scene.pixels[@intCast(base.data_offset)..][0..4]);
    const stone_image = scene.images[scene.textures[stone.base_color.texture].image];
    try testing.expectEqualSlices(u8, &.{ 90, 90, 100, 255 }, scene.pixels[@intCast(stone_image.data_offset)..][0..4]);
}

test "the FBX directory is searched recursively; memory loads only search the given directories" {
    var f = try Fixture.init();
    defer f.deinit();
    const from_file = try fbx.loadFile(&f.arena, scene_path, .{ .load_images = false });
    try testing.expectEqual(@as(usize, 1), from_file.stats.missing_textures.len);

    const from_memory = try fbx.loadMemory(&f.arena, scene_bytes, null, .{ .load_images = false });
    try testing.expectEqual(@as(usize, 3), from_memory.stats.missing_textures.len);
    try testing.expectEqual(@as(usize, 0), from_memory.images.len);
    try testing.expectEqual(@as(usize, 4), from_memory.instances.len);

    const searched = try fbx.loadMemory(&f.arena, scene_bytes, null, .{ .load_images = false, .texture_search_dirs = &.{ "does/not/exist", dir } });
    try testing.expectEqual(@as(usize, 1), searched.stats.missing_textures.len);
}

test "BC compression applies to FBX textures" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try fbx.loadFile(&f.arena, scene_path, .{ .compress = .bc });
    var bc7: usize = 0;
    var bc5: usize = 0;
    for (scene.images) |img| switch (img.format) {
        .bc7 => bc7 += 1,
        .bc5 => bc5 += 1,
        .rgba8 => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(usize, 2), bc7);
    try testing.expectEqual(@as(usize, 1), bc5);
}

test "broken FBX data returns an error and leaves the arena untouched" {
    var f = try Fixture.init();
    defer f.deinit();
    const mark = f.arena.mark();
    try testing.expect(std.meta.isError(fbx.loadMemory(&f.arena, "not an fbx file at all", null, .{})));
    try testing.expect(std.meta.isError(fbx.loadMemory(&f.arena, scene_bytes[0 .. scene_bytes.len / 3], null, .{})));
    try testing.expectEqual(mark, f.arena.mark());
    try testing.expectError(error.FileNotFound, fbx.loadFile(&f.arena, dir ++ "/missing.fbx", .{}));
}

// Intel New Sponza (see assets/README.md). Runs only when the files are present;
// the directory can be overridden with KESTREL_SPONZA_DIR.
test "New Sponza loads when present" {
    var env_buffer: [512]u8 = undefined;
    const root = platform.file.environment(std.unicode.utf8ToUtf16LeStringLiteral("KESTREL_SPONZA_DIR"), &env_buffer) catch "E:/KestrelAssets/IntelSponza";
    var path_buffer: [600]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/New_Sponza_001_fbx/New_Sponza_001.fbx", .{root});
    var textures: [3][600]u8 = undefined;
    var dirs: [3][]const u8 = undefined;
    for (&textures, &dirs, 1..) |*buffer, *d, i| d.* = try std.fmt.bufPrint(buffer, "{s}/textures_0{d}", .{ root, i });

    var arena = try Arena.init(8 << 30);
    defer arena.deinit() catch {};
    // Geometry and materials only (images are measured with `zig build asset-info`).
    const scene = fbx.loadFile(&arena, path, .{ .load_images = false, .generate_tangents = false, .texture_search_dirs = &dirs }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectEqual(@as(usize, 115), scene.instances.len);
    try testing.expectEqual(@as(usize, 28), scene.materials.len);
    try testing.expectEqual(@as(u64, 3_747_022), scene.triangleCount());
    try testing.expectEqual(@as(usize, 0), scene.stats.missing_textures.len);
    for (scene.materials) |m| {
        // Every New Sponza material has a base color map except glass, lamp glass and the bulb.
        if (m.alpha_mode == .blend) continue;
        if (m.emissive_factor.x > 0) continue;
        try testing.expect(m.base_color.texture != none);
    }
    // Atrium extents in meters (roughly 36 x 20 x 24).
    const size = scene.bounds.max.sub(scene.bounds.min);
    try testing.expect(size.x > 30 and size.x < 40);
    try testing.expect(size.y > 15 and size.y < 25);
}
