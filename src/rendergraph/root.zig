const std = @import("std");
const rhi = @import("rhi");

pub const max_passes = 64;
pub const max_resources = 64;
pub const max_histories = 8;
const max_alias_heaps = 4;
const timings_module = @import("timings.zig");
pub const GpuTimings = timings_module.Timings(max_passes);
const max_uses = 24;
const max_batches = 12;
const max_transfers = 48;
// Command buffers one frame may take from the rhi pools. The caller holds one more graphics buffer.
const max_graphics_buffers = 3;
const max_compute_buffers = 4;
const PassMask = u64;
const ResourceMask = u64;
const Index = u8;
const unused = std.math.maxInt(Index);
/// Transfer slots recorded at the start of the frame's first graphics batch and at the end of the
/// caller's batch, instead of after a pass.
const prologue = unused;
const epilogue = unused - 1;

/// The queue a pass runs on. Compute passes fall back to graphics when the async compute queue
/// is unavailable or disabled, or when no graphics work could overlap them.
pub const Queue = enum(u8) {
    graphics,
    compute,

    fn native(self: Queue) rhi.Queue {
        return switch (self) {
            .graphics => .graphics,
            .compute => .compute,
        };
    }
};

/// `auto` uses the async compute queue when the device has one, except on tier T0.
pub const AsyncCompute = enum { auto, on, off };

/// Stages a compute-only queue supports in barriers.
const compute_queue_stages = rhi.Stage.compute | rhi.Stage.copy | rhi.Stage.clear | rhi.Stage.indirect | rhi.Stage.all_commands;

pub const Access = enum(u8) {
    color_output,
    color_load,
    graphics_storage_read,
    depth_output,
    depth_read,
    fragment_sampled,
    compute_sampled,
    vertex_storage_read,
    vertex_index_storage_read,
    compute_storage_read,
    compute_storage_write,
    compute_storage_read_write,
    transfer_src,
    transfer_dst,
    indirect_argument,
    host_read,
    present,

    fn state(self: Access) State {
        const S = rhi.Stage;
        const A = rhi.Access;
        return switch (self) {
            .color_output => stateOf(S.color_output, A.color_write, .color_attachment, false, true),
            .color_load => stateOf(S.color_output, A.color_read | A.color_write, .color_attachment, true, true),
            .graphics_storage_read => stateOf(S.vertex | S.fragment, A.storage_read, .general, true, false),
            .depth_output => stateOf(S.depth_tests, A.depth_read_write, .depth_attachment, false, true),
            .depth_read => stateOf(S.depth_tests, A.depth_read, .depth_read, true, false),
            .fragment_sampled => stateOf(S.fragment, A.sampled_read, .shader_read, true, false),
            .compute_sampled => stateOf(S.compute, A.sampled_read, .shader_read, true, false),
            .vertex_storage_read => stateOf(S.vertex, A.storage_read, .general, true, false),
            .vertex_index_storage_read => stateOf(S.vertex | S.index_input, A.storage_read | A.index_read, .general, true, false),
            .compute_storage_read => stateOf(S.compute, A.storage_read, .general, true, false),
            .compute_storage_write => stateOf(S.compute, A.storage_write, .general, false, true),
            .compute_storage_read_write => stateOf(S.compute, A.storage_read | A.storage_write, .general, true, true),
            .transfer_src => stateOf(S.copy, A.transfer_read, .transfer_src, true, false),
            .transfer_dst => stateOf(S.copy | S.clear, A.transfer_write, .transfer_dst, false, true),
            .indirect_argument => stateOf(S.indirect, A.indirect_read, .general, true, false),
            .host_read => stateOf(S.host, A.host_read, .general, true, false),
            .present => stateOf(0, 0, .present, true, false),
        };
    }

    /// Accesses a pass on the async compute queue may declare.
    fn computeQueue(self: Access) bool {
        return switch (self) {
            .compute_sampled, .compute_storage_read, .compute_storage_write, .compute_storage_read_write, .transfer_src, .transfer_dst, .indirect_argument => true,
            else => false,
        };
    }

    fn supports(self: Access, kind: Kind) bool {
        return switch (self) {
            .color_output, .color_load, .depth_output, .depth_read, .fragment_sampled, .compute_sampled, .present => kind == .image,
            .vertex_storage_read, .graphics_storage_read, .vertex_index_storage_read, .indirect_argument, .host_read => kind == .buffer,
            else => true,
        };
    }
};

pub const State = extern struct {
    scope: rhi.Scope = .{},
    layout: rhi.Layout = .undefined,
    reads: bool = false,
    writes: bool = false,
    /// The queue whose accesses `scope` describes. Persistent resources enter and leave every
    /// frame owned by the graphics queue.
    queue: Queue = .graphics,

    pub fn after(access: Access) State {
        return access.state();
    }

    /// The color-output acquire wait permits discarding the contents of a swapchain image.
    pub fn acquired() State {
        return .{ .scope = .{ .stages = rhi.Stage.color_output } };
    }
};

fn stateOf(stages: u64, access: u64, layout: rhi.Layout, reads: bool, writes: bool) State {
    return .{ .scope = .{ .stages = stages, .access = access }, .layout = layout, .reads = reads, .writes = writes };
}

fn merge(a: rhi.Scope, b: rhi.Scope) rhi.Scope {
    return .{ .stages = a.stages | b.stages, .access = a.access | b.access };
}

const Kind = enum { image, buffer };
pub const Desc = union(Kind) {
    image: rhi.TextureDesc,
    buffer: rhi.BufferDesc,

    fn name(self: Desc) [:0]const u8 {
        return std.mem.span(switch (self) {
            inline else => |d| d.name,
        });
    }

    fn range(self: Desc) rhi.Subresources {
        const d = self.image;
        return .{
            .aspect = if (d.format == .d32_float) .{ .depth = true } else .{ .color = true },
            .mip_count = d.mip_count,
            .layer_count = d.layers,
        };
    }

    fn allows(self: Desc, access: Access) bool {
        return switch (self) {
            .image => |d| switch (access) {
                .color_output, .color_load => d.usage.color_attachment,
                .depth_output, .depth_read => d.usage.depth_stencil_attachment,
                .fragment_sampled, .compute_sampled => d.usage.sampled,
                .compute_storage_read, .compute_storage_write, .compute_storage_read_write => d.usage.storage,
                .transfer_src => d.usage.transfer_src,
                .transfer_dst => d.usage.transfer_dst,
                .present => true,
                else => false,
            },
            .buffer => |d| switch (access) {
                .vertex_storage_read, .graphics_storage_read, .compute_storage_read, .compute_storage_write, .compute_storage_read_write => d.usage.storage,
                .vertex_index_storage_read => d.usage.index and d.usage.storage,
                .transfer_src => d.usage.transfer_src,
                .transfer_dst => d.usage.transfer_dst,
                .indirect_argument => d.usage.indirect,
                .host_read => d.memory == .readback,
                else => false,
            },
        };
    }

    // Compare descriptor fields individually through a canonical key with no pointer or padding bytes.
    fn key(self: Desc) [8]u64 {
        return switch (self) {
            .image => |d| .{ 1, d.width, d.height, d.depth, d.layers, d.mip_count, @as(u32, @bitCast(d.usage)), @as(u64, @backingInt(d.format)) | (@as(u64, @backingInt(d.kind)) << 32) | (@as(u64, @intFromBool(d.cube_compatible)) << 63) },
            .buffer => |d| .{ 2, d.size, @as(u32, @bitCast(d.usage)), @backingInt(d.memory), @intFromBool(d.device_address), 0, 0, 0 },
        };
    }
};

pub const Image = struct {
    texture: rhi.Texture = .none,
    view: rhi.TextureView = .none,
    sampled: ?u32 = null,
    storage: ?u32 = null,
};

pub const Physical = union(Kind) { image: Image, buffer: rhi.Buffer };

pub const Resource = bitpack struct(u32) {
    index: u16,
    generation: u16,

    pub fn bind(self: Resource, comptime access: Access) Ref(access) {
        return .{ .resource = self };
    }
};

pub fn Ref(comptime kind: Access) type {
    return struct {
        pub const access = kind;
        resource: Resource,
    };
}

const Use = extern struct { resource: Index, access: Access };
const Record = *const fn (rhi.CommandBuffer, *const [max_resources]Physical, *const Payload) anyerror!void;
const Payload = [192]u8;
const Pass = struct {
    name: [:0]const u8,
    uses: [max_uses]Use = undefined,
    count: Index = 0,
    record: Record,
    payload: Payload = undefined,
    queue: Queue = .graphics,
};

const Role = enum(u8) { transient, imported, history_previous, history_current };

const Binding = struct {
    desc: Desc,
    imported: ?Physical,
    initial: State = .{},
    output: bool = false,
    role: Role = .transient,
    history: Index = unused,

    /// Contents exist before the first pass, so the first access may read.
    fn preinitialized(self: Binding) bool {
        return self.imported != null or self.role == .history_previous;
    }
};

/// Two handles to one persistent resource pair. The physical images swap after each submitted frame.
pub const History = struct {
    /// The contents written through `current` by the previous submitted frame. Read-only.
    previous: Resource,
    /// This frame's write target. Every frame that declares the history must write it.
    current: Resource,
    /// False on the first frame, after a descriptor change (for example a resize), and when the
    /// previous build was not submitted. `previous` then has undefined contents, and readers must
    /// select a fallback without using its values, since they can be NaN.
    valid: bool,
};

const HistoryTrack = struct {
    key: [8]u64 = @splat(0),
    parity: u1 = 0,
    /// Builder generation of the last submitted frame, which wrote the slot `previous` resolves to.
    submitted: ?u16 = null,
};

fn element(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .array => |a| a.child,
        else => T,
    };
}

/// Resolve only fields present in the pass declaration. Data and resolved handles are immutable
/// during recording, and the command buffer is supplied by the recording thread.
pub fn Context(comptime Bindings: type) type {
    return struct {
        cmd: rhi.CommandBuffer,
        bindings: Bindings,
        physical: *const [max_resources]Physical,
        const Self = @This();

        pub fn image(self: Self, comptime field: std.meta.FieldEnum(Bindings), index: usize) Image {
            return self.resolve(.image, field, index).image;
        }

        pub fn buffer(self: Self, comptime field: std.meta.FieldEnum(Bindings), index: usize) rhi.Buffer {
            return self.resolve(.buffer, field, index).buffer;
        }

        fn resolve(self: Self, comptime kind: Kind, comptime field: std.meta.FieldEnum(Bindings), index: usize) Physical {
            const value = @field(self.bindings, @tagName(field));
            comptime if (!element(@TypeOf(value)).access.supports(kind)) @compileError("Incompatible graph resource access");
            const ref = if (@typeInfo(@TypeOf(value)) == .array) value[index] else value;
            return self.physical[ref.resource.index];
        }
    };
}

pub const Builder = struct {
    resources: [max_resources]Binding = undefined,
    passes: [max_passes]Pass = undefined,
    resource_count: Index = 0,
    pass_count: Index = 0,
    generation: u16 = 0,
    revision: u64 = 0,
    history_count: Index = 0,
    // Persists across reset. The k-th history declaration of a frame continues the k-th track.
    tracks: [max_histories]HistoryTrack = @splat(.{}),

    pub fn reset(self: *Builder) void {
        self.resource_count = 0;
        self.pass_count = 0;
        self.history_count = 0;
        self.generation +%= 1;
        self.revision +%= 1;
    }

    /// A transient lives within one frame. Its first access must write, and it may share memory
    /// with other transients whose lifetimes do not overlap.
    pub fn create(self: *Builder, desc: Desc) !Resource {
        return self.addResource(.{ .desc = desc, .imported = null });
    }

    pub fn import(self: *Builder, desc: Desc, physical: Physical, initial: State) !Resource {
        if (std.meta.activeTag(desc) != std.meta.activeTag(physical)) return error.ResourceKindMismatch;
        try self.checkImportIdentity(physical, null);
        return self.addResource(.{ .desc = desc, .imported = physical, .initial = initial, .role = .imported });
    }

    fn checkImportIdentity(self: *const Builder, physical: Physical, except: ?usize) !void {
        for (self.resources[0..self.resource_count], 0..) |resource, i| {
            if (except == i) continue;
            const bound = resource.imported orelse continue;
            switch (physical) {
                .image => |p| if (bound == .image and p.texture.bits != rhi.Texture.none.bits and p.texture.bits == bound.image.texture.bits)
                    return error.DuplicateImport,
                .buffer => |p| if (bound == .buffer and p.bits != rhi.Buffer.none.bits and p.bits == bound.buffer.bits)
                    return error.DuplicateImport,
            }
        }
    }

    pub fn rebind(self: *Builder, resource: Resource, physical: Physical) !void {
        try self.validate(resource);
        const binding = &self.resources[resource.index];
        if (binding.imported == null or std.meta.activeTag(binding.desc) != std.meta.activeTag(physical))
            return error.InvalidGraphImport;
        try self.checkImportIdentity(physical, resource.index);
        binding.imported = physical;
    }

    /// Declare a resource that carries contents into the next frame. Histories are never aliased.
    /// Declare them in the same order every frame; the k-th call continues the k-th history.
    pub fn history(self: *Builder, desc: Desc) !History {
        if (self.history_count == max_histories) return error.TooManyHistories;
        if (self.resource_count + 2 > max_resources) return error.TooManyResources;
        const h = self.history_count;
        const track = &self.tracks[h];
        const key = desc.key();
        if (!std.mem.eql(u64, &track.key, &key)) track.* = .{ .key = key };
        const valid = if (track.submitted) |generation| generation +% 1 == self.generation else false;
        const previous = try self.addResource(.{ .desc = desc, .imported = null, .role = .history_previous, .history = h });
        const current = try self.addResource(.{ .desc = desc, .imported = null, .role = .history_current, .history = h, .output = true });
        self.history_count += 1;
        return .{ .previous = previous, .current = current, .valid = valid };
    }

    pub fn exportResource(self: *Builder, resource: Resource) !void {
        try self.validate(resource);
        self.resources[resource.index].output = true;
        self.revision +%= 1;
    }

    fn addResource(self: *Builder, binding: Binding) !Resource {
        if (self.resource_count == max_resources) return error.TooManyResources;
        const index = self.resource_count;
        self.resources[index] = binding;
        self.resource_count += 1;
        self.revision +%= 1;
        return .{ .index = index, .generation = self.generation };
    }

    fn validate(self: *const Builder, resource: Resource) !void {
        if (resource.generation != self.generation or resource.index >= self.resource_count) return error.InvalidGraphResource;
    }

    // Names must remain valid for the lifetime of the cached graph. Per-frame values are copied.
    pub fn addPass(self: *Builder, name: [:0]const u8, bindings: anytype, data: anytype, comptime record: fn (Context(@TypeOf(bindings)), @TypeOf(data)) anyerror!void) !void {
        return self.addPassOn(.graphics, name, bindings, data, record);
    }

    /// A pass that may run on the async compute queue beside graphics work. It declares only
    /// compute, transfer and indirect-argument accesses, and its record function must only
    /// record commands a compute queue supports. It runs on the graphics queue when async compute
    /// is off or unavailable, or when its dependencies leave no graphics work to overlap.
    pub fn addAsyncComputePass(self: *Builder, name: [:0]const u8, bindings: anytype, data: anytype, comptime record: fn (Context(@TypeOf(bindings)), @TypeOf(data)) anyerror!void) !void {
        return self.addPassOn(.compute, name, bindings, data, record);
    }

    fn addPassOn(self: *Builder, queue: Queue, name: [:0]const u8, bindings: anytype, data: anytype, comptime record: fn (Context(@TypeOf(bindings)), @TypeOf(data)) anyerror!void) !void {
        if (self.pass_count == max_passes) return error.TooManyPasses;
        const Bindings = @TypeOf(bindings);
        const Data = @TypeOf(data);
        const Invocation = struct {
            refs: Bindings,
            constants: Data,

            fn call(cmd: rhi.CommandBuffer, physical: *const [max_resources]Physical, bytes: *const Payload) anyerror!void {
                var invocation: @This() = undefined;
                @memcpy(std.mem.asBytes(&invocation), bytes[0..@sizeOf(@This())]);
                try record(.{ .cmd = cmd, .bindings = invocation.refs, .physical = physical }, invocation.constants);
            }
        };
        comptime if (@sizeOf(Invocation) > @sizeOf(Payload)) @compileError("Graph pass payload exceeds fixed capacity");
        var pass: Pass = .{ .name = name, .record = Invocation.call, .queue = queue };
        const info = @typeInfo(Bindings).@"struct";
        inline for (info.field_names, info.field_types) |field_name, field_type| {
            const value = @field(bindings, field_name);
            if (@typeInfo(field_type) == .array) {
                for (value) |ref| try self.declare(&pass, ref);
            } else try self.declare(&pass, value);
        }
        const invocation: Invocation = .{ .refs = bindings, .constants = data };
        @memcpy(pass.payload[0..@sizeOf(Invocation)], std.mem.asBytes(&invocation));
        self.passes[self.pass_count] = pass;
        self.pass_count += 1;
        self.revision +%= 1;
    }

    fn declare(self: *const Builder, pass: *Pass, ref: anytype) !void {
        const access = @TypeOf(ref).access;
        try self.validate(ref.resource);
        const binding = self.resources[ref.resource.index];
        if (!access.supports(std.meta.activeTag(binding.desc))) return error.ResourceKindMismatch;
        if (!binding.desc.allows(access)) return error.IncompatibleGraphUsage;
        if (access == .present and binding.imported == null) return error.PresentRequiresImport;
        if (binding.role == .history_previous and access.state().writes) return error.HistoryPreviousIsReadOnly;
        if (pass.queue == .compute and !access.computeQueue()) return error.AccessNotOnComputeQueue;
        const use: Use = .{ .resource = @intCast(ref.resource.index), .access = access };
        for (pass.uses[0..pass.count]) |earlier| {
            if (earlier.resource != use.resource) continue;
            if (earlier.access == use.access) return;
            return error.ConflictingPassAccess;
        }
        if (pass.count == max_uses) return error.TooManyPassResources;
        pass.uses[pass.count] = use;
        pass.count += 1;
    }
};

const Lifetime = extern struct { first: Index = unused, last: Index = unused };
const Transfer = enum(u8) { none, release, acquire };

const Transition = extern struct {
    resource: Index,
    initial: bool,
    before: State,
    after: State,
    /// Queue family ownership transfer from `source` to `destination`. A release is recorded on
    /// `source` and an acquire on `destination`, with the same layouts, ordered by a semaphore.
    transfer: Transfer = .none,
    source: Queue = .graphics,
    destination: Queue = .graphics,
};

const Boundary = struct {
    storage: [max_uses]Transition = undefined,
    count: Index = 0,

    fn items(self: *const Boundary) []const Transition {
        return self.storage[0..self.count];
    }

    fn append(self: *Boundary, barrier: Transition) void {
        self.storage[self.count] = barrier;
        self.count += 1;
    }
};

const Release = struct {
    /// Recorded after this pass, or at the `prologue` or `epilogue` slot.
    at: Index,
    transition: Transition,
};

/// One queue submission. The batches of a queue run in submission order, and a batch waits for
/// the signal of one batch of the other queue (which also covers that queue's earlier batches).
const Batch = struct {
    queue: Queue,
    /// Position among the batches of its queue.
    ordinal: Index,
    /// Ordinal of the other queue's batch this batch waits for.
    wait: Index = unused,
    passes: [max_passes]Index = undefined,
    count: Index = 0,
    /// Recorded into the caller's command buffer. Its wait is an empty submission just before.
    caller: bool = false,
    /// The frame's first graphics batch: no passes, only the prologue releases.
    prologue: bool = false,

    fn items(self: *const Batch) []const Index {
        return self.passes[0..self.count];
    }
};

const Plan = struct {
    order: [max_passes]Index = undefined,
    count: Index = 0,
    dependencies: [max_passes]PassMask = @splat(0),
    lifetimes: [max_resources]Lifetime = @splat(.{}),
    boundaries: [max_passes]Boundary = @splat(.{}),
    final: [max_resources]State = @splat(.{}),
    slots: [max_resources]Index = @splat(unused),
    queue: [max_passes]Queue = @splat(.graphics),
    position: [max_passes]Index = @splat(unused),
    users: [max_resources]PassMask = @splat(0),
    /// Some pass runs on the async compute queue.
    asynchronous: bool = false,
    /// Async compute was requested, but the schedule needed more command buffers than a frame has.
    fallback: bool = false,
    releases: [max_transfers]Release = undefined,
    release_count: Index = 0,
    batches: [max_batches]Batch = undefined,
    batch_count: Index = 0,
    /// Batch indices in submission order. The caller's batch is last.
    submission: [max_batches]Index = undefined,
    submission_count: Index = 0,
    batch_of: [max_passes]Index = @splat(unused),
    /// Timestamp query pair per pass, contiguous within each batch.
    query: [max_passes]Index = @splat(unused),

    fn compile(builder: *const Builder, asynchronous: bool) !Plan {
        if (!asynchronous) return schedule(builder, false);
        return schedule(builder, true) catch |err| switch (err) {
            error.ScheduleOverBudget, error.TooManyQueueTransfers => {
                var plan = try schedule(builder, false);
                plan.fallback = true;
                return plan;
            },
            else => return err,
        };
    }

    fn schedule(builder: *const Builder, asynchronous: bool) !Plan {
        var plan: Plan = .{};
        var last_writer: [max_resources]PassMask = @splat(0);
        var producers: [max_passes]PassMask = @splat(0);
        var live: PassMask = 0;
        for (builder.passes[0..builder.pass_count], 0..) |*pass, i| {
            const pass_bit = bit(i);
            for (pass.uses[0..pass.count]) |use| {
                const id = use.resource;
                const state = use.access.state();
                if (state.reads) producers[i] |= last_writer[id];
                if (state.writes) last_writer[id] = pass_bit;
                if (use.access == .present or use.access == .host_read) live |= pass_bit;
            }
        }
        for (builder.resources[0..builder.resource_count], 0..) |resource, id| {
            if (!resource.output) continue;
            if (!resource.preinitialized() and last_writer[id] == 0) return error.UninitializedGraphResource;
            live |= last_writer[id];
        }
        // Edges bind to the version visible at declaration time.
        var i: usize = builder.pass_count;
        while (i > 0) {
            i -= 1;
            if (live & bit(i) != 0) live |= producers[i];
        }
        for (builder.passes[0..builder.pass_count], 0..) |*pass, p| plan.queue[p] = if (asynchronous) pass.queue else .graphics;
        plan.buildDependencies(builder, live);
        var ancestors = plan.closure(builder.pass_count, live);
        if (asynchronous) {
            while (plan.demote(live, &ancestors)) {
                plan.dependencies = @splat(0);
                plan.buildDependencies(builder, live);
                ancestors = plan.closure(builder.pass_count, live);
            }
            for (0..builder.pass_count) |p| {
                if (live & bit(p) != 0 and plan.queue[p] == .compute) plan.asynchronous = true;
            }
        }
        // Passes that unblock the other queue go first, so its work can start early.
        var urgent: PassMask = 0;
        for (0..builder.pass_count) |d| {
            if (live & bit(d) == 0) continue;
            var sources = ancestors[d];
            while (sources != 0) {
                const p = @ctz(sources);
                sources &= sources - 1;
                if (plan.queue[p] != plan.queue[d]) urgent |= bit(p);
            }
        }
        var remaining = live;
        while (remaining != 0) {
            var ready: PassMask = 0;
            var candidates = remaining;
            while (candidates != 0) {
                const p = @ctz(candidates);
                candidates &= candidates - 1;
                if (plan.dependencies[p] & remaining == 0) ready |= bit(p);
            }
            if (ready == 0) return error.CyclicGraph;
            const preferred = if (ready & urgent != 0) ready & urgent else ready;
            const p: Index = @intCast(@ctz(preferred));
            plan.position[p] = plan.count;
            plan.order[plan.count] = p;
            plan.count += 1;
            remaining &= ~bit(p);
        }
        try plan.transitions(builder);
        if (plan.asynchronous) {
            try plan.batch();
        } else {
            plan.batches[0] = .{ .queue = .graphics, .ordinal = 0, .caller = true, .count = plan.count };
            @memcpy(plan.batches[0].passes[0..plan.count], plan.order[0..plan.count]);
            plan.batch_count = 1;
            plan.submission[0] = 0;
            plan.submission_count = 1;
            for (plan.order[0..plan.count]) |p| plan.batch_of[p] = 0;
        }
        var query: Index = 0;
        for (plan.submission[0..plan.submission_count]) |b| {
            for (plan.batches[b].items()) |p| {
                plan.query[p] = query;
                query += 1;
            }
        }
        return plan;
    }

    fn transitions(plan: *Plan, builder: *const Builder) !void {
        var states: [max_resources]State = @splat(.{});
        var writers: [max_resources]rhi.Scope = @splat(.{});
        var last: [max_resources]Index = @splat(unused);
        for (plan.order[0..plan.count], 0..) |p, position| {
            const pass = &builder.passes[p];
            const queue = plan.queue[p];
            for (pass.uses[0..pass.count]) |use| {
                const id = use.resource;
                const binding = builder.resources[id];
                const life = &plan.lifetimes[id];
                const first = life.first == unused;
                const before = states[id];
                var after = use.access.state();
                after.queue = queue;
                plan.users[id] |= bit(p);
                if (first) {
                    // Aliased memory holds another resource's data, so a transient is written first.
                    if (after.reads and !binding.preinitialized()) return error.UninitializedGraphResource;
                    life.first = @intCast(position);
                }
                life.last = @intCast(position);
                const image = binding.desc == .image;
                var dst = after;
                if (!after.writes) dst.scope = plan.readGroup(builder, position + 1, id, after, image);
                if (!first and before.queue != queue) {
                    // The contents move to this queue: release after the last use on the other queue.
                    var src = before;
                    src.scope = merge(before.scope, writers[id]);
                    const moved: Transition = .{ .resource = id, .initial = false, .before = src, .after = dst, .source = before.queue, .destination = queue };
                    try plan.release(last[id], moved);
                    var acquire = moved;
                    acquire.transfer = .acquire;
                    plan.boundaries[p].append(acquire);
                    // The semaphore orders and makes visible every earlier access.
                    writers[id] = .{};
                } else if (first and queue != .graphics and binding.preinitialized()) {
                    // Persistent contents enter the frame owned by the graphics queue. The source
                    // state is known only when recording.
                    const moved: Transition = .{ .resource = id, .initial = true, .before = .{}, .after = dst, .source = .graphics, .destination = queue };
                    try plan.release(prologue, moved);
                    var acquire = moved;
                    acquire.transfer = .acquire;
                    plan.boundaries[p].append(acquire);
                } else if (first or needsBarrier(before, after, image)) {
                    var src = before;
                    if (image and before.layout != after.layout) src.scope = merge(src.scope, writers[id]);
                    plan.boundaries[p].append(.{ .resource = id, .initial = first, .before = src, .after = dst, .source = queue, .destination = queue });
                }
                if (after.writes) writers[id] = after.scope;
                const same_group = !first and before.queue == queue and !after.writes and !before.writes and (!image or before.layout == after.layout);
                states[id] = after;
                if (same_group) states[id].scope = merge(before.scope, after.scope);
                last[id] = p;
                // Carry prior writes across submissions, including when the final use is a read.
                plan.final[id] = states[id];
                plan.final[id].scope = merge(states[id].scope, writers[id]);
                plan.final[id].writes = writers[id].access != 0;
            }
        }
        if (!plan.asynchronous) return;
        // Persistent contents return to the graphics queue at the end of the frame.
        for (builder.resources[0..builder.resource_count], 0..) |binding, id| {
            if (binding.role == .transient or last[id] == unused or plan.final[id].queue == .graphics) continue;
            const final = plan.final[id];
            const returned: State = .{ .scope = .{ .stages = rhi.Stage.all_commands }, .layout = final.layout, .reads = final.reads, .queue = .graphics };
            const moved: Transition = .{ .resource = @intCast(id), .initial = false, .before = final, .after = returned, .source = final.queue, .destination = .graphics };
            try plan.release(last[id], moved);
            var acquire = moved;
            acquire.transfer = .acquire;
            try plan.addRelease(epilogue, acquire);
            plan.final[id] = returned;
        }
    }

    fn release(self: *Plan, at: Index, moved: Transition) !void {
        var transition = moved;
        transition.transfer = .release;
        try self.addRelease(at, transition);
    }

    fn addRelease(self: *Plan, at: Index, transition: Transition) !void {
        if (self.release_count == max_transfers) return error.TooManyQueueTransfers;
        self.releases[self.release_count] = .{ .at = at, .transition = transition };
        self.release_count += 1;
    }

    /// Transfers recorded at one slot: releases after a pass, the prologue or the epilogue.
    fn releasesAt(self: *const Plan, at: Index, buffer: *[max_resources]Transition) []const Transition {
        var count: usize = 0;
        for (self.releases[0..self.release_count]) |item| {
            if (item.at != at) continue;
            buffer[count] = item.transition;
            count += 1;
        }
        return buffer[0..count];
    }

    fn buildDependencies(self: *Plan, builder: *const Builder, live: PassMask) void {
        var writers: [max_resources]PassMask = @splat(0);
        var readers: [max_resources]PassMask = @splat(0);
        var layouts: [max_resources]rhi.Layout = @splat(.undefined);
        var queues: [max_resources]Queue = @splat(.graphics);
        var previous_group: [max_resources]PassMask = @splat(0);
        for (builder.passes[0..builder.pass_count], 0..) |*pass, p| {
            const pass_bit = bit(p);
            if (live & pass_bit == 0) continue;
            for (pass.uses[0..pass.count]) |use| {
                const id = use.resource;
                const next = use.access.state();
                self.dependencies[p] |= writers[id];
                // A queue cannot read contents another queue owns, so a queue change ends a read
                // group like a layout change does.
                const layout_change = builder.resources[id].desc == .image and next.layout != layouts[id];
                if (layout_change or self.queue[p] != queues[id]) {
                    layouts[id] = next.layout;
                    queues[id] = self.queue[p];
                    previous_group[id] = readers[id];
                    readers[id] = 0;
                }
                self.dependencies[p] |= previous_group[id];
                if (next.writes) {
                    self.dependencies[p] |= readers[id];
                    writers[id] = pass_bit;
                    readers[id] = 0;
                    previous_group[id] = 0;
                } else {
                    readers[id] |= pass_bit;
                }
            }
        }
    }

    /// Transitive dependencies. Edges always point to earlier declared passes.
    fn closure(self: *const Plan, pass_count: usize, live: PassMask) [max_passes]PassMask {
        var ancestors: [max_passes]PassMask = @splat(0);
        for (0..pass_count) |p| {
            if (live & bit(p) == 0) continue;
            var direct = self.dependencies[p];
            ancestors[p] = direct;
            while (direct != 0) {
                const d = @ctz(direct);
                direct &= direct - 1;
                ancestors[p] |= ancestors[d];
            }
        }
        return ancestors;
    }

    /// Move a compute pass back to graphics when every graphics pass depends on it or it on them,
    /// since then it cannot overlap anything and only adds cross-queue synchronization.
    fn demote(self: *Plan, live: PassMask, ancestors: *const [max_passes]PassMask) bool {
        var demoted = false;
        var passes = live;
        while (passes != 0) {
            const p = @ctz(passes);
            passes &= passes - 1;
            if (self.queue[p] != .compute) continue;
            var others = live;
            const overlaps = while (others != 0) {
                const g = @ctz(others);
                others &= others - 1;
                if (self.queue[g] != .graphics) continue;
                if (ancestors[p] & bit(g) == 0 and ancestors[g] & bit(p) == 0) break true;
            } else false;
            if (!overlaps) {
                self.queue[p] = .graphics;
                demoted = true;
            }
        }
        return demoted;
    }

    /// Split each queue's passes into batches: a batch ends right after a pass the other queue
    /// waits for (signal early) and starts at the first pass that needs a new wait (wait late).
    fn batch(self: *Plan) !void {
        var open: [2]Index = .{ unused, unused };
        var waited: [2]i16 = .{ -1, -1 };
        var ordinals: [2]Index = .{ 0, 0 };
        // An empty first graphics batch carries the prologue releases and orders the compute queue
        // after the previous frame, whose work ends on the graphics queue.
        const first = try self.newBatch(.graphics, &ordinals, unused);
        self.batches[first].prologue = true;
        self.close(first);
        var compute_started = false;
        for (self.order[0..self.count]) |p| {
            const queue = self.queue[p];
            const q = @backingInt(queue);
            var need: i16 = -1;
            var sources = self.dependencies[p];
            while (sources != 0) {
                const d = @ctz(sources);
                sources &= sources - 1;
                if (self.queue[d] != queue) need = @max(need, self.batches[self.batch_of[d]].ordinal);
            }
            if (queue == .compute and !compute_started) {
                need = @max(need, 0);
                compute_started = true;
            }
            if (open[q] == unused or need > waited[q]) {
                if (open[q] != unused) self.close(open[q]);
                open[q] = try self.newBatch(queue, &ordinals, if (need > waited[q]) @intCast(need) else unused);
                waited[q] = @max(waited[q], need);
            }
            const b = &self.batches[open[q]];
            b.passes[b.count] = p;
            b.count += 1;
            self.batch_of[p] = open[q];
            if (self.feedsOtherQueue(p)) {
                self.close(open[q]);
                open[q] = unused;
            }
        }
        const g = @backingInt(Queue.graphics);
        const c = @backingInt(Queue.compute);
        if (open[c] != unused) self.close(open[c]);
        // The caller's batch waits for all compute work, so its signal completes the frame.
        const last: i16 = @as(i16, ordinals[c]) - 1;
        var caller = open[g];
        if (caller == unused or waited[g] < last) {
            if (caller != unused) self.close(caller);
            caller = try self.newBatch(.graphics, &ordinals, if (last > waited[g]) @intCast(last) else unused);
        }
        self.batches[caller].caller = true;
        self.close(caller);
        var graphics_buffers: usize = 0;
        var compute_buffers: usize = 0;
        for (self.batches[0..self.batch_count]) |b| {
            if (b.caller) continue;
            const recorded = b.count != 0 or (b.prologue and self.hasReleasesAt(prologue));
            if (!recorded) continue;
            if (b.queue == .graphics) graphics_buffers += 1 else compute_buffers += 1;
        }
        if (graphics_buffers > max_graphics_buffers or compute_buffers > max_compute_buffers) return error.ScheduleOverBudget;
    }

    fn hasReleasesAt(self: *const Plan, at: Index) bool {
        for (self.releases[0..self.release_count]) |item| {
            if (item.at == at) return true;
        }
        return false;
    }

    fn newBatch(self: *Plan, queue: Queue, ordinals: *[2]Index, wait: Index) !Index {
        if (self.batch_count == max_batches) return error.ScheduleOverBudget;
        const index = self.batch_count;
        self.batches[index] = .{ .queue = queue, .ordinal = ordinals[@backingInt(queue)], .wait = wait };
        ordinals[@backingInt(queue)] += 1;
        self.batch_count += 1;
        return index;
    }

    fn close(self: *Plan, b: Index) void {
        self.submission[self.submission_count] = b;
        self.submission_count += 1;
    }

    fn feedsOtherQueue(self: *const Plan, p: usize) bool {
        for (self.order[0..self.count]) |d| {
            if (self.dependencies[d] & bit(p) != 0 and self.queue[d] != self.queue[p]) return true;
        }
        return false;
    }

    /// Whether every command of pass `u` completes before pass `v` starts: on one queue through
    /// barriers in submission order, across queues through a batch wait at or before `v`'s batch
    /// for a signal at or after `u`'s batch.
    fn ordered(self: *const Plan, u: usize, v: usize) bool {
        if (u == v) return false;
        if (self.queue[u] == self.queue[v]) return self.position[u] < self.position[v];
        const signal = self.batches[self.batch_of[u]].ordinal;
        const target = self.batches[self.batch_of[v]];
        for (self.batches[0..self.batch_count]) |b| {
            if (b.queue != target.queue or b.ordinal > target.ordinal or b.wait == unused) continue;
            if (b.wait >= signal) return true;
        }
        return false;
    }

    fn allBefore(self: *const Plan, a: PassMask, b: PassMask) bool {
        var first = a;
        while (first != 0) {
            const u = @ctz(first);
            first &= first - 1;
            var second = b;
            while (second != 0) {
                const v = @ctz(second);
                second &= second - 1;
                if (!self.ordered(u, v)) return false;
            }
        }
        return true;
    }

    /// Whether two resources can be in use at the same time on the GPU, including on two queues.
    fn concurrent(self: *const Plan, a: usize, b: usize) bool {
        return !(self.allBefore(self.users[a], self.users[b]) or self.allBefore(self.users[b], self.users[a]));
    }

    fn readGroup(self: *const Plan, builder: *const Builder, start: usize, id: Index, after: State, image: bool) rhi.Scope {
        var scope = after.scope;
        for (self.order[start..self.count]) |p| {
            const pass = &builder.passes[p];
            for (pass.uses[0..pass.count]) |use| {
                if (use.resource != id) continue;
                const next = use.access.state();
                if (next.writes or (image and next.layout != after.layout) or self.queue[p] != after.queue) return scope;
                scope = merge(scope, next.scope);
            }
        }
        return scope;
    }
};

fn bit(i: usize) u64 {
    return @as(u64, 1) << @as(u6, @intCast(i));
}

fn resourceBit(i: usize) ResourceMask {
    return @as(ResourceMask, 1) << @as(u6, @intCast(i));
}

fn needsBarrier(before: State, after: State, image: bool) bool {
    return (image and before.layout != after.layout) or
        (before.scope.stages != 0 and (before.writes or after.writes));
}

/// Complete a first-use candidate with the state the resource enters the frame with.
/// `discard` permits reading undefined contents, which only an invalid history does. With
/// `asynchronous`, the source stages also include the destination stages, so the barrier chains to
/// the batch's semaphore wait that orders accesses from the other queue.
fn resolveBarrier(candidate: Transition, initial: State, image: bool, discard: bool, asynchronous: bool) !?Transition {
    if (!candidate.initial) return candidate;
    if (image and initial.layout == .undefined and candidate.after.reads and !discard) return error.UninitializedGraphResource;
    var barrier = candidate;
    const chain: rhi.Scope = .{ .stages = candidate.after.scope.stages };
    if (candidate.transfer != .none) {
        // Persistent contents move from the graphics queue to the first user's queue.
        if (image and initial.layout == .undefined) {
            // Nothing to keep, so no ownership transfer: discard on the first user's queue.
            if (candidate.transfer == .release) return null;
            barrier.transfer = .none;
            barrier.source = candidate.destination;
            barrier.before = .{ .scope = chain, .queue = candidate.destination };
            return barrier;
        }
        barrier.before = initial;
        barrier.before.layout = initial.layout;
        return barrier;
    }
    var start = initial;
    if (initial.queue != candidate.after.queue) {
        // The previous frame used the memory on the other queue, and the frame's semaphores order
        // it. Only transients get here, and their first access writes, so the contents go.
        if (!image) return null;
        start = .{ .scope = chain, .queue = candidate.after.queue };
    } else if (asynchronous) {
        start.scope = merge(start.scope, chain);
    }
    if (!needsBarrier(start, candidate.after, image)) return null;
    barrier.before = start;
    return barrier;
}

const Placed = struct { heap: rhi.AliasHeap, offset: u64 };

fn rangesOverlap(a_offset: u64, a_size: u64, b_offset: u64, b_size: u64) bool {
    return a_offset < b_offset + b_size and b_offset < a_offset + a_size;
}

/// Memory layout of the transients, derived from the plan and cached with it.
const Placement = struct {
    /// Alias heap per resource, or `unused` when the resource owns its memory.
    heap: [max_resources]Index = @splat(unused),
    offset: [max_resources]u64 = @splat(0),
    /// Required size of every live transient, placed or not.
    size: [max_resources]u64 = @splat(0),
    /// Source state of the first barrier of a placed resource: every access to overlapping memory.
    before: [max_resources]State = @splat(.{}),
    heap_size: [max_alias_heaps]u64 = @splat(0),
    heap_bits: [max_alias_heaps]u32 = @splat(0),
    heap_kind: [max_alias_heaps]Kind = @splat(.image),
    heap_count: Index = 0,
    memory: rhi.TransientMemory = .{
        .aliasing = false,
        .resources = 0,
        .aliased_resources = 0,
        .heaps = 0,
        .unaliased_bytes = 0,
        .aliased_bytes = 0,
        .allocated_bytes = 0,
        .reduction_percent = 0,
    },

    fn eligible(binding: Binding, requirements: rhi.MemoryRequirements) bool {
        if (binding.role != .transient or binding.output or requirements.dedicated) return false;
        return switch (binding.desc) {
            .image => true,
            .buffer => |d| d.memory == .device and !d.device_address,
        };
    }

    /// Greedy interval colouring: largest first, each at the lowest aligned offset that does not
    /// overlap a resource with an overlapping lifetime. Images and buffers use separate heaps, so
    /// linear and optimal resources never share memory and bufferImageGranularity cannot apply.
    fn compute(builder: *const Builder, plan: *const Plan, requirements: *const [max_resources]?rhi.MemoryRequirements) Placement {
        var self: Placement = .{};
        var order: [max_resources]Index = undefined;
        var count: usize = 0;
        var unaliased: u64 = 0;
        var resources: u32 = 0;
        for (builder.resources[0..builder.resource_count], 0..) |binding, id| {
            const req = requirements[id] orelse continue;
            self.size[id] = req.size;
            unaliased += req.size;
            resources += 1;
            if (!eligible(binding, req)) continue;
            // Insertion sort by size, then by first use, keeps the layout deterministic.
            var at = count;
            while (at > 0) : (at -= 1) {
                const other = order[at - 1];
                const other_size = self.size[other];
                if (other_size > req.size or (other_size == req.size and plan.lifetimes[other].first <= plan.lifetimes[id].first)) break;
                order[at] = other;
            }
            order[at] = @intCast(id);
            count += 1;
        }
        var placed: [max_resources]Index = undefined;
        var placed_count: usize = 0;
        for (order[0..count]) |id| {
            const req = requirements[id].?;
            const kind = std.meta.activeTag(builder.resources[id].desc);
            const g = for (0..self.heap_count) |existing| {
                if (self.heap_kind[existing] == kind and self.heap_bits[existing] & req.type_bits != 0) break existing;
            } else if (self.heap_count < max_alias_heaps) new: {
                const fresh = self.heap_count;
                self.heap_count += 1;
                self.heap_kind[fresh] = kind;
                self.heap_bits[fresh] = req.type_bits;
                break :new fresh;
            } else continue;
            self.heap_bits[g] &= req.type_bits;
            var offset: u64 = 0;
            search: while (true) {
                offset = std.mem.alignForward(u64, offset, req.alignment);
                for (placed[0..placed_count]) |other| {
                    if (self.heap[other] != g or !plan.concurrent(id, other)) continue;
                    if (!rangesOverlap(offset, req.size, self.offset[other], self.size[other])) continue;
                    offset = self.offset[other] + self.size[other];
                    continue :search;
                }
                break;
            }
            self.heap[id] = @intCast(g);
            self.offset[id] = offset;
            self.heap_size[g] = @max(self.heap_size[g], offset + req.size);
            placed[placed_count] = id;
            placed_count += 1;
        }
        // Accesses from earlier in this frame and, through the same queue, from the previous frame.
        // Accesses on the other queue are ordered by semaphores and cannot appear in a barrier.
        for (placed[0..placed_count]) |id| {
            const queue = plan.queue[plan.order[plan.lifetimes[id].first]];
            var scope: rhi.Scope = .{};
            for (placed[0..placed_count]) |other| {
                if (self.heap[other] != self.heap[id]) continue;
                if (!rangesOverlap(self.offset[id], self.size[id], self.offset[other], self.size[other])) continue;
                if (plan.final[other].queue == queue) scope = merge(scope, plan.final[other].scope);
            }
            self.before[id] = .{ .scope = scope, .layout = .undefined, .writes = true, .queue = queue };
        }
        var aliased = unaliased;
        for (placed[0..placed_count]) |id| aliased -= self.size[id];
        for (self.heap_size[0..self.heap_count]) |size| aliased += size;
        self.memory = .{
            .aliasing = false,
            .resources = resources,
            .aliased_resources = @intCast(placed_count),
            .heaps = self.heap_count,
            .unaliased_bytes = unaliased,
            .aliased_bytes = aliased,
            .allocated_bytes = unaliased,
            .reduction_percent = if (unaliased == 0) 0 else 100 * (1 - @as(f64, @floatFromInt(aliased)) / @as(f64, @floatFromInt(unaliased))),
        };
        return self;
    }

    fn isPlaced(self: *const Placement, id: usize) bool {
        return self.heap[id] != unused;
    }
};

fn queryRequirements(desc: Desc) anyerror!rhi.MemoryRequirements {
    return switch (desc) {
        .image => |d| rhi.textureRequirements(d),
        .buffer => |d| rhi.bufferRequirements(d),
    };
}

const PoolSlot = struct {
    key: [8]u64,
    value: Physical,
    sampled: ?rhi.BindingSlot = null,
    storage: ?rhi.BindingSlot = null,
    state: State = .{},
    retiring: bool = false,

    /// With `at`, bind the resource inside an alias heap instead of allocating its own memory.
    fn create(desc: Desc, at: ?Placed) !PoolSlot {
        switch (desc) {
            .buffer => |d| {
                const buffer = if (at) |p| try rhi.createPlacedBuffer(d, p.heap, p.offset) else try rhi.createBuffer(d);
                return .{ .key = desc.key(), .value = .{ .buffer = buffer } };
            },
            .image => |d| {
                const texture = if (at) |p| try rhi.createPlacedTexture(d, p.heap, p.offset) else try rhi.createTexture(d);
                errdefer rhi.destroyTexture(texture) catch {};
                var result: PoolSlot = .{ .key = desc.key(), .value = .{ .image = .{ .texture = texture } } };
                if (!d.usage.color_attachment and !d.usage.depth_stencil_attachment and !d.usage.sampled and !d.usage.storage)
                    return result;
                const view = try rhi.createTextureView(.{
                    .texture = texture,
                    .range = desc.range(),
                    .name = d.name,
                    .kind = if (d.kind == .image_3d) .view_3d else if (d.layers > 1) .array_2d else .view_2d,
                });
                errdefer rhi.destroyTextureView(view) catch {};
                result.value.image.view = view;
                if (d.usage.sampled) {
                    result.sampled = try rhi.registerTexture(view, .sampled_image);
                    errdefer rhi.retireBinding(result.sampled.?) catch {};
                    result.value.image.sampled = try rhi.bindingIndex(result.sampled.?);
                }
                errdefer if (result.sampled) |slot| rhi.retireBinding(slot) catch {};
                if (d.usage.storage) {
                    result.storage = try rhi.registerTexture(view, .storage_image);
                    errdefer rhi.retireBinding(result.storage.?) catch {};
                    result.value.image.storage = try rhi.bindingIndex(result.storage.?);
                }
                return result;
            },
        }
    }

    fn retire(self: *PoolSlot) !void {
        self.retiring = true;
        if (self.sampled) |slot| {
            try rhi.retireBinding(slot);
            self.sampled = null;
        }
        if (self.storage) |slot| {
            try rhi.retireBinding(slot);
            self.storage = null;
        }
        switch (self.value) {
            .buffer => |buffer| try rhi.destroyBuffer(buffer),
            .image => |*image| {
                if (image.view.bits != rhi.TextureView.none.bits) {
                    try rhi.destroyTextureView(image.view);
                    image.view = .none;
                }
                try rhi.destroyTexture(image.texture);
            },
        }
    }
};

const ResourceSignature = struct {
    name: [:0]const u8,
    key: [8]u64,
    role: Role,
    output: bool,
};

const PassSignature = struct {
    name: [:0]const u8,
    record: Record,
    uses: [max_uses]Use,
    count: Index,
    queue: Queue,
};

const Signature = struct {
    hash: u64,
    resource_count: Index,
    pass_count: Index,
    asynchronous: bool,
    resources: [max_resources]ResourceSignature = undefined,
    passes: [max_passes]PassSignature = undefined,

    fn capture(builder: *const Builder, asynchronous: bool) Signature {
        var signature: Signature = .{ .hash = 0, .resource_count = builder.resource_count, .pass_count = builder.pass_count, .asynchronous = asynchronous };
        var hash = std.hash.Wyhash.init(0);
        hash.update(&.{ builder.resource_count, builder.pass_count, @intFromBool(asynchronous) });
        for (builder.resources[0..builder.resource_count], 0..) |resource, i| {
            const name = resource.desc.name();
            const key = resource.desc.key();
            signature.resources[i] = .{ .name = name, .key = key, .role = resource.role, .output = resource.output };
            hash.update(name);
            hash.update(&.{0});
            hash.update(std.mem.asBytes(&key));
            hash.update(&.{ @backingInt(resource.role), @intFromBool(resource.output) });
        }
        for (builder.passes[0..builder.pass_count], 0..) |*pass, i| {
            signature.passes[i] = .{ .name = pass.name, .record = pass.record, .uses = pass.uses, .count = pass.count, .queue = pass.queue };
            hash.update(pass.name);
            hash.update(&.{0});
            const address = @intFromPtr(pass.record);
            hash.update(std.mem.asBytes(&address));
            hash.update(&.{ pass.count, @backingInt(pass.queue) });
            hash.update(std.mem.sliceAsBytes(pass.uses[0..pass.count]));
        }
        signature.hash = hash.final();
        return signature;
    }

    fn matches(a: *const Signature, b: *const Signature) bool {
        if (a.hash != b.hash or a.resource_count != b.resource_count or a.pass_count != b.pass_count or a.asynchronous != b.asynchronous) return false;
        for (a.resources[0..a.resource_count], b.resources[0..b.resource_count]) |x, y| {
            if (x.role != y.role or x.output != y.output or !std.mem.eql(u64, &x.key, &y.key) or
                !std.mem.eql(u8, x.name, y.name)) return false;
        }
        for (a.passes[0..a.pass_count], b.passes[0..b.pass_count]) |*x, *y| {
            if (x.record != y.record or x.count != y.count or x.queue != y.queue or !std.mem.eql(u8, x.name, y.name) or
                !std.mem.eql(u8, std.mem.sliceAsBytes(x.uses[0..x.count]), std.mem.sliceAsBytes(y.uses[0..y.count]))) return false;
        }
        return true;
    }
};

pub const Graph = struct {
    timings: ?*GpuTimings = null,
    builder: Builder = .{},
    signature: ?Signature = null,
    compiled_revision: u64 = 0,
    provisioned: bool = false,
    recorded_paranoid: ?bool = null,
    plan: Plan = undefined,
    pool: [max_resources]?PoolSlot = @splat(null),
    recorded: [max_passes]Boundary = @splat(.{}),
    paranoid: bool = false,
    /// Share memory between transients with disjoint lifetimes. Turn it off, alone or with
    /// `paranoid`, to bisect an image difference. Takes effect at the next provision.
    aliasing: bool = true,
    /// Run async compute passes on the compute queue. Turn it off, alone or with `paranoid` and
    /// `aliasing`, to bisect an image difference. Takes effect at the next compile.
    async_compute: AsyncCompute = .auto,
    /// Replaced by CPU tests. The default asks the device.
    async_support: *const fn () rhi.AsyncComputeSupport = rhi.asyncComputeSupport,
    /// Replaced by CPU tests. The default asks the device without creating resources.
    requirements: *const fn (Desc) anyerror!rhi.MemoryRequirements = queryRequirements,
    placement: Placement = .{},
    provisioned_aliasing: bool = false,
    heaps: [max_alias_heaps]?rhi.AliasHeap = @splat(null),
    placed: [max_resources]?PoolSlot = @splat(null),
    histories: [max_histories][2]?PoolSlot = @splat(@splat(null)),
    history_states: [max_histories][2]State = @splat(@splat(.{})),

    /// Whether the next compile may place passes on the async compute queue.
    pub fn asyncComputeEnabled(self: *const Graph) bool {
        const support = self.async_support();
        return support.available and switch (self.async_compute) {
            .auto => support.default_enabled,
            .on => true,
            .off => false,
        };
    }

    /// Compile the CPU plan and the transient memory layout. Returns true on a structural cache hit.
    pub fn compile(self: *Graph) !bool {
        const asynchronous = self.asyncComputeEnabled();
        const signature = Signature.capture(&self.builder, asynchronous);
        if (self.signature) |*previous| {
            if (previous.matches(&signature)) {
                self.compiled_revision = self.builder.revision;
                return true;
            }
        }
        const plan = try Plan.compile(&self.builder, asynchronous);
        var requirements: [max_resources]?rhi.MemoryRequirements = @splat(null);
        for (self.builder.resources[0..self.builder.resource_count], 0..) |resource, id| {
            if (resource.role == .transient and plan.lifetimes[id].first != unused)
                requirements[id] = try self.requirements(resource.desc);
        }
        // The previous plan stays intact until the new one is complete.
        self.signature = null;
        self.plan = plan;
        self.placement = Placement.compute(&self.builder, &self.plan, &requirements);
        self.signature = signature;
        self.compiled_revision = self.builder.revision;
        self.provisioned = false;
        self.recorded_paranoid = null;
        return false;
    }

    /// Materialize transient and history resources outside frame recording. A provisioned cache
    /// hit is a no-op, so no memory is allocated in a frame unless the graph shape changes.
    pub fn provision(self: *Graph) !void {
        if (!self.isCompiled()) return error.UncompiledGraph;
        if (self.provisioned and self.provisioned_aliasing == self.aliasing) return;
        self.provisioned = false;
        try self.retirePlaced();
        const plan = &self.plan;
        const placement = &self.placement;
        const aliasing = self.aliasing;
        plan.slots = @splat(unused);
        var reserved: ResourceMask = 0;

        // Reserve existing exact matches first so new allocations cannot evict them.
        for (self.builder.resources[0..self.builder.resource_count], 0..) |resource, id| {
            if (!self.pooled(resource, id, aliasing)) continue;
            const key = resource.desc.key();
            for (&self.pool, 0..) |*entry, slot| {
                if (reserved & resourceBit(slot) != 0) continue;
                if (entry.*) |*existing| {
                    if (existing.retiring or !std.mem.eql(u64, &existing.key, &key)) continue;
                    plan.slots[id] = @intCast(slot);
                    reserved |= resourceBit(slot);
                    break;
                }
            }
        }
        for (self.builder.resources[0..self.builder.resource_count], 0..) |resource, id| {
            if (!self.pooled(resource, id, aliasing) or plan.slots[id] != unused) continue;
            const slot = @ctz(~reserved);
            const entry = &self.pool[slot];
            if (entry.*) |*old| try old.retire();
            entry.* = null;
            entry.* = try PoolSlot.create(resource.desc, null);
            plan.slots[id] = @intCast(slot);
            reserved |= resourceBit(slot);
        }
        // Release what this shape no longer uses, so the reported savings are real memory.
        for (&self.pool, 0..) |*entry, slot| {
            if (reserved & resourceBit(slot) != 0) continue;
            if (entry.*) |*old| try old.retire();
            entry.* = null;
        }
        if (aliasing) {
            for (0..placement.heap_count) |g| {
                self.heaps[g] = try rhi.createAliasHeap(.{
                    .size = placement.heap_size[g],
                    .type_bits = placement.heap_bits[g],
                    .name = if (placement.heap_kind[g] == .image) "Render graph image alias heap" else "Render graph buffer alias heap",
                });
            }
            for (self.builder.resources[0..self.builder.resource_count], 0..) |resource, id| {
                if (!placement.isPlaced(id)) continue;
                self.placed[id] = try PoolSlot.create(resource.desc, .{ .heap = self.heaps[placement.heap[id]].?, .offset = placement.offset[id] });
            }
        }
        try self.provisionHistories();
        var memory = placement.memory;
        memory.aliasing = aliasing;
        memory.allocated_bytes = if (aliasing) memory.aliased_bytes else memory.unaliased_bytes;
        // Helper graphs without transients (readback, clears) must not hide the frame graph's numbers.
        if (memory.resources != 0) rhi.reportTransientMemory(memory);
        self.provisioned_aliasing = aliasing;
        self.provisioned = true;
    }

    fn pooled(self: *const Graph, resource: Binding, id: usize, aliasing: bool) bool {
        return resource.role == .transient and self.plan.lifetimes[id].first != unused and
            !(aliasing and self.placement.isPlaced(id));
    }

    fn provisionHistories(self: *Graph) !void {
        for (self.builder.resources[0..self.builder.resource_count]) |resource| {
            if (resource.role != .history_current) continue;
            const key = resource.desc.key();
            for (&self.histories[resource.history], &self.history_states[resource.history]) |*entry, *state| {
                if (entry.*) |*existing| {
                    if (std.mem.eql(u64, &existing.key, &key)) continue;
                    try existing.retire();
                    entry.* = null;
                }
                entry.* = try PoolSlot.create(resource.desc, null);
                state.* = .{};
            }
        }
    }

    fn retirePlaced(self: *Graph) !void {
        // Placed resources go first. Deferred destruction runs in retirement order.
        for (&self.placed) |*entry| {
            if (entry.*) |*slot| try slot.retire();
            entry.* = null;
        }
        for (&self.heaps) |*entry| {
            if (entry.*) |heap| try rhi.destroyAliasHeap(heap);
            entry.* = null;
        }
    }

    fn historySlot(self: *const Graph, resource: Binding) u1 {
        const parity = self.builder.tracks[resource.history].parity;
        return if (resource.role == .history_current) parity else parity ^ 1;
    }

    fn physicalOf(self: *const Graph, id: usize) ?Physical {
        const resource = self.builder.resources[id];
        return switch (resource.role) {
            .imported => resource.imported.?,
            .transient => if (self.provisioned_aliasing and self.placement.isPlaced(id))
                self.placed[id].?.value
            else if (self.plan.slots[id] != unused)
                self.pool[self.plan.slots[id]].?.value
            else
                null,
            .history_previous, .history_current => self.histories[resource.history][self.historySlot(resource)].?.value,
        };
    }

    /// State before the first pass of this frame, given what earlier submissions left behind.
    fn initialState(self: *const Graph, id: usize) State {
        const resource = self.builder.resources[id];
        return switch (resource.role) {
            .imported => resource.initial,
            .transient => if (self.provisioned_aliasing and self.placement.isPlaced(id))
                self.placement.before[id]
            else if (self.plan.slots[id] != unused)
                self.pool[self.plan.slots[id]].?.state
            else
                .{},
            .history_previous, .history_current => self.history_states[resource.history][self.historySlot(resource)],
        };
    }

    fn isCompiled(self: *const Graph) bool {
        return self.signature != null and self.compiled_revision == self.builder.revision;
    }

    /// Record the frame. Without async compute everything goes into `cmd`. With it, the graph
    /// records and submits its earlier batches itself (graphics and compute), records the last
    /// graphics batch into `cmd`. Its submission also waits for any remaining compute work.
    /// Additional waits the caller passes with `cmd` cover only that last batch.
    pub fn execute(self: *Graph, cmd: rhi.CommandBuffer) !void {
        if (!self.isCompiled()) return error.UncompiledGraph;
        if (!self.provisioned) return error.UnprovisionedGraph;
        self.recorded_paranoid = null;
        const plan = &self.plan;
        var physical: [max_resources]Physical = undefined;
        for (0..self.builder.resource_count) |id| {
            if (self.physicalOf(id)) |value| physical[id] = value;
        }
        var families: [2]u32 = .{ 0, 0 };
        if (plan.asynchronous) {
            families = .{ try rhi.queueFamilyIndex(.graphics), try rhi.queueFamilyIndex(.compute) };
            try self.checkAcquiredImports();
        }
        if (self.timings) |timings| try timings.begin(plan.count, plan.asynchronous);
        // Finish recording before submitting anything. The CPU cost of recording one batch
        // must not delay the launch of another independent batch on the GPU.
        var commands: [max_batches]rhi.CommandBuffer = @splat(.none);
        const submission = plan.submission[0..plan.submission_count];
        const caller = &plan.batches[submission[submission.len - 1]];
        for (submission) |b| {
            const batch = &plan.batches[b];
            if (batch.caller) {
                try self.recordBatch(cmd, batch, &physical, families);
            } else if (batch.count != 0 or (batch.prologue and plan.hasReleasesAt(prologue))) {
                commands[b] = try rhi.beginCommands(batch.queue.native(), 0);
                try self.recordBatch(commands[b], batch, &physical, families);
                try rhi.endCommands(commands[b]);
            }
        }
        var values: [2][max_batches]u64 = undefined;
        for (submission[0 .. submission.len - 1]) |b| {
            const batch = &plan.batches[b];
            var wait: [1]rhi.SubmitWait = undefined;
            const count: usize = @intFromBool(commands[b].bits != rhi.CommandBuffer.none.bits);
            values[@backingInt(batch.queue)][batch.ordinal] = try rhi.submit(batch.queue.native(), commands[b..][0..count], waitFor(batch, &values, &wait));
        }
        if (caller.wait != unused)
            try rhi.setCommandDependency(cmd, .compute, values[@backingInt(Queue.compute)][caller.wait]);
        self.recorded_paranoid = self.paranoid;
    }

    fn waitFor(batch: *const Batch, values: *const [2][max_batches]u64, storage: *[1]rhi.SubmitWait) []const rhi.SubmitWait {
        if (batch.wait == unused) return &.{};
        const source: Queue = if (batch.queue == .graphics) .compute else .graphics;
        storage[0] = .{ .queue = source.native(), .value = values[@backingInt(source)][batch.wait] };
        return storage;
    }

    /// The caller's waits (a swapchain acquire) reach only its own batch, so acquired images
    /// must not be touched earlier.
    fn checkAcquiredImports(self: *const Graph) !void {
        const acquired = State.acquired();
        for (self.builder.resources[0..self.builder.resource_count], 0..) |resource, id| {
            if (resource.role != .imported or self.plan.lifetimes[id].first == unused) continue;
            const initial = resource.initial;
            if (initial.layout != acquired.layout or initial.writes or initial.scope.stages != acquired.scope.stages or initial.scope.access != acquired.scope.access) continue;
            const first = self.plan.order[self.plan.lifetimes[id].first];
            if (!self.plan.batches[self.plan.batch_of[first]].caller) return error.AcquiredImageOutsideCallerBatch;
        }
    }

    fn recordBatch(self: *Graph, cmd: rhi.CommandBuffer, batch: *const Batch, physical: *const [max_resources]Physical, families: [2]u32) !void {
        const plan = &self.plan;
        var transfers: [max_resources]Transition = undefined;
        if (batch.count != 0) {
            if (self.timings) |timings| try timings.reset(cmd, plan.query[batch.passes[0]], batch.count, batch.queue == .compute);
        }
        if (batch.prologue) try self.emit(cmd, plan.releasesAt(prologue, &transfers), physical, families, null, false);
        for (batch.items()) |p| {
            const pass = &self.builder.passes[p];
            const compute = batch.queue == .compute;
            if (self.timings) |timings| try timings.stamp(cmd, plan.query[p], pass.name, compute, false);
            const actual = &self.recorded[p];
            actual.count = 0;
            try self.emit(cmd, plan.boundaries[p].items(), physical, families, actual, self.paranoid and plan.position[p] != 0);
            try rhi.beginLabel(cmd, pass.name.ptr);
            try pass.record(cmd, physical, &pass.payload);
            try rhi.endLabel(cmd);
            if (self.timings) |timings| try timings.stamp(cmd, plan.query[p], pass.name, compute, true);
            try self.emit(cmd, plan.releasesAt(@intCast(p), &transfers), physical, families, null, false);
        }
        if (batch.caller) try self.emit(cmd, plan.releasesAt(epilogue, &transfers), physical, families, null, false);
    }

    /// Record one barrier batch. Releases keep only their source scope and acquires only their
    /// destination scope, as the other half is ignored.
    fn emit(self: *const Graph, cmd: rhi.CommandBuffer, candidates: []const Transition, physical: *const [max_resources]Physical, families: [2]u32, actual: ?*Boundary, paranoid: bool) !void {
        var buffers: [max_resources]rhi.BufferBarrier = undefined;
        var textures: [max_resources]rhi.TextureBarrier = undefined;
        var buffer_count: usize = 0;
        var texture_count: usize = 0;
        for (candidates) |candidate| {
            const id = candidate.resource;
            const binding = self.builder.resources[id];
            const initial = if (candidate.initial) self.initialState(id) else State{};
            const barrier = (try resolveBarrier(candidate, initial, binding.desc == .image, binding.role == .history_previous, self.plan.asynchronous)) orelse continue;
            if (actual) |recorded| recorded.append(barrier);
            var src = barrier.before.scope;
            var dst = barrier.after.scope;
            var ownership: rhi.Ownership = .{};
            if (barrier.transfer != .none) {
                ownership = .{ .source = families[@backingInt(barrier.source)], .destination = families[@backingInt(barrier.destination)] };
                if (barrier.transfer == .release) dst = .{} else src = .{};
            }
            switch (physical[id]) {
                .buffer => |buffer| {
                    buffers[buffer_count] = .{ .buffer = buffer, .src = src, .dst = dst, .ownership = ownership };
                    buffer_count += 1;
                },
                .image => |image| {
                    textures[texture_count] = .{
                        .texture = image.texture,
                        .src = src,
                        .dst = dst,
                        .ownership = ownership,
                        .old_layout = barrier.before.layout,
                        .new_layout = barrier.after.layout,
                        .range = binding.desc.range(),
                    };
                    texture_count += 1;
                },
            }
        }
        const full: rhi.Scope = .{ .stages = rhi.Stage.all_commands, .access = rhi.Access.memory_read | rhi.Access.memory_write };
        if (paranoid or buffer_count != 0 or texture_count != 0)
            try rhi.pipelineBarrier(cmd, if (paranoid) &.{.{ .src = full, .dst = full }} else &.{}, buffers[0..buffer_count], textures[0..texture_count]);
    }

    /// Only advance persistent pool state after the caller successfully submits the commands.
    pub fn submitted(self: *Graph) void {
        std.debug.assert(self.isCompiled() and self.recorded_paranoid != null);
        self.advance();
    }

    /// Carry final states into the next frame and swap the history pairs.
    fn advance(self: *Graph) void {
        const builder = &self.builder;
        for (self.plan.slots[0..builder.resource_count], 0..) |slot, id| {
            if (slot != unused) self.pool[slot].?.state = self.plan.final[id];
        }
        for (builder.resources[0..builder.resource_count], 0..) |resource, id| {
            if (resource.role != .history_previous and resource.role != .history_current) continue;
            if (self.plan.lifetimes[id].first == unused) continue;
            self.history_states[resource.history][self.historySlot(resource)] = self.plan.final[id];
        }
        for (builder.tracks[0..builder.history_count]) |*track| {
            track.parity ^= 1;
            track.submitted = builder.generation;
        }
    }

    pub fn retire(self: *Graph) !void {
        self.signature = null;
        self.provisioned = false;
        for (&self.pool) |*entry| {
            if (entry.*) |*slot| try slot.retire();
            entry.* = null;
        }
        try self.retirePlaced();
        for (&self.histories) |*pair| {
            for (pair) |*entry| {
                if (entry.*) |*slot| try slot.retire();
                entry.* = null;
            }
        }
        self.history_states = @splat(@splat(.{}));
        self.builder.tracks = @splat(.{});
    }

    pub fn writeJson(self: *const Graph, writer: *std.Io.Writer) !void {
        if (!self.isCompiled()) return error.UncompiledGraph;
        const paranoid = self.recorded_paranoid orelse return error.NoGraphRecording;
        var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
        try json.beginObject();
        try json.objectField("passes");
        try json.beginArray();
        for (self.builder.passes[0..self.builder.pass_count], 0..) |*pass, i| {
            const p: Index = @intCast(i);
            const batch = self.plan.batch_of[p];
            try json.write(.{
                .id = p,
                .name = pass.name,
                .order = std.mem.findScalar(Index, self.plan.order[0..self.plan.count], p),
                .requested_queue = pass.queue,
                .queue = self.plan.queue[p],
                .batch = if (batch == unused) null else @as(?Index, batch),
                .uses = pass.uses[0..pass.count],
            });
        }
        try json.endArray();
        try json.objectField("resources");
        try json.beginArray();
        for (self.builder.resources[0..self.builder.resource_count], 0..) |resource, id| {
            const life = self.plan.lifetimes[id];
            try json.write(.{
                .id = id,
                .name = resource.desc.name(),
                .kind = std.meta.activeTag(resource.desc),
                .image = if (resource.desc == .image) .{
                    .width = resource.desc.image.width,
                    .height = resource.desc.image.height,
                    .depth = resource.desc.image.depth,
                    .format = resource.desc.image.format,
                    .mips = resource.desc.image.mip_count,
                    .layers = resource.desc.image.layers,
                    .usage = @as(u32, @bitCast(resource.desc.image.usage)),
                } else null,
                .buffer = if (resource.desc == .buffer) .{
                    .size = resource.desc.buffer.size,
                    .usage = @as(u32, @bitCast(resource.desc.buffer.usage)),
                    .memory = resource.desc.buffer.memory,
                } else null,
                .imported = resource.imported != null,
                .role = resource.role,
                .output = resource.output,
                .first = if (life.first == unused) null else @as(?Index, life.first),
                .last = if (life.last == unused) null else @as(?Index, life.last),
                .alias = if (self.provisioned_aliasing and self.placement.isPlaced(id)) .{
                    .heap = self.placement.heap[id],
                    .offset = self.placement.offset[id],
                    .size = self.placement.size[id],
                } else null,
            });
        }
        try json.endArray();
        try json.objectField("alias_heaps");
        try json.beginArray();
        if (self.provisioned_aliasing) {
            for (0..self.placement.heap_count) |g| {
                try json.write(.{ .id = g, .kind = self.placement.heap_kind[g], .size = self.placement.heap_size[g] });
            }
        }
        try json.endArray();
        try json.objectField("memory");
        var memory = self.placement.memory;
        memory.aliasing = self.provisioned_aliasing;
        memory.allocated_bytes = if (memory.aliasing) memory.aliased_bytes else memory.unaliased_bytes;
        try json.write(memory);
        try json.objectField("async_compute");
        try json.write(.{ .active = self.plan.asynchronous, .fallback = self.plan.fallback });
        try json.objectField("batches");
        try json.beginArray();
        for (self.plan.submission[0..self.plan.submission_count]) |b| {
            const batch = &self.plan.batches[b];
            // Wide integers, since a byte slice would serialize as a string.
            var passes: [max_passes]u16 = undefined;
            for (batch.items(), passes[0..batch.count]) |p, *id| id.* = p;
            try json.write(.{
                .id = b,
                .queue = batch.queue,
                .ordinal = batch.ordinal,
                .wait = if (batch.wait == unused) null else @as(?Index, batch.wait),
                .caller = batch.caller,
                .prologue = batch.prologue,
                .passes = passes[0..batch.count],
            });
        }
        try json.endArray();
        try json.objectField("queue_transfers");
        try json.beginArray();
        for (self.plan.releases[0..self.plan.release_count]) |item| {
            const slot: []const u8 = switch (item.at) {
                prologue => "prologue",
                epilogue => "epilogue",
                else => "after_pass",
            };
            try json.write(.{ .slot = slot, .pass = if (item.at >= epilogue) null else @as(?Index, item.at), .transition = item.transition });
        }
        try json.endArray();
        try json.objectField("dependencies");
        try json.beginArray();
        for (self.plan.dependencies[0..self.builder.pass_count], 0..) |mask, p| {
            var dependencies = mask;
            while (dependencies != 0) {
                const source = @ctz(dependencies);
                dependencies &= dependencies - 1;
                try json.write(.{ .source = source, .destination = p });
            }
        }
        try json.endArray();
        try json.objectField("barriers");
        try json.beginArray();
        for (self.plan.order[0..self.plan.count], 0..) |p, position| {
            const barriers = self.recorded[p].items();
            const full = paranoid and position != 0;
            if (barriers.len != 0 or full) try json.write(.{ .pass = p, .full = full, .resources = barriers });
        }
        try json.endArray();
        try json.endObject();
        try writer.writeByte('\n');
    }
};
/// CPU model of the GPU running a plan. Barriers order work and make it visible within a queue.
/// Across queues only batch waits order work, and a queue may use contents only after the owning
/// queue released them and it acquired them.
const MockRhi = struct {
    const Pending = struct { to: Queue, old: rhi.Layout, new: rhi.Layout, at: Index };

    const ResourceState = struct {
        layout: rhi.Layout,
        writer: rhi.Scope = .{},
        readers: rhi.Scope = .{},
        visible: rhi.Scope = .{},
        /// The queue of the accesses the scopes describe.
        queue: Queue = .graphics,
        writer_pass: Index = unused,
        reader_passes: PassMask = 0,
        /// The queue family that owns the contents.
        owner: Queue = .graphics,
        content: bool = false,
        released: ?Pending = null,
    };

    fn check(builder: *const Builder, plan: *const Plan) !usize {
        var initial: [max_resources]State = undefined;
        for (builder.resources[0..builder.resource_count], initial[0..builder.resource_count]) |resource, *state| state.* = resource.initial;
        return checkWith(builder, plan, &initial, null);
    }

    /// `initial` is the state each resource enters the frame with. With a placement, the first
    /// use of a placed resource must also wait for every earlier access to overlapping memory.
    fn checkWith(builder: *const Builder, plan: *const Plan, initial: *const [max_resources]State, placement: ?*const Placement) !usize {
        var resources: [max_resources]ResourceState = undefined;
        var seen: ResourceMask = 0;
        for (initial[0..builder.resource_count], 0..) |state, id| {
            const binding = builder.resources[id];
            const undefined_image = binding.desc == .image and state.layout == .undefined;
            resources[id] = .{ .layout = state.layout, .queue = state.queue, .owner = state.queue, .content = binding.preinitialized() and !undefined_image };
            if (state.writes) {
                resources[id].writer = state.scope;
            } else {
                resources[id].readers = state.scope;
            }
        }
        try checkFrameSemaphores(plan);
        var transfers: [max_resources]Transition = undefined;
        for (plan.releasesAt(prologue, &transfers)) |candidate| {
            const id = candidate.resource;
            const binding = builder.resources[id];
            const image = binding.desc == .image;
            const release = (try resolveBarrier(candidate, initial[id], image, binding.role == .history_previous, plan.asynchronous)) orelse continue;
            try registerRelease(&resources[id], release, prologue, .graphics, image);
        }

        var total: usize = 0;
        for (plan.order[0..plan.count]) |p| {
            const pass = &builder.passes[p];
            const queue = plan.queue[p];
            for (pass.uses[0..pass.count]) |use| {
                const id = use.resource;
                const binding = builder.resources[id];
                const image = binding.desc == .image;
                const previous = &resources[id];
                const next = use.access.state();
                var found: ?Transition = null;
                for (plan.boundaries[p].items()) |candidate| {
                    if (candidate.resource != id) continue;
                    found = try resolveBarrier(candidate, initial[id], image, binding.role == .history_previous, plan.asynchronous);
                    break;
                }
                if (found) |barrier| try checkStages(barrier, queue);
                if (placement) |layout| {
                    if (seen & resourceBit(id) == 0 and layout.isPlaced(id)) try checkAlias(layout, plan, &resources, seen, id, queue, found, image);
                }
                seen |= resourceBit(id);
                if (previous.queue != queue) {
                    try crossQueue(plan, previous, p, queue, found, image);
                } else if (previous.released != null) {
                    return error.AccessAfterRelease;
                }

                const changes_layout = image and previous.layout != next.layout;
                if (changes_layout and found == null) return error.UnsynchronizedLayout;
                if (found) |barrier| {
                    total += 1;
                    if (!covers(barrier.after.scope, next.scope)) return error.IncompleteDestinationScope;
                    if (image and (barrier.before.layout != previous.layout or barrier.after.layout != next.layout))
                        return error.WrongLayout;
                    if (previous.writer.access != 0 and covers(barrier.before.scope, previous.writer))
                        previous.visible = merge(previous.visible, barrier.after.scope);
                }
                if (next.reads and previous.writer.access != 0 and !covers(previous.visible, next.scope))
                    return error.ReadAfterWrite;
                if (previous.readers.stages != 0 and (next.writes or changes_layout)) {
                    const barrier = found orelse return error.WriteAfterRead;
                    if (barrier.before.scope.stages & previous.readers.stages != previous.readers.stages)
                        return error.WriteAfterRead;
                }
                if (next.writes and previous.writer.access != 0 and previous.readers.stages == 0) {
                    const barrier = found orelse return error.WriteAfterWrite;
                    if (!covers(barrier.before.scope, previous.writer)) return error.WriteAfterWrite;
                }
                if (changes_layout or next.writes) previous.readers = .{};
                if (next.reads) previous.readers = merge(previous.readers, next.scope);
                if (next.writes) {
                    previous.writer = next.scope;
                    previous.visible = .{};
                    previous.readers = .{};
                    previous.writer_pass = @intCast(p);
                    previous.reader_passes = 0;
                    previous.content = true;
                } else {
                    previous.reader_passes |= bit(p);
                }
                previous.layout = next.layout;
            }
            for (plan.releasesAt(@intCast(p), &transfers)) |release| {
                const image = builder.resources[release.resource].desc == .image;
                try checkStages(release, queue);
                try registerRelease(&resources[release.resource], release, @intCast(p), queue, image);
            }
        }
        // Persistent contents end the frame owned by the graphics queue.
        for (plan.releasesAt(epilogue, &transfers)) |acquire| {
            const state = &resources[acquire.resource];
            const pending = state.released orelse return error.MissingOwnershipTransfer;
            if (acquire.transfer != .acquire or pending.to != .graphics) return error.MissingOwnershipTransfer;
            if (builder.resources[acquire.resource].desc == .image and (acquire.before.layout != pending.old or acquire.after.layout != pending.new))
                return error.OwnershipLayoutMismatch;
            state.* = .{ .layout = pending.new, .queue = .graphics, .owner = .graphics, .content = state.content };
        }
        for (builder.resources[0..builder.resource_count], resources[0..builder.resource_count]) |binding, state| {
            if (state.released != null) return error.MissingOwnershipTransfer;
            if (binding.role != .transient and state.content and state.owner != .graphics) return error.MissingOwnershipTransfer;
        }
        return total;
    }

    /// The first compute batch waits for the frame's first graphics batch, which follows the
    /// previous frame, and the caller's batch waits for the last compute batch.
    fn checkFrameSemaphores(plan: *const Plan) !void {
        if (!plan.asynchronous) return;
        var compute_batches: i16 = 0;
        var first_compute_waits = false;
        var caller_waited: i16 = -1;
        var waited: i16 = -1;
        for (plan.submission[0..plan.submission_count]) |b| {
            const batch = plan.batches[b];
            const wait: i16 = if (batch.wait == unused) -1 else batch.wait;
            if (batch.queue == .compute) {
                if (batch.ordinal == 0) first_compute_waits = wait >= 0;
                compute_batches += 1;
            } else {
                waited = @max(waited, wait);
                if (batch.caller) caller_waited = waited;
            }
        }
        if (compute_batches != 0 and (!first_compute_waits or caller_waited < compute_batches - 1)) return error.MissingFrameSemaphore;
    }

    /// A compute queue cannot name graphics stages. Releases keep only their source scope and
    /// acquires only their destination scope.
    fn checkStages(barrier: Transition, queue: Queue) !void {
        if (queue != .compute) return;
        const src = if (barrier.transfer == .acquire) 0 else barrier.before.scope.stages;
        const dst = if (barrier.transfer == .release) 0 else barrier.after.scope.stages;
        if ((src | dst) & ~compute_queue_stages != 0) return error.StageNotOnQueue;
    }

    fn registerRelease(state: *ResourceState, release: Transition, at: Index, queue: Queue, image: bool) !void {
        if (release.transfer != .release or release.source != queue or state.owner != queue) return error.WrongReleaseQueue;
        if (state.queue == queue) {
            if (!covers(release.before.scope, state.writer)) return error.IncompleteRelease;
            if (release.before.scope.stages & state.readers.stages != state.readers.stages) return error.IncompleteRelease;
        }
        if (image and release.before.layout != state.layout) return error.WrongLayout;
        state.released = .{ .to = release.destination, .old = release.before.layout, .new = release.after.layout, .at = at };
    }

    fn crossQueue(plan: *const Plan, state: *ResourceState, p: usize, queue: Queue, found: ?Transition, image: bool) !void {
        // Earlier accesses on the other queue must complete first, through a batch wait.
        if (state.writer_pass != unused and plan.queue[state.writer_pass] != queue and !plan.ordered(state.writer_pass, p))
            return error.MissingSemaphore;
        var readers = state.reader_passes;
        while (readers != 0) {
            const r = @ctz(readers);
            readers &= readers - 1;
            if (plan.queue[r] != queue and !plan.ordered(r, p)) return error.MissingSemaphore;
        }
        if (state.content and state.owner != queue) {
            const pending = state.released orelse return error.MissingOwnershipTransfer;
            const acquire = found orelse return error.MissingOwnershipTransfer;
            if (acquire.transfer != .acquire or pending.to != queue) return error.MissingOwnershipTransfer;
            if (pending.at != prologue and !plan.ordered(pending.at, p)) return error.MissingSemaphore;
            if (image and (acquire.before.layout != pending.old or acquire.after.layout != pending.new)) return error.OwnershipLayoutMismatch;
            state.layout = pending.old;
            state.released = null;
        } else if (image) {
            // Nothing to keep: the first access on this queue discards the contents.
            state.layout = .undefined;
        }
        // The semaphore makes every earlier access available and visible.
        state.* = .{ .layout = state.layout, .queue = queue, .owner = queue, .content = state.content };
    }

    fn checkAlias(layout: *const Placement, plan: *const Plan, resources: *const [max_resources]ResourceState, seen: ResourceMask, id: usize, queue: Queue, found: ?Transition, image: bool) !void {
        for (0..max_resources) |other| {
            if (other == id or seen & resourceBit(other) == 0 or layout.heap[other] != layout.heap[id]) continue;
            if (!rangesOverlap(layout.offset[id], layout.size[id], layout.offset[other], layout.size[other])) continue;
            if (plan.concurrent(id, other)) return error.AliasedLifetimesOverlap;
            const earlier = resources[other];
            const barrier = found orelse return error.AliasHazard;
            if (image and barrier.before.layout != .undefined) return error.AliasHazard;
            // Accesses on the other queue are ordered by the semaphores `concurrent` checked.
            if (earlier.queue != queue) continue;
            if (!covers(barrier.before.scope, earlier.writer)) return error.AliasHazard;
            if (barrier.before.scope.stages & earlier.readers.stages != earlier.readers.stages) return error.AliasHazard;
        }
    }

    fn covers(scope: rhi.Scope, other: rhi.Scope) bool {
        return (scope.stages & other.stages) == other.stages and (scope.access & other.access) == other.access;
    }
};

fn mockPass(builder: *Builder, name: [:0]const u8, bindings: anytype) !void {
    const Bindings = @TypeOf(bindings);
    const RecordPass = struct {
        fn record(_: Context(Bindings), _: void) anyerror!void {}
    };
    try builder.addPass(name, bindings, {}, RecordPass.record);
}

const mock_buffer: Desc = .{ .buffer = .{
    .size = 256,
    .usage = .{ .transfer_dst = true, .storage = true, .indirect = true },
    .memory = .readback,
    .name = "Mock buffer",
} };
const mock_image: Desc = .{ .image = .{
    .width = 64,
    .height = 64,
    .format = .rgba8_unorm,
    .usage = .{ .color_attachment = true, .sampled = true, .transfer_src = true, .storage = true },
    .name = "Mock image",
} };

test "mock RHI checks RAW, WAR and WAW through a read group" {
    var builder: Builder = .{};
    const resource = try builder.create(mock_buffer);
    const first_output = try builder.create(mock_buffer);
    const second_output = try builder.create(mock_buffer);

    try mockPass(&builder, "Transfer upload", .{ .buffer = resource.bind(.transfer_dst) });
    try mockPass(&builder, "Compute reader", .{ .buffer = resource.bind(.compute_storage_read), .out = first_output.bind(.compute_storage_write) });
    try mockPass(&builder, "Indirect reader", .{ .args = resource.bind(.indirect_argument), .out = second_output.bind(.compute_storage_write) });
    try mockPass(&builder, "Update", .{ .buffer = resource.bind(.compute_storage_read_write) });
    try mockPass(&builder, "Overwrite", .{ .buffer = resource.bind(.transfer_dst) });
    const read_update = try builder.create(mock_buffer);
    try mockPass(&builder, "Consume overwrite", .{ .buffer = resource.bind(.compute_storage_read), .out = read_update.bind(.compute_storage_write) });
    try builder.exportResource(first_output);
    try builder.exportResource(second_output);
    try builder.exportResource(read_update);
    // The overwrite replaces the previous version. The dead update contributes no dependency.
    var plan = try Plan.compile(&builder, false);
    try std.testing.expectEqualSlices(Index, &.{ 0, 1, 2, 4, 5 }, plan.order[0..plan.count]);
    try std.testing.expectEqual(bit(0) | bit(1) | bit(2), plan.dependencies[4]);
    try std.testing.expectEqual(3, try MockRhi.check(&builder, &plan));
    const visibility = plan.boundaries[1].items()[0].after.scope;
    try std.testing.expectEqual(rhi.Stage.compute | rhi.Stage.indirect, visibility.stages);
    const read_boundary = plan.boundaries[1];
    plan.boundaries[1].count = 0;
    try std.testing.expectError(error.ReadAfterWrite, MockRhi.check(&builder, &plan));
    plan.boundaries[1] = read_boundary;
    plan.boundaries[4].count = 0;
    try std.testing.expectError(error.WriteAfterRead, MockRhi.check(&builder, &plan));

    builder.reset();
    const imported = try builder.import(mock_buffer, .{ .buffer = .none }, .after(.transfer_dst));
    try mockPass(&builder, "Write", .{ .buffer = imported.bind(.compute_storage_write) });
    try builder.exportResource(imported);
    plan = try Plan.compile(&builder, false);
    try std.testing.expectEqual(1, try MockRhi.check(&builder, &plan));
    plan.boundaries[0].count = 0;
    try std.testing.expectError(error.WriteAfterWrite, MockRhi.check(&builder, &plan));
}

test "mock RHI batches image transitions and combines different shader readers" {
    var builder: Builder = .{};
    const image = try builder.create(mock_image);
    const output = try builder.create(mock_image);
    const buffer = try builder.create(mock_buffer);
    const extra = try builder.create(mock_buffer);
    try mockPass(&builder, "Draw", .{ .color = image.bind(.color_output) });
    try mockPass(&builder, "Compute", .{ .color = image.bind(.compute_sampled), .buffer = extra.bind(.compute_storage_write) });
    try mockPass(&builder, "Sample", .{ .color = image.bind(.fragment_sampled), .out = output.bind(.color_output) });
    try mockPass(&builder, "Copy", .{ .color = image.bind(.transfer_src), .buffer = buffer.bind(.transfer_dst) });
    try mockPass(&builder, "Host", .{ .buffer = buffer.bind(.host_read) });
    try builder.exportResource(extra);
    try builder.exportResource(output);
    var plan = try Plan.compile(&builder, false);
    try std.testing.expectEqual(5, plan.count);
    try std.testing.expectEqual(5, try MockRhi.check(&builder, &plan));
    const visibility = plan.boundaries[1].items()[0].after.scope;
    try std.testing.expectEqual(rhi.Stage.compute | rhi.Stage.fragment, visibility.stages);
    try std.testing.expectEqual(bit(0) | bit(1) | bit(2), plan.dependencies[3]);
    try std.testing.expectEqual(0, plan.lifetimes[image.index].first);
    try std.testing.expectEqual(3, plan.lifetimes[image.index].last);
    plan.boundaries[3].count = 0;
    try std.testing.expectError(error.UnsynchronizedLayout, MockRhi.check(&builder, &plan));
}

test "same-layout imported readers emit no barrier and unused resources have no lifetime" {
    var builder: Builder = .{};
    const image = try builder.import(mock_image, .{ .image = .{} }, .after(.fragment_sampled));
    const unused_image = try builder.create(mock_image);
    const outputs = [2]Resource{ try builder.create(mock_buffer), try builder.create(mock_buffer) };
    try mockPass(&builder, "Unused", .{ .color = unused_image.bind(.color_output) });
    try mockPass(&builder, "Read first", .{ .color = image.bind(.compute_sampled), .output = outputs[0].bind(.compute_storage_write) });
    try mockPass(&builder, "Read again", .{ .color = image.bind(.fragment_sampled), .output = outputs[1].bind(.compute_storage_write) });
    for (outputs) |resource| try builder.exportResource(resource);
    const plan = try Plan.compile(&builder, false);
    try std.testing.expectEqual(0, try MockRhi.check(&builder, &plan));
    try std.testing.expectEqual(unused, plan.lifetimes[unused_image.index].first);
    try std.testing.expectEqualSlices(Index, &.{ 1, 2 }, plan.order[0..plan.count]);
}

test "cache reuses structure across imports and invalidates on descriptor change" {
    var graph: Graph = .{};
    const builder = &graph.builder;
    for (0..3) |frame| {
        builder.reset();
        var desc = mock_image;
        if (frame == 2) desc.image.width *= 2;
        const image = try builder.import(desc, .{ .image = .{ .texture = .{ .bits = @intCast(frame + 1) } } }, .{});
        try mockPass(builder, "Draw", .{ .color = image.bind(.color_output) });
        try mockPass(builder, "Present", .{ .color = image.bind(.present) });
        try std.testing.expectEqual(frame == 1, try graph.compile());
    }
}

test "builder rejects stale handles and transient reads with no producer" {
    var builder: Builder = .{};
    const stale = try builder.create(mock_image);
    builder.reset();
    try std.testing.expectError(error.InvalidGraphResource, mockPass(&builder, "Stale", .{ .color = stale.bind(.color_output) }));
    const history = try builder.history(mock_image);
    try std.testing.expectError(error.HistoryPreviousIsReadOnly, mockPass(&builder, "Write previous", .{ .color = history.previous.bind(.color_output) }));
    builder.reset();
    const image = try builder.create(mock_image);
    const buffer = try builder.create(mock_buffer);
    try mockPass(&builder, "Copy before write", .{ .image = image.bind(.transfer_src), .buffer = buffer.bind(.transfer_dst) });
    try mockPass(&builder, "Host", .{ .buffer = buffer.bind(.host_read) });
    try std.testing.expectError(error.UninitializedGraphResource, Plan.compile(&builder, false));
}

const MockMemory = struct {
    var queries: usize = 0;

    // Sizes are deliberately not multiples of the alignment, so packing must realign offsets.
    fn requirements(desc: Desc) anyerror!rhi.MemoryRequirements {
        queries += 1;
        return switch (desc) {
            .image => |d| .{ .size = @as(u64, d.width) * d.height * 4 + 512, .alignment = 4096, .type_bits = 0b0110, .dedicated = false },
            .buffer => |d| .{ .size = d.size + 16, .alignment = 256, .type_bits = 0b0011, .dedicated = false },
        };
    }
};

const mock_device_buffer: Desc = .{ .buffer = .{
    .size = 1000,
    .usage = .{ .storage = true },
    .name = "Mock device buffer",
} };

fn initialStates(graph: *const Graph) [max_resources]State {
    var states: [max_resources]State = @splat(.{});
    for (0..graph.builder.resource_count) |id| states[id] = graph.initialState(id);
    return states;
}

fn expectAligned(placement: *const Placement, resources: []const Resource, alignment: u64) !void {
    for (resources) |resource| try std.testing.expectEqual(0, placement.offset[resource.index] % alignment);
}

// Pass record functions are part of the structure, so cached builds come from one call site.
fn buildImageChain(builder: *Builder) ![3]Resource {
    builder.reset();
    const chain = [3]Resource{ try builder.create(mock_image), try builder.create(mock_image), try builder.create(mock_image) };
    const output = try builder.import(mock_image, .{ .image = .{} }, .{});
    try mockPass(builder, "Draw first", .{ .out = chain[0].bind(.color_output) });
    try mockPass(builder, "First to second", .{ .in = chain[0].bind(.fragment_sampled), .out = chain[1].bind(.color_output) });
    try mockPass(builder, "Second to third", .{ .in = chain[1].bind(.fragment_sampled), .out = chain[2].bind(.color_output) });
    try mockPass(builder, "Third to output", .{ .in = chain[2].bind(.compute_sampled), .out = output.bind(.compute_storage_write) });
    try builder.exportResource(output);
    return chain;
}

test "aliasing shares memory between disjoint lifetimes and separates overlapping ones" {
    var graph: Graph = .{ .requirements = MockMemory.requirements };
    const builder = &graph.builder;
    const first, const second, const third = try buildImageChain(builder);
    try std.testing.expect(!try graph.compile());
    graph.provisioned_aliasing = true;

    const placement = &graph.placement;
    const size = placement.size[first.index];
    try std.testing.expectEqual(1, placement.heap_count);
    try std.testing.expectEqual(0, placement.heap[first.index]);
    try std.testing.expectEqual(placement.offset[first.index], placement.offset[third.index]);
    try std.testing.expect(!rangesOverlap(placement.offset[first.index], size, placement.offset[second.index], size));
    try std.testing.expect(!rangesOverlap(placement.offset[second.index], size, placement.offset[third.index], size));
    try expectAligned(placement, &.{ first, second, third }, 4096);
    try std.testing.expectEqual(0b0110, placement.heap_bits[0]);
    try std.testing.expectEqual(3 * size, placement.memory.unaliased_bytes);
    try std.testing.expectEqual(std.mem.alignForward(u64, size, 4096) + size, placement.memory.aliased_bytes);
    try std.testing.expectEqual(placement.heap_size[0], placement.memory.aliased_bytes);
    const expected_percent = 100 * (1 - @as(f64, @floatFromInt(placement.memory.aliased_bytes)) / @as(f64, @floatFromInt(3 * size)));
    try std.testing.expectEqual(expected_percent, placement.memory.reduction_percent);
    try std.testing.expect(placement.memory.reduction_percent > 25);

    // The third image enters undefined, after the first image's last read.
    var initial = initialStates(&graph);
    try std.testing.expectEqual(rhi.Layout.undefined, initial[third.index].layout);
    try std.testing.expectEqual(7, try MockRhi.checkWith(builder, &graph.plan, &initial, placement));
    const entry = for (graph.plan.boundaries[2].items()) |barrier| {
        if (barrier.resource == third.index) break barrier;
    } else return error.MissingAliasBarrier;
    try std.testing.expect(entry.initial);
    const resolved = (try resolveBarrier(entry, initial[third.index], true, false, false)).?;
    try std.testing.expect(resolved.before.scope.stages & rhi.Stage.fragment != 0);

    // Without the dependency on the first image, the mock reports the hazard.
    const saved = placement.before[third.index];
    graph.placement.before[third.index].scope = .{};
    initial = initialStates(&graph);
    try std.testing.expectError(error.AliasHazard, MockRhi.checkWith(builder, &graph.plan, &initial, &graph.placement));
    graph.placement.before[third.index] = saved;

    // A cache hit reuses the layout without querying the device again.
    const queries = MockMemory.queries;
    const offsets = graph.placement.offset;
    _ = try buildImageChain(builder);
    try std.testing.expect(try graph.compile());
    try std.testing.expectEqual(queries, MockMemory.queries);
    try std.testing.expectEqualSlices(u64, &offsets, &graph.placement.offset);
}

test "aliased buffers use their own heap and need the alias barrier" {
    var graph: Graph = .{ .requirements = MockMemory.requirements };
    const builder = &graph.builder;
    builder.reset();
    const buffers = [_]Resource{ try builder.create(mock_device_buffer), try builder.create(mock_device_buffer), try builder.create(mock_device_buffer) };
    const image = try builder.create(mock_image);
    const readback = try builder.create(mock_buffer);
    const output = try builder.import(mock_buffer, .{ .buffer = .none }, .{});
    try mockPass(builder, "Fill", .{ .out = buffers[0].bind(.compute_storage_write), .image = image.bind(.compute_storage_write) });
    try mockPass(builder, "Step 1", .{ .in = buffers[0].bind(.compute_storage_read), .out = buffers[1].bind(.compute_storage_write) });
    try mockPass(builder, "Step 2", .{ .in = buffers[1].bind(.compute_storage_read), .out = buffers[2].bind(.compute_storage_write) });
    try mockPass(builder, "Copy", .{ .in = buffers[2].bind(.compute_storage_read), .image = image.bind(.compute_sampled), .out = readback.bind(.transfer_dst) });
    try mockPass(builder, "Finish", .{ .in = readback.bind(.compute_storage_read), .out = output.bind(.compute_storage_write) });
    try builder.exportResource(output);
    _ = try graph.compile();
    graph.provisioned_aliasing = true;
    const placement = &graph.placement;
    try std.testing.expectEqual(2, placement.heap_count);
    try std.testing.expect(placement.heap[image.index] != placement.heap[buffers[0].index]);
    try std.testing.expectEqual(placement.offset[buffers[0].index], placement.offset[buffers[2].index]);
    try expectAligned(placement, &buffers, 256);
    // Host-visible memory is never placed and still counts toward both totals.
    try std.testing.expect(!placement.isPlaced(readback.index));
    try std.testing.expectEqual(0b0011, placement.heap_bits[placement.heap[buffers[0].index]]);

    var initial = initialStates(&graph);
    _ = try MockRhi.checkWith(builder, &graph.plan, &initial, placement);
    graph.placement.before[buffers[2].index].scope = .{};
    initial = initialStates(&graph);
    try std.testing.expectError(error.AliasHazard, MockRhi.checkWith(builder, &graph.plan, &initial, &graph.placement));
}

test "aliasing rejects a transient read before any write" {
    var graph: Graph = .{ .requirements = MockMemory.requirements };
    const builder = &graph.builder;
    builder.reset();
    const image = try builder.create(mock_image);
    const output = try builder.import(mock_image, .{ .image = .{} }, .{});
    try mockPass(builder, "Read garbage", .{ .in = image.bind(.fragment_sampled), .out = output.bind(.color_output) });
    try builder.exportResource(output);
    try std.testing.expectError(error.UninitializedGraphResource, graph.compile());
}

test "history swaps its pair, reports invalid contents, and carries hazards across frames" {
    var graph: Graph = .{ .requirements = MockMemory.requirements };
    const builder = &graph.builder;
    const expected_valid = [_]bool{ false, true, true, false, false, true };
    var last_current: ?u1 = null;
    for (expected_valid, 0..) |expected, frame| {
        builder.reset();
        var desc = mock_image;
        if (frame >= 4) desc.image.width *= 2;
        const history = try builder.history(desc);
        const output = try builder.import(mock_buffer, .{ .buffer = .none }, .{});
        try mockPass(builder, "Accumulate", .{ .previous = history.previous.bind(.fragment_sampled), .current = history.current.bind(.color_output) });
        try mockPass(builder, "Resolve", .{ .current = history.current.bind(.compute_sampled), .out = output.bind(.compute_storage_write) });
        try builder.exportResource(output);
        _ = try graph.compile();
        try std.testing.expectEqual(expected, history.valid);

        const previous_slot = graph.historySlot(builder.resources[history.previous.index]);
        const current_slot = graph.historySlot(builder.resources[history.current.index]);
        try std.testing.expect(previous_slot != current_slot);
        if (expected) try std.testing.expectEqual(last_current.?, previous_slot);

        // The first frame reads undefined contents without an error.
        const initial = initialStates(&graph);
        _ = try MockRhi.checkWith(builder, &graph.plan, &initial, null);
        if (expected) {
            // The read of last frame's write needs its barrier.
            var broken = graph.plan;
            broken.boundaries[0].count = 0;
            try std.testing.expectError(error.ReadAfterWrite, MockRhi.checkWith(builder, &broken, &initial, null));
        }
        if (frame == 2) continue; // Built but never submitted.
        graph.advance();
        last_current = current_slot;
    }
    // Histories are outputs, so their writers survive culling, and current must be written.
    builder.reset();
    const unwritten = try builder.history(mock_image);
    try mockPass(builder, "Read only current", .{ .current = unwritten.current.bind(.fragment_sampled), .previous = unwritten.previous.bind(.compute_sampled) });
    try std.testing.expectError(error.UninitializedGraphResource, graph.compile());
}

test "async schedule requires semaphore waits and paired ownership transfers" {
    var builder: Builder = .{};
    const history = try builder.history(mock_image);
    const filtered = try builder.create(mock_image);
    const input_buffer = try builder.import(mock_device_buffer, .{ .buffer = .none }, .after(.compute_storage_write));
    const filtered_buffer = try builder.create(mock_device_buffer);
    const graphics = try builder.create(mock_image);
    const output = try builder.import(mock_image, .{ .image = .{} }, .{});

    const Filter = struct {
        const Bindings = struct {
            previous: Ref(.compute_sampled),
            result: Ref(.compute_storage_write),
            input_buffer: Ref(.compute_storage_read),
            result_buffer: Ref(.compute_storage_write),
        };
        fn record(_: Context(Bindings), _: void) anyerror!void {}
    };
    try builder.addAsyncComputePass("Filter history", Filter.Bindings{
        .previous = history.previous.bind(.compute_sampled),
        .result = filtered.bind(.compute_storage_write),
        .input_buffer = input_buffer.bind(.compute_storage_read),
        .result_buffer = filtered_buffer.bind(.compute_storage_write),
    }, {}, Filter.record);
    try mockPass(&builder, "Render", .{ .out = graphics.bind(.color_output) });
    try mockPass(&builder, "Store history", .{
        .in = graphics.bind(.compute_sampled),
        .out = history.current.bind(.compute_storage_write),
    });
    try mockPass(&builder, "Composite", .{
        .filtered = filtered.bind(.fragment_sampled),
        .filtered_buffer = filtered_buffer.bind(.compute_storage_read),
        .in = graphics.bind(.fragment_sampled),
        .out = output.bind(.color_output),
    });
    try builder.exportResource(output);

    var initial: [max_resources]State = @splat(.{});
    initial[history.previous.index] = .after(.compute_storage_write);
    initial[input_buffer.index] = .after(.compute_storage_write);
    const plan = try Plan.compile(&builder, true);
    try std.testing.expect(plan.asynchronous);
    try std.testing.expectEqual(Queue.compute, plan.queue[0]);
    try std.testing.expect(!plan.ordered(0, 1) and !plan.ordered(1, 0));
    try std.testing.expect(plan.concurrent(filtered.index, graphics.index));
    _ = try MockRhi.checkWith(&builder, &plan, &initial, null);

    var broken = plan;
    const composite_batch = broken.batch_of[3];
    try std.testing.expect(broken.batches[composite_batch].wait != unused);
    broken.batches[composite_batch].wait = unused;
    try std.testing.expectError(error.MissingFrameSemaphore, MockRhi.checkWith(&builder, &broken, &initial, null));

    broken = plan;
    broken.boundaries[3].count = 0;
    try std.testing.expectError(error.MissingOwnershipTransfer, MockRhi.checkWith(&builder, &broken, &initial, null));

    const serial = try Plan.compile(&builder, false);
    try std.testing.expect(!serial.asynchronous);
    try std.testing.expectEqual(Queue.graphics, serial.queue[0]);
    try std.testing.expectEqual(1, serial.batch_count);
    _ = try MockRhi.checkWith(&builder, &serial, &initial, null);
}
