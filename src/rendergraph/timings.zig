const std = @import("std");
const rhi = @import("rhi");

/// Names of the per-frame queue statistics reported next to the passes when compute passes ran
/// on the async compute queue. Busy time is the union of the queue's pass intervals.
pub const graphics_busy = "[queue] graphics busy";
pub const compute_busy = "[queue] compute busy";
pub const queue_overlap = "[queue] overlap";

pub fn Timings(comptime pass_limit: usize) type {
    return struct {
        const Self = @This();
        const queries_per_slot: u32 = pass_limit * 2;
        const statistics = 3;
        const Slot = struct {
            names: [pass_limit][]const u8 = undefined,
            compute: [pass_limit]bool = @splat(false),
            stamped: [pass_limit]bool = @splat(false),
            count: usize = 0,
            asynchronous: bool = false,
            serial: u64 = 0,
        };
        const Samples = struct {
            name: []const u8,
            times: []u64,
            count: u64 = 0,
        };
        const Interval = struct { start: i64, end: i64 };
        pub const FrameSummary = struct { sample_count: usize, p50_ms: f64, p99_ms: f64 };
        pub const Summary = struct { name: []const u8, sample_count: usize, p50_ms: f64, p99_ms: f64 };

        pool: rhi.TimestampPool,
        slots: [rhi.frames_in_flight]Slot = @splat(.{}),
        current: u32 = 0,
        serial: u64 = 0,
        storage: []u64,
        capacity: usize,
        passes: [pass_limit + statistics]Samples = undefined,
        pass_count: usize = 0,
        frame_count: u64 = 0,

        pub fn init(allocator: std.mem.Allocator, capacity: u32) !Self {
            const pool = try rhi.TimestampPool.init(queries_per_slot * rhi.frames_in_flight);
            errdefer pool.deinit();
            return .{ .pool = pool, .storage = try allocator.alloc(u64, (pass_limit + statistics + 1) * capacity), .capacity = capacity };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            rhi.waitIdle() catch {};
            self.pool.deinit();
            allocator.free(self.storage);
        }

        /// Start a frame of `count` passes. Each command buffer resets the queries it writes.
        pub fn begin(self: *Self, count: usize, asynchronous: bool) !void {
            self.current = try rhi.timestampFrameSlot();
            try self.collect(self.current);
            const slot = &self.slots[self.current];
            slot.serial = self.serial;
            slot.count = count;
            slot.asynchronous = asynchronous;
            slot.stamped = @splat(false);
            self.serial += 1;
        }

        /// Reset the queries of passes `first..first + count` in the command buffer that writes them.
        pub fn reset(self: *Self, cmd: rhi.CommandBuffer, first: usize, count: usize, compute: bool) !void {
            if (count != 0 and (!compute or self.pool.compute_bits != 0)) try self.pool.reset(cmd, self.current * queries_per_slot + @as(u32, @intCast(first)) * 2, @as(u32, @intCast(count)) * 2);
        }

        pub fn stamp(self: *Self, cmd: rhi.CommandBuffer, index: usize, name: []const u8, compute: bool, end: bool) !void {
            if (compute and self.pool.compute_bits == 0) return;
            const slot = &self.slots[self.current];
            if (end) {
                slot.names[index] = name;
                slot.compute[index] = compute;
                slot.stamped[index] = true;
            }
            try self.pool.stamp(cmd, self.current * queries_per_slot + @as(u32, @intCast(2 * index)) + @intFromBool(end));
        }

        fn collect(self: *Self, index: u32) !void {
            const slot = &self.slots[index];
            if (slot.count == 0) return;
            defer slot.count = 0;
            var intervals: [pass_limit]Interval = undefined;
            var origin: ?u64 = null;
            const comparable = !slot.asynchronous or (self.pool.shared_clock and self.pool.compute_bits != 0);
            const bits = if (slot.asynchronous) @min(self.pool.valid_bits, self.pool.compute_bits) else self.pool.valid_bits;
            for (0..slot.count) |i| {
                if (!slot.stamped[i]) continue;
                var values: [2]u64 = undefined;
                try self.pool.read(index * queries_per_slot + @as(u32, @intCast(2 * i)), &values);
                if (comparable) {
                    const base = origin orelse values[0];
                    origin = base;
                    intervals[i] = .{ .start = self.offset(base, values[0], bits), .end = self.offset(base, values[1], bits) };
                }
                const samples = try self.samplesFor(slot.names[i]);
                samples.times[samples.count % self.capacity] = self.pool.elapsedNs(values[0], values[1], slot.compute[i]);
                samples.count += 1;
            }
            if (origin == null) return;
            var queues: [2][pass_limit]Interval = undefined;
            var counts: [2]usize = .{ 0, 0 };
            var first: i64 = std.math.maxInt(i64);
            var last: i64 = std.math.minInt(i64);
            for (0..slot.count) |i| {
                if (!slot.stamped[i]) continue;
                const q = @intFromBool(slot.compute[i]);
                queues[q][counts[q]] = intervals[i];
                counts[q] += 1;
                first = @min(first, intervals[i].start);
                last = @max(last, intervals[i].end);
            }
            self.storage[(pass_limit + statistics) * self.capacity + self.frame_count % self.capacity] = @intCast(@max(0, last - first));
            self.frame_count += 1;
            if (counts[1] == 0) return;
            const graphics = merge(queues[0][0..counts[0]]);
            const compute = merge(queues[1][0..counts[1]]);
            const overlap = intersect(graphics, compute);
            for ([_][]const u8{ graphics_busy, compute_busy, queue_overlap }, [_]i64{ total(graphics), total(compute), overlap }) |name, ns| {
                const samples = try self.samplesFor(name);
                samples.times[samples.count % self.capacity] = @intCast(ns);
                samples.count += 1;
            }
        }

        fn offset(self: *const Self, origin: u64, value: u64, bits: u32) i64 {
            const mask = if (bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
            var delta = (value -% origin) & mask;
            // A pass on the other queue can start before the reference pass.
            if (bits < 64 and delta >= @as(u64, 1) << @as(u6, @intCast(bits - 1))) delta -%= mask + 1;
            const ticks: i64 = @bitCast(delta);
            return @intFromFloat(@as(f64, @floatFromInt(ticks)) * self.pool.period_ns);
        }

        /// Sort by start and merge overlapping intervals in place.
        fn merge(intervals: []Interval) []Interval {
            if (intervals.len < 2) return intervals;
            for (1..intervals.len) |i| {
                const item = intervals[i];
                var at = i;
                while (at > 0 and intervals[at - 1].start > item.start) : (at -= 1) intervals[at] = intervals[at - 1];
                intervals[at] = item;
            }
            var count: usize = 0;
            for (intervals) |item| {
                if (count != 0 and item.start <= intervals[count - 1].end) {
                    intervals[count - 1].end = @max(intervals[count - 1].end, item.end);
                } else {
                    intervals[count] = item;
                    count += 1;
                }
            }
            return intervals[0..count];
        }

        fn total(intervals: []const Interval) i64 {
            var sum: i64 = 0;
            for (intervals) |item| sum += item.end - item.start;
            return sum;
        }

        fn intersect(a: []const Interval, b: []const Interval) i64 {
            var sum: i64 = 0;
            for (a) |x| {
                for (b) |y| sum += @max(0, @min(x.end, y.end) - @max(x.start, y.start));
            }
            return sum;
        }

        fn samplesFor(self: *Self, name: []const u8) !*Samples {
            for (self.passes[0..self.pass_count]) |*samples| {
                if (std.mem.eql(u8, samples.name, name)) return samples;
            }
            if (self.pass_count == self.passes.len) return error.TooManyTimingPasses;
            const base = self.pass_count * self.capacity;
            const result = &self.passes[self.pass_count];
            result.* = .{ .name = name, .times = self.storage[base..][0..self.capacity] };
            self.pass_count += 1;
            return result;
        }

        /// Queue statistics follow the passes and are dropped if the output is full.
        pub fn summarize(self: *Self, output: *[pass_limit]Summary) ![]const Summary {
            try rhi.waitIdle();
            var order: [rhi.frames_in_flight]u32 = undefined;
            for (&order, 0..) |*index, i| index.* = @intCast(i);
            std.mem.sortUnstable(u32, &order, self, older);
            for (order) |index| try self.collect(index);
            const count = @min(self.pass_count, pass_limit);
            for (self.passes[0..count], output[0..count]) |samples, *summary| {
                const sorted = samples.times[0..@min(samples.count, self.capacity)];
                std.mem.sortUnstable(u64, sorted, {}, std.sort.asc(u64));
                summary.* = .{
                    .name = samples.name,
                    .sample_count = sorted.len,
                    .p50_ms = percentile(sorted, 50),
                    .p99_ms = percentile(sorted, 99),
                };
            }
            return output[0..count];
        }

        /// Call after summarize has collected the remaining submitted frames.
        pub fn summarizeFrames(self: *Self) ?FrameSummary {
            const sorted = self.storage[(pass_limit + statistics) * self.capacity ..][0..@min(self.frame_count, self.capacity)];
            if (sorted.len == 0) return null;
            std.mem.sortUnstable(u64, sorted, {}, std.sort.asc(u64));
            return .{ .sample_count = sorted.len, .p50_ms = percentile(sorted, 50), .p99_ms = percentile(sorted, 99) };
        }

        fn older(self: *const Self, a: u32, b: u32) bool {
            return self.slots[a].serial < self.slots[b].serial;
        }

        fn percentile(sorted: []const u64, percent: usize) f64 {
            return @as(f64, @floatFromInt(sorted[(sorted.len * percent - 1) / 100])) / 1_000_000;
        }
    };
}
