const std = @import("std");

pub const Handle = *anyopaque;
pub const invalid_handle = ~@as(usize, 0);
const invalid_attributes = ~@as(u32, 0);
const directory_attribute: u32 = 0x10;
const file_not_found: u32 = 2;
const path_not_found: u32 = 3;
const path_capacity = 32_768;

extern "kernel32" fn GetFullPathNameW(path: [*:0]const u16, capacity: u32, buffer: [*]u16, name: ?*[*]u16) callconv(.winapi) u32;
extern "kernel32" fn CreateDirectoryW(path: [*:0]const u16, security: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetFileAttributesW(path: [*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn CreateFileW(path: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, attributes: u32, template: ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn WriteFile(file: Handle, buffer: [*]const u8, size: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(file: Handle) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(file: Handle, buffer: [*]u8, size: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetFileSizeEx(file: Handle, size: *i64) callconv(.winapi) i32;

extern "kernel32" fn MoveFileExW(source: [*:0]const u16, destination: [*:0]const u16, flags: u32) callconv(.winapi) i32;
extern "kernel32" fn DeleteFileW(path: [*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn RemoveDirectoryW(path: [*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buffer: [*]u16, capacity: u32) callconv(.winapi) u32;
extern "kernel32" fn GetTempPathW(capacity: u32, buffer: [*]u16) callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

const FileTime = extern struct { low: u32, high: u32 };
const FindData = extern struct {
    attributes: u32,
    creation_time: FileTime,
    last_access_time: FileTime,
    last_write_time: FileTime,
    size_high: u32,
    size_low: u32,
    reserved0: u32,
    reserved1: u32,
    name: [260]u16,
    alternate_name: [14]u16,
};
extern "kernel32" fn FindFirstFileExW(pattern: [*:0]const u16, info_level: u32, data: *FindData, search_op: u32, filter: ?*anyopaque, flags: u32) callconv(.winapi) Handle;
extern "kernel32" fn FindNextFileW(find: Handle, data: *FindData) callconv(.winapi) i32;
extern "kernel32" fn FindClose(find: Handle) callconv(.winapi) i32;

pub const DirEntry = struct {
    /// UTF-8 (WTF-8) file name, valid only during the callback.
    name: []const u8,
    is_directory: bool,
    size: u64,
};

/// Call `func(ctx, entry)` for every entry of the directory `path` (not recursive;
/// `.` and `..` are skipped). Returns `error.FileNotFound` if the directory does not exist.
pub fn forEachEntry(path: []const u8, ctx: anytype, comptime func: fn (@TypeOf(ctx), DirEntry) anyerror!void) anyerror!void {
    var buffer: [path_capacity]u16 = undefined;
    const full = try resolvePath(path, &buffer);
    var len = full.len;
    if (len + 3 >= buffer.len) return error.PathTooLong;
    if (buffer[len - 1] != '\\') {
        buffer[len] = '\\';
        len += 1;
    }
    buffer[len] = '*';
    buffer[len + 1] = 0;
    const find_ex_info_basic = 1;
    const find_ex_search_name_match = 0;
    const find_first_ex_large_fetch = 2;
    var data: FindData = undefined;
    const find = FindFirstFileExW(buffer[0 .. len + 1 :0], find_ex_info_basic, &data, find_ex_search_name_match, null, find_first_ex_large_fetch);
    if (@intFromPtr(find) == invalid_handle) {
        const code = GetLastError();
        if (code == file_not_found or code == path_not_found) return error.FileNotFound;
        return error.DirectoryReadFailed;
    }
    defer _ = FindClose(find);
    var name_buffer: [260 * 3]u8 = undefined;
    while (true) {
        const name_len = std.mem.findScalar(u16, &data.name, 0) orelse data.name.len;
        const wide = data.name[0..name_len];
        const is_dot = (name_len == 1 and wide[0] == '.') or (name_len == 2 and wide[0] == '.' and wide[1] == '.');
        if (!is_dot) {
            const n = std.unicode.wtf16LeToWtf8(&name_buffer, wide);
            try func(ctx, .{
                .name = name_buffer[0..n],
                .is_directory = data.attributes & directory_attribute != 0,
                .size = (@as(u64, data.size_high) << 32) | data.size_low,
            });
        }
        if (FindNextFileW(find, &data) == 0) break;
    }
}

pub fn processId() u32 {
    return GetCurrentProcessId();
}

pub fn environment(name: [:0]const u16, output: []u8) ![]const u8 {
    var wide: [path_capacity]u16 = undefined;
    const len = GetEnvironmentVariableW(name, &wide, wide.len);
    if (len == 0 or len >= wide.len) return error.EnvironmentVariableUnavailable;
    if (std.unicode.calcWtf8Len(wide[0..len]) > output.len) return error.PathTooLong;
    return output[0..std.unicode.wtf16LeToWtf8(output, wide[0..len])];
}

pub fn tempPath(output: []u8) ![]const u8 {
    var wide: [path_capacity]u16 = undefined;
    const len = GetTempPathW(wide.len, &wide);
    if (len == 0 or len >= wide.len) return error.TempPathUnavailable;
    if (std.unicode.calcWtf8Len(wide[0..len]) > output.len) return error.PathTooLong;
    return output[0..std.unicode.wtf16LeToWtf8(output, wide[0..len])];
}

pub fn replace(source: []const u8, destination: []const u8) !void {
    var source_buffer: [path_capacity]u16 = undefined;
    var destination_buffer: [path_capacity]u16 = undefined;
    const from = try resolvePath(source, &source_buffer);
    const to = try resolvePath(destination, &destination_buffer);
    if (MoveFileExW(from, to, 1 | 8) == 0) return error.FileReplaceFailed;
}

pub fn delete(path: []const u8) void {
    var buffer: [path_capacity]u16 = undefined;
    const resolved = resolvePath(path, &buffer) catch return;
    _ = DeleteFileW(resolved);
}

pub fn removeDirectory(path: []const u8) void {
    var buffer: [path_capacity]u16 = undefined;
    const resolved = resolvePath(path, &buffer) catch return;
    _ = RemoveDirectoryW(resolved);
}

pub fn exists(path: []const u8) bool {
    var buffer: [path_capacity]u16 = undefined;
    const resolved = resolvePath(path, &buffer) catch return false;
    return GetFileAttributesW(resolved) != invalid_attributes;
}

pub fn isDirectory(path: []const u8) bool {
    var buffer: [path_capacity]u16 = undefined;
    const resolved = resolvePath(path, &buffer) catch return false;
    const attrs = GetFileAttributesW(resolved);
    return attrs != invalid_attributes and (attrs & directory_attribute) != 0;
}

pub const Directory = struct {
    path: [path_capacity]u16,
    len: usize,

    /// Open or create an output directory, including missing parents.
    pub fn init(self: *Directory, path: []const u8) !void {
        self.len = (try resolvePath(path, &self.path)).len;
        while (self.len > 3 and self.path[self.len - 1] == '\\') self.len -= 1;
        if (self.len + 1 >= self.path.len) return error.PathTooLong;

        self.path[self.len] = 0;
        try ensureDirectory(self.path[0..self.len :0]);
        if (self.path[self.len - 1] == '\\') return;
        self.path[self.len] = '\\';
        self.len += 1;
    }

    /// Create or truncate a file under this directory. Name is a single path component.
    pub fn createFile(self: *Directory, name: [:0]const u16) !File {
        if (name.len >= self.path.len - self.len) return error.PathTooLong;
        const end = self.len + name.len;
        @memcpy(self.path[self.len..end], name);
        self.path[end] = 0;

        return File.createWide(self.path[0..end :0]);
    }
};

pub fn resolvePath(path: []const u8, buffer: *[path_capacity]u16) ![:0]u16 {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    var wide: [path_capacity]u16 = undefined;
    const len = try std.unicode.calcWtf16LeLen(path);
    if (len >= wide.len) return error.PathTooLong;
    _ = try std.unicode.wtf8ToWtf16Le(wide[0..len], path);
    wide[len] = 0;
    const full_len = GetFullPathNameW(wide[0..len :0], buffer.len, buffer, null);
    if (full_len == 0) return error.InvalidPath;
    if (full_len >= buffer.len) return error.PathTooLong;
    return buffer[0..full_len :0];
}

fn ensureDirectory(path: [:0]u16) error{DirectoryCreateFailed}!void {
    var end = path.len;
    while (!try makeDirectory(path[0..end :0])) {
        const separator = std.mem.findScalarLast(u16, path[0..end], '\\') orelse return error.DirectoryCreateFailed;
        if (end != path.len) path[end] = '\\';
        end = separator;
        if (end <= 2) return error.DirectoryCreateFailed;
        path[end] = 0;
    }
    while (end < path.len) {
        path[end] = '\\';
        end += 1 + (std.mem.findScalar(u16, path[end + 1 ..], '\\') orelse (path.len - end - 1));
        const saved = path[end];
        path[end] = 0;
        const ready = try makeDirectory(path[0..end :0]);
        path[end] = saved;
        if (!ready) return error.DirectoryCreateFailed;
    }
}

/// False means a parent is missing.
fn makeDirectory(path: [:0]const u16) error{DirectoryCreateFailed}!bool {
    if (CreateDirectoryW(path, null) != 0) return true;
    const result = GetLastError();
    const attributes = GetFileAttributesW(path);
    if (attributes != invalid_attributes and attributes & directory_attribute != 0) return true;
    if (result == path_not_found) return false;
    return error.DirectoryCreateFailed;
}

pub const File = struct {
    handle: Handle,

    /// Create or truncate a file, including missing parent directories.
    pub fn create(path: []const u8) !File {
        var buffer: [path_capacity]u16 = undefined;
        const full = try resolvePath(path, &buffer);
        const separator = std.mem.findScalarLast(u16, full, '\\') orelse return error.InvalidPath;
        if (separator + 1 == full.len) return error.InvalidPath;
        // A drive root already exists. For other parents, reuse the directory creation path.
        if (separator != 2 or full[1] != ':') {
            full[separator] = 0;
            try ensureDirectory(full[0..separator :0]);
            full[separator] = '\\';
        }
        return createWide(full);
    }

    /// Read from the current position to end of file into `bytes` and return the filled
    /// prefix. Fails with FileTooLarge if the file does not fit.
    pub fn readToEnd(self: File, bytes: []u8) error{ FileReadFailed, FileTooLarge }![]u8 {
        var filled: usize = 0;
        while (filled < bytes.len) {
            const chunk: u32 = @intCast(@min(bytes.len - filled, 0xffff_ffff));
            var read: u32 = 0;
            if (ReadFile(self.handle, bytes[filled..].ptr, chunk, &read, null) == 0) return error.FileReadFailed;
            if (read == 0) return bytes[0..filled];
            filled += read;
        }
        var extra: [1]u8 = undefined;
        var read: u32 = 0;
        if (ReadFile(self.handle, &extra, 1, &read, null) == 0) return error.FileReadFailed;
        if (read != 0) return error.FileTooLarge;
        return bytes;
    }

    fn createWide(path: [:0]const u16) !File {
        const generic_write = 0x4000_0000;
        const create_always = 2;
        const normal_attribute = 0x80;
        const handle = CreateFileW(path, generic_write, 0, null, create_always, normal_attribute, null);
        if (@intFromPtr(handle) == invalid_handle) return error.FileCreateFailed;
        return .{ .handle = handle };
    }

    /// Open an existing file for reading. Other handles may read, write, rename or delete
    /// it concurrently (shader outputs and process captures are rewritten while open).
    pub fn openRead(path: []const u8) error{ InvalidPath, PathTooLong, FileNotFound, FileOpenFailed }!File {
        var buffer: [path_capacity]u16 = undefined;
        const full = resolvePath(path, &buffer) catch |err| switch (err) {
            error.PathTooLong => return error.PathTooLong,
            else => return error.InvalidPath,
        };
        const generic_read = 0x8000_0000;
        const share_read_write_delete = 0x1 | 0x2 | 0x4;
        const open_existing = 3;
        const normal_attribute = 0x80;
        const handle = CreateFileW(full, generic_read, share_read_write_delete, null, open_existing, normal_attribute, null);
        if (@intFromPtr(handle) == invalid_handle) {
            const code = GetLastError();
            if (code == file_not_found or code == path_not_found) return error.FileNotFound;
            return error.FileOpenFailed;
        }
        return .{ .handle = handle };
    }

    pub fn size(self: File) error{FileReadFailed}!u64 {
        var value: i64 = 0;
        if (GetFileSizeEx(self.handle, &value) == 0 or value < 0) return error.FileReadFailed;
        return @intCast(value);
    }

    /// Fill the whole buffer from the current position.
    pub fn readAll(self: File, buffer: []u8) error{ FileReadFailed, UnexpectedEndOfFile }!void {
        var remaining = buffer;
        while (remaining.len != 0) {
            const chunk: u32 = @intCast(@min(remaining.len, 0x4000_0000));
            var read: u32 = 0;
            if (ReadFile(self.handle, remaining.ptr, chunk, &read, null) == 0) return error.FileReadFailed;
            if (read == 0) return error.UnexpectedEndOfFile;
            remaining = remaining[read..];
        }
    }

    pub fn close(self: File) void {
        _ = CloseHandle(self.handle);
    }

    pub fn writeAll(self: File, bytes: []const u8) error{FileWriteFailed}!void {
        var remaining = bytes;
        while (remaining.len != 0) {
            const chunk: u32 = @intCast(@min(remaining.len, 0xffff_ffff));
            var written: u32 = 0;
            if (WriteFile(self.handle, remaining.ptr, chunk, &written, null) == 0 or written == 0)
                return error.FileWriteFailed;
            remaining = remaining[written..];
        }
    }
};

test "file round trip through create and openRead" {
    const path = ".zig-cache/kestrel-test/platform-file-read.bin";
    const payload = "kestrel file read test";
    {
        const out = try File.create(path);
        defer out.close();
        try out.writeAll(payload);
    }
    const in = try File.openRead(path);
    defer in.close();
    try std.testing.expectEqual(@as(u64, payload.len), try in.size());
    var buffer: [payload.len]u8 = undefined;
    try in.readAll(&buffer);
    try std.testing.expectEqualStrings(payload, &buffer);
    var extra: [1]u8 = undefined;
    try std.testing.expectError(error.UnexpectedEndOfFile, in.readAll(&extra));
    try std.testing.expectError(error.FileNotFound, File.openRead(".zig-cache/kestrel-test/does-not-exist.bin"));
}

test "directory listing reports files and subdirectories" {
    {
        const a = try File.create(".zig-cache/kestrel-test/list/a.txt");
        defer a.close();
        try a.writeAll("abc");
        const b = try File.create(".zig-cache/kestrel-test/list/sub/b.txt");
        b.close();
    }
    const Seen = struct {
        file: bool = false,
        sub: bool = false,
        others: u32 = 0,
        fn visit(self: *@This(), entry: DirEntry) !void {
            if (std.mem.eql(u8, entry.name, "a.txt") and !entry.is_directory and entry.size == 3) {
                self.file = true;
            } else if (std.mem.eql(u8, entry.name, "sub") and entry.is_directory) {
                self.sub = true;
            } else self.others += 1;
        }
    };
    var seen: Seen = .{};
    try forEachEntry(".zig-cache/kestrel-test/list", &seen, Seen.visit);
    try std.testing.expect(seen.file and seen.sub);
    try std.testing.expectError(error.FileNotFound, forEachEntry(".zig-cache/kestrel-test/no-such-dir", &seen, Seen.visit));
}
