const std = @import("std");
const bvh = @import("root.zig");
const Vec3 = bvh.Vec3;
const Triangle = bvh.Triangle;
const Ray = bvh.Ray;
const Aabb = bvh.Aabb;
const Mat4 = bvh.Mat4;

fn compare(tree: *const bvh.Tree, triangles: []const Triangle, ray: Ray) !void {
    const reference = bvh.bruteForce(triangles, ray, 0, 1000);
    try std.testing.expectEqual(reference, bvh.trace(tree, triangles, ray, 0, 1000, false));
    try std.testing.expectEqual(reference != null, bvh.trace(tree, triangles, ray, 0, 1000, true) != null);
}

test "BVH4 and BVH8 agree with brute force before and after refit" {
    var triangles: [257]Triangle = undefined;
    for (triangles[0..256], 0..) |*triangle, i| {
        const x: f32 = @floatFromInt(i % 16);
        const y: f32 = @floatFromInt(i / 16);
        const z: f32 = @floatFromInt(i % 3);
        triangle.* = .{ .a = Vec3.init(x, y, z), .b = Vec3.init(x + 1, y, z), .c = Vec3.init(x, y + 1, z) };
    }
    triangles[256] = .{ .a = Vec3.zero, .b = Vec3.zero, .c = Vec3.zero };
    var boxes: [triangles.len]Aabb = undefined;
    for ([_]bvh.Width{ .four, .eight }) |width| {
        var tree = try bvh.Tree.init(std.testing.allocator, triangles.len, width);
        defer tree.deinit(std.testing.allocator);
        bvh.triangleBounds(&triangles, &boxes, null);
        try tree.rebuild(&boxes);
        try std.testing.expect(tree.validateQuantization(&boxes));
        for (0..512) |i| {
            const x = @as(f32, @floatFromInt(i % 32)) * 0.5;
            const y = @as(f32, @floatFromInt(i / 32));
            try compare(&tree, &triangles, Ray.init(Vec3.init(x, y, 10), Vec3.init(0, 0, -1)));
        }
        const count = tree.node_count;
        for (&triangles) |*triangle| {
            triangle.a.z += 1.5;
            triangle.b.z += 1.5;
            triangle.c.z += 1.5;
        }
        bvh.triangleBounds(&triangles, &boxes, null);
        try tree.refit(&boxes);
        try std.testing.expectEqual(count, tree.node_count);
        try std.testing.expect(tree.validateQuantization(&boxes));
        for (0..256) |i| {
            const x = @as(f32, @floatFromInt(i % 16)) + 0.1;
            const y = @as(f32, @floatFromInt(i / 16)) + 0.1;
            try compare(&tree, &triangles, Ray.init(Vec3.init(x, y, 10), Vec3.init(0, 0, -1)));
        }
    }
}

test "two levels preserve ray t under nonuniform scale and rotation" {
    const triangles = [_]Triangle{.{ .a = Vec3.init(-1, -1, 0), .b = Vec3.init(1, -1, 0), .c = Vec3.init(0, 1, 0) }};
    var boxes: [1]Aabb = undefined;
    bvh.triangleBounds(&triangles, &boxes, null);
    var blas = try bvh.Tree.init(std.testing.allocator, 1, .eight);
    defer blas.deinit(std.testing.allocator);
    try blas.rebuild(&boxes);
    const mesh = [_]bvh.Blas{.{ .tree = &blas, .triangles = &triangles }};
    const rotation: Mat4 = .{ .m = .{ 0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } };
    const world = Mat4.translation(Vec3.init(3, 2, 5)).mul(rotation).mul(Mat4.scaling(Vec3.init(2, 3, 4)));
    const instances = [_]bvh.Instance{try bvh.Instance.init(world, 0)};
    var tlas = try bvh.Tree.init(std.testing.allocator, 1, .eight);
    defer tlas.deinit(std.testing.allocator);
    try bvh.rebuildTlas(&tlas, &instances, &mesh, &boxes);
    try std.testing.expect(tlas.validateQuantization(&boxes));
    const ray = Ray.init(Vec3.init(3, 2, 10), Vec3.init(0, 0, -1));
    const hit = bvh.traceScene(&tlas, &instances, &mesh, ray, 0, 100, false).?;
    try std.testing.expectEqual(@as(f32, 5), hit.t);
    try std.testing.expectEqual(@as(u32, 0), hit.triangle);
    try std.testing.expect(bvh.traceScene(&tlas, &instances, &mesh, ray, 0, 4, true) == null);
}

test "empty tree and invalid bounds" {
    var tree = try bvh.Tree.init(std.testing.allocator, 1, .eight);
    defer tree.deinit(std.testing.allocator);
    try tree.rebuild(&.{});
    try std.testing.expect(tree.packedNodes().len == 0);
    try std.testing.expectError(error.InvalidBounds, tree.rebuild(&.{Aabb.empty}));
}
