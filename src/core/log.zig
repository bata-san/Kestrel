const std = @import("std");
const builtin = @import("builtin");
const console = @import("platform").console;

pub const Level = enum { debug, info, warn, err };

pub fn write(comptime level: Level, comptime scope: @EnumLiteral(), fields: anytype) void {
    if (builtin.optimize != .debug and level == .debug) return;
    var buffer: [1024]u8 = undefined;
    const line = format(&buffer, level, scope, fields) catch
        format(&buffer, level, scope, .{ .truncated = true }) catch
        ("level=" ++ @tagName(level) ++ " scope=log truncated=true\n");
    console.write(line);
}

fn format(buffer: []u8, comptime level: Level, comptime scope: @EnumLiteral(), fields: anytype) error{WriteFailed}![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try writer.writeAll("level=" ++ @tagName(level) ++ " scope=");
    try writeText(&writer, @tagName(scope));
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field| {
        try writer.writeByte(' ');
        try writeText(&writer, field);
        try writer.writeByte('=');
        try writeValue(&writer, @field(fields, field));
    }
    try writer.writeByte('\n');
    return writer.buffered();
}

fn writeValue(writer: *std.Io.Writer, value: anytype) error{WriteFailed}!void {
    switch (@typeInfo(@TypeOf(value))) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int, .comptime_int, .float, .comptime_float => try writer.print("{d}", .{value}),
        .@"enum", .enum_literal => try writeText(writer, @tagName(value)),
        .error_set => try writeText(writer, @errorName(value)),
        else => try writeText(writer, value),
    }
}

fn writeText(writer: *std.Io.Writer, value: []const u8) error{WriteFailed}!void {
    for (value) |byte| {
        switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '/' => {},
            else => break,
        }
    } else {
        if (value.len != 0) return writer.writeAll(value);
    }
    try writer.writeByte('"');
    for (value) |byte| {
        switch (byte) {
            '\\' => try writer.writeAll("\\\\"),
            '"' => try writer.writeAll("\\\""),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0...8, 11, 12, 14...31, 127 => try writer.print("\\x{x:0>2}", .{byte}),
            else => try writer.writeByte(byte),
        }
    }
    try writer.writeByte('"');
}

test "format structured fields into one line" {
    const testing = std.testing;
    var buffer: [128]u8 = undefined;
    const line = try format(&buffer, .warn, .sample, .{
        .event = .startup,
        .frames = @as(u32, 10),
        .headless = true,
        .message = "a=b\n\"x\"\x01",
    });
    try testing.expectEqualStrings("level=warn scope=sample event=startup frames=10 headless=true message=\"a=b\\n\\\"x\\\"\\x01\"\n", line);
    try testing.expectError(error.WriteFailed, format(buffer[0..8], .err, .sample, .{}));
}
