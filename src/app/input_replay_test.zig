//! Generate a synthetic input stream using the same encoder as the runtime.
//! Compare complete screenshot files, not stored driver-dependent goldens.
const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const input = @import("input");
const replay = input.replay;
const File = platform.file.File;

pub fn main(init: std.process.Init.Minimal) u8 {
    run(init.args) catch |err| {
        var message: [256]u8 = undefined;
        platform.console.write(std.fmt.bufPrint(&message, "input-replay-test: {s}\n", .{@errorName(err)}) catch unreachable);
        return 1;
    };
    return 0;
}

fn run(args: std.process.Args) !void {
    var arena = try core.memory.Arena.init(4 * 1024 * 1024);
    defer arena.deinit() catch unreachable;
    var iter = try std.process.Args.Iterator.initAllocator(args, arena.allocator());
    defer iter.deinit();
    _ = iter.skip();
    const mode = iter.next() orelse return error.MissingMode;
    const a = iter.next() orelse return error.MissingPath;
    if (std.mem.eql(u8, mode, "fixture")) {
        if (iter.next() != null) return error.UnexpectedArgument;
        try writeFixture(a);
    } else if (std.mem.eql(u8, mode, "compare")) {
        const b = iter.next() orelse return error.MissingPath;
        const c = iter.next() orelse return error.MissingPath;
        if (iter.next() != null) return error.UnexpectedArgument;
        if (!try equalFiles(a, b)) return error.ReplayScreenshotMismatch;
        if (try equalFiles(a, c)) return error.ReplayCameraDidNotMove;
        platform.console.write("Replay screenshots identical; moved camera differs from stationary camera.\n");
    } else return error.UnknownMode;
}

fn writeFixture(path: []const u8) !void {
    const file = try File.create(path);
    defer file.close();
    const header = replay.header(120);
    try file.writeAll(&header);
    for (0..60) |i| {
        var frame: replay.Frame = .{ .index = i, .elapsed_ns = 16_666_667, .sample = .{} };
        frame.sample.keys['W'] = .{
            .down = @intFromBool(i < 40),
            .pressed = @intFromBool(i == 0),
            .released = @intFromBool(i == 40),
        };
        frame.sample.mouse_buttons[1] = .{ .down = 1, .pressed = @intFromBool(i == 0) };
        frame.sample.mouse_dx = 2;
        var bytes: [replay.frame_size]u8 = undefined;
        replay.encode(&frame, &bytes);
        try file.writeAll(&bytes);
    }
}

fn equalFiles(a: []const u8, b: []const u8) !bool {
    const first = try File.openRead(a);
    defer first.close();
    const second = try File.openRead(b);
    defer second.close();
    var remaining = try first.size();
    if (remaining == 0) return error.EmptyScreenshot;
    if (remaining != try second.size()) return false;
    var x: [8192]u8 = undefined;
    var y: [8192]u8 = undefined;
    while (remaining != 0) {
        const n: usize = @intCast(@min(remaining, x.len));
        try first.readAll(x[0..n]);
        try second.readAll(y[0..n]);
        if (!std.mem.eql(u8, x[0..n], y[0..n])) return false;
        remaining -= n;
    }
    return true;
}
