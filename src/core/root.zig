pub const jobs = @import("jobs/root.zig");
pub const log = @import("log.zig");
pub const math = @import("math/root.zig");
pub const metrics = @import("metrics.zig");
pub const profiler = @import("profiler.zig");

pub const memory = struct {
    pub const Arena = arena.Arena;
    pub const CountingAllocator = counting.CountingAllocator;
    pub const Handle = handle.Handle;
    pub const HandlePool = handle.HandlePool;
    pub const TaggedHandlePool = handle.TaggedHandlePool;
};

const arena = @import("memory/arena.zig");
const counting = @import("memory/counting.zig");
const handle = @import("memory/handle.zig");

test "core can import platform" {
    _ = @import("platform");
}

test {
    _ = arena;
    _ = counting;
    _ = handle;
    _ = jobs;
    _ = log;
    _ = math;
    _ = metrics;
    _ = profiler.tracy_enabled;
}
