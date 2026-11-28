const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const scene_mod = @import("root.zig");

const testing = std.testing;
const math = core.math;
const Vec3 = math.Vec3;
const Quat = math.Quat;
const Transform = math.Transform;
const Mat4 = math.Mat4;

const Tagged = struct {};
const TestScene = scene_mod.Scene(&.{Tagged});
const WorldTransform = scene_mod.WorldTransform;
const LocalTransform = scene_mod.LocalTransform;
const Depth = scene_mod.Depth;

fn worldPos(s: *TestScene, e: anytype) Vec3 {
    return s.world.get(e, WorldTransform).?.matrix.getTranslation();
}

test "three-level hierarchy follows a rotating parent and re-parenting" {
    var s = try TestScene.init(testing.allocator, .{ .world = .{ .reserve_chunks = 8 } });
    defer s.deinit();

    const a_local = Transform.init(Vec3.init(10, 0, 0), Quat.identity, Vec3.one);
    const b_local = Transform.init(Vec3.init(0, 0, -5), Quat.identity, Vec3.one);
    const c_local = Transform.init(Vec3.init(1, 0, 0), Quat.identity, Vec3.one);
    const a = try s.spawnNode(a_local, null, .{});
    const b = try s.spawnNode(b_local, a, .{});
    const c = try s.spawnNode(c_local, b, .{Tagged{}});
    try testing.expectEqual(@as(u32, 2), s.world.getShared(c, Depth).?.level);

    s.updateTransforms(null);
    try testing.expect(worldPos(&s, c).approxEq(Vec3.init(11, 0, -5), 1e-5));

    // Yaw the root by +90 degrees: -Z turns into -X and +X into -Z.
    s.world.getMut(a, LocalTransform).?.value.rotation = Quat.fromAxisAngle(Vec3.up, std.math.pi / 2.0);
    s.updateTransforms(null);
    try testing.expect(worldPos(&s, b).approxEq(Vec3.init(5, 0, 0), 1e-5));
    try testing.expect(worldPos(&s, c).approxEq(Vec3.init(5, 0, -1), 1e-5));
    const a_now = s.world.get(a, LocalTransform).?.value;
    const expected = a_now.toMat4().mul(b_local.toMat4()).mul(c_local.toMat4());
    try testing.expect(s.world.get(c, WorldTransform).?.matrix.approxEq(expected, 1e-5));

    // Re-parent C directly under A.
    try s.setParentImmediate(c, a);
    try testing.expectEqual(@as(u32, 1), s.world.getShared(c, Depth).?.level);
    try testing.expectEqual(@as(u32, 2), s.childCount(a));
    try testing.expectEqual(@as(u32, 0), s.childCount(b));
    s.updateTransforms(null);
    try testing.expect(worldPos(&s, c).approxEq(Vec3.init(10, 0, -1), 1e-5));
    try testing.expect(s.world.has(c, Tagged));

    // Making B a root moves it back to level 0.
    try s.setParentImmediate(b, null);
    try testing.expectEqual(@as(u32, 0), s.world.getShared(b, Depth).?.level);
    s.updateTransforms(null);
    try testing.expect(worldPos(&s, b).approxEq(Vec3.init(0, 0, -5), 1e-5));

    try testing.expectError(error.HierarchyCycle, s.setParentImmediate(a, c));
    try testing.expectError(error.HierarchyCycle, s.setParentImmediate(a, a));
}

test "re-parenting a subtree re-levels every descendant" {
    var s = try TestScene.init(testing.allocator, .{ .world = .{ .reserve_chunks = 8 } });
    defer s.deinit();
    const t = Transform.init(Vec3.init(0, 1, 0), Quat.identity, Vec3.one);
    const root = try s.spawnNode(t, null, .{});
    const other = try s.spawnNode(t, null, .{});
    const mid = try s.spawnNode(t, other, .{});
    const leaf1 = try s.spawnNode(t, mid, .{});
    const leaf2 = try s.spawnNode(t, mid, .{});
    const deep = try s.spawnNode(t, leaf2, .{});

    const root2 = try s.spawnNode(t, root, .{});
    try s.setParentImmediate(other, root2);
    try testing.expectEqual(@as(u32, 2), s.world.getShared(other, Depth).?.level);
    try testing.expectEqual(@as(u32, 3), s.world.getShared(mid, Depth).?.level);
    try testing.expectEqual(@as(u32, 4), s.world.getShared(leaf1, Depth).?.level);
    try testing.expectEqual(@as(u32, 5), s.world.getShared(deep, Depth).?.level);
    s.updateTransforms(null);
    // Six nodes stacked at +1 Y each: root, root2, other, mid, leaf2, deep.
    try testing.expect(worldPos(&s, deep).approxEq(Vec3.init(0, 6, 0), 1e-5));
}

test "destroying a parent destroys or detaches its children" {
    var s = try TestScene.init(testing.allocator, .{ .world = .{ .reserve_chunks = 8 } });
    defer s.deinit();
    const t = Transform.init(Vec3.init(1, 0, 0), Quat.identity, Vec3.one);

    const a = try s.spawnNode(t, null, .{});
    const b = try s.spawnNode(t, a, .{});
    const c = try s.spawnNode(t, b, .{});
    const d = try s.spawnNode(t, a, .{});
    const keep = try s.spawnNode(t, null, .{});
    try s.destroyImmediate(b, .recursive);
    try testing.expect(!s.world.isAlive(b) and !s.world.isAlive(c));
    try testing.expect(s.world.isAlive(d));
    try testing.expectEqual(@as(u32, 1), s.childCount(a));

    const e = try s.spawnNode(t, d, .{});
    try s.destroyImmediate(a, .detach_children);
    try testing.expect(!s.world.isAlive(a));
    try testing.expect(s.world.isAlive(d) and s.world.isAlive(e));
    try testing.expect(s.parentOf(d) == null);
    try testing.expectEqual(@as(u32, 0), s.world.getShared(d, Depth).?.level);
    try testing.expectEqual(@as(u32, 1), s.world.getShared(e, Depth).?.level);
    s.updateTransforms(null);
    try testing.expect(worldPos(&s, e).approxEq(Vec3.init(2, 0, 0), 1e-5));

    try s.destroyImmediate(d, .recursive);
    try testing.expect(!s.world.isAlive(e));
    try testing.expectEqual(@as(u32, 1), s.world.entityCount());
    _ = keep;
}

test "deferred hierarchy operations apply at phase end" {
    var s = try TestScene.init(testing.allocator, .{ .world = .{ .reserve_chunks = 8 } });
    defer s.deinit();
    const t = Transform.init(Vec3.init(0, 0, 2), Quat.identity, Vec3.one);
    const root = try s.spawnNode(t, null, .{});
    try s.setName(root, "root");

    const child = try s.spawnNodeDeferred(t, root);
    const grandchild = try s.spawnNodeDeferred(t, child);
    try testing.expect(!s.world.isAlive(child));
    try s.applyCommands();
    try testing.expect(s.world.isAlive(child));
    try testing.expectEqual(@as(u32, 2), s.world.getShared(grandchild, Depth).?.level);
    s.updateTransforms(null);
    try testing.expect(worldPos(&s, grandchild).approxEq(Vec3.init(0, 0, 6), 1e-5));

    try s.destroy(root, .recursive);
    try testing.expect(s.world.isAlive(grandchild));
    try s.applyCommands();
    try testing.expectEqual(@as(u32, 0), s.world.entityCount());
    try testing.expect(s.findByName("root") == null);
}

test "names are searchable" {
    var s = try TestScene.init(testing.allocator, .{ .world = .{ .reserve_chunks = 8 } });
    defer s.deinit();
    const a = try s.spawnNode(Transform.identity, null, .{});
    const b = try s.spawnNode(Transform.identity, a, .{});
    try s.setName(b, "camera");
    try testing.expectEqual(b, s.findByName("camera").?);
    try testing.expectEqualStrings("camera", s.nameOf(b).?);
    try testing.expect(s.findByName("light") == null);
}

test "parallel transform update matches the sequential one" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var arena = try core.memory.Arena.init(16 * 1024 * 1024);
    defer arena.deinit() catch unreachable;
    const sched = try core.jobs.Scheduler.init(&arena, .{ .worker_count = 3, .pin_to_p_cores = false });
    defer sched.deinit();

    var s = try TestScene.init(testing.allocator, .{ .world = .{ .max_entities = 8192, .reserve_chunks = 128 } });
    defer s.deinit();
    var rng = math.Pcg32.init(3, 3);
    var nodes: [3000]@import("../ecs/root.zig").Entity = undefined;
    for (&nodes, 0..) |*n, i| {
        const local = Transform.init(
            Vec3.init(rng.floatRange(-5, 5), rng.floatRange(-5, 5), rng.floatRange(-5, 5)),
            Quat.fromEuler(Vec3.init(rng.float(), rng.float(), rng.float())),
            Vec3.splatValue(rng.floatRange(0.5, 1.5)),
        );
        const parent = if (i < 100) null else nodes[rng.below(@intCast(i))];
        n.* = try s.spawnNode(local, parent, .{});
    }
    s.updateTransforms(null);
    const reference = try testing.allocator.alloc(Mat4, nodes.len);
    defer testing.allocator.free(reference);
    for (nodes, reference) |n, *m| {
        m.* = s.world.get(n, WorldTransform).?.matrix;
        s.world.getMut(n, WorldTransform).?.matrix = Mat4.identity;
    }
    s.updateTransforms(sched);
    for (nodes, reference) |n, m| try testing.expect(s.world.get(n, WorldTransform).?.matrix.approxEq(m, 0));
}
