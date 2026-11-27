//! Archetype-chunk ECS (DESIGN.md §3.2).

const registry = @import("registry.zig");
const entity = @import("entity.zig");
const world = @import("world.zig");
const query = @import("query.zig");
const command_buffer = @import("command_buffer.zig");

pub const Entity = entity.Entity;
pub const World = world.World;
pub const Config = world.Config;
pub const Error = world.Error;
pub const Stats = world.Stats;
pub const Write = registry.Write;
pub const Kind = registry.Kind;
pub const RecordError = command_buffer.RecordError;
pub const chunk_size = world.chunk_size;

test {
    _ = registry;
    _ = entity;
    _ = world;
    _ = query;
    _ = command_buffer;
    _ = @import("tests.zig");
}
