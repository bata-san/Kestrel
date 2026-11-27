//! Optional XInput 1.4 backend. No imports from the engine layer.
const std = @import("std");
const Library = @import("library.zig").Library;
const RawGamepad = extern struct { buttons: u16, lt: u8, rt: u8, lx: i16, ly: i16, rx: i16, ry: i16 };
const RawState = extern struct { packet: u32, gamepad: RawGamepad };
const Vibration = extern struct { left: u16, right: u16 };
const GetState = *const fn (u32, *RawState) callconv(.winapi) u32;
const SetState = *const fn (u32, *const Vibration) callconv(.winapi) u32;

pub const State = extern struct {
    connected: u8 = 0,
    buttons: u16 = 0,
    pressed: u16 = 0,
    released: u16 = 0,
    lx: i16 = 0,
    ly: i16 = 0,
    rx: i16 = 0,
    ry: i16 = 0,
    lt: u8 = 0,
    rt: u8 = 0,
};

pub const Gamepads = struct {
    library: ?Library = null,
    get: ?GetState = null,
    set: ?SetState = null,
    states: [4]State = @splat(.{}),
    retry_at: [4]u64 = @splat(0),

    pub fn init() Gamepads {
        const lib = Library.openSystem("xinput1_4.dll") catch return .{};
        const get = lib.symbol("XInputGetState") orelse {
            lib.close();
            return .{};
        };
        return .{
            .library = lib,
            .get = @ptrCast(get),
            .set = if (lib.symbol("XInputSetState")) |p| @ptrCast(p) else null,
        };
    }

    pub fn deinit(self: *Gamepads) void {
        for (0..4) |i| if (self.states[i].connected != 0) {
            _ = self.vibrate(@intCast(i), 0, 0);
        };
        if (self.library) |lib| lib.close();
        self.* = .{};
    }

    pub fn poll(self: *Gamepads, frame: u64) void {
        const get = self.get orelse return;
        for (&self.states, &self.retry_at, 0..) |*state, *retry, i| {
            state.pressed = 0;
            state.released = 0;
            if (state.connected == 0 and frame < retry.*) continue;
            var raw: RawState = undefined;
            if (get(@intCast(i), &raw) != 0) {
                const released = state.buttons;
                state.* = .{ .released = released };
                retry.* = frame +| 60;
                continue;
            }
            const pad = raw.gamepad;
            state.* = .{
                .connected = 1,
                .buttons = pad.buttons,
                .pressed = pad.buttons & ~state.buttons,
                .released = state.buttons & ~pad.buttons,
                .lx = pad.lx,
                .ly = pad.ly,
                .rx = pad.rx,
                .ry = pad.ry,
                .lt = pad.lt,
                .rt = pad.rt,
            };
        }
    }

    pub fn vibrate(self: *const Gamepads, index: u32, left: f32, right: f32) bool {
        if (index >= 4 or self.states[index].connected == 0 or !std.math.isFinite(left) or !std.math.isFinite(right)) return false;
        const set = self.set orelse return false;
        const vibration: Vibration = .{
            .left = @intFromFloat(std.math.clamp(left, 0, 1) * 65535),
            .right = @intFromFloat(std.math.clamp(right, 0, 1) * 65535),
        };
        return set(index, &vibration) == 0;
    }
};
