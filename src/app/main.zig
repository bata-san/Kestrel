const std = @import("std");
const platform = @import("platform");
const log = @import("core").log;

const Options = struct {
    headless: bool = false,
    frames: ?u64 = null,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    const opts = parseOptions(init.args) catch |err| {
        log.write(.err, .app, .{ .event = .invalid_arguments, .reason = err, .usage = "kestrel [--headless] [--frames N]" });
        return 1;
    };
    run(opts) catch |err| {
        log.write(.err, .app, .{ .event = .startup_failed, .reason = err });
        return 1;
    };
    return 0;
}

fn parseOptions(args: std.process.Args) !Options {
    var iter = try std.process.Args.Iterator.initAllocator(args, std.heap.page_allocator);
    defer iter.deinit();
    _ = iter.skip();

    var opts: Options = .{};
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--headless")) {
            opts.headless = true;
        } else if (std.mem.eql(u8, arg, "--frames")) {
            const value = iter.next() orelse return error.MissingFrameCount;
            opts.frames = try std.fmt.parseUnsigned(u64, value, 10);
        } else {
            return error.UnknownArgument;
        }
    }
    return opts;
}

fn run(opts: Options) !void {
    const window: ?platform.window.Window = if (opts.headless) null else try platform.window.Window.create(.{
        .title = std.unicode.utf8ToUtf16LeStringLiteral("Kestrel"),
        .client_size = .{ .width = 1280, .height = 720 },
    });
    defer if (window) |win| win.destroy();

    if (window != null) platform.time.initSleep();
    defer if (window != null) platform.time.deinitSleep();

    log.write(.info, .app, .{ .event = .startup, .headless = opts.headless });
    const frame_limit: ?u64 = opts.frames orelse if (opts.headless) @as(?u64, 10) else null;
    var frames: u64 = 0;
    while (frames != frame_limit) {
        if (window) |win| {
            win.pumpEvents();
            if (win.shouldClose() or win.inputState().keys[platform.input.escape_key].pressed != 0) break;
        }

        frames +|= 1;
        if (window != null and frames != frame_limit) platform.time.sleepPrecise(4_000_000);
    }
    log.write(.info, .app, .{ .event = .shutdown, .frames = frames });
}
