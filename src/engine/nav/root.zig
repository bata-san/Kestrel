const std = @import("std");

pub const Vec3 = extern struct { x: f32, y: f32, z: f32 };
pub const Config = extern struct {
    cell_size: f32 = 0.25,
    cell_height: f32 = 0.15,
    agent_radius: f32 = 0.35,
    agent_height: f32 = 1.8,
    agent_climb: f32 = 0.45,
    agent_slope: f32 = 45,
};
const Native = opaque {};
extern fn kestrel_nav_build(vertices: [*]const Vec3, vertex_count: c_int, indices: [*]const c_int, index_count: c_int, config: *const Config) ?*Native;
extern fn kestrel_nav_destroy(nav: *Native) void;
extern fn kestrel_nav_nearest(nav: *Native, point: Vec3, extent: Vec3, out: *Vec3) c_int;
extern fn kestrel_nav_path(nav: *Native, start: Vec3, end: Vec3, extent: Vec3, points: [*]Vec3, capacity: c_int) c_int;
extern fn kestrel_nav_polygon_count(nav: *Native) u32;

pub const NavMesh = struct {
    native: *Native,
    pub fn build(vertices: []const Vec3, indices: []const c_int, config: Config) !NavMesh {
        const nv = std.math.cast(c_int, vertices.len) orelse return error.TooManyVertices;
        const ni = std.math.cast(c_int, indices.len) orelse return error.TooManyIndices;
        return .{ .native = kestrel_nav_build(vertices.ptr, nv, indices.ptr, ni, &config) orelse return error.CannotBuildNavMesh };
    }
    pub fn deinit(self: *NavMesh) void {
        kestrel_nav_destroy(self.native);
        self.* = undefined;
    }
    pub fn polygonCount(self: *NavMesh) u32 {
        return kestrel_nav_polygon_count(self.native);
    }
    pub fn nearest(self: *NavMesh, point: Vec3, extent: Vec3) ?Vec3 {
        var result: Vec3 = undefined;
        return if (kestrel_nav_nearest(self.native, point, extent, &result) != 0) result else null;
    }
    pub fn path(self: *NavMesh, start: Vec3, end: Vec3, extent: Vec3, points: []Vec3) ![]Vec3 {
        const capacity = std.math.cast(c_int, points.len) orelse return error.OutputTooLarge;
        const count = kestrel_nav_path(self.native, start, end, extent, points.ptr, capacity);
        if (count < 0) return error.PathQueryFailed;
        if (count == 0) return error.NoPath;
        return points[0..@intCast(count)];
    }
};

const floor = [_]Vec3{
    .{ .x = -5, .y = 0, .z = -5 },
    .{ .x = -5, .y = 0, .z = 5 },
    .{ .x = 5, .y = 0, .z = 5 },
    .{ .x = 5, .y = 0, .z = -5 },
};
const floor_indices = [_]c_int{ 0, 1, 2, 0, 2, 3 };
test "walkable floor and straight path" {
    var nav = try NavMesh.build(&floor, &floor_indices, .{});
    defer nav.deinit();
    try std.testing.expect(nav.polygonCount() > 0);
    const extent: Vec3 = .{ .x = 0.5, .y = 2, .z = 0.5 };
    const start: Vec3 = .{ .x = -3, .y = 0, .z = -2 };
    const end: Vec3 = .{ .x = 3, .y = 0, .z = 2 };
    try std.testing.expect(nav.nearest(start, extent) != null);
    var points: [32]Vec3 = undefined;
    const path = try nav.path(start, end, extent, &points);
    try std.testing.expectEqual(@as(usize, 2), path.len);
    try std.testing.expectApproxEqAbs(end.x, path[path.len - 1].x, 0.05);
}
test "invalid mesh and disconnected query" {
    try std.testing.expectError(error.CannotBuildNavMesh, NavMesh.build(&floor, &.{ 0, 1, 9 }, .{}));
    var nav = try NavMesh.build(&floor, &floor_indices, .{});
    defer nav.deinit();
    var points: [32]Vec3 = undefined;
    try std.testing.expectError(error.NoPath, nav.path(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 50, .y = 0, .z = 0 }, .{ .x = 0.5, .y = 2, .z = 0.5 }, &points));
}
