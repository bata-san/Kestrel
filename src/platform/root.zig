pub const console = @import("console.zig");
pub const file = @import("file.zig");
pub const input = @import("input.zig");
pub const time = @import("time.zig");
pub const vmem = @import("vmem.zig");
pub const window = @import("window.zig");

test "platform smoke test" {}

test {
    _ = input;
    _ = time;
    _ = vmem;
}
