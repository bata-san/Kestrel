//! Comptime component registry: every component type gets a dense id, and the
//! size / alignment / kind of each component is known at compile time.

const std = @import("std");

/// Upper bound on component alignment. Chunks are aligned to this.
pub const max_component_align = 64;

/// Marks write access in a query spec: `.{ Position, ecs.Write(Velocity) }`.
/// Plain types are read-only.
pub fn Write(comptime T: type) type {
    return struct {
        pub const ecs_write_target = T;
    };
}

/// Shared components opt in with `pub const ecs_shared = true;` on the type.
/// Their value is stored once per archetype (and therefore once per chunk) and
/// is part of the archetype key.
pub fn isShared(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(T, "ecs_shared") and T.ecs_shared,
        else => false,
    };
}

pub const Kind = enum(u8) {
    /// Stored per entity in a chunk column.
    data,
    /// Zero-sized marker. Only affects the archetype key.
    tag,
    /// One value per archetype, part of the archetype key.
    shared,
};

pub const ComponentInfo = struct {
    size: u32,
    alignment: u32,
    kind: Kind,
    /// Byte offset inside the archetype's shared block (shared components only).
    shared_offset: u32,
};

pub fn Mask(comptime words: usize) type {
    return extern struct {
        w: [words]u64 = [_]u64{0} ** words,

        const Self = @This();
        pub const empty: Self = .{};

        pub fn set(self: *Self, bit: usize) void {
            self.w[bit / 64] |= @as(u64, 1) << @intCast(bit % 64);
        }

        pub fn unset(self: *Self, bit: usize) void {
            self.w[bit / 64] &= ~(@as(u64, 1) << @intCast(bit % 64));
        }

        pub fn with(self: Self, bit: usize) Self {
            var out = self;
            out.set(bit);
            return out;
        }

        pub fn without(self: Self, bit: usize) Self {
            var out = self;
            out.unset(bit);
            return out;
        }

        pub fn has(self: Self, bit: usize) bool {
            return (self.w[bit / 64] >> @intCast(bit % 64)) & 1 != 0;
        }

        pub fn containsAll(self: Self, other: Self) bool {
            for (self.w, other.w) |a, b| if (a & b != b) return false;
            return true;
        }

        pub fn intersects(self: Self, other: Self) bool {
            for (self.w, other.w) |a, b| if (a & b != 0) return true;
            return false;
        }

        pub fn eql(self: Self, other: Self) bool {
            for (self.w, other.w) |a, b| if (a != b) return false;
            return true;
        }

        pub fn merge(self: Self, other: Self) Self {
            var out = self;
            for (&out.w, other.w) |*a, b| a.* |= b;
            return out;
        }

        pub fn isEmpty(self: Self) bool {
            for (self.w) |a| if (a != 0) return false;
            return true;
        }
    };
}

pub fn Registry(comptime types: []const type) type {
    @setEvalBranchQuota(100_000);
    if (types.len > std.math.maxInt(u16)) @compileError("too many component types");
    for (types, 0..) |T, i| {
        for (types[0..i]) |U| {
            if (T == U) @compileError("component registered twice: " ++ @typeName(T));
        }
        if (@alignOf(T) > max_component_align) @compileError("component alignment above 64: " ++ @typeName(T));
        if (isWrite(T)) @compileError("register the component type, not Write(T)");
    }

    return struct {
        pub const component_types = types;
        pub const count: usize = types.len;
        pub const mask_words: usize = @max(1, (types.len + 63) / 64);
        pub const ComponentMask = Mask(mask_words);

        const layout = computeLayout();
        pub const infos: [count]ComponentInfo = layout.infos;
        /// Bytes of the per-archetype shared block (all shared components).
        pub const shared_block_size: usize = layout.shared_size;

        fn computeLayout() struct { infos: [count]ComponentInfo, shared_size: usize } {
            var out: [count]ComponentInfo = undefined;
            var shared_size: usize = 0;
            for (types, 0..) |T, i| {
                const size = @sizeOf(T);
                const kind: Kind = if (size == 0) .tag else if (isShared(T)) .shared else .data;
                var shared_offset: usize = 0;
                if (kind == .shared) {
                    shared_offset = std.mem.alignForward(usize, shared_size, @alignOf(T));
                    shared_size = shared_offset + size;
                }
                out[i] = .{
                    .size = size,
                    .alignment = @alignOf(T),
                    .kind = kind,
                    .shared_offset = shared_offset,
                };
            }
            return .{ .infos = out, .shared_size = shared_size };
        }

        pub fn id(comptime T: type) u16 {
            inline for (types, 0..) |U, i| {
                if (U == T) return i;
            }
            @compileError("component not registered in this world: " ++ @typeName(T));
        }

        pub fn info(comptime T: type) ComponentInfo {
            return infos[id(T)];
        }

        /// Mask of a tuple of component types. `Write(T)` entries count as `T`.
        pub fn maskOf(comptime list: anytype) ComponentMask {
            var m: ComponentMask = .{};
            inline for (list) |Entry| m.set(id(Unwrap(Entry)));
            return m;
        }
    };
}

/// Strips a `Write(T)` wrapper.
pub fn Unwrap(comptime Entry: type) type {
    if (@typeInfo(Entry) == .@"struct" and @hasDecl(Entry, "ecs_write_target")) return Entry.ecs_write_target;
    return Entry;
}

pub fn isWrite(comptime Entry: type) bool {
    return @typeInfo(Entry) == .@"struct" and @hasDecl(Entry, "ecs_write_target");
}

test "registry assigns dense ids and classifies components" {
    const A = extern struct { v: f32 };
    const Tag = struct {};
    const S = extern struct {
        material: u32,
        pub const ecs_shared = true;
    };
    const R = Registry(&.{ A, Tag, S });
    try std.testing.expectEqual(0, R.id(A));
    try std.testing.expectEqual(2, R.id(S));
    try std.testing.expectEqual(Kind.data, R.info(A).kind);
    try std.testing.expectEqual(Kind.tag, R.info(Tag).kind);
    try std.testing.expectEqual(Kind.shared, R.info(S).kind);
    try std.testing.expectEqual(4, R.shared_block_size);
    const m = R.maskOf(.{ A, Write(S) });
    try std.testing.expect(m.has(0) and !m.has(1) and m.has(2));
}
