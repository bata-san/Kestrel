//! Project schema. All paths are relative to the project directory.
const std = @import("std");
pub const Compression = enum { none, bc };
pub const Config = enum { development, shipping };
pub const Cook = struct {
    max_texture_size: u32 = 2048,
    compression: Compression = .bc,
    navmesh: bool = false,
};
pub const Project = struct {
    name: []const u8,
    version: []const u8 = "0.1.0",
    startup_scene: []const u8,
    game_code: ?[]const u8 = null,
    assets: []const u8 = "assets",
    icon: ?[]const u8 = null,
    cook: Cook = .{},

    pub fn validate(self: Project) !void {
        if (self.name.len == 0 or self.name.len > 80) return error.InvalidProjectName;
        for (self.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidProjectName;
        if (self.version.len == 0 or self.cook.max_texture_size == 0 or self.cook.max_texture_size > 32768) return error.InvalidProjectSettings;
        try validatePath(self.startup_scene);
        try validatePath(self.assets);
        if (self.game_code) |path| try validatePath(path);
        if (self.icon) |path| try validatePath(path);
    }
};

fn validatePath(path: []const u8) !void {
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return error.InvalidProjectPath;
    for (path) |c| if (c == '\\' or c == ':' or c < 32) return error.InvalidProjectPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidProjectPath;
    }
}

test "project schema rejects unsafe paths and invalid settings" {
    var project: Project = .{ .name = "Game_1", .startup_scene = "scene.gltf" };
    try project.validate();
    project.startup_scene = "../scene.gltf";
    try std.testing.expectError(error.InvalidProjectPath, project.validate());
    project.startup_scene = "scene.gltf";
    project.name = "a/b";
    try std.testing.expectError(error.InvalidProjectName, project.validate());
}
