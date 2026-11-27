//! Archetype-chunk ECS world.
//!
//! Entities with the same component set (and the same shared-component values)
//! live in one archetype. Each archetype owns a list of fixed 16 KiB chunks that
//! store components as SoA columns:
//!
//!   [ChunkHeader 16 B][column versions: u32 x columns][entity ids][column 0][column 1]...
//!
//! Chunks come from a world-wide pool. Emptied chunks go back to the pool, and
//! new blocks are only requested from the allocator when the pool is empty,
//! which can happen only while structural changes are applied. Every structural
//! change used during a frame goes through a `CommandBuffer` and is applied at
//! the end of the phase, so arrays never move while queries iterate.

const std = @import("std");
const registry = @import("registry.zig");
const entity_mod = @import("entity.zig");
const query_mod = @import("query.zig");
const command_mod = @import("command_buffer.zig");

pub const Entity = entity_mod.Entity;

pub const chunk_size: usize = 16 * 1024;
pub const chunk_align = registry.max_component_align;
const chunk_alignment: std.mem.Alignment = .fromByteUnits(chunk_align);
const header_size: usize = 16;
const initial_chunk_list: usize = 4;

pub const Error = error{
    OutOfMemory,
    TooManyArchetypes,
    OutOfChunks,
    OutOfEntities,
    ComponentTooLarge,
};

pub const Config = struct {
    /// Maximum simultaneously live (or reserved) entities. At most 2^20.
    max_entities: u32 = 65536,
    max_archetypes: u32 = 256,
    /// Upper bound of 16 KiB chunks (memory is allocated lazily up to this).
    max_chunks: u32 = 4096,
    /// Chunks allocated up front so that steady-state frames never allocate.
    reserve_chunks: u32 = 64,
    /// Capacity of the world's default command buffer.
    command_buffer_bytes: u32 = 256 * 1024,
};

pub const ChunkHeader = extern struct {
    archetype: u32,
    count: u32,
    reserved: [2]u32 = .{ 0, 0 },
};

pub const Stats = struct {
    entities: u32,
    archetypes: u32,
    chunks_in_use: u32,
    chunks_allocated: u32,
    skipped_commands: u64,
};

pub fn World(comptime component_types: []const type) type {
    return struct {
        const Self = @This();
        pub const Registry = registry.Registry(component_types);
        pub const ComponentMask = Registry.ComponentMask;
        pub const CommandBuffer = command_mod.CommandBuffer(Self);
        pub const component_count = Registry.count;
        pub const SharedBlock = [Registry.shared_block_size]u8;

        const N = Registry.count;
        pub const no_column: u16 = std.math.maxInt(u16);
        const no_archetype: u16 = std.math.maxInt(u16);
        const empty_archetype: u16 = 0;
        const no_slot: u32 = std.math.maxInt(u32);

        pub const Archetype = struct {
            mask: ComponentMask,
            column_count: u16,
            /// Entities per chunk.
            capacity: u16,
            entities_offset: u32,
            entity_count: u32,
            chunk_count: u32,
            /// Global chunk ids; only the first `chunk_count` are valid. Every
            /// chunk except the last is full.
            chunks: []u32,
            column_of: [N]u16,
            column_component: [N]u16,
            column_offset: [N]u32,
            column_size: [N]u32,
            add_edge: [N]u16,
            remove_edge: [N]u16,
            shared: SharedBlock align(16),

            pub fn chunkIds(self: *const Archetype) []const u32 {
                return self.chunks[0..self.chunk_count];
            }
        };

        const SlotState = enum(u8) { free, reserved, alive };

        const Slot = struct {
            /// Global chunk id while alive; next free slot while free.
            chunk: u32,
            row: u16,
            generation: u16,
            state: SlotState,
        };

        allocator: std.mem.Allocator,
        config: Config,
        /// Current frame number. Writes stamp column versions with it.
        frame: u32 = 1,
        slots: []Slot,
        free_head: u32,
        live_count: u32 = 0,
        slot_lock: std.atomic.Value(u32) = .init(0),
        archetypes: []Archetype,
        archetype_count: u32 = 0,
        chunk_blocks: [][*]align(chunk_align) u8,
        chunks_allocated: u32 = 0,
        free_chunks: []u32,
        free_chunk_count: u32 = 0,
        skipped_commands: u64 = 0,
        /// Default command buffer for the main thread. Apply with `flush`.
        commands: CommandBuffer,

        /// Everything is allocated here or while structural changes are applied.
        /// Pass an arena allocator in the engine; tests pass a counting allocator.
        pub fn init(allocator: std.mem.Allocator, config: Config) Error!*Self {
            if (config.max_entities == 0 or config.max_entities > entity_mod.max_entities) return error.OutOfEntities;
            if (config.max_archetypes == 0 or config.max_archetypes >= no_archetype) return error.TooManyArchetypes;
            if (config.reserve_chunks > config.max_chunks) return error.OutOfChunks;

            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            const slots = try allocator.alloc(Slot, config.max_entities);
            errdefer allocator.free(slots);
            const archetypes = try allocator.alloc(Archetype, config.max_archetypes);
            errdefer allocator.free(archetypes);
            const chunk_blocks = try allocator.alloc([*]align(chunk_align) u8, config.max_chunks);
            errdefer allocator.free(chunk_blocks);
            const free_chunks = try allocator.alloc(u32, config.max_chunks);
            errdefer allocator.free(free_chunks);

            self.* = .{
                .allocator = allocator,
                .config = config,
                .slots = slots,
                .free_head = 0,
                .archetypes = archetypes,
                .chunk_blocks = chunk_blocks,
                .free_chunks = free_chunks,
                .commands = undefined,
            };
            for (slots, 0..) |*slot, i| {
                slot.* = .{
                    .chunk = if (i + 1 < slots.len) @intCast(i + 1) else no_slot,
                    .row = 0,
                    .generation = 1,
                    .state = .free,
                };
            }
            errdefer self.freeChunkBlocks();
            for (0..config.reserve_chunks) |_| {
                const id = try self.allocateChunkBlock();
                self.free_chunks[self.free_chunk_count] = id;
                self.free_chunk_count += 1;
            }
            errdefer self.freeArchetypes();
            const zero_shared = std.mem.zeroes(SharedBlock);
            _ = try self.createArchetype(.{}, &zero_shared);
            self.commands = try CommandBuffer.init(self, allocator, config.command_buffer_bytes);
            return self;
        }

        pub fn deinit(self: *Self) void {
            const allocator = self.allocator;
            self.commands.deinit(allocator);
            self.freeArchetypes();
            self.freeChunkBlocks();
            allocator.free(self.free_chunks);
            allocator.free(self.chunk_blocks);
            allocator.free(self.archetypes);
            allocator.free(self.slots);
            allocator.destroy(self);
        }

        fn freeArchetypes(self: *Self) void {
            for (self.archetypes[0..self.archetype_count]) |*arch| self.allocator.free(arch.chunks);
            self.archetype_count = 0;
        }

        fn freeChunkBlocks(self: *Self) void {
            for (self.chunk_blocks[0..self.chunks_allocated]) |block| {
                self.allocator.rawFree(block[0..chunk_size], chunk_alignment, @returnAddress());
            }
            self.chunks_allocated = 0;
            self.free_chunk_count = 0;
        }

        // ------------------------------------------------------------------
        // Frames and statistics

        /// Advance the frame counter used for change detection.
        pub fn advanceFrame(self: *Self) void {
            self.frame +%= 1;
            if (self.frame == 0) self.frame = 1;
        }

        pub fn stats(self: *const Self) Stats {
            return .{
                .entities = self.live_count,
                .archetypes = self.archetype_count,
                .chunks_in_use = self.chunks_allocated - self.free_chunk_count,
                .chunks_allocated = self.chunks_allocated,
                .skipped_commands = self.skipped_commands,
            };
        }

        pub fn entityCount(self: *const Self) u32 {
            return self.live_count;
        }

        // ------------------------------------------------------------------
        // Chunk memory

        pub fn chunkPtr(self: *const Self, id: u32) [*]align(chunk_align) u8 {
            return self.chunk_blocks[id];
        }

        pub fn chunkHeader(ptr: [*]align(chunk_align) u8) *ChunkHeader {
            return @ptrCast(ptr);
        }

        pub fn chunkVersions(ptr: [*]align(chunk_align) u8) [*]u32 {
            return @ptrCast(@alignCast(ptr + header_size));
        }

        pub fn chunkEntities(arch: *const Archetype, ptr: [*]align(chunk_align) u8) [*]Entity {
            return @ptrCast(@alignCast(ptr + arch.entities_offset));
        }

        pub fn columnBytes(arch: *const Archetype, ptr: [*]align(chunk_align) u8, column: u16) [*]u8 {
            return ptr + arch.column_offset[column];
        }

        fn allocateChunkBlock(self: *Self) Error!u32 {
            if (self.chunks_allocated == self.config.max_chunks) return error.OutOfChunks;
            const block = self.allocator.rawAlloc(chunk_size, chunk_alignment, @returnAddress()) orelse
                return error.OutOfMemory;
            const id = self.chunks_allocated;
            self.chunk_blocks[id] = @alignCast(block);
            self.chunks_allocated += 1;
            return id;
        }

        fn acquireChunk(self: *Self, arch_index: u16) Error!u32 {
            const arch = &self.archetypes[arch_index];
            if (arch.chunk_count == arch.chunks.len) {
                // Grows only during structural changes; the old list is returned.
                const bigger = try self.allocator.alloc(u32, arch.chunks.len * 2);
                @memcpy(bigger[0..arch.chunk_count], arch.chunks[0..arch.chunk_count]);
                self.allocator.free(arch.chunks);
                arch.chunks = bigger;
            }
            const id = if (self.free_chunk_count > 0) blk: {
                self.free_chunk_count -= 1;
                break :blk self.free_chunks[self.free_chunk_count];
            } else try self.allocateChunkBlock();
            const ptr = self.chunkPtr(id);
            chunkHeader(ptr).* = .{ .archetype = arch_index, .count = 0 };
            @memset(chunkVersions(ptr)[0..arch.column_count], self.frame);
            arch.chunks[arch.chunk_count] = id;
            arch.chunk_count += 1;
            return id;
        }

        fn releaseChunk(self: *Self, id: u32) void {
            self.free_chunks[self.free_chunk_count] = id;
            self.free_chunk_count += 1;
        }

        fn markChunk(self: *Self, arch: *const Archetype, ptr: [*]align(chunk_align) u8) void {
            @memset(chunkVersions(ptr)[0..arch.column_count], self.frame);
        }

        // ------------------------------------------------------------------
        // Archetypes

        pub fn archetypeSlice(self: *Self) []Archetype {
            return self.archetypes[0..self.archetype_count];
        }

        fn findArchetype(self: *Self, mask: ComponentMask, shared: *const SharedBlock) ?u16 {
            for (self.archetypes[0..self.archetype_count], 0..) |*arch, i| {
                if (arch.mask.eql(mask) and std.mem.eql(u8, &arch.shared, shared)) return @intCast(i);
            }
            return null;
        }

        fn getOrCreateArchetype(self: *Self, mask: ComponentMask, shared: *const SharedBlock) Error!u16 {
            return self.findArchetype(mask, shared) orelse self.createArchetype(mask, shared);
        }

        fn createArchetype(self: *Self, mask: ComponentMask, shared: *const SharedBlock) Error!u16 {
            if (self.archetype_count == self.archetypes.len) return error.TooManyArchetypes;
            const index: u16 = @intCast(self.archetype_count);
            const arch = &self.archetypes[index];
            arch.mask = mask;
            arch.column_count = 0;
            arch.entity_count = 0;
            arch.chunk_count = 0;
            @memset(&arch.column_of, no_column);
            @memset(&arch.add_edge, no_archetype);
            @memset(&arch.remove_edge, no_archetype);
            arch.shared = shared.*;

            var per_entity: usize = @sizeOf(Entity);
            inline for (0..N) |id| {
                if (mask.has(id) and Registry.infos[id].kind == .data) {
                    const col = arch.column_count;
                    arch.column_of[id] = col;
                    arch.column_component[col] = id;
                    arch.column_size[col] = Registry.infos[id].size;
                    arch.column_count += 1;
                    per_entity += Registry.infos[id].size;
                }
            }
            arch.entities_offset = @intCast(std.mem.alignForward(usize, header_size + 4 * @as(usize, arch.column_count), 16));
            var capacity = @min((chunk_size - arch.entities_offset) / per_entity, std.math.maxInt(u16));
            while (capacity > 0 and layoutEnd(arch, capacity) > chunk_size) capacity -= 1;
            if (capacity == 0) return error.ComponentTooLarge;
            _ = layoutEnd(arch, capacity);
            arch.capacity = @intCast(capacity);

            arch.chunks = try self.allocator.alloc(u32, initial_chunk_list);
            self.archetype_count += 1;
            return index;
        }

        /// Assigns column offsets for `capacity` entities and returns the end offset.
        fn layoutEnd(arch: *Archetype, capacity: usize) usize {
            var offset: usize = arch.entities_offset + @sizeOf(Entity) * capacity;
            for (0..arch.column_count) |col| {
                const id = arch.column_component[col];
                offset = std.mem.alignForward(usize, offset, Registry.infos[id].alignment);
                arch.column_offset[col] = @intCast(offset);
                offset += arch.column_size[col] * capacity;
            }
            return offset;
        }

        fn archetypeWith(self: *Self, src: u16, id: u16) Error!u16 {
            const cached = self.archetypes[src].add_edge[id];
            if (cached != no_archetype) return cached;
            const arch = &self.archetypes[src];
            const dst = try self.getOrCreateArchetype(arch.mask.with(id), &arch.shared);
            self.archetypes[src].add_edge[id] = dst;
            return dst;
        }

        fn archetypeWithout(self: *Self, src: u16, id: u16) Error!u16 {
            const cached = self.archetypes[src].remove_edge[id];
            if (cached != no_archetype) return cached;
            const arch = &self.archetypes[src];
            var shared = arch.shared;
            const info = Registry.infos[id];
            if (info.kind == .shared) @memset(shared[info.shared_offset..][0..info.size], 0);
            const dst = try self.getOrCreateArchetype(arch.mask.without(id), &shared);
            self.archetypes[src].remove_edge[id] = dst;
            return dst;
        }

        // ------------------------------------------------------------------
        // Rows

        const Location = struct { chunk: u32, row: u16 };

        fn allocRow(self: *Self, arch_index: u16) Error!Location {
            const arch = &self.archetypes[arch_index];
            var chunk_id: u32 = undefined;
            if (arch.chunk_count == 0 or chunkHeader(self.chunkPtr(arch.chunks[arch.chunk_count - 1])).count == arch.capacity) {
                chunk_id = try self.acquireChunk(arch_index);
            } else {
                chunk_id = arch.chunks[arch.chunk_count - 1];
            }
            const header = chunkHeader(self.chunkPtr(chunk_id));
            const row: u16 = @intCast(header.count);
            header.count += 1;
            arch.entity_count += 1;
            return .{ .chunk = chunk_id, .row = row };
        }

        /// Swap-removes a row, filling the hole with the archetype's last entity.
        fn removeRow(self: *Self, arch_index: u16, chunk_id: u32, row: u16) void {
            const arch = &self.archetypes[arch_index];
            const last_id = arch.chunks[arch.chunk_count - 1];
            const last_ptr = self.chunkPtr(last_id);
            const last_header = chunkHeader(last_ptr);
            const last_row: u16 = @intCast(last_header.count - 1);
            if (chunk_id != last_id or row != last_row) {
                const dst_ptr = self.chunkPtr(chunk_id);
                const moved = chunkEntities(arch, last_ptr)[last_row];
                chunkEntities(arch, dst_ptr)[row] = moved;
                for (0..arch.column_count) |c| {
                    const col: u16 = @intCast(c);
                    const size = arch.column_size[col];
                    @memcpy(
                        columnBytes(arch, dst_ptr, col)[row * size ..][0..size],
                        columnBytes(arch, last_ptr, col)[last_row * size ..][0..size],
                    );
                }
                const slot = &self.slots[moved.index()];
                slot.chunk = chunk_id;
                slot.row = row;
                self.markChunk(arch, dst_ptr);
            }
            last_header.count -= 1;
            arch.entity_count -= 1;
            if (last_header.count == 0) {
                self.releaseChunk(last_id);
                arch.chunk_count -= 1;
            }
        }

        fn moveEntity(self: *Self, slot_index: u32, dst_index: u16) Error!void {
            const slot = &self.slots[slot_index];
            const src_chunk = slot.chunk;
            const src_row = slot.row;
            const src_ptr = self.chunkPtr(src_chunk);
            const src_index: u16 = @intCast(chunkHeader(src_ptr).archetype);
            if (src_index == dst_index) return;

            const loc = try self.allocRow(dst_index);
            const src = &self.archetypes[src_index];
            const dst = &self.archetypes[dst_index];
            const dst_ptr = self.chunkPtr(loc.chunk);
            chunkEntities(dst, dst_ptr)[loc.row] = chunkEntities(src, src_ptr)[src_row];
            for (0..dst.column_count) |c| {
                const col: u16 = @intCast(c);
                const src_col = src.column_of[dst.column_component[col]];
                if (src_col == no_column) continue;
                const size = dst.column_size[col];
                @memcpy(
                    columnBytes(dst, dst_ptr, col)[loc.row * size ..][0..size],
                    columnBytes(src, src_ptr, src_col)[src_row * size ..][0..size],
                );
            }
            self.markChunk(dst, dst_ptr);
            slot.chunk = loc.chunk;
            slot.row = loc.row;
            self.removeRow(src_index, src_chunk, src_row);
        }

        fn writeColumn(self: *Self, slot: *const Slot, id: u16, bytes: []const u8) void {
            const ptr = self.chunkPtr(slot.chunk);
            const arch = &self.archetypes[chunkHeader(ptr).archetype];
            const col = arch.column_of[id];
            std.debug.assert(col != no_column and bytes.len == arch.column_size[col]);
            @memcpy(columnBytes(arch, ptr, col)[@as(usize, slot.row) * bytes.len ..][0..bytes.len], bytes);
            chunkVersions(ptr)[col] = self.frame;
        }

        // ------------------------------------------------------------------
        // Entity slots

        fn lockSlots(self: *Self) void {
            while (self.slot_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        }

        fn unlockSlots(self: *Self) void {
            self.slot_lock.store(0, .release);
        }

        /// Reserves an entity id without placing it in any archetype. Safe to
        /// call from several threads (command buffers recorded inside jobs).
        pub fn reserve(self: *Self) error{OutOfEntities}!Entity {
            self.lockSlots();
            defer self.unlockSlots();
            const index = self.free_head;
            if (index == no_slot) return error.OutOfEntities;
            const slot = &self.slots[index];
            self.free_head = slot.chunk;
            slot.state = .reserved;
            return Entity.init(index, slot.generation);
        }

        fn releaseSlot(self: *Self, index: u32) void {
            self.lockSlots();
            defer self.unlockSlots();
            const slot = &self.slots[index];
            slot.state = .free;
            if (slot.generation == entity_mod.max_generation) {
                // Retire instead of wrapping so stale handles never revive.
                slot.generation = 0;
                return;
            }
            slot.generation += 1;
            slot.chunk = self.free_head;
            self.free_head = index;
        }

        fn slotIf(self: *Self, e: Entity, state: SlotState) ?*Slot {
            const index = e.index();
            if (e.generation() == 0 or index >= self.slots.len) return null;
            const slot = &self.slots[index];
            if (slot.state != state or slot.generation != e.generation()) return null;
            return slot;
        }

        pub fn isAlive(self: *Self, e: Entity) bool {
            return self.slotIf(e, .alive) != null;
        }

        fn placeReserved(self: *Self, e: Entity, arch_index: u16) Error!?*Slot {
            const slot = self.slotIf(e, .reserved) orelse return null;
            const loc = try self.allocRow(arch_index);
            const arch = &self.archetypes[arch_index];
            const ptr = self.chunkPtr(loc.chunk);
            chunkEntities(arch, ptr)[loc.row] = e;
            self.markChunk(arch, ptr);
            slot.chunk = loc.chunk;
            slot.row = loc.row;
            slot.state = .alive;
            self.live_count += 1;
            return slot;
        }

        pub fn archetypeOf(self: *Self, e: Entity) ?*Archetype {
            const slot = self.slotIf(e, .alive) orelse return null;
            return &self.archetypes[chunkHeader(self.chunkPtr(slot.chunk)).archetype];
        }

        // ------------------------------------------------------------------
        // Immediate structural API. Use only outside query iteration (load
        // time, or while applying commands). During frames use `commands`.

        /// Creates an entity with the given component values (a tuple).
        pub fn spawn(self: *Self, values: anytype) Error!Entity {
            const e = try self.reserve();
            errdefer self.releaseSlot(e.index());
            var mask: ComponentMask = .{};
            var shared = std.mem.zeroes(SharedBlock);
            inline for (values) |value| {
                const T = @TypeOf(value);
                const id = comptime Registry.id(T);
                mask.set(id);
                const info = comptime Registry.infos[id];
                if (info.kind == .shared) @memcpy(shared[info.shared_offset..][0..info.size], std.mem.asBytes(&value));
            }
            const arch_index = try self.getOrCreateArchetype(mask, &shared);
            const slot = (try self.placeReserved(e, arch_index)).?;
            inline for (values) |value| {
                const id = comptime Registry.id(@TypeOf(value));
                if (comptime Registry.infos[id].kind == .data) self.writeColumn(slot, id, std.mem.asBytes(&value));
            }
            return e;
        }

        pub fn create(self: *Self) Error!Entity {
            return self.spawn(.{});
        }

        /// Returns false if the entity was not alive (or reserved).
        pub fn destroy(self: *Self, e: Entity) bool {
            if (self.slotIf(e, .reserved) != null) {
                self.releaseSlot(e.index());
                return true;
            }
            const slot = self.slotIf(e, .alive) orelse return false;
            const arch_index: u16 = @intCast(chunkHeader(self.chunkPtr(slot.chunk)).archetype);
            self.removeRow(arch_index, slot.chunk, slot.row);
            self.live_count -= 1;
            self.releaseSlot(e.index());
            return true;
        }

        /// Adds a component, or overwrites it if present. Changing a shared
        /// component's value moves the entity to the matching archetype.
        /// Returns false if the entity is not alive.
        pub fn add(self: *Self, e: Entity, value: anytype) Error!bool {
            const id = comptime Registry.id(@TypeOf(value));
            return self.addRaw(e, id, std.mem.asBytes(&value));
        }

        pub fn addRaw(self: *Self, e: Entity, id: u16, bytes: []const u8) Error!bool {
            const slot = self.slotIf(e, .alive) orelse return false;
            const src_index: u16 = @intCast(chunkHeader(self.chunkPtr(slot.chunk)).archetype);
            const src = &self.archetypes[src_index];
            const info = Registry.infos[id];
            std.debug.assert(bytes.len == info.size);
            switch (info.kind) {
                .tag => {
                    if (src.mask.has(id)) return true;
                    try self.moveEntity(e.index(), try self.archetypeWith(src_index, id));
                },
                .data => {
                    if (!src.mask.has(id)) try self.moveEntity(e.index(), try self.archetypeWith(src_index, id));
                    self.writeColumn(slot, id, bytes);
                },
                .shared => {
                    const current = src.shared[info.shared_offset..][0..info.size];
                    if (src.mask.has(id) and std.mem.eql(u8, current, bytes)) return true;
                    var shared = src.shared;
                    @memcpy(shared[info.shared_offset..][0..info.size], bytes);
                    const dst = try self.getOrCreateArchetype(src.mask.with(id), &shared);
                    try self.moveEntity(e.index(), dst);
                },
            }
            return true;
        }

        /// Returns false if the entity is not alive or lacks the component.
        pub fn remove(self: *Self, e: Entity, comptime T: type) Error!bool {
            return self.removeRaw(e, comptime Registry.id(T));
        }

        pub fn removeRaw(self: *Self, e: Entity, id: u16) Error!bool {
            const slot = self.slotIf(e, .alive) orelse return false;
            const src_index: u16 = @intCast(chunkHeader(self.chunkPtr(slot.chunk)).archetype);
            if (!self.archetypes[src_index].mask.has(id)) return false;
            try self.moveEntity(e.index(), try self.archetypeWithout(src_index, id));
            return true;
        }

        // ------------------------------------------------------------------
        // Component access

        pub fn has(self: *Self, e: Entity, comptime T: type) bool {
            const arch = self.archetypeOf(e) orelse return false;
            return arch.mask.has(comptime Registry.id(T));
        }

        /// Read-only access. The pointer is valid until the next structural change.
        pub fn get(self: *Self, e: Entity, comptime T: type) ?*const T {
            return self.lookup(e, T, false);
        }

        /// Mutable access; stamps the column's version with the current frame.
        pub fn getMut(self: *Self, e: Entity, comptime T: type) ?*T {
            return self.lookup(e, T, true);
        }

        inline fn lookup(self: *Self, e: Entity, comptime T: type, comptime mark: bool) ?*T {
            const id = comptime Registry.id(T);
            if (comptime Registry.infos[id].kind != .data) @compileError("get() needs a data component; use getShared() or has(): " ++ @typeName(T));
            const slot = self.slotIf(e, .alive) orelse return null;
            const ptr = self.chunkPtr(slot.chunk);
            const arch = &self.archetypes[chunkHeader(ptr).archetype];
            const col = arch.column_of[id];
            if (col == no_column) return null;
            if (mark) chunkVersions(ptr)[col] = self.frame;
            const column: [*]T = @ptrCast(@alignCast(columnBytes(arch, ptr, col)));
            return &column[slot.row];
        }

        pub fn getShared(self: *Self, e: Entity, comptime T: type) ?*const T {
            const id = comptime Registry.id(T);
            const info = comptime Registry.infos[id];
            if (info.kind != .shared) @compileError("not a shared component: " ++ @typeName(T));
            const arch = self.archetypeOf(e) orelse return null;
            if (!arch.mask.has(id)) return null;
            return @ptrCast(@alignCast(&arch.shared[info.shared_offset]));
        }

        // ------------------------------------------------------------------
        // Queries and commands

        /// `spec` is a tuple of component types; wrap with `ecs.Write(T)` for
        /// write access. `filter` may contain `.with`, `.without` and `.changed`
        /// tuples.
        pub fn Query(comptime spec: anytype, comptime filter: anytype) type {
            return query_mod.Query(Self, spec, filter);
        }

        pub fn query(self: *Self, comptime spec: anytype, comptime filter: anytype) query_mod.Query(Self, spec, filter) {
            return .{ .world = self };
        }

        /// Applies and clears a command buffer in recording order.
        pub fn applyCommands(self: *Self, cb: *CommandBuffer) Error!void {
            try cb.applyTo(self);
        }

        /// Applies the world's default command buffer.
        pub fn flush(self: *Self) Error!void {
            try self.commands.applyTo(self);
        }

        // Used by CommandBuffer.applyTo.
        pub fn applyCreate(self: *Self, e: Entity) Error!void {
            if (try self.placeReserved(e, empty_archetype) == null) self.skipped_commands += 1;
        }

        pub fn applySpawn(self: *Self, e: Entity, payload: []const u8) Error!void {
            if (self.slotIf(e, .reserved) == null) {
                self.skipped_commands += 1;
                return;
            }
            var mask: ComponentMask = .{};
            var shared = std.mem.zeroes(SharedBlock);
            var it = command_mod.SpawnIterator{ .bytes = payload };
            while (it.next()) |entry| {
                mask.set(entry.component);
                const info = Registry.infos[entry.component];
                if (info.kind == .shared) @memcpy(shared[info.shared_offset..][0..info.size], entry.bytes);
            }
            const arch_index = try self.getOrCreateArchetype(mask, &shared);
            const slot = (try self.placeReserved(e, arch_index)).?;
            it = .{ .bytes = payload };
            while (it.next()) |entry| {
                if (Registry.infos[entry.component].kind == .data) self.writeColumn(slot, entry.component, entry.bytes);
            }
        }

        pub fn applyDestroy(self: *Self, e: Entity) void {
            if (!self.destroy(e)) self.skipped_commands += 1;
        }

        pub fn applyAdd(self: *Self, e: Entity, id: u16, bytes: []const u8) Error!void {
            if (!try self.addRaw(e, id, bytes)) self.skipped_commands += 1;
        }

        pub fn applyRemove(self: *Self, e: Entity, id: u16) Error!void {
            if (!try self.removeRaw(e, id)) self.skipped_commands += 1;
        }
    };
}
