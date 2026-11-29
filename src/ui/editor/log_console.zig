const std = @import("std");
const widgets = @import("../widgets.zig");

pub const Severity = enum(u8) {
    info,
    ok,
    warn,
    err,

    pub fn tag(self: Severity) []const u8 {
        return switch (self) {
            .info => "INFO",
            .ok => "OK",
            .warn => "WARN",
            .err => "ERR",
        };
    }

    pub fn fg(self: Severity) [4]f32 {
        return switch (self) {
            .info => widgets.Colors.accent,
            .ok => widgets.Colors.emerald,
            .warn => widgets.Colors.amber,
            .err => widgets.Colors.red,
        };
    }

    pub fn bg(self: Severity) [4]f32 {
        return switch (self) {
            .info => widgets.Colors.accent_dim,
            .ok => widgets.Colors.emerald_bg,
            .warn => widgets.Colors.amber_bg,
            .err => widgets.Colors.red_bg,
        };
    }
};

pub const LogEntry = struct {
    severity: Severity = .info,
    msg_buf: [112]u8 = @splat(0),
    msg_len: u8 = 0,

    pub fn message(self: *const LogEntry) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }
};

/// Zero-allocation ring buffer recording real engine/editor runtime events.
pub const EditorLog = struct {
    pub const capacity = 32;
    items: [capacity]LogEntry = undefined,
    head: usize = 0,
    count: usize = 0,

    pub fn push(self: *EditorLog, severity: Severity, msg: []const u8) void {
        var entry: LogEntry = .{ .severity = severity };
        const n = @min(msg.len, entry.msg_buf.len);
        @memcpy(entry.msg_buf[0..n], msg[0..n]);
        entry.msg_len = @intCast(n);
        self.items[self.head] = entry;
        self.head = (self.head + 1) % capacity;
        if (self.count < capacity) self.count += 1;
    }

    pub fn pushFmt(self: *EditorLog, severity: Severity, comptime fmt: []const u8, args: anytype) void {
        var buf: [112]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.push(severity, s);
    }

    /// Returns the `i`-th oldest visible entry (`0 <= i < count`).
    pub fn get(self: *const EditorLog, i: usize) *const LogEntry {
        const start = if (self.count == capacity) self.head else 0;
        return &self.items[(start + i) % capacity];
    }
};
