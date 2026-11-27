const file = @import("file.zig");
const Handle = file.Handle;

const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    event: Handle,
};

extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn ReadDirectoryChangesW(Handle, [*]u32, u32, i32, u32, ?*u32, *Overlapped, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(.winapi) i32;
extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

pub const Watch = struct {
    directory: Handle,
    operation: Overlapped,
    notifications: [2048]u32 = undefined,
    pending: bool = false,

    /// The watch and its buffer stay at the same address until deinit.
    pub fn init(self: *Watch, path: []const u8) !void {
        var wide: [32768]u16 = undefined;
        const resolved = try file.resolvePath(path, &wide);
        const directory = CreateFileW(resolved, 1, 1 | 2 | 4, null, 3, 0x02000000 | 0x40000000, null);
        if (@intFromPtr(directory) == file.invalid_handle) return error.ShaderDirectoryOpenFailed;
        errdefer _ = CloseHandle(directory);
        const event = CreateEventW(null, 1, 0, null) orelse return error.WatchEventCreateFailed;
        errdefer _ = CloseHandle(event);
        self.* = .{ .directory = directory, .operation = .{ .event = event } };
        try self.arm();
    }

    fn arm(self: *Watch) !void {
        _ = ResetEvent(self.operation.event);
        self.operation = .{ .event = self.operation.event };
        const filters = 0x01 | 0x02 | 0x08 | 0x10; // Names, size and last write.
        if (ReadDirectoryChangesW(self.directory, &self.notifications, @sizeOf(@TypeOf(self.notifications)), 1, filters, null, &self.operation, null) == 0)
            return error.DirectoryWatchFailed;
        self.pending = true;
    }

    pub fn poll(self: *Watch) !bool {
        if (!self.pending) {
            try self.arm();
            return true;
        }
        var bytes: u32 = 0;
        if (GetOverlappedResult(self.directory, &self.operation, &bytes, 0) == 0) {
            switch (GetLastError()) {
                996 => return false, // ERROR_IO_INCOMPLETE
                1022 => {}, // ERROR_NOTIFY_ENUM_DIR: overflow, rescan all shaders.
                else => {
                    self.pending = false;
                    return error.DirectoryWatchFailed;
                },
            }
        }
        self.pending = false;
        try self.arm();
        return true;
    }

    pub fn deinit(self: *Watch) void {
        if (self.pending) {
            _ = CancelIoEx(self.directory, &self.operation);
            var bytes: u32 = 0;
            _ = GetOverlappedResult(self.directory, &self.operation, &bytes, 1);
        }
        _ = CloseHandle(self.directory);
        _ = CloseHandle(self.operation.event);
    }
};
