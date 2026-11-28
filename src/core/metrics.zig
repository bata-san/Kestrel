const std = @import("std");
const builtin = @import("builtin");
const file = @import("platform").file;

pub const default_capacity = 4096;

pub const Summary = struct {
    frame_count: u64,
    sample_count: usize,
    mean_ms: f64 = 0,
    p50_ms: f64 = 0,
    p95_ms: f64 = 0,
    p99_ms: f64 = 0,
    max_ms: f64 = 0,
    max_allocations_per_frame: u64,
    total_frame_allocations: u64,
    build_mode: []const u8 = switch (builtin.optimize) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    },
    headless: bool,
};

/// Render graph transient memory. Without aliasing every transient owns its memory.
pub const TransientMemory = struct {
    aliasing: bool,
    resources: u32,
    aliased_resources: u32,
    heaps: u32,
    unaliased_bytes: u64,
    aliased_bytes: u64,
    allocated_bytes: u64,
    reduction_percent: f64,
};

/// Latest report from the render graph. Written by the main thread outside frames and read at shutdown.
pub var transient_memory: ?TransientMemory = null;

pub const Metrics = extern struct {
    samples: [*]u64,
    scratch: [*]u64,
    capacity: u32,
    frame_count: u64 = 0,
    max_allocations_per_frame: u64 = 0,
    total_frame_allocations: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, capacity: u32) !Metrics {
        if (capacity == 0) return error.InvalidSampleCapacity;
        const samples = try allocator.alloc(u64, capacity);
        errdefer allocator.free(samples);
        const scratch = try allocator.alloc(u64, capacity);
        return .{ .samples = samples.ptr, .scratch = scratch.ptr, .capacity = capacity };
    }

    pub fn deinit(self: *Metrics, allocator: std.mem.Allocator) void {
        allocator.free(self.scratch[0..self.capacity]);
        allocator.free(self.samples[0..self.capacity]);
        self.* = undefined;
    }

    pub fn record(self: *Metrics, elapsed_ns: u64, allocations: u64) void {
        self.samples[self.slot(self.frame_count)] = elapsed_ns;
        self.frame_count += 1;
        self.max_allocations_per_frame = @max(self.max_allocations_per_frame, allocations);
        self.total_frame_allocations += allocations;
    }

    fn slot(self: *const Metrics, frame: u64) usize {
        return @intCast(frame % self.capacity);
    }

    pub fn summarize(self: *Metrics, headless: bool) Summary {
        const count: usize = @intCast(@min(self.frame_count, self.capacity));
        var summary: Summary = .{
            .frame_count = self.frame_count,
            .sample_count = count,
            .max_allocations_per_frame = self.max_allocations_per_frame,
            .total_frame_allocations = self.total_frame_allocations,
            .headless = headless,
        };
        if (count == 0) return summary;

        const sorted = self.scratch[0..count];
        @memcpy(sorted, self.samples[0..count]);
        std.mem.sortUnstable(u64, sorted, {}, std.sort.asc(u64));
        var sum_ns: u128 = 0;
        for (sorted) |sample| sum_ns += sample;
        summary.mean_ms = toMs(sum_ns) / @as(f64, @floatFromInt(count));
        summary.p50_ms = toMs(percentile(sorted, 50));
        summary.p95_ms = toMs(percentile(sorted, 95));
        summary.p99_ms = toMs(percentile(sorted, 99));
        summary.max_ms = toMs(sorted[count - 1]);
        return summary;
    }

    pub fn writeOutput(self: *Metrics, path: []const u8, headless: bool, extra: anytype) !void {
        const summary = self.summarize(headless);
        var directory: file.Directory = undefined;
        try directory.init(path);
        try self.writeCsv(&directory, summary.sample_count);

        const output = try directory.createFile(std.unicode.utf8ToUtf16LeStringLiteral("summary.json"));
        defer output.close();
        var buffer: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        var json: std.json.Stringify = .{ .writer = &writer, .options = .{ .whitespace = .indent_2 } };
        try json.beginObject();
        inline for (@typeInfo(Summary).@"struct".field_names) |field| {
            try json.objectField(field);
            try json.write(@field(summary, field));
        }
        inline for (@typeInfo(@TypeOf(extra)).@"struct".field_names) |field| {
            try json.objectField(field);
            try json.write(@field(extra, field));
        }
        if (transient_memory) |memory| {
            try json.objectField("rendergraph_memory");
            try json.write(memory);
        }
        try json.endObject();
        try writer.writeByte('\n');
        try output.writeAll(writer.buffered());
    }

    fn writeCsv(self: *const Metrics, directory: *file.Directory, count: usize) !void {
        const output = try directory.createFile(std.unicode.utf8ToUtf16LeStringLiteral("frametimes.csv"));
        defer output.close();
        try output.writeAll("frame,ms\n");
        var frame = self.frame_count - count;
        while (frame < self.frame_count) : (frame += 1) {
            var buffer: [96]u8 = undefined;
            const row = try std.fmt.bufPrint(&buffer, "{d},{d:.6}\n", .{ frame + 1, toMs(self.samples[self.slot(frame)]) });
            try output.writeAll(row);
        }
    }
};

fn toMs(ns: u128) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000;
}

/// Nearest rank: ceil(percent * count / 100), using a one-based rank.
fn percentile(sorted: []const u64, percent: u8) u64 {
    const index: usize = @intCast((@as(u128, sorted.len) * percent - 1) / 100);
    return sorted[index];
}

test "summary uses nearest ranks for the latest samples and counts all allocations" {
    const testing = std.testing;
    var metrics = try Metrics.init(testing.allocator, 100);
    defer metrics.deinit(testing.allocator);

    const empty = metrics.summarize(true);
    try testing.expectEqual(0, empty.sample_count);
    try testing.expectEqual(0, empty.p99_ms);

    metrics.record(1_000_000_000, 7);
    for (0..100) |i| metrics.record((100 - i) * 1_000_000, 1);
    const summary = metrics.summarize(true);
    try testing.expectEqual(101, summary.frame_count);
    try testing.expectEqual(100, summary.sample_count);
    try testing.expectEqual(50.5, summary.mean_ms);
    try testing.expectEqual(50, summary.p50_ms);
    try testing.expectEqual(95, summary.p95_ms);
    try testing.expectEqual(99, summary.p99_ms);
    try testing.expectEqual(100, summary.max_ms);
    try testing.expectEqual(7, summary.max_allocations_per_frame);
    try testing.expectEqual(107, summary.total_frame_allocations);
}
