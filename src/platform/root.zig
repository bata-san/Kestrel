pub const console = @import("console.zig");
pub const directory_watch = @import("directory_watch.zig");
pub const drop = @import("drop.zig");
pub const process = @import("process.zig");
pub const file = @import("file.zig");
pub const http = @import("http.zig");
pub const mmap = @import("mmap.zig");
pub const input = @import("input.zig");
pub const gamepad = @import("gamepad.zig");
pub const library = @import("library.zig");
pub const thread = @import("thread.zig");
pub const time = @import("time.zig");
pub const vmem = @import("vmem.zig");
pub const window = @import("window.zig");

test "platform smoke test" {}

test {
    _ = drop;
    _ = file;
    _ = http;
    _ = mmap;
    _ = input;
    _ = thread;
    _ = time;
    _ = vmem;
}
