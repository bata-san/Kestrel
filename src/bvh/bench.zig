const std = @import("std");
const bvh = @import("bvh");
const core = @import("core");
const platform = @import("platform");
const Vec3 = bvh.Vec3;
const Arena = core.memory.Arena;
const time = platform.time;

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    platform.console.write(std.fmt.bufPrint(&buf, fmt, args) catch unreachable);
}

fn elapsed(start: time.Ticks) f64 {
    return time.ticksToSeconds(time.now() - start) * 1000.0;
}

pub fn main() !void {
    const count = 1_000_000;
    const instance_count = 10_000;
    const rays = 100_000;
    var arena = try Arena.init(512 * 1024 * 1024);
    defer arena.deinit() catch unreachable;
    const triangles = try arena.allocSlice(bvh.Triangle, count);
    const boxes = try arena.allocSlice(bvh.Aabb, count);
    const instances = try arena.allocSlice(bvh.Instance, instance_count);
    const instance_boxes = try arena.allocSlice(bvh.Aabb, instance_count);
    for (triangles, 0..) |*triangle, i| {
        const x: f32 = @floatFromInt(i % 1000);
        const y: f32 = @floatFromInt(i / 1000);
        const z: f32 = @as(f32, @floatFromInt(i % 17)) * 0.05;
        triangle.* = .{ .a = Vec3.init(x, y, z), .b = Vec3.init(x + 0.9, y, z), .c = Vec3.init(x, y + 0.9, z) };
    }
    print("BVH benchmark: {d} procedural triangles, {d} instances, {d} rays, serial build\n", .{ count, instance_count, rays });
    for ([_]bvh.Width{ .four, .eight }) |width| {
        const mark = arena.mark();
        defer arena.resetTo(mark);
        const alloc = arena.allocator();
        var tree = try bvh.Tree.init(alloc, count, width);
        var tlas = try bvh.Tree.init(alloc, instance_count, width);
        const before = arena.stats().used;
        bvh.triangleBounds(triangles, boxes, null);
        var t = time.now();
        try tree.rebuild(boxes);
        const build_ms = elapsed(t);
        const packed_bytes = tree.packedNodes().len * @sizeOf(bvh.Node) + tree.primitiveIndices().len * @sizeOf(u32);
        const mesh = [_]bvh.Blas{.{ .tree = &tree, .triangles = triangles }};
        for (instances, 0..) |*instance, i| {
            instance.* = try bvh.Instance.init(bvh.Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i % 100)) * 1100, 0, @as(f32, @floatFromInt(i / 100)) * 2)), 0);
        }
        t = time.now();
        try bvh.rebuildTlas(&tlas, instances, &mesh, instance_boxes);
        const tlas_ms = elapsed(t);
        t = time.now();
        try tree.refit(boxes);
        const refit_ms = elapsed(t);
        t = time.now();
        var hits: usize = 0;
        for (0..rays) |i| {
            const x: f32 = @floatFromInt((i * 997) % 1000);
            const y: f32 = @floatFromInt((i * 733) % 1000);
            if (bvh.trace(&tree, triangles, bvh.Ray.init(Vec3.init(x + 0.2, y + 0.2, 4), Vec3.init(0, 0, -1)), 0, 100, false) != null) hits += 1;
        }
        const ray_ms = elapsed(t);
        if (arena.stats().used != before or hits != rays) return error.BenchmarkUnexpectedResult;
        print("BVH{d}: build_ms={d:.3}, refit_ms={d:.3}, tlas_ms={d:.3}, trace_ms={d:.3}, Mrays_s={d:.3}, packed_bytes={d}, reserved_bytes={d}, hits={d}\n", .{
            @intFromEnum(width), build_ms, refit_ms, tlas_ms, ray_ms, @as(f64, @floatFromInt(rays)) / (ray_ms * 1000.0), packed_bytes, tree.reservedBytes(), hits,
        });
    }
}
