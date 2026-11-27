//! Kestrel math. Conventions are fixed in README.md next to this file.

pub const vec = @import("vec.zig");
pub const mat = @import("mat.zig");
pub const quat = @import("quat.zig");
pub const transform = @import("transform.zig");
pub const geometry = @import("geometry.zig");
pub const random = @import("random.zig");

pub const V4 = vec.V4;
pub const Vec2 = vec.Vec2;
pub const Vec3 = vec.Vec3;
pub const Vec4 = vec.Vec4;
pub const Mat3 = mat.Mat3;
pub const Mat4 = mat.Mat4;
pub const Quat = quat.Quat;
pub const Transform = transform.Transform;
pub const Aabb = geometry.Aabb;
pub const Sphere = geometry.Sphere;
pub const Ray = geometry.Ray;
pub const Plane = geometry.Plane;
pub const Frustum = geometry.Frustum;
pub const Pcg32 = random.Pcg32;

test {
    _ = vec;
    _ = mat;
    _ = quat;
    _ = transform;
    _ = geometry;
    _ = random;
}
