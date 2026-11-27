//! Bounding volumes, rays, planes and view frusta.

const std = @import("std");
const vec = @import("vec.zig");
const Vec3 = vec.Vec3;
const Vec4 = vec.Vec4;
const V4 = vec.V4;
const Mat4 = @import("mat.zig").Mat4;

pub const Aabb = extern struct {
    min: Vec3,
    max: Vec3,

    /// Empty box: min = +inf, max = -inf, so the first `extend` sets both.
    pub const empty: Aabb = .{
        .min = Vec3.splatValue(std.math.inf(f32)),
        .max = Vec3.splatValue(-std.math.inf(f32)),
    };

    pub fn init(min: Vec3, max: Vec3) Aabb {
        return .{ .min = min, .max = max };
    }

    pub fn fromCenterExtents(c: Vec3, e: Vec3) Aabb {
        return .{ .min = c.sub(e), .max = c.add(e) };
    }

    pub fn center(self: Aabb) Vec3 {
        return self.min.add(self.max).scale(0.5);
    }

    pub fn extents(self: Aabb) Vec3 {
        return self.max.sub(self.min).scale(0.5);
    }

    pub fn isEmpty(self: Aabb) bool {
        return self.min.x > self.max.x or self.min.y > self.max.y or self.min.z > self.max.z;
    }

    pub fn extend(self: Aabb, p: Vec3) Aabb {
        return .{ .min = self.min.min(p), .max = self.max.max(p) };
    }

    pub fn merge(a: Aabb, b: Aabb) Aabb {
        return .{ .min = a.min.min(b.min), .max = a.max.max(b.max) };
    }

    pub fn containsPoint(self: Aabb, p: Vec3) bool {
        return p.x >= self.min.x and p.y >= self.min.y and p.z >= self.min.z and
            p.x <= self.max.x and p.y <= self.max.y and p.z <= self.max.z;
    }

    pub fn intersects(a: Aabb, b: Aabb) bool {
        return a.min.x <= b.max.x and a.max.x >= b.min.x and
            a.min.y <= b.max.y and a.max.y >= b.min.y and
            a.min.z <= b.max.z and a.max.z >= b.min.z;
    }

    /// Bounds of the transformed box (Arvo's method).
    pub fn transform(self: Aabb, m: Mat4) Aabb {
        const c = m.transformPoint(self.center());
        const e = self.extents();
        const ax = @abs(m.col(0)) * @as(V4, @splat(e.x));
        const ay = @abs(m.col(1)) * @as(V4, @splat(e.y));
        const az = @abs(m.col(2)) * @as(V4, @splat(e.z));
        const new_e = Vec3.fromSimd(ax + ay + az);
        return fromCenterExtents(c, new_e);
    }
};

pub const Sphere = extern struct {
    center: Vec3,
    radius: f32,

    pub fn init(center: Vec3, radius: f32) Sphere {
        return .{ .center = center, .radius = radius };
    }

    pub fn containsPoint(self: Sphere, p: Vec3) bool {
        return p.sub(self.center).lengthSq() <= self.radius * self.radius;
    }

    pub fn intersects(a: Sphere, b: Sphere) bool {
        const r = a.radius + b.radius;
        return a.center.sub(b.center).lengthSq() <= r * r;
    }
};

pub const Ray = extern struct {
    origin: Vec3,
    /// Should be normalized for `t` to be a distance.
    direction: Vec3,

    pub fn init(origin: Vec3, direction: Vec3) Ray {
        return .{ .origin = origin, .direction = direction };
    }

    pub fn at(self: Ray, t: f32) Vec3 {
        return self.origin.add(self.direction.scale(t));
    }

    /// Slab test. Returns the entry distance (0 when starting inside) or null.
    pub fn intersectAabb(self: Ray, box: Aabb) ?f32 {
        const inv = Vec3.one.div(self.direction).simd(0);
        const t0 = (box.min.simd(0) - self.origin.simd(0)) * inv;
        const t1 = (box.max.simd(0) - self.origin.simd(0)) * inv;
        const lo: [4]f32 = @min(t0, t1);
        const hi: [4]f32 = @max(t0, t1);
        const t_enter = @max(@max(lo[0], lo[1]), @max(lo[2], 0));
        const t_exit = @min(@min(hi[0], hi[1]), hi[2]);
        if (t_enter > t_exit) return null;
        return t_enter;
    }

    /// Nearest non-negative hit distance, or null.
    pub fn intersectSphere(self: Ray, s: Sphere) ?f32 {
        const oc = self.origin.sub(s.center);
        const a = self.direction.dot(self.direction);
        const b = oc.dot(self.direction);
        const c = oc.dot(oc) - s.radius * s.radius;
        const disc = b * b - a * c;
        if (disc < 0) return null;
        const sq = @sqrt(disc);
        const t_near = (-b - sq) / a;
        if (t_near >= 0) return t_near;
        const t_far = (-b + sq) / a;
        if (t_far >= 0) return 0;
        return null;
    }

    pub fn intersectPlane(self: Ray, p: Plane) ?f32 {
        const denom = p.normal.dot(self.direction);
        if (@abs(denom) < 1e-12) return null;
        const t = -(p.normal.dot(self.origin) + p.d) / denom;
        if (t < 0) return null;
        return t;
    }
};

/// Points p with dot(normal, p) + d = 0. The positive half-space is "inside".
pub const Plane = extern struct {
    normal: Vec3,
    d: f32,

    pub fn init(normal: Vec3, d: f32) Plane {
        return .{ .normal = normal, .d = d };
    }

    pub fn fromPointNormal(point: Vec3, normal: Vec3) Plane {
        const n = normal.normalize();
        return .{ .normal = n, .d = -n.dot(point) };
    }

    /// Normalizes (a, b, c, d). A degenerate plane (zero normal) becomes one
    /// that contains everything, which is what an infinite far plane needs.
    pub fn fromCoefficients(c: V4) Plane {
        const n = Vec3.fromSimd(c);
        const len = n.length();
        if (len < 1e-12) return .{ .normal = Vec3.zero, .d = std.math.inf(f32) };
        return .{ .normal = n.scale(1 / len), .d = c[3] / len };
    }

    pub fn signedDistance(self: Plane, p: Vec3) f32 {
        return self.normal.dot(p) + self.d;
    }
};

pub const Frustum = extern struct {
    /// Order: left, right, bottom, top, near, far. Normals point inward.
    planes: [6]Plane,

    pub const Containment = enum(u8) { outside, intersects, inside };

    /// Extracts the planes from a view-projection matrix that maps into Vulkan
    /// clip space (-w <= x <= w, -w <= y <= w, 0 <= z <= w). Works for both
    /// reversed and forward depth because only the clip-space inequalities matter.
    pub fn fromMatrix(view_proj: Mat4) Frustum {
        const r0 = view_proj.row(0);
        const r1 = view_proj.row(1);
        const r2 = view_proj.row(2);
        const r3 = view_proj.row(3);
        return .{
            .planes = .{
                Plane.fromCoefficients(r3 + r0),
                Plane.fromCoefficients(r3 - r0),
                Plane.fromCoefficients(r3 + r1),
                Plane.fromCoefficients(r3 - r1),
                // Reversed-Z: z <= w is the near side, z >= 0 the far side.
                Plane.fromCoefficients(r3 - r2),
                Plane.fromCoefficients(r2),
            },
        };
    }

    pub fn containsPoint(self: Frustum, p: Vec3) bool {
        for (self.planes) |pl| if (pl.signedDistance(p) < 0) return false;
        return true;
    }

    pub fn testSphere(self: Frustum, s: Sphere) Containment {
        var result: Containment = .inside;
        for (self.planes) |pl| {
            const dist = pl.signedDistance(s.center);
            if (dist < -s.radius) return .outside;
            if (dist < s.radius) result = .intersects;
        }
        return result;
    }

    pub fn testAabb(self: Frustum, box: Aabb) Containment {
        const c = box.center();
        const e = box.extents();
        var result: Containment = .inside;
        for (self.planes) |pl| {
            const dist = pl.signedDistance(c);
            const r = e.dot(pl.normal.abs());
            if (dist < -r) return .outside;
            if (dist < r) result = .intersects;
        }
        return result;
    }
};

const testing = std.testing;

test "aabb and ray queries" {
    const box = Aabb.init(Vec3.init(-1, -1, -1), Vec3.init(1, 1, 1));
    try testing.expect(box.containsPoint(Vec3.zero));
    try testing.expect(!box.containsPoint(Vec3.init(2, 0, 0)));
    try testing.expect(Aabb.empty.extend(Vec3.init(1, 2, 3)).extend(Vec3.zero).containsPoint(Vec3.init(0.5, 1, 1.5)));
    try testing.expect(Aabb.empty.isEmpty());

    const ray = Ray.init(Vec3.init(-5, 0, 0), Vec3.unit_x);
    try testing.expectApproxEqAbs(@as(f32, 4), ray.intersectAabb(box).?, 1e-6);
    try testing.expect(Ray.init(Vec3.init(-5, 3, 0), Vec3.unit_x).intersectAabb(box) == null);
    try testing.expectApproxEqAbs(@as(f32, 4), ray.intersectSphere(Sphere.init(Vec3.zero, 1)).?, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 5), ray.intersectPlane(Plane.fromPointNormal(Vec3.zero, Vec3.unit_x)).?, 1e-6);

    const moved = box.transform(Mat4.translation(Vec3.init(10, 0, 0)));
    try testing.expect(moved.min.approxEq(Vec3.init(9, -1, -1), 1e-6));
}

test "frustum inside and outside tests" {
    const view = Mat4.lookAt(Vec3.init(0, 0, 10), Vec3.zero, Vec3.up);
    const proj = Mat4.perspectiveReversedZ(std.math.degreesToRadians(90.0), 1.0, 1.0, 100.0);
    const f = Frustum.fromMatrix(proj.mul(view));

    try testing.expect(f.containsPoint(Vec3.zero));
    try testing.expect(!f.containsPoint(Vec3.init(0, 0, 20))); // behind the camera
    try testing.expect(!f.containsPoint(Vec3.init(0, 0, 9.5))); // closer than near
    try testing.expect(!f.containsPoint(Vec3.init(0, 0, -95))); // beyond far
    try testing.expect(!f.containsPoint(Vec3.init(15, 0, 0))); // 10 units away, 90 deg fov: |x| <= 10
    try testing.expect(f.containsPoint(Vec3.init(9, 0, 0)));

    try testing.expectEqual(Frustum.Containment.inside, f.testSphere(Sphere.init(Vec3.zero, 1)));
    try testing.expectEqual(Frustum.Containment.intersects, f.testSphere(Sphere.init(Vec3.init(10, 0, 0), 1)));
    try testing.expectEqual(Frustum.Containment.outside, f.testSphere(Sphere.init(Vec3.init(30, 0, 0), 1)));
    try testing.expectEqual(Frustum.Containment.inside, f.testAabb(Aabb.fromCenterExtents(Vec3.zero, Vec3.one)));
    try testing.expectEqual(Frustum.Containment.intersects, f.testAabb(Aabb.fromCenterExtents(Vec3.init(0, 0, -90), Vec3.splatValue(20))));
    try testing.expectEqual(Frustum.Containment.outside, f.testAabb(Aabb.fromCenterExtents(Vec3.init(0, 30, 0), Vec3.one)));

    // Infinite far plane: distant points stay inside.
    const inf = Frustum.fromMatrix(Mat4.perspectiveReversedZInfinite(1.5, 1.0, 1.0).mul(view));
    try testing.expect(inf.containsPoint(Vec3.init(0, 0, -1e6)));
    try testing.expect(!inf.containsPoint(Vec3.init(0, 0, 20)));
}
