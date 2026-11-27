//! Texture cooking tests: formats, mip chains and block padding, the size
//! limit, channel composition, and the KTX2 cache (hit, corruption, rebuild).

const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const texture = @import("texture.zig");
const bc = @import("image/bc.zig");
const ktx2 = @import("image/ktx2.zig");
const image = @import("image/root.zig");

const testing = std.testing;
const Arena = core.memory.Arena;

const gradient_png = @embedFile("testdata/gradient_64x40.png");
const rough_png = @embedFile("testdata/rough_8x4.png");
const metal_png = @embedFile("testdata/metal_8x4.png");

const Fixture = struct {
    out: Arena,
    scratch: Arena,

    fn init() !Fixture {
        return .{ .out = try Arena.init(256 << 20), .scratch = try Arena.init(256 << 20) };
    }

    fn deinit(self: *Fixture) void {
        self.out.deinit() catch {};
        self.scratch.deinit() catch {};
    }

    fn cook(self: *Fixture, requests: []const texture.Request, settings: texture.Settings, stats: *texture.Stats) !texture.Output {
        return texture.cook(&self.out, &self.scratch, requests, settings, null, stats);
    }
};

fn request(bytes: []const u8, kind: image.Kind) texture.Request {
    return .{ .inputs = .{ .{ .memory = bytes }, null }, .kind = kind, .source = 7 };
}

test "BC formats by kind, mip chain and block padding" {
    var f = try Fixture.init();
    defer f.deinit();
    var stats: texture.Stats = .{};
    const requests = [_]texture.Request{
        request(gradient_png, .srgb_color),
        request(gradient_png, .normal),
        request(gradient_png, .linear),
    };
    const result = try f.cook(&requests, .{ .compress = .bc }, &stats);
    try testing.expectEqual(@as(usize, 3), result.images.len);
    const formats = [_]@TypeOf(result.images[0].format){ .bc7, .bc5, .bc7 };
    const color_spaces = [_]@TypeOf(result.images[0].color_space){ .srgb, .linear, .linear };
    // 64x40 -> 32x20 -> 16x10 -> 8x5 -> 4x2 -> 2x1 -> 1x1
    const sizes = [_][2]u32{ .{ 64, 40 }, .{ 32, 20 }, .{ 16, 10 }, .{ 8, 5 }, .{ 4, 2 }, .{ 2, 1 }, .{ 1, 1 } };
    var expected_offset: u64 = 0;
    for (result.images, formats, color_spaces) |img, format, space| {
        try testing.expectEqual(format, img.format);
        try testing.expectEqual(space, img.color_space);
        try testing.expectEqual(@as(u32, 7), img.source);
        try testing.expectEqual(@as(u32, 64), img.width);
        try testing.expectEqual(@as(u32, 40), img.height);
        try testing.expectEqual(@as(u32, 7), img.mip_count);
        try testing.expectEqual(expected_offset, img.data_offset);
        var size: u64 = 0;
        for (result.mips[img.first_mip..][0..img.mip_count], sizes) |mip, s| {
            try testing.expectEqual(s[0], mip.width);
            try testing.expectEqual(s[1], mip.height);
            try testing.expectEqual(img.data_offset + size, mip.offset);
            // Whole 4x4 blocks, even for 2x1 and 1x1.
            try testing.expectEqual(bc.levelBytes(s[0], s[1]), mip.size);
            size += mip.size;
        }
        try testing.expectEqual(size, img.data_size);
        expected_offset += size;
    }
    try testing.expectEqual(expected_offset, @as(u64, result.pixels.len));
    try testing.expectEqual(@as(u64, 16), result.mips[6].size);

    // Mip 0 decodes close to the source.
    var decode_arena = try Arena.init(64 << 20);
    defer decode_arena.deinit() catch {};
    const source = try image.decodeRgba8(&decode_arena, gradient_png);
    const decoded = try decode_arena.allocSlice(u8, source.pixels.len);
    const mip0 = result.mips[0];
    try bc.decompressLevel(.bc7, result.pixels[@intCast(mip0.offset)..][0..@intCast(mip0.size)], 64, 40, decoded);
    try testing.expect(bc.psnr(source.pixels, decoded, &.{ 0, 1, 2, 3 }) > 30);
}

test "size limit drops top mip levels" {
    var f = try Fixture.init();
    defer f.deinit();
    var stats: texture.Stats = .{};
    const requests = [_]texture.Request{request(gradient_png, .srgb_color)};
    const bc_result = try f.cook(&requests, .{ .compress = .bc, .max_size = 32 }, &stats);
    try testing.expectEqual(@as(u32, 32), bc_result.images[0].width);
    try testing.expectEqual(@as(u32, 20), bc_result.images[0].height);
    try testing.expectEqual(@as(u32, 6), bc_result.images[0].mip_count);

    const raw = try f.cook(&requests, .{ .compress = .none, .max_size = 20 }, &stats);
    const img = raw.images[0];
    try testing.expectEqual(types_rgba8, img.format);
    // 64x40 halves until both sides fit: 16x10.
    try testing.expectEqual(@as(u32, 16), img.width);
    try testing.expectEqual(@as(u32, 10), img.height);
    try testing.expectEqual(@as(u32, 5), img.mip_count);
    try testing.expectEqual(@as(u64, 16 * 10 * 4), raw.mips[img.first_mip].size);

    const single = try f.cook(&requests, .{ .compress = .bc, .generate_mips = false, .max_size = 0 }, &stats);
    try testing.expectEqual(@as(u32, 1), single.images[0].mip_count);
    try testing.expectEqual(@as(u32, 64), single.images[0].width);
    try testing.expectEqual(bc.levelBytes(64, 40), single.images[0].data_size);
}

const types_rgba8 = @import("gltf/types.zig").ImageFormat.rgba8;

test "two inputs are composed by the swizzle" {
    var f = try Fixture.init();
    defer f.deinit();
    var stats: texture.Stats = .{};
    const requests = [_]texture.Request{
        .{ .inputs = .{ .{ .memory = rough_png }, .{ .memory = metal_png } }, .swizzle = .{ .one, .r0, .r1, .one }, .kind = .linear, .source = 0 },
        // A missing second input reads as `one` wherever it is picked.
        .{ .inputs = .{ .{ .memory = rough_png }, .{ .file = "does/not/exist.png" } }, .swizzle = .{ .zero, .r0, .r1, .a0 }, .kind = .linear, .source = 1 },
    };
    const result = try f.cook(&requests, .{ .generate_mips = false }, &stats);
    for (result.images, 0..) |img, k| {
        try testing.expectEqual(@as(u32, 8), img.width);
        const pixels = result.pixels[@intCast(img.data_offset)..][0..@intCast(img.data_size)];
        for (0..4) |y| for (0..8) |x| {
            const px = pixels[(y * 8 + x) * 4 ..][0..4];
            const rough: u8 = @intCast(x * 32);
            const metal: u8 = if (k == 0) @intCast(y * 64) else 255;
            const expected = if (k == 0) [4]u8{ 255, rough, metal, 255 } else [4]u8{ 0, rough, metal, 255 };
            try testing.expectEqualSlices(u8, &expected, px);
        };
    }
}

/// A fresh directory under %TEMP%, removed by `deinit`.
const TempDir = struct {
    buffer: [512]u8 = undefined,
    path: []const u8 = "",

    fn init(self: *TempDir, tag: []const u8) !void {
        var root_buffer: [400]u8 = undefined;
        const root = try platform.file.tempPath(&root_buffer);
        self.path = try std.fmt.bufPrint(&self.buffer, "{s}/kestrel-{s}-{d}-{d}", .{ root, tag, platform.file.processId(), platform.time.now() });
        var dir: platform.file.Directory = undefined;
        try dir.init(self.path);
    }

    fn deinit(self: *TempDir) void {
        var files: [16][256]u8 = undefined;
        var names: [16][]const u8 = undefined;
        const count = self.list(&files, &names) catch 0;
        for (names[0..count]) |name| platform.file.delete(name);
        platform.file.removeDirectory(self.path);
    }

    const Lister = struct {
        dir: []const u8,
        files: *[16][256]u8,
        names: *[16][]const u8,
        count: usize = 0,

        fn add(self: *Lister, entry: platform.file.DirEntry) !void {
            if (entry.is_directory or self.count == self.files.len) return;
            self.names[self.count] = try std.fmt.bufPrint(&self.files[self.count], "{s}/{s}", .{ self.dir, entry.name });
            self.count += 1;
        }
    };

    /// Full paths of the files in the directory.
    fn list(self: *TempDir, files: *[16][256]u8, names: *[16][]const u8) !usize {
        var lister: Lister = .{ .dir = self.path, .files = files, .names = names };
        try platform.file.forEachEntry(self.path, &lister, Lister.add);
        return lister.count;
    }
};

fn overwrite(path: []const u8, bytes: []const u8) !void {
    const file = try platform.file.File.create(path);
    defer file.close();
    try file.writeAll(bytes);
}

test "cache: miss, hit with identical output, corrupt and truncated entries are rebuilt" {
    var dir: TempDir = .{};
    try dir.init("texture-cache");
    defer dir.deinit();
    var f = try Fixture.init();
    defer f.deinit();
    const requests = [_]texture.Request{ request(gradient_png, .srgb_color), request(gradient_png, .normal) };
    const settings: texture.Settings = .{ .compress = .bc, .cache_dir = dir.path };

    var cold: texture.Stats = .{};
    const first = try f.cook(&requests, settings, &cold);
    try testing.expectEqual(@as(u32, 2), cold.cache_misses);
    try testing.expectEqual(@as(u32, 0), cold.cache_hits);

    var files: [16][256]u8 = undefined;
    var names: [16][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 2), try dir.list(&files, &names));
    for (names[0..2]) |name| try testing.expect(std.mem.endsWith(u8, name, ".ktx2"));

    // The entries are valid KTX2 with the BC format and every mip level.
    {
        const handle = try platform.file.File.openRead(names[0]);
        defer handle.close();
        const bytes = try f.scratch.allocSlice(u8, @intCast(try handle.size()));
        try handle.readAll(bytes);
        const parsed = try ktx2.parse(bytes);
        try testing.expectEqual(@as(u32, 64), parsed.desc.width);
        try testing.expectEqual(@as(u32, 7), parsed.level_count);
        try testing.expect(parsed.desc.format == .bc7_srgb_block or parsed.desc.format == .bc5_unorm_block);
    }

    var warm: texture.Stats = .{};
    const second = try f.cook(&requests, settings, &warm);
    try testing.expectEqual(@as(u32, 2), warm.cache_hits);
    try testing.expectEqual(@as(u32, 0), warm.cache_misses);
    try testing.expectEqualSlices(u8, first.pixels, second.pixels);
    try testing.expectEqual(first.images.len, second.images.len);
    for (first.images, second.images) |a, b| try testing.expectEqual(a, b);
    for (first.mips, second.mips) |a, b| try testing.expectEqual(a, b);

    // Corrupt one entry (flip payload bytes) and truncate the other.
    {
        const handle = try platform.file.File.openRead(names[0]);
        const bytes = try f.scratch.allocSlice(u8, @intCast(try handle.size()));
        try handle.readAll(bytes);
        handle.close();
        bytes[bytes.len - 5] ^= 0xff;
        try overwrite(names[0], bytes);
        try overwrite(names[1], bytes[0..100]);
    }
    var rebuilt: texture.Stats = .{};
    const third = try f.cook(&requests, settings, &rebuilt);
    try testing.expectEqual(@as(u32, 2), rebuilt.cache_rejected);
    try testing.expectEqual(@as(u32, 2), rebuilt.cache_misses);
    try testing.expectEqualSlices(u8, first.pixels, third.pixels);

    // The rebuilt entries are hits again.
    var again: texture.Stats = .{};
    const fourth = try f.cook(&requests, settings, &again);
    try testing.expectEqual(@as(u32, 2), again.cache_hits);
    try testing.expectEqualSlices(u8, first.pixels, fourth.pixels);

    // Different settings use different entries.
    var other: texture.Stats = .{};
    _ = try f.cook(&requests, .{ .compress = .bc, .cache_dir = dir.path, .max_size = 16 }, &other);
    try testing.expectEqual(@as(u32, 2), other.cache_misses);
}

test "undecodable input fails the cook" {
    var f = try Fixture.init();
    defer f.deinit();
    var stats: texture.Stats = .{};
    const requests = [_]texture.Request{request("not an image", .srgb_color)};
    try testing.expect(std.meta.isError(f.cook(&requests, .{}, &stats)));
}
