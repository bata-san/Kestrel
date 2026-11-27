//! Allocator bridge for the vendored C libraries (stb_image, MikkTSpace).
//!
//! The C side calls `kestrel_c_malloc` / `kestrel_c_realloc` / `kestrel_c_free`
//! through `src/platform/third_party/libc-shim`. Allocations go to the arena
//! installed on the calling thread with `begin`. `free` is a no-op: the caller
//! releases everything by resetting the arena to a mark after the C call.

const std = @import("std");
const core = @import("core");

const Arena = core.memory.Arena;

/// Each block stores its size in front of the payload so realloc can copy.
const header_size = 16;

threadlocal var current: ?*Arena = null;

pub const Scope = struct {
    previous: ?*Arena,

    pub fn end(self: Scope) void {
        current = self.previous;
    }
};

/// Route C allocations on this thread to `arena` until `Scope.end`.
pub fn begin(arena: *Arena) Scope {
    const scope: Scope = .{ .previous = current };
    current = arena;
    return scope;
}

fn blockSize(payload: [*]u8) *usize {
    return @ptrCast(@alignCast(payload - header_size));
}

export fn kestrel_c_malloc(size: usize) ?*anyopaque {
    const arena = current orelse return null;
    const total = std.math.add(usize, size, header_size) catch return null;
    const bytes = arena.alloc(total, 16) catch return null;
    const payload = bytes.ptr + header_size;
    blockSize(payload).* = size;
    return payload;
}

export fn kestrel_c_realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque {
    const old_ptr = ptr orelse return kestrel_c_malloc(size);
    const arena = current orelse return null;
    const payload: [*]u8 = @ptrCast(old_ptr);
    const old_size = blockSize(payload).*;
    const block = (payload - header_size)[0 .. header_size + old_size];
    const new_total = std.math.add(usize, size, header_size) catch return null;
    // The arena grows its most recent allocation in place.
    if (arena.allocator().resize(block, new_total)) {
        blockSize(payload).* = size;
        return payload;
    }
    const fresh: [*]u8 = @ptrCast(kestrel_c_malloc(size) orelse return null);
    @memcpy(fresh[0..@min(size, old_size)], payload[0..@min(size, old_size)]);
    return fresh;
}

export fn kestrel_c_free(ptr: ?*anyopaque) void {
    _ = ptr;
}

export fn kestrel_c_acos(x: f64) f64 {
    return std.math.acos(x);
}

test "C allocations come from the installed arena and realloc keeps contents" {
    var arena = try Arena.init(Arena.commit_unit * 4);
    defer arena.deinit() catch unreachable;
    try std.testing.expectEqual(@as(?*anyopaque, null), kestrel_c_malloc(8));
    const scope = begin(&arena);
    defer scope.end();

    const a: [*]u8 = @ptrCast(kestrel_c_malloc(4).?);
    @memcpy(a[0..4], "abcd");
    const used = arena.stats().used;
    // Growing the most recent block stays in place.
    const grown: [*]u8 = @ptrCast(kestrel_c_realloc(a, 64).?);
    try std.testing.expectEqual(a, grown);
    try std.testing.expectEqual(used + 60, arena.stats().used);
    const b: [*]u8 = @ptrCast(kestrel_c_malloc(4).?);
    // Not the tail any more: realloc copies.
    const moved: [*]u8 = @ptrCast(kestrel_c_realloc(grown, 128).?);
    try std.testing.expect(moved != grown);
    try std.testing.expectEqualStrings("abcd", moved[0..4]);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(b) % 16);
    kestrel_c_free(moved);
}
