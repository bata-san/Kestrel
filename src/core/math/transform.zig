//! Translation / rotation / scale. The matrix form is T * R * S.

const std = @import("std");
const Vec3 = @import("vec.zig").Vec3;
const Quat = @import("quat.zig").Quat;
const Mat4 = @import("mat.zig").Mat4;

pub const Transform = extern struct {
    rotation: Quat = Quat.identity,
    translation: Vec3 = Vec3.zero,
    scale: Vec3 = Vec3.one,

    pub const identity: Transform = .{};

    pub fn init(translation: Vec3, rotation: Quat, scale: Vec3) Transform {
        return .{ .rotation = rotation, .translation = translation, .scale = scale };
    }

    pub fn toMat4(self: Transform) Mat4 {
        return Mat4.fromTrs(self.translation, self.rotation, self.scale);
    }

    pub fn transformPoint(self: Transform, p: Vec3) Vec3 {
        return self.rotation.rotate(p.mul(self.scale)).add(self.translation);
    }

    pub fn transformDir(self: Transform, d: Vec3) Vec3 {
        return self.rotation.rotate(d.mul(self.scale));
    }

    /// `parent.mul(child)` maps child-local space into the parent's space.
    /// Exact for uniform scale; with non-uniform scale on a rotated child the
    /// true result contains shear, which TRS cannot represent (use the Mat4 path).
    pub fn mul(parent: Transform, child: Transform) Transform {
        return .{
            .rotation = parent.rotation.mul(child.rotation),
            .translation = parent.transformPoint(child.translation),
            .scale = parent.scale.mul(child.scale),
        };
    }

    /// `t.mul(t.inverse())` is the identity (exact for uniform scale).
    pub fn inverse(self: Transform) Transform {
        const inv_rot = self.rotation.conjugate();
        const inv_scale = Vec3.one.div(self.scale);
        return .{
            .rotation = inv_rot,
            .translation = inv_rot.rotate(self.translation.neg()).mul(inv_scale),
            .scale = inv_scale,
        };
    }

    pub fn approxEq(a: Transform, b: Transform, eps: f32) bool {
        return a.translation.approxEq(b.translation, eps) and
            a.rotation.approxEqRotation(b.rotation, eps) and
            a.scale.approxEq(b.scale, eps);
    }
};

const testing = std.testing;

test "transform composition matches matrices and inverse cancels" {
    const parent = Transform.init(Vec3.init(1, 2, 3), Quat.fromEuler(Vec3.init(0.2, 0.9, -0.4)), Vec3.splatValue(2));
    const child = Transform.init(Vec3.init(-4, 0.5, 1), Quat.fromEuler(Vec3.init(-0.7, 0.1, 1.3)), Vec3.init(1, 3, 0.5));
    const combined = parent.mul(child);
    try testing.expect(combined.toMat4().approxEq(parent.toMat4().mul(child.toMat4()), 1e-5));

    const p = Vec3.init(0.25, -2, 7);
    try testing.expect(parent.transformPoint(p).approxEq(parent.toMat4().transformPoint(p), 1e-5));
    try testing.expect(parent.mul(parent.inverse()).approxEq(Transform.identity, 1e-5));
    try testing.expect(parent.inverse().mul(parent).approxEq(Transform.identity, 1e-5));
    try testing.expect(parent.inverse().toMat4().approxEq(parent.toMat4().inverse().?, 1e-5));
}
