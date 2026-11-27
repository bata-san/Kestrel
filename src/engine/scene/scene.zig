//! Scene = ECS world + transform hierarchy + debug names + frame number.
//!
//! Hierarchy changes (re-parenting, destroying nodes) are structural: during a
//! frame they are queued with `setParent` / `destroy` and executed by
//! `applyCommands` at the end of the phase, after the world's ECS commands.

const std = @import("std");
const core = @import("core");
const ecs = @import("../ecs/root.zig");
const components = @import("components.zig");

const Entity = ecs.Entity;
const Write = ecs.Write;
const Transform = core.math.Transform;
const Mat4 = core.math.Mat4;
const Scheduler = core.jobs.Scheduler;

pub const LocalTransform = components.LocalTransform;
pub const WorldTransform = components.WorldTransform;
pub const Parent = components.Parent;
pub const Hierarchy = components.Hierarchy;
pub const Depth = components.Depth;
pub const DebugName = components.DebugName;

pub const Error = ecs.Error || error{ NotANode, HierarchyCycle, TooManyPendingOps };

pub const DestroyPolicy = enum(u8) {
    /// Destroy the whole subtree (default).
    recursive,
    /// Destroy only the node; its children become roots. Their local
    /// transforms are kept, so they are now relative to the world.
    detach_children,
};

pub const Config = struct {
    world: ecs.Config = .{},
    /// Capacity of the deferred hierarchy operation queue.
    max_pending_ops: u32 = 4096,
};

const PendingOp = struct {
    kind: enum(u8) { set_parent, destroy },
    entity: Entity,
    parent: Entity = Entity.none,
    policy: DestroyPolicy = .recursive,
};

pub fn Scene(comptime game_components: []const type) type {
    return struct {
        const Self = @This();
        pub const World = ecs.World(&(components.builtin_components ++ game_components[0..game_components.len].*));

        world: *World,
        allocator: std.mem.Allocator,
        /// Upper bound of the deepest level in use (levels are 0-based).
        max_depth: u32 = 0,
        pending: []PendingOp,
        pending_len: usize = 0,

        pub fn init(allocator: std.mem.Allocator, config: Config) Error!Self {
            const world = try World.init(allocator, config.world);
            errdefer world.deinit();
            return .{
                .world = world,
                .allocator = allocator,
                .pending = try allocator.alloc(PendingOp, config.max_pending_ops),
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.pending);
            self.world.deinit();
            self.* = undefined;
        }

        pub fn frame(self: *const Self) u32 {
            return self.world.frame;
        }

        pub fn advanceFrame(self: *Self) void {
            self.world.advanceFrame();
        }

        pub fn isNode(self: *Self, e: Entity) bool {
            return self.world.has(e, Hierarchy);
        }

        fn depthOf(self: *Self, e: Entity) u32 {
            return self.world.getShared(e, Depth).?.level;
        }

        fn links(self: *Self, e: Entity) *Hierarchy {
            // Hierarchy edits are structural and never race with queries.
            return self.world.getMut(e, Hierarchy).?;
        }

        pub fn parentOf(self: *Self, e: Entity) ?Entity {
            const p = self.world.get(e, Parent) orelse return null;
            return p.entity;
        }

        pub fn firstChild(self: *Self, e: Entity) ?Entity {
            const h = self.world.get(e, Hierarchy) orelse return null;
            return if (h.first_child.isNone()) null else h.first_child;
        }

        pub fn nextSibling(self: *Self, e: Entity) ?Entity {
            const h = self.world.get(e, Hierarchy) orelse return null;
            return if (h.next_sibling.isNone()) null else h.next_sibling;
        }

        pub fn childCount(self: *Self, e: Entity) u32 {
            const h = self.world.get(e, Hierarchy) orelse return 0;
            return h.child_count;
        }

        // ------------------------------------------------------------------
        // Immediate API (load time, or inside applyCommands)

        /// Creates a scene node. `extra` is a tuple of additional components.
        pub fn spawnNode(self: *Self, local: Transform, parent: ?Entity, extra: anytype) Error!Entity {
            var level: u32 = 0;
            if (parent) |p| {
                if (!self.isNode(p)) return error.NotANode;
                level = self.depthOf(p) + 1;
            }
            const base = .{
                LocalTransform{ .value = local },
                WorldTransform{ .matrix = local.toMat4() },
                Hierarchy{},
                Depth{ .level = level },
            };
            const e = if (parent) |p|
                try self.world.spawn(base ++ .{Parent{ .entity = p }} ++ extra)
            else
                try self.world.spawn(base ++ extra);
            if (parent) |p| self.linkChild(p, e);
            self.max_depth = @max(self.max_depth, level);
            return e;
        }

        pub fn setName(self: *Self, e: Entity, name: []const u8) Error!void {
            if (!try self.world.add(e, DebugName.init(name))) return error.NotANode;
        }

        pub fn nameOf(self: *Self, e: Entity) ?[]const u8 {
            const n = self.world.get(e, DebugName) orelse return null;
            return n.slice();
        }

        /// Linear search; debug use only.
        pub fn findByName(self: *Self, name: []const u8) ?Entity {
            var q = self.world.query(.{DebugName}, .{});
            while (q.next()) |chunk| {
                for (chunk.entities(), chunk.read(DebugName)) |e, *n| {
                    if (std.mem.eql(u8, n.slice(), name)) return e;
                }
            }
            return null;
        }

        fn linkChild(self: *Self, parent: Entity, child: Entity) void {
            const ph = self.links(parent);
            const first = ph.first_child;
            ph.first_child = child;
            ph.child_count += 1;
            const ch = self.links(child);
            ch.prev_sibling = Entity.none;
            ch.next_sibling = first;
            if (!first.isNone()) self.links(first).prev_sibling = child;
        }

        fn unlinkChild(self: *Self, parent: Entity, child: Entity) void {
            const ch = self.links(child).*;
            if (!ch.prev_sibling.isNone()) self.links(ch.prev_sibling).next_sibling = ch.next_sibling;
            if (!ch.next_sibling.isNone()) self.links(ch.next_sibling).prev_sibling = ch.prev_sibling;
            const ph = self.links(parent);
            if (ph.first_child.eql(child)) ph.first_child = ch.next_sibling;
            ph.child_count -= 1;
            const h = self.links(child);
            h.next_sibling = Entity.none;
            h.prev_sibling = Entity.none;
        }

        /// Pre-order successor of `cur` within the subtree rooted at `root`.
        fn nextInSubtree(self: *Self, root: Entity, cur: Entity) ?Entity {
            if (self.firstChild(cur)) |c| return c;
            var node = cur;
            while (!node.eql(root)) {
                if (self.nextSibling(node)) |s| return s;
                node = self.parentOf(node) orelse return null;
            }
            return null;
        }

        /// Re-parents `child` (null makes it a root). Its local transform is kept.
        pub fn setParentImmediate(self: *Self, child: Entity, parent: ?Entity) Error!void {
            if (!self.isNode(child)) return error.NotANode;
            if (parent) |p| {
                if (!self.isNode(p)) return error.NotANode;
                // Refuse to attach a node below itself.
                var a: ?Entity = p;
                while (a) |anc| : (a = self.parentOf(anc)) {
                    if (anc.eql(child)) return error.HierarchyCycle;
                }
            }
            if (self.parentOf(child)) |old| {
                if (parent != null and old.eql(parent.?)) return;
                self.unlinkChild(old, child);
                _ = try self.world.remove(child, Parent);
            } else if (parent == null) return;

            if (parent) |p| {
                _ = try self.world.add(child, Parent{ .entity = p });
                self.linkChild(p, child);
            }

            // Re-level the subtree in pre-order (parents before children).
            var cur: ?Entity = child;
            while (cur) |node| : (cur = self.nextInSubtree(child, node)) {
                const level: u32 = if (self.parentOf(node)) |p| self.depthOf(p) + 1 else 0;
                _ = try self.world.add(node, Depth{ .level = level });
                self.max_depth = @max(self.max_depth, level);
            }
        }

        pub fn destroyImmediate(self: *Self, e: Entity, policy: DestroyPolicy) Error!void {
            if (!self.isNode(e)) return;
            if (self.parentOf(e)) |p| {
                self.unlinkChild(p, e);
                _ = try self.world.remove(e, Parent);
            }
            switch (policy) {
                .detach_children => {
                    while (self.firstChild(e)) |c| try self.setParentImmediate(c, null);
                },
                .recursive => {
                    // Post-order: repeatedly remove a leaf of the subtree.
                    while (self.firstChild(e)) |_| {
                        var leaf = e;
                        while (self.firstChild(leaf)) |c| leaf = c;
                        self.unlinkChild(self.parentOf(leaf).?, leaf);
                        _ = self.world.destroy(leaf);
                    }
                },
            }
            _ = self.world.destroy(e);
        }

        // ------------------------------------------------------------------
        // Deferred API (during frames)

        /// Records a root node creation into the world's command buffer. When
        /// `parent` is given, a re-parent operation is queued as well.
        pub fn spawnNodeDeferred(self: *Self, local: Transform, parent: ?Entity) (Error || ecs.RecordError)!Entity {
            const e = try self.world.commands.spawn(.{
                LocalTransform{ .value = local },
                WorldTransform{ .matrix = local.toMat4() },
                Hierarchy{},
                Depth{ .level = 0 },
            });
            if (parent) |p| try self.setParent(e, p);
            return e;
        }

        pub fn setParent(self: *Self, child: Entity, parent: ?Entity) Error!void {
            try self.push(.{ .kind = .set_parent, .entity = child, .parent = parent orelse Entity.none });
        }

        pub fn destroy(self: *Self, e: Entity, policy: DestroyPolicy) Error!void {
            try self.push(.{ .kind = .destroy, .entity = e, .policy = policy });
        }

        fn push(self: *Self, op: PendingOp) Error!void {
            if (self.pending_len == self.pending.len) return error.TooManyPendingOps;
            self.pending[self.pending_len] = op;
            self.pending_len += 1;
        }

        /// Applies ECS commands, then queued hierarchy operations, in order.
        /// Operations on dead entities are skipped.
        pub fn applyCommands(self: *Self) Error!void {
            try self.world.flush();
            defer self.pending_len = 0;
            for (self.pending[0..self.pending_len]) |op| {
                switch (op.kind) {
                    .set_parent => {
                        if (!self.world.isAlive(op.entity)) continue;
                        const parent: ?Entity = if (op.parent.isNone()) null else op.parent;
                        if (parent) |p| if (!self.world.isAlive(p)) continue;
                        try self.setParentImmediate(op.entity, parent);
                    },
                    .destroy => try self.destroyImmediate(op.entity, op.policy),
                }
            }
        }

        // ------------------------------------------------------------------
        // Transform update

        const RootQuery = World.Query(.{ LocalTransform, Write(WorldTransform) }, .{ .without = .{Parent} });
        const ChildQuery = World.Query(.{ LocalTransform, Parent, Write(WorldTransform) }, .{});

        fn updateRoots(_: *World, chunk: RootQuery.View) void {
            for (chunk.read(LocalTransform), chunk.write(WorldTransform)) |local, *world_t| {
                world_t.matrix = local.value.toMat4();
            }
        }

        fn updateChildren(world: *World, chunk: ChildQuery.View) void {
            for (chunk.read(LocalTransform), chunk.read(Parent), chunk.write(WorldTransform)) |local, parent, *world_t| {
                const parent_world = world.get(parent.entity, WorldTransform).?;
                world_t.matrix = parent_world.matrix.mul(local.value.toMat4());
            }
        }

        /// Recomputes every WorldTransform level by level. Chunks inside a
        /// level are processed in parallel when a scheduler is given; a level
        /// only reads the level above it, which is already complete.
        pub fn updateTransforms(self: *Self, scheduler: ?*Scheduler) void {
            const world = self.world;
            RootQuery.parallelEach(.{ .world = world }, scheduler, world, updateRoots);
            var level: u32 = 1;
            while (level <= self.max_depth) : (level += 1) {
                const q = (ChildQuery{ .world = world }).withShared(Depth{ .level = level });
                q.parallelEach(scheduler, world, updateChildren);
            }
        }
    };
}
