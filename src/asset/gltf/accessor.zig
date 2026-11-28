//! Accessor validation and decoding to dense arrays (all component types,
//! normalized integers, byteStride, sparse substitution). Every out-of-range
//! reference returns an error instead of reading past a buffer.

const std = @import("std");
const schema = @import("schema.zig");

pub const Error = error{ InvalidAccessor, AccessorOutOfBounds, InvalidBufferView, OutOfMemory };

/// Upper bound on elements per accessor. Keeps every byte computation in range
/// and rejects absurd counts before allocating.
pub const max_count: u64 = 1 << 28;

pub const ComponentType = enum(u32) {
    i8 = 5120,
    u8 = 5121,
    i16 = 5122,
    u16 = 5123,
    u32 = 5125,
    f32 = 5126,
    _,

    pub fn size(self: ComponentType) ?u32 {
        return switch (self) {
            .i8, .u8 => 1,
            .i16, .u16 => 2,
            .u32, .f32 => 4,
            _ => null,
        };
    }
};

pub const ElementType = struct {
    /// Rows per column (components for vectors and scalars).
    rows: u32,
    columns: u32,

    pub fn parse(name: []const u8) ?ElementType {
        const table = [_]struct { []const u8, ElementType }{
            .{ "SCALAR", .{ .rows = 1, .columns = 1 } },
            .{ "VEC2", .{ .rows = 2, .columns = 1 } },
            .{ "VEC3", .{ .rows = 3, .columns = 1 } },
            .{ "VEC4", .{ .rows = 4, .columns = 1 } },
            .{ "MAT2", .{ .rows = 2, .columns = 2 } },
            .{ "MAT3", .{ .rows = 3, .columns = 3 } },
            .{ "MAT4", .{ .rows = 4, .columns = 4 } },
        };
        for (table) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
        return null;
    }

    pub fn components(self: ElementType) u32 {
        return self.rows * self.columns;
    }

    /// Byte size of one element. Matrix columns are padded to 4 bytes.
    pub fn byteSize(self: ElementType, component_size: u32) u32 {
        if (self.columns == 1) return self.rows * component_size;
        return self.columns * std.mem.alignForward(u32, self.rows * component_size, 4);
    }
};

pub const Context = struct {
    doc: *const schema.Document,
    /// Resolved data of each glTF buffer, exactly `byteLength` long.
    buffers: []const []const u8,
};

pub fn Dense(comptime T: type) type {
    return struct {
        values: []T,
        count: usize,
        components: u32,
    };
}

const Span = struct { data: []const u8, stride: usize };

/// Validate `count` elements of `element_size` bytes starting at `byte_offset` in a buffer view.
fn resolveView(ctx: Context, view_index: u32, byte_offset: u64, count: u64, element_size: u32, allow_stride: bool) Error!Span {
    if (view_index >= ctx.doc.bufferViews.len) return error.InvalidBufferView;
    const view = ctx.doc.bufferViews[view_index];
    if (view.buffer >= ctx.buffers.len) return error.InvalidBufferView;
    const buffer = ctx.buffers[view.buffer];
    const view_end = std.math.add(u64, view.byteOffset, view.byteLength) catch return error.AccessorOutOfBounds;
    if (view_end > buffer.len) return error.AccessorOutOfBounds;

    var stride: u64 = element_size;
    if (view.byteStride) |s| {
        if (!allow_stride) return error.InvalidAccessor;
        if (s < element_size) return error.InvalidAccessor;
        stride = s;
    }
    std.debug.assert(count >= 1 and count <= max_count);
    // stride <= 2^32 and count <= 2^28 cannot overflow u64.
    const span = (count - 1) * stride + element_size;
    const end = std.math.add(u64, byte_offset, span) catch return error.AccessorOutOfBounds;
    if (end > view.byteLength) return error.AccessorOutOfBounds;
    const start: usize = @intCast(view.byteOffset + byte_offset);
    return .{ .data = buffer[start..][0..@intCast(span)], .stride = @intCast(stride) };
}

fn loadFloat(bytes: []const u8, ct: ComponentType, normalized: bool) f32 {
    return switch (ct) {
        .i8 => {
            const v: f32 = @floatFromInt(@as(i8, @bitCast(bytes[0])));
            return if (normalized) @max(v / 127.0, -1.0) else v;
        },
        .u8 => {
            const v: f32 = @floatFromInt(bytes[0]);
            return if (normalized) v / 255.0 else v;
        },
        .i16 => {
            const v: f32 = @floatFromInt(std.mem.readInt(i16, bytes[0..2], .little));
            return if (normalized) @max(v / 32767.0, -1.0) else v;
        },
        .u16 => {
            const v: f32 = @floatFromInt(std.mem.readInt(u16, bytes[0..2], .little));
            return if (normalized) v / 65535.0 else v;
        },
        .u32 => @floatFromInt(std.mem.readInt(u32, bytes[0..4], .little)),
        .f32 => @bitCast(std.mem.readInt(u32, bytes[0..4], .little)),
        _ => unreachable,
    };
}

fn loadUint(bytes: []const u8, ct: ComponentType) u32 {
    return switch (ct) {
        .u8 => bytes[0],
        .u16 => std.mem.readInt(u16, bytes[0..2], .little),
        .u32 => std.mem.readInt(u32, bytes[0..4], .little),
        else => unreachable,
    };
}

fn loadElement(comptime T: type, out: []T, bytes: []const u8, ct: ComponentType, normalized: bool, rows: u32) void {
    const size = ct.size().?;
    for (out[0..rows], 0..) |*value, c| {
        const src = bytes[c * size ..];
        value.* = if (T == f32) loadFloat(src, ct, normalized) else loadUint(src, ct);
    }
}

/// Decode an accessor into a dense array of `count * components` values.
/// `T == f32` accepts SCALAR / VEC2 / VEC3 / VEC4 of every component type
/// (normalized integers map to [0, 1] or [-1, 1]). `T == u32` accepts
/// unsigned non-normalized SCALAR (indices).
pub fn read(comptime T: type, ctx: Context, allocator: std.mem.Allocator, index: u32) Error!Dense(T) {
    comptime std.debug.assert(T == f32 or T == u32);
    if (index >= ctx.doc.accessors.len) return error.InvalidAccessor;
    const acc = ctx.doc.accessors[index];
    const element = ElementType.parse(acc.type) orelse return error.InvalidAccessor;
    if (element.columns != 1) return error.InvalidAccessor;
    const ct: ComponentType = @fromBackingInt(@intCast(acc.componentType));
    const component_size = ct.size() orelse return error.InvalidAccessor;
    if (acc.normalized and (ct == .f32 or ct == .u32)) return error.InvalidAccessor;
    if (T == u32) {
        if (element.rows != 1 or acc.normalized) return error.InvalidAccessor;
        if (ct != .u8 and ct != .u16 and ct != .u32) return error.InvalidAccessor;
    }
    if (acc.count == 0 or acc.count > max_count) return error.InvalidAccessor;
    const comps = element.rows;
    if (acc.min) |m| if (m.len != comps) return error.InvalidAccessor;
    if (acc.max) |m| if (m.len != comps) return error.InvalidAccessor;

    const count: usize = @intCast(acc.count);
    const element_size = element.byteSize(component_size);
    // Validate the source range before allocating so a bogus count cannot force a large allocation.
    const span: ?Span = if (acc.bufferView) |view_index|
        try resolveView(ctx, view_index, acc.byteOffset, acc.count, element_size, true)
    else
        null;
    const values = try allocator.alloc(T, count * comps);
    if (span) |s| {
        for (0..count) |i| {
            loadElement(T, values[i * comps ..], s.data[i * s.stride ..], ct, acc.normalized, comps);
        }
    } else {
        @memset(values, 0);
    }

    if (acc.sparse) |sparse| {
        if (sparse.count == 0 or sparse.count > acc.count) return error.InvalidAccessor;
        const index_ct: ComponentType = @fromBackingInt(@intCast(sparse.indices.componentType));
        if (index_ct != .u8 and index_ct != .u16 and index_ct != .u32) return error.InvalidAccessor;
        const index_span = try resolveView(ctx, sparse.indices.bufferView, sparse.indices.byteOffset, sparse.count, index_ct.size().?, false);
        const value_span = try resolveView(ctx, sparse.values.bufferView, sparse.values.byteOffset, sparse.count, element_size, false);
        var previous: ?u32 = null;
        for (0..@intCast(sparse.count)) |k| {
            const target = loadUint(index_span.data[k * index_span.stride ..], index_ct);
            if (target >= count) return error.AccessorOutOfBounds;
            if (previous) |p| if (target <= p) return error.InvalidAccessor;
            previous = target;
            loadElement(T, values[@as(usize, target) * comps ..], value_span.data[k * value_span.stride ..], ct, acc.normalized, comps);
        }
    }
    return .{ .values = values, .count = count, .components = comps };
}

/// Element count of an accessor without decoding it.
pub fn elementCount(ctx: Context, index: u32) Error!usize {
    if (index >= ctx.doc.accessors.len) return error.InvalidAccessor;
    const c = ctx.doc.accessors[index].count;
    if (c == 0 or c > max_count) return error.InvalidAccessor;
    return @intCast(c);
}

/// Bytes of a buffer view (for images stored in a buffer).
pub fn viewBytes(ctx: Context, view_index: u32) Error![]const u8 {
    if (view_index >= ctx.doc.bufferViews.len) return error.InvalidBufferView;
    const view = ctx.doc.bufferViews[view_index];
    if (view.buffer >= ctx.buffers.len) return error.InvalidBufferView;
    const buffer = ctx.buffers[view.buffer];
    const end = std.math.add(u64, view.byteOffset, view.byteLength) catch return error.AccessorOutOfBounds;
    if (end > buffer.len) return error.AccessorOutOfBounds;
    return buffer[@intCast(view.byteOffset)..@intCast(end)];
}
