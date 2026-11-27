const std = @import("std");

pub const tracy_enabled = @import("build_options").tracy;

// Match public/tracy/TracyC.h from the pinned client release.
const SourceLocation = extern struct {
    name: [*:0]const u8,
    function: [*:0]const u8,
    file: [*:0]const u8,
    line: u32,
    color: u32 = 0,
};
const Context = extern struct { id: u32, active: i32 };
extern fn ___tracy_emit_zone_begin(location: *const SourceLocation, active: i32) Context;
extern fn ___tracy_emit_zone_end(context: Context) void;
extern fn ___tracy_emit_frame_mark(name: ?[*:0]const u8) void;
extern fn ___tracy_emit_plot(name: [*:0]const u8, value: f64) void;
extern fn ___tracy_emit_message(text: [*]const u8, len: usize, depth: i32) void;
extern fn ___tracy_set_thread_name(name: [*:0]const u8) void;
extern fn ___tracy_emit_memory_alloc_named(ptr: *const anyopaque, size: usize, secure: i32, pool: [*:0]const u8) void;
extern fn ___tracy_emit_memory_free_named(ptr: *const anyopaque, secure: i32, pool: [*:0]const u8) void;

pub const Zone = if (tracy_enabled) struct {
    context: Context,
    pub inline fn end(self: @This()) void {
        ___tracy_emit_zone_end(self.context);
    }
} else struct {
    pub inline fn end(_: @This()) void {}
};

pub inline fn zone(comptime name: [:0]const u8) Zone {
    if (tracy_enabled) {
        const Static = struct {
            const location: SourceLocation = .{ .name = name.ptr, .function = name.ptr, .file = "Kestrel", .line = 0 };
        };
        return .{ .context = ___tracy_emit_zone_begin(&Static.location, 1) };
    }
    return .{};
}

pub inline fn zoneAt(comptime name: [:0]const u8, comptime source: std.builtin.SourceLocation) Zone {
    if (tracy_enabled) {
        const Static = struct {
            const location: SourceLocation = .{ .name = name.ptr, .function = source.fn_name.ptr, .file = source.file.ptr, .line = source.line };
        };
        return .{ .context = ___tracy_emit_zone_begin(&Static.location, 1) };
    }
    return .{};
}

pub inline fn frameMark() void {
    if (tracy_enabled) ___tracy_emit_frame_mark(null);
}

pub inline fn plot(comptime name: [:0]const u8, value: f64) void {
    if (tracy_enabled) ___tracy_emit_plot(name.ptr, value);
}

pub inline fn message(text: []const u8) void {
    if (tracy_enabled) ___tracy_emit_message(text.ptr, text.len, 0);
}

pub inline fn threadName(name: [:0]const u8) void {
    if (tracy_enabled) ___tracy_set_thread_name(name.ptr);
}

pub inline fn memoryAlloc(comptime pool: [:0]const u8, ptr: *const anyopaque, size: usize) void {
    if (tracy_enabled) ___tracy_emit_memory_alloc_named(ptr, size, 0, pool.ptr);
}

pub inline fn memoryFree(comptime pool: [:0]const u8, ptr: *const anyopaque) void {
    if (tracy_enabled) ___tracy_emit_memory_free_named(ptr, 0, pool.ptr);
}

test "profiler API can run without a server" {
    if (!tracy_enabled) try std.testing.expectEqual(@as(usize, 0), @sizeOf(Zone));
    const z = zoneAt("Profiler test", @src());
    defer z.end();
    plot("Test", 1);
    message("Profiler test");
    threadName("Profiler test thread");
    var data: u32 = 0;
    memoryAlloc("Test", &data, @sizeOf(u32));
    memoryFree("Test", &data);
    frameMark();
}
