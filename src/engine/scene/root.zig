//! Scene and transform hierarchy (DESIGN.md §3.2).

const scene = @import("scene.zig");
const components = @import("components.zig");

pub const Scene = scene.Scene;
pub const Config = scene.Config;
pub const Error = scene.Error;
pub const DestroyPolicy = scene.DestroyPolicy;
pub const LocalTransform = components.LocalTransform;
pub const WorldTransform = components.WorldTransform;
pub const Parent = components.Parent;
pub const Hierarchy = components.Hierarchy;
pub const Depth = components.Depth;
pub const DebugName = components.DebugName;

test {
    _ = scene;
    _ = components;
    _ = @import("tests.zig");
}
