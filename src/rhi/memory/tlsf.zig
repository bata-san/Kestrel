const std = @import("std");

const levels = 64;
const subdivisions = 8;
const none = 0;

const Class = struct {
    level: u6,
    slot: u3,

    fn of(size: u64) Class {
        const level: u6 = @intCast(63 - @clz(size));
        const shift = level -| 3;
        return .{ .level = level, .slot = @truncate(size >> shift) };
    }
};

pub const Node = extern struct {
    offset: u64 = 0,
    size: u64 = 0,
    prev: u32 = none,
    next: u32 = none,
    free_prev: u32 = none,
    free_next: u32 = none,
    free: bool = false,
};

pub const Range = extern struct { id: u32, offset: u64 };

pub const Tlsf = struct {
    nodes: []Node,
    unused: u32 = none,
    level_mask: u64 = 0,
    slot_masks: [levels]u8 = @splat(0),
    heads: [levels][subdivisions]u32 = @splat(@splat(none)),
    used_bytes: u64 = 0,

    pub fn init(nodes: []Node, size: u64) Tlsf {
        std.debug.assert(nodes.len >= 2 and size > 0);
        var self: Tlsf = .{ .nodes = nodes, .unused = if (nodes.len > 2) 2 else none };
        for (nodes[2..], 2..) |*node, id| {
            node.free_next = if (id + 1 == nodes.len) none else @intCast(id + 1);
        }
        nodes[1] = .{ .size = size };
        self.link(1);
        return self;
    }

    pub fn allocate(self: *Tlsf, size: u64, alignment: u64) ?Range {
        std.debug.assert(size > 0 and std.math.isPowerOfTwo(alignment));
        const start = Class.of(size);
        var level_mask = self.level_mask & (@as(u64, std.math.maxInt(u64)) << start.level);
        while (level_mask != 0) : (level_mask &= level_mask - 1) {
            const level: u6 = @intCast(@ctz(level_mask));
            var slots = self.slot_masks[level];
            if (level == start.level) slots &= @as(u8, std.math.maxInt(u8)) << start.slot;
            while (slots != 0) : (slots &= slots - 1) {
                const slot: u3 = @intCast(@ctz(slots));
                var id = self.heads[level][slot];
                while (id != none) : (id = self.nodes[id].free_next) {
                    const node = self.nodes[id];
                    const padding = (0 -% node.offset) & (alignment - 1);
                    if (padding > node.size or size > node.size - padding) continue;
                    const suffix = node.size - padding - size;
                    const splits = @as(u32, @intFromBool(padding != 0)) + @as(u32, @intFromBool(suffix != 0));
                    if (splits >= 1 and self.unused == none) continue;
                    if (splits == 2 and self.nodes[self.unused].free_next == none) continue;
                    self.unlink(id);
                    const allocated = if (padding == 0) id else self.split(id, padding).?;
                    if (padding != 0) self.link(id);
                    if (suffix != 0) self.link(self.split(allocated, size).?);
                    self.used_bytes += self.nodes[allocated].size;
                    return .{ .id = allocated, .offset = self.nodes[allocated].offset };
                }
            }
        }
        return null;
    }

    pub fn release(self: *Tlsf, id: u32) void {
        var head = id;
        const node = self.nodes[id];
        std.debug.assert(id != none and !node.free);
        self.used_bytes -= node.size;
        if (node.prev != none and self.nodes[node.prev].free) {
            head = node.prev;
            self.unlink(head);
            self.merge(head, id);
        }
        if (node.next != none and self.nodes[node.next].free) {
            self.unlink(node.next);
            self.merge(head, node.next);
        }
        self.link(head);
    }

    fn split(self: *Tlsf, id: u32, first_size: u64) ?u32 {
        const tail = self.unused;
        if (tail == none) return null;
        self.unused = self.nodes[tail].free_next;
        const node = &self.nodes[id];
        self.nodes[tail] = .{
            .offset = node.offset + first_size,
            .size = node.size - first_size,
            .prev = id,
            .next = node.next,
        };
        if (node.next != none) self.nodes[node.next].prev = tail;
        node.next = tail;
        node.size = first_size;
        return tail;
    }

    fn merge(self: *Tlsf, first: u32, second: u32) void {
        const next = self.nodes[second].next;
        self.nodes[first].size += self.nodes[second].size;
        self.nodes[first].next = next;
        if (next != none) self.nodes[next].prev = first;
        self.nodes[second] = .{ .free_next = self.unused };
        self.unused = second;
    }

    fn link(self: *Tlsf, id: u32) void {
        const node = &self.nodes[id];
        const class = Class.of(node.size);
        const head = &self.heads[class.level][class.slot];
        node.free = true;
        node.free_prev = none;
        node.free_next = head.*;
        if (head.* != none) self.nodes[head.*].free_prev = id;
        head.* = id;
        self.level_mask |= @as(u64, 1) << class.level;
        self.slot_masks[class.level] |= @as(u8, 1) << class.slot;
    }

    fn unlink(self: *Tlsf, id: u32) void {
        const node = &self.nodes[id];
        const class = Class.of(node.size);
        const head = &self.heads[class.level][class.slot];
        if (node.free_prev == none) {
            head.* = node.free_next;
        } else {
            self.nodes[node.free_prev].free_next = node.free_next;
        }
        if (node.free_next != none) self.nodes[node.free_next].free_prev = node.free_prev;
        if (head.* == none) {
            self.slot_masks[class.level] &= ~(@as(u8, 1) << class.slot);
            if (self.slot_masks[class.level] == 0) self.level_mask &= ~(@as(u64, 1) << class.level);
        }
        node.free = false;
    }
};

test "alignment, fragmentation and coalescing in both directions" {
    var nodes: [32]Node = undefined;
    var tlsf = Tlsf.init(&nodes, 256);
    const a = tlsf.allocate(31, 1).?;
    const b = tlsf.allocate(64, 64).?;
    const c = tlsf.allocate(128, 1).?;
    try std.testing.expectEqual(64, b.offset);
    tlsf.release(a.id);
    tlsf.release(c.id);
    try std.testing.expect(tlsf.allocate(129, 1) == null);
    tlsf.release(b.id);
    try std.testing.expectEqual(0, tlsf.used_bytes);
    const whole = tlsf.allocate(256, 256).?;
    try std.testing.expectEqual(0, whole.offset);
    try std.testing.expect(tlsf.allocate(1, 1) == null);
}

test "tiny bins select increasing sizes and reuse split metadata" {
    var nodes: [16]Node = undefined;
    var tlsf = Tlsf.init(&nodes, 20);
    const a = tlsf.allocate(3, 1).?;
    const b = tlsf.allocate(8, 8).?;
    const c = tlsf.allocate(5, 1).?;
    try std.testing.expectEqual(3, c.offset);
    tlsf.release(b.id);
    tlsf.release(c.id);
    tlsf.release(a.id);
    try std.testing.expect(tlsf.allocate(20, 1) != null);
}

test "metadata capacity never consumes an untracked suffix" {
    var nodes: [4]Node = undefined;
    var tlsf = Tlsf.init(&nodes, 32);
    const first = tlsf.allocate(4, 1).?;
    const second = tlsf.allocate(4, 1).?;
    try std.testing.expect(tlsf.allocate(4, 1) == null);
    try std.testing.expectEqual(8, tlsf.used_bytes);
    tlsf.release(first.id);
    tlsf.release(second.id);
    try std.testing.expect(tlsf.allocate(32, 1) != null);
}

fn checkInvariants(tlsf: *const Tlsf, total: u64) !void {
    // Walk the physical list from the node at offset 0 (id 1 never moves).
    var id: u32 = 1;
    var expected_offset: u64 = 0;
    var used: u64 = 0;
    var prev_free = false;
    while (id != none) : (id = tlsf.nodes[id].next) {
        const node = tlsf.nodes[id];
        try std.testing.expectEqual(expected_offset, node.offset);
        try std.testing.expect(node.size > 0);
        // Coalescing must leave no two physically adjacent free nodes.
        try std.testing.expect(!(prev_free and node.free));
        if (!node.free) used += node.size;
        prev_free = node.free;
        expected_offset += node.size;
    }
    try std.testing.expectEqual(total, expected_offset);
    try std.testing.expectEqual(used, tlsf.used_bytes);
}

test "random allocate/release sequence keeps the block consistent" {
    const total: u64 = 1 << 20;
    var nodes: [512]Node = undefined;
    var tlsf = Tlsf.init(&nodes, total);

    const Live = struct { id: u32, offset: u64, size: u64 };
    var live: [256]Live = undefined;
    var live_count: usize = 0;

    var prng = std.Random.DefaultPrng.init(0x6b657374);
    const random = prng.random();
    var step: u32 = 0;
    while (step < 20_000) : (step += 1) {
        const do_alloc = live_count == 0 or (live_count < live.len and random.boolean());
        if (do_alloc) {
            const size = 1 + random.uintLessThan(u64, if (random.uintLessThan(u8, 8) == 0) 64 * 1024 else 2048);
            const alignment = @as(u64, 1) << random.uintLessThan(u6, 9);
            const range = tlsf.allocate(size, alignment) orelse continue;
            try std.testing.expectEqual(@as(u64, 0), range.offset & (alignment - 1));
            try std.testing.expect(range.offset + size <= total);
            for (live[0..live_count]) |other| {
                const disjoint = range.offset + size <= other.offset or other.offset + other.size <= range.offset;
                try std.testing.expect(disjoint);
            }
            live[live_count] = .{ .id = range.id, .offset = range.offset, .size = size };
            live_count += 1;
        } else {
            const index = random.uintLessThan(usize, live_count);
            tlsf.release(live[index].id);
            live[index] = live[live_count - 1];
            live_count -= 1;
        }
        try checkInvariants(&tlsf, total);
    }

    for (live[0..live_count]) |entry| tlsf.release(entry.id);
    try checkInvariants(&tlsf, total);
    try std.testing.expectEqual(@as(u64, 0), tlsf.used_bytes);
    const whole = tlsf.allocate(total, 1).?;
    try std.testing.expectEqual(@as(u64, 0), whole.offset);
}
