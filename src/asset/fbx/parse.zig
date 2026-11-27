//! ufbx entry: parse FBX bytes into a `ufbx_scene` whose memory lives in Kestrel arenas,
//! normalized to meters, +Y up, right-handed (`core.math` conventions).

const std = @import("std");
const core = @import("core");
pub const c = @import("ufbx_c");

comptime {
    _ = @import("libc.zig");
}

const Arena = core.memory.Arena;

pub const Error = error{ InvalidFbx, OutOfMemory, FileTooLarge };

/// ufbx allocator callbacks backed by an arena. `free` is a no-op: the owner
/// resets the arena. Reallocating the most recent block grows it in place.
fn arenaAlloc(user: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    const arena: *Arena = @ptrCast(@alignCast(user.?));
    const bytes = arena.alloc(@max(size, 1), 16) catch return null;
    return bytes.ptr;
}

fn arenaRealloc(user: ?*anyopaque, old_ptr: ?*anyopaque, old_size: usize, new_size: usize) callconv(.c) ?*anyopaque {
    const arena: *Arena = @ptrCast(@alignCast(user.?));
    const old: [*]u8 = @ptrCast(old_ptr orelse return arenaAlloc(user, new_size));
    if (arena.allocator().resize(old[0..old_size], new_size)) return old;
    const fresh: [*]u8 = @ptrCast(arenaAlloc(user, new_size) orelse return null);
    const keep = @min(old_size, new_size);
    @memcpy(fresh[0..keep], old[0..keep]);
    return fresh;
}

fn arenaFree(_: ?*anyopaque, _: ?*anyopaque, _: usize) callconv(.c) void {}

fn allocatorOpts(arena: *Arena) c.ufbx_allocator_opts {
    var opts = std.mem.zeroes(c.ufbx_allocator_opts);
    opts.allocator.alloc_fn = arenaAlloc;
    opts.allocator.realloc_fn = arenaRealloc;
    opts.allocator.free_fn = arenaFree;
    opts.allocator.user = arena;
    return opts;
}

pub const Parsed = struct {
    scene: *c.ufbx_scene,
};

/// Error text of the last failed `parse` on this thread (empty if none).
threadlocal var last_error: [256]u8 = undefined;
threadlocal var last_error_len: usize = 0;

pub fn lastError() []const u8 {
    return last_error[0..last_error_len];
}

/// Parse `bytes` (binary or ASCII FBX). The scene lives in `result`; ufbx's
/// temporary memory comes from `temp`, which the caller may reset afterwards.
pub fn parse(result: *Arena, temp: *Arena, bytes: []const u8, filename: []const u8) Error!*c.ufbx_scene {
    var opts = std.mem.zeroes(c.ufbx_load_opts);
    opts.temp_allocator = allocatorOpts(temp);
    opts.result_allocator = allocatorOpts(result);
    opts.ignore_animation = true;
    opts.ignore_embedded = true;
    opts.generate_missing_normals = true;
    opts.target_axes = c.ufbx_axes_right_handed_y_up;
    opts.target_unit_meters = 1.0;
    // Scale vertex data too, so mesh-local coordinates are meters as well.
    opts.space_conversion = c.UFBX_SPACE_CONVERSION_MODIFY_GEOMETRY;
    // Keep geometric transforms (pivots) out of the mesh so instances can share
    // it; `ufbx_node.geometry_to_world` includes them.
    opts.geometry_transform_handling = c.UFBX_GEOMETRY_TRANSFORM_HANDLING_PRESERVE;
    // Cameras and lights look down local -Z with +Y up, like glTF.
    opts.target_camera_axes = c.ufbx_axes_right_handed_y_up;
    opts.target_light_axes = c.ufbx_axes_right_handed_y_up;
    opts.filename = .{ .data = filename.ptr, .length = filename.len };
    opts.file_size_estimate = bytes.len;

    var err: c.ufbx_error = undefined;
    const scene = c.ufbx_load_memory(bytes.ptr, bytes.len, &opts, &err);
    if (scene == null) {
        last_error_len = c.ufbx_format_error(&last_error, last_error.len, &err);
        if (err.type == c.UFBX_ERROR_OUT_OF_MEMORY or err.type == c.UFBX_ERROR_MEMORY_LIMIT or
            err.type == c.UFBX_ERROR_ALLOCATION_LIMIT) return error.OutOfMemory;
        return error.InvalidFbx;
    }
    last_error_len = 0;
    return scene.?;
}

/// A ufbx `*_list` as a slice. Element lists hold C pointers that ufbx guarantees non-null.
pub fn slice(list: anytype) []const std.meta.Child(@TypeOf(list.data)) {
    if (list.count == 0) return &.{};
    return list.data[0..list.count];
}

pub fn string(s: c.ufbx_string) []const u8 {
    if (s.length == 0) return "";
    return s.data[0..s.length];
}
