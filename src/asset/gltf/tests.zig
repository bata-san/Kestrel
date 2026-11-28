const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const gltf = @import("root.zig");

const math = core.math;
const Arena = core.memory.Arena;
const Vec3 = math.Vec3;
const Vec4 = math.Vec4;
const Mat4 = math.Mat4;
const Quat = math.Quat;
const testing = std.testing;

fn fixture(comptime name: []const u8) []const u8 {
    return @embedFile("../testdata/" ++ name);
}

const no_images: gltf.Options = .{ .load_images = false };

const Fixture = struct {
    arena: Arena,

    fn init() !Fixture {
        return .{ .arena = try Arena.init(256 << 20) };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit() catch unreachable;
    }

    fn load(self: *Fixture, bytes: []const u8, options: gltf.Options) !gltf.Scene {
        return gltf.loadMemory(&self.arena, bytes, null, options);
    }
};

test "single indexed triangle" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try f.load(fixture("triangle.gltf"), .{});
    try testing.expectEqual(@as(usize, 1), scene.meshes.len);
    try testing.expectEqual(@as(usize, 1), scene.primitives.len);
    try testing.expectEqual(@as(usize, 3), scene.positions.len);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, scene.indices);
    try testing.expectEqual(@as(u64, 1), scene.triangleCount());
    const prim = scene.primitives[0];
    try testing.expect(prim.attributes & gltf.Attribute.normal != 0);
    try testing.expectEqual(@as(usize, 1), scene.materials.len); // default material
    try testing.expectEqual(prim.material, 0);
    try testing.expectEqual(@as(f32, 1), scene.materials[0].metallic_factor);
    try testing.expectEqual(@as(usize, 1), scene.instances.len);
    try testing.expect(Mat4.approxEq(scene.instances[0].world, Mat4.identity, 0));
    try testing.expect(scene.bounds.min.approxEq(Vec3.zero, 0));
    try testing.expect(scene.bounds.max.approxEq(Vec3.init(1, 1, 0), 0));
    // No UVs: tangents fall back to a unit vector perpendicular to the normal.
    try testing.expect(prim.attributes & gltf.Attribute.generated_tangent != 0);
    for (scene.tangents, scene.normals) |t, n| try testing.expectApproxEqAbs(@as(f32, 0), t.xyz().dot(n), 1e-6);
}

test "optical transmission retains geometric alpha coverage" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try f.load(
        \\{"asset":{"version":"2.0"},"scenes":[{}],"scene":0,
        \\"extensionsRequired":["KHR_materials_transmission","KHR_materials_ior","KHR_materials_volume"],
        \\"materials":[{"alphaMode":"MASK","alphaCutoff":0.25,"pbrMetallicRoughness":{"roughnessFactor":0.37,"metallicFactor":0},
        \\"extensions":{"KHR_materials_transmission":{"transmissionFactor":0.8},
        \\"KHR_materials_ior":{"ior":1.33},"KHR_materials_volume":{"thicknessFactor":0.4,
        \\"attenuationColor":[0.25,0.5,1],"attenuationDistance":2}}},
        \\{"alphaMode":"BLEND"},{},{"extensions":{"KHR_materials_transmission":{"transmissionFactor":1}}}]}
    , no_images);
    const m = scene.materials[0];
    try testing.expectEqual(gltf.AlphaMode.mask, m.alpha_mode);
    try testing.expectEqual(@as(f32, 0.25), m.alpha_cutoff);
    try testing.expectEqual(@as(f32, 0.37), m.roughness_factor);
    try testing.expectEqual(@as(f32, 0.8), m.transmission);
    try testing.expectEqual(@as(f32, 1.33), m.ior);
    try testing.expectEqual(@as(f32, 0.4), m.thickness);
    try testing.expectEqual(Vec3.init(0.25, 0.5, 1), m.attenuation_color);
    try testing.expectEqual(@as(f32, 0.5), m.attenuation_inv_distance);
    try testing.expect(m.needsTransparentPass());
    try testing.expect(scene.materials[1].needsTransparentPass());
    try testing.expectEqual(@as(f32, 0), scene.materials[1].transmission);
    try testing.expect(!scene.materials[2].needsTransparentPass());
    try testing.expectEqual(@as(f32, 1.5), scene.materials[2].ior);
    try testing.expectEqual(@as(f32, 1), scene.materials[3].transmission);
    try testing.expect(!scene.materials[3].needsTransparentPass());
}

test "non-indexed, strip and fan become triangle lists; points are skipped" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try f.load(fixture("no_indices.gltf"), .{});
    try testing.expectEqual(@as(usize, 3), scene.primitives.len);
    try testing.expectEqual(@as(u32, 1), scene.stats.skipped_primitives);
    try testing.expectEqual(@as(u32, 3), scene.meshes[0].primitive_count);
    const p = scene.primitives;
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5 }, scene.indices[p[0].index_offset..][0..p[0].index_count]);
    // Strip 0 1 2 3 -> (0 1 2) (1 3 2)
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 1, 3, 2 }, scene.indices[p[1].index_offset..][0..p[1].index_count]);
    // Fan 0 1 2 3 -> (1 2 0) (2 3 0)
    try testing.expectEqualSlices(u32, &.{ 1, 2, 0, 2, 3, 0 }, scene.indices[p[2].index_offset..][0..p[2].index_count]);
    // Every output triangle is counter-clockwise seen from +Z (same winding as the input).
    for (p) |prim| {
        const idx = scene.indices[prim.index_offset..][0..prim.index_count];
        var t: usize = 0;
        while (t < idx.len) : (t += 3) {
            const a = scene.positions[prim.vertex_offset + idx[t]];
            const b = scene.positions[prim.vertex_offset + idx[t + 1]];
            const c = scene.positions[prim.vertex_offset + idx[t + 2]];
            try testing.expect(b.sub(a).cross(c.sub(a)).z > 0);
        }
    }
}

test "sparse accessors, normalized colors and byteStride" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try f.load(fixture("sparse.gltf"), .{});
    try testing.expectEqual(@as(usize, 4), scene.positions.len);
    try testing.expect(scene.positions[0].approxEq(Vec3.init(0, 0, 0), 0));
    try testing.expect(scene.positions[1].approxEq(Vec3.init(5, 0, 0), 0));
    try testing.expect(scene.positions[2].approxEq(Vec3.init(0, 1, 0), 0));
    try testing.expect(scene.positions[3].approxEq(Vec3.init(5, 5, 0), 0));
    // Sparse without a bufferView: zeros except the substituted element.
    try testing.expectEqual(@as(f32, 0), scene.texcoords0[1].x);
    try testing.expectEqual(@as(f32, 0.5), scene.texcoords0[2].x);
    try testing.expectEqual(@as(f32, 0.25), scene.texcoords0[2].y);
    try testing.expect(scene.colors[0].approxEq(Vec4.init(1, 0, 0, 1), 0));
    try testing.expect(scene.colors[3].approxEq(Vec4.init(0.2, 0.4, 0.6, 1), 1e-6));
    try testing.expect(scene.bounds.max.approxEq(Vec3.init(5, 5, 0), 0));
}

test "three level node hierarchy resolves world matrices" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try f.load(fixture("hierarchy.gltf"), .{});
    try testing.expectEqual(@as(usize, 2), scene.instances.len);
    const half = std.math.sqrt1_2;
    const root = Mat4.fromTrs(Vec3.init(1, 2, 3), Quat.init(0, half, 0, half), Vec3.splatValue(2));
    const middle = Mat4.translation(Vec3.init(0, 0, -5));
    const leaf = Mat4.fromTrs(Vec3.init(1, 0, 0), Quat.fromAxisAngle(Vec3.unit_x, std.math.pi / 4.0), Vec3.one);
    const expected = root.mul(middle).mul(leaf);
    const inst = scene.instances[0];
    try testing.expectEqual(@as(u32, 2), inst.node);
    try testing.expect(Mat4.approxEq(inst.world, expected, 1e-5));
    // Hand-computed origin: T(1,2,3) * Ry(90) * S(2) * (1, 0, -5) = (-9, 2, 1).
    try testing.expect(inst.world.getTranslation().approxEq(Vec3.init(-9, 2, 1), 1e-5));
    try testing.expectEqual(@as(u32, 0), inst.flags);
    // Normal matrix of a uniform scale 2: rotation / 2.
    const n = inst.normal.transformDir(Vec3.unit_y);
    try testing.expect(n.approxEq(expected.transformDir(Vec3.unit_y).scale(0.25), 1e-5));
    // Mirrored instance.
    try testing.expectEqual(gltf.InstanceFlags.mirrored, scene.instances[1].flags);

    try testing.expectEqual(@as(usize, 1), scene.cameras.len);
    const cam = scene.cameras[0];
    try testing.expectEqual(@as(u32, 1), cam.node);
    try testing.expectEqual(@as(f32, 0.8), cam.yfov);
    try testing.expect(std.math.isInf(cam.zfar));
    try testing.expect(Mat4.approxEq(cam.world, root.mul(middle), 1e-5));

    try testing.expectEqual(@as(usize, 2), scene.lights.len);
    const spot = scene.lights[0];
    try testing.expectEqual(gltf.types.LightKind.spot, spot.kind);
    try testing.expect(spot.position.approxEq(Vec3.init(-9, 2, 1), 1e-5));
    try testing.expect(spot.direction.approxEq(expected.transformDir(Vec3.forward).normalize(), 1e-5));
    try testing.expectEqual(@as(f32, 20), spot.range);
    try testing.expectEqual(@as(f32, 0.5), spot.outer_cone_angle);
    const sun = scene.lights[1];
    try testing.expectEqual(gltf.types.LightKind.directional, sun.kind);
    try testing.expectEqual(@as(f32, 1), sun.intensity);
    try testing.expect(sun.direction.approxEq(Vec3.forward, 1e-6));

    // Bounds cover both instances.
    var expect_bounds = math.Aabb.empty;
    for (scene.instances) |i| expect_bounds = expect_bounds.merge(scene.primitives[0].bounds.transform(i.world));
    try testing.expect(scene.bounds.min.approxEq(expect_bounds.min, 1e-5));
    try testing.expect(scene.bounds.max.approxEq(expect_bounds.max, 1e-5));
}

test "missing tangents are generated with MikkTSpace; missing normals are flat" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try f.load(fixture("tangents.gltf"), .{});
    try testing.expectEqual(@as(usize, 2), scene.primitives.len);
    try testing.expectEqual(@as(u32, 2), scene.stats.generated_tangents);
    try testing.expectEqual(@as(u32, 1), scene.stats.generated_normals);

    for (scene.primitives) |prim| {
        try testing.expect(prim.attributes & gltf.Attribute.generated_tangent != 0);
        for (prim.vertex_offset..prim.vertex_offset + prim.vertex_count) |v| {
            const t = scene.tangents[v];
            const n = scene.normals[v];
            try testing.expectApproxEqAbs(@as(f32, 1), t.xyz().length(), 1e-4);
            try testing.expectApproxEqAbs(@as(f32, 1), n.length(), 1e-4);
            try testing.expectApproxEqAbs(@as(f32, 0), t.xyz().dot(n), 1e-4);
            try testing.expect(t.w == 1 or t.w == -1);
        }
    }
    // Flat quad with u along +X and v along -Y: tangent +X, bitangent (+V) = -Y.
    const quad = scene.primitives[0];
    try testing.expectEqual(@as(u32, 4), quad.vertex_count);
    for (quad.vertex_offset..quad.vertex_offset + quad.vertex_count) |v| {
        const t = scene.tangents[v];
        try testing.expect(t.xyz().approxEq(Vec3.unit_x, 1e-4));
        const bitangent = scene.normals[v].cross(t.xyz()).scale(t.w);
        try testing.expect(bitangent.approxEq(Vec3.init(0, -1, 0), 1e-4));
    }
    // The non-planar patch is split into two faces with different flat normals.
    const bumpy = scene.primitives[1];
    try testing.expect(bumpy.attributes & gltf.Attribute.generated_normal != 0);
    try testing.expectEqual(@as(u32, 6), bumpy.vertex_count);

    // KHR_texture_transform: T * R(90deg) * S(2, 3).
    const m = scene.materials[0].normal.uv_transform;
    const expected = [6]f32{ 0, 2, -3, 0, 0.5, 0.25 };
    for (m, expected) |a, b| try testing.expectApproxEqAbs(b, a, 1e-6);
    // The normal map image is linear and renormalized.
    try testing.expectEqual(gltf.ColorSpace.linear, scene.images[0].color_space);
    try testing.expectEqual(gltf.types.ImageKind.normal, scene.images[0].kind);
}

test "glb with images in buffer views, materials, samplers and mips" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try f.load(fixture("textured.glb"), .{});
    const m = scene.materials[0];
    try testing.expectEqual(gltf.AlphaMode.mask, m.alpha_mode);
    try testing.expectEqual(@as(f32, 0.3), m.alpha_cutoff);
    try testing.expectEqual(@as(u32, 1), m.double_sided);
    try testing.expectEqual(@as(f32, 0.25), m.metallic_factor);
    try testing.expectEqual(@as(f32, 0.5), m.normal_scale);
    // baseColor and emissive share one sRGB texture; the normal map is a separate linear one.
    try testing.expectEqual(m.base_color.texture, m.emissive.texture);
    try testing.expect(m.normal.texture != m.base_color.texture);
    try testing.expectEqual(gltf.none, m.occlusion.texture);
    try testing.expectEqual(@as(usize, 2), scene.textures.len);
    try testing.expectEqual(@as(usize, 2), scene.images.len);
    const color = scene.images[scene.textures[m.base_color.texture].image];
    const normal = scene.images[scene.textures[m.normal.texture].image];
    try testing.expectEqual(gltf.ColorSpace.srgb, color.color_space);
    try testing.expectEqual(gltf.ColorSpace.linear, normal.color_space);
    try testing.expectEqual(@as(u32, 4), color.width);
    try testing.expectEqual(@as(u32, 3), color.mip_count);
    const sampler = scene.textures[m.base_color.texture].sampler;
    try testing.expectEqual(gltf.types.Filter.nearest, sampler.mag_filter);
    try testing.expectEqual(gltf.types.Filter.linear, sampler.min_filter);
    try testing.expectEqual(gltf.types.Filter.nearest, sampler.mipmap_mode);
    try testing.expectEqual(gltf.types.Wrap.clamp_to_edge, sampler.wrap_u);
    try testing.expectEqual(gltf.types.Wrap.mirrored_repeat, sampler.wrap_v);
    // Pixels: every mip of the solid color image keeps the color.
    var total: u64 = 0;
    for (scene.images) |img| {
        for (scene.mips[img.first_mip..][0..img.mip_count]) |level| {
            try testing.expect(level.offset >= img.data_offset);
            try testing.expect(level.offset + level.size <= img.data_offset + img.data_size);
        }
        total += img.data_size;
    }
    try testing.expectEqual(@as(u64, scene.pixels.len), total);
    const last = scene.mips[color.first_mip + 2];
    try testing.expectEqualSlices(u8, &.{ 255, 128, 0, 255 }, scene.pixels[@intCast(last.offset)..][0..4]);
    const last_normal = scene.mips[normal.first_mip + 2];
    try testing.expectEqualSlices(u8, &.{ 128, 128, 255, 255 }, scene.pixels[@intCast(last_normal.offset)..][0..4]);
}

test "external buffer and image files with percent-encoded URIs" {
    const dir = ".zig-cache/kestrel-test/gltf";
    const files = [_]struct { []const u8, []const u8 }{
        .{ dir ++ "/external.gltf", fixture("external.gltf") },
        .{ dir ++ "/external data.bin", fixture("external data.bin") },
        .{ dir ++ "/external image.png", fixture("external image.png") },
    };
    for (files) |entry| {
        const file = try platform.file.File.create(entry[0]);
        defer file.close();
        try file.writeAll(entry[1]);
    }
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try gltf.loadFile(&f.arena, dir ++ "/external.gltf", .{});
    try testing.expectEqual(@as(usize, 3), scene.positions.len);
    try testing.expectEqual(@as(usize, 1), scene.images.len);
    try testing.expectEqual(@as(u32, 5), scene.images[0].width);
    try testing.expectEqual(@as(u32, 3), scene.images[0].height);
    try testing.expectEqualSlices(u8, &.{ 10, 200, 30, 255 }, scene.pixels[0..4]);
    try testing.expect(scene.stats.file_bytes > 0);

    // In-memory loads cannot reach the file system.
    try testing.expectError(error.UnsupportedUri, f.load(fixture("external.gltf"), .{}));
    try testing.expectError(error.FileNotFound, gltf.loadFile(&f.arena, dir ++ "/missing.gltf", .{}));
}

test "broken inputs return errors and leave the arena unchanged" {
    var f = try Fixture.init();
    defer f.deinit();
    const used = f.arena.stats().used;
    try testing.expectError(error.AccessorOutOfBounds, f.load(fixture("broken_accessor.gltf"), .{}));
    try testing.expectError(error.AccessorOutOfBounds, f.load(fixture("broken_view.gltf"), .{}));
    try testing.expectError(error.IndexOutOfRange, f.load(fixture("broken_index.gltf"), .{}));
    try testing.expectError(error.InvalidNodeHierarchy, f.load(fixture("broken_cycle.gltf"), .{}));
    try testing.expectError(error.UnsupportedExtension, f.load(fixture("broken_extension.gltf"), .{}));
    try testing.expectError(error.InvalidJson, f.load("{ \"asset\": { \"version\": \"2.0\" ", .{}));
    try testing.expectError(error.InvalidJson, f.load("not json", .{}));
    try testing.expectError(error.InvalidJson, f.load("{\"asset\":{}}", .{}));
    try testing.expectError(error.UnsupportedVersion, f.load("{\"asset\":{\"version\":\"1.0\"}}", .{}));
    // Dangling indices into other arrays.
    try testing.expectError(error.InvalidAccessor, f.load(
        \\{"asset":{"version":"2.0"},"meshes":[{"primitives":[{"attributes":{"POSITION":5}}]}]}
    , .{}));
    try testing.expectError(error.InvalidMesh, f.load(
        \\{"asset":{"version":"2.0"},"nodes":[{"mesh":3}]}
    , .{}));
    try testing.expectError(error.InvalidNodeHierarchy, f.load(
        \\{"asset":{"version":"2.0"},"scenes":[{"nodes":[7]}]}
    , .{}));
    try testing.expectError(error.InvalidJson, f.load(
        \\{"asset":{"version":"2.0"},"accessors":[{"componentType":5126,"count":-1,"type":"VEC3"}]}
    , .{}));
    try testing.expectEqual(used, f.arena.stats().used);

    const glb = fixture("textured.glb");
    try testing.expectError(error.InvalidGlb, f.load(glb[0..16], .{}));
    // Header claims more bytes than present.
    try testing.expectError(error.InvalidGlb, f.load(glb[0 .. glb.len - 4], .{}));
    // Consistent header but the BIN chunk is cut short.
    var cut: [2048]u8 = undefined;
    const short = cut[0 .. glb.len - 64];
    @memcpy(short, glb[0..short.len]);
    std.mem.writeInt(u32, short[8..12], @intCast(short.len), .little);
    try testing.expectError(error.InvalidGlb, f.load(short, .{}));
    // Truncation at every length must never crash.
    var len: usize = 0;
    while (len < glb.len) : (len += 7) {
        @memcpy(cut[0..len], glb[0..len]);
        if (len >= 12) std.mem.writeInt(u32, cut[8..12], @intCast(len), .little);
        if (f.load(cut[0..len], .{})) |_| return error.TestUnexpectedResult else |_| {}
    }
    try testing.expectEqual(used, f.arena.stats().used);
}

test "empty document loads to an empty scene" {
    var f = try Fixture.init();
    defer f.deinit();
    const scene = try f.load("{\"asset\":{\"version\":\"2.0\"}}", .{});
    try testing.expectEqual(@as(usize, 0), scene.meshes.len);
    try testing.expectEqual(@as(usize, 0), scene.instances.len);
    try testing.expect(scene.bounds.isEmpty());
}

test "reference assets load when present" {
    const path = "assets/external/BoxTextured/glTF/BoxTextured.gltf";
    var f = try Fixture.init();
    defer f.deinit();
    const scene = gltf.loadFile(&f.arena, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectEqual(@as(usize, 1), scene.instances.len);
    try testing.expectEqual(@as(u64, 12), scene.triangleCount());
    try testing.expectEqual(@as(usize, 1), scene.images.len);
    try testing.expectEqual(gltf.ColorSpace.srgb, scene.images[0].color_space);
    try testing.expectEqual(@as(u32, 9), scene.images[0].mip_count);
}

test "FlightHelmet geometry and materials load when present" {
    const path = "assets/external/FlightHelmet/glTF/FlightHelmet.gltf";
    var f = try Fixture.init();
    defer f.deinit();
    const scene = gltf.loadFile(&f.arena, path, no_images) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectEqual(@as(usize, 6), scene.instances.len);
    try testing.expectEqual(@as(usize, 6), scene.materials.len);
    try testing.expectEqual(@as(usize, 15), scene.textures.len);
    try testing.expectEqual(@as(u32, 0), scene.stats.generated_tangents);
    try testing.expectEqual(@as(usize, 0), scene.pixels.len);
    for (scene.primitives) |p| try testing.expect(p.attributes & gltf.Attribute.tangent != 0);
    for (scene.textures) |t| try testing.expect(t.image < scene.images.len);
}
