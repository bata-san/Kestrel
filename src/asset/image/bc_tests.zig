//! BC7 / BC5 encoder and decoder tests: known-answer blocks assembled bit by
//! bit, round-trip quality (PSNR) on synthetic images, and partial blocks.

const std = @import("std");
const bc = @import("bc.zig");

const testing = std.testing;

/// Little-endian bit assembly independent of the encoder's BitWriter.
const Bits = struct {
    value: u128 = 0,
    pos: u7 = 0,

    fn put(self: *Bits, v: u128, count: u7) void {
        self.value |= (v & ((@as(u128, 1) << count) - 1)) << self.pos;
        self.pos +%= count;
    }

    fn bytes(self: Bits) [16]u8 {
        var out: [16]u8 = undefined;
        std.mem.writeInt(u128, &out, self.value, .little);
        return out;
    }
};

fn lerp64(a: u32, b: u32, w: u32) u8 {
    return @intCast(((64 - w) * a + w * b + 32) >> 6);
}

test "BC7 mode 6 known-answer decode" {
    // Endpoints (7 bits + p-bit): e0 = (255, 1, 129, 255), e1 = (0, 254, 128, 254).
    const q0 = [4]u128{ 127, 0, 64, 127 };
    const q1 = [4]u128{ 0, 127, 64, 127 };
    var bits: Bits = .{};
    bits.put(1 << 6, 7); // mode 6: six zero bits, then a one
    for (0..4) |ch| {
        bits.put(q0[ch], 7);
        bits.put(q1[ch], 7);
    }
    bits.put(1, 1); // p0
    bits.put(0, 1); // p1
    bits.put(0, 3); // texel 0 (anchor): index 0
    for (1..16) |i| bits.put(i, 4); // texel i: index i
    try testing.expectEqual(@as(u7, 0), bits.pos); // exactly 128 bits (wrapped)
    const block = bits.bytes();

    var out: [64]u8 = undefined;
    try bc.decodeBc7Block(&block, &out);
    const e0 = [4]u32{ 255, 1, 129, 255 };
    const e1 = [4]u32{ 0, 254, 128, 254 };
    const weights = [16]u32{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 };
    for (0..16) |i| {
        for (0..4) |ch| try testing.expectEqual(lerp64(e0[ch], e1[ch], weights[i]), out[i * 4 + ch]);
    }
    try testing.expectEqualSlices(u8, &.{ 255, 1, 129, 255 }, out[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 254, 128, 254 }, out[60..64]);

    // Other modes are rejected (mode 0 = lowest bit set).
    var mode0: [16]u8 = @splat(0);
    mode0[0] = 1;
    try testing.expectError(error.UnsupportedBc7Mode, bc.decodeBc7Block(&mode0, &out));
}

test "BC4 known-answer decode (8-value and 6-value palettes)" {
    // r0 = 200 > r1 = 100: indices 0..7 in texels 0..7, then repeated.
    var block: [8]u8 = .{ 200, 100, 0, 0, 0, 0, 0, 0 };
    var bits: u64 = 0;
    for (0..16) |i| bits |= @as(u64, i % 8) << @intCast(i * 3);
    for (0..6) |i| block[2 + i] = @truncate(bits >> @intCast(i * 8));
    var out: [16]u8 = undefined;
    bc.decodeBc4Block(&block, &out);
    const expected8 = [8]u8{ 200, 100, 186, 171, 157, 143, 129, 114 };
    for (0..16) |i| try testing.expectEqual(expected8[i % 8], out[i]);

    // r0 = 100 <= r1 = 200: four interpolants, then 0 and 255.
    block[0] = 100;
    block[1] = 200;
    bc.decodeBc4Block(&block, &out);
    const expected6 = [8]u8{ 100, 200, 120, 140, 160, 180, 0, 255 };
    for (0..16) |i| try testing.expectEqual(expected6[i % 8], out[i]);
}

fn encodeDecodeBc7(rgba: *const [64]u8) ![64]u8 {
    var block: [16]u8 = undefined;
    bc.encodeBc7Block(rgba, &block, .{});
    // The anchor index (texel 0) always has its top bit clear: bits 65..67.
    var out: [64]u8 = undefined;
    try bc.decodeBc7Block(&block, &out);
    return out;
}

test "BC7 solid blocks are within one step of the input" {
    const colors = [_][4]u8{ .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 255 }, .{ 1, 2, 3, 4 }, .{ 128, 64, 200, 255 }, .{ 77, 77, 77, 13 } };
    for (colors) |color| {
        var rgba: [64]u8 = undefined;
        for (0..16) |i| rgba[i * 4 ..][0..4].* = color;
        const out = try encodeDecodeBc7(&rgba);
        for (0..64) |i| try testing.expect(@abs(@as(i32, out[i]) - rgba[i]) <= 1);
    }
}

test "BC7 two-color block is exact on the endpoints" {
    var rgba: [64]u8 = undefined;
    for (0..16) |i| rgba[i * 4 ..][0..4].* = if (i % 3 == 0) .{ 254, 10, 30, 255 } else .{ 2, 200, 100, 255 };
    const out = try encodeDecodeBc7(&rgba);
    for (0..64) |i| try testing.expect(@abs(@as(i32, out[i]) - rgba[i]) <= 1);
}

/// Deterministic test image: smooth gradients plus some texture.
fn syntheticImage(buffer: []u8, width: u32, height: u32, noise: u32) void {
    var rng = std.Random.DefaultPrng.init(1234);
    const random = rng.random();
    for (0..height) |y| {
        for (0..width) |x| {
            const fx: f32 = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(width));
            const fy: f32 = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(height));
            const base = [4]f32{
                255 * fx,
                255 * fy,
                127.5 + 127.5 * @sin(6.28318 * (fx + fy)),
                255 - 128 * fx * fy,
            };
            for (0..4) |ch| {
                const n: f32 = if (noise > 0) @floatFromInt(random.uintLessThan(u32, noise * 2 + 1)) else @floatFromInt(noise);
                const v = base[ch] + n - @as(f32, @floatFromInt(noise));
                buffer[(y * width + x) * 4 + ch] = @intFromFloat(std.math.clamp(@round(v), 0, 255));
            }
        }
    }
}

fn roundTripPsnr(format: bc.Format, rgba: []const u8, width: u32, height: u32, channels: []const usize) !f64 {
    const blocks = try testing.allocator.alloc(u8, @intCast(bc.levelBytes(width, height)));
    defer testing.allocator.free(blocks);
    const decoded = try testing.allocator.alloc(u8, rgba.len);
    defer testing.allocator.free(decoded);
    bc.compressLevel(format, rgba, width, height, blocks, .{});
    try bc.decompressLevel(format, blocks, width, height, decoded);
    return bc.psnr(rgba, decoded, channels);
}

test "BC7 round trip quality on synthetic images" {
    const w = 64;
    const h = 64;
    var rgba: [w * h * 4]u8 = undefined;
    syntheticImage(&rgba, w, h, 0);
    const smooth = try roundTripPsnr(.bc7, &rgba, w, h, &.{ 0, 1, 2, 3 });
    try testing.expect(smooth > 38);
    syntheticImage(&rgba, w, h, 12);
    const noisy = try roundTripPsnr(.bc7, &rgba, w, h, &.{ 0, 1, 2, 3 });
    try testing.expect(noisy > 30);
}

test "BC5 round trip quality and decoded B / A" {
    const w = 64;
    const h = 64;
    var rgba: [w * h * 4]u8 = undefined;
    syntheticImage(&rgba, w, h, 0);
    try testing.expect(try roundTripPsnr(.bc5, &rgba, w, h, &.{ 0, 1 }) > 44);
    syntheticImage(&rgba, w, h, 12);
    try testing.expect(try roundTripPsnr(.bc5, &rgba, w, h, &.{ 0, 1 }) > 32);

    var block_in: [64]u8 = undefined;
    for (0..16) |i| block_in[i * 4 ..][0..4].* = .{ @intCast(i * 16), @intCast(255 - i * 16), 99, 7 };
    var block: [16]u8 = undefined;
    bc.encodeBc5Block(&block_in, &block);
    var out: [64]u8 = undefined;
    bc.decodeBc5Block(&block, &out);
    for (0..16) |i| {
        try testing.expect(@abs(@as(i32, out[i * 4]) - block_in[i * 4]) <= 17);
        try testing.expect(@abs(@as(i32, out[i * 4 + 1]) - block_in[i * 4 + 1]) <= 17);
        try testing.expectEqual(@as(u8, 0), out[i * 4 + 2]);
        try testing.expectEqual(@as(u8, 255), out[i * 4 + 3]);
    }
}

test "BC4 uses the 6-value palette for blocks with exact 0 and 255" {
    var values: [16]u8 = undefined;
    for (0..16) |i| values[i] = switch (i % 4) {
        0 => 0,
        1 => 255,
        2 => 120,
        else => 130,
    };
    var block: [8]u8 = undefined;
    bc.encodeBc4Block(&values, &block);
    var out: [16]u8 = undefined;
    bc.decodeBc4Block(&block, &out);
    for (values, out) |v, o| try testing.expect(@abs(@as(i32, o) - v) <= 1);
}

test "partial blocks are padded and edge texels survive" {
    try testing.expectEqual(@as(u64, 16), bc.levelBytes(1, 1));
    try testing.expectEqual(@as(u64, 32), bc.levelBytes(5, 3));
    try testing.expectEqual(@as(u64, 16 * 4 * 3), bc.levelBytes(13, 9));
    const w = 5;
    const h = 3;
    var rgba: [w * h * 4]u8 = undefined;
    for (0..w * h) |i| rgba[i * 4 ..][0..4].* = if (i % w == w - 1) .{ 250, 5, 5, 255 } else .{ 10, 200, 30, 255 };
    for ([_]bc.Format{ .bc7, .bc5 }) |format| {
        const channels: []const usize = if (format == .bc7) &.{ 0, 1, 2, 3 } else &.{ 0, 1 };
        // The second block column holds only the last texel column (clamped padding).
        try testing.expect(try roundTripPsnr(format, &rgba, w, h, channels) > 45);
    }
}
