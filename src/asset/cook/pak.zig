//! Versioned, little-endian, mmap-friendly archive. No native struct padding
//! or pointers on disk. The reader uses borrowed byte slices and allocates nothing.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const Digest = [32]u8;
pub const Guid = [16]u8;
pub const version: u32 = 1;
pub const header_size: usize = 80;
pub const entry_size: usize = 80;
pub const alignment: usize = 16;
const magic = "KESTPAK\x00";

pub const Kind = enum(u32) { scene = 1, texture = 2, blob = 3 };
pub const Input = struct { name: []const u8, kind: Kind, bytes: []const u8 };

pub fn hash(bytes: []const u8) Digest {
    var digest: Digest = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

pub fn assetGuid(name: []const u8, digest: Digest) Guid {
    var h = Sha256.init(.{});
    h.update("kestrel-asset-guid-v1\x00");
    h.update(name);
    h.update(&.{0});
    h.update(&digest);
    var full: Digest = undefined;
    h.final(&full);
    return full[0..16].*;
}

// Cache keys are length-prefixed to avoid ambiguity between dependencies.
pub fn cookKey(version_bytes: []const u8, settings: []const u8, dependencies: []const Digest) Digest {
    var h = Sha256.init(.{});
    h.update("kestrel-cook-key-v1\x00");
    var size: [8]u8 = undefined;
    std.mem.writeInt(u64, &size, version_bytes.len, .little);
    h.update(&size);
    h.update(version_bytes);
    std.mem.writeInt(u64, &size, settings.len, .little);
    h.update(&size);
    h.update(settings);
    std.mem.writeInt(u64, &size, dependencies.len, .little);
    h.update(&size);
    for (dependencies) |digest| h.update(&digest);
    var result: Digest = undefined;
    h.final(&result);
    return result;
}

fn add(a: usize, b: usize) !usize {
    const result = @addWithOverflow(a, b);
    if (result[1] != 0) return error.ArchiveTooLarge;
    return result[0];
}
fn mul(a: usize, b: usize) !usize {
    const result = @mulWithOverflow(a, b);
    if (result[1] != 0) return error.ArchiveTooLarge;
    return result[0];
}
fn aligned(n: usize) !usize {
    return (try add(n, alignment - 1)) & ~@as(usize, alignment - 1);
}
fn usizeFrom(n: u64) !usize {
    return std.math.cast(usize, n) orelse error.ArchiveTooLarge;
}
fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
fn get(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}
fn validName(name: []const u8) bool {
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |c| if (c == 0 or c == '\\' or c == ':' or c < 32) return false;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn less(inputs: []const Input, a: usize, b: usize) bool {
    return std.mem.order(u8, inputs[a].name, inputs[b].name) == .lt;
}

pub fn build(allocator: std.mem.Allocator, inputs: []const Input) ![]u8 {
    if (inputs.len > std.math.maxInt(u32)) return error.ArchiveTooLarge;
    const indices = try allocator.alloc(usize, inputs.len);
    defer allocator.free(indices);
    var toc_size = try mul(inputs.len, entry_size);
    for (inputs, indices, 0..) |input, *index, i| {
        if (!validName(input.name)) return error.InvalidAssetName;
        index.* = i;
        toc_size = try add(toc_size, input.name.len);
    }
    if (toc_size > std.math.maxInt(u32)) return error.ArchiveTooLarge;
    std.mem.sortUnstable(usize, indices, inputs, less);
    for (indices, 0..) |index, i| {
        if (i != 0 and std.mem.eql(u8, inputs[indices[i - 1]].name, inputs[index].name)) return error.DuplicateAsset;
    }

    const toc_end = try add(header_size, toc_size);
    var size = try aligned(toc_end);
    for (indices) |index| {
        size = try aligned(size);
        size = try add(size, inputs[index].bytes.len);
    }

    const bytes = try allocator.alloc(u8, size);
    errdefer allocator.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..8], magic);
    put(u32, bytes, 8, version);
    put(u32, bytes, 12, @intCast(inputs.len));
    put(u64, bytes, 16, header_size);
    put(u64, bytes, 24, toc_size);
    put(u64, bytes, 32, size);

    var name_cursor = inputs.len * entry_size;
    var data_cursor = try aligned(toc_end);
    for (indices, 0..) |index, i| {
        const input = inputs[index];
        const entry = bytes[header_size + i * entry_size ..][0..entry_size];
        data_cursor = try aligned(data_cursor);
        const digest = hash(input.bytes);
        const guid = assetGuid(input.name, digest);
        @memcpy(entry[0..16], &guid);
        put(u64, entry, 16, data_cursor);
        put(u64, entry, 24, input.bytes.len);
        @memcpy(entry[32..64], &digest);
        put(u32, entry, 64, @intFromEnum(input.kind));
        put(u32, entry, 68, @intCast(name_cursor));
        put(u32, entry, 72, @intCast(input.name.len));
        @memcpy(bytes[header_size + name_cursor ..][0..input.name.len], input.name);
        @memcpy(bytes[data_cursor..][0..input.bytes.len], input.bytes);
        name_cursor += input.name.len;
        data_cursor += input.bytes.len;
    }
    const toc_digest = hash(bytes[header_size..toc_end]);
    @memcpy(bytes[40..72], &toc_digest);
    return bytes;
}

pub const Entry = struct {
    guid: Guid,
    name: []const u8,
    kind: Kind,
    offset: usize,
    size: usize,
    digest: Digest,
};

pub const View = struct {
    bytes: []const u8,
    toc: []const u8,
    count: usize,

    pub fn open(bytes: []const u8) !View {
        if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..8], magic)) return error.InvalidArchive;
        if (get(u32, bytes, 8) != version) return error.UnsupportedArchiveVersion;
        if (get(u64, bytes, 16) != header_size or get(u64, bytes, 32) != bytes.len or get(u64, bytes, 72) != 0) return error.InvalidArchive;
        const count: usize = get(u32, bytes, 12);
        const fixed = try mul(count, entry_size);
        const toc_size = try usizeFrom(get(u64, bytes, 24));
        if (toc_size < fixed or toc_size > bytes.len - header_size) return error.InvalidArchive;
        const toc = bytes[header_size..][0..toc_size];
        const actual = hash(toc);
        if (!std.mem.eql(u8, &actual, bytes[40..72])) return error.TocHashMismatch;
        const self: View = .{ .bytes = bytes, .toc = toc, .count = count };
        var name_cursor = fixed;
        var data_cursor = try aligned(header_size + toc_size);
        var previous: ?[]const u8 = null;
        for (0..count) |i| {
            const raw = toc[i * entry_size ..][0..entry_size];
            if (get(u32, raw, 68) != name_cursor) return error.InvalidArchive;
            const value = try self.entry(i);
            if (previous) |name| {
                if (std.mem.order(u8, name, value.name) != .lt) return error.InvalidArchive;
            }
            previous = value.name;
            data_cursor = try aligned(data_cursor);
            if (value.offset != data_cursor) return error.InvalidArchive;
            const guid = assetGuid(value.name, value.digest);
            if (!std.mem.eql(u8, &guid, &value.guid)) return error.InvalidArchive;
            name_cursor = try add(name_cursor, value.name.len);
            data_cursor = try add(data_cursor, value.size);
        }
        if (name_cursor != toc.len or data_cursor != bytes.len) return error.InvalidArchive;
        return self;
    }

    pub fn entry(self: View, i: usize) !Entry {
        if (i >= self.count) return error.InvalidEntry;
        const raw = self.toc[i * entry_size ..][0..entry_size];
        const kind: Kind = switch (get(u32, raw, 64)) {
            1 => .scene,
            2 => .texture,
            3 => .blob,
            else => return error.InvalidArchive,
        };
        const offset = try usizeFrom(get(u64, raw, 16));
        const size = try usizeFrom(get(u64, raw, 24));
        const name_offset: usize = get(u32, raw, 68);
        const name_len: usize = get(u32, raw, 72);
        if (get(u32, raw, 76) != 0 or name_offset < self.count * entry_size or name_offset > self.toc.len or name_len > self.toc.len - name_offset or
            offset % alignment != 0 or offset > self.bytes.len or size > self.bytes.len - offset) return error.InvalidArchive;
        const name = self.toc[name_offset..][0..name_len];
        if (!validName(name)) return error.InvalidAssetName;
        return .{ .guid = raw[0..16].*, .name = name, .kind = kind, .offset = offset, .size = size, .digest = raw[32..64].* };
    }

    pub fn find(self: View, name: []const u8) !?Entry {
        var lo: usize = 0;
        var hi = self.count;
        while (lo < hi) {
            const middle = lo + (hi - lo) / 2;
            const value = try self.entry(middle);
            switch (std.mem.order(u8, value.name, name)) {
                .eq => return value,
                .lt => lo = middle + 1,
                .gt => hi = middle,
            }
        }
        return null;
    }

    pub fn data(self: View, value: Entry) ![]const u8 {
        if (value.offset > self.bytes.len or value.size > self.bytes.len - value.offset) return error.InvalidEntry;
        return self.bytes[value.offset..][0..value.size];
    }

    pub fn verify(self: View) !void {
        for (0..self.count) |i| {
            const value = try self.entry(i);
            const digest = hash(try self.data(value));
            if (!std.mem.eql(u8, &digest, &value.digest)) return error.AssetHashMismatch;
        }
    }
};

test "archive round trip, stable sorted directory and aligned offsets" {
    const a = [_]Input{
        .{ .name = "scenes/main", .kind = .scene, .bytes = "mesh and texture payload" },
        .{ .name = "images/a", .kind = .texture, .bytes = "rgba" },
        .{ .name = "empty", .kind = .blob, .bytes = "" },
    };
    const bytes = try build(std.testing.allocator, &a);
    defer std.testing.allocator.free(bytes);
    const view = try View.open(bytes);
    try view.verify();
    try std.testing.expectEqual(@as(usize, 3), view.count);
    try std.testing.expectEqualStrings("empty", (try view.entry(0)).name);
    const scene = (try view.find("scenes/main")).?;
    try std.testing.expectEqual(@as(usize, 0), scene.offset % alignment);
    try std.testing.expectEqualStrings(a[0].bytes, try view.data(scene));
    try std.testing.expect((try view.find("not-present")) == null);
    const reversed = [_]Input{ a[2], a[1], a[0] };
    const bytes2 = try build(std.testing.allocator, &reversed);
    defer std.testing.allocator.free(bytes2);
    try std.testing.expectEqualSlices(u8, bytes, bytes2);
}

test "corrupt toc, payload, version, lengths and names" {
    const input = [_]Input{.{ .name = "scene", .kind = .scene, .bytes = "payload" }};
    const bytes = try build(std.testing.allocator, &input);
    defer std.testing.allocator.free(bytes);
    const view = try View.open(bytes);
    const offset = (try view.entry(0)).offset;
    bytes[offset] ^= 1;
    try std.testing.expectError(error.AssetHashMismatch, (try View.open(bytes)).verify());
    bytes[offset] ^= 1;
    bytes[header_size] ^= 1;
    try std.testing.expectError(error.TocHashMismatch, View.open(bytes));
    bytes[header_size] ^= 1;
    bytes[8] = 2;
    try std.testing.expectError(error.UnsupportedArchiveVersion, View.open(bytes));
    bytes[8] = 1;
    try std.testing.expectError(error.InvalidArchive, View.open(bytes[0 .. bytes.len - 1]));
    try std.testing.expectError(error.InvalidAssetName, build(std.testing.allocator, &.{.{ .name = "../secret", .kind = .blob, .bytes = "" }}));
    try std.testing.expectError(error.DuplicateAsset, build(std.testing.allocator, &.{ input[0], input[0] }));
    // Attack with a recomputed TOC digest must still fail structural validation.
    put(u64, bytes, header_size + 16, 0);
    const toc = bytes[header_size..][0..try usizeFrom(get(u64, bytes, 24))];
    const digest = hash(toc);
    @memcpy(bytes[40..72], &digest);
    try std.testing.expectError(error.InvalidArchive, View.open(bytes));
}

test "empty pack and cache key includes version, settings and dependencies" {
    const bytes = try build(std.testing.allocator, &.{});
    defer std.testing.allocator.free(bytes);
    try (try View.open(bytes)).verify();
    const a = hash("a");
    const b = hash("b");
    const key = cookKey("1", "bc7", &.{ a, b });
    try std.testing.expectEqual(key, cookKey("1", "bc7", &.{ a, b }));
    try std.testing.expect(!std.mem.eql(u8, &key, &cookKey("1", "bc5", &.{ a, b })));
    try std.testing.expect(!std.mem.eql(u8, &key, &cookKey("2", "bc7", &.{ a, b })));
    try std.testing.expect(!std.mem.eql(u8, &key, &cookKey("1", "bc7", &.{ a, a })));
}
