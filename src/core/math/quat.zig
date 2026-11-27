//! Unit quaternions (Hamilton convention, x/y/z imaginary, w real).
//! Rotating a vector is `q * v * conj(q)`; `a.mul(b)` applies `b` first, then `a`.

const std = @import("std");
const vec = @import("vec.zig");
const Vec3 = vec.Vec3;
const V4 = vec.V4;

pub const Quat = extern struct {
    x: f32 align(16),
    y: f32,
    z: f32,
    w: f32,

    pub const identity: Quat = .{ .x = 0, .y = 0, .z = 0, .w = 1 };

    pub fn init(x: f32, y: f32, z: f32, w: f32) Quat {
        return .{ .x = x, .y = y, .z = z, .w = w };
    }

    pub fn simd(q: Quat) V4 {
        return .{ q.x, q.y, q.z, q.w };
    }

    pub fn fromSimd(v: V4) Quat {
        return .{ .x = v[0], .y = v[1], .z = v[2], .w = v[3] };
    }

    /// `axis` must be normalized. Positive angles rotate counter-clockwise when
    /// looking down the axis toward the origin (right-hand rule).
    pub fn fromAxisAngle(axis: Vec3, radians: f32) Quat {
        const half = radians * 0.5;
        const s = @sin(half);
        return .{ .x = axis.x * s, .y = axis.y * s, .z = axis.z * s, .w = @cos(half) };
    }

    pub fn mul(a: Quat, b: Quat) Quat {
        return .{
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        };
    }

    pub fn conjugate(q: Quat) Quat {
        return .{ .x = -q.x, .y = -q.y, .z = -q.z, .w = q.w };
    }

    /// Equals the conjugate for unit quaternions.
    pub fn inverse(q: Quat) Quat {
        const len_sq = q.dot(q);
        if (len_sq == 0) return identity;
        return fromSimd(q.conjugate().simd() / vec.splat(len_sq));
    }

    pub fn dot(a: Quat, b: Quat) f32 {
        return @reduce(.Add, a.simd() * b.simd());
    }

    pub fn length(q: Quat) f32 {
        return @sqrt(q.dot(q));
    }

    pub fn normalize(q: Quat) Quat {
        const len = q.length();
        if (len == 0) return identity;
        return fromSimd(q.simd() / vec.splat(len));
    }

    pub fn rotate(q: Quat, v: Vec3) Vec3 {
        // v' = v + 2w(u x v) + 2u x (u x v), with u = q.xyz.
        const u = Vec3.init(q.x, q.y, q.z);
        const t = u.cross(v).scale(2);
        return v.add(t.scale(q.w)).add(u.cross(t));
    }

    /// Normalized linear interpolation along the shortest arc.
    pub fn nlerp(a: Quat, b: Quat, t: f32) Quat {
        const sign: f32 = if (a.dot(b) < 0) -1 else 1;
        const bv = b.simd() * vec.splat(sign);
        return fromSimd(a.simd() + (bv - a.simd()) * vec.splat(t)).normalize();
    }

    /// Spherical interpolation along the shortest arc. t=0 gives a, t=1 gives b
    /// (or -b, which is the same rotation).
    pub fn slerp(a: Quat, b: Quat, t: f32) Quat {
        var cos_theta = a.dot(b);
        var bv = b.simd();
        if (cos_theta < 0) {
            cos_theta = -cos_theta;
            bv = -bv;
        }
        if (cos_theta > 0.9995) return nlerp(a, fromSimd(bv), t);
        const theta = std.math.acos(cos_theta);
        const sin_theta = @sin(theta);
        const wa = @sin((1 - t) * theta) / sin_theta;
        const wb = @sin(t * theta) / sin_theta;
        return fromSimd(a.simd() * vec.splat(wa) + bv * vec.splat(wb));
    }

    /// Euler angles in radians: x = pitch (about +X), y = yaw (about +Y), z = roll (about +Z).
    /// Intrinsic Y-X-Z order: q = yaw * pitch * roll (roll is applied first to a vector).
    pub fn fromEuler(e: Vec3) Quat {
        const qy = fromAxisAngle(Vec3.unit_y, e.y);
        const qx = fromAxisAngle(Vec3.unit_x, e.x);
        const qz = fromAxisAngle(Vec3.unit_z, e.z);
        return qy.mul(qx).mul(qz);
    }

    /// Inverse of `fromEuler`. Pitch is in [-pi/2, pi/2]; at gimbal lock roll is set to 0.
    pub fn toEuler(q: Quat) Vec3 {
        const n = q.normalize();
        const x = n.x;
        const y = n.y;
        const z = n.z;
        const w = n.w;
        // Matrix entries of R = Ry * Rx * Rz (row, column).
        const m12 = 2 * (y * z - w * x); // -sin(pitch)
        const sp = std.math.clamp(-m12, -1.0, 1.0);
        const pitch = std.math.asin(sp);
        if (@abs(sp) > 0.99999) {
            const m00 = 1 - 2 * (y * y + z * z);
            const m20 = 2 * (x * z - w * y);
            return .{ .x = pitch, .y = std.math.atan2(-m20, m00), .z = 0 };
        }
        const m02 = 2 * (x * z + w * y);
        const m22 = 1 - 2 * (x * x + y * y);
        const m10 = 2 * (x * y + w * z);
        const m11 = 1 - 2 * (x * x + z * z);
        return .{ .x = pitch, .y = std.math.atan2(m02, m22), .z = std.math.atan2(m10, m11) };
    }

    /// Same rotation (q and -q compare equal).
    pub fn approxEqRotation(a: Quat, b: Quat, eps: f32) bool {
        return @abs(@abs(a.dot(b)) - 1) <= eps;
    }

    pub fn approxEq(a: Quat, b: Quat, eps: f32) bool {
        return @reduce(.And, @abs(a.simd() - b.simd()) <= vec.splat(eps));
    }
};

const testing = std.testing;

test "quaternion rotation follows the right-hand rule" {
    const q = Quat.fromAxisAngle(Vec3.unit_y, std.math.pi / 2.0);
    // Yaw +90 degrees turns forward (-Z) to the left (-X).
    try testing.expect(q.rotate(Vec3.forward).approxEq(Vec3.init(-1, 0, 0), 1e-6));
    const qz = Quat.fromAxisAngle(Vec3.unit_z, std.math.pi / 2.0);
    try testing.expect(qz.rotate(Vec3.unit_x).approxEq(Vec3.unit_y, 1e-6));
    // Composition: mul(a, b) applies b first.
    const ab = q.mul(qz);
    try testing.expect(ab.rotate(Vec3.unit_x).approxEq(q.rotate(qz.rotate(Vec3.unit_x)), 1e-6));
    try testing.expect(q.mul(q.inverse()).approxEq(Quat.identity, 1e-6));
}

test "slerp endpoints and midpoint" {
    const a = Quat.fromAxisAngle(Vec3.unit_y, 0.2);
    const b = Quat.fromAxisAngle(Vec3.unit_y, 1.4);
    try testing.expect(Quat.slerp(a, b, 0).approxEqRotation(a, 1e-6));
    try testing.expect(Quat.slerp(a, b, 1).approxEqRotation(b, 1e-6));
    try testing.expect(Quat.slerp(a, b, 0.5).approxEqRotation(Quat.fromAxisAngle(Vec3.unit_y, 0.8), 1e-6));
    // Shortest arc: negated endpoint gives the same rotations.
    const nb = Quat.fromSimd(-b.simd());
    try testing.expect(Quat.slerp(a, nb, 0.5).approxEqRotation(Quat.fromAxisAngle(Vec3.unit_y, 0.8), 1e-6));
}

test "euler round trip" {
    const cases = [_]Vec3{
        Vec3.init(0.3, -1.2, 0.7),
        Vec3.init(-0.5, 2.5, -2.0),
        Vec3.init(0, 0, 0),
        Vec3.init(1.0, 0.1, -3.0),
    };
    for (cases) |e| {
        const back = Quat.fromEuler(e).toEuler();
        try testing.expect(back.approxEq(e, 1e-5));
    }
    // Gimbal lock still reproduces the same rotation.
    const locked = Quat.fromEuler(Vec3.init(std.math.pi / 2.0, 0.4, 0.3));
    try testing.expect(Quat.fromEuler(locked.toEuler()).approxEqRotation(locked, 1e-5));
}
