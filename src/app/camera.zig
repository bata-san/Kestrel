const std = @import("std");
const core = @import("core");
const input = @import("engine").input;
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

    pub fn update(self: *Fly, map: *const input.Map, elapsed: f32) void {
        const wheel = map.axes[4].x;
        self.speed = @min(10000, @max(0.00001, self.speed * @exp2(std.math.clamp(wheel, -20, 20) * 0.25)));
        const look_x = map.axes[2].x * 0.0025 + map.axes[3].x * elapsed * 1.5;
        const look_y = map.axes[2].y * 0.0025 + map.axes[3].y * elapsed * 1.5;
        if (look_x != 0 or look_y != 0) {
            const yaw = std.math.atan2(self.camera.direction.x, -self.camera.direction.z) + look_x;
            const pitch = std.math.clamp(std.math.asin(self.camera.direction.y) + look_y, -1.55, 1.55);
            self.camera.direction = Vec3.init(@sin(yaw) * @cos(pitch), @sin(pitch), -@cos(yaw) * @cos(pitch));
            self.camera.up = .unit_y;
        }
        const right = self.camera.direction.cross(self.camera.up).normalize();
        const movement = self.camera.direction.scale(map.axes[0].y)
            .add(right.scale(map.axes[0].x))
            .add(Vec3.unit_y.scale(map.axes[1].x));
        const boost: f32 = if (map.actions[0].down != 0) 4 else 1;
        const scale = self.speed * boost * elapsed / @max(1, movement.length());
        self.camera.eye = self.camera.eye.add(movement.scale(scale));
    }
};

pub fn defaultBindings() !input.Map {
    var map: input.Map = .{};
    map.axis_clamp[2] = false;
    map.axis_clamp[4] = false;
    const bindings = [_]input.Binding{
        .{ .source = .{ .kind = .key, .code = 'A' }, .target = .axis_x, .index = 0, .scale = -1 },
        .{ .source = .{ .kind = .key, .code = 'D' }, .target = .axis_x, .index = 0 },
        .{ .source = .{ .kind = .key, .code = 'W' }, .target = .axis_y, .index = 0 },
        .{ .source = .{ .kind = .key, .code = 'S' }, .target = .axis_y, .index = 0, .scale = -1 },
        .{ .source = .{ .kind = .key, .code = 'E' }, .target = .axis_x, .index = 1 },
        .{ .source = .{ .kind = .key, .code = 'Q' }, .target = .axis_x, .index = 1, .scale = -1 },
        .{ .source = .{ .kind = .mouse_delta, .code = 0 }, .target = .axis_x, .index = 2, .mouse_gate = 1 },
        .{ .source = .{ .kind = .mouse_delta, .code = 1 }, .target = .axis_y, .index = 2, .mouse_gate = 1, .scale = -1 },
        .{ .source = .{ .kind = .wheel, .code = 0 }, .target = .axis_x, .index = 4 },
        .{ .source = .{ .kind = .key, .code = 0xa0 }, .target = .action, .index = 0 },
        .{ .source = .{ .kind = .key, .code = 0xa1 }, .target = .action, .index = 0 },
        .{ .source = .{ .kind = .pad_axis, .code = 0 }, .target = .axis_x, .index = 0 },
        .{ .source = .{ .kind = .pad_axis, .code = 1 }, .target = .axis_y, .index = 0 },
        .{ .source = .{ .kind = .pad_axis, .code = 2 }, .target = .axis_x, .index = 3 },
        .{ .source = .{ .kind = .pad_axis, .code = 3 }, .target = .axis_y, .index = 3 },
        .{ .source = .{ .kind = .pad_axis, .code = 4 }, .target = .axis_x, .index = 1, .scale = -1 },
        .{ .source = .{ .kind = .pad_axis, .code = 5 }, .target = .axis_x, .index = 1 },
        .{ .source = .{ .kind = .pad_button, .code = 6 }, .target = .action, .index = 0 },
    };
    for (bindings) |binding| try map.add(binding);
    return map;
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
