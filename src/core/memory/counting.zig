const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const CountingAllocator = struct {
    backing: Allocator,
    alloc_count: Counter = .{},
    resize_count: Counter = .{},
    remap_count: Counter = .{},
    free_count: Counter = .{},
    allocation_events: std.atomic.Value(u64) = .init(0),

    pub const Operation = struct {
        calls: u64,
        bytes: u64,
    };

    pub const Stats = struct {
        alloc: Operation,
        resize: Operation,
        remap: Operation,
        free: Operation,
    };

    const Counter = struct {
        calls: std.atomic.Value(u64) = .init(0),
        bytes: std.atomic.Value(u64) = .init(0),

        fn record(self: *Counter, bytes: usize) void {
            _ = self.calls.fetchAdd(1, .monotonic);
            _ = self.bytes.fetchAdd(@intCast(bytes), .monotonic);
        }

        fn snapshot(self: *const Counter) Operation {
            return .{ .calls = self.calls.load(.monotonic), .bytes = self.bytes.load(.monotonic) };
        }
    };

    pub fn init(backing: Allocator) CountingAllocator {
        return .{ .backing = backing };
    }

    /// Keep this wrapper at a stable address. Concurrent calls require a thread-safe backing allocator.
    pub fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    /// Counts calls including failures. Bytes are the requested sizes (the target size for resize/remap).
    /// Take a snapshot with callers quiescent for a consistent view across fields.
    pub fn stats(self: *const CountingAllocator) Stats {
        return .{
            .alloc = self.alloc_count.snapshot(),
            .resize = self.resize_count.snapshot(),
            .remap = self.remap_count.snapshot(),
            .free = self.free_count.snapshot(),
        };
    }

    /// Includes allocation attempts, successful growth, and successful remaps that move memory.
    pub fn allocationCount(self: *const CountingAllocator) u64 {
        return self.allocation_events.load(.monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.alloc_count.record(len);
        _ = self.allocation_events.fetchAdd(1, .monotonic);
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.resize_count.record(new_len);
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) _ = self.allocation_events.fetchAdd(1, .monotonic);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.remap_count.record(new_len);
        const previous_address = @intFromPtr(memory.ptr);
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len or @intFromPtr(ptr) != previous_address) {
            _ = self.allocation_events.fetchAdd(1, .monotonic);
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.free_count.record(memory.len);
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "counts forwarded operations and requested bytes including failures" {
    const testing = std.testing;
    var storage: [32]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var counting = CountingAllocator.init(fixed.allocator());
    const allocator = counting.allocator();

    const bytes = try allocator.alloc(u8, 8);
    bytes[0] = 42;
    try testing.expectError(error.OutOfMemory, allocator.alloc(u8, 40));
    try testing.expect(allocator.resize(bytes, 16));
    const grown: []u8 = bytes.ptr[0..16];
    try testing.expect(!allocator.resize(grown, 40));
    const remapped = allocator.remap(grown, 4) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u8, 42), remapped[0]);
    const remapped_grown = allocator.remap(remapped, 6) orelse return error.TestUnexpectedResult;
    allocator.free(remapped_grown);
    try testing.expectEqual(@as(usize, 0), fixed.end_index);

    try testing.expectEqual(CountingAllocator.Stats{
        .alloc = .{ .calls = 2, .bytes = 48 },
        .resize = .{ .calls = 2, .bytes = 56 },
        .remap = .{ .calls = 2, .bytes = 10 },
        .free = .{ .calls = 1, .bytes = 6 },
    }, counting.stats());
    try testing.expectEqual(@as(u64, 4), counting.allocationCount());
}
