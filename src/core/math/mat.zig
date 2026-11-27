//! Column-major matrices (same memory order as GLSL/Slang column-major and
//! Vulkan shader defaults). Element (row r, column c) is `m[c * N + r]`.
//! Vectors are columns: `M * v`, and `a.mul(b)` applies `b` first.

const std = @import("std");
const vec = @import("vec.zig");
const Quat = @import("quat.zig").Quat;
const Vec3 = vec.Vec3;
const Vec4 = vec.Vec4;
const V4 = vec.V4;

pub const Mat3 = extern struct {
    m: [9]f32,

    pub const identity: Mat3 = .{ .m = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 } };

    pub fn at(self: Mat3, row: usize, column: usize) f32 {
        return self.m[column * 3 + row];
    }

    pub fn fromCols(c0: Vec3, c1: Vec3, c2: Vec3) Mat3 {
        return .{ .m = .{ c0.x, c0.y, c0.z, c1.x, c1.y, c1.z, c2.x, c2.y, c2.z } };
    }

    pub fn col(self: Mat3, c: usize) Vec3 {
        return .{ .x = self.m[c * 3], .y = self.m[c * 3 + 1], .z = self.m[c * 3 + 2] };
    }

    pub fn mulVec(self: Mat3, v: Vec3) Vec3 {
        return self.col(0).scale(v.x).add(self.col(1).scale(v.y)).add(self.col(2).scale(v.z));
    }

    pub fn mul(a: Mat3, b: Mat3) Mat3 {
        return fromCols(a.mulVec(b.col(0)), a.mulVec(b.col(1)), a.mulVec(b.col(2)));
    }

    pub fn transpose(self: Mat3) Mat3 {
        const m = self.m;
        return .{ .m = .{ m[0], m[3], m[6], m[1], m[4], m[7], m[2], m[5], m[8] } };
    }

    pub fn determinant(self: Mat3) f32 {
        return self.col(0).dot(self.col(1).cross(self.col(2)));
    }

    /// Returns null for a singular matrix.
    pub fn inverse(self: Mat3) ?Mat3 {
        const c0 = self.col(0);
        const c1 = self.col(1);
        const c2 = self.col(2);
        const r0 = c1.cross(c2);
        const r1 = c2.cross(c0);
        const r2 = c0.cross(c1);
        const det = c0.dot(r0);
        if (@abs(det) < 1e-12) return null;
        const inv_det = 1.0 / det;
        // Rows of the inverse are the cross products divided by the determinant.
        return fromCols(r0.scale(inv_det), r1.scale(inv_det), r2.scale(inv_det)).transpose();
    }

    pub fn fromQuat(q: Quat) Mat3 {
        const x = q.x;
        const y = q.y;
        const z = q.z;
        const w = q.w;
        return fromCols(
            .{ .x = 1 - 2 * (y * y + z * z), .y = 2 * (x * y + w * z), .z = 2 * (x * z - w * y) },
            .{ .x = 2 * (x * y - w * z), .y = 1 - 2 * (x * x + z * z), .z = 2 * (y * z + w * x) },
            .{ .x = 2 * (x * z + w * y), .y = 2 * (y * z - w * x), .z = 1 - 2 * (x * x + y * y) },
        );
    }

    /// The matrix must be a pure rotation (orthonormal, determinant +1).
    pub fn toQuat(self: Mat3) Quat {
        const m00 = self.at(0, 0);
        const m11 = self.at(1, 1);
        const m22 = self.at(2, 2);
        const trace = m00 + m11 + m22;
        var q: Quat = undefined;
        if (trace > 0) {
            const s = @sqrt(trace + 1.0) * 2;
            q = .{ .w = 0.25 * s, .x = (self.at(2, 1) - self.at(1, 2)) / s, .y = (self.at(0, 2) - self.at(2, 0)) / s, .z = (self.at(1, 0) - self.at(0, 1)) / s };
        } else if (m00 > m11 and m00 > m22) {
            const s = @sqrt(1.0 + m00 - m11 - m22) * 2;
            q = .{ .w = (self.at(2, 1) - self.at(1, 2)) / s, .x = 0.25 * s, .y = (self.at(0, 1) + self.at(1, 0)) / s, .z = (self.at(0, 2) + self.at(2, 0)) / s };
        } else if (m11 > m22) {
            const s = @sqrt(1.0 + m11 - m00 - m22) * 2;
            q = .{ .w = (self.at(0, 2) - self.at(2, 0)) / s, .x = (self.at(0, 1) + self.at(1, 0)) / s, .y = 0.25 * s, .z = (self.at(1, 2) + self.at(2, 1)) / s };
        } else {
            const s = @sqrt(1.0 + m22 - m00 - m11) * 2;
            q = .{ .w = (self.at(1, 0) - self.at(0, 1)) / s, .x = (self.at(0, 2) + self.at(2, 0)) / s, .y = (self.at(1, 2) + self.at(2, 1)) / s, .z = 0.25 * s };
        }
        return q.normalize();
    }

    pub fn approxEq(a: Mat3, b: Mat3, eps: f32) bool {
        for (a.m, b.m) |x, y| if (@abs(x - y) > eps) return false;
        return true;
    }
};

pub const Mat4 = extern struct {
    m: [16]f32 align(16),

    pub const identity: Mat4 = .{ .m = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } };

    pub fn at(self: Mat4, r: usize, c: usize) f32 {
        return self.m[c * 4 + r];
    }

    pub fn col(self: *const Mat4, c: usize) V4 {
        return self.m[c * 4 ..][0..4].*;
    }

    pub fn row(self: Mat4, r: usize) V4 {
        return .{ self.m[r], self.m[4 + r], self.m[8 + r], self.m[12 + r] };
    }

    pub fn fromColsSimd(c0: V4, c1: V4, c2: V4, c3: V4) Mat4 {
        var out: Mat4 = undefined;
        out.m[0..4].* = c0;
        out.m[4..8].* = c1;
        out.m[8..12].* = c2;
        out.m[12..16].* = c3;
        return out;
    }

    pub fn fromCols(c0: Vec4, c1: Vec4, c2: Vec4, c3: Vec4) Mat4 {
        return fromColsSimd(c0.simd(), c1.simd(), c2.simd(), c3.simd());
    }

    pub fn mulSimd(self: *const Mat4, v: V4) V4 {
        const x: V4 = @splat(v[0]);
        const y: V4 = @splat(v[1]);
        const z: V4 = @splat(v[2]);
        const w: V4 = @splat(v[3]);
        return self.col(0) * x + self.col(1) * y + self.col(2) * z + self.col(3) * w;
    }

    pub fn mulVec4(self: Mat4, v: Vec4) Vec4 {
        return Vec4.fromSimd(self.mulSimd(v.simd()));
    }

    /// Applies the full transform to a point (w = 1) without perspective divide.
    pub fn transformPoint(self: Mat4, p: Vec3) Vec3 {
        return Vec3.fromSimd(self.mulSimd(p.simd(1)));
    }

    /// Applies only the linear part to a direction (w = 0).
    pub fn transformDir(self: Mat4, d: Vec3) Vec3 {
        return Vec3.fromSimd(self.mulSimd(d.simd(0)));
    }

    /// Point transform followed by the perspective divide.
    pub fn project(self: Mat4, p: Vec3) Vec3 {
        const r = self.mulSimd(p.simd(1));
        return Vec3.fromSimd(r / @as(V4, @splat(r[3])));
    }

    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        return fromColsSimd(a.mulSimd(b.col(0)), a.mulSimd(b.col(1)), a.mulSimd(b.col(2)), a.mulSimd(b.col(3)));
    }

    pub fn transpose(self: Mat4) Mat4 {
        return fromColsSimd(self.row(0), self.row(1), self.row(2), self.row(3));
    }

    pub fn translation(t: Vec3) Mat4 {
        var out = identity;
        out.m[12] = t.x;
        out.m[13] = t.y;
        out.m[14] = t.z;
        return out;
    }

    pub fn scaling(s: Vec3) Mat4 {
        var out = identity;
        out.m[0] = s.x;
        out.m[5] = s.y;
        out.m[10] = s.z;
        return out;
    }

    pub fn fromMat3(r: Mat3) Mat4 {
        return fromColsSimd(r.col(0).simd(0), r.col(1).simd(0), r.col(2).simd(0), .{ 0, 0, 0, 1 });
    }

    pub fn fromQuat(q: Quat) Mat4 {
        return fromMat3(Mat3.fromQuat(q));
    }

    /// Translation * Rotation * Scale.
    pub fn fromTrs(t: Vec3, r: Quat, s: Vec3) Mat4 {
        const rot = Mat3.fromQuat(r);
        return fromColsSimd(
            rot.col(0).simd(0) * @as(V4, @splat(s.x)),
            rot.col(1).simd(0) * @as(V4, @splat(s.y)),
            rot.col(2).simd(0) * @as(V4, @splat(s.z)),
            t.simd(1),
        );
    }

    pub fn upperLeft(self: Mat4) Mat3 {
        const m = self.m;
        return .{ .m = .{ m[0], m[1], m[2], m[4], m[5], m[6], m[8], m[9], m[10] } };
    }

    pub fn getTranslation(self: Mat4) Vec3 {
        return .{ .x = self.m[12], .y = self.m[13], .z = self.m[14] };
    }

    pub fn determinant(self: Mat4) f32 {
        const inv = cofactors(self.m);
        return self.m[0] * inv[0] + self.m[1] * inv[4] + self.m[2] * inv[8] + self.m[3] * inv[12];
    }

    /// General inverse. Returns null for a singular matrix.
    pub fn inverse(self: Mat4) ?Mat4 {
        const inv = cofactors(self.m);
        const det = self.m[0] * inv[0] + self.m[1] * inv[4] + self.m[2] * inv[8] + self.m[3] * inv[12];
        if (@abs(det) < 1e-20) return null;
        const inv_det = 1.0 / det;
        var out: Mat4 = undefined;
        for (&out.m, inv) |*o, c| o.* = c * inv_det;
        return out;
    }

    /// Inverse of an affine matrix (last row 0 0 0 1). Returns null if singular.
    pub fn inverseAffine(self: Mat4) ?Mat4 {
        const lin = self.upperLeft().inverse() orelse return null;
        const t = lin.mulVec(self.getTranslation()).neg();
        var out = fromMat3(lin);
        out.m[12] = t.x;
        out.m[13] = t.y;
        out.m[14] = t.z;
        return out;
    }

    /// Right-handed view matrix: the camera sits at `eye`, looks at `target`,
    /// and view space has +X right, +Y up, -Z forward.
    pub fn lookAt(eye: Vec3, target: Vec3, up: Vec3) Mat4 {
        return lookTo(eye, target.sub(eye), up);
    }

    pub fn lookTo(eye: Vec3, direction: Vec3, up: Vec3) Mat4 {
        const f = direction.normalize();
        const s = f.cross(up).normalize();
        const u = s.cross(f);
        return fromColsSimd(
            .{ s.x, u.x, -f.x, 0 },
            .{ s.y, u.y, -f.y, 0 },
            .{ s.z, u.z, -f.z, 0 },
            .{ -s.dot(eye), -u.dot(eye), f.dot(eye), 1 },
        );
    }

    /// Reversed-Z perspective projection into Vulkan clip space
    /// (Y down, depth 0..1). View-space z = -near maps to depth 1, z = -far to 0.
    pub fn perspectiveReversedZ(fovy_radians: f32, aspect: f32, near: f32, far: f32) Mat4 {
        const f = 1.0 / @tan(fovy_radians * 0.5);
        const a = near / (far - near);
        const b = near * far / (far - near);
        return fromColsSimd(
            .{ f / aspect, 0, 0, 0 },
            .{ 0, -f, 0, 0 },
            .{ 0, 0, a, -1 },
            .{ 0, 0, b, 0 },
        );
    }

    /// Reversed-Z perspective with the far plane at infinity: depth = near / -z.
    pub fn perspectiveReversedZInfinite(fovy_radians: f32, aspect: f32, near: f32) Mat4 {
        const f = 1.0 / @tan(fovy_radians * 0.5);
        return fromColsSimd(
            .{ f / aspect, 0, 0, 0 },
            .{ 0, -f, 0, 0 },
            .{ 0, 0, 0, -1 },
            .{ 0, 0, near, 0 },
        );
    }

    /// Reversed-Z orthographic projection into Vulkan clip space. The box
    /// spans view-space x in [left, right], y in [bottom, top], z in [-near, -far];
    /// z = -near maps to depth 1 and z = -far to depth 0.
    pub fn orthographicReversedZ(left: f32, right: f32, bottom: f32, top: f32, near: f32, far: f32) Mat4 {
        const rl = 1.0 / (right - left);
        const tb = 1.0 / (top - bottom);
        const fnr = 1.0 / (far - near);
        return fromColsSimd(
            .{ 2 * rl, 0, 0, 0 },
            .{ 0, -2 * tb, 0, 0 },
            .{ 0, 0, fnr, 0 },
            .{ -(right + left) * rl, (top + bottom) * tb, far * fnr, 1 },
        );
    }

    pub fn approxEq(a: Mat4, b: Mat4, eps: f32) bool {
        for (a.m, b.m) |x, y| if (@abs(x - y) > eps) return false;
        return true;
    }
};

/// Adjugate (transposed cofactor matrix) of a 4x4 matrix. The formula is
/// symmetric under transposition, so the storage order does not matter.
fn cofactors(m: [16]f32) [16]f32 {
    var inv: [16]f32 = undefined;
    inv[0] = m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15] + m[9] * m[7] * m[14] + m[13] * m[6] * m[11] - m[13] * m[7] * m[10];
    inv[4] = -m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15] - m[8] * m[7] * m[14] - m[12] * m[6] * m[11] + m[12] * m[7] * m[10];
    inv[8] = m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15] + m[8] * m[7] * m[13] + m[12] * m[5] * m[11] - m[12] * m[7] * m[9];
    inv[12] = -m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14] - m[8] * m[6] * m[13] - m[12] * m[5] * m[10] + m[12] * m[6] * m[9];
    inv[1] = -m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15] - m[9] * m[3] * m[14] - m[13] * m[2] * m[11] + m[13] * m[3] * m[10];
    inv[5] = m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15] + m[8] * m[3] * m[14] + m[12] * m[2] * m[11] - m[12] * m[3] * m[10];
    inv[9] = -m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15] - m[8] * m[3] * m[13] - m[12] * m[1] * m[11] + m[12] * m[3] * m[9];
    inv[13] = m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14] + m[8] * m[2] * m[13] + m[12] * m[1] * m[10] - m[12] * m[2] * m[9];
    inv[2] = m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15] + m[5] * m[3] * m[14] + m[13] * m[2] * m[7] - m[13] * m[3] * m[6];
    inv[6] = -m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15] - m[4] * m[3] * m[14] - m[12] * m[2] * m[7] + m[12] * m[3] * m[6];
    inv[10] = m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15] + m[4] * m[3] * m[13] + m[12] * m[1] * m[7] - m[12] * m[3] * m[5];
    inv[14] = -m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14] - m[4] * m[2] * m[13] - m[12] * m[1] * m[6] + m[12] * m[2] * m[5];
    inv[3] = -m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11] - m[5] * m[3] * m[10] - m[9] * m[2] * m[7] + m[9] * m[3] * m[6];
    inv[7] = m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11] + m[4] * m[3] * m[10] + m[8] * m[2] * m[7] - m[8] * m[3] * m[6];
    inv[11] = -m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11] - m[4] * m[3] * m[9] - m[8] * m[1] * m[7] + m[8] * m[3] * m[5];
    inv[15] = m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10] + m[4] * m[2] * m[9] + m[8] * m[1] * m[6] - m[8] * m[2] * m[5];
    return inv;
}

comptime {
    std.debug.assert(@sizeOf(Mat4) == 64 and @alignOf(Mat4) == 16);
    std.debug.assert(@sizeOf(Mat3) == 36);
}

const testing = std.testing;

test "matrix inverse times original is identity" {
    const m = Mat4.fromTrs(Vec3.init(3, -2, 5), Quat.fromEuler(Vec3.init(0.4, 1.1, -0.3)), Vec3.init(2, 0.5, 1.5));
    const inv = m.inverse().?;
    try testing.expect(inv.mul(m).approxEq(Mat4.identity, 1e-5));
    try testing.expect(m.mul(inv).approxEq(Mat4.identity, 1e-5));
    try testing.expect(m.inverseAffine().?.approxEq(inv, 1e-5));
    // A projection is not affine but still invertible.
    const p = Mat4.perspectiveReversedZ(1.0, 16.0 / 9.0, 0.1, 100.0);
    try testing.expect(p.inverse().?.mul(p).approxEq(Mat4.identity, 1e-4));
    try testing.expect(Mat4.scaling(Vec3.init(1, 0, 1)).inverse() == null);
    try testing.expect(m.transpose().transpose().approxEq(m, 0));
    try testing.expectApproxEqAbs(@as(f32, 1.5), m.determinant(), 1e-4);

    const r = Mat3.fromQuat(Quat.fromEuler(Vec3.init(0.1, 0.2, 0.3)));
    try testing.expect(r.inverse().?.approxEq(r.transpose(), 1e-6));
}

test "quaternion and matrix round trip" {
    const cases = [_]Vec3{
        Vec3.init(0.3, -1.2, 0.7),
        Vec3.init(3.0, 0.1, 0.2),
        Vec3.init(-1.5, 3.1, 2.9),
        Vec3.init(0.0, 3.14159, 0.0),
    };
    for (cases) |e| {
        const q = Quat.fromEuler(e);
        const m = Mat3.fromQuat(q);
        try testing.expect(m.toQuat().approxEqRotation(q, 1e-5));
        const v = Vec3.init(0.3, -0.7, 2.0);
        try testing.expect(m.mulVec(v).approxEq(q.rotate(v), 1e-5));
    }
}

test "reversed-z perspective maps near to 1 and far to 0" {
    const near: f32 = 0.1;
    const far: f32 = 500.0;
    const p = Mat4.perspectiveReversedZ(std.math.degreesToRadians(60.0), 1.5, near, far);
    try testing.expectApproxEqAbs(@as(f32, 1), p.project(Vec3.init(0, 0, -near)).z, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), p.project(Vec3.init(0, 0, -far)).z, 1e-6);
    const mid = p.project(Vec3.init(0, 0, -10)).z;
    try testing.expect(mid > 0 and mid < 1);
    // Vulkan clip space: +Y in view space ends up at negative NDC y (top of the screen).
    try testing.expect(p.project(Vec3.init(0, 1, -5)).y < 0);
    try testing.expect(p.project(Vec3.init(1, 0, -5)).x > 0);

    const inf = Mat4.perspectiveReversedZInfinite(1.0, 1.0, near);
    try testing.expectApproxEqAbs(@as(f32, 1), inf.project(Vec3.init(0, 0, -near)).z, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), inf.project(Vec3.init(0, 0, -1e9)).z, 1e-6);
    try testing.expectApproxEqAbs(near / 10.0, inf.project(Vec3.init(0, 0, -10)).z, 1e-7);
}

test "reversed-z orthographic and lookAt" {
    const o = Mat4.orthographicReversedZ(-2, 2, -1, 1, 1, 11);
    try testing.expect(o.project(Vec3.init(-2, 1, -1)).approxEq(Vec3.init(-1, -1, 1), 1e-6));
    try testing.expect(o.project(Vec3.init(2, -1, -11)).approxEq(Vec3.init(1, 1, 0), 1e-6));

    const view = Mat4.lookAt(Vec3.init(0, 0, 5), Vec3.zero, Vec3.up);
    try testing.expect(view.transformPoint(Vec3.zero).approxEq(Vec3.init(0, 0, -5), 1e-6));
    const side = Mat4.lookAt(Vec3.init(10, 0, 0), Vec3.zero, Vec3.up);
    // Looking down -X with +Y up: right = forward x up = -Z, so world +Z is on the left.
    try testing.expect(side.transformPoint(Vec3.init(0, 0, 1)).approxEq(Vec3.init(-1, 0, -10), 1e-5));
    try testing.expect(side.transformPoint(Vec3.init(0, 1, 0)).approxEq(Vec3.init(0, 1, -10), 1e-5));
}
