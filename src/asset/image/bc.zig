//! Block compression: BC7 (mode 6 only) and BC5 (two BC4 channels) encoders,
//! plus decoders used by tests and quality measurements.
//!
//! BC7 mode 6 is one subset with 7-bit RGBA endpoints, a p-bit per endpoint and
//! 4-bit indices. The encoder fits a line through the block (principal axis),
//! tries all four p-bit combinations, assigns indices by projection and refines
//! the endpoints by least squares. Every image is processed one 4x4 block at a
//! time with no allocation (hot path, C-like).

const std = @import("std");

pub const block_bytes = 16;

/// BC7 4-bit interpolation weights (out of 64).
const weights4 = [16]u32{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 };

const V4 = @Vector(4, f32);

/// Encoder effort. `refine_passes` least-squares iterations per p-bit combination.
pub const Bc7Options = struct {
    refine_passes: u32 = 2,
};

// ---------------------------------------------------------------- bit writer

const BitWriter = struct {
    lo: u64 = 0,
    hi: u64 = 0,
    pos: u32 = 0,

    fn put(self: *BitWriter, value: u32, bits: u32) void {
        const v: u64 = value & ((@as(u64, 1) << @intCast(bits)) - 1);
        if (self.pos < 64) {
            self.lo |= v << @intCast(self.pos);
            if (self.pos + bits > 64) self.hi |= v >> @intCast(64 - self.pos);
        } else {
            self.hi |= v << @intCast(self.pos - 64);
        }
        self.pos += bits;
    }

    fn write(self: BitWriter, out: *[16]u8) void {
        std.mem.writeInt(u64, out[0..8], self.lo, .little);
        std.mem.writeInt(u64, out[8..16], self.hi, .little);
    }
};

const BitReader = struct {
    bits: u128,
    pos: u7 = 0,

    fn init(block: *const [16]u8) BitReader {
        return .{ .bits = std.mem.readInt(u128, block, .little) };
    }

    fn get(self: *BitReader, count: u7) u32 {
        const v: u32 = @truncate((self.bits >> self.pos) & ((@as(u128, 1) << count) - 1));
        self.pos +%= count;
        return v;
    }
};

// ---------------------------------------------------------------- BC7 mode 6

const Endpoints = struct {
    /// 7-bit quantized endpoint components (RGBA) and p-bits.
    q: [2][4]u32,
    p: [2]u32,

    fn color(self: Endpoints, e: usize) [4]u32 {
        var c: [4]u32 = undefined;
        for (0..4) |ch| c[ch] = (self.q[e][ch] << 1) | self.p[e];
        return c;
    }
};

fn interpolate(e0: [4]u32, e1: [4]u32, index: u32) [4]u32 {
    const w = weights4[index];
    var c: [4]u32 = undefined;
    for (0..4) |ch| c[ch] = ((64 - w) * e0[ch] + w * e1[ch] + 32) >> 6;
    return c;
}

fn palette(ep: Endpoints) [16]V4 {
    const e0 = ep.color(0);
    const e1 = ep.color(1);
    var pal: [16]V4 = undefined;
    for (0..16) |i| {
        const c = interpolate(e0, e1, @intCast(i));
        pal[i] = .{ @floatFromInt(c[0]), @floatFromInt(c[1]), @floatFromInt(c[2]), @floatFromInt(c[3]) };
    }
    return pal;
}

fn dot(a: V4, b: V4) f32 {
    return @reduce(.Add, a * b);
}

/// Pick the best index for every texel; returns the total squared error.
fn assignIndices(pixels: *const [16]V4, ep: Endpoints, indices: *[16]u32) f32 {
    const pal = palette(ep);
    const axis = pal[15] - pal[0];
    const len_sq = dot(axis, axis);
    var total: f32 = 0;
    for (pixels, 0..) |px, i| {
        // Project onto the endpoint line, then check the neighbors of the nearest weight.
        var guess: i32 = 0;
        if (len_sq > 0) {
            const t = std.math.clamp(dot(px - pal[0], axis) / len_sq, 0.0, 1.0);
            guess = @intFromFloat(@round(t * 15.0));
        }
        const lo: usize = @intCast(@max(guess - 1, 0));
        const hi: usize = @intCast(@min(guess + 1, 15));
        var best_err: f32 = std.math.floatMax(f32);
        var best: u32 = 0;
        for (lo..hi + 1) |k| {
            const d = px - pal[k];
            const err = dot(d, d);
            if (err < best_err) {
                best_err = err;
                best = @intCast(k);
            }
        }
        indices[i] = best;
        total += best_err;
    }
    return total;
}

/// Quantize float endpoints with fixed p-bits.
fn quantize(e0: V4, e1: V4, p0: u32, p1: u32) Endpoints {
    var ep: Endpoints = .{ .q = undefined, .p = .{ p0, p1 } };
    const ends = [2]V4{ e0, e1 };
    for (0..2) |e| {
        const p: f32 = @floatFromInt(ep.p[e]);
        inline for (0..4) |ch| {
            const v = std.math.clamp(@round((ends[e][ch] - p) * 0.5), 0.0, 127.0);
            ep.q[e][ch] = @intFromFloat(v);
        }
    }
    return ep;
}

/// Least-squares endpoints for fixed indices. Returns null when all indices are equal.
fn leastSquares(pixels: *const [16]V4, indices: *const [16]u32) ?[2]V4 {
    var aa: f32 = 0;
    var ab: f32 = 0;
    var bb: f32 = 0;
    var ax: V4 = @splat(0);
    var bx: V4 = @splat(0);
    for (pixels, indices) |px, index| {
        const b = @as(f32, @floatFromInt(weights4[index])) / 64.0;
        const a = 1.0 - b;
        aa += a * a;
        ab += a * b;
        bb += b * b;
        ax += px * @as(V4, @splat(a));
        bx += px * @as(V4, @splat(b));
    }
    const det = aa * bb - ab * ab;
    if (@abs(det) < 1e-8) return null;
    const inv = 1.0 / det;
    const e0 = (ax * @as(V4, @splat(bb)) - bx * @as(V4, @splat(ab))) * @as(V4, @splat(inv));
    const e1 = (bx * @as(V4, @splat(aa)) - ax * @as(V4, @splat(ab))) * @as(V4, @splat(inv));
    const lo: V4 = @splat(0);
    const hi: V4 = @splat(255);
    return .{ @min(@max(e0, lo), hi), @min(@max(e1, lo), hi) };
}

/// Encode one 4x4 block (RGBA8, row-major, 64 bytes) to BC7 mode 6.
pub fn encodeBc7Block(rgba: *const [64]u8, out: *[16]u8, options: Bc7Options) void {
    var pixels: [16]V4 = undefined;
    var mean: V4 = @splat(0);
    for (0..16) |i| {
        pixels[i] = .{
            @floatFromInt(rgba[i * 4]),     @floatFromInt(rgba[i * 4 + 1]),
            @floatFromInt(rgba[i * 4 + 2]), @floatFromInt(rgba[i * 4 + 3]),
        };
        mean += pixels[i];
    }
    mean *= @as(V4, @splat(1.0 / 16.0));

    // Principal axis of the covariance by power iteration.
    var cov: [4]V4 = .{ @splat(0), @splat(0), @splat(0), @splat(0) };
    for (pixels) |px| {
        const d = px - mean;
        inline for (0..4) |r| cov[r] += d * @as(V4, @splat(d[r]));
    }
    var axis: V4 = .{ 1, 1, 1, 1 };
    // Start from the channel with the largest variance so a single-channel block converges at once.
    var best_var: f32 = 0;
    inline for (0..4) |ch| {
        if (cov[ch][ch] > best_var) {
            best_var = cov[ch][ch];
            axis = @splat(0);
            axis[ch] = 1;
        }
    }
    for (0..8) |_| {
        var next: V4 = @splat(0);
        inline for (0..4) |r| next[r] = dot(cov[r], axis);
        const len = @sqrt(dot(next, next));
        if (len < 1e-6) break;
        axis = next / @as(V4, @splat(len));
    }
    var tmin: f32 = 0;
    var tmax: f32 = 0;
    for (pixels) |px| {
        const t = dot(px - mean, axis);
        tmin = @min(tmin, t);
        tmax = @max(tmax, t);
    }
    const lo: V4 = @splat(0);
    const hi: V4 = @splat(255);
    const start0 = @min(@max(mean + axis * @as(V4, @splat(tmin)), lo), hi);
    const start1 = @min(@max(mean + axis * @as(V4, @splat(tmax)), lo), hi);

    var best_err: f32 = std.math.floatMax(f32);
    var best_ep: Endpoints = undefined;
    var best_indices: [16]u32 = undefined;
    for (0..4) |pbits| {
        const p0: u32 = @intCast(pbits & 1);
        const p1: u32 = @intCast(pbits >> 1);
        var e0 = start0;
        var e1 = start1;
        var pass: u32 = 0;
        while (true) : (pass += 1) {
            const ep = quantize(e0, e1, p0, p1);
            var indices: [16]u32 = undefined;
            const err = assignIndices(&pixels, ep, &indices);
            if (err < best_err) {
                best_err = err;
                best_ep = ep;
                best_indices = indices;
            }
            if (pass >= options.refine_passes or err == 0) break;
            const refined = leastSquares(&pixels, &indices) orelse break;
            e0 = refined[0];
            e1 = refined[1];
        }
    }

    // The anchor (texel 0) index must have its top bit clear: swap the endpoints if needed.
    if (best_indices[0] >= 8) {
        std.mem.swap([4]u32, &best_ep.q[0], &best_ep.q[1]);
        std.mem.swap(u32, &best_ep.p[0], &best_ep.p[1]);
        for (&best_indices) |*index| index.* = 15 - index.*;
    }
    var w: BitWriter = .{};
    w.put(1 << 6, 7);
    for (0..4) |ch| {
        w.put(best_ep.q[0][ch], 7);
        w.put(best_ep.q[1][ch], 7);
    }
    w.put(best_ep.p[0], 1);
    w.put(best_ep.p[1], 1);
    w.put(best_indices[0], 3);
    for (best_indices[1..]) |index| w.put(index, 4);
    std.debug.assert(w.pos == 128);
    w.write(out);
}

pub const DecodeError = error{UnsupportedBc7Mode};

/// Decode a BC7 block to RGBA8. Supports mode 6 (what `encodeBc7Block` writes).
pub fn decodeBc7Block(block: *const [16]u8, out: *[64]u8) DecodeError!void {
    var r = BitReader.init(block);
    if (r.get(7) != 1 << 6) return error.UnsupportedBc7Mode;
    var ep: Endpoints = undefined;
    for (0..4) |ch| {
        ep.q[0][ch] = r.get(7);
        ep.q[1][ch] = r.get(7);
    }
    ep.p[0] = r.get(1);
    ep.p[1] = r.get(1);
    const e0 = ep.color(0);
    const e1 = ep.color(1);
    for (0..16) |i| {
        const index = r.get(if (i == 0) 3 else 4);
        const c = interpolate(e0, e1, index);
        for (0..4) |ch| out[i * 4 + ch] = @intCast(c[ch]);
    }
}

// ---------------------------------------------------------------- BC4 / BC5

fn bc4Palette(r0: u32, r1: u32) [8]f32 {
    var pal: [8]f32 = undefined;
    const a: f32 = @floatFromInt(r0);
    const b: f32 = @floatFromInt(r1);
    pal[0] = a;
    pal[1] = b;
    if (r0 > r1) {
        for (1..7) |i| {
            const fi: f32 = @floatFromInt(i);
            pal[i + 1] = ((7.0 - fi) * a + fi * b) / 7.0;
        }
    } else {
        for (1..5) |i| {
            const fi: f32 = @floatFromInt(i);
            pal[i + 1] = ((5.0 - fi) * a + fi * b) / 5.0;
        }
        pal[6] = 0;
        pal[7] = 255;
    }
    return pal;
}

fn bc4Fit(values: *const [16]f32, r0: u32, r1: u32, indices: *[16]u32) f32 {
    const pal = bc4Palette(r0, r1);
    var total: f32 = 0;
    for (values, 0..) |v, i| {
        var best_err: f32 = std.math.floatMax(f32);
        for (pal, 0..) |p, k| {
            const err = (v - p) * (v - p);
            if (err < best_err) {
                best_err = err;
                indices[i] = @intCast(k);
            }
        }
        total += best_err;
    }
    return total;
}

/// Encode one channel of a 4x4 block (16 values) to an 8-byte BC4 block.
pub fn encodeBc4Block(values: *const [16]u8, out: *[8]u8) void {
    var f: [16]f32 = undefined;
    var vmin: u32 = 255;
    var vmax: u32 = 0;
    for (values, &f) |v, *x| {
        x.* = @floatFromInt(v);
        vmin = @min(vmin, v);
        vmax = @max(vmax, v);
    }
    var best_err: f32 = std.math.floatMax(f32);
    var best_r0: u32 = vmax;
    var best_r1: u32 = vmin;
    var best_indices: [16]u32 = @splat(0);
    if (vmax != vmin) {
        // 8-value mode with the range and a few insets, plus the 6-value mode
        // (which has exact 0 and 255) using the range without the extremes.
        const span = vmax - vmin;
        var inset: u32 = 0;
        while (inset <= @min(span / 8, 4)) : (inset += 1) {
            for (0..inset + 1) |shift| {
                const r0 = vmax - (inset - @as(u32, @intCast(shift)));
                const r1 = vmin + @as(u32, @intCast(shift));
                if (r0 <= r1) continue;
                var indices: [16]u32 = undefined;
                const err = bc4Fit(&f, r0, r1, &indices);
                if (err < best_err) {
                    best_err = err;
                    best_r0 = r0;
                    best_r1 = r1;
                    best_indices = indices;
                }
            }
        }
        var inner_min: u32 = 255;
        var inner_max: u32 = 0;
        for (values) |v| {
            if (v != 0 and v != 255) {
                inner_min = @min(inner_min, v);
                inner_max = @max(inner_max, v);
            }
        }
        if (inner_min <= inner_max) {
            var indices: [16]u32 = undefined;
            const err = bc4Fit(&f, inner_min, inner_max, &indices);
            if (err < best_err) {
                best_err = err;
                best_r0 = inner_min;
                best_r1 = inner_max;
                best_indices = indices;
            }
        }
    }
    out[0] = @intCast(best_r0);
    out[1] = @intCast(best_r1);
    var bits: u64 = 0;
    for (best_indices, 0..) |index, i| bits |= @as(u64, index) << @intCast(i * 3);
    for (0..6) |i| out[2 + i] = @truncate(bits >> @intCast(i * 8));
}

/// Hardware-style BC4 decode (UNORM, integer rounding as in the D3D reference).
pub fn decodeBc4Block(block: *const [8]u8, out: *[16]u8) void {
    const r0: u32 = block[0];
    const r1: u32 = block[1];
    var pal: [8]u32 = undefined;
    pal[0] = r0;
    pal[1] = r1;
    if (r0 > r1) {
        for (1..7) |i| pal[i + 1] = ((7 - @as(u32, @intCast(i))) * r0 + @as(u32, @intCast(i)) * r1 + 3) / 7;
    } else {
        for (1..5) |i| pal[i + 1] = ((5 - @as(u32, @intCast(i))) * r0 + @as(u32, @intCast(i)) * r1 + 2) / 5;
        pal[6] = 0;
        pal[7] = 255;
    }
    var bits: u64 = 0;
    for (0..6) |i| bits |= @as(u64, block[2 + i]) << @intCast(i * 8);
    for (0..16) |i| out[i] = @intCast(pal[@intCast((bits >> @intCast(i * 3)) & 7)]);
}

/// Encode the R and G channels of a 4x4 RGBA8 block to BC5.
pub fn encodeBc5Block(rgba: *const [64]u8, out: *[16]u8) void {
    var red: [16]u8 = undefined;
    var green: [16]u8 = undefined;
    for (0..16) |i| {
        red[i] = rgba[i * 4];
        green[i] = rgba[i * 4 + 1];
    }
    encodeBc4Block(&red, out[0..8]);
    encodeBc4Block(&green, out[8..16]);
}

/// Decode BC5 to RGBA8 with B = 0 and A = 255 (no z reconstruction).
pub fn decodeBc5Block(block: *const [16]u8, out: *[64]u8) void {
    var red: [16]u8 = undefined;
    var green: [16]u8 = undefined;
    decodeBc4Block(block[0..8], &red);
    decodeBc4Block(block[8..16], &green);
    for (0..16) |i| out[i * 4 ..][0..4].* = .{ red[i], green[i], 0, 255 };
}

// ---------------------------------------------------------------- images

pub const Format = enum { bc7, bc5 };

pub fn blocksAcross(texels: u32) u32 {
    return (texels + 3) / 4;
}

/// Bytes of one compressed level (padded to whole blocks).
pub fn levelBytes(width: u32, height: u32) u64 {
    return @as(u64, blocksAcross(width)) * blocksAcross(height) * block_bytes;
}

/// Gather a 4x4 block, clamping to the edge for partial blocks.
fn gatherBlock(rgba: []const u8, width: u32, height: u32, bx: u32, by: u32, out: *[64]u8) void {
    for (0..4) |y| {
        const sy = @min(by * 4 + @as(u32, @intCast(y)), height - 1);
        for (0..4) |x| {
            const sx = @min(bx * 4 + @as(u32, @intCast(x)), width - 1);
            const src = (@as(usize, sy) * width + sx) * 4;
            out[(y * 4 + x) * 4 ..][0..4].* = rgba[src..][0..4].*;
        }
    }
}

/// Compress an RGBA8 level (rows packed) into `out` (`levelBytes` long).
pub fn compressLevel(format: Format, rgba: []const u8, width: u32, height: u32, out: []u8, options: Bc7Options) void {
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    std.debug.assert(out.len == levelBytes(width, height));
    const bw = blocksAcross(width);
    const bh = blocksAcross(height);
    var texels: [64]u8 = undefined;
    for (0..bh) |by| {
        for (0..bw) |bx| {
            gatherBlock(rgba, width, height, @intCast(bx), @intCast(by), &texels);
            const dst = out[(by * bw + bx) * block_bytes ..][0..block_bytes];
            switch (format) {
                .bc7 => encodeBc7Block(&texels, dst, options),
                .bc5 => encodeBc5Block(&texels, dst),
            }
        }
    }
}

/// Decode a compressed level back to RGBA8 (`width * height * 4` bytes).
pub fn decompressLevel(format: Format, blocks: []const u8, width: u32, height: u32, out: []u8) DecodeError!void {
    const bw = blocksAcross(width);
    const bh = blocksAcross(height);
    var texels: [64]u8 = undefined;
    for (0..bh) |by| {
        for (0..bw) |bx| {
            const src = blocks[(by * bw + bx) * block_bytes ..][0..block_bytes];
            switch (format) {
                .bc7 => try decodeBc7Block(src, &texels),
                .bc5 => decodeBc5Block(src, &texels),
            }
            for (0..4) |y| {
                const dy = by * 4 + y;
                if (dy >= height) break;
                for (0..4) |x| {
                    const dx = bx * 4 + x;
                    if (dx >= width) break;
                    out[(dy * width + dx) * 4 ..][0..4].* = texels[(y * 4 + x) * 4 ..][0..4].*;
                }
            }
        }
    }
}

/// PSNR in dB over the given channels of two RGBA8 images (inf when identical).
pub fn psnr(a: []const u8, b: []const u8, channels: []const usize) f64 {
    std.debug.assert(a.len == b.len);
    var sum: f64 = 0;
    var count: f64 = 0;
    var i: usize = 0;
    while (i < a.len) : (i += 4) {
        for (channels) |ch| {
            const d = @as(f64, @floatFromInt(a[i + ch])) - @as(f64, @floatFromInt(b[i + ch]));
            sum += d * d;
            count += 1;
        }
    }
    if (sum == 0) return std.math.inf(f64);
    const mse = sum / count;
    return 10.0 * std.math.log10(255.0 * 255.0 / mse);
}
