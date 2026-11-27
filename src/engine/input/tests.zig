const std = @import("std");
const input = @import("root.zig");

test "radial deadzone, saturation and direction" {
    const dz: input.Deadzone = .{};
    try std.testing.expectEqual(input.Axis2{}, dz.apply(1000, 1000));
    const axis = dz.apply(32767, 32767);
    try std.testing.expectApproxEqAbs(@as(f32, 1), @sqrt(axis.x * axis.x + axis.y * axis.y), 0.0001);
    try std.testing.expectApproxEqAbs(axis.x, axis.y, 0.0001);
}

test "axes, modifiers, multi-binding and fixed step edges" {
    var map: input.Map = .{};
    try map.add(.{ .source = .{ .kind = .key, .code = 'A' }, .target = .axis_x, .index = 0, .scale = -1 });
    try map.add(.{ .source = .{ .kind = .key, .code = 'D' }, .target = .axis_x, .index = 0 });
    try map.add(.{ .source = .{ .kind = .key, .code = 'W' }, .target = .axis_y, .index = 0 });
    try map.add(.{ .source = .{ .kind = .key, .code = 'X' }, .target = .action, .index = 0, .modifiers = input.shift });
    try map.add(.{ .source = .{ .kind = .pad_button, .code = 12 }, .target = .action, .index = 0 });
    var sample: input.Sample = .{};
    sample.keys['A'].down = 1;
    sample.keys['W'].down = 1;
    sample.keys['X'] = .{ .down = 1, .pressed = 1 };
    map.beginFrame(&sample);
    try std.testing.expectApproxEqAbs(@as(f32, -0.7071067), map.axes[0].x, 0.0001);
    try std.testing.expectEqual(@as(u8, 0), map.actions[0].down);
    sample.keys[0xa0].down = 1;
    sample.keys['X'] = .{ .pressed = 1, .released = 1 };
    map.beginFrame(&sample);
    sample.keys['X'] = .{};
    map.beginFrame(&sample);
    var fixed: @TypeOf(map.actions) = undefined;
    map.consumeFixed(&fixed);
    try std.testing.expectEqual(input.Action{ .pressed = 1, .released = 1 }, fixed[0]);
    map.consumeFixed(&fixed);
    try std.testing.expectEqual(input.Action{}, fixed[0]);
    sample.keys['X'] = .{ .down = 1, .pressed = 1 };
    sample.pads[0] = .{ .connected = 1, .buttons = 0x1000, .pressed = 0x1000 };
    map.beginFrame(&sample);
    sample.keys['X'] = .{ .released = 1 };
    sample.pads[0].pressed = 0;
    map.beginFrame(&sample);
    try std.testing.expectEqual(input.Action{ .down = 1 }, map.actions[0]);
}

test "bindings round trip, conflict, and atomic malformed load" {
    var map: input.Map = .{};
    try map.add(.{ .source = .{ .kind = .key, .code = 'A' }, .target = .axis_x, .index = 0, .scale = -0.75 });
    try map.add(.{ .source = .{ .kind = .key, .code = 'B' }, .target = .action, .index = 0 });
    try std.testing.expectError(error.DuplicateBinding, map.rebind(1, .{ .kind = .key, .code = 'A' }, 0));
    try map.rebind(1, .{ .kind = .key, .code = 'C' }, input.ctrl);
    var bytes: [4096]u8 = undefined;
    const text = try map.saveBindings(&bytes);
    var restored: input.Map = .{};
    try restored.loadBindings(text);
    var other: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(text, try restored.saveBindings(&other));
    try std.testing.expectError(error.InvalidBindingFile, restored.loadBindings("wrong"));
    try std.testing.expectEqualStrings(text, try restored.saveBindings(&other));
}

test "recorded raw packets reproduce action states and reject malformed data" {
    const replay = input.replay;
    const head = replay.header(120);
    try std.testing.expectEqual(@as(u32, 120), try replay.readHeader(&head));
    var bad = head;
    bad[8] = 2;
    try std.testing.expectError(error.UnsupportedReplayVersion, replay.readHeader(&bad));
    try std.testing.expectError(error.InvalidReplay, replay.frameCount(replay.header_size + 1));
    var live: input.Map = .{};
    try live.add(.{ .source = .{ .kind = .key, .code = 'W' }, .target = .action, .index = 0 });
    try live.add(.{ .source = .{ .kind = .mouse_delta, .code = 0 }, .target = .axis_x, .index = 0 });
    live.axis_clamp[0] = false;
    var playback = live;
    for (0..128) |i| {
        var frame: replay.Frame = .{ .index = i, .elapsed_ns = 16_666_667, .sample = .{} };
        frame.sample.keys['W'] = .{ .down = @intFromBool(i % 4 < 2), .pressed = @intFromBool(i % 4 == 0), .released = @intFromBool(i % 4 == 2) };
        frame.sample.mouse_dx = @intCast(i);
        var bytes: [replay.frame_size]u8 = undefined;
        replay.encode(&frame, &bytes);
        const decoded = try replay.decode(&bytes, i);
        live.beginFrame(&frame.sample);
        playback.beginFrame(&decoded.sample);
        try std.testing.expectEqual(live.actions[0], playback.actions[0]);
        try std.testing.expectEqual(live.axes[0], playback.axes[0]);
        try std.testing.expectError(error.InvalidReplay, replay.decode(&bytes, i + 1));
        bytes[16] = 3;
        try std.testing.expectError(error.InvalidReplay, replay.decode(&bytes, i));
    }
}
