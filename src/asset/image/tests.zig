const std = @import("std");
const core = @import("core");
const image = @import("root.zig");

const Arena = core.memory.Arena;
const testing = std.testing;

const rgba_png = @embedFile("../testdata/rgba_3x2.png");
const rgb_png = @embedFile("../testdata/rgb_2x2.png");
const baseline_jpg = @embedFile("../testdata/quad_16x16_baseline.jpg");
const progressive_jpg = @embedFile("../testdata/quad_16x16_progressive.jpg");

fn scratchArena() !Arena {
    return Arena.init(64 << 20);
}

test "PNG decodes to exact RGBA8" {
    var arena = try scratchArena();
    defer arena.deinit() catch unreachable;
    const decoded = try image.decodeRgba8(&arena, rgba_png);
    try testing.expectEqual(@as(u32, 3), decoded.width);
    try testing.expectEqual(@as(u32, 2), decoded.height);
    try testing.expectEqualSlices(u8, &.{
        255, 0,  0,  255, 0,   255, 0,  128, 0, 0, 255, 0,
        10,  20, 30, 40,  200, 100, 50, 255, 1, 2, 3,   4,
    }, decoded.pixels);

    const rgb = try image.decodeRgba8(&arena, rgb_png);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 250, 251, 252, 255 }, rgb.pixels);
}

fn expectQuadrants(decoded: image.Decoded) !void {
    try testing.expectEqual(@as(u32, 16), decoded.width);
    try testing.expectEqual(@as(u32, 16), decoded.height);
    const expected = [4][3]u8{ .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 }, .{ 255, 255, 255 } };
    for (0..16) |y| for (0..16) |x| {
        const px = decoded.pixels[(y * 16 + x) * 4 ..][0..4];
        const want = expected[(y / 8) * 2 + x / 8];
        for (0..3) |c| try testing.expect(@abs(@as(i32, px[c]) - want[c]) <= 4);
        try testing.expectEqual(@as(u8, 255), px[3]);
    };
}

test "baseline and progressive JPEG decode" {
    var arena = try scratchArena();
    defer arena.deinit() catch unreachable;
    try expectQuadrants(try image.decodeRgba8(&arena, baseline_jpg));
    try expectQuadrants(try image.decodeRgba8(&arena, progressive_jpg));
}

test "garbage and truncated inputs return errors" {
    var arena = try scratchArena();
    defer arena.deinit() catch unreachable;
    try testing.expectError(error.UnsupportedImage, image.decodeRgba8(&arena, "not an image at all"));
    try testing.expectError(error.UnsupportedImage, image.decodeRgba8(&arena, ""));
    try testing.expectError(error.UnsupportedImage, image.decodeRgba8(&arena, rgba_png[0 .. rgba_png.len / 2]));
    try testing.expectError(error.UnsupportedImage, image.probe(&arena, baseline_jpg[0..10]));
}

test "mip counts and sizes include non power of two" {
    try testing.expectEqual(@as(u32, 1), image.mipCount(1, 1));
    try testing.expectEqual(@as(u32, 11), image.mipCount(1024, 1024));
    try testing.expectEqual(@as(u32, 3), image.mipCount(5, 3));
    try testing.expectEqual(@as(u32, 10), image.mipCount(1, 600));
    // 5x3 -> 2x1 -> 1x1
    try testing.expectEqual(@as(u64, (15 + 2 + 1) * 4), image.mipChainBytes(5, 3));

    var arena = try scratchArena();
    defer arena.deinit() catch unreachable;
    var pixels: [5 * 3 * 4]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @intCast((i * 3) % 256);
    var out: [(15 + 2 + 1) * 4]u8 = undefined;
    var levels: [3]image.MipLevel = undefined;
    const used = arena.stats().used;
    try image.buildMipChain(&arena, &pixels, 5, 3, .linear, &out, &levels);
    try testing.expectEqual(used, arena.stats().used);
    try testing.expectEqualSlices(u8, &pixels, out[0..pixels.len]);
    try testing.expectEqual(image.MipLevel{ .offset = 60, .size = 8, .width = 2, .height = 1 }, levels[1]);
    try testing.expectEqual(image.MipLevel{ .offset = 68, .size = 4, .width = 1, .height = 1 }, levels[2]);
}

test "odd-size box filter preserves the mean" {
    var arena = try scratchArena();
    defer arena.deinit() catch unreachable;
    // 3x1 linear image: the single 1x1 mip must be the exact average.
    const pixels = [_]u8{ 0, 30, 90, 255, 30, 60, 150, 255, 90, 120, 255, 255 };
    var out: [16]u8 = undefined;
    var levels: [2]image.MipLevel = undefined;
    try image.buildMipChain(&arena, &pixels, 3, 1, .linear, &out, &levels);
    try testing.expectEqualSlices(u8, &.{ 40, 70, 165, 255 }, out[12..16]);
}

test "sRGB mips average in linear space" {
    var arena = try scratchArena();
    defer arena.deinit() catch unreachable;
    // Black and white checker: the linear mean is 0.5, which is sRGB code 188,
    // not the naive 128 of averaging the encoded values.
    var pixels: [4 * 4 * 4]u8 = undefined;
    for (0..4) |y| for (0..4) |x| {
        const v: u8 = if ((x + y) % 2 == 0) 255 else 0;
        pixels[(y * 4 + x) * 4 ..][0..4].* = .{ v, v, v, v };
    };
    var out: [(16 + 4 + 1) * 4]u8 = undefined;
    var levels: [3]image.MipLevel = undefined;
    try image.buildMipChain(&arena, &pixels, 4, 4, .srgb_color, &out, &levels);
    const last = out[@intCast(levels[2].offset)..][0..4];
    try testing.expectEqual(@as(u8, 188), last[0]);
    try testing.expectEqual(@as(u8, 188), last[2]);
    // Alpha is linear: plain average.
    try testing.expectEqual(@as(u8, 128), last[3]);
    // The decoded linear value of every texel of mip 1 is 0.5.
    for (0..4) |i| {
        const texel = out[@intCast(levels[1].offset + i * 4)..][0..4];
        try testing.expectApproxEqAbs(@as(f32, 0.5), image.srgb_to_linear[texel[0]], 0.005);
    }
    var linear_out = out;
    try image.buildMipChain(&arena, &pixels, 4, 4, .linear, &linear_out, &levels);
    try testing.expectEqual(@as(u8, 128), linear_out[@intCast(levels[2].offset)]);
}

test "normal map mips stay unit length" {
    var arena = try scratchArena();
    defer arena.deinit() catch unreachable;
    // Two normals tilted +-45 degrees around Y: the average points straight up (0, 0, 1).
    const a = [_]u8{ 218, 128, 218, 255 }; // ~(0.707, 0, 0.707)
    const b = [_]u8{ 37, 128, 218, 255 }; // ~(-0.707, 0, 0.707)
    const pixels = a ++ b;
    var out: [12]u8 = undefined;
    var levels: [2]image.MipLevel = undefined;
    try image.buildMipChain(&arena, &pixels, 2, 1, .normal, &out, &levels);
    const n = out[8..12];
    try testing.expect(@abs(@as(i32, n[0]) - 128) <= 1);
    try testing.expect(@abs(@as(i32, n[1]) - 128) <= 1);
    // Renormalized: z = 1 -> 255 (a plain average would give ~218).
    try testing.expectEqual(@as(u8, 255), n[2]);
}

test "linear to sRGB encoding round trips every code" {
    for (0..256) |i| {
        try testing.expectEqual(@as(u8, @intCast(i)), image.linearToSrgb8(image.srgb_to_linear[i]));
    }
    try testing.expectEqual(@as(u8, 0), image.linearToSrgb8(-1));
    try testing.expectEqual(@as(u8, 255), image.linearToSrgb8(2));
}
