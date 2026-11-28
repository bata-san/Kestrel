//! Asset loading (CPU side): glTF 2.0 and FBX scenes, PNG / JPEG images and
//! texture cooking (BC7 / BC5 with a KTX2 disk cache).
//! Depends only on `platform` and `core`. Output is GPU-independent.

const std = @import("std");

pub const gltf = @import("gltf/root.zig");
pub const fbx = @import("fbx/root.zig");
pub const image = @import("image/root.zig");
pub const texture = @import("texture.zig");
pub const cook = @import("cook/root.zig");

const c_alloc = @import("c_alloc.zig");
const Arena = @import("core").memory.Arena;

/// Options shared by `loadScene`; converted to each format's own options.
pub const SceneOptions = struct {
    load_images: bool = true,
    generate_mips: bool = true,
    scheduler: ?*@import("core").jobs.Scheduler = null,
    compress: texture.Compression = .none,
    max_texture_size: u32 = 2048,
    cache_dir: ?[]const u8 = null,
    /// FBX only: directories searched for texture files by name.
    texture_search_dirs: []const []const u8 = &.{},
    /// FBX only: omit instances belonging to a named layer of a composed scene.
    fbx_exclude_node_prefix: ?[]const u8 = null,
};

pub const SceneFormat = enum { gltf, fbx };

/// Format of a scene file by extension (.gltf / .glb / .fbx), or null.
pub fn sceneFormat(path: []const u8) ?SceneFormat {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".fbx")) return .fbx;
    if (std.ascii.eqlIgnoreCase(ext, ".gltf") or std.ascii.eqlIgnoreCase(ext, ".glb")) return .gltf;
    return null;
}

/// Load a glTF or FBX scene, chosen by file extension.
pub fn loadScene(out: *Arena, path: []const u8, options: SceneOptions) !gltf.Scene {
    const zone = @import("core").profiler.zoneAt("Asset load", @src());
    defer zone.end();
    const format = sceneFormat(path) orelse return error.UnsupportedSceneFormat;
    switch (format) {
        .gltf => return gltf.loadFile(out, path, .{
            .load_images = options.load_images,
            .generate_mips = options.generate_mips,
            .scheduler = options.scheduler,
            .compress = options.compress,
            .max_texture_size = options.max_texture_size,
            .cache_dir = options.cache_dir,
        }),
        .fbx => return fbx.loadFile(out, path, .{
            .load_images = options.load_images,
            .generate_mips = options.generate_mips,
            .scheduler = options.scheduler,
            .compress = options.compress,
            .max_texture_size = options.max_texture_size,
            .cache_dir = options.cache_dir,
            .texture_search_dirs = options.texture_search_dirs,
            .exclude_node_prefix = options.fbx_exclude_node_prefix,
        }),
    }
}

test {
    _ = c_alloc;
    _ = gltf;
    _ = fbx;
    _ = image;
    _ = texture;
    _ = cook;
}

test "scene format by extension" {
    try std.testing.expectEqual(SceneFormat.fbx, sceneFormat("a/b/Scene.FBX").?);
    try std.testing.expectEqual(SceneFormat.gltf, sceneFormat("x.glb").?);
    try std.testing.expectEqual(SceneFormat.gltf, sceneFormat("x.gltf").?);
    try std.testing.expect(sceneFormat("x.obj") == null);
}
