const std = @import("std");
const builtin = @import("builtin");
const Arena = @import("../memory/arena.zig").Arena;
const thread = @import("platform").thread;

/// Fixed-capacity lock-free bounded MPMC queue (Dmitry Vyukov algorithm).
/// Used for the global job injection queue and the lock-free job slot freelist.
/// Backing storage is allocated once from an Arena at initialization time.
pub fn MpmcQueue(comptime T: type) type {
    return struct {
        const Self = @This();

        const Cell = struct {
            sequence: std.atomic.Value(usize),
            data: T,
        };

        // Place enqueue and dequeue cursors on separate cache lines to avoid false sharing
        // between producers and consumers.
        enqueue_pos: std.atomic.Value(usize) align(64) = .init(0),
        dequeue_pos: std.atomic.Value(usize) align(64) = .init(0),
        buffer: []Cell,
        mask: usize,

        pub fn init(arena: *Arena, capacity: usize) error{ OutOfMemory, InvalidCapacity }!Self {
            if (capacity < 2 or !std.math.isPowerOfTwo(capacity)) {
                return error.InvalidCapacity;
            }
            const buf = try arena.allocSlice(Cell, capacity);
            for (buf, 0..) |*cell, i| {
                cell.sequence = .init(i);
                cell.data = std.mem.zeroes(T);
            }
            return .{
                .buffer = buf,
                .mask = capacity - 1,
            };
        }

        pub fn enqueue(self: *Self, item: T) error{Full}!void {
            var pos = self.enqueue_pos.load(.monotonic);
            while (true) {
                const cell = &self.buffer[pos & self.mask];
                // Acquire on `sequence` synchronizes with the previous consumer's release store,
                // ensuring the previous consumer has finished reading `cell.data`.
                const seq = cell.sequence.load(.acquire);
                const diff: isize = @bitCast(seq -% pos);
                if (diff == 0) {
                    // Claim this slot. Monotonic is sufficient because data synchronization
                    // happens through `cell.sequence` acquire/release pairs.
                    if (self.enqueue_pos.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |actual| {
                        pos = actual;
                    } else {
                        cell.data = item;
                        // Release publishes `cell.data` to the matching consumer's acquire load.
                        cell.sequence.store(pos +% 1, .release);
                        return;
                    }
                } else if (diff < 0) {
                    // The cell still holds the item from one lap ago. Either the queue is
                    // full, or the consumer that claimed that item has not yet released the
                    // cell. Only the first case is Full; in the second, the consumer is a few
                    // instructions from finishing, so wait for it.
                    // Signed: `pos` may be stale and already behind `dequeue_pos`.
                    const used: isize = @bitCast(pos -% self.dequeue_pos.load(.acquire));
                    if (used >= @as(isize, @intCast(self.buffer.len))) return error.Full;
                    std.atomic.spinLoopHint();
                    pos = self.enqueue_pos.load(.monotonic);
                } else {
                    pos = self.enqueue_pos.load(.monotonic);
                }
            }
        }

        pub fn dequeue(self: *Self) ?T {
            var pos = self.dequeue_pos.load(.monotonic);
            while (true) {
                const cell = &self.buffer[pos & self.mask];
                // Acquire on `sequence` synchronizes with the producer's release store,
                // guaranteeing `cell.data` is fully visible before we read it.
                const seq = cell.sequence.load(.acquire);
                const diff: isize = @bitCast(seq -% (pos +% 1));
                if (diff == 0) {
                    if (self.dequeue_pos.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |actual| {
                        pos = actual;
                    } else {
                        const item = cell.data;
                        // Release marks the slot reusable for the next wrap-around producer
                        // only after `cell.data` has been copied out.
                        cell.sequence.store(pos +% self.mask +% 1, .release);
                        return item;
                    }
                } else if (diff < 0) {
                    // The cell has not been published. Either the queue is empty, or a
                    // producer has claimed this position and is still writing the item.
                    // Only the first case is empty; in the second, wait for the producer.
                    const pending: isize = @bitCast(self.enqueue_pos.load(.acquire) -% pos);
                    if (pending <= 0) return null;
                    std.atomic.spinLoopHint();
                    pos = self.dequeue_pos.load(.monotonic);
                } else {
                    pos = self.dequeue_pos.load(.monotonic);
                }
            }
        }
    };
}

test "MpmcQueue FIFO order, full/empty, and wrap-around" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    var arena = try Arena.init(Arena.commit_unit);
    defer arena.deinit() catch unreachable;

    var q = try MpmcQueue(u32).init(&arena, 4);
    try testing.expectEqual(@as(?u32, null), q.dequeue());

    try q.enqueue(10);
    try q.enqueue(20);
    try q.enqueue(30);
    try q.enqueue(40);
    try testing.expectError(error.Full, q.enqueue(50));

    try testing.expectEqual(@as(?u32, 10), q.dequeue());
    try testing.expectEqual(@as(?u32, 20), q.dequeue());
    try q.enqueue(50);
    try q.enqueue(60);
    try testing.expectEqual(@as(?u32, 30), q.dequeue());
    try testing.expectEqual(@as(?u32, 40), q.dequeue());
    try testing.expectEqual(@as(?u32, 50), q.dequeue());
    try testing.expectEqual(@as(?u32, 60), q.dequeue());
    try testing.expectEqual(@as(?u32, null), q.dequeue());
}

test "MpmcQueue never reports spurious Full or empty under contention" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    // The queue holds `capacity` items and each thread holds at most one, so the
    // queue is never logically full when a thread enqueues and never logically
    // empty when a thread dequeues. Any Full or null result is spurious.
    const capacity: usize = 8;
    const thread_count: usize = 4;
    const iterations: u32 = 200_000;

    var arena = try Arena.init(Arena.commit_unit);
    defer arena.deinit() catch unreachable;

    var q = try MpmcQueue(u32).init(&arena, capacity);
    for (0..capacity) |i| try q.enqueue(@intCast(i));

    const Shared = struct {
        q: *MpmcQueue(u32),
        spurious_full: std.atomic.Value(u32) = .init(0),
        spurious_empty: std.atomic.Value(u32) = .init(0),
    };

    const entry = struct {
        fn run(arg: ?*anyopaque) callconv(.winapi) u32 {
            const shared: *Shared = @ptrCast(@alignCast(arg.?));
            var i: u32 = 0;
            while (i < iterations) : (i += 1) {
                const item = shared.q.dequeue() orelse {
                    _ = shared.spurious_empty.fetchAdd(1, .monotonic);
                    continue;
                };
                while (true) {
                    shared.q.enqueue(item) catch {
                        _ = shared.spurious_full.fetchAdd(1, .monotonic);
                        continue;
                    };
                    break;
                }
            }
            return 0;
        }
    }.run;

    var shared = Shared{ .q = &q };
    var threads: [thread_count]thread.Thread = undefined;
    for (&threads) |*t| t.* = try thread.spawn(entry, &shared, 0);
    for (&threads) |*t| t.join();

    try testing.expectEqual(@as(u32, 0), shared.spurious_full.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), shared.spurious_empty.load(.monotonic));

    // Every item is still present exactly once.
    var seen: [capacity]u32 = @splat(0);
    while (q.dequeue()) |item| seen[item] += 1;
    for (seen) |count| try testing.expectEqual(@as(u32, 1), count);
}
