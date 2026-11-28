//! Engine layer: ECS, scene and transform hierarchy. Depends only on
//! `platform` and `core` for now (no rendering).

pub const ecs = @import("ecs/root.zig");
pub const scene = @import("scene/root.zig");
pub const input = @import("input/root.zig");
pub const physics = @import("physics/root.zig");
pub const nav = @import("nav/root.zig");
pub const script = @import("script.zig");

test {
    _ = ecs;
    _ = scene;
    _ = input;
    _ = physics;
    _ = nav;
    _ = script;
}
