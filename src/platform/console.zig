const Handle = *anyopaque;
const std_error_handle: u32 = @bitCast(@as(i32, -12));

extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) ?Handle;
extern "kernel32" fn WriteFile(file: Handle, buffer: [*]const u8, size: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;

pub fn write(bytes: []const u8) void {
    const file = GetStdHandle(std_error_handle) orelse return;
    if (@intFromPtr(file) == ~@as(usize, 0)) return;

    var remaining = bytes;
    while (remaining.len != 0) {
        const size: u32 = @intCast(@min(remaining.len, 0xffff_ffff));
        var written: u32 = 0;
        if (WriteFile(file, remaining.ptr, size, &written, null) == 0 or written == 0) return;
        remaining = remaining[written..];
    }
}
