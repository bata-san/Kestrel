//! Win32 sample acquisition and replay file I/O stay outside the portable map.
const platform = @import("platform");
const input = @import("engine").input;
const File = platform.file.File;
const replay = input.replay;

pub const Runtime = struct {
    pads: platform.gamepad.Gamepads = .{},
    recording: ?File = null,
    playback: ?File = null,
    frame_count: ?u64 = null,
    frame: u64 = 0,

    pub fn init(record: ?[]const u8, play: ?[]const u8, sim_hz: u32, interactive: bool) !Runtime {
        var self: Runtime = .{};
        errdefer self.deinit();
        if (record) |path| {
            self.recording = try File.create(path);
            const header = replay.header(sim_hz);
            try self.recording.?.writeAll(&header);
        }
        if (play) |path| {
            self.playback = try File.openRead(path);
            self.frame_count = try replay.frameCount(try self.playback.?.size());
            var header: [replay.header_size]u8 = undefined;
            try self.playback.?.readAll(&header);
            if (try replay.readHeader(&header) != sim_hz) return error.ReplaySimulationRateMismatch;
        } else if (interactive) self.pads = .init();
        return self;
    }

    pub fn deinit(self: *Runtime) void {
        if (self.recording) |file| file.close();
        if (self.playback) |file| file.close();
        self.pads.deinit();
    }

    pub fn next(self: *Runtime, raw: platform.input.InputState, elapsed_ns: u64) !?replay.Frame {
        if (self.playback) |file| {
            if (self.frame == self.frame_count.?) return null;
            var bytes: [replay.frame_size]u8 = undefined;
            try file.readAll(&bytes);
            const packet = try replay.decode(&bytes, self.frame);
            self.frame += 1;
            return packet;
        }
        self.pads.poll(self.frame);
        var packet: replay.Frame = .{ .index = self.frame, .elapsed_ns = elapsed_ns, .sample = .{} };
        for (raw.keys, &packet.sample.keys) |src, *dst| dst.* = .{ .down = src.down, .pressed = src.pressed, .released = src.released };
        for (raw.mouse_buttons, &packet.sample.mouse_buttons) |src, *dst| dst.* = .{ .down = src.down, .pressed = src.pressed, .released = src.released };
        packet.sample.mouse_dx = raw.mouse_dx;
        packet.sample.mouse_dy = raw.mouse_dy;
        packet.sample.wheel_vertical = raw.wheel_vertical;
        packet.sample.wheel_horizontal = raw.wheel_horizontal;
        for (self.pads.states, &packet.sample.pads) |src, *dst| dst.* = .{
            .connected = src.connected,
            .buttons = src.buttons,
            .pressed = src.pressed,
            .released = src.released,
            .lx = src.lx,
            .ly = src.ly,
            .rx = src.rx,
            .ry = src.ry,
            .lt = src.lt,
            .rt = src.rt,
        };
        if (self.recording) |file| {
            var bytes: [replay.frame_size]u8 = undefined;
            replay.encode(&packet, &bytes);
            try file.writeAll(&bytes);
        }
        self.frame += 1;
        return packet;
    }
};
