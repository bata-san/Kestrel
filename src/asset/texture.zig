//! Texture cooking shared by the glTF and FBX loaders: decode, optional channel
//! composition from two source images, size limit, mip chain, BC7 / BC5
//! compression and a KTX2 disk cache. Images are processed in parallel on the
//! job scheduler, one image per job.
//!
//! Two passes over the requests:
//!   1. prepare (parallel): read each source, hash its content, read its size.
//!   2. process (parallel): load the result from the cache, or decode, mip,
//!      compress and write the cache entry. Each image writes a disjoint part of
//!      the preallocated output.

const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const image = @import("image/root.zig");
const bc = @import("image/bc.zig");
const ktx2 = @import("image/ktx2.zig");
const types = @import("gltf/types.zig");

const builtin = @import("builtin");
const log = core.log;
const time = platform.time;
const Arena = core.memory.Arena;

pub const Compression = enum {
    /// RGBA8 (`ImageFormat.rgba8`).
    none,
    /// BC7 for color and linear images, BC5 for normal maps.
    bc,
};

pub const Settings = struct {
    generate_mips: bool = true,
    compress: Compression = .none,
    /// Largest side of the output mip 0. Larger images drop their top mip levels
    /// (the reduction uses the mip filter). 0 = no limit.
    max_size: u32 = 2048,
    /// Directory of the KTX2 cache. null disables the cache.
    cache_dir: ?[]const u8 = null,
    bc7: bc.Bc7Options = .{},
};

/// Where the encoded bytes (PNG / JPEG) of a source image come from.
pub const Input = union(enum) {
    memory: []const u8,
    /// Path of a file, read during cooking.
    file: []const u8,
};

/// Output channel source: a channel of input 0 or 1, a constant, or inverted G0 (DirectX -> OpenGL normal Y flip).
pub const Pick = enum(u8) { r0, g0, b0, a0, r1, g1, b1, a1, zero, one, inv_g0 };
pub const identity = [4]Pick{ .r0, .g0, .b0, .a0 };

pub const Request = struct {
    inputs: [2]?Input = .{ null, null },
    swizzle: [4]Pick = identity,
    kind: image.Kind,
    /// Copied to `Image.source`.
    source: u32,
};

pub const Stats = struct {
    /// Wall time of the prepare pass (read, hash, probe).
    prepare_ns: u64 = 0,
    /// Wall time of the process pass.
    process_ns: u64 = 0,
    /// Sums over images (CPU time when parallel).
    read_ns: u64 = 0,
    hash_ns: u64 = 0,
    decode_ns: u64 = 0,
    mip_ns: u64 = 0,
    compress_ns: u64 = 0,
    cache_read_ns: u64 = 0,
    cache_write_ns: u64 = 0,
    cache_hits: u32 = 0,
    cache_misses: u32 = 0,
    /// Cache files that existed but were invalid and were rebuilt.
    cache_rejected: u32 = 0,
    source_bytes: u64 = 0,
};

pub const Output = struct {
    images: []types.Image,
    mips: []types.MipLevel,
    pixels: []u8,
};

/// Bumped whenever the cooked output for the same inputs and settings changes.
const cook_version: u32 = 1;

const scratch_reserve: usize = 16 << 30;

fn report(comptime level: log.Level, fields: anytype) void {
    if (builtin.is_test) return;
    log.write(level, .texture, fields);
}

fn formatFor(kind: image.Kind, compress: Compression) types.ImageFormat {
    if (compress == .none) return .rgba8;
    return if (kind == .normal) .bc5 else .bc7;
}

fn vkFormat(format: types.ImageFormat, color_space: types.ColorSpace) ktx2.VkFormat {
    return switch (format) {
        .rgba8 => if (color_space == .srgb) .r8g8b8a8_srgb else .r8g8b8a8_unorm,
        .bc7 => if (color_space == .srgb) .bc7_srgb_block else .bc7_unorm_block,
        .bc5 => .bc5_unorm_block,
    };
}

fn levelBytes(format: types.ImageFormat, width: u32, height: u32) u64 {
    return switch (format) {
        .rgba8 => @as(u64, width) * height * 4,
        .bc7, .bc5 => bc.levelBytes(width, height),
    };
}

/// Per-request state between the passes.
const Prepared = struct {
    err: ?anyerror = null,
    /// Size of the source images.
    width: u32 = 0,
    height: u32 = 0,
    /// 128-bit content hash of each input.
    content: [2][2]u64 = .{ .{ 0, 0 }, .{ 0, 0 } },
    swizzle: [4]Pick = identity,
    has_second: bool = false,
    /// Mip levels of the source chain dropped for the size limit.
    first_level: u32 = 0,
    bytes: u64 = 0,
    read_ns: u64 = 0,
    hash_ns: u64 = 0,
};

const Result = struct {
    err: ?anyerror = null,
    hit: bool = false,
    rejected: bool = false,
    decode_ns: u64 = 0,
    mip_ns: u64 = 0,
    compress_ns: u64 = 0,
    cache_read_ns: u64 = 0,
    cache_write_ns: u64 = 0,
};

/// Hashed into the cache key. Every field that changes the output is here.
const KeyFields = extern struct {
    version: u32 = cook_version,
    kind: u32,
    format: u32,
    swizzle: [4]u8,
    has_second: u32,
    width: u32,
    height: u32,
    first_level: u32,
    level_count: u32,
    bc7_refine: u32,
    content: [2][2]u64,
};

const Key = [2]u64;

const max_mips = 32;
// Match the C wrapper layout explicitly. Zig slice layout is not a C ABI.
// These hashes feed persisted cache keys and payload validation, so changing
// seeds or concatenation would invalidate caches even if rendering matched.
// Keep the two independent seeded XXH3-64 calls; XXH3-128 is a different
// algorithm and is incompatible with the existing two-word key.
const HashPart = extern struct { bytes: [*]const u8, len: usize };
extern fn kestrel_xxh3(bytes: [*]const u8, len: usize, seed: u64) u64;
extern fn kestrel_xxh3_parts(parts: [*]const HashPart, len: usize) u64;

fn hash128(bytes: []const u8) [2]u64 {
    return .{
        kestrel_xxh3(bytes.ptr, bytes.len, 0),
        kestrel_xxh3(bytes.ptr, bytes.len, 0x9E37_79B9_7F4A_7C15),
    };
}

fn hashMipData(level_data: []const []const u8) u64 {
    // Hash mip bytes in logical mip order, ignoring KTX2 padding between
    // levels. Hashing a raw file span would change the cache checksum.
    // The C state stays on the stack and no contiguous copy is required.
    var parts: [max_mips]HashPart = undefined;
    for (level_data, parts[0..level_data.len]) |bytes, *part| {
        part.* = .{ .bytes = bytes.ptr, .len = bytes.len };
    }
    return kestrel_xxh3_parts(&parts, level_data.len);
}

test "cache keys and split payload hashes match the existing XXH3 format" {
    var bytes: [1039]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i);
    for ([_]usize{ 0, 4, 16, 128, 240, bytes.len }) |len| {
        const input = bytes[0..len];
        try std.testing.expectEqual([2]u64{
            std.hash.XxHash3.hash(0, input),
            std.hash.XxHash3.hash(0x9E37_79B9_7F4A_7C15, input),
        }, hash128(input));
    }
    const parts = [_][]const u8{ bytes[0..63], bytes[63..870], bytes[870..] };
    try std.testing.expectEqual(std.hash.XxHash3.hash(0, &bytes), hashMipData(&parts));
}

const kvd_key = "KestrelCache";

const Jobs = struct {
    requests: []const Request,
    settings: Settings,
    prepared: []Prepared,
    results: []Result,
    images: []types.Image,
    mips: []types.MipLevel,
    pixels: []u8,

    fn prepareRange(self: *Jobs, start: usize, end: usize) void {
        for (start..end) |i| {
            var temp = Arena.init(scratch_reserve) catch |err| {
                self.prepared[i] = .{ .err = err };
                continue;
            };
            defer temp.deinit() catch {};
            self.prepared[i] = self.prepare(&temp, i);
        }
    }

    fn processRange(self: *Jobs, start: usize, end: usize) void {
        for (start..end) |i| {
            var temp = Arena.init(scratch_reserve) catch |err| {
                self.results[i] = .{ .err = err };
                continue;
            };
            defer temp.deinit() catch {};
            self.results[i] = self.process(&temp, i);
        }
    }

    fn prepare(self: *Jobs, temp: *Arena, i: usize) Prepared {
        const request = self.requests[i];
        var p: Prepared = .{ .swizzle = request.swizzle };
        var sizes: [2]image.Info = undefined;
        for (request.inputs, 0..) |maybe_input, k| {
            const input = maybe_input orelse continue;
            const read_start = time.now();
            const bytes = readInput(temp, input) catch |err| {
                if (k == 0) return .{ .err = err };
                report(.warn, .{ .event = .second_input_unreadable, .image = request.source, .reason = err });
                continue;
            };
            p.read_ns += time.ticksToNs(time.now() - read_start);
            const hash_start = time.now();
            p.content[k] = hash128(bytes);
            p.hash_ns += time.ticksToNs(time.now() - hash_start);
            p.bytes += bytes.len;
            sizes[k] = image.probe(temp, bytes) catch |err| {
                if (k == 0) {
                    report(.err, .{ .event = .image_unsupported, .image = request.source, .reason = image.failureReason() });
                    return .{ .err = err };
                }
                report(.warn, .{ .event = .second_input_unsupported, .image = request.source, .reason = image.failureReason() });
                continue;
            };
            if (k == 1) p.has_second = true;
        }
        if (p.has_second and (sizes[1].width != sizes[0].width or sizes[1].height != sizes[0].height)) {
            report(.warn, .{ .event = .second_input_size_mismatch, .image = request.source });
            p.has_second = false;
        }
        if (!p.has_second) {
            p.content[1] = .{ 0, 0 };
            // Channels of a missing second input become 1 (white, full metal / rough, opaque).
            for (&p.swizzle) |*pick| {
                if (@backingInt(pick.*) >= @backingInt(Pick.r1) and @backingInt(pick.*) <= @backingInt(Pick.a1)) pick.* = .one;
            }
        }
        p.width = sizes[0].width;
        p.height = sizes[0].height;
        p.first_level = image.levelsToDrop(p.width, p.height, self.settings.max_size);
        return p;
    }

    fn key(self: *Jobs, i: usize) Key {
        const p = self.prepared[i];
        const img = self.images[i];
        var fields: KeyFields = .{
            .kind = @backingInt(img.kind),
            .format = @backingInt(img.format),
            .swizzle = undefined,
            .has_second = @intFromBool(p.has_second),
            .width = p.width,
            .height = p.height,
            .first_level = p.first_level,
            .level_count = img.mip_count,
            .bc7_refine = if (img.format == .bc7) self.settings.bc7.refine_passes else 0,
            .content = p.content,
        };
        for (p.swizzle, &fields.swizzle) |pick, *byte| byte.* = @backingInt(pick);
        return hash128(std.mem.asBytes(&fields));
    }

    fn cachePath(self: *Jobs, buffer: []u8, k: Key, suffix: []const u8) ![]const u8 {
        const dir = self.settings.cache_dir.?;
        return std.fmt.bufPrint(buffer, "{s}/{x:0>16}{x:0>16}{s}", .{ dir, k[0], k[1], suffix });
    }

    fn process(self: *Jobs, temp: *Arena, i: usize) Result {
        var result: Result = .{};
        const img = self.images[i];
        const data = self.pixels[@intCast(img.data_offset)..][0..@intCast(img.data_size)];
        const levels = self.mips[img.first_mip..][0..img.mip_count];
        var k: Key = undefined;
        var path_buffer: [1024]u8 = undefined;
        var path: []const u8 = "";
        if (self.settings.cache_dir != null) {
            k = self.key(i);
            path = self.cachePath(&path_buffer, k, ".ktx2") catch |err| return .{ .err = err };
            const read_start = time.now();
            const outcome = self.readCache(temp, i, path, k, data, levels);
            result.cache_read_ns = time.ticksToNs(time.now() - read_start);
            switch (outcome) {
                .hit => {
                    result.hit = true;
                    return result;
                },
                .missing => {},
                .invalid => {
                    report(.warn, .{ .event = .cache_entry_rebuilt, .path = path });
                    platform.file.delete(path);
                    result.rejected = true;
                },
            }
        }
        self.build(temp, i, data, levels, &result) catch |err| return .{ .err = err };
        if (self.settings.cache_dir != null) {
            const write_start = time.now();
            self.writeCache(temp, i, path, k, data, levels) catch |err| {
                report(.warn, .{ .event = .cache_write_failed, .path = path, .reason = err });
            };
            result.cache_write_ns = time.ticksToNs(time.now() - write_start);
        }
        return result;
    }

    /// Decode, compose, mip and compress into `data` / `levels` (offsets relative to `data`,
    /// made absolute at the end).
    fn build(self: *Jobs, temp: *Arena, i: usize, data: []u8, levels: []types.MipLevel, result: *Result) !void {
        const mark = temp.mark();
        defer temp.resetTo(mark);
        const request = self.requests[i];
        const p = self.prepared[i];
        const img = self.images[i];

        const decode_start = time.now();
        var decoded: [2][]const u8 = .{ &.{}, &.{} };
        const input_count: usize = if (p.has_second) 2 else 1;
        for (0..input_count) |k| {
            const bytes = try readInput(temp, request.inputs[k].?);
            const d = image.decodeRgba8(temp, bytes) catch |err| {
                report(.err, .{ .event = .image_decode_failed, .image = request.source, .reason = image.failureReason() });
                return err;
            };
            if (d.width != p.width or d.height != p.height) return error.InvalidImage;
            decoded[k] = d.pixels;
        }
        var rgba = decoded[0];
        if (!std.mem.eql(Pick, &p.swizzle, &identity)) {
            const composed = try temp.allocSlice(u8, rgba.len);
            compose(composed, decoded, p.swizzle);
            rgba = composed;
        }
        result.decode_ns = time.ticksToNs(time.now() - decode_start);

        const mip_start = time.now();
        const rgba_bytes = image.mipLevelsBytes(p.width, p.height, p.first_level, img.mip_count);
        const chain = if (img.format == .rgba8) data else try temp.allocSlice(u8, @intCast(rgba_bytes));
        try image.buildMipLevels(temp, rgba, p.width, p.height, img.kind, p.first_level, chain, levels);
        result.mip_ns = time.ticksToNs(time.now() - mip_start);

        if (img.format != .rgba8) {
            const compress_start = time.now();
            const format: bc.Format = if (img.format == .bc5) .bc5 else .bc7;
            var offset: u64 = 0;
            for (levels) |*level| {
                const size = bc.levelBytes(level.width, level.height);
                const src = chain[@intCast(level.offset)..][0..@intCast(level.size)];
                bc.compressLevel(format, src, level.width, level.height, data[@intCast(offset)..][0..@intCast(size)], self.settings.bc7);
                level.offset = offset;
                level.size = size;
                offset += size;
            }
            std.debug.assert(offset == data.len);
            result.compress_ns = time.ticksToNs(time.now() - compress_start);
        }
        for (levels) |*level| level.offset += img.data_offset;
    }

    const CacheOutcome = enum { hit, missing, invalid };

    fn readCache(self: *Jobs, temp: *Arena, i: usize, path: []const u8, k: Key, data: []u8, levels: []types.MipLevel) CacheOutcome {
        const mark = temp.mark();
        defer temp.resetTo(mark);
        const img = self.images[i];
        const file = platform.file.File.openRead(path) catch return .missing;
        defer file.close();
        const size = file.size() catch return .invalid;
        if (size > data.len + (1 << 20)) return .invalid;
        const bytes = temp.allocSlice(u8, @intCast(size)) catch return .invalid;
        file.readAll(bytes) catch return .invalid;
        const parsed = ktx2.parse(bytes) catch return .invalid;
        const p = self.prepared[i];
        const out_size = image.levelSize(p.width, p.height, p.first_level);
        if (parsed.desc.format != vkFormat(img.format, img.color_space) or parsed.desc.width != out_size.width or
            parsed.desc.height != out_size.height or parsed.level_count != img.mip_count) return .invalid;
        const stored = parsed.value(kvd_key) orelse return .invalid;
        if (stored.len != 24 or !std.mem.eql(u8, stored[0..16], std.mem.asBytes(&k))) return .invalid;
        var level_data: [max_mips][]const u8 = undefined;
        var offset: u64 = 0;
        var w = out_size.width;
        var h = out_size.height;
        for (level_data[0..levels.len], 0..) |*src, level| {
            src.* = parsed.level(@intCast(level));
            if (src.len != levelBytes(img.format, w, h)) return .invalid;
            offset += src.len;
            w = @max(1, w / 2);
            h = @max(1, h / 2);
        }
        if (offset != data.len) return .invalid;
        // Complete validation before writing the destination. A corrupt
        // cache falls through to the cooker with no partial mip published.
        if (hashMipData(level_data[0..levels.len]) != std.mem.readInt(u64, stored[16..24], .little)) return .invalid;
        offset = 0;
        w = out_size.width;
        h = out_size.height;
        for (levels, level_data[0..levels.len]) |*level, src| {
            @memcpy(data[@intCast(offset)..][0..src.len], src);
            level.* = .{ .offset = img.data_offset + offset, .size = src.len, .width = w, .height = h };
            offset += src.len;
            w = @max(1, w / 2);
            h = @max(1, h / 2);
        }
        return .hit;
    }

    fn writeCache(self: *Jobs, temp: *Arena, i: usize, path: []const u8, k: Key, data: []const u8, levels: []const types.MipLevel) !void {
        const mark = temp.mark();
        defer temp.resetTo(mark);
        const img = self.images[i];
        var level_data: [max_mips][]const u8 = undefined;
        var sizes: [max_mips]u64 = undefined;
        for (levels, 0..) |level, index| {
            level_data[index] = data[@intCast(level.offset - img.data_offset)..][0..@intCast(level.size)];
            sizes[index] = level.size;
        }
        var value: [24]u8 = undefined;
        @memcpy(value[0..16], std.mem.asBytes(&k));
        std.mem.writeInt(u64, value[16..24], hashMipData(level_data[0..levels.len]), .little);
        const entries = [_]ktx2.KeyValue{
            .{ .key = "KTXwriter", .value = "Kestrel asset cook\x00" },
            .{ .key = kvd_key, .value = &value },
        };
        const desc: ktx2.Description = .{ .format = vkFormat(img.format, img.color_space), .width = levels[0].width, .height = levels[0].height };
        const size = ktx2.encodedSize(desc, sizes[0..levels.len], &entries);
        const bytes = try temp.allocSlice(u8, size);
        ktx2.encode(bytes, desc, level_data[0..levels.len], &entries);
        // Write to a unique temporary name, then rename over the final name.
        var tmp_buffer: [1100]u8 = undefined;
        const tmp = try std.fmt.bufPrint(&tmp_buffer, "{s}.{d}.{d}.tmp", .{ path, platform.file.processId(), i });
        {
            const file = try platform.file.File.create(tmp);
            defer file.close();
            try file.writeAll(bytes);
        }
        platform.file.replace(tmp, path) catch |err| {
            platform.file.delete(tmp);
            return err;
        };
    }
};

fn readInput(temp: *Arena, input: Input) ![]const u8 {
    switch (input) {
        .memory => |bytes| return bytes,
        .file => |path| {
            const file = try platform.file.File.openRead(path);
            defer file.close();
            const size = try file.size();
            if (size > std.math.maxInt(u32)) return error.FileTooLarge;
            const bytes = try temp.allocSlice(u8, @intCast(size));
            try file.readAll(bytes);
            return bytes;
        },
    }
}

fn compose(out: []u8, inputs: [2][]const u8, swizzle: [4]Pick) void {
    var t: usize = 0;
    while (t < out.len) : (t += 4) {
        for (swizzle, 0..) |pick, ch| {
            const v: u8 = switch (pick) {
                .zero => 0,
                .one => 255,
                .inv_g0 => 255 - inputs[0][t + 1],
                else => blk: {
                    const n = @backingInt(pick);
                    break :blk inputs[n / 4][t + n % 4];
                },
            };
            out[t + ch] = v;
        }
    }
}

/// Cook every request into `out`. Temporary memory comes from `scratch` and is
/// released before returning (except for the output). On error nothing is
/// reset in `out`; callers reset their output arena to a mark.
pub fn cook(out: *Arena, scratch: *Arena, requests: []const Request, settings: Settings, scheduler: ?*core.jobs.Scheduler, stats: *Stats) !Output {
    const mark = scratch.mark();
    defer scratch.resetTo(mark);
    const images = try out.allocSlice(types.Image, requests.len);
    if (requests.len == 0) return .{ .images = images, .mips = &.{}, .pixels = &.{} };

    var jobs: Jobs = .{
        .requests = requests,
        .settings = settings,
        .prepared = try scratch.allocSlice(Prepared, requests.len),
        .results = try scratch.allocSlice(Result, requests.len),
        .images = images,
        .mips = &.{},
        .pixels = &.{},
    };
    @memset(jobs.prepared, .{});
    @memset(jobs.results, .{});

    var stage = time.now();
    if (scheduler) |s| s.parallelFor(requests.len, 1, &jobs, Jobs.prepareRange) else jobs.prepareRange(0, requests.len);
    stats.prepare_ns += lap(&stage);

    // Size the output exactly.
    var total_bytes: u64 = 0;
    var total_mips: u64 = 0;
    for (requests, jobs.prepared, images) |request, p, *img| {
        if (p.err) |err| return err;
        stats.read_ns += p.read_ns;
        stats.hash_ns += p.hash_ns;
        stats.source_bytes += p.bytes;
        const format = formatFor(request.kind, settings.compress);
        const top = image.levelSize(p.width, p.height, p.first_level);
        const mip_count = if (settings.generate_mips) image.mipCount(top.width, top.height) else 1;
        var size: u64 = 0;
        for (0..mip_count) |level| {
            const s = image.levelSize(top.width, top.height, @intCast(level));
            size += levelBytes(format, s.width, s.height);
        }
        img.* = .{
            .data_offset = total_bytes,
            .data_size = size,
            .width = top.width,
            .height = top.height,
            .first_mip = @intCast(total_mips),
            .mip_count = mip_count,
            .color_space = if (request.kind == .srgb_color) .srgb else .linear,
            .kind = request.kind,
            .source = request.source,
            .format = format,
        };
        total_bytes += size;
        total_mips += mip_count;
    }
    if (total_bytes > std.math.maxInt(usize)) return error.OutOfMemory;
    jobs.pixels = try out.allocSlice(u8, @intCast(total_bytes));
    jobs.mips = try out.allocSlice(types.MipLevel, @intCast(total_mips));

    if (settings.cache_dir) |dir| {
        // Create the cache directory (and parents) once; without it every entry is rebuilt.
        var directory: platform.file.Directory = undefined;
        directory.init(dir) catch |err| {
            report(.warn, .{ .event = .cache_dir_unavailable, .path = dir, .reason = err });
            jobs.settings.cache_dir = null;
        };
    }

    stage = time.now();
    if (scheduler) |s| s.parallelFor(requests.len, 1, &jobs, Jobs.processRange) else jobs.processRange(0, requests.len);
    stats.process_ns += lap(&stage);
    for (jobs.results) |r| {
        if (r.err) |err| return err;
        stats.decode_ns += r.decode_ns;
        stats.mip_ns += r.mip_ns;
        stats.compress_ns += r.compress_ns;
        stats.cache_read_ns += r.cache_read_ns;
        stats.cache_write_ns += r.cache_write_ns;
        if (jobs.settings.cache_dir != null) {
            if (r.hit) stats.cache_hits += 1 else stats.cache_misses += 1;
        }
        if (r.rejected) stats.cache_rejected += 1;
    }
    return .{ .images = images, .mips = jobs.mips, .pixels = jobs.pixels };
}

fn lap(stage: *time.Ticks) u64 {
    const now = time.now();
    const ns = time.ticksToNs(now - stage.*);
    stage.* = now;
    return ns;
}

test {
    _ = @import("texture_tests.zig");
}
