const std = @import("std");

const Handle = *anyopaque;
const Proc = *const fn () callconv(.winapi) void;

extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn GetProcAddress(module: Handle, name: [*:0]const u8) callconv(.winapi) ?Proc;
extern "kernel32" fn FreeLibrary(module: Handle) callconv(.winapi) i32;
extern "kernel32" fn GetSystemDirectoryW(buffer: [*]u16, size: u32) callconv(.winapi) u32;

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

    pub fn symbol(self: Library, name: [*:0]const u8) ?Proc {
        return GetProcAddress(@ptrFromInt(@backingInt(self)), name);
    }

    pub fn close(self: Library) void {
        _ = FreeLibrary(@ptrFromInt(@backingInt(self)));
    }
};
