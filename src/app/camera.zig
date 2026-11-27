const std = @import("std");
const core = @import("core");
const input = @import("platform").input;
const scene = @import("renderer").render_scene;
const Vec3 = core.math.Vec3;

pub const Options = struct {
    index: ?usize = null,
    eye: ?Vec3 = null,
    target: ?Vec3 = null,
    fov: ?f32 = null,
};

pub const Fly = struct {
    camera: scene.Camera,
    speed: f32,

    pub fn init(source: scene.Data, grid: bool, options: Options) !Fly {
        const center = source.bounds.center();
        const size = @max(source.bounds.max.sub(source.bounds.min).length(), 0.1);
        const offset = if (grid) Vec3.init(0, 0.89, 0.65) else Vec3.init(0.49, 0.25, 1.04);
        const eye = center.add(offset.scale(size));
        var camera: scene.Camera = .{ .eye = eye, .direction = center.sub(eye).normalize(), .near = size * 0.002 };
        if (options.index) |index| {
            if (index >= source.cameras.len) return error.InvalidCameraIndex;
            camera = source.cameras[index];
        }
        if (options.eye != null or options.target != null or options.fov != null) {
            const target = options.target orelse if (options.index != null) camera.eye.add(camera.direction.scale(size)) else center;
            camera.eye = options.eye orelse camera.eye;
            camera.direction = target.sub(camera.eye).normalize();
            if (options.eye != null or options.target != null) {
                if (!(camera.direction.lengthSq() > 0)) return error.InvalidCameraDirection;
                camera.up = if (@abs(camera.direction.y) > 0.999) .unit_z else .unit_y;
            }
            if (options.fov) |fov| {
                camera.fov = fov * std.math.pi / 180;
                if (camera.xmag > 0) camera.near = @max(0.001, camera.near);
                camera.xmag = 0;
            }
        }
        return .{ .camera = camera, .speed = size * 0.22 };
    }

    pub fn update(self: *Fly, state: *const input.InputState, elapsed: f32) void {
        const wheel = @as(f32, @floatFromInt(state.wheel_vertical)) / 120;
        self.speed = @min(10000, @max(0.00001, self.speed * @exp2(std.math.clamp(wheel, -20, 20) * 0.25)));
        if (state.mouse_buttons[1].down != 0 and (state.mouse_dx != 0 or state.mouse_dy != 0)) {
            const yaw = std.math.atan2(self.camera.direction.x, -self.camera.direction.z) +
                @as(f32, @floatFromInt(state.mouse_dx)) * 0.0025;
            const pitch = std.math.clamp(std.math.asin(self.camera.direction.y) -
                @as(f32, @floatFromInt(state.mouse_dy)) * 0.0025, -1.55, 1.55);
            self.camera.direction = Vec3.init(@sin(yaw) * @cos(pitch), @sin(pitch), -@cos(yaw) * @cos(pitch));
            self.camera.up = .unit_y;
        }
        const right = self.camera.direction.cross(self.camera.up).normalize();
        const movement = self.camera.direction.scale(axis(state, 'W', 'S'))
            .add(right.scale(axis(state, 'D', 'A')))
            .add(Vec3.unit_y.scale(axis(state, 'E', 'Q')));
        const boost: f32 = if (state.keys[0xa0].down != 0 or state.keys[0xa1].down != 0) 4 else 1;
        self.camera.eye = self.camera.eye.add(movement.normalize().scale(self.speed * boost * elapsed));
    }
};

fn axis(state: *const input.InputState, plus: u8, minus: u8) f32 {
    return @as(f32, @floatFromInt(state.keys[plus].down)) - @as(f32, @floatFromInt(state.keys[minus].down));
}

pub fn parsePosition(value: []const u8) !Vec3 {
    var fields = std.mem.splitScalar(u8, value, ',');
    const x = try parseFinite(fields.next() orelse return error.InvalidCameraPosition);
    const y = try parseFinite(fields.next() orelse return error.InvalidCameraPosition);
    const z = try parseFinite(fields.next() orelse return error.InvalidCameraPosition);
    if (fields.next() != null) return error.InvalidCameraPosition;
    return Vec3.init(x, y, z);
}

pub fn parseFinite(value: []const u8) !f32 {
    const number = try std.fmt.parseFloat(f32, value);
    if (!std.math.isFinite(number)) return error.NonFiniteNumber;
    return number;
}
