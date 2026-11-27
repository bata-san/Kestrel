const std = @import("std");
const rhi = @import("rhi");

pub fn Timings(comptime pass_limit: usize) type {
    return struct {
        const Self = @This();
        const queries_per_slot: u32 = pass_limit * 2;
        const Slot = struct {
            names: [pass_limit][]const u8 = undefined,
            count: usize = 0,
            serial: u64 = 0,
        };
        const Samples = struct {
            name: []const u8,
            times: []u64,
            count: u64 = 0,
        };
        pub const FrameSummary = struct { sample_count: usize, p50_ms: f64, p99_ms: f64 };
        pub const Summary = struct { name: []const u8, sample_count: usize, p50_ms: f64, p99_ms: f64 };

        pool: rhi.TimestampPool,
        slots: [rhi.frames_in_flight]Slot = @splat(.{}),
        current: u32 = 0,
        serial: u64 = 0,
        storage: []u64,
        capacity: usize,
        passes: [pass_limit]Samples = undefined,
        pass_count: usize = 0,
        frame_count: u64 = 0,

        pub fn init(allocator: std.mem.Allocator, capacity: u32) !Self {
            const pool = try rhi.TimestampPool.init(queries_per_slot * rhi.frames_in_flight);
            errdefer pool.deinit();
            return .{ .pool = pool, .storage = try allocator.alloc(u64, (pass_limit + 1) * capacity), .capacity = capacity };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            rhi.waitIdle() catch {};
            self.pool.deinit();
            allocator.free(self.storage);
        }

        pub fn begin(self: *Self, cmd: rhi.CommandBuffer, count: usize) !void {
            self.current = try rhi.timestampFrameSlot();
            try self.collect(self.current);
            self.slots[self.current].serial = self.serial;
            self.serial += 1;
            if (count != 0) try self.pool.reset(cmd, self.current * queries_per_slot, @as(u32, @intCast(count)) * 2);
        }

        pub fn stamp(self: *Self, cmd: rhi.CommandBuffer, position: usize, name: []const u8, end: bool) !void {
            const slot = &self.slots[self.current];
            if (end) {
                slot.names[position] = name;
                slot.count = position + 1;
            }
            try self.pool.stamp(cmd, self.current * queries_per_slot + @as(u32, @intCast(2 * position)) + @intFromBool(end));
        }

        fn collect(self: *Self, index: u32) !void {
            const slot = &self.slots[index];
            if (slot.count == 0) return;
            var values: [queries_per_slot]u64 = undefined;
            try self.pool.read(index * queries_per_slot, values[0 .. slot.count * 2]);
            const frame_elapsed = self.pool.elapsedNs(values[0], values[slot.count * 2 - 1]);
            self.storage[pass_limit * self.capacity + self.frame_count % self.capacity] = frame_elapsed;
            self.frame_count += 1;
            for (slot.names[0..slot.count], 0..) |name, i| {
                const samples = try self.samplesFor(name);
                const elapsed = self.pool.elapsedNs(values[2 * i], values[2 * i + 1]);
                samples.times[samples.count % self.capacity] = elapsed;
                samples.count += 1;
            }
            slot.count = 0;
        }

        fn samplesFor(self: *Self, name: []const u8) !*Samples {
            for (self.passes[0..self.pass_count]) |*samples| {
                if (std.mem.eql(u8, samples.name, name)) return samples;
            }
            if (self.pass_count == pass_limit) return error.TooManyTimingPasses;
            const base = self.pass_count * self.capacity;
            const result = &self.passes[self.pass_count];
            result.* = .{ .name = name, .times = self.storage[base..][0..self.capacity] };
            self.pass_count += 1;
            return result;
        }

        pub fn summarize(self: *Self, output: *[pass_limit]Summary) ![]const Summary {
            try rhi.waitIdle();
            var order: [rhi.frames_in_flight]u32 = undefined;
            for (&order, 0..) |*index, i| index.* = @intCast(i);
            std.mem.sortUnstable(u32, &order, self, older);
            for (order) |index| try self.collect(index);
            for (self.passes[0..self.pass_count], output[0..self.pass_count]) |samples, *summary| {
                const sorted = samples.times[0..@min(samples.count, self.capacity)];
                std.mem.sortUnstable(u64, sorted, {}, std.sort.asc(u64));
                summary.* = .{
                    .name = samples.name,
                    .sample_count = sorted.len,
                    .p50_ms = percentile(sorted, 50),
                    .p99_ms = percentile(sorted, 99),
                };
            }
            return output[0..self.pass_count];
        }

        /// Call after summarize has collected the remaining submitted frames.
        pub fn summarizeFrames(self: *Self) ?FrameSummary {
            const sorted = self.storage[pass_limit * self.capacity ..][0..@min(self.frame_count, self.capacity)];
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
