pub const log = @import("log.zig");

pub const memory = struct {
    pub const Arena = arena.Arena;
    pub const Handle = handle.Handle;
    pub const HandlePool = handle.HandlePool;
};

const arena = @import("memory/arena.zig");
const handle = @import("memory/handle.zig");

test "core can import platform" {
    _ = @import("platform");
}

test {
    _ = arena;
    _ = handle;
    _ = log;
}
