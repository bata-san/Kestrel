//! PNG / JPEG decoding to RGBA8 (stb_image) and CPU mip chain generation.
//!
//! Decoding allocates through `c_alloc` from a caller-supplied scratch arena.
//! The caller owns the arena and frees by resetting it to a mark.

const std = @import("std");
const core = @import("core");
const c_alloc = @import("../c_alloc.zig");

/// BC7 / BC5 block compression.
pub const bc = @import("bc.zig");
/// DirectDraw Surface (DDS) BC1/BC2/BC3/BC4/BC5/RGBA8 decoder.
pub const dds = @import("dds.zig");
/// KTX2 container (texture cache files).
pub const ktx2 = @import("ktx2.zig");

const Arena = core.memory.Arena;

/// How texel values are interpreted when filtering mips.
pub const Kind = enum(u32) {
    /// RGB stored in sRGB, alpha linear (baseColor, emissive).
    srgb_color,
    /// All channels linear (metallicRoughness, occlusion).
    linear,
    /// Tangent-space normal map: RGB = n * 0.5 + 0.5, renormalized per mip.
    normal,
};

/// One mip level inside an image's RGBA8 data. Rows are tightly packed (width * 4 bytes).
pub const MipLevel = extern struct {
    offset: u64,
    size: u64,
    width: u32,
    height: u32,
};

pub const Info = struct { width: u32, height: u32 };

pub const Decoded = struct {
    /// RGBA8, tightly packed rows, top row first. Lives in the scratch arena.
    pixels: []u8,
    width: u32,
    height: u32,
};

pub const Error = error{ UnsupportedImage, ImageTooLarge, OutOfMemory };

extern fn stbi_load_from_memory(buffer: [*]const u8, len: c_int, x: *c_int, y: *c_int, channels_in_file: *c_int, desired_channels: c_int) ?[*]u8;
extern fn stbi_info_from_memory(buffer: [*]const u8, len: c_int, x: *c_int, y: *c_int, comp: *c_int) c_int;
extern fn stbi_failure_reason() ?[*:0]const u8;

/// Largest accepted side. Keeps every size computation far from overflow.
pub const max_dimension: u32 = 1 << 15;

/// Reason for the last decode failure on this thread (from stb_image).
pub fn failureReason() []const u8 {
    const reason = stbi_failure_reason() orelse return "unknown";
    return std.mem.span(reason);
}

/// Read the dimensions from a PNG or JPEG header without decoding.
/// stb_image allocates a small parser state from `scratch`; release it with a mark.
pub fn probe(scratch: *Arena, bytes: []const u8) Error!Info {
    if (dds.isDds(bytes)) {
        const hdr = try dds.parseHeader(bytes);
        return .{ .width = hdr.width, .height = hdr.height };
    }
    const scope = c_alloc.begin(scratch);
    defer scope.end();
    if (bytes.len == 0 or bytes.len > std.math.maxInt(c_int)) return error.UnsupportedImage;
    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    if (stbi_info_from_memory(bytes.ptr, @intCast(bytes.len), &w, &h, &comp) == 0) return error.UnsupportedImage;
    if (w <= 0 or h <= 0) return error.UnsupportedImage;
    if (w > max_dimension or h > max_dimension) return error.ImageTooLarge;
    return .{ .width = @intCast(w), .height = @intCast(h) };
}

/// Decode a PNG, JPEG, TGA, or DDS to RGBA8 in `scratch`.
pub fn decodeRgba8(scratch: *Arena, bytes: []const u8) Error!Decoded {
    if (dds.isDds(bytes)) {
        const d = try dds.decodeRgba8(scratch, bytes);
        return .{ .pixels = d.pixels, .width = d.width, .height = d.height };
    }
    _ = try probe(scratch, bytes);
    const scope = c_alloc.begin(scratch);
    defer scope.end();
    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    const ptr = stbi_load_from_memory(bytes.ptr, @intCast(bytes.len), &w, &h, &comp, 4) orelse {
        const reason = failureReason();
        if (std.mem.eql(u8, reason, "outofmem")) return error.OutOfMemory;
        return error.UnsupportedImage;
    };
    if (w <= 0 or h <= 0 or w > max_dimension or h > max_dimension) return error.UnsupportedImage;
    const width: u32 = @intCast(w);
    const height: u32 = @intCast(h);
    return .{ .pixels = ptr[0 .. @as(usize, width) * height * 4], .width = width, .height = height };
}

pub fn mipCount(width: u32, height: u32) u32 {
    var largest = @max(width, height);
    var count: u32 = 1;
    while (largest > 1) : (largest >>= 1) count += 1;
    return count;
}

/// Total RGBA8 bytes of the full mip chain.
pub fn mipChainBytes(width: u32, height: u32) u64 {
    var w: u64 = width;
    var h: u64 = height;
    var total: u64 = 0;
    while (true) {
        total += w * h * 4;
        if (w == 1 and h == 1) break;
        w = @max(1, w / 2);
        h = @max(1, h / 2);
    }
    return total;
}

/// Write the full mip chain of `rgba` into `out` (size `mipChainBytes`) and describe
/// it in `levels` (length `mipCount`). Offsets are relative to `out`.
/// Level 0 is copied unchanged; each further level is a box filter of the previous
/// level (2 taps per axis, 3 area-weighted taps for odd sizes) computed in linear
/// space at f32 precision. Temporary buffers come from `scratch` and are released.
pub fn buildMipChain(
    scratch: *Arena,
    rgba: []const u8,
    width: u32,
    height: u32,
    kind: Kind,
    out: []u8,
    levels: []MipLevel,
) error{OutOfMemory}!void {
    std.debug.assert(out.len == mipChainBytes(width, height));
    std.debug.assert(levels.len == mipCount(width, height));
    return buildMipLevels(scratch, rgba, width, height, kind, 0, out, levels);
}

/// Size of mip level `level` of a `width` x `height` image.
pub fn levelSize(width: u32, height: u32, level: u32) Info {
    var w = width;
    var h = height;
    for (0..level) |_| {
        w = @max(1, w / 2);
        h = @max(1, h / 2);
    }
    return .{ .width = w, .height = h };
}

/// Mip levels to drop so that the largest side is at most `max_size` (0 = no limit).
pub fn levelsToDrop(width: u32, height: u32, max_size: u32) u32 {
    if (max_size == 0) return 0;
    var w = width;
    var h = height;
    var drop: u32 = 0;
    while (@max(w, h) > max_size) : (drop += 1) {
        w = @max(1, w / 2);
        h = @max(1, h / 2);
    }
    return drop;
}

/// RGBA8 bytes of `count` consecutive mip levels starting at `first`.
pub fn mipLevelsBytes(width: u32, height: u32, first: u32, count: u32) u64 {
    var total: u64 = 0;
    for (first..first + count) |level| {
        const s = levelSize(width, height, @intCast(level));
        total += @as(u64, s.width) * s.height * 4;
    }
    return total;
}

/// Like `buildMipChain`, but writes only levels `first .. first + levels.len` of the
/// chain of `rgba` (`out` is `mipLevelsBytes` long). Dropping the top levels is
/// how textures are limited to a maximum size: the reduction uses the mip filter.
/// Level 0 is copied unchanged when written.
pub fn buildMipLevels(
    scratch: *Arena,
    rgba: []const u8,
    width: u32,
    height: u32,
    kind: Kind,
    first: u32,
    out: []u8,
    levels: []MipLevel,
) error{OutOfMemory}!void {
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    std.debug.assert(first + levels.len <= mipCount(width, height));
    std.debug.assert(out.len == mipLevelsBytes(width, height, first, @intCast(levels.len)));
    const mark = scratch.mark();
    defer scratch.resetTo(mark);

    var offset: u64 = 0;
    var written: usize = 0;
    if (first == 0) {
        @memcpy(out[0..rgba.len], rgba);
        levels[0] = .{ .offset = 0, .size = rgba.len, .width = width, .height = height };
        offset = rgba.len;
        written = 1;
    }
    if (written == levels.len) return;

    var current = try scratch.allocSlice(f32, rgba.len);
    for (rgba, current) |byte, *value| value.* = @as(f32, @floatFromInt(byte)) * (1.0 / 255.0);
    var i: usize = 0;
    while (i < current.len) : (i += 4) decodeTexel(current[i..][0..4], kind);

    var w = width;
    var h = height;
    var level_index: u32 = 0;
    while (written < levels.len) {
        const nw = @max(1, w / 2);
        const nh = @max(1, h / 2);
        const next_mark = scratch.mark();
        const next = try scratch.allocSlice(f32, @as(usize, nw) * nh * 4);
        downsample(current, w, h, next, nw, nh, kind);
        level_index += 1;
        if (level_index >= first) {
            const size = @as(u64, nw) * nh * 4;
            encodeLevel(next, out[@intCast(offset)..][0..@intCast(size)], kind);
            levels[written] = .{ .offset = offset, .size = size, .width = nw, .height = nh };
            offset += size;
            written += 1;
        }
        // Keep only the current level: move `next` down over `current` when it was the tail.
        if (level_index < first) {
            const dst = current[0..next.len];
            @memmove(dst, next);
            scratch.resetTo(next_mark);
            current = dst;
        } else {
            current = next;
        }
        w = nw;
        h = nh;
    }
}

/// Convert an RGBA texel from [0, 1] storage values to the filtering space.
fn decodeTexel(t: *[4]f32, kind: Kind) void {
    switch (kind) {
        .srgb_color => for (t[0..3]) |*c| {
            c.* = srgb_to_linear[@intFromFloat(@round(c.* * 255.0))];
        },
        .linear => {},
        .normal => {
            for (t[0..3]) |*c| c.* = c.* * 2.0 - 1.0;
            normalize3(t);
        },
    }
}

fn normalize3(t: *[4]f32) void {
    const len_sq = t[0] * t[0] + t[1] * t[1] + t[2] * t[2];
    if (len_sq > 1e-12) {
        const inv = 1.0 / @sqrt(len_sq);
        t[0] *= inv;
        t[1] *= inv;
        t[2] *= inv;
    } else {
        t[0] = 0;
        t[1] = 0;
        t[2] = 1;
    }
}

const Taps = struct { first: u32, count: u32, weights: [3]f32 };

/// Source taps for destination index `i` along an axis of source length `n`.
/// Odd sizes use the exact area coverage of a destination texel (3 taps).
fn axisTaps(n: u32, i: u32) Taps {
    if (n == 1) return .{ .first = 0, .count = 1, .weights = .{ 1, 0, 0 } };
    if (n % 2 == 0) return .{ .first = 2 * i, .count = 2, .weights = .{ 0.5, 0.5, 0 } };
    const m: f32 = @floatFromInt(n / 2);
    const fi: f32 = @floatFromInt(i);
    const inv_n = 1.0 / @as(f32, @floatFromInt(n));
    return .{ .first = 2 * i, .count = 3, .weights = .{ (m - fi) * inv_n, m * inv_n, (fi + 1) * inv_n } };
}

fn downsample(src: []const f32, sw: u32, sh: u32, dst: []f32, dw: u32, dh: u32, kind: Kind) void {
    for (0..dh) |y| {
        const ty = axisTaps(sh, @intCast(y));
        for (0..dw) |x| {
            const tx = axisTaps(sw, @intCast(x));
            var sum: @Vector(4, f32) = @splat(0);
            for (0..ty.count) |j| {
                const row = @as(usize, ty.first + @as(u32, @intCast(j))) * sw;
                for (0..tx.count) |k| {
                    const index = (row + tx.first + k) * 4;
                    const texel: @Vector(4, f32) = src[index..][0..4].*;
                    sum += texel * @as(@Vector(4, f32), @splat(ty.weights[j] * tx.weights[k]));
                }
            }
            const out = dst[(y * dw + x) * 4 ..][0..4];
            out.* = sum;
            if (kind == .normal) normalize3(out);
        }
    }
}

fn encodeLevel(src: []const f32, out: []u8, kind: Kind) void {
    var i: usize = 0;
    while (i < src.len) : (i += 4) {
        const t = src[i..][0..4];
        switch (kind) {
            .srgb_color => for (0..3) |c| {
                out[i + c] = linearToSrgb8(t[c]);
            },
            .linear => for (0..3) |c| {
                out[i + c] = unorm8(t[c]);
            },
            .normal => for (0..3) |c| {
                out[i + c] = unorm8(t[c] * 0.5 + 0.5);
            },
        }
        out[i + 3] = unorm8(t[3]);
    }
}

fn unorm8(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}

pub fn srgbToLinear(c: f32) f32 {
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

/// Linear value to the nearest 8-bit sRGB code (exact: compares against the
/// decoded midpoints between neighboring codes).
pub fn linearToSrgb8(v: f32) u8 {
    var lo: u32 = 0;
    var hi: u32 = 255;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (v > srgb_midpoints[mid]) lo = mid + 1 else hi = mid;
    }
    return @intCast(lo);
}

/// 8-bit sRGB code -> linear.
pub const srgb_to_linear: [256]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*entry, i| entry.* = srgbToLinear(@as(f32, @floatFromInt(i)) / 255.0);
    break :blk table;
};

/// Linear value halfway (in sRGB code space) between code i and i + 1.
const srgb_midpoints: [255]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [255]f32 = undefined;
    for (&table, 0..) |*entry, i| entry.* = srgbToLinear((@as(f32, @floatFromInt(i)) + 0.5) / 255.0);
    break :blk table;
};

test {
    _ = @import("tests.zig");
    _ = @import("bc_tests.zig");
    _ = dds;
    _ = ktx2;
}
