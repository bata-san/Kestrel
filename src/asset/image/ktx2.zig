//! Minimal KTX2 container (https://registry.khronos.org/KTX/specs/2.0/ktxspec.v2.html):
//! 2D, one layer, one face, no supercompression, with a basic data format
//! descriptor so external tools (`ktx info`, `ktx validate`) can read the files.
//! Used as the texture cache format. Pure in-memory encode / parse; no I/O.

const std = @import("std");

pub const identifier = [12]u8{ 0xAB, 0x4B, 0x54, 0x58, 0x20, 0x32, 0x30, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A };

/// VkFormat values used by Kestrel's texture output.
pub const VkFormat = enum(u32) {
    r8g8b8a8_unorm = 37,
    r8g8b8a8_srgb = 43,
    bc5_unorm_block = 141,
    bc7_unorm_block = 145,
    bc7_srgb_block = 146,
    _,
};

pub const Error = error{InvalidKtx2};

const header_size = 12 + 9 * 4 + 4 * 4 + 2 * 8;
const level_entry_size = 3 * 8;

fn isBlockCompressed(format: VkFormat) bool {
    return switch (format) {
        .bc5_unorm_block, .bc7_unorm_block, .bc7_srgb_block => true,
        else => false,
    };
}

/// Data format descriptor for `format` (total size word included).
fn dfd(format: VkFormat, out: *[96]u8) []const u8 {
    const KHR_DF_MODEL_RGBSDA = 1;
    const KHR_DF_MODEL_BC5 = 132;
    const KHR_DF_MODEL_BC7 = 134;
    const primaries_bt709 = 1;
    const transfer_linear = 1;
    const transfer_srgb = 2;
    const channel_alpha = 15;
    const qualifier_linear = 0x10;

    var words: [24]u32 = @splat(0);
    var samples: u32 = 0;
    var model: u32 = 0;
    var transfer: u32 = transfer_linear;
    var block_dim: u32 = 0;
    var bytes_plane0: u32 = 0;
    const sample_base = 7; // total size word + 6 header words
    switch (format) {
        .r8g8b8a8_unorm, .r8g8b8a8_srgb => {
            model = KHR_DF_MODEL_RGBSDA;
            if (format == .r8g8b8a8_srgb) transfer = transfer_srgb;
            bytes_plane0 = 4;
            samples = 4;
            for (0..4) |i| {
                const s = sample_base + i * 4;
                var channel: u32 = @intCast(i);
                if (i == 3) channel = channel_alpha | (if (format == .r8g8b8a8_srgb) @as(u32, qualifier_linear) else 0);
                words[s] = @as(u32, @intCast(i * 8)) | (7 << 16) | (channel << 24);
                words[s + 2] = 0;
                words[s + 3] = 255;
            }
        },
        .bc7_unorm_block, .bc7_srgb_block => {
            model = KHR_DF_MODEL_BC7;
            if (format == .bc7_srgb_block) transfer = transfer_srgb;
            block_dim = 3 | (3 << 8);
            bytes_plane0 = 16;
            samples = 1;
            words[sample_base] = 0 | (127 << 16) | (0 << 24);
            words[sample_base + 3] = 0xffff_ffff;
        },
        .bc5_unorm_block => {
            model = KHR_DF_MODEL_BC5;
            block_dim = 3 | (3 << 8);
            bytes_plane0 = 16;
            samples = 2;
            words[sample_base] = 0 | (63 << 16) | (0 << 24);
            words[sample_base + 3] = 0xffff_ffff;
            words[sample_base + 4] = 64 | (63 << 16) | (1 << 24);
            words[sample_base + 7] = 0xffff_ffff;
        },
        _ => unreachable,
    }
    const block_size: u32 = 24 + 16 * samples;
    words[0] = 4 + block_size;
    words[1] = 0; // vendor Khronos, descriptor type 0
    words[2] = 2 | (block_size << 16); // version 2
    words[3] = model | (primaries_bt709 << 8) | (transfer << 16);
    words[4] = block_dim;
    words[5] = bytes_plane0;
    const total: usize = words[0];
    for (0..total / 4) |i| std.mem.writeInt(u32, out[i * 4 ..][0..4], words[i], .little);
    return out[0..total];
}

pub const Description = struct {
    format: VkFormat,
    width: u32,
    height: u32,
};

pub const KeyValue = struct { key: []const u8, value: []const u8 };

fn align4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

fn alignTo(n: usize, a: usize) usize {
    return (n + a - 1) / a * a;
}

fn levelAlignment(format: VkFormat) usize {
    // lcm(texel block size, 4): 16 for BC, 4 for RGBA8.
    return if (isBlockCompressed(format)) 16 else 4;
}

fn kvdSize(entries: []const KeyValue) usize {
    var size: usize = 0;
    for (entries) |e| size += 4 + align4(e.key.len + 1 + e.value.len);
    return size;
}

/// Layout shared by `encodedSize` and `encode`.
const Layout = struct {
    dfd_offset: usize,
    dfd_len: usize,
    kvd_offset: usize,
    kvd_len: usize,
    /// Offset of each level's data (index 0 = base level).
    level_offsets: [32]usize,
    total: usize,
};

fn layout(desc: Description, level_sizes: []const u64, entries: []const KeyValue) Layout {
    var scratch: [96]u8 = undefined;
    var l: Layout = undefined;
    l.dfd_offset = header_size + level_entry_size * level_sizes.len;
    l.dfd_len = dfd(desc.format, &scratch).len;
    l.kvd_offset = l.dfd_offset + l.dfd_len;
    l.kvd_len = kvdSize(entries);
    var offset = l.kvd_offset + l.kvd_len;
    // Data is stored smallest level first.
    var i = level_sizes.len;
    while (i > 0) {
        i -= 1;
        offset = alignTo(offset, levelAlignment(desc.format));
        l.level_offsets[i] = offset;
        offset += @intCast(level_sizes[i]);
    }
    l.total = offset;
    return l;
}

pub fn encodedSize(desc: Description, level_sizes: []const u64, entries: []const KeyValue) usize {
    return layout(desc, level_sizes, entries).total;
}

/// Write a KTX2 file into `out` (`encodedSize` bytes). `levels[0]` is the base
/// level. `entries` must be sorted by key.
pub fn encode(out: []u8, desc: Description, levels: []const []const u8, entries: []const KeyValue) void {
    std.debug.assert(levels.len >= 1 and levels.len <= 32);
    var sizes: [32]u64 = undefined;
    for (levels, 0..) |level, i| sizes[i] = level.len;
    const l = layout(desc, sizes[0..levels.len], entries);
    std.debug.assert(out.len == l.total);
    @memset(out, 0);
    @memcpy(out[0..12], &identifier);
    const header = [9]u32{
        @backingInt(desc.format), 1, desc.width, desc.height, 0, 0, 1, @intCast(levels.len), 0,
    };
    for (header, 0..) |word, i| std.mem.writeInt(u32, out[12 + i * 4 ..][0..4], word, .little);
    const index = 12 + 36;
    std.mem.writeInt(u32, out[index..][0..4], @intCast(l.dfd_offset), .little);
    std.mem.writeInt(u32, out[index + 4 ..][0..4], @intCast(l.dfd_len), .little);
    std.mem.writeInt(u32, out[index + 8 ..][0..4], if (l.kvd_len == 0) 0 else @intCast(l.kvd_offset), .little);
    std.mem.writeInt(u32, out[index + 12 ..][0..4], @intCast(l.kvd_len), .little);
    // sgd offset / length stay 0.
    for (levels, 0..) |level, i| {
        const entry = header_size + i * level_entry_size;
        std.mem.writeInt(u64, out[entry..][0..8], l.level_offsets[i], .little);
        std.mem.writeInt(u64, out[entry + 8 ..][0..8], level.len, .little);
        std.mem.writeInt(u64, out[entry + 16 ..][0..8], level.len, .little);
        @memcpy(out[l.level_offsets[i]..][0..level.len], level);
    }
    var scratch: [96]u8 = undefined;
    @memcpy(out[l.dfd_offset..][0..l.dfd_len], dfd(desc.format, &scratch));
    var kv = l.kvd_offset;
    for (entries) |e| {
        const len = e.key.len + 1 + e.value.len;
        std.mem.writeInt(u32, out[kv..][0..4], @intCast(len), .little);
        @memcpy(out[kv + 4 ..][0..e.key.len], e.key);
        out[kv + 4 + e.key.len] = 0;
        @memcpy(out[kv + 5 + e.key.len ..][0..e.value.len], e.value);
        kv += 4 + align4(len);
    }
}

pub const Parsed = struct {
    desc: Description,
    level_count: u32,
    bytes: []const u8,
    kvd: []const u8,
    level_index: []const u8,

    /// Data of level `i` (0 = base). Bounds were checked by `parse`.
    pub fn level(self: Parsed, i: u32) []const u8 {
        const entry = self.level_index[i * level_entry_size ..];
        const offset: usize = @intCast(std.mem.readInt(u64, entry[0..8], .little));
        const len: usize = @intCast(std.mem.readInt(u64, entry[8..16], .little));
        return self.bytes[offset..][0..len];
    }

    /// Value of a key/value entry, or null.
    pub fn value(self: Parsed, key: []const u8) ?[]const u8 {
        var kv = self.kvd;
        while (kv.len >= 4) {
            const len = std.mem.readInt(u32, kv[0..4], .little);
            if (len > kv.len - 4) return null;
            const entry = kv[4..][0..len];
            const nul = std.mem.findScalar(u8, entry, 0) orelse return null;
            if (std.mem.eql(u8, entry[0..nul], key)) return entry[nul + 1 ..];
            const step = 4 + align4(len);
            if (step > kv.len) return null;
            kv = kv[step..];
        }
        return null;
    }
};

/// Parse and bounds-check a KTX2 file produced by `encode` (2D, no supercompression).
pub fn parse(bytes: []const u8) Error!Parsed {
    if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..12], &identifier)) return error.InvalidKtx2;
    var h: [9]u32 = undefined;
    for (&h, 0..) |*word, i| word.* = std.mem.readInt(u32, bytes[12 + i * 4 ..][0..4], .little);
    const level_count = h[7];
    if (h[2] == 0 or h[3] == 0 or h[4] != 0 or h[5] > 1 or h[6] != 1 or h[8] != 0) return error.InvalidKtx2;
    if (level_count == 0 or level_count > 32) return error.InvalidKtx2;
    const index = 12 + 36;
    const kvd_offset = std.mem.readInt(u32, bytes[index + 8 ..][0..4], .little);
    const kvd_len = std.mem.readInt(u32, bytes[index + 12 ..][0..4], .little);
    const levels_end = header_size + level_count * level_entry_size;
    if (levels_end > bytes.len) return error.InvalidKtx2;
    if (@as(u64, kvd_offset) + kvd_len > bytes.len) return error.InvalidKtx2;
    const level_index = bytes[header_size..levels_end];
    for (0..level_count) |i| {
        const entry = level_index[i * level_entry_size ..];
        const offset = std.mem.readInt(u64, entry[0..8], .little);
        const len = std.mem.readInt(u64, entry[8..16], .little);
        if (offset > bytes.len or len > bytes.len - offset) return error.InvalidKtx2;
    }
    return .{
        .desc = .{ .format = @fromBackingInt(@intCast(h[0])), .width = h[2], .height = h[3] },
        .level_count = level_count,
        .bytes = bytes,
        .kvd = bytes[kvd_offset..][0..kvd_len],
        .level_index = level_index,
    };
}

test "KTX2 round trip with key/value data and level alignment" {
    var base: [64]u8 = undefined;
    for (&base, 0..) |*b, i| b.* = @intCast(i);
    const blocks: [4][4]u8 = @splat(.{ 0xAA, 0xBB, 0xCC, 0xDD });
    const small: [16]u8 = @bitCast(blocks);
    const levels = [_][]const u8{ &base, &small };
    const entries = [_]KeyValue{ .{ .key = "KTXwriter", .value = "Kestrel\x00" }, .{ .key = "KestrelCache", .value = "abc" } };
    const desc: Description = .{ .format = .bc7_srgb_block, .width = 7, .height = 5 };
    var buffer: [1024]u8 = undefined;
    const size = encodedSize(desc, &.{ 64, 16 }, &entries);
    encode(buffer[0..size], desc, &levels, &entries);
    const parsed = try parse(buffer[0..size]);
    try std.testing.expectEqual(VkFormat.bc7_srgb_block, parsed.desc.format);
    try std.testing.expectEqual(@as(u32, 7), parsed.desc.width);
    try std.testing.expectEqual(@as(u32, 2), parsed.level_count);
    try std.testing.expectEqualSlices(u8, &base, parsed.level(0));
    try std.testing.expectEqualSlices(u8, &small, parsed.level(1));
    try std.testing.expectEqualStrings("abc", parsed.value("KestrelCache").?);
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.value("missing"));
    // Levels are 16-byte aligned for block formats; the smallest level comes first.
    const level0_offset = std.mem.readInt(u64, buffer[header_size..][0..8], .little);
    const level1_offset = std.mem.readInt(u64, buffer[header_size + 24 ..][0..8], .little);
    try std.testing.expectEqual(@as(u64, 0), level0_offset % 16);
    try std.testing.expect(level1_offset < level0_offset);
    // DFD: BC7 model, sRGB transfer, 4x4 blocks, 16 bytes per block.
    const dfd_offset = std.mem.readInt(u32, buffer[48..52], .little);
    const word3 = std.mem.readInt(u32, buffer[dfd_offset + 12 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 134 | (1 << 8) | (2 << 16)), word3);

    // Truncation anywhere is rejected or yields in-bounds levels only.
    for (0..size) |cut| _ = parse(buffer[0..cut]) catch continue;
    var bad = buffer;
    bad[0] = 0;
    try std.testing.expectError(error.InvalidKtx2, parse(bad[0..size]));
}
