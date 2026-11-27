const std = @import("std");

pub const Vec3 = extern struct { x: f32 = 0, y: f32 = 0, z: f32 = 0 };
pub const Quat = extern struct { x: f32 = 0, y: f32 = 0, z: f32 = 0, w: f32 = 1 };
pub const Shape = enum(u32) { box, sphere, capsule };
pub const Motion = enum(u32) { static, dynamic, kinematic };
pub const Body = enum(u32) { invalid = 0xffffffff, _ };
pub const BodyDesc = extern struct {
    position: Vec3 = .{},
    size: Vec3 = .{ .x = 0.5, .y = 0.5, .z = 0.5 },
    rotation: Quat = .{},
    friction: f32 = 0.2,
    restitution: f32 = 0,
    shape: Shape = .box,
    motion: Motion = .dynamic,
    sensor: u32 = 0,
};
pub const BodyState = extern struct { position: Vec3, rotation: Quat, velocity: Vec3 };
pub const RayHit = extern struct { body: Body, fraction: f32, point: Vec3 };
pub const fixed_dt: f32 = 1.0 / 60.0;
const Native = opaque {};
extern fn kestrel_physics_create(max_bodies: u32) ?*Native;
extern fn kestrel_physics_destroy(world: *Native) void;
extern fn kestrel_physics_add(world: *Native, desc: *const BodyDesc) Body;
extern fn kestrel_physics_remove(world: *Native, body: Body) c_int;
extern fn kestrel_physics_get(world: *Native, body: Body, state: *BodyState) c_int;
extern fn kestrel_physics_set(world: *Native, body: Body, state: *const BodyState) c_int;
extern fn kestrel_physics_step(world: *Native, dt: f32) c_int;
extern fn kestrel_physics_ray(world: *Native, origin: Vec3, delta: Vec3, out: *RayHit) c_int;

pub const World = struct {
    native: *Native,

    pub fn init(max_bodies: u32) !World {
        return .{ .native = kestrel_physics_create(max_bodies) orelse return error.CannotCreatePhysicsWorld };
    }
    pub fn deinit(self: *World) void {
        kestrel_physics_destroy(self.native);
        self.* = undefined;
    }
    pub fn add(self: *World, desc: BodyDesc) !Body {
        const body = kestrel_physics_add(self.native, &desc);
        return if (body == .invalid) error.CannotCreateBody else body;
    }
    pub fn remove(self: *World, body: Body) !void {
        if (kestrel_physics_remove(self.native, body) == 0) return error.InvalidBody;
    }
    pub fn get(self: *World, body: Body) !BodyState {
        var state: BodyState = undefined;
        if (kestrel_physics_get(self.native, body, &state) == 0) return error.InvalidBody;
        return state;
    }
    pub fn set(self: *World, body: Body, state: BodyState) !void {
        if (kestrel_physics_set(self.native, body, &state) == 0) return error.InvalidBodyOrState;
    }
    pub fn step(self: *World) !void {
        if (kestrel_physics_step(self.native, fixed_dt) == 0) return error.PhysicsUpdateFailed;
    }
    pub fn castRay(self: *World, origin: Vec3, delta: Vec3) ?RayHit {
        var hit: RayHit = undefined;
        return if (kestrel_physics_ray(self.native, origin, delta, &hit) != 0) hit else null;
    }
};

fn drop() !BodyState {
    var world = try World.init(64);
    defer world.deinit();
    const body = try world.add(.{ .position = .{ .y = 10 }, .shape = .sphere });
    defer world.remove(body) catch unreachable;
    for (0..30) |_| try world.step();
    return world.get(body);
}

test "fixed-step free fall and repeatability" {
    const a = try drop();
    const b = try drop();
    try std.testing.expectApproxEqAbs(@as(f32, 10 - 0.5 * 9.81 * 0.5 * 0.5), a.position.y, 0.15);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}

test "static box ray and body removal" {
    var world = try World.init(32);
    defer world.deinit();
    const body = try world.add(.{ .size = .{ .x = 2, .y = 0.5, .z = 2 }, .motion = .static });
    const hit = world.castRay(.{ .y = 3 }, .{ .y = -5 }) orelse return error.TestExpectedHit;
    try std.testing.expectEqual(body, hit.body);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), hit.point.y, 0.001);
    try world.remove(body);
    try std.testing.expect(world.castRay(.{ .y = 3 }, .{ .y = -5 }) == null);
}
