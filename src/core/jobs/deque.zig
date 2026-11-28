const std = @import("std");
const builtin = @import("builtin");
const Arena = @import("../memory/arena.zig").Arena;
const thread = @import("platform").thread;

/// Fixed-capacity Chase-Lev work-stealing deque (Lê et al., PPoPP 2013).
/// Single owner calls `push` and `pop` (LIFO); any number of thieves call `steal` (FIFO).
/// Backing storage is allocated once from an Arena at initialization time.
pub fn WorkStealingDeque(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const StealResult = union(enum) {
            success: T,
            empty,
            abort,
        };

        // Separate top and bottom onto distinct cache lines to prevent false sharing
        // between the owner thread (writing bottom) and stealing threads (CAS on top).
        top: std.atomic.Value(i64) align(64) = .init(0),
        bottom: std.atomic.Value(i64) align(64) = .init(0),
        buffer: []std.atomic.Value(T),
        mask: usize,
        capacity: i64,

        pub fn init(arena: *Arena, capacity: usize) error{ OutOfMemory, InvalidCapacity }!Self {
            if (capacity < 2 or !std.math.isPowerOfTwo(capacity)) {
                return error.InvalidCapacity;
            }
            const buf = try arena.allocSlice(std.atomic.Value(T), capacity);
            for (buf) |*slot| {
                slot.* = .init(std.mem.zeroes(T));
            }
            return .{
                .buffer = buf,
                .mask = capacity - 1,
                .capacity = @intCast(capacity),
            };
        }

        /// Push an item onto the bottom of the deque. Must only be called by the owner thread.
        pub fn push(self: *Self, item: T) error{Full}!void {
            // Only the owner mutates `bottom`, so a monotonic load always observes the latest value.
            const b = self.bottom.load(.monotonic);
            // Acquire on `top` synchronizes with stealer CAS (.seq_cst) so we observe
            // freed slots accurately before overwriting ring buffer entries.
            const t = self.top.load(.acquire);
            if (b - t >= self.capacity) return error.Full;

            const idx: usize = @intCast(@as(u64, @bitCast(b)) & self.mask);
            // Atomic monotonic store avoids data-race UB against speculative stealer reads;
            // visibility is established by the release store to `bottom` below.
            self.buffer[idx].store(item, .monotonic);

            // Release store publishes the buffer write before incrementing `bottom`,
            // pairing with the stealer's acquire load of `bottom`.
            self.bottom.store(b + 1, .release);
        }

        /// Pop an item from the bottom of the deque (LIFO). Must only be called by the owner thread.
        pub fn pop(self: *Self) ?T {
            const b = self.bottom.load(.monotonic) - 1;
            // Publish the decremented `bottom` with seq_cst (equivalent to relaxed store + seq_cst fence
            // in Lê et al.). This establishes a total order with stealers' seq_cst load of `top`,
            // ensuring that owner and stealer cannot both miss each other's updates on the last item.
            _ = self.bottom.swap(b, .seq_cst);

            // seq_cst (not monotonic): together with the seq_cst swap above and the stealer's seq_cst
            // loads this forms the store-buffering pattern that needs SC on all four accesses.
            // x86 compiles this to a plain mov; weaker models (ARM) would otherwise allow the owner
            // and a stealer to both take the same item.
            const t = self.top.load(.seq_cst);
            if (t <= b) {
                const idx: usize = @intCast(@as(u64, @bitCast(b)) & self.mask);
                const item = self.buffer[idx].load(.monotonic);
                if (t == b) {
                    // Last element in the deque: race with stealers using a seq_cst CAS on `top`.
                    const won = self.top.cmpxchgStrong(t, t + 1, .seq_cst, .monotonic) == null;
                    // Restore `bottom` to empty state (t + 1 == b + 1).
                    self.bottom.store(b + 1, .monotonic);
                    return if (won) item else null;
                }
                return item;
            } else {
                // Deque was already empty; restore `bottom`.
                self.bottom.store(b + 1, .monotonic);
                return null;
            }
        }

        /// Steal an item from the top of the deque (FIFO). Safe to call concurrently from any thread.
        pub fn steal(self: *Self) StealResult {
            // seq_cst load of `top` orders this load before the subsequent load of `bottom`
            // and participates in the total order with owner's `bottom.swap(..., .seq_cst)`.
            const t = self.top.load(.seq_cst);
            // Acquire load of `bottom` synchronizes with owner's release store in `push`,
            // guaranteeing that the buffer element at `t` is fully written before we read it.
            // seq_cst (also acquire): pairs with the owner's release store in `push` and takes part in
            // the total order with the owner's seq_cst `bottom.swap` in `pop`.
            const b = self.bottom.load(.seq_cst);
            if (t < b) {
                const idx: usize = @intCast(@as(u64, @bitCast(t)) & self.mask);
                // Speculative monotonic load; if another stealer or owner wins the CAS below,
                // this value is discarded without being observed by the caller.
                const item = self.buffer[idx].load(.monotonic);
                // seq_cst CAS claims slot `t` and synchronizes with owner's `pop` and `push`.
                if (self.top.cmpxchgStrong(t, t + 1, .seq_cst, .monotonic) != null) {
                    return .abort;
                }
                return .{ .success = item };
            }
            return .empty;
        }
    };
}

test "WorkStealingDeque single-threaded LIFO push/pop and wrap-around" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    var arena = try Arena.init(Arena.commit_unit);
    defer arena.deinit() catch unreachable;

    var deque = try WorkStealingDeque(u32).init(&arena, 8);
    try testing.expectEqual(@as(?u32, null), deque.pop());
    try testing.expectEqual(WorkStealingDeque(u32).StealResult.empty, deque.steal());

    for (0..8) |i| {
        try deque.push(@intCast(i));
    }
    try testing.expectError(error.Full, deque.push(999));

    // Steal takes from top (FIFO: 0, 1).
    try testing.expectEqual(WorkStealingDeque(u32).StealResult{ .success = 0 }, deque.steal());
    try testing.expectEqual(WorkStealingDeque(u32).StealResult{ .success = 1 }, deque.steal());

    // Pop takes from bottom (LIFO: 7 down to 2).
    var expected: u32 = 7;
    while (expected >= 2) : (expected -= 1) {
        try testing.expectEqual(@as(?u32, expected), deque.pop());
        if (expected == 2) break;
    }
    try testing.expectEqual(@as(?u32, null), deque.pop());

    // Wrap around the ring buffer multiple times.
    for (0..64) |i| {
        try deque.push(@intCast(100 + i));
        try testing.expectEqual(@as(?u32, @intCast(100 + i)), deque.pop());
    }
}

test "WorkStealingDeque 1 owner + N thieves with 100k items: no duplicates, no losses" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    const total_items: u32 = 100_000;
    const thief_count: usize = 4;

    var arena = try Arena.init(4 * 1024 * 1024);
    defer arena.deinit() catch unreachable;

    var deque = try WorkStealingDeque(u32).init(&arena, 1024);
    const seen = try arena.allocSlice(std.atomic.Value(u32), total_items);
    for (seen) |*slot| slot.* = .init(0);

    const Shared = struct {
        deque: *WorkStealingDeque(u32),
        seen: []std.atomic.Value(u32),
        done: std.atomic.Value(bool) = .init(false),
        consumed: std.atomic.Value(u32) = .init(0),
    };

    const thiefEntry = struct {
        fn run(arg: ?*anyopaque) callconv(.winapi) u32 {
            const shared: *Shared = @ptrCast(@alignCast(arg.?));
            while (true) {
                switch (shared.deque.steal()) {
                    .success => |id| {
                        _ = shared.seen[id].fetchAdd(1, .monotonic);
                        _ = shared.consumed.fetchAdd(1, .monotonic);
                    },
                    .abort => std.atomic.spinLoopHint(),
                    .empty => {
                        if (shared.done.load(.acquire)) break;
                        std.atomic.spinLoopHint();
                    },
                }
            }
            return 0;
        }
    }.run;

    var shared = Shared{
        .deque = &deque,
        .seen = seen,
    };

    var thieves: [thief_count]thread.Thread = undefined;
    for (&thieves) |*t| {
        t.* = try thread.spawn(thiefEntry, &shared, 0);
    }

    // Owner pushes all items and pops periodically to stress owner-vs-thief races.
    var next_id: u32 = 0;
    while (next_id < total_items) {
        deque.push(next_id) catch {
            // Deque is full: owner pops one item to make progress.
            if (deque.pop()) |id| {
                _ = seen[id].fetchAdd(1, .monotonic);
                _ = shared.consumed.fetchAdd(1, .monotonic);
            }
            continue;
        };
        next_id += 1;
        if ((next_id & 3) == 0) {
            if (deque.pop()) |id| {
                _ = seen[id].fetchAdd(1, .monotonic);
                _ = shared.consumed.fetchAdd(1, .monotonic);
            }
        }
    }

    // Drain remaining items as owner while thieves continue stealing.
    while (deque.pop()) |id| {
        _ = seen[id].fetchAdd(1, .monotonic);
        _ = shared.consumed.fetchAdd(1, .monotonic);
    }

    shared.done.store(true, .release);
    for (&thieves) |*t| t.join();

    try testing.expectEqual(total_items, shared.consumed.load(.acquire));
    for (seen) |*slot| {
        try testing.expectEqual(@as(u32, 1), slot.load(.monotonic));
    }
}
