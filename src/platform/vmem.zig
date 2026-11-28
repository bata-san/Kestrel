const builtin = @import("builtin");

const SystemInfo = extern struct {
    processor: u32,
    page_size: u32,
    min_address: ?*anyopaque,
    max_address: ?*anyopaque,
    active_processor_mask: usize,
    processor_count: u32,
    processor_type: u32,
    allocation_granularity: u32,
    processor_level: u16,
    processor_revision: u16,
};

const mem_commit: u32 = 0x1000;
const mem_reserve: u32 = 0x2000;
const mem_decommit: u32 = 0x4000;
const mem_release: u32 = 0x8000;
const page_noaccess: u32 = 0x01;
const page_readwrite: u32 = 0x04;

extern "kernel32" fn GetSystemInfo(info: *SystemInfo) callconv(.winapi) void;
extern "kernel32" fn VirtualAlloc(address: ?[*]u8, size: usize, allocation_type: u32, protect: u32) callconv(.winapi) ?[*]u8;
extern "kernel32" fn VirtualFree(address: [*]u8, size: usize, free_type: u32) callconv(.winapi) i32;

fn systemInfo() error{UnsupportedPlatform}!SystemInfo {
    if (builtin.target.os.tag != .windows) return error.UnsupportedPlatform;
    var info: SystemInfo = undefined;
    GetSystemInfo(&info);
    return info;
}

pub fn pageSize() error{UnsupportedPlatform}!usize {
    return (try systemInfo()).page_size;
}

pub fn allocationGranularity() error{UnsupportedPlatform}!usize {
    return (try systemInfo()).allocation_granularity;
}

pub fn reserve(size: usize) error{ UnsupportedPlatform, OutOfMemory }![*]u8 {
    if (builtin.target.os.tag != .windows) return error.UnsupportedPlatform;
    return VirtualAlloc(null, size, mem_reserve, page_noaccess) orelse error.OutOfMemory;
}

/// Make the pages covering a range within a reservation readable and writable.
pub fn commit(ptr: [*]u8, size: usize) error{ UnsupportedPlatform, OutOfMemory }!void {
    if (builtin.target.os.tag != .windows) return error.UnsupportedPlatform;
    _ = VirtualAlloc(ptr, size, mem_commit, page_readwrite) orelse return error.OutOfMemory;
}

/// Discard the pages covering a range while keeping their addresses reserved.
pub fn decommit(ptr: [*]u8, size: usize) error{ UnsupportedPlatform, DecommitFailed }!void {
    if (builtin.target.os.tag != .windows) return error.UnsupportedPlatform;
    if (size == 0) return;
    if (VirtualFree(ptr, size, mem_decommit) == 0) return error.DecommitFailed;
}

/// Release the whole reservation. ptr must be the original base address.
pub fn release(ptr: [*]u8) error{ UnsupportedPlatform, ReleaseFailed }!void {
    if (builtin.target.os.tag != .windows) return error.UnsupportedPlatform;
    if (VirtualFree(ptr, 0, mem_release) == 0) return error.ReleaseFailed;
}

test "virtual memory reserve, commit, decommit, and release" {
    const testing = @import("std").testing;
    if (builtin.target.os.tag != .windows) {
        var byte: u8 = 0;
        const ptr: [*]u8 = @ptrCast(&byte);
        try testing.expectError(error.UnsupportedPlatform, pageSize());
        try testing.expectError(error.UnsupportedPlatform, allocationGranularity());
        try testing.expectError(error.UnsupportedPlatform, reserve(1));
        try testing.expectError(error.UnsupportedPlatform, commit(ptr, 1));
        try testing.expectError(error.UnsupportedPlatform, decommit(ptr, 1));
        try testing.expectError(error.UnsupportedPlatform, release(ptr));
        return;
    }
    const page = try pageSize();
    const granularity = try allocationGranularity();
    try testing.expect(page > 0 and granularity >= page);
    const ptr = try reserve(2 * page);
    defer release(ptr) catch unreachable;
    try testing.expectEqual(0, @intFromPtr(ptr) % granularity);
    try commit(ptr, 2 * page);
    ptr[0] = 1;
    ptr[page] = 2;
    try decommit(ptr + page, page);
    try commit(ptr + page, page);
    try testing.expectEqual(1, ptr[0]);
    try testing.expectEqual(0, ptr[page]);
}
