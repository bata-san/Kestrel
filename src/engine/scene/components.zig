//! Built-in scene components.

const core = @import("core");
const ecs = @import("../ecs/root.zig");

const Entity = ecs.Entity;
const Transform = core.math.Transform;
const Mat4 = core.math.Mat4;

/// Transform relative to the parent (or to the world for roots).
pub const LocalTransform = extern struct {
    value: Transform = Transform.identity,
};

/// Object-to-world matrix, recomputed by `Scene.updateTransforms`.
pub const WorldTransform = extern struct {
    matrix: Mat4 = Mat4.identity,
};

/// Present only on entities that have a parent.
pub const Parent = extern struct {
    entity: Entity,
};

/// Intrusive child list (the "Children" component). Every scene node has one,
/// so attaching and detaching children never changes the parent's archetype.
pub const Hierarchy = extern struct {
    first_child: Entity = Entity.none,
    next_sibling: Entity = Entity.none,
    prev_sibling: Entity = Entity.none,
    child_count: u32 = 0,
};

/// Hierarchy level (0 = root). Shared, so every chunk holds a single level
/// and the transform update can walk the levels as flat chunk arrays.
pub const Depth = extern struct {
    level: u32,
    pub const ecs_shared = true;
};

/// Debug-only name. Up to 31 bytes.
pub const DebugName = extern struct {
    len: u8 = 0,
    bytes: [31]u8 = [_]u8{0} ** 31,

    pub fn init(name: []const u8) DebugName {
        var out: DebugName = .{};
        const n = @min(name.len, out.bytes.len);
        @memcpy(out.bytes[0..n], name[0..n]);
        out.len = @intCast(n);
        return out;
    }

    pub fn slice(self: *const DebugName) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const builtin_components = [_]type{ LocalTransform, WorldTransform, Parent, Hierarchy, Depth, DebugName };
