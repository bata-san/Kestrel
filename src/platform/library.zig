const std = @import("std");

const Handle = *anyopaque;
const Proc = *const fn () callconv(.winapi) void;

extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn GetProcAddress(module: Handle, name: [*:0]const u8) callconv(.winapi) ?Proc;
extern "kernel32" fn FreeLibrary(module: Handle) callconv(.winapi) i32;
extern "kernel32" fn GetSystemDirectoryW(buffer: [*]u16, size: u32) callconv(.winapi) u32;
extern "kernel32" fn CopyFileW(existing: [*:0]const u16, new_name: [*:0]const u16, fail_if_exists: i32) callconv(.winapi) i32;

pub const Library = enum(usize) {
    _,

    pub fn openSystem(comptime name: []const u8) error{LibraryLoadFailed}!Library {
        const suffix = std.unicode.utf8ToUtf16LeStringLiteral("\\" ++ name);
        var path: [32_768]u16 = undefined;
        const len = GetSystemDirectoryW(&path, path.len);
        if (len == 0 or len >= path.len - suffix.len) return error.LibraryLoadFailed;
        @memcpy(path[len..][0..suffix.len], suffix);
        path[len + suffix.len] = 0;
        const handle = LoadLibraryW(path[0 .. len + suffix.len :0]) orelse return error.LibraryLoadFailed;
        return @fromBackingInt(@intCast(@intFromPtr(handle)));
    }

    pub fn openPath(path_utf8: []const u8) error{LibraryLoadFailed}!Library {
        var wide: [32_768]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(&wide, path_utf8) catch return error.LibraryLoadFailed;
        if (len >= wide.len) return error.LibraryLoadFailed;
        wide[len] = 0;
        const handle = LoadLibraryW(wide[0..len :0]) orelse return error.LibraryLoadFailed;
        return @fromBackingInt(@intCast(@intFromPtr(handle)));
    }

    pub fn copyFileForHotReload(src_utf8: []const u8, dst_utf8: []const u8) error{CopyFailed}!void {
        var src_w: [32_768]u16 = undefined;
        var dst_w: [32_768]u16 = undefined;
        const slen = std.unicode.utf8ToUtf16Le(&src_w, src_utf8) catch return error.CopyFailed;
        const dlen = std.unicode.utf8ToUtf16Le(&dst_w, dst_utf8) catch return error.CopyFailed;
        if (slen >= src_w.len or dlen >= dst_w.len) return error.CopyFailed;
        src_w[slen] = 0;
        dst_w[dlen] = 0;
        if (CopyFileW(src_w[0..slen :0], dst_w[0..dlen :0], 0) == 0) return error.CopyFailed;
    }

    pub fn symbol(self: Library, name: [*:0]const u8) ?Proc {
        return GetProcAddress(@ptrFromInt(@backingInt(self)), name);
    }

    pub fn close(self: Library) void {
        _ = FreeLibrary(@ptrFromInt(@backingInt(self)));
    }
};
