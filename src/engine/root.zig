//! Engine layer: Archetype ECS, Unity-like GameObject/Component runtime,
//! scene serialization, Undo/Redo, GUID asset registry, Jolt physics, Recast nav,
//! input, and C-ABI hot-reloadable Zig scripting.

pub const ecs = @import("ecs/root.zig");
pub const scene = @import("scene/root.zig");
pub const input = @import("input/root.zig");
pub const physics = @import("physics/root.zig");
pub const nav = @import("nav/root.zig");
pub const script = @import("script.zig");
pub const components = @import("components.zig");
pub const asset_registry = @import("asset_registry.zig");
pub const undo = @import("undo.zig");
pub const scene_serializer = @import("scene_serializer.zig");
pub const runtime = @import("runtime.zig");

test {
    _ = ecs;
    _ = scene;
    _ = input;
    _ = physics;
    _ = nav;
    _ = script;
    _ = components;
    _ = asset_registry;
    _ = undo;
    _ = scene_serializer;
    _ = runtime;
}
