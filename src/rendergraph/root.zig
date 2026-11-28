const std = @import("std");
const rhi = @import("rhi");

pub const max_passes = 64;
pub const max_resources = 64;
pub const max_histories = 8;
const max_alias_heaps = 4;
pub const GpuTimings = @import("timings.zig").Timings(max_passes);
const max_uses = 24;
const PassMask = u64;
const ResourceMask = u64;
const Index = u8;
const unused = std.math.maxInt(Index);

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
            .transfer_dst => stateOf(S.copy, A.transfer_write, .transfer_dst, false, true),
            .indirect_argument => stateOf(S.indirect, A.indirect_read, .general, true, false),
            .host_read => stateOf(S.host, A.host_read, .general, true, false),
            .present => stateOf(0, 0, .present, true, false),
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
            .image => |d| .{ 1, d.width, d.height, d.depth, d.layers, d.mip_count, @as(u32, @bitCast(d.usage)), @as(u64, @intFromEnum(d.format)) | (@as(u64, @intFromEnum(d.kind)) << 32) | (@as(u64, @intFromBool(d.cube_compatible)) << 63) },
            .buffer => |d| .{ 2, d.size, @as(u32, @bitCast(d.usage)), @intFromEnum(d.memory), @intFromBool(d.device_address), 0, 0, 0 },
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

pub const Resource = packed struct(u32) {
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
        var pass: Pass = .{ .name = name, .record = Invocation.call };
        inline for (@typeInfo(Bindings).@"struct".fields) |field| {
            const value = @field(bindings, field.name);
            if (@typeInfo(field.type) == .array) {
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
const Transition = extern struct {
    resource: Index,
    initial: bool,
    before: State,
    after: State,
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

const Plan = struct {
    order: [max_passes]Index = undefined,
    count: Index = 0,
    dependencies: [max_passes]PassMask = @splat(0),
    lifetimes: [max_resources]Lifetime = @splat(.{}),
    boundaries: [max_passes]Boundary = @splat(.{}),
    final: [max_resources]State = @splat(.{}),
    slots: [max_resources]Index = @splat(unused),

    fn compile(builder: *const Builder) !Plan {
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
        plan.buildDependencies(builder, live);
        var remaining = live;
        while (remaining != 0) {
            var ready = remaining;
            while (ready != 0) {
                const p: Index = @intCast(@ctz(ready));
                ready &= ~bit(p);
                if (plan.dependencies[p] & remaining != 0) continue;
                plan.order[plan.count] = p;
                plan.count += 1;
                remaining &= ~bit(p);
                break;
            } else return error.CyclicGraph;
        }
        var states: [max_resources]State = @splat(.{});
        var writers: [max_resources]rhi.Scope = @splat(.{});
        for (plan.order[0..plan.count], 0..) |p, position| {
            const pass = &builder.passes[p];
            for (pass.uses[0..pass.count]) |use| {
                const id = use.resource;
                const binding = builder.resources[id];
                const life = &plan.lifetimes[id];
                const first = life.first == unused;
                const before = states[id];
                const after = use.access.state();
                if (first) {
                    // Aliased memory holds another resource's data, so a transient is written first.
                    if (after.reads and !binding.preinitialized()) return error.UninitializedGraphResource;
                    life.first = @intCast(position);
                }
                life.last = @intCast(position);
                const image = binding.desc == .image;
                if (first or needsBarrier(before, after, image)) {
                    var src = before;
                    if (image and before.layout != after.layout) src.scope = merge(src.scope, writers[id]);
                    var dst = after;
                    if (!after.writes) dst.scope = plan.readGroup(builder, position + 1, id, after, image);
                    plan.boundaries[p].append(.{ .resource = id, .initial = first, .before = src, .after = dst });
                }
                if (after.writes) writers[id] = after.scope;
                states[id] = after;
                if (!first and !after.writes and !before.writes and (!image or before.layout == after.layout))
                    states[id].scope = merge(before.scope, after.scope);
                // Carry prior writes across submissions, including when the final use is a read.
                plan.final[id] = states[id];
                plan.final[id].scope = merge(states[id].scope, writers[id]);
                plan.final[id].writes = writers[id].access != 0;
            }
        }
        return plan;
    }

    fn buildDependencies(self: *Plan, builder: *const Builder, live: PassMask) void {
        var writers: [max_resources]PassMask = @splat(0);
        var readers: [max_resources]PassMask = @splat(0);
        var layouts: [max_resources]rhi.Layout = @splat(.undefined);
        var previous_group: [max_resources]PassMask = @splat(0);
        for (builder.passes[0..builder.pass_count], 0..) |*pass, p| {
            const pass_bit = bit(p);
            if (live & pass_bit == 0) continue;
            for (pass.uses[0..pass.count]) |use| {
                const id = use.resource;
                const next = use.access.state();
                self.dependencies[p] |= writers[id];
                if (builder.resources[id].desc == .image and next.layout != layouts[id]) {
                    layouts[id] = next.layout;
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

    fn readGroup(self: *const Plan, builder: *const Builder, start: usize, id: Index, after: State, image: bool) rhi.Scope {
        var scope = after.scope;
        for (self.order[start..self.count]) |p| {
            const pass = &builder.passes[p];
            for (pass.uses[0..pass.count]) |use| {
                if (use.resource != id) continue;
                const next = use.access.state();
                if (next.writes or (image and next.layout != after.layout)) return scope;
                scope = merge(scope, next.scope);
            }
        }
        return scope;
    }
};

fn bit(i: usize) u64 {
    return @as(u64, 1) << @as(u6, @intCast(i));
}

fn needsBarrier(before: State, after: State, image: bool) bool {
    return (image and before.layout != after.layout) or
        (before.scope.stages != 0 and (before.writes or after.writes));
}

/// `discard` permits reading undefined contents, which only an invalid history does.
fn resolveBarrier(candidate: Transition, initial: State, image: bool, discard: bool) !?Transition {
    if (!candidate.initial) return candidate;
    if (image and initial.layout == .undefined and candidate.after.reads and !discard) return error.UninitializedGraphResource;
    if (!needsBarrier(initial, candidate.after, image)) return null;
    var barrier = candidate;
    barrier.before = initial;
    return barrier;
}

const Placed = struct { heap: rhi.AliasHeap, offset: u64 };

fn livesOverlap(a: Lifetime, b: Lifetime) bool {
    return a.first <= b.last and b.first <= a.last;
}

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
            const life = plan.lifetimes[id];
            var offset: u64 = 0;
            search: while (true) {
                offset = std.mem.alignForward(u64, offset, req.alignment);
                for (placed[0..placed_count]) |other| {
                    if (self.heap[other] != g or !livesOverlap(life, plan.lifetimes[other])) continue;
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
        for (placed[0..placed_count]) |id| {
            var scope: rhi.Scope = .{};
            for (placed[0..placed_count]) |other| {
                if (self.heap[other] != self.heap[id]) continue;
                if (!rangesOverlap(self.offset[id], self.size[id], self.offset[other], self.size[other])) continue;
                scope = merge(scope, plan.final[other].scope);
            }
            self.before[id] = .{ .scope = scope, .layout = .undefined, .writes = true };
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
};

const Signature = struct {
    hash: u64,
    resource_count: Index,
    pass_count: Index,
    resources: [max_resources]ResourceSignature = undefined,
    passes: [max_passes]PassSignature = undefined,

    fn capture(builder: *const Builder) Signature {
        var signature: Signature = .{ .hash = 0, .resource_count = builder.resource_count, .pass_count = builder.pass_count };
        var hash = std.hash.Wyhash.init(0);
        hash.update(&.{ builder.resource_count, builder.pass_count });
        for (builder.resources[0..builder.resource_count], 0..) |resource, i| {
            const name = resource.desc.name();
            const key = resource.desc.key();
            signature.resources[i] = .{ .name = name, .key = key, .role = resource.role, .output = resource.output };
            hash.update(name);
            hash.update(&.{0});
            hash.update(std.mem.asBytes(&key));
            hash.update(&.{ @intFromEnum(resource.role), @intFromBool(resource.output) });
        }
        for (builder.passes[0..builder.pass_count], 0..) |*pass, i| {
            signature.passes[i] = .{ .name = pass.name, .record = pass.record, .uses = pass.uses, .count = pass.count };
            hash.update(pass.name);
            hash.update(&.{0});
            const address = @intFromPtr(pass.record);
            hash.update(std.mem.asBytes(&address));
            hash.update(&.{pass.count});
            hash.update(std.mem.sliceAsBytes(pass.uses[0..pass.count]));
        }
        signature.hash = hash.final();
        return signature;
    }

    fn matches(a: *const Signature, b: *const Signature) bool {
        if (a.hash != b.hash or a.resource_count != b.resource_count or a.pass_count != b.pass_count) return false;
        for (a.resources[0..a.resource_count], b.resources[0..b.resource_count]) |x, y| {
            if (x.role != y.role or x.output != y.output or !std.mem.eql(u64, &x.key, &y.key) or
                !std.mem.eql(u8, x.name, y.name)) return false;
        }
        for (a.passes[0..a.pass_count], b.passes[0..b.pass_count]) |*x, *y| {
            if (x.record != y.record or x.count != y.count or !std.mem.eql(u8, x.name, y.name) or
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
    /// Replaced by CPU tests. The default asks the device without creating resources.
    requirements: *const fn (Desc) anyerror!rhi.MemoryRequirements = queryRequirements,
    placement: Placement = .{},
    provisioned_aliasing: bool = false,
    heaps: [max_alias_heaps]?rhi.AliasHeap = @splat(null),
    placed: [max_resources]?PoolSlot = @splat(null),
    histories: [max_histories][2]?PoolSlot = @splat(@splat(null)),
    history_states: [max_histories][2]State = @splat(@splat(.{})),

    /// Compile the CPU plan and the transient memory layout. Returns true on a structural cache hit.
    pub fn compile(self: *Graph) !bool {
        const signature = Signature.capture(&self.builder);
        if (self.signature) |*previous| {
            if (previous.matches(&signature)) {
                self.compiled_revision = self.builder.revision;
                return true;
            }
        }
        const plan = try Plan.compile(&self.builder);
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
                if (reserved & bit(slot) != 0) continue;
                if (entry.*) |*existing| {
                    if (existing.retiring or !std.mem.eql(u64, &existing.key, &key)) continue;
                    plan.slots[id] = @intCast(slot);
                    reserved |= bit(slot);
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
            reserved |= bit(slot);
        }
        // Release what this shape no longer uses, so the reported savings are real memory.
        for (&self.pool, 0..) |*entry, slot| {
            if (reserved & bit(slot) != 0) continue;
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

    pub fn execute(self: *Graph, cmd: rhi.CommandBuffer) !void {
        if (!self.isCompiled()) return error.UncompiledGraph;
        if (!self.provisioned) return error.UnprovisionedGraph;
        self.recorded_paranoid = null;
        var physical: [max_resources]Physical = undefined;
        for (0..self.builder.resource_count) |id| {
            if (self.physicalOf(id)) |value| physical[id] = value;
        }
        if (self.timings) |timings| try timings.begin(cmd, self.plan.count);
        for (self.plan.order[0..self.plan.count], 0..) |p, position| {
            const pass = &self.builder.passes[p];
            if (self.timings) |timings| try timings.stamp(cmd, position, pass.name, false);
            const actual = &self.recorded[p];
            actual.count = 0;
            var buffers: [max_uses]rhi.BufferBarrier = undefined;
            var textures: [max_uses]rhi.TextureBarrier = undefined;
            var buffer_count: usize = 0;
            var texture_count: usize = 0;
            for (self.plan.boundaries[p].items()) |candidate| {
                const id = candidate.resource;
                const binding = self.builder.resources[id];
                const initial = if (candidate.initial) self.initialState(id) else State{};
                const barrier = (try resolveBarrier(candidate, initial, binding.desc == .image, binding.role == .history_previous)) orelse continue;
                actual.append(barrier);
                switch (physical[id]) {
                    .buffer => |buffer| {
                        buffers[buffer_count] = .{ .buffer = buffer, .src = barrier.before.scope, .dst = barrier.after.scope };
                        buffer_count += 1;
                    },
                    .image => |image| {
                        textures[texture_count] = .{
                            .texture = image.texture,
                            .src = barrier.before.scope,
                            .dst = barrier.after.scope,
                            .old_layout = barrier.before.layout,
                            .new_layout = barrier.after.layout,
                            .range = binding.desc.range(),
                        };
                        texture_count += 1;
                    },
                }
            }
            const full: rhi.Scope = .{ .stages = rhi.Stage.all_commands, .access = rhi.Access.memory_read | rhi.Access.memory_write };
            const paranoid = self.paranoid and position != 0;
            if (paranoid or buffer_count != 0 or texture_count != 0)
                try rhi.pipelineBarrier(cmd, if (paranoid) &.{.{ .src = full, .dst = full }} else &.{}, buffers[0..buffer_count], textures[0..texture_count]);
            try rhi.beginLabel(cmd, pass.name.ptr);
            try pass.record(cmd, &physical, &pass.payload);
            try rhi.endLabel(cmd);
            if (self.timings) |timings| try timings.stamp(cmd, position, pass.name, true);
        }
        self.recorded_paranoid = self.paranoid;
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
            try json.write(.{
                .id = p,
                .name = pass.name,
                .order = std.mem.indexOfScalar(Index, self.plan.order[0..self.plan.count], p),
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
const MockRhi = struct {
    const ResourceState = struct {
        layout: rhi.Layout,
        writer: rhi.Scope = .{},
        readers: rhi.Scope = .{},
        visible: rhi.Scope = .{},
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
            resources[id] = .{ .layout = state.layout };
            if (state.writes) {
                resources[id].writer = state.scope;
            } else {
                resources[id].readers = state.scope;
            }
        }

        var total: usize = 0;
        for (plan.order[0..plan.count]) |p| {
            const pass = &builder.passes[p];
            for (pass.uses[0..pass.count]) |use| {
                const id = use.resource;
                const binding = builder.resources[id];
                const image = binding.desc == .image;
                const previous = &resources[id];
                const next = use.access.state();
                var found: ?Transition = null;
                for (plan.boundaries[p].items()) |candidate| {
                    if (candidate.resource != id) continue;
                    found = try resolveBarrier(candidate, initial[id], image, binding.role == .history_previous);
                    break;
                }
                if (placement) |layout| {
                    if (seen & bit(id) == 0 and layout.isPlaced(id)) try checkAlias(layout, plan, &resources, seen, id, found, image);
                }
                seen |= bit(id);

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
                }
                previous.layout = next.layout;
            }
        }
        return total;
    }

    fn checkAlias(layout: *const Placement, plan: *const Plan, resources: *const [max_resources]ResourceState, seen: ResourceMask, id: usize, found: ?Transition, image: bool) !void {
        for (0..max_resources) |other| {
            if (other == id or seen & bit(other) == 0 or layout.heap[other] != layout.heap[id]) continue;
            if (!rangesOverlap(layout.offset[id], layout.size[id], layout.offset[other], layout.size[other])) continue;
            if (livesOverlap(plan.lifetimes[id], plan.lifetimes[other])) return error.AliasedLifetimesOverlap;
            const earlier = resources[other];
            const barrier = found orelse return error.AliasHazard;
            if (image and barrier.before.layout != .undefined) return error.AliasHazard;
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
    var plan = try Plan.compile(&builder);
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
    plan = try Plan.compile(&builder);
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
    var plan = try Plan.compile(&builder);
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
    const plan = try Plan.compile(&builder);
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
    try std.testing.expectError(error.UninitializedGraphResource, Plan.compile(&builder));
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
    const resolved = (try resolveBarrier(entry, initial[third.index], true, false)).?;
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
