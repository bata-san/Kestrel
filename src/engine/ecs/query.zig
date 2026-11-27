//! Chunk-granular queries. A query type is specialized at compile time from
//! its component spec and filter, so the per-chunk loop is monomorphized.
//!
//!   var q = world.query(.{ Velocity, ecs.Write(Position) }, .{ .without = .{Frozen} });
//!   while (q.next()) |chunk| {
//!       for (chunk.write(Position), chunk.read(Velocity)) |*p, v| ...
//!   }
//!
//! Read and write access are part of the type (`read_mask` / `write_mask`)
//! so job dependencies can be derived from them later.

const std = @import("std");
const core = @import("core");
const registry = @import("registry.zig");
const Entity = @import("entity.zig").Entity;
const world_mod = @import("world.zig");

const Scheduler = core.jobs.Scheduler;
const chunk_align = world_mod.chunk_align;

/// Archetypes handed to one parallelFor call. Larger matches run in batches.
const parallel_batch = 64;

pub fn Query(comptime W: type, comptime spec: anytype, comptime filter: anytype) type {
    const R = W.Registry;
    const Mask = R.ComponentMask;
    const F = @TypeOf(filter);
    inline for (@typeInfo(F).@"struct".fields) |field| {
        if (!std.mem.eql(u8, field.name, "with") and !std.mem.eql(u8, field.name, "without") and !std.mem.eql(u8, field.name, "changed")) {
            @compileError("unknown query filter field: " ++ field.name);
        }
    }

    const masks = comptime blk: {
        var reads: Mask = .{};
        var writes: Mask = .{};
        for (spec) |Entry| {
            const T = registry.Unwrap(Entry);
            const id = R.id(T);
            if (registry.isWrite(Entry)) {
                switch (R.infos[id].kind) {
                    .data => {},
                    .shared => @compileError("shared components are part of the archetype key; change them with add(): " ++ @typeName(T)),
                    .tag => @compileError("tags have no data to write: " ++ @typeName(T)),
                }
                writes.set(id);
            } else {
                reads.set(id);
            }
        }
        const with: Mask = if (@hasField(F, "with")) R.maskOf(filter.with) else .{};
        const without: Mask = if (@hasField(F, "without")) R.maskOf(filter.without) else .{};
        const required = reads.merge(writes).merge(with);
        if (required.intersects(without)) @compileError("a query cannot both require and exclude a component");
        var changed: Mask = .{};
        if (@hasField(F, "changed")) {
            changed = R.maskOf(filter.changed);
        } else {
            for (0..R.count) |id| {
                if (required.has(id) and R.infos[id].kind == .data) changed.set(id);
            }
        }
        break :blk .{ .reads = reads, .writes = writes, .required = required, .without = without, .changed = changed };
    };

    return struct {
        const Self = @This();

        pub const read_mask: Mask = masks.reads;
        pub const write_mask: Mask = masks.writes;
        pub const required_mask: Mask = masks.required;
        pub const excluded_mask: Mask = masks.without;
        pub const changed_mask: Mask = masks.changed;

        world: *W,
        arch_cursor: u32 = 0,
        chunk_cursor: u32 = 0,
        since: ?u32 = null,
        shared_mask: Mask = .{},
        shared_values: W.SharedBlock = std.mem.zeroes(W.SharedBlock),

        /// One chunk of matching entities.
        pub const View = struct {
            world: *W,
            arch: *const W.Archetype,
            ptr: [*]align(chunk_align) u8,

            pub fn len(self: View) usize {
                return W.chunkHeader(self.ptr).count;
            }

            pub fn entities(self: View) []const Entity {
                return W.chunkEntities(self.arch, self.ptr)[0..self.len()];
            }

            fn column(self: View, comptime T: type) [*]T {
                const id = comptime R.id(T);
                if (comptime R.infos[id].kind != .data) @compileError("use shared() for shared components; tags have no column: " ++ @typeName(T));
                const col = self.arch.column_of[id];
                std.debug.assert(col != W.no_column);
                return @ptrCast(@alignCast(W.columnBytes(self.arch, self.ptr, col)));
            }

            pub fn read(self: View, comptime T: type) []const T {
                if (comptime !masks.reads.merge(masks.writes).has(R.id(T))) @compileError("component not in query spec: " ++ @typeName(T));
                return self.column(T)[0..self.len()];
            }

            /// Stamps the column version with the current frame.
            pub fn write(self: View, comptime T: type) []T {
                const id = comptime R.id(T);
                if (comptime !masks.writes.has(id)) @compileError("component not declared with Write() in query spec: " ++ @typeName(T));
                W.chunkVersions(self.ptr)[self.arch.column_of[id]] = self.world.frame;
                return self.column(T)[0..self.len()];
            }

            pub fn shared(self: View, comptime T: type) *const T {
                const id = comptime R.id(T);
                const info = comptime R.infos[id];
                if (comptime info.kind != .shared) @compileError("not a shared component: " ++ @typeName(T));
                if (comptime !masks.required.has(id)) @compileError("shared component not required by the query: " ++ @typeName(T));
                return @ptrCast(@alignCast(&self.arch.shared[info.shared_offset]));
            }

            /// Frame at which the column was last written in this chunk.
            pub fn version(self: View, comptime T: type) u32 {
                const id = comptime R.id(T);
                return W.chunkVersions(self.ptr)[self.arch.column_of[id]];
            }
        };

        /// Only visits chunks whose `changed` columns were written after `frame`.
        pub fn changedSince(self: Self, frame: u32) Self {
            var out = self;
            out.since = frame;
            return out;
        }

        /// Only visits archetypes whose shared component equals `value`.
        pub fn withShared(self: Self, value: anytype) Self {
            const T = @TypeOf(value);
            const id = comptime R.id(T);
            const info = comptime R.infos[id];
            if (comptime info.kind != .shared) @compileError("not a shared component: " ++ @typeName(T));
            var out = self;
            out.shared_mask.set(id);
            @memcpy(out.shared_values[info.shared_offset..][0..info.size], std.mem.asBytes(&value));
            return out;
        }

        pub fn matchesArchetype(self: *const Self, arch: *const W.Archetype) bool {
            if (!arch.mask.containsAll(masks.required) or arch.mask.intersects(masks.without)) return false;
            if (self.shared_mask.isEmpty()) return true;
            if (!arch.mask.containsAll(self.shared_mask)) return false;
            inline for (0..R.count) |id| {
                const info = R.infos[id];
                if (info.kind == .shared and self.shared_mask.has(id)) {
                    const a = arch.shared[info.shared_offset..][0..info.size];
                    const b = self.shared_values[info.shared_offset..][0..info.size];
                    if (!std.mem.eql(u8, a, b)) return false;
                }
            }
            return true;
        }

        fn chunkPasses(self: *const Self, arch: *const W.Archetype, ptr: [*]align(chunk_align) u8) bool {
            const since = self.since orelse return true;
            const versions = W.chunkVersions(ptr);
            inline for (0..R.count) |id| {
                if (comptime masks.changed.has(id) and R.infos[id].kind == .data) {
                    const col = arch.column_of[id];
                    if (col != W.no_column and versions[col] > since) return true;
                }
            }
            return false;
        }

        /// Sequential iteration, one chunk at a time.
        pub fn next(self: *Self) ?View {
            const archetypes = self.world.archetypeSlice();
            while (self.arch_cursor < archetypes.len) {
                const arch = &archetypes[self.arch_cursor];
                if (self.chunk_cursor == 0 and !self.matchesArchetype(arch)) {
                    self.arch_cursor += 1;
                    continue;
                }
                if (self.chunk_cursor >= arch.chunk_count) {
                    self.arch_cursor += 1;
                    self.chunk_cursor = 0;
                    continue;
                }
                const ptr = self.world.chunkPtr(arch.chunks[self.chunk_cursor]);
                self.chunk_cursor += 1;
                if (!self.chunkPasses(arch, ptr)) continue;
                return .{ .world = self.world, .arch = arch, .ptr = ptr };
            }
            return null;
        }

        pub fn reset(self: *Self) void {
            self.arch_cursor = 0;
            self.chunk_cursor = 0;
        }

        /// Number of matching entities (respecting the change filter).
        pub fn count(self: Self) usize {
            var it = self;
            it.reset();
            var total: usize = 0;
            while (it.next()) |chunk| total += chunk.len();
            return total;
        }

        pub fn each(self: Self, ctx: anytype, comptime func: fn (@TypeOf(ctx), View) void) void {
            var it = self;
            it.reset();
            while (it.next()) |chunk| func(ctx, chunk);
        }

        /// Runs `func(ctx, chunk)` for every matching chunk on the job system.
        /// Each chunk is visited by exactly one thread. With a null scheduler
        /// this is the same as `each`. Do not make structural changes inside
        /// `func`; record them into a per-job command buffer instead.
        pub fn parallelEach(self: Self, scheduler: ?*Scheduler, ctx: anytype, comptime func: fn (@TypeOf(ctx), View) void) void {
            const sched = scheduler orelse return self.each(ctx, func);
            const Ctx = @TypeOf(ctx);
            const Batch = struct {
                query: *const Self,
                archetypes: [parallel_batch]*const W.Archetype = undefined,
                /// prefix[i] = chunks before archetype i.
                prefix: [parallel_batch + 1]u32 = undefined,
                len: usize = 0,
                user: Ctx,

                fn run(batch: *const @This(), start: usize, end: usize) void {
                    var a: usize = 0;
                    for (start..end) |i| {
                        while (batch.prefix[a + 1] <= i) a += 1;
                        const arch = batch.archetypes[a];
                        const ptr = batch.query.world.chunkPtr(arch.chunks[i - batch.prefix[a]]);
                        if (!batch.query.chunkPasses(arch, ptr)) continue;
                        func(batch.user, .{ .world = batch.query.world, .arch = arch, .ptr = ptr });
                    }
                }

                fn flush(batch: *@This(), s: *Scheduler) void {
                    const total = batch.prefix[batch.len];
                    if (total != 0) {
                        const threads: usize = @as(usize, s.worker_count) + 1;
                        const grain = @max(1, total / (threads * 4));
                        s.parallelFor(total, grain, @as(*const @This(), batch), run);
                    }
                    batch.len = 0;
                    batch.prefix[0] = 0;
                }
            };

            var batch: Batch = .{ .query = &self, .user = ctx };
            batch.prefix[0] = 0;
            for (self.world.archetypeSlice()) |*arch| {
                if (arch.chunk_count == 0 or !self.matchesArchetype(arch)) continue;
                batch.archetypes[batch.len] = arch;
                batch.prefix[batch.len + 1] = batch.prefix[batch.len] + arch.chunk_count;
                batch.len += 1;
                if (batch.len == parallel_batch) batch.flush(sched);
            }
            batch.flush(sched);
        }
    };
}
