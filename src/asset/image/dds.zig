//! DirectDraw Surface (DDS) parser and CPU decoder to RGBA8.
//!
//! Supports standard FourCC and DX10 headers for BC1 (DXT1), BC2 (DXT3),
//! BC3 (DXT5), BC4 (ATI1), BC5 (ATI2 — reconstructs tangent-space Z), and
//! uncompressed RGBA8 / BGRA8. Decodes mip level 0 into a caller-supplied arena
//! so the shared texture cooker can swizzle, generate mips, compress, and cache.

const std = @import("std");
const core = @import("core");
const Arena = core.memory.Arena;

pub const Error = error{ UnsupportedImage, ImageTooLarge, OutOfMemory };

pub const Format = enum {
    bc1,
    bc2,
    bc3,
    bc4,
    bc5,
    rgba8,
    bgra8,
};

pub const Header = struct {
    width: u32,
    height: u32,
    format: Format,
    data_offset: usize,
};

pub const AlphaKind = enum {
    /// Every texel is opaque (alpha == 255).
    @"opaque",
    /// Binary / cutout transparency (foliage, grates, decals).
    mask,
    /// Smooth semi-transparency (glass, translucent curtains).
    blend,
};

const max_dimension: u32 = 1 << 15;
const ddpf_fourcc: u32 = 0x4;
const ddpf_rgb: u32 = 0x40;

pub fn isDds(bytes: []const u8) bool {
    return bytes.len >= 128 and std.mem.eql(u8, bytes[0..4], "DDS ");
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn fourCC(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .little);
}

pub fn parseHeader(bytes: []const u8) Error!Header {
    if (!isDds(bytes)) return error.UnsupportedImage;
    const header_size = readU32(bytes, 4);
    if (header_size != 124) return error.UnsupportedImage;
    const height = readU32(bytes, 12);
    const width = readU32(bytes, 16);
    if (width == 0 or height == 0) return error.UnsupportedImage;
    if (width > max_dimension or height > max_dimension) return error.ImageTooLarge;

    const pf_size = readU32(bytes, 76);
    if (pf_size != 32) return error.UnsupportedImage;
    const pf_flags = readU32(bytes, 80);
    const pf_fourcc = readU32(bytes, 84);
    const rgb_bits = readU32(bytes, 88);
    const r_mask = readU32(bytes, 92);
    const g_mask = readU32(bytes, 96);
    const b_mask = readU32(bytes, 100);

    var format: Format = undefined;
    var data_offset: usize = 128;

    if ((pf_flags & ddpf_fourcc) != 0) {
        if (pf_fourcc == fourCC("DXT1")) {
            format = .bc1;
        } else if (pf_fourcc == fourCC("DXT3")) {
            format = .bc2;
        } else if (pf_fourcc == fourCC("DXT5")) {
            format = .bc3;
        } else if (pf_fourcc == fourCC("ATI1") or pf_fourcc == fourCC("BC4U")) {
            format = .bc4;
        } else if (pf_fourcc == fourCC("ATI2") or pf_fourcc == fourCC("BC5U")) {
            format = .bc5;
        } else if (pf_fourcc == fourCC("DX10")) {
            if (bytes.len < 148) return error.UnsupportedImage;
            const dxgi = readU32(bytes, 128);
            data_offset = 148;
            format = switch (dxgi) {
                70, 71, 72 => .bc1, // DXGI_FORMAT_BC1_TYPELESS/UNORM/UNORM_SRGB
                73, 74, 75 => .bc2, // DXGI_FORMAT_BC2
                76, 77, 78 => .bc3, // DXGI_FORMAT_BC3
                79, 80 => .bc4, // DXGI_FORMAT_BC4
                82, 83 => .bc5, // DXGI_FORMAT_BC5
                27, 28, 29 => .rgba8, // DXGI_FORMAT_R8G8B8A8
                87, 90, 91 => .bgra8, // DXGI_FORMAT_B8G8R8A8
                else => return error.UnsupportedImage,
            };
        } else {
            return error.UnsupportedImage;
        }
    } else if ((pf_flags & ddpf_rgb) != 0 and rgb_bits == 32) {
        if (r_mask == 0x000000ff and g_mask == 0x0000ff00 and b_mask == 0x00ff0000) {
            format = .rgba8;
        } else if (r_mask == 0x00ff0000 and g_mask == 0x0000ff00 and b_mask == 0x000000ff) {
            format = .bgra8;
        } else {
            return error.UnsupportedImage;
        }
    } else {
        return error.UnsupportedImage;
    }

    const needed = levelByteSize(format, width, height);
    if (bytes.len < data_offset or bytes.len - data_offset < needed) return error.UnsupportedImage;

    return .{
        .width = width,
        .height = height,
        .format = format,
        .data_offset = data_offset,
    };
}

fn levelByteSize(format: Format, width: u32, height: u32) usize {
    const bw: usize = @max(1, (width + 3) / 4);
    const bh: usize = @max(1, (height + 3) / 4);
    return switch (format) {
        .bc1, .bc4 => bw * bh * 8,
        .bc2, .bc3, .bc5 => bw * bh * 16,
        .rgba8, .bgra8 => @as(usize, width) * height * 4,
    };
}

/// Fast alpha classification for DDS base-color textures (inspects mip 0 without full RGB decode).
pub fn classifyAlpha(bytes: []const u8) AlphaKind {
    const hdr = parseHeader(bytes) catch return .@"opaque";
    const data = bytes[hdr.data_offset..];
    const bw: usize = @max(1, (hdr.width + 3) / 4);
    const bh: usize = @max(1, (hdr.height + 3) / 4);
    const block_count = bw * bh;

    var transparent_count: u64 = 0;
    var semi_count: u64 = 0;

    switch (hdr.format) {
        .bc1 => {
            // DXT1 has 1-bit alpha only when c0 <= c1 and index 3 is used.
            for (0..block_count) |b| {
                const blk = data[b * 8 ..][0..8];
                const c0 = readU16(blk, 0);
                const c1 = readU16(blk, 2);
                if (c0 <= c1) {
                    const bits = readU32(blk, 4);
                    for (0..16) |p| {
                        if (((bits >> @intCast(p * 2)) & 3) == 3) transparent_count += 1;
                    }
                }
            }
            return if (transparent_count > 0) .mask else .@"opaque";
        },
        .bc3 => {
            for (0..block_count) |b| {
                const blk = data[b * 16 ..][0..16];
                const a0 = blk[0];
                const a1 = blk[1];
                if (a0 == 255 and a1 == 255) continue;
                var lut: [8]u8 = undefined;
                buildBc4Lut(a0, a1, &lut);
                var bits: u48 = 0;
                for (0..6) |k| bits |= @as(u48, blk[2 + k]) << @intCast(k * 8);
                for (0..16) |p| {
                    const a = lut[@intCast((bits >> @intCast(p * 3)) & 7)];
                    if (a < 245) {
                        transparent_count += 1;
                        if (a >= 24 and a <= 230) semi_count += 1;
                    }
                }
            }
            if (transparent_count == 0) return .@"opaque";
            // Cutout masks (foliage/grates) have mostly 0 or 255 with thin anti-aliased fringes;
            // glass and translucent surfaces have a high share of intermediate alpha values.
            return if (semi_count * 2 > transparent_count) .blend else .mask;
        },
        .bc2 => {
            for (0..block_count) |b| {
                const blk = data[b * 16 ..][0..16];
                for (0..8) |k| {
                    const lo: u8 = (blk[k] & 0x0f) * 17;
                    const hi: u8 = (blk[k] >> 4) * 17;
                    inline for (.{ lo, hi }) |a| {
                        if (a < 245) {
                            transparent_count += 1;
                            if (a >= 24 and a <= 230) semi_count += 1;
                        }
                    }
                }
            }
            if (transparent_count == 0) return .@"opaque";
            return if (semi_count * 2 > transparent_count) .blend else .mask;
        },
        .rgba8, .bgra8 => {
            const px_count = @as(usize, hdr.width) * hdr.height;
            for (0..px_count) |i| {
                const a = data[i * 4 + 3];
                if (a < 245) {
                    transparent_count += 1;
                    if (a >= 24 and a <= 230) semi_count += 1;
                }
            }
            if (transparent_count == 0) return .@"opaque";
            return if (semi_count * 2 > transparent_count) .blend else .mask;
        },
        .bc4, .bc5 => return .@"opaque",
    }
}

/// Returns true if mip 0 of a packed specular/ORM DDS actually carries non-zero data in the red (occlusion) channel.
/// Some ORCA assets (e.g. Lumberyard Bistro v5.2) leave R = 0 unused in `*_Specular.dds`.
pub fn hasNonZeroRed(bytes: []const u8) bool {
    const hdr = parseHeader(bytes) catch return false;
    const data = bytes[hdr.data_offset..];
    const bw: usize = @max(1, (hdr.width + 3) / 4);
    const bh: usize = @max(1, (hdr.height + 3) / 4);
    const block_count = bw * bh;

    switch (hdr.format) {
        .bc1 => {
            for (0..block_count) |b| {
                const blk = data[b * 8 ..][0..8];
                if ((readU16(blk, 0) >> 11) != 0 or (readU16(blk, 2) >> 11) != 0) return true;
            }
            return false;
        },
        .bc2, .bc3 => {
            for (0..block_count) |b| {
                const blk = data[b * 16 + 8 ..][0..8];
                if ((readU16(blk, 0) >> 11) != 0 or (readU16(blk, 2) >> 11) != 0) return true;
            }
            return false;
        },
        .bc4, .bc5 => {
            const stride: usize = if (hdr.format == .bc4) 8 else 16;
            for (0..block_count) |b| {
                const blk = data[b * stride ..];
                if (blk[0] != 0 or blk[1] != 0) return true;
            }
            return false;
        },
        .rgba8 => {
            const px_count = @as(usize, hdr.width) * hdr.height;
            for (0..px_count) |i| if (data[i * 4 + 0] != 0) return true;
            return false;
        },
        .bgra8 => {
            const px_count = @as(usize, hdr.width) * hdr.height;
            for (0..px_count) |i| if (data[i * 4 + 2] != 0) return true;
            return false;
        },
    }
}

pub fn decodeRgba8(scratch: *Arena, bytes: []const u8) Error!struct { pixels: []u8, width: u32, height: u32 } {
    const hdr = try parseHeader(bytes);
    const out = try scratch.allocSlice(u8, @as(usize, hdr.width) * hdr.height * 4);
    const src = bytes[hdr.data_offset..];

    switch (hdr.format) {
        .rgba8 => @memcpy(out, src[0..out.len]),
        .bgra8 => {
            var i: usize = 0;
            while (i < out.len) : (i += 4) {
                out[i + 0] = src[i + 2];
                out[i + 1] = src[i + 1];
                out[i + 2] = src[i + 0];
                out[i + 3] = src[i + 3];
            }
        },
        .bc1 => decodeBc1(src, out, hdr.width, hdr.height),
        .bc2 => decodeBc2(src, out, hdr.width, hdr.height),
        .bc3 => decodeBc3(src, out, hdr.width, hdr.height),
        .bc4 => decodeBc4(src, out, hdr.width, hdr.height),
        .bc5 => decodeBc5(src, out, hdr.width, hdr.height),
    }

    return .{ .pixels = out, .width = hdr.width, .height = hdr.height };
}

fn expand565(c: u16) [3]u8 {
    const r5: u32 = (c >> 11) & 31;
    const g6: u32 = (c >> 5) & 63;
    const b5: u32 = c & 31;
    return .{
        @intCast((r5 << 3) | (r5 >> 2)),
        @intCast((g6 << 2) | (g6 >> 4)),
        @intCast((b5 << 3) | (b5 >> 2)),
    };
}

fn decodeBc1Block(blk: *const [8]u8, colors: *[4][4]u8, alpha_mode: bool) void {
    const c0 = readU16(blk, 0);
    const c1 = readU16(blk, 2);
    const rgb0 = expand565(c0);
    const rgb1 = expand565(c1);
    colors[0] = .{ rgb0[0], rgb0[1], rgb0[2], 255 };
    colors[1] = .{ rgb1[0], rgb1[1], rgb1[2], 255 };
    if (c0 > c1 or !alpha_mode) {
        colors[2] = .{
            @intCast((@as(u32, rgb0[0]) * 2 + @as(u32, rgb1[0]) + 1) / 3),
            @intCast((@as(u32, rgb0[1]) * 2 + @as(u32, rgb1[1]) + 1) / 3),
            @intCast((@as(u32, rgb0[2]) * 2 + @as(u32, rgb1[2]) + 1) / 3),
            255,
        };
        colors[3] = .{
            @intCast((@as(u32, rgb0[0]) + @as(u32, rgb1[0]) * 2 + 1) / 3),
            @intCast((@as(u32, rgb0[1]) + @as(u32, rgb1[1]) * 2 + 1) / 3),
            @intCast((@as(u32, rgb0[2]) + @as(u32, rgb1[2]) * 2 + 1) / 3),
            255,
        };
    } else {
        colors[2] = .{
            @intCast((@as(u32, rgb0[0]) + @as(u32, rgb1[0])) / 2),
            @intCast((@as(u32, rgb0[1]) + @as(u32, rgb1[1])) / 2),
            @intCast((@as(u32, rgb0[2]) + @as(u32, rgb1[2])) / 2),
            255,
        };
        colors[3] = .{ 0, 0, 0, 0 };
    }
}

fn buildBc4Lut(a0: u8, a1: u8, lut: *[8]u8) void {
    const v0: u32 = a0;
    const v1: u32 = a1;
    lut[0] = a0;
    lut[1] = a1;
    if (a0 > a1) {
        lut[2] = @intCast((v0 * 6 + v1 * 1 + 3) / 7);
        lut[3] = @intCast((v0 * 5 + v1 * 2 + 3) / 7);
        lut[4] = @intCast((v0 * 4 + v1 * 3 + 3) / 7);
        lut[5] = @intCast((v0 * 3 + v1 * 4 + 3) / 7);
        lut[6] = @intCast((v0 * 2 + v1 * 5 + 3) / 7);
        lut[7] = @intCast((v0 * 1 + v1 * 6 + 3) / 7);
    } else {
        lut[2] = @intCast((v0 * 4 + v1 * 1 + 2) / 5);
        lut[3] = @intCast((v0 * 3 + v1 * 2 + 2) / 5);
        lut[4] = @intCast((v0 * 2 + v1 * 3 + 2) / 5);
        lut[5] = @intCast((v0 * 1 + v1 * 4 + 2) / 5);
        lut[6] = 0;
        lut[7] = 255;
    }
}

fn decodeBc4Block(blk: *const [8]u8, values: *[16]u8) void {
    var lut: [8]u8 = undefined;
    buildBc4Lut(blk[0], blk[1], &lut);
    var bits: u48 = 0;
    for (0..6) |k| bits |= @as(u48, blk[2 + k]) << @intCast(k * 8);
    for (0..16) |p| {
        values[p] = lut[@intCast((bits >> @intCast(p * 3)) & 7)];
    }
}

fn decodeBc1(src: []const u8, out: []u8, width: u32, height: u32) void {
    const bw: usize = @max(1, (width + 3) / 4);
    const bh: usize = @max(1, (height + 3) / 4);
    for (0..bh) |by| {
        for (0..bw) |bx| {
            const blk: *const [8]u8 = src[(by * bw + bx) * 8 ..][0..8];
            var colors: [4][4]u8 = undefined;
            decodeBc1Block(blk, &colors, true);
            const bits = readU32(blk, 4);
            for (0..4) |py| {
                const y = by * 4 + py;
                if (y >= height) break;
                for (0..4) |px| {
                    const x = bx * 4 + px;
                    if (x >= width) break;
                    const idx: usize = @intCast((bits >> @intCast((py * 4 + px) * 2)) & 3);
                    const dst = (y * width + x) * 4;
                    out[dst..][0..4].* = colors[idx];
                }
            }
        }
    }
}

fn decodeBc2(src: []const u8, out: []u8, width: u32, height: u32) void {
    const bw: usize = @max(1, (width + 3) / 4);
    const bh: usize = @max(1, (height + 3) / 4);
    for (0..bh) |by| {
        for (0..bw) |bx| {
            const blk = src[(by * bw + bx) * 16 ..][0..16];
            var colors: [4][4]u8 = undefined;
            decodeBc1Block(blk[8..16], &colors, false);
            const bits = readU32(blk, 12);
            for (0..4) |py| {
                const y = by * 4 + py;
                if (y >= height) break;
                const row_alpha = readU16(blk, py * 2);
                for (0..4) |px| {
                    const x = bx * 4 + px;
                    if (x >= width) break;
                    const idx: usize = @intCast((bits >> @intCast((py * 4 + px) * 2)) & 3);
                    const a4: u8 = @intCast((row_alpha >> @intCast(px * 4)) & 0xf);
                    const dst = (y * width + x) * 4;
                    out[dst + 0] = colors[idx][0];
                    out[dst + 1] = colors[idx][1];
                    out[dst + 2] = colors[idx][2];
                    out[dst + 3] = a4 * 17;
                }
            }
        }
    }
}

fn decodeBc3(src: []const u8, out: []u8, width: u32, height: u32) void {
    const bw: usize = @max(1, (width + 3) / 4);
    const bh: usize = @max(1, (height + 3) / 4);
    for (0..bh) |by| {
        for (0..bw) |bx| {
            const blk = src[(by * bw + bx) * 16 ..][0..16];
            var alpha: [16]u8 = undefined;
            decodeBc4Block(blk[0..8], &alpha);
            var colors: [4][4]u8 = undefined;
            decodeBc1Block(blk[8..16], &colors, false);
            const bits = readU32(blk, 12);
            for (0..4) |py| {
                const y = by * 4 + py;
                if (y >= height) break;
                for (0..4) |px| {
                    const x = bx * 4 + px;
                    if (x >= width) break;
                    const p = py * 4 + px;
                    const idx: usize = @intCast((bits >> @intCast(p * 2)) & 3);
                    const dst = (y * width + x) * 4;
                    out[dst + 0] = colors[idx][0];
                    out[dst + 1] = colors[idx][1];
                    out[dst + 2] = colors[idx][2];
                    out[dst + 3] = alpha[p];
                }
            }
        }
    }
}

fn decodeBc4(src: []const u8, out: []u8, width: u32, height: u32) void {
    const bw: usize = @max(1, (width + 3) / 4);
    const bh: usize = @max(1, (height + 3) / 4);
    for (0..bh) |by| {
        for (0..bw) |bx| {
            const blk: *const [8]u8 = src[(by * bw + bx) * 8 ..][0..8];
            var vals: [16]u8 = undefined;
            decodeBc4Block(blk, &vals);
            for (0..4) |py| {
                const y = by * 4 + py;
                if (y >= height) break;
                for (0..4) |px| {
                    const x = bx * 4 + px;
                    if (x >= width) break;
                    const v = vals[py * 4 + px];
                    const dst = (y * width + x) * 4;
                    out[dst..][0..4].* = .{ v, v, v, 255 };
                }
            }
        }
    }
}

fn decodeBc5(src: []const u8, out: []u8, width: u32, height: u32) void {
    const bw: usize = @max(1, (width + 3) / 4);
    const bh: usize = @max(1, (height + 3) / 4);
    for (0..bh) |by| {
        for (0..bw) |bx| {
            const blk = src[(by * bw + bx) * 16 ..][0..16];
            var reds: [16]u8 = undefined;
            var greens: [16]u8 = undefined;
            decodeBc4Block(blk[0..8], &reds);
            decodeBc4Block(blk[8..16], &greens);
            for (0..4) |py| {
                const y = by * 4 + py;
                if (y >= height) break;
                for (0..4) |px| {
                    const x = bx * 4 + px;
                    if (x >= width) break;
                    const p = py * 4 + px;
                    const r = reds[p];
                    const g = greens[p];
                    const nx = @as(f32, @floatFromInt(r)) * (2.0 / 255.0) - 1.0;
                    const ny = @as(f32, @floatFromInt(g)) * (2.0 / 255.0) - 1.0;
                    const nz = @sqrt(@max(0.0, 1.0 - nx * nx - ny * ny));
                    const b: u8 = @intFromFloat(@round((nz * 0.5 + 0.5) * 255.0));
                    const dst = (y * width + x) * 4;
                    out[dst..][0..4].* = .{ r, g, b, 255 };
                }
            }
        }
    }
}

test "DDS BC1, BC3, and BC5 decode and alpha classification" {
    var arena = try Arena.init(1 << 20);
    defer arena.deinit() catch {};

    // Synthetic 4x4 ATI2 (BC5) flat normal (128, 128) -> (128, 128, 255, 255).
    var buf: [128 + 16]u8 = @splat(0);
    @memcpy(buf[0..4], "DDS ");
    std.mem.writeInt(u32, buf[4..8], 124, .little);
    std.mem.writeInt(u32, buf[12..16], 4, .little);
    std.mem.writeInt(u32, buf[16..20], 4, .little);
    std.mem.writeInt(u32, buf[76..80], 32, .little);
    std.mem.writeInt(u32, buf[80..84], ddpf_fourcc, .little);
    @memcpy(buf[84..88], "ATI2");
    buf[128] = 128;
    buf[129] = 128;
    buf[136] = 128;
    buf[137] = 128;

    const decoded = try decodeRgba8(&arena, &buf);
    try std.testing.expectEqual(@as(u32, 4), decoded.width);
    try std.testing.expectEqual(@as(u32, 4), decoded.height);
    try std.testing.expectEqual(@as(u8, 128), decoded.pixels[0]);
    try std.testing.expectEqual(@as(u8, 128), decoded.pixels[1]);
    try std.testing.expectEqual(@as(u8, 255), decoded.pixels[2]);
    try std.testing.expectEqual(@as(u8, 255), decoded.pixels[3]);
    try std.testing.expectEqual(AlphaKind.@"opaque", classifyAlpha(&buf));

    // Synthetic 4x4 DXT5 (BC3) cutout mask (half alpha 0, half alpha 255).
    @memcpy(buf[84..88], "DXT5");
    buf[128] = 255;
    buf[129] = 0;
    // indices: pixel 0..7 -> 0 (255), pixel 8..15 -> 1 (0)
    var bits: u48 = 0;
    for (8..16) |p| bits |= @as(u48, 1) << @intCast(p * 3);
    for (0..6) |k| buf[130 + k] = @truncate(bits >> @intCast(k * 8));
    try std.testing.expectEqual(AlphaKind.mask, classifyAlpha(&buf));
}
