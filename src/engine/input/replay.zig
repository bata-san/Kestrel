//! Explicit little-endian frame packets. Raw sampled edges are preserved;
//! no ABI padding, native pointers, or floating-point values are written.
const std = @import("std");
const input = @import("root.zig");

pub const version: u32 = 1;
pub const header_size = 16;
pub const frame_size = 16 + 261 * 3 + 16 + 4 * 17;
pub const Frame = struct {
    index: u64,
    elapsed_ns: u64,
    sample: input.Sample,
};

pub fn header(sim_hz: u32) [header_size]u8 {
    var bytes: [header_size]u8 = undefined;
    @memcpy(bytes[0..8], "KESTINP\x00");
    std.mem.writeInt(u32, bytes[8..12], version, .little);
    std.mem.writeInt(u32, bytes[12..16], sim_hz, .little);
    return bytes;
}

pub fn readHeader(bytes: *const [header_size]u8) !u32 {
    if (!std.mem.eql(u8, bytes[0..8], "KESTINP\x00")) return error.InvalidReplay;
    if (std.mem.readInt(u32, bytes[8..12], .little) != version) return error.UnsupportedReplayVersion;
    const hz = std.mem.readInt(u32, bytes[12..16], .little);
    if (hz == 0) return error.InvalidReplay;
    return hz;
}

const Writer = struct {
    bytes: *[frame_size]u8,
    pos: usize = 0,

    fn put(self: *Writer, comptime T: type, value: T) void {
        std.mem.writeInt(T, self.bytes[self.pos..][0..@sizeOf(T)], value, .little);
        self.pos += @sizeOf(T);
    }
    fn button(self: *Writer, value: input.Button) void {
        self.put(u8, value.down);
        self.put(u8, value.pressed);
        self.put(u8, value.released);
    }
};

const Reader = struct {
    bytes: *const [frame_size]u8,
    pos: usize = 0,

    fn get(self: *Reader, comptime T: type) T {
        const value = std.mem.readInt(T, self.bytes[self.pos..][0..@sizeOf(T)], .little);
        self.pos += @sizeOf(T);
        return value;
    }
    fn button(self: *Reader) !input.Button {
        const value: input.Button = .{ .down = self.get(u8), .pressed = self.get(u8), .released = self.get(u8) };
        if (value.down > 1 or value.pressed > 1 or value.released > 1) return error.InvalidReplay;
        return value;
    }
};

pub fn encode(frame: *const Frame, bytes: *[frame_size]u8) void {
    var w: Writer = .{ .bytes = bytes };
    w.put(u64, frame.index);
    w.put(u64, frame.elapsed_ns);
    for (frame.sample.keys) |button| w.button(button);
    for (frame.sample.mouse_buttons) |button| w.button(button);
    w.put(i32, frame.sample.mouse_dx);
    w.put(i32, frame.sample.mouse_dy);
    w.put(i32, frame.sample.wheel_vertical);
    w.put(i32, frame.sample.wheel_horizontal);
    for (frame.sample.pads) |pad| {
        w.put(u8, pad.connected);
        w.put(u16, pad.buttons);
        w.put(u16, pad.pressed);
        w.put(u16, pad.released);
        w.put(i16, pad.lx);
        w.put(i16, pad.ly);
        w.put(i16, pad.rx);
        w.put(i16, pad.ry);
        w.put(u8, pad.lt);
        w.put(u8, pad.rt);
    }
    std.debug.assert(w.pos == frame_size);
}

pub fn decode(bytes: *const [frame_size]u8, expected_index: u64) !Frame {
    var r: Reader = .{ .bytes = bytes };
    var frame: Frame = .{ .index = r.get(u64), .elapsed_ns = r.get(u64), .sample = .{} };
    if (frame.index != expected_index) return error.InvalidReplay;
    for (&frame.sample.keys) |*button| button.* = try r.button();
    for (&frame.sample.mouse_buttons) |*button| button.* = try r.button();
    frame.sample.mouse_dx = r.get(i32);
    frame.sample.mouse_dy = r.get(i32);
    frame.sample.wheel_vertical = r.get(i32);
    frame.sample.wheel_horizontal = r.get(i32);
    for (&frame.sample.pads) |*pad| {
        pad.* = .{
            .connected = r.get(u8),
            .buttons = r.get(u16),
            .pressed = r.get(u16),
            .released = r.get(u16),
            .lx = r.get(i16),
            .ly = r.get(i16),
            .rx = r.get(i16),
            .ry = r.get(i16),
            .lt = r.get(u8),
            .rt = r.get(u8),
        };
        if (pad.connected > 1 or (pad.connected == 0 and pad.buttons != 0)) return error.InvalidReplay;
    }
    std.debug.assert(r.pos == frame_size);
    return frame;
}

pub fn frameCount(size: u64) !u64 {
    if (size < header_size or (size - header_size) % frame_size != 0) return error.InvalidReplay;
    return (size - header_size) / frame_size;
}
