const std = @import("std");

const Hwnd = *anyopaque;
const Hdrop = *anyopaque;
const Handle = *anyopaque;

const Point = extern struct {
    x: i32,
    y: i32,
};

extern "shell32" fn DragAcceptFiles(hwnd: Hwnd, accept: i32) callconv(.winapi) void;
extern "shell32" fn DragQueryFileW(hdrop: Hdrop, file_index: u32, path_out: ?[*]u16, cch: u32) callconv(.winapi) u32;
extern "shell32" fn DragQueryPoint(hdrop: Hdrop, point: *Point) callconv(.winapi) i32;
extern "shell32" fn DragFinish(hdrop: Hdrop) callconv(.winapi) void;

extern "user32" fn OpenClipboard(hwnd: ?Hwnd) callconv(.winapi) i32;
extern "user32" fn CloseClipboard() callconv(.winapi) i32;
extern "user32" fn GetClipboardData(format: u32) callconv(.winapi) ?Handle;
extern "kernel32" fn GlobalLock(mem: Handle) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(mem: Handle) callconv(.winapi) i32;
extern "kernel32" fn GlobalSize(mem: Handle) callconv(.winapi) usize;

const cf_unicodetext: u32 = 13;

pub const max_dropped_files = 16;
pub const max_path_bytes = 512;

pub const DroppedFile = struct {
    path: []const u8,
    x: f32,
    y: f32,
};

const Entry = struct {
    buf: [max_path_bytes]u8 = undefined,
    len: u16 = 0,
    x: f32 = 0,
    y: f32 = 0,
};

/// Fixed-capacity zero-allocation queue populated by Win32 `WM_DROPFILES`.
pub const DropQueue = struct {
    entries: [max_dropped_files]Entry = undefined,
    head: usize = 0,
    count: usize = 0,

    pub fn push(self: *DropQueue, path_utf8: []const u8, x: f32, y: f32) bool {
        if (self.count >= max_dropped_files or path_utf8.len == 0 or path_utf8.len > max_path_bytes) return false;
        const slot = (self.head + self.count) % max_dropped_files;
        @memcpy(self.entries[slot].buf[0..path_utf8.len], path_utf8);
        self.entries[slot].len = @intCast(path_utf8.len);
        self.entries[slot].x = x;
        self.entries[slot].y = y;
        self.count += 1;
        return true;
    }

    pub fn pop(self: *DropQueue, out_path: []u8) ?DroppedFile {
        if (self.count == 0) return null;
        const entry = &self.entries[self.head];
        // A partial UTF-8 path may point to a different file. Retain the
        // queue entry so the caller can retry with a complete buffer.
        if (out_path.len < entry.len) return null;
        self.head = (self.head + 1) % max_dropped_files;
        self.count -= 1;

        const n = entry.len;
        @memcpy(out_path[0..n], entry.buf[0..n]);
        return .{
            .path = out_path[0..n],
            .x = entry.x,
            .y = entry.y,
        };
    }

    pub fn handleWin32Drop(self: *DropQueue, wparam: usize) void {
        const hdrop: Hdrop = @ptrFromInt(wparam);
        defer DragFinish(hdrop);

        var pt: Point = .{ .x = 0, .y = 0 };
        _ = DragQueryPoint(hdrop, &pt);
        const drop_x: f32 = @floatFromInt(pt.x);
        const drop_y: f32 = @floatFromInt(pt.y);

        const file_count = DragQueryFileW(hdrop, 0xffff_ffff, null, 0);
        var wide_buf: [512]u16 = undefined;
        var utf8_buf: [max_path_bytes]u8 = undefined;

        for (0..file_count) |i| {
            const file_index: u32 = @intCast(i);
            const wlen = DragQueryFileW(hdrop, file_index, null, 0);
            if (wlen == 0 or wlen >= wide_buf.len) continue;
            if (DragQueryFileW(hdrop, file_index, &wide_buf, wlen + 1) != wlen) continue;
            const utf8_len = std.unicode.utf16LeToUtf8(&utf8_buf, wide_buf[0..wlen]) catch continue;
            _ = self.push(utf8_buf[0..utf8_len], drop_x, drop_y);
        }
    }
};

pub fn enableFileDrop(hwnd: Hwnd) void {
    DragAcceptFiles(hwnd, 1);
}

/// Reads UTF-8 text (e.g. copied SVG markup from Affinity/Figma) from the Win32 clipboard
/// into a caller-owned buffer without heap allocations.
pub fn readClipboardUtf8(out_buf: []u8) ?[]const u8 {
    if (OpenClipboard(null) == 0) return null;
    defer _ = CloseClipboard();

    const handle = GetClipboardData(cf_unicodetext) orelse return null;
    const units = GlobalSize(handle) / @sizeOf(u16);
    if (units == 0) return null;
    const raw = GlobalLock(handle) orelse return null;
    defer _ = GlobalUnlock(handle);

    const wide_ptr: [*]const u16 = @ptrCast(@alignCast(raw));
    // A clipboard provider can publish malformed text without a terminator.
    // The scan stays inside both the allocated object and useful output size.
    const wide_slice = wide_ptr[0..@min(units, out_buf.len +| 1)];
    const length = std.mem.findScalar(u16, wide_slice, 0) orelse return null;
    const n = std.unicode.utf16LeToUtf8(out_buf, wide_slice[0..length]) catch return null;
    return out_buf[0..n];
}

test "DropQueue push and pop preserve coordinates without allocations" {
    var q: DropQueue = .{};
    try std.testing.expect(q.push("assets/icon.svg", 120.5, 240.0));
    try std.testing.expect(q.push("assets/ref.png", 300.0, 400.0));

    var buf: [256]u8 = undefined;
    const first = q.pop(&buf).?;
    try std.testing.expectEqualStrings("assets/icon.svg", first.path);
    try std.testing.expectApproxEqAbs(@as(f32, 120.5), first.x, 1e-4);

    const second = q.pop(&buf).?;
    try std.testing.expectEqualStrings("assets/ref.png", second.path);
    try std.testing.expect(q.pop(&buf) == null);
}
