//! Read-only file mapping. The view must outlive every borrowed pak slice.
const std = @import("std");
const file = @import("file.zig");
const Handle = file.Handle;

extern "kernel32" fn CreateFileMappingW(Handle, ?*anyopaque, u32, u32, u32, ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn MapViewOfFile(Handle, u32, u32, u32, usize) callconv(.winapi) ?[*]const u8;
extern "kernel32" fn UnmapViewOfFile(*const anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;

pub const MappedFile = struct {
    bytes: []const u8,

    pub fn open(path: []const u8) !MappedFile {
        const input = try file.File.openRead(path);
        defer input.close();
        const size = std.math.cast(usize, try input.size()) orelse return error.FileTooLarge;
        if (size == 0) return .{ .bytes = &.{} };
        const mapping = CreateFileMappingW(input.handle, null, 0x02, 0, 0, null) orelse return error.FileMappingFailed;
        defer _ = CloseHandle(mapping);
        const address = MapViewOfFile(mapping, 0x0004, 0, 0, size) orelse return error.FileMappingFailed;
        return .{ .bytes = address[0..size] };
    }

    pub fn close(self: *MappedFile) void {
        if (self.bytes.len != 0) _ = UnmapViewOfFile(self.bytes.ptr);
        self.bytes = &.{};
    }
};

test "read only mapping and empty file" {
    const path = ".zig-cache/kestrel-test/mapped-file.bin";
    {
        const output = try file.File.create(path);
        defer output.close();
        try output.writeAll("kestrel pak");
    }
    defer file.delete(path);
    var mapped = try MappedFile.open(path);
    defer mapped.close();
    try std.testing.expectEqualStrings("kestrel pak", mapped.bytes);
}
