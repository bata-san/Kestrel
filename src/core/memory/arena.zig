const std = @import("std");
const builtin = @import("builtin");
const vmem = @import("platform").vmem;

/// Owns a single reservation. Use one arena per owner or synchronize externally.
pub const Arena = extern struct {
    base: [*]u8,
    reserved: usize,
    mapped: usize,
    commit_step: usize,
    used: usize = 0,
    committed: usize = 0,
    peak_used: usize = 0,

    pub const default_reserve_size = 1024 * 1024 * 1024;
    pub const commit_unit = 64 * 1024;
    pub const Mark = usize;
    pub const Stats = struct {
        used: usize,
        committed: usize,
        peak_used: usize,
    };

    /// Pass null to use the default reservation size.
    pub fn init(reserve_size: ?usize) error{ UnsupportedPlatform, OutOfMemory }!Arena {
        const page = try vmem.pageSize();
        const reserved = reserve_size orelse default_reserve_size;
        const mapped = std.math.add(usize, reserved, (0 -% reserved) & (page - 1)) catch
            return error.OutOfMemory;
        return .{
            .base = try vmem.reserve(mapped),
            .reserved = reserved,
            .mapped = mapped,
            .commit_step = @max(page, commit_unit),
        };
    }

    pub fn deinit(self: *Arena) error{ UnsupportedPlatform, ReleaseFailed }!void {
        try vmem.release(self.base);
        self.* = undefined;
    }

    /// Alignment is in bytes and must be a nonzero power of two.
    pub fn alloc(self: *Arena, size: usize, alignment: usize) error{OutOfMemory}![]u8 {
        std.debug.assert(std.math.isPowerOfTwo(alignment));
        const address = @intFromPtr(self.base + self.used);
        const padding = (0 -% address) & (alignment - 1);
        const start = std.math.add(usize, self.used, padding) catch return error.OutOfMemory;
        const end = std.math.add(usize, start, size) catch return error.OutOfMemory;
        if (end > self.reserved) return error.OutOfMemory;
        if (size != 0) try self.setUsed(end);
        return (self.base + start)[0..size];
    }

    pub fn create(self: *Arena, comptime T: type) error{OutOfMemory}!*T {
        const items = try self.allocSlice(T, 1);
        return &items[0];
    }

    pub fn allocSlice(self: *Arena, comptime T: type, n: usize) error{OutOfMemory}![]T {
        if (n == 0) return &.{};
        const size = std.math.mul(usize, @sizeOf(T), n) catch return error.OutOfMemory;
        const bytes = try self.alloc(size, @alignOf(T));
        const ptr: [*]T = @ptrCast(@alignCast(bytes.ptr));
        return ptr[0..n];
    }

    pub fn mark(self: *const Arena) Mark {
        return self.used;
    }

    /// Pass a mark from this arena whose prefix is still live.
    /// Allocations after the mark become invalid. Committed pages stay available.
    pub fn resetTo(self: *Arena, checkpoint: Mark) void {
        std.debug.assert(checkpoint <= self.used);
        self.used = checkpoint;
    }

    pub fn reset(self: *Arena) void {
        self.resetTo(0);
    }

    /// Reset the arena and return its committed pages to the OS.
    pub fn resetAndDecommit(self: *Arena) error{ UnsupportedPlatform, DecommitFailed }!void {
        if (self.committed != 0) try vmem.decommit(self.base, self.committed);
        self.committed = 0;
        self.reset();
    }

    /// Usage includes alignment padding. Peak usage covers the arena's lifetime.
    pub fn stats(self: *const Arena) Stats {
        return .{ .used = self.used, .committed = self.committed, .peak_used = self.peak_used };
    }

    /// Keep the Arena at a stable address while the allocator is in use.
    pub fn allocator(self: *Arena) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocatorAlloc,
                .resize = allocatorResize,
                .remap = allocatorRemap,
                .free = std.mem.Allocator.noFree,
            },
        };
    }

    fn setUsed(self: *Arena, end: usize) error{OutOfMemory}!void {
        if (end > self.committed) {
            const padding = (0 -% end) & (self.commit_step - 1);
            const target = end + @min(padding, self.mapped - end);
            vmem.commit(self.base + self.committed, target - self.committed) catch
                return error.OutOfMemory;
            self.committed = target;
        }
        self.used = end;
        self.peak_used = @max(self.peak_used, end);
    }

    fn allocatorAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        const bytes = self.alloc(len, alignment.toByteUnits()) catch return null;
        return bytes.ptr;
    }

    fn allocatorResize(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        if (memory.len > self.used) return false;
        const start = self.used - memory.len;
        if (memory.ptr != self.base + start or new_len > self.reserved - start) return false;
        self.setUsed(start + new_len) catch return false;
        return true;
    }

    fn allocatorRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        if (allocatorResize(ctx, memory, alignment, new_len, ret_addr)) return memory.ptr;
        return null;
    }
};

test "arena commits on demand and keeps allocations at stable addresses" {
    if (builtin.target.os.tag != .windows) {
        try std.testing.expectError(error.UnsupportedPlatform, Arena.init(null));
        return;
    }
    const step = @max(try vmem.pageSize(), Arena.commit_unit);
    var arena = try Arena.init(3 * step);
    defer arena.deinit() catch unreachable;
    try std.testing.expectEqual(0, arena.stats().committed);

    const first = try arena.create(u32);
    first.* = 42;
    const saved_address = @intFromPtr(first);
    try std.testing.expectEqual(step, arena.stats().committed);
    const large = try arena.allocSlice(u8, step);
    large[large.len - 1] = 123;
    try std.testing.expectEqual(2 * step, arena.stats().committed);
    try std.testing.expectEqual(42, @as(*u32, @ptrFromInt(saved_address)).*);
    try std.testing.expectEqual(123, large[large.len - 1]);

    arena.reset();
    try std.testing.expectEqual(0, arena.stats().used);
    try std.testing.expectEqual(2 * step, arena.stats().committed);
    try std.testing.expectEqual(@sizeOf(u32) + step, arena.stats().peak_used);
    try std.testing.expectEqual(saved_address, @intFromPtr(try arena.create(u32)));
    try arena.resetAndDecommit();
    try std.testing.expectEqual(0, arena.stats().committed);
    try std.testing.expectEqual(0, (try arena.create(u32)).*);
}

test "arena aligns allocations and restores marks" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const alignment = 2 * try vmem.allocationGranularity();
    var arena = try Arena.init(2 * alignment);
    defer arena.deinit() catch unreachable;
    _ = try arena.alloc(1, 1);
    const checkpoint = arena.mark();
    const bytes = try arena.alloc(32, alignment);
    try std.testing.expectEqual(0, @intFromPtr(bytes.ptr) % alignment);
    const committed = arena.stats().committed;
    arena.resetTo(checkpoint);
    try std.testing.expectEqual(1, arena.stats().used);
    try std.testing.expectEqual(committed, arena.stats().committed);
    try std.testing.expectEqual(bytes.ptr, (try arena.alloc(32, alignment)).ptr);
}

test "arena enforces the requested reservation size" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const page = try vmem.pageSize();
    const limit = @max(page, Arena.commit_unit) + 1;
    var arena = try Arena.init(limit);
    defer arena.deinit() catch unreachable;
    try std.testing.expectError(error.OutOfMemory, arena.alloc(limit + 1, 1));
    try std.testing.expectError(error.OutOfMemory, arena.allocSlice(u32, std.math.maxInt(usize)));
    try std.testing.expectEqual(0, arena.stats().used);
    (try arena.alloc(limit, 1))[limit - 1] = 1;
    try std.testing.expectEqual(limit + page - 1, arena.stats().committed);
    try std.testing.expectError(error.OutOfMemory, arena.alloc(1, 1));
    try std.testing.expectEqual(limit, arena.stats().used);
}

test "arena allocator supports ArrayList and only resizes the tail" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var arena = try Arena.init(Arena.commit_unit);
    defer arena.deinit() catch unreachable;
    const gpa = arena.allocator();
    var list: std.ArrayList(u32) = .empty;
    for (0..128) |i| try list.append(gpa, @intCast(i));
    for (list.items, 0..) |item, i| try std.testing.expectEqual(i, item);
    const used = arena.stats().used;
    list.deinit(gpa);
    try std.testing.expectEqual(used, arena.stats().used);

    const first = try gpa.alloc(u8, 8);
    const tail = try gpa.alloc(u8, 8);
    try std.testing.expect(!gpa.resize(first, 4));
    try std.testing.expect(!gpa.resize(tail, Arena.commit_unit));
    try std.testing.expect(gpa.resize(tail, 16));
    const grown: []u8 = tail.ptr[0..16];
    try std.testing.expect(gpa.resize(grown, 4));
    try std.testing.expectEqual(used + 12, arena.stats().used);
}
