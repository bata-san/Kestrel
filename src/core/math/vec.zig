//! Small vector types. Storage is `extern struct` (GPU and C ABI friendly);
//! arithmetic goes through `@Vector` so the compiler emits SIMD.

const std = @import("std");

pub const V4 = @Vector(4, f32);

pub fn splat(v: f32) V4 {
    return @splat(v);
}

pub const Vec2 = extern struct {
    x: f32,
    y: f32,

    pub const zero: Vec2 = .{ .x = 0, .y = 0 };
    pub const one: Vec2 = .{ .x = 1, .y = 1 };

    pub fn init(x: f32, y: f32) Vec2 {
        return .{ .x = x, .y = y };
    }

    pub fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    pub fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    pub fn mul(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x * b.x, .y = a.y * b.y };
    }

    pub fn scale(a: Vec2, s: f32) Vec2 {
        return .{ .x = a.x * s, .y = a.y * s };
    }

    pub fn dot(a: Vec2, b: Vec2) f32 {
        return a.x * b.x + a.y * b.y;
    }

    /// Z component of the 3D cross product (signed parallelogram area).
    pub fn cross(a: Vec2, b: Vec2) f32 {
        return a.x * b.y - a.y * b.x;
    }

    pub fn length(a: Vec2) f32 {
        return @sqrt(a.dot(a));
    }

    pub fn normalize(a: Vec2) Vec2 {
        const len = a.length();
        if (len == 0) return zero;
        return a.scale(1.0 / len);
    }

    pub fn lerp(a: Vec2, b: Vec2, t: f32) Vec2 {
        return a.add(b.sub(a).scale(t));
    }

    pub fn approxEq(a: Vec2, b: Vec2, eps: f32) bool {
        return @abs(a.x - b.x) <= eps and @abs(a.y - b.y) <= eps;
    }
};

pub const Vec3 = extern struct {
    x: f32,
    y: f32,
    z: f32,

    pub const zero: Vec3 = .{ .x = 0, .y = 0, .z = 0 };
    pub const one: Vec3 = .{ .x = 1, .y = 1, .z = 1 };
    pub const unit_x: Vec3 = .{ .x = 1, .y = 0, .z = 0 };
    pub const unit_y: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    pub const unit_z: Vec3 = .{ .x = 0, .y = 0, .z = 1 };
    /// Convention (see README.md): right-handed, +Y up, -Z forward, +X right.
    pub const up: Vec3 = unit_y;
    pub const forward: Vec3 = .{ .x = 0, .y = 0, .z = -1 };
    pub const right: Vec3 = unit_x;

    pub fn init(x: f32, y: f32, z: f32) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }

    pub fn splatValue(v: f32) Vec3 {
        return .{ .x = v, .y = v, .z = v };
    }

    /// Lane 3 is `w`.
    pub fn simd(a: Vec3, w: f32) V4 {
        return .{ a.x, a.y, a.z, w };
    }

    pub fn fromSimd(v: V4) Vec3 {
        return .{ .x = v[0], .y = v[1], .z = v[2] };
    }

    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return fromSimd(a.simd(0) + b.simd(0));
    }

    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return fromSimd(a.simd(0) - b.simd(0));
    }

    pub fn mul(a: Vec3, b: Vec3) Vec3 {
        return fromSimd(a.simd(0) * b.simd(0));
    }

    /// Component-wise division. Division by zero follows IEEE rules.
    pub fn div(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x / b.x, .y = a.y / b.y, .z = a.z / b.z };
    }

    pub fn scale(a: Vec3, s: f32) Vec3 {
        return fromSimd(a.simd(0) * splat(s));
    }

    pub fn neg(a: Vec3) Vec3 {
        return .{ .x = -a.x, .y = -a.y, .z = -a.z };
    }

    pub fn dot(a: Vec3, b: Vec3) f32 {
        return @reduce(.Add, a.simd(0) * b.simd(0));
    }

    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{
            .x = a.y * b.z - a.z * b.y,
            .y = a.z * b.x - a.x * b.z,
            .z = a.x * b.y - a.y * b.x,
        };
    }

    pub fn lengthSq(a: Vec3) f32 {
        return a.dot(a);
    }

    pub fn length(a: Vec3) f32 {
        return @sqrt(a.dot(a));
    }

    /// Returns zero for a zero-length input instead of NaN.
    pub fn normalize(a: Vec3) Vec3 {
        const len = a.length();
        if (len == 0) return zero;
        return a.scale(1.0 / len);
    }

    pub fn lerp(a: Vec3, b: Vec3, t: f32) Vec3 {
        return fromSimd(a.simd(0) + (b.simd(0) - a.simd(0)) * splat(t));
    }

    pub fn min(a: Vec3, b: Vec3) Vec3 {
        return fromSimd(@min(a.simd(0), b.simd(0)));
    }

    pub fn max(a: Vec3, b: Vec3) Vec3 {
        return fromSimd(@max(a.simd(0), b.simd(0)));
    }

    pub fn abs(a: Vec3) Vec3 {
        return fromSimd(@abs(a.simd(0)));
    }

    pub fn distance(a: Vec3, b: Vec3) f32 {
        return a.sub(b).length();
    }

    pub fn approxEq(a: Vec3, b: Vec3, eps: f32) bool {
        return @reduce(.And, @abs(a.simd(0) - b.simd(0)) <= splat(eps));
    }
};

pub const Vec4 = extern struct {
    x: f32 align(16),
    y: f32,
    z: f32,
    w: f32,

    pub const zero: Vec4 = .{ .x = 0, .y = 0, .z = 0, .w = 0 };

    pub fn init(x: f32, y: f32, z: f32, w: f32) Vec4 {
        return .{ .x = x, .y = y, .z = z, .w = w };
    }

    pub fn fromVec3(v: Vec3, w: f32) Vec4 {
        return .{ .x = v.x, .y = v.y, .z = v.z, .w = w };
    }

    pub fn xyz(a: Vec4) Vec3 {
        return .{ .x = a.x, .y = a.y, .z = a.z };
    }

    pub fn simd(a: Vec4) V4 {
        return .{ a.x, a.y, a.z, a.w };
    }

    pub fn fromSimd(v: V4) Vec4 {
        return .{ .x = v[0], .y = v[1], .z = v[2], .w = v[3] };
    }

    pub fn add(a: Vec4, b: Vec4) Vec4 {
        return fromSimd(a.simd() + b.simd());
    }

    pub fn sub(a: Vec4, b: Vec4) Vec4 {
        return fromSimd(a.simd() - b.simd());
    }

    pub fn mul(a: Vec4, b: Vec4) Vec4 {
        return fromSimd(a.simd() * b.simd());
    }

    pub fn scale(a: Vec4, s: f32) Vec4 {
        return fromSimd(a.simd() * splat(s));
    }

    pub fn dot(a: Vec4, b: Vec4) f32 {
        return @reduce(.Add, a.simd() * b.simd());
    }

    pub fn length(a: Vec4) f32 {
        return @sqrt(a.dot(a));
    }

    pub fn normalize(a: Vec4) Vec4 {
        const len = a.length();
        if (len == 0) return zero;
        return a.scale(1.0 / len);
    }

    pub fn lerp(a: Vec4, b: Vec4, t: f32) Vec4 {
        return fromSimd(a.simd() + (b.simd() - a.simd()) * splat(t));
    }

    pub fn approxEq(a: Vec4, b: Vec4, eps: f32) bool {
        return @reduce(.And, @abs(a.simd() - b.simd()) <= splat(eps));
    }
};

comptime {
    std.debug.assert(@sizeOf(Vec2) == 8);
    std.debug.assert(@sizeOf(Vec3) == 12);
    std.debug.assert(@sizeOf(Vec4) == 16 and @alignOf(Vec4) == 16);
}

const testing = std.testing;

test "vector basics" {
    const a = Vec3.init(1, 2, 3);
    const b = Vec3.init(4, 5, 6);
    try testing.expectEqual(@as(f32, 32), a.dot(b));
    try testing.expect(a.cross(b).approxEq(Vec3.init(-3, 6, -3), 0));
    // Right-handed: x cross y = z.
    try testing.expect(Vec3.unit_x.cross(Vec3.unit_y).approxEq(Vec3.unit_z, 0));
    try testing.expectApproxEqAbs(@as(f32, 1), Vec3.init(3, 4, 12).normalize().length(), 1e-6);
    try testing.expect(Vec3.zero.normalize().approxEq(Vec3.zero, 0));
    try testing.expect(a.lerp(b, 0.5).approxEq(Vec3.init(2.5, 3.5, 4.5), 1e-6));
    try testing.expect(Vec2.init(1, 0).cross(Vec2.init(0, 1)) == 1);
    try testing.expectEqual(@as(f32, 30), Vec4.init(1, 2, 3, 4).dot(Vec4.init(1, 2, 3, 4)));
}
