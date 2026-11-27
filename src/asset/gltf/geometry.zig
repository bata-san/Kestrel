//! Per-primitive vertex processing: topology conversion, flat normals,
//! MikkTSpace tangents and vertex welding. Works on temporary streams in the
//! scratch allocator; the loader copies the result into the output arrays.

const std = @import("std");
const core = @import("core");
const c_alloc = @import("../c_alloc.zig");

const math = core.math;
const Vec2 = math.Vec2;
const Vec3 = math.Vec3;
const Vec4 = math.Vec4;
const Arena = core.memory.Arena;

pub const Error = error{ InvalidPrimitive, OutOfMemory };

/// Packed vertex used as the welding key. All streams of one vertex.
pub const Vertex = extern struct {
    position: Vec3,
    normal: Vec3,
    tangent: Vec4,
    uv0: Vec2,
    uv1: Vec2,
    color: Vec4,
};

pub const Streams = struct {
    positions: []Vec3,
    normals: []Vec3,
    tangents: []Vec4,
    uv0: []Vec2,
    uv1: []Vec2,
    colors: []Vec4,

    pub fn alloc(allocator: std.mem.Allocator, n: usize) error{OutOfMemory}!Streams {
        return .{
            .positions = try allocator.alloc(Vec3, n),
            .normals = try allocator.alloc(Vec3, n),
            .tangents = try allocator.alloc(Vec4, n),
            .uv0 = try allocator.alloc(Vec2, n),
            .uv1 = try allocator.alloc(Vec2, n),
            .colors = try allocator.alloc(Vec4, n),
        };
    }

    pub fn len(self: Streams) usize {
        return self.positions.len;
    }

    fn get(self: Streams, i: usize) Vertex {
        return .{
            .position = self.positions[i],
            .normal = self.normals[i],
            .tangent = self.tangents[i],
            .uv0 = self.uv0[i],
            .uv1 = self.uv1[i],
            .color = self.colors[i],
        };
    }

    fn set(self: Streams, i: usize, v: Vertex) void {
        self.positions[i] = v.position;
        self.normals[i] = v.normal;
        self.tangents[i] = v.tangent;
        self.uv0[i] = v.uv0;
        self.uv1[i] = v.uv1;
        self.colors[i] = v.color;
    }
};

pub const Mode = enum(u32) {
    points = 0,
    lines = 1,
    line_loop = 2,
    line_strip = 3,
    triangles = 4,
    triangle_strip = 5,
    triangle_fan = 6,
    _,
};

/// Convert indices of a triangle topology to a triangle list.
pub fn toTriangleList(allocator: std.mem.Allocator, mode: Mode, indices: []const u32) Error![]u32 {
    switch (mode) {
        .triangles => {
            if (indices.len % 3 != 0) return error.InvalidPrimitive;
            return @constCast(indices);
        },
        .triangle_strip, .triangle_fan => {
            if (indices.len < 3) return error.InvalidPrimitive;
            const tris = indices.len - 2;
            const out = try allocator.alloc(u32, tris * 3);
            for (0..tris) |i| {
                const t = out[i * 3 ..][0..3];
                if (mode == .triangle_strip) {
                    // p_i = {v_i, v_(i + 1 + i % 2), v_(i + 2 - i % 2)} keeps the winding of the first triangle.
                    t.* = .{ indices[i], indices[i + 1 + i % 2], indices[i + 2 - i % 2] };
                } else {
                    t.* = .{ indices[i + 1], indices[i + 2], indices[0] };
                }
            }
            return out;
        },
        else => return error.InvalidPrimitive,
    }
}

/// One vertex per index (the result's indices are 0, 1, 2, ...).
pub fn unweld(allocator: std.mem.Allocator, streams: Streams, indices: []const u32) error{OutOfMemory}!Streams {
    const out = try Streams.alloc(allocator, indices.len);
    for (indices, 0..) |index, i| out.set(i, streams.get(index));
    return out;
}

/// Face normals for an unwelded triangle list. Degenerate triangles get +Z.
pub fn flatNormals(streams: Streams) void {
    var i: usize = 0;
    while (i + 3 <= streams.len()) : (i += 3) {
        const p = streams.positions[i..][0..3];
        const n = p[1].sub(p[0]).cross(p[2].sub(p[0]));
        const len_sq = n.lengthSq();
        const normal = if (len_sq > 0 and std.math.isFinite(len_sq)) n.scale(1.0 / @sqrt(len_sq)) else Vec3.unit_z;
        @memset(streams.normals[i..][0..3], normal);
    }
}

/// Any unit tangent perpendicular to the normal (w = 1). Used when there are no UVs.
pub fn fallbackTangents(streams: Streams) void {
    for (streams.normals, streams.tangents) |n, *t| {
        const axis = if (@abs(n.x) < 0.9) Vec3.unit_x else Vec3.unit_y;
        const tangent = axis.sub(n.scale(n.dot(axis)));
        const len_sq = tangent.lengthSq();
        const unit = if (len_sq > 1e-12) tangent.scale(1.0 / @sqrt(len_sq)) else Vec3.unit_x;
        t.* = Vec4.fromVec3(unit, 1);
    }
}

const MikkInterface = extern struct {
    get_num_faces: *const fn (*const MikkContext) callconv(.c) c_int,
    get_num_vertices_of_face: *const fn (*const MikkContext, c_int) callconv(.c) c_int,
    get_position: *const fn (*const MikkContext, [*]f32, c_int, c_int) callconv(.c) void,
    get_normal: *const fn (*const MikkContext, [*]f32, c_int, c_int) callconv(.c) void,
    get_tex_coord: *const fn (*const MikkContext, [*]f32, c_int, c_int) callconv(.c) void,
    set_tspace_basic: ?*const fn (*const MikkContext, [*]const f32, f32, c_int, c_int) callconv(.c) void,
    set_tspace: ?*const anyopaque,
};

const MikkContext = extern struct {
    interface: *const MikkInterface,
    user_data: ?*anyopaque,
};

extern fn genTangSpaceDefault(context: *const MikkContext) c_int;

const MikkMesh = struct {
    streams: Streams,
    uvs: []const Vec2,

    fn from(context: *const MikkContext) *MikkMesh {
        return @ptrCast(@alignCast(context.user_data.?));
    }

    fn corner(face: c_int, vert: c_int) usize {
        return @as(usize, @intCast(face)) * 3 + @as(usize, @intCast(vert));
    }

    fn numFaces(context: *const MikkContext) callconv(.c) c_int {
        return @intCast(from(context).streams.len() / 3);
    }

    fn numVerticesOfFace(_: *const MikkContext, _: c_int) callconv(.c) c_int {
        return 3;
    }

    fn position(context: *const MikkContext, out: [*]f32, face: c_int, vert: c_int) callconv(.c) void {
        const p = from(context).streams.positions[corner(face, vert)];
        out[0..3].* = .{ p.x, p.y, p.z };
    }

    fn normal(context: *const MikkContext, out: [*]f32, face: c_int, vert: c_int) callconv(.c) void {
        const n = from(context).streams.normals[corner(face, vert)];
        out[0..3].* = .{ n.x, n.y, n.z };
    }

    fn texCoord(context: *const MikkContext, out: [*]f32, face: c_int, vert: c_int) callconv(.c) void {
        const uv = from(context).uvs[corner(face, vert)];
        out[0..2].* = .{ uv.x, uv.y };
    }

    fn setBasic(context: *const MikkContext, tangent: [*]const f32, sign: f32, face: c_int, vert: c_int) callconv(.c) void {
        from(context).streams.tangents[corner(face, vert)] = Vec4.init(tangent[0], tangent[1], tangent[2], sign);
    }

    const interface: MikkInterface = .{
        .get_num_faces = numFaces,
        .get_num_vertices_of_face = numVerticesOfFace,
        .get_position = position,
        .get_normal = normal,
        .get_tex_coord = texCoord,
        .set_tspace_basic = setBasic,
        .set_tspace = null,
    };
};

/// Generate MikkTSpace tangents for an unwelded triangle list using `uvs`
/// (one per vertex). MikkTSpace's temporary memory comes from `scratch`.
pub fn mikkTangents(scratch: *Arena, streams: Streams, uvs: []const Vec2) Error!void {
    std.debug.assert(streams.len() % 3 == 0 and uvs.len == streams.len());
    if (streams.len() / 3 > std.math.maxInt(c_int)) return error.InvalidPrimitive;
    var mesh: MikkMesh = .{ .streams = streams, .uvs = uvs };
    const context: MikkContext = .{ .interface = &MikkMesh.interface, .user_data = &mesh };
    const mark = scratch.mark();
    defer scratch.resetTo(mark);
    const scope = c_alloc.begin(scratch);
    defer scope.end();
    if (genTangSpaceDefault(&context) == 0) return error.OutOfMemory;
}

const WeldContext = struct {
    pub fn hash(_: WeldContext, v: Vertex) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&v));
    }
    pub fn eql(_: WeldContext, a: Vertex, b: Vertex) bool {
        return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    }
};

pub const Welded = struct { streams: Streams, indices: []u32 };

/// Merge bitwise-identical vertices of an unwelded triangle list.
pub fn weld(allocator: std.mem.Allocator, streams: Streams) error{OutOfMemory}!Welded {
    const n = streams.len();
    var map: std.HashMapUnmanaged(Vertex, u32, WeldContext, std.hash_map.default_max_load_percentage) = .empty;
    try map.ensureTotalCapacityContext(allocator, @intCast(n), .{});
    const indices = try allocator.alloc(u32, n);
    var unique: u32 = 0;
    for (0..n) |i| {
        var v = streams.get(i);
        // -0.0 and +0.0 must weld: adding +0.0 turns -0.0 into +0.0.
        const floats: *[@sizeOf(Vertex) / 4]f32 = @ptrCast(&v);
        for (floats) |*x| x.* += 0.0;
        const entry = map.getOrPutAssumeCapacityContext(v, .{});
        if (!entry.found_existing) {
            entry.value_ptr.* = unique;
            streams.set(unique, v);
            unique += 1;
        }
        indices[i] = entry.value_ptr.*;
    }
    return .{
        .streams = .{
            .positions = streams.positions[0..unique],
            .normals = streams.normals[0..unique],
            .tangents = streams.tangents[0..unique],
            .uv0 = streams.uv0[0..unique],
            .uv1 = streams.uv1[0..unique],
            .colors = streams.colors[0..unique],
        },
        .indices = indices,
    };
}
