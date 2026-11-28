const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const ecs = @import("root.zig");

const testing = std.testing;
const Entity = ecs.Entity;
const Write = ecs.Write;
const Pcg32 = core.math.Pcg32;
const CountingAllocator = core.memory.CountingAllocator;

const Position = extern struct { x: f32, y: f32, z: f32 };
const Velocity = extern struct { x: f32, y: f32, z: f32 };
const Health = extern struct { value: u32 };
const Big = extern struct { data: [64]u64 };
const Frozen = struct {};
const Material = extern struct {
    id: u32,
    pub const ecs_shared = true;
};

const TestWorld = ecs.World(&.{ Position, Velocity, Health, Big, Frozen, Material });

fn newWorld(allocator: std.mem.Allocator, config: ecs.Config) !*TestWorld {
    return TestWorld.init(allocator, config);
}

test "create, destroy and stale generation detection" {
    const world = try newWorld(testing.allocator, .{ .max_entities = 4, .reserve_chunks = 2 });
    defer world.deinit();

    const a = try world.spawn(.{Position{ .x = 1, .y = 2, .z = 3 }});
    const b = try world.create();
    try testing.expect(world.isAlive(a) and world.isAlive(b));
    try testing.expectEqual(@as(f32, 2), world.get(a, Position).?.y);
    try testing.expect(world.get(b, Position) == null);

    try testing.expect(world.destroy(a));
    try testing.expect(!world.isAlive(a));
    try testing.expect(!world.destroy(a));
    try testing.expect(world.get(a, Position) == null);
    try testing.expect(!try world.add(a, Health{ .value = 1 }));

    // The slot is reused with a new generation; the old handle stays dead.
    const c = try world.spawn(.{Health{ .value = 9 }});
    try testing.expectEqual(a.index(), c.index());
    try testing.expect(c.generation() != a.generation());
    try testing.expect(!world.isAlive(a));
    try testing.expect(world.get(a, Health) == null);
    try testing.expectEqual(@as(u32, 9), world.get(c, Health).?.value);
    try testing.expect(!world.isAlive(Entity.none));

    _ = try world.create();
    _ = try world.create();
    try testing.expectError(error.OutOfEntities, world.create());
}

test "adding and removing components moves entities between archetypes" {
    const world = try newWorld(testing.allocator, .{ .reserve_chunks = 4 });
    defer world.deinit();

    var es: [10]Entity = undefined;
    for (&es, 0..) |*e, i| e.* = try world.spawn(.{Position{ .x = @floatFromInt(i), .y = 0, .z = 0 }});
    const base_archetype = world.archetypeOf(es[0]).?;

    try testing.expect(try world.add(es[3], Velocity{ .x = 7, .y = 0, .z = 0 }));
    try testing.expect(world.archetypeOf(es[3]).? != base_archetype);
    try testing.expectEqual(@as(f32, 3), world.get(es[3], Position).?.x);
    try testing.expectEqual(@as(f32, 7), world.get(es[3], Velocity).?.x);
    // The swap-remove filled the hole; every other entity keeps its data.
    for (es, 0..) |e, i| try testing.expectEqual(@as(f32, @floatFromInt(i)), world.get(e, Position).?.x);

    try testing.expect(try world.add(es[3], Frozen{}));
    try testing.expect(world.has(es[3], Frozen));
    try testing.expect(try world.remove(es[3], Velocity));
    try testing.expect(!world.has(es[3], Velocity));
    try testing.expect(!try world.remove(es[3], Velocity));
    try testing.expectEqual(@as(f32, 3), world.get(es[3], Position).?.x);

    // Overwriting an existing component does not move the entity.
    const arch = world.archetypeOf(es[5]).?;
    try testing.expect(try world.add(es[5], Position{ .x = 50, .y = 0, .z = 0 }));
    try testing.expect(world.archetypeOf(es[5]).? == arch);
    try testing.expectEqual(@as(f32, 50), world.get(es[5], Position).?.x);
}

test "shared components split archetypes and are visible per chunk" {
    const world = try newWorld(testing.allocator, .{ .reserve_chunks = 4 });
    defer world.deinit();

    const a = try world.spawn(.{ Position{ .x = 1, .y = 0, .z = 0 }, Material{ .id = 1 } });
    const b = try world.spawn(.{ Position{ .x = 2, .y = 0, .z = 0 }, Material{ .id = 2 } });
    const c = try world.spawn(.{ Position{ .x = 3, .y = 0, .z = 0 }, Material{ .id = 1 } });
    try testing.expect(world.archetypeOf(a).? == world.archetypeOf(c).?);
    try testing.expect(world.archetypeOf(a).? != world.archetypeOf(b).?);
    try testing.expectEqual(@as(u32, 2), world.getShared(b, Material).?.id);

    var q = world.query(.{ Position, Material }, .{}).withShared(Material{ .id = 1 });
    var sum: f32 = 0;
    while (q.next()) |chunk| {
        try testing.expectEqual(@as(u32, 1), chunk.shared(Material).id);
        for (chunk.read(Position)) |p| sum += p.x;
    }
    try testing.expectEqual(@as(f32, 4), sum);

    // Changing the shared value moves the entity.
    try testing.expect(try world.add(b, Material{ .id = 1 }));
    try testing.expect(world.archetypeOf(a).? == world.archetypeOf(b).?);
    try testing.expectEqual(@as(usize, 3), world.query(.{Position}, .{}).withShared(Material{ .id = 1 }).count());
    try testing.expect(try world.remove(a, Material));
    try testing.expect(world.getShared(a, Material) == null);
    try testing.expectEqual(@as(f32, 1), world.get(a, Position).?.x);
}

test "without filter and read/write access" {
    const world = try newWorld(testing.allocator, .{ .reserve_chunks = 4 });
    defer world.deinit();

    for (0..100) |i| {
        const e = try world.spawn(.{ Position{ .x = 0, .y = 0, .z = 0 }, Velocity{ .x = 1, .y = 2, .z = 3 } });
        if (i % 4 == 0) _ = try world.add(e, Frozen{});
    }
    var q = world.query(.{ Velocity, Write(Position) }, .{ .without = .{Frozen} });
    var moved: usize = 0;
    while (q.next()) |chunk| {
        for (chunk.write(Position), chunk.read(Velocity)) |*p, v| {
            p.x += v.x;
            moved += 1;
        }
    }
    try testing.expectEqual(@as(usize, 75), moved);
    try testing.expectEqual(@as(usize, 25), world.query(.{Position}, .{ .with = .{Frozen} }).count());

    const Q = @TypeOf(q);
    try testing.expect(Q.write_mask.has(TestWorld.Registry.id(Position)));
    try testing.expect(!Q.write_mask.has(TestWorld.Registry.id(Velocity)));
    try testing.expect(Q.read_mask.has(TestWorld.Registry.id(Velocity)));
    try testing.expect(Q.excluded_mask.has(TestWorld.Registry.id(Frozen)));
}

test "change detection by column version" {
    const world = try newWorld(testing.allocator, .{ .reserve_chunks = 8 });
    defer world.deinit();

    // Two archetypes so that a write to one leaves the other untouched.
    const a = try world.spawn(.{ Position{ .x = 0, .y = 0, .z = 0 }, Velocity{ .x = 0, .y = 0, .z = 0 } });
    const b = try world.spawn(.{ Position{ .x = 0, .y = 0, .z = 0 }, Health{ .value = 1 } });
    const spawn_frame = world.frame;
    world.advanceFrame();
    try testing.expectEqual(@as(usize, 2), world.query(.{Position}, .{}).changedSince(spawn_frame - 1).count());
    try testing.expectEqual(@as(usize, 0), world.query(.{Position}, .{}).changedSince(spawn_frame).count());

    const before = world.frame;
    world.advanceFrame();
    world.getMut(b, Position).?.x = 5;
    var q = world.query(.{Position}, .{}).changedSince(before);
    const chunk = q.next().?;
    try testing.expectEqual(b, chunk.entities()[0]);
    try testing.expect(q.next() == null);

    // Only the `changed` columns are considered.
    world.advanceFrame();
    const mark = world.frame - 1;
    var wq = world.query(.{Write(Velocity)}, .{});
    while (wq.next()) |c| _ = c.write(Velocity);
    try testing.expectEqual(@as(usize, 0), world.query(.{Position}, .{ .changed = .{Position} }).changedSince(mark).count());
    try testing.expectEqual(@as(usize, 1), world.query(.{ Position, Velocity }, .{ .changed = .{Velocity} }).changedSince(mark).count());
    _ = a;
}

test "command buffer applies in recording order" {
    const world = try newWorld(testing.allocator, .{ .reserve_chunks = 4 });
    defer world.deinit();
    const cb = &world.commands;

    const e = try cb.spawn(.{Position{ .x = 1, .y = 1, .z = 1 }});
    try testing.expect(!world.isAlive(e)); // reserved, not yet placed
    try cb.add(e, Velocity{ .x = 1, .y = 0, .z = 0 });
    try cb.remove(e, Velocity); // add then remove: absent
    try cb.remove(e, Health); // remove (no-op) then add: present
    try cb.add(e, Health{ .value = 5 });
    try cb.add(e, Health{ .value = 6 }); // last write wins

    const f = try cb.create();
    try cb.add(f, Position{ .x = 2, .y = 0, .z = 0 });
    try cb.destroy(f);
    try cb.add(f, Velocity{ .x = 0, .y = 0, .z = 0 }); // after destroy: skipped

    try testing.expectEqual(@as(u32, 0), world.entityCount());
    try world.flush();
    try testing.expect(cb.isEmpty());

    try testing.expect(world.isAlive(e));
    try testing.expect(!world.has(e, Velocity));
    try testing.expectEqual(@as(u32, 6), world.get(e, Health).?.value);
    try testing.expectEqual(@as(f32, 1), world.get(e, Position).?.x);
    try testing.expect(!world.isAlive(f));
    try testing.expectEqual(@as(u32, 1), world.entityCount());
    // remove(Health) on an entity without it, and add after destroy.
    try testing.expectEqual(@as(u64, 2), world.stats().skipped_commands);

    // A full buffer reports an error instead of allocating.
    var small = try TestWorld.CommandBuffer.init(world, testing.allocator, 32);
    defer small.deinit(testing.allocator);
    try small.destroy(e);
    try testing.expectError(error.CommandBufferFull, small.add(e, Big{ .data = undefined }));
}

test "structural changes through command buffers do not allocate within pool capacity" {
    var counting = CountingAllocator.init(testing.allocator);
    const world = try newWorld(counting.allocator(), .{ .max_entities = 4096, .reserve_chunks = 32 });
    defer world.deinit();

    var live: [256]Entity = undefined;
    var live_len: usize = 0;
    var rng = Pcg32.init(7, 1);

    const Frame = struct {
        fn run(w: *TestWorld, entities: *[256]Entity, len: *usize, r: *Pcg32) !void {
            // Destroy a few, spawn a few, toggle tags and shared values.
            var i: usize = 0;
            while (i < 20 and len.* > 0) : (i += 1) {
                const k = r.below(@intCast(len.*));
                try w.commands.destroy(entities[k]);
                entities[k] = entities[len.* - 1];
                len.* -= 1;
            }
            while (len.* < entities.len) {
                const e = try w.commands.spawn(.{
                    Position{ .x = r.float(), .y = 0, .z = 0 },
                    Velocity{ .x = 1, .y = 0, .z = 0 },
                    Material{ .id = r.below(3) },
                });
                entities[len.*] = e;
                len.* += 1;
            }
            for (entities[0..len.*]) |e| {
                switch (r.below(4)) {
                    0 => try w.commands.add(e, Frozen{}),
                    1 => try w.commands.remove(e, Frozen),
                    2 => try w.commands.add(e, Health{ .value = 3 }),
                    else => try w.commands.remove(e, Health),
                }
            }
            var q = w.query(.{ Velocity, Write(Position) }, .{ .without = .{Frozen} });
            while (q.next()) |chunk| {
                for (chunk.write(Position), chunk.read(Velocity)) |*p, v| p.x += v.x;
            }
            try w.flush();
            w.advanceFrame();
        }
    };

    // Warm up: create every archetype and grow chunk lists once.
    for (0..20) |_| try Frame.run(world, &live, &live_len, &rng);
    const before = counting.allocationCount();
    for (0..200) |_| try Frame.run(world, &live, &live_len, &rng);
    try testing.expectEqual(before, counting.allocationCount());
    try testing.expectEqual(@as(u32, 256), world.entityCount());
}

test "parallel query visits every chunk once" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var arena = try core.memory.Arena.init(16 * 1024 * 1024);
    defer arena.deinit() catch unreachable;
    const sched = try core.jobs.Scheduler.init(&arena, .{ .worker_count = 3, .pin_to_p_cores = false });
    defer sched.deinit();

    const world = try newWorld(testing.allocator, .{ .max_entities = 20000, .reserve_chunks = 64, .max_chunks = 1024 });
    defer world.deinit();
    for (0..10000) |i| {
        const p = Position{ .x = @floatFromInt(i), .y = 0, .z = 0 };
        _ = switch (i % 3) {
            0 => try world.spawn(.{ p, Velocity{ .x = 1, .y = 0, .z = 0 } }),
            1 => try world.spawn(.{ p, Velocity{ .x = 1, .y = 0, .z = 0 }, Health{ .value = 1 } }),
            else => try world.spawn(.{ p, Velocity{ .x = 1, .y = 0, .z = 0 }, Material{ .id = 4 } }),
        };
    }
    const Ctx = struct {
        fn step(_: void, chunk: TestWorld.Query(.{ Velocity, Write(Position) }, .{}).View) void {
            for (chunk.write(Position), chunk.read(Velocity)) |*p, v| p.y += v.x;
        }
    };
    world.query(.{ Velocity, Write(Position) }, .{}).parallelEach(sched, {}, Ctx.step);
    world.query(.{ Velocity, Write(Position) }, .{}).parallelEach(sched, {}, Ctx.step);
    var q = world.query(.{Position}, .{});
    var total: usize = 0;
    while (q.next()) |chunk| {
        for (chunk.read(Position)) |p| {
            try testing.expectEqual(@as(f32, 2), p.y);
            total += 1;
        }
    }
    try testing.expectEqual(@as(usize, 10000), total);
}

// --------------------------------------------------------------------------
// Randomized comparison against a brute-force model.

const ModelEntity = struct {
    e: Entity,
    alive: bool = false,
    pos: ?f32 = null,
    vel: ?f32 = null,
    health: ?u32 = null,
    frozen: bool = false,
    material: ?u32 = null,
};

const PendingKind = enum { spawn, destroy, add_pos, add_vel, add_health, add_frozen, add_material, remove_vel, remove_health, remove_frozen, remove_material };
const Pending = struct { kind: PendingKind, e: Entity, value: u32 };

fn applyModel(m: *ModelEntity, p: Pending) void {
    // Commands recorded for an older generation of this slot are skipped by the world too.
    if (!m.e.eql(p.e)) return;
    if (p.kind == .spawn) {
        m.alive = true;
        m.pos = @floatFromInt(p.value);
        return;
    }
    if (!m.alive) return;
    switch (p.kind) {
        .spawn => unreachable,
        .destroy => m.* = .{ .e = m.e },
        .add_pos => m.pos = @floatFromInt(p.value),
        .add_vel => m.vel = @floatFromInt(p.value),
        .add_health => m.health = p.value,
        .add_frozen => m.frozen = true,
        .add_material => m.material = p.value,
        .remove_vel => m.vel = null,
        .remove_health => m.health = null,
        .remove_frozen => m.frozen = false,
        .remove_material => m.material = null,
    }
}

fn record(world: *TestWorld, e: Entity, p: Pending, deferred: bool) !void {
    const cb = &world.commands;
    const v = p.value;
    const fv: f32 = @floatFromInt(v);
    if (deferred) {
        switch (p.kind) {
            .spawn => unreachable,
            .destroy => try cb.destroy(e),
            .add_pos => try cb.add(e, Position{ .x = fv, .y = 0, .z = 0 }),
            .add_vel => try cb.add(e, Velocity{ .x = fv, .y = 0, .z = 0 }),
            .add_health => try cb.add(e, Health{ .value = v }),
            .add_frozen => try cb.add(e, Frozen{}),
            .add_material => try cb.add(e, Material{ .id = v }),
            .remove_vel => try cb.remove(e, Velocity),
            .remove_health => try cb.remove(e, Health),
            .remove_frozen => try cb.remove(e, Frozen),
            .remove_material => try cb.remove(e, Material),
        }
    } else {
        switch (p.kind) {
            .spawn => unreachable,
            .destroy => _ = world.destroy(e),
            .add_pos => _ = try world.add(e, Position{ .x = fv, .y = 0, .z = 0 }),
            .add_vel => _ = try world.add(e, Velocity{ .x = fv, .y = 0, .z = 0 }),
            .add_health => _ = try world.add(e, Health{ .value = v }),
            .add_frozen => _ = try world.add(e, Frozen{}),
            .add_material => _ = try world.add(e, Material{ .id = v }),
            .remove_vel => _ = try world.remove(e, Velocity),
            .remove_health => _ = try world.remove(e, Health),
            .remove_frozen => _ = try world.remove(e, Frozen),
            .remove_material => _ = try world.remove(e, Material),
        }
    }
}

fn lessThanBits(_: void, a: u32, b: u32) bool {
    return a < b;
}

fn checkAgainstModel(world: *TestWorld, model: []const ModelEntity) !void {
    var expected: std.ArrayList(u32) = .empty;
    defer expected.deinit(testing.allocator);
    var actual: std.ArrayList(u32) = .empty;
    defer actual.deinit(testing.allocator);

    // Query 1: Position + Velocity without Frozen, also checks values.
    for (model) |m| {
        if (m.alive and m.pos != null and m.vel != null and !m.frozen) try expected.append(testing.allocator, m.e.bits);
    }
    var q1 = world.query(.{ Position, Velocity }, .{ .without = .{Frozen} });
    while (q1.next()) |chunk| {
        for (chunk.entities(), chunk.read(Position), chunk.read(Velocity)) |e, p, v| {
            try actual.append(testing.allocator, e.bits);
            const m = model[e.index()];
            try testing.expectEqual(m.pos.?, p.x);
            try testing.expectEqual(m.vel.?, v.x);
        }
    }
    std.mem.sort(u32, expected.items, {}, lessThanBits);
    std.mem.sort(u32, actual.items, {}, lessThanBits);
    try testing.expectEqualSlices(u32, expected.items, actual.items);

    // Query 2: Health with Material == 1 (shared filter).
    expected.clearRetainingCapacity();
    actual.clearRetainingCapacity();
    for (model) |m| {
        if (m.alive and m.health != null and m.material != null and m.material.? == 1) try expected.append(testing.allocator, m.e.bits);
    }
    var q2 = world.query(.{ Health, Material }, .{}).withShared(Material{ .id = 1 });
    while (q2.next()) |chunk| {
        for (chunk.entities(), chunk.read(Health)) |e, h| {
            try actual.append(testing.allocator, e.bits);
            try testing.expectEqual(model[e.index()].health.?, h.value);
        }
    }
    std.mem.sort(u32, expected.items, {}, lessThanBits);
    std.mem.sort(u32, actual.items, {}, lessThanBits);
    try testing.expectEqualSlices(u32, expected.items, actual.items);

    // Every model entity agrees on liveness and component presence.
    var alive: u32 = 0;
    for (model) |m| {
        try testing.expectEqual(m.alive, world.isAlive(m.e));
        if (!m.alive) continue;
        alive += 1;
        try testing.expectEqual(m.frozen, world.has(m.e, Frozen));
        try testing.expectEqual(m.health != null, world.has(m.e, Health));
        if (m.material) |id| try testing.expectEqual(id, world.getShared(m.e, Material).?.id) else try testing.expect(world.getShared(m.e, Material) == null);
    }
    try testing.expectEqual(alive, world.entityCount());
}

test "random operation sequence matches brute force (10k ops, fixed seed)" {
    const max = 2048;
    const world = try newWorld(testing.allocator, .{ .max_entities = max, .reserve_chunks = 16 });
    defer world.deinit();

    // Indexed by entity slot index; the handle tracks the current generation.
    const model = try testing.allocator.alloc(ModelEntity, max);
    defer testing.allocator.free(model);
    for (model, 0..) |*m, i| m.* = .{ .e = Entity.init(@intCast(i), 0) };
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(testing.allocator);

    var rng = Pcg32.init(0xC1, 0xEC5);
    var alive_list: std.ArrayList(u32) = .empty;
    defer alive_list.deinit(testing.allocator);

    for (0..10_000) |step| {
        const deferred = rng.below(2) == 0;
        alive_list.clearRetainingCapacity();
        for (model, 0..) |m, i| if (m.alive) try alive_list.append(testing.allocator, @intCast(i));

        if (alive_list.items.len < 64 or rng.below(5) == 0) {
            const v = rng.below(1000);
            const e = if (deferred)
                try world.commands.spawn(.{Position{ .x = @floatFromInt(v), .y = 0, .z = 0 }})
            else
                try world.spawn(.{Position{ .x = @floatFromInt(v), .y = 0, .z = 0 }});
            model[e.index()] = .{ .e = e };
            const p: Pending = .{ .kind = .spawn, .e = e, .value = v };
            if (deferred) try pending.append(testing.allocator, p) else applyModel(&model[e.index()], p);
        } else {
            const index = alive_list.items[rng.below(@intCast(alive_list.items.len))];
            const kind: PendingKind = @fromBackingInt(@intCast(1 + rng.below(@typeInfo(PendingKind).@"enum".field_names.len - 1)));
            const p: Pending = .{ .kind = kind, .e = model[index].e, .value = rng.below(3) };
            try record(world, model[index].e, p, deferred);
            if (deferred) try pending.append(testing.allocator, p) else applyModel(&model[index], p);
        }

        if (rng.below(16) == 0 or step == 9_999) {
            try world.flush();
            for (pending.items) |p| applyModel(&model[p.e.index()], p);
            pending.clearRetainingCapacity();
            world.advanceFrame();
            try checkAgainstModel(world, model);
        }
    }
}
