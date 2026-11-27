const std = @import("std");
const math = @import("core").math;
const gpu = @import("../gpu_types.zig");
const Camera = @import("data.zig").Camera;

pub const size = 1024;
pub const count = 4;

pub const Cascade = extern struct {
    matrix: math.Mat4,
    end: f32,
    texel: f32,
};

// Temporary R0 cascades. M5a replaces them with virtual shadow maps.
pub fn cascades(camera: Camera, aspect: f32, sun: math.Vec3, distance: f32) [count]Cascade {
    const near = camera.near;
    const far = @min(camera.far, @max(distance, near * 1.01));
    const ratio = if (camera.aspect > 0) camera.aspect else aspect;
    const tan_y = @tan(camera.fov * 0.5);
    const light_up: math.Vec3 = if (@abs(sun.y) < 0.95) .unit_y else .unit_z;
    const rotation = math.Mat4.lookTo(.zero, sun.scale(-1), light_up);
    var result: [count]Cascade = undefined;
    var start = near;
    for (&result, 1..) |*cascade, i| {
        const f = @as(f32, @floatFromInt(i)) / count;
        const uniform = near + (far - near) * f;
        const end = if (camera.xmag > 0) uniform else 0.38 * uniform + 0.62 * near * std.math.pow(f32, far / near, f);
        const midpoint = (start + end) * 0.5;
        const half_depth = (end - start) * 0.5;
        const half_height = if (camera.xmag > 0) camera.ymag else end * tan_y;
        const half_width = if (camera.xmag > 0) camera.xmag else half_height * ratio;
        // A fixed bounding sphere per split keeps the texel scale independent of view rotation.
        const radius = @max(0.125, @ceil(@sqrt(half_depth * half_depth + half_height * half_height + half_width * half_width) * 16) / 16) * (1.0 + 4.0 / @as(f32, size));
        const texel = 2 * radius / size;
        const center = camera.eye.add(camera.direction.scale(midpoint));
        const light = rotation.mulVec4(.{ .x = center.x, .y = center.y, .z = center.z, .w = 1 });
        const x = @round(light.x / texel) * texel;
        const y = @round(light.y / texel) * texel;
        const z = @round(light.z / texel) * texel;
        // Extend toward the light so out-of-frustum geometry can cast into the split.
        const projection = math.Mat4.orthographicReversedZ(x - radius, x + radius, y - radius, y + radius, -z - radius - 100, -z + radius);
        cascade.* = .{ .matrix = projection.mul(rotation), .end = end, .texel = texel };
        start = end;
    }
    return result;
}

test "cascade splits cover the range and sub-texel motion preserves the matrix" {
    const view: Camera = .{ .eye = .zero, .direction = .forward, .near = 0.1, .far = 80 };
    const a = cascades(view, 16.0 / 9.0, .unit_y, 80);
    var moved = view;
    moved.eye.x = a[0].texel / 8;
    const b = cascades(moved, 16.0 / 9.0, .unit_y, 80);
    try std.testing.expectEqual(a[0].matrix.m, b[0].matrix.m);
    var previous = view.near;
    for (a) |cascade| {
        try std.testing.expect(cascade.end > previous and cascade.texel > 0);
        previous = cascade.end;
    }
    try std.testing.expectApproxEqAbs(view.far, previous, 0.0001);
}
