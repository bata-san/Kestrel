//! Stable GUID-based Asset Registry scanning real workspace assets on disk.

const std = @import("std");
const platform = @import("platform");

pub const AssetId = enum(u64) {
    none = 0,
    _,

    pub fn fromPath(path: []const u8) AssetId {
        var h: u64 = 0xcbf29ce484222325;
        for (path) |c| {
            const norm: u8 = if (c == '\\') '/' else std.ascii.toLower(c);
            h ^= norm;
            h *%= 0x100000001b3;
        }
        return if (h == 0) @enumFromInt(1) else @enumFromInt(h);
    }
};

pub const AssetKind = enum(u8) {
    unknown,
    scene,
    mesh,
    texture,
    shader,
    script,
    font,
    svg,

    pub fn fromPath(path: []const u8) AssetKind {
        if (std.mem.endsWith(u8, path, ".kestrel")) return .scene;
        if (std.mem.endsWith(u8, path, ".glb") or std.mem.endsWith(u8, path, ".gltf") or std.mem.endsWith(u8, path, ".fbx")) return .mesh;
        if (std.mem.endsWith(u8, path, ".dds") or std.mem.endsWith(u8, path, ".png") or std.mem.endsWith(u8, path, ".jpg")) return .texture;
        if (std.mem.endsWith(u8, path, ".slang")) return .shader;
        if (std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".dll")) return .script;
        if (std.mem.endsWith(u8, path, ".ttf") or std.mem.endsWith(u8, path, ".otf")) return .font;
        if (std.mem.endsWith(u8, path, ".svg")) return .svg;
        return .unknown;
    }

    pub fn label(self: AssetKind) []const u8 {
        return switch (self) {
            .unknown => "Asset",
            .scene => "Scene",
            .mesh => "Mesh",
            .texture => "Texture",
            .shader => "Shader",
            .script => "Script",
            .font => "Font",
            .svg => "Vector",
        };
    }
};

pub const AssetRecord = struct {
    id: AssetId = .none,
    kind: AssetKind = .unknown,
    size_bytes: u64 = 0,
    path_buf: [160]u8 = @splat(0),
    path_len: u8 = 0,

    pub fn path(self: *const AssetRecord) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

pub const AssetRegistry = struct {
    pub const capacity = 256;
    records: [capacity]AssetRecord = undefined,
    count: usize = 0,

    pub fn clear(self: *AssetRegistry) void {
        self.count = 0;
    }

    pub fn register(self: *AssetRegistry, rel_path: []const u8, size_bytes: u64) ?AssetId {
        const id = AssetId.fromPath(rel_path);
        for (self.records[0..self.count]) |*r| {
            if (r.id == id) {
                r.size_bytes = size_bytes;
                return id;
            }
        }
        if (self.count >= capacity) return null;
        var rec: AssetRecord = .{
            .id = id,
            .kind = AssetKind.fromPath(rel_path),
            .size_bytes = size_bytes,
        };
        const n = @min(rel_path.len, rec.path_buf.len);
        @memcpy(rec.path_buf[0..n], rel_path[0..n]);
        rec.path_len = @intCast(n);
        self.records[self.count] = rec;
        self.count += 1;
        return id;
    }

    pub fn find(self: *const AssetRegistry, id: AssetId) ?*const AssetRecord {
        for (self.records[0..self.count]) |*r| {
            if (r.id == id) return r;
        }
        return null;
    }

    pub fn scanDirectory(self: *AssetRegistry, dir: []const u8) void {
        const Ctx = struct {
            reg: *AssetRegistry,
            prefix: []const u8,
            fn onEntry(ctx: @This(), entry: platform.file.DirEntry) anyerror!void {
                if (entry.is_directory) return;
                if (entry.name.len > 0 and entry.name[0] == '.') return;
                var pbuf: [160]u8 = undefined;
                const full = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ ctx.prefix, entry.name }) catch return;
                _ = ctx.reg.register(full, entry.size);
            }
        };
        platform.file.forEachEntry(dir, Ctx{ .reg = self, .prefix = dir }, Ctx.onEntry) catch {};
    }
};

test "AssetRegistry deterministic GUID hashing and lookup" {
    var reg: AssetRegistry = .{};
    const id1 = reg.register("assets/scenes/main.kestrel", 1024).?;
    const id2 = reg.register("assets\\scenes\\main.kestrel", 2048).?;
    try std.testing.expectEqual(id1, id2);
    try std.testing.expectEqual(@as(usize, 1), reg.count);
    const rec = reg.find(id1).?;
    try std.testing.expectEqual(AssetKind.scene, rec.kind);
    try std.testing.expectEqual(@as(u64, 2048), rec.size_bytes);
}
