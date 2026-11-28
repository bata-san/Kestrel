const std = @import("std");
const builtin = @import("builtin");
const Arena = @import("arena.zig").Arena;

// 20 index bits allow up to 1,048,576 slots per pool. The remaining 12 bits
// provide 4,095 live generations per slot, with zero reserved for invalid handles.
const Index = u20;
const Generation = u12;
const index_bits = @bitSizeOf(Index);

/// Each Tag produces a distinct Zig type. Handles for different tags cannot be
/// assigned to one another, even though their 32-bit representation is identical.
pub fn Handle(comptime Tag: type) type {
    return extern struct {
        bits: u32,

        const Self = @This();
        pub const tag = Tag;
        pub const none: Self = .{ .bits = 0 };

        fn encode(slot_index: Index, slot_generation: Generation) Self {
            return .{ .bits = (@as(u32, slot_generation) << index_bits) | slot_index };
        }

        pub fn index(self: Self) Index {
            return @truncate(self.bits);
        }

        pub fn generation(self: Self) Generation {
            return @truncate(self.bits >> index_bits);
        }
    };
}

/// The arena must keep the pool's storage live. Pass handles to their issuing
/// pool, and keep pointers returned by get only while the corresponding slot is live.
pub fn HandlePool(comptime T: type) type {
    return TaggedHandlePool(T, T);
}

/// Use a separate tag when callers should see the identity without the payload type.
pub fn TaggedHandlePool(comptime T: type, comptime Tag: type) type {
    return extern struct {
        values: [*]T,
        slots: [*]Slot,
        capacity: u32,
        free_head: u32,

        const Self = @This();
        pub const Id = Handle(Tag);

        const max_capacity = @as(usize, 1) << index_bits;
        const no_slot = std.math.maxInt(u32);
        const occupied = no_slot - 1;

        const Slot = extern struct {
            next_free: u32,
            generation: u16,
        };

        pub fn init(arena: *Arena, capacity: usize) error{ OutOfMemory, CapacityTooLarge }!Self {
            if (capacity > max_capacity) return error.CapacityTooLarge;
            const checkpoint = arena.mark();
            errdefer arena.resetTo(checkpoint);
            const values = try arena.allocSlice(T, capacity);
            const slots = try arena.allocSlice(Slot, capacity);
            for (slots, 0..) |*slot, i| {
                slot.* = .{
                    .next_free = if (i + 1 < capacity) @intCast(i + 1) else no_slot,
                    .generation = 1,
                };
            }
            return .{
                .values = values.ptr,
                .slots = slots.ptr,
                .capacity = @intCast(capacity),
                .free_head = if (capacity == 0) no_slot else 0,
            };
        }

        pub fn add(self: *Self, value: T) error{PoolFull}!Id {
            const index = self.free_head;
            if (index == no_slot) return error.PoolFull;
            const slot = &self.slots[index];
            self.free_head = slot.next_free;
            self.values[index] = value;
            slot.next_free = occupied;
            return Id.encode(@intCast(index), @intCast(slot.generation));
        }

        pub fn get(self: *Self, id: Id) ?*T {
            if (!self.isValid(id)) return null;
            return &self.values[id.index()];
        }

        /// Returns false if the handle was already invalid.
        pub fn remove(self: *Self, id: Id) bool {
            if (!self.isValid(id)) return false;
            const slot = &self.slots[id.index()];
            if (slot.generation == std.math.maxInt(Generation)) {
                // Retire the slot instead of wrapping and reviving old handles.
                slot.* = .{ .next_free = no_slot, .generation = 0 };
            } else {
                slot.* = .{ .next_free = self.free_head, .generation = slot.generation + 1 };
                self.free_head = id.index();
            }
            return true;
        }

        /// Visit occupied slots during teardown without reconstructing their handles.
        pub fn liveAt(self: *Self, index: u32) ?*T {
            if (index >= self.capacity or self.slots[index].next_free != occupied) return null;
            return &self.values[index];
        }

        pub fn isValid(self: *const Self, id: Id) bool {
            const index = id.index();
            if (id.generation() == 0 or index >= self.capacity) return false;
            const slot = self.slots[index];
            return slot.next_free == occupied and slot.generation == id.generation();
        }
    };
}

test "handles are 32-bit and distinct across tags" {
    const A = Handle(enum { a });
    const B = Handle(enum { b });
    try std.testing.expect(A != B);
    try std.testing.expectEqual(4, @sizeOf(A));
    try std.testing.expectEqual(0, A.none.generation());
}

test "handle pool reuses slots and invalidates stale handles" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const Pool = HandlePool(struct { value: u32 });
    var arena = try Arena.init(Arena.commit_unit);
    defer arena.deinit() catch unreachable;
    var pool = try Pool.init(&arena, 2);
    const used = arena.stats().used;

    const first = try pool.add(.{ .value = 42 });
    const second = try pool.add(.{ .value = 7 });
    try std.testing.expect(pool.isValid(first));
    try std.testing.expectEqual(42, pool.get(first).?.value);
    try std.testing.expectError(error.PoolFull, pool.add(.{ .value = 99 }));
    try std.testing.expect(pool.get(.none) == null);

    try std.testing.expect(pool.remove(first));
    try std.testing.expect(pool.get(first) == null);
    try std.testing.expect(!pool.remove(first));
    const replacement = try pool.add(.{ .value = 99 });
    try std.testing.expectEqual(first.index(), replacement.index());
    try std.testing.expectEqual(first.generation() + 1, replacement.generation());
    try std.testing.expect(pool.get(first) == null);
    try std.testing.expectEqual(99, pool.get(replacement).?.value);
    try std.testing.expectEqual(7, pool.get(second).?.value);
    try std.testing.expectEqual(used, arena.stats().used);
}

test "handle pool retires a slot before its generation wraps" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var arena = try Arena.init(Arena.commit_unit);
    defer arena.deinit() catch unreachable;
    var pool = try HandlePool(u8).init(&arena, 1);
    const first = try pool.add(0);
    try std.testing.expect(pool.remove(first));
    for (2..@as(usize, std.math.maxInt(Generation)) + 1) |generation| {
        const id = try pool.add(0);
        try std.testing.expectEqual(generation, id.generation());
        try std.testing.expect(pool.remove(id));
    }
    try std.testing.expect(!pool.isValid(first));
    try std.testing.expectError(error.PoolFull, pool.add(0));
}

test "handle pool allocation failure restores the arena mark" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const Pool = HandlePool(u32);
    var arena = try Arena.init(16);
    defer arena.deinit() catch unreachable;
    _ = try arena.create(u32);
    const checkpoint = arena.mark();
    try std.testing.expectError(error.OutOfMemory, Pool.init(&arena, 2));
    try std.testing.expectEqual(checkpoint, arena.mark());
}
