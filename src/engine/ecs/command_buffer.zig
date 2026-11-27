//! Deferred structural changes. Commands are appended to a fixed byte buffer
//! during a phase and applied in recording order by `World.applyCommands`.
//! Recording never allocates. One buffer must be recorded by one thread at a
//! time; use one buffer per job/worker for parallel recording (entity id
//! reservation itself is thread-safe).

const std = @import("std");
const Entity = @import("entity.zig").Entity;

pub const RecordError = error{ CommandBufferFull, OutOfEntities };

pub const Op = enum(u8) { create, spawn, destroy, add, remove };

const Header = extern struct {
    op: Op,
    reserved: u8 = 0,
    component: u16 = 0,
    entity: Entity,
    /// Payload bytes that follow this header.
    size: u32 = 0,
};

const SpawnEntry = extern struct {
    component: u16,
    reserved: u16 = 0,
    size: u32,
};

pub const SpawnIterator = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub const Item = struct { component: u16, bytes: []const u8 };

    pub fn next(self: *SpawnIterator) ?Item {
        if (self.offset >= self.bytes.len) return null;
        const entry = std.mem.bytesToValue(SpawnEntry, self.bytes[self.offset..][0..@sizeOf(SpawnEntry)]);
        const start = self.offset + @sizeOf(SpawnEntry);
        self.offset = start + entry.size;
        return .{ .component = entry.component, .bytes = self.bytes[start..][0..entry.size] };
    }
};

pub fn CommandBuffer(comptime W: type) type {
    return struct {
        const Self = @This();
        const Registry = W.Registry;

        world: *W,
        bytes: []u8,
        len: usize = 0,
        count: u32 = 0,

        pub fn init(world: *W, allocator: std.mem.Allocator, capacity: usize) error{OutOfMemory}!Self {
            return .{ .world = world, .bytes = try allocator.alloc(u8, capacity) };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.bytes);
            self.* = undefined;
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
            self.count = 0;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }

        fn reserveBytes(self: *Self, n: usize) RecordError![]u8 {
            if (self.bytes.len - self.len < n) return error.CommandBufferFull;
            const out = self.bytes[self.len..][0..n];
            self.len += n;
            return out;
        }

        fn writeHeader(self: *Self, header: Header, payload: []const u8) RecordError!void {
            const out = try self.reserveBytes(@sizeOf(Header) + payload.len);
            @memcpy(out[0..@sizeOf(Header)], std.mem.asBytes(&header));
            @memcpy(out[@sizeOf(Header)..], payload);
            self.count += 1;
        }

        /// Reserves an entity now; it becomes alive (with no components) when applied.
        pub fn create(self: *Self) RecordError!Entity {
            const e = try self.world.reserve();
            errdefer _ = self.world.destroy(e);
            try self.writeHeader(.{ .op = .create, .entity = e }, &.{});
            return e;
        }

        /// Reserves an entity now; it is placed directly into the archetype of
        /// `values` (a tuple of component values) when applied.
        pub fn spawn(self: *Self, values: anytype) RecordError!Entity {
            comptime var payload_size: usize = 0;
            inline for (values) |value| payload_size += @sizeOf(SpawnEntry) + @sizeOf(@TypeOf(value));
            const e = try self.world.reserve();
            errdefer _ = self.world.destroy(e);
            const total = @sizeOf(Header) + payload_size;
            if (self.bytes.len - self.len < total) return error.CommandBufferFull;
            const header: Header = .{ .op = .spawn, .entity = e, .size = payload_size };
            const out = try self.reserveBytes(total);
            @memcpy(out[0..@sizeOf(Header)], std.mem.asBytes(&header));
            var offset: usize = @sizeOf(Header);
            inline for (values) |value| {
                const T = @TypeOf(value);
                const entry: SpawnEntry = .{ .component = comptime Registry.id(T), .size = @sizeOf(T) };
                @memcpy(out[offset..][0..@sizeOf(SpawnEntry)], std.mem.asBytes(&entry));
                offset += @sizeOf(SpawnEntry);
                @memcpy(out[offset..][0..@sizeOf(T)], std.mem.asBytes(&value));
                offset += @sizeOf(T);
            }
            self.count += 1;
            return e;
        }

        pub fn destroy(self: *Self, e: Entity) RecordError!void {
            try self.writeHeader(.{ .op = .destroy, .entity = e }, &.{});
        }

        /// Adds the component, or overwrites it if the entity already has it.
        pub fn add(self: *Self, e: Entity, value: anytype) RecordError!void {
            const T = @TypeOf(value);
            try self.writeHeader(.{ .op = .add, .entity = e, .component = comptime Registry.id(T), .size = @sizeOf(T) }, std.mem.asBytes(&value));
        }

        pub fn remove(self: *Self, e: Entity, comptime T: type) RecordError!void {
            try self.writeHeader(.{ .op = .remove, .entity = e, .component = comptime Registry.id(T) }, &.{});
        }

        /// Applies every command in recording order, then clears the buffer.
        /// Commands that target dead entities are skipped (counted in stats).
        pub fn applyTo(self: *Self, world: *W) @import("world.zig").Error!void {
            var offset: usize = 0;
            defer self.clear();
            while (offset < self.len) {
                const header = std.mem.bytesToValue(Header, self.bytes[offset..][0..@sizeOf(Header)]);
                const payload = self.bytes[offset + @sizeOf(Header) ..][0..header.size];
                offset += @sizeOf(Header) + header.size;
                switch (header.op) {
                    .create => try world.applyCreate(header.entity),
                    .spawn => try world.applySpawn(header.entity, payload),
                    .destroy => world.applyDestroy(header.entity),
                    .add => try world.applyAdd(header.entity, header.component, payload),
                    .remove => try world.applyRemove(header.entity, header.component),
                }
            }
        }
    };
}
