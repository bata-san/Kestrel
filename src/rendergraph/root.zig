const std = @import("std");
const rhi = @import("rhi");

pub const max_passes = 32;
pub const max_resources = 32;
pub const GpuTimings = @import("timings.zig").Timings(max_passes);
const max_uses = 24;
const PassMask = u32;
const ResourceMask = u32;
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

const Binding = struct {
    desc: Desc,
    imported: ?Physical,
    initial: State = .{},
    output: bool = false,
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

    pub fn reset(self: *Builder) void {
        self.resource_count = 0;
        self.pass_count = 0;
        self.generation +%= 1;
        self.revision +%= 1;
    }

    pub fn create(self: *Builder, desc: Desc) !Resource {
        return self.addResource(.{ .desc = desc, .imported = null });
    }

    pub fn import(self: *Builder, desc: Desc, physical: Physical, initial: State) !Resource {
        if (std.meta.activeTag(desc) != std.meta.activeTag(physical)) return error.ResourceKindMismatch;
        try self.checkImportIdentity(physical, null);
        return self.addResource(.{ .desc = desc, .imported = physical, .initial = initial });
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

    pub fn history(_: *Builder, _: Desc) error{NotImplemented}!Resource {
        return error.NotImplemented;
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
            if (resource.imported == null and last_writer[id] == 0) return error.UninitializedGraphResource;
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
                    if (after.reads and binding.imported == null) return error.UninitializedGraphResource;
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

fn bit(i: usize) u32 {
    return @as(u32, 1) << @as(u5, @intCast(i));
}

fn needsBarrier(before: State, after: State, image: bool) bool {
    return (image and before.layout != after.layout) or
        (before.scope.stages != 0 and (before.writes or after.writes));
}

fn resolveBarrier(candidate: Transition, initial: State, image: bool) !?Transition {
    if (!candidate.initial) return candidate;
    if (image and initial.layout == .undefined and candidate.after.reads) return error.UninitializedGraphResource;
    if (!needsBarrier(initial, candidate.after, image)) return null;
    var barrier = candidate;
    barrier.before = initial;
    return barrier;
}

const PoolSlot = struct {
    key: [8]u64,
    value: Physical,
    sampled: ?rhi.BindingSlot = null,
    storage: ?rhi.BindingSlot = null,
    state: State = .{},
    retiring: bool = false,

    fn create(desc: Desc) !PoolSlot {
        switch (desc) {
            .buffer => |d| return .{ .key = desc.key(), .value = .{ .buffer = try rhi.createBuffer(d) } },
            .image => |d| {
                const texture = try rhi.createTexture(d);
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
    imported: bool,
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
            const imported = resource.imported != null;
            signature.resources[i] = .{ .name = name, .key = key, .imported = imported, .output = resource.output };
            hash.update(name);
            hash.update(&.{0});
            hash.update(std.mem.asBytes(&key));
            hash.update(&.{ @intFromBool(imported), @intFromBool(resource.output) });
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
            if (x.imported != y.imported or x.output != y.output or !std.mem.eql(u64, &x.key, &y.key) or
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

    /// Compile the CPU plan. Returns true on a structural cache hit.
    pub fn compile(self: *Graph) !bool {
        const signature = Signature.capture(&self.builder);
        if (self.signature) |*previous| {
            if (previous.matches(&signature)) {
                self.compiled_revision = self.builder.revision;
                return true;
            }
        }
        self.plan = try Plan.compile(&self.builder);
        self.signature = signature;
        self.compiled_revision = self.builder.revision;
        self.provisioned = false;
        self.recorded_paranoid = null;
        return false;
    }

    /// Materialize transient resources outside frame recording. A provisioned cache hit is a no-op.
    pub fn provision(self: *Graph) !void {
        if (!self.isCompiled()) return error.UncompiledGraph;
        if (self.provisioned) return;
        const plan = &self.plan;
        plan.slots = @splat(unused);
        var reserved: ResourceMask = 0;

        // Reserve existing exact matches first so new allocations cannot evict them.
        for (self.builder.resources[0..self.builder.resource_count], 0..) |resource, id| {
            if (resource.imported != null or plan.lifetimes[id].first == unused) continue;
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
            if (resource.imported != null or plan.lifetimes[id].first == unused or plan.slots[id] != unused) continue;
            const slot = @ctz(~reserved);
            const entry = &self.pool[slot];
            if (entry.*) |*old| try old.retire();
            entry.* = null;
            entry.* = try PoolSlot.create(resource.desc);
            plan.slots[id] = @intCast(slot);
            reserved |= bit(slot);
        }
        self.provisioned = true;
    }

    fn isCompiled(self: *const Graph) bool {
        return self.signature != null and self.compiled_revision == self.builder.revision;
    }

    pub fn execute(self: *Graph, cmd: rhi.CommandBuffer) !void {
        if (!self.isCompiled()) return error.UncompiledGraph;
        if (!self.provisioned) return error.UnprovisionedGraph;
        self.recorded_paranoid = null;
        var physical: [max_resources]Physical = undefined;
        for (self.builder.resources[0..self.builder.resource_count], 0..) |resource, id| {
            if (resource.imported) |imported| {
                physical[id] = imported;
            } else if (self.plan.slots[id] != unused) {
                physical[id] = self.pool[self.plan.slots[id]].?.value;
            }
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
                const initial = if (!candidate.initial) State{} else if (binding.imported != null)
                    binding.initial
                else
                    self.pool[self.plan.slots[id]].?.state;
                const barrier = (try resolveBarrier(candidate, initial, binding.desc == .image)) orelse continue;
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
        for (self.plan.slots[0..self.builder.resource_count], 0..) |slot, id| {
            if (slot != unused) self.pool[slot].?.state = self.plan.final[id];
        }
    }

    pub fn retire(self: *Graph) !void {
        self.signature = null;
        for (&self.pool) |*entry| {
            if (entry.*) |*slot| try slot.retire();
            entry.* = null;
        }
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
                .output = resource.output,
                .first = if (life.first == unused) null else @as(?Index, life.first),
                .last = if (life.last == unused) null else @as(?Index, life.last),
            });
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
const MockRhi = struct {
    const ResourceState = struct {
        layout: rhi.Layout,
        writer: rhi.Scope = .{},
        readers: rhi.Scope = .{},
        visible: rhi.Scope = .{},
    };

    fn check(builder: *const Builder, plan: *const Plan) !usize {
        var resources: [max_resources]ResourceState = undefined;
        for (builder.resources[0..builder.resource_count], 0..) |resource, id| {
            resources[id] = .{ .layout = resource.initial.layout };
            if (resource.initial.writes) {
                resources[id].writer = resource.initial.scope;
            } else {
                resources[id].readers = resource.initial.scope;
            }
        }

        var total: usize = 0;
        for (plan.order[0..plan.count]) |p| {
            const pass = &builder.passes[p];
            for (pass.uses[0..pass.count]) |use| {
                const id = use.resource;
                const image = builder.resources[id].desc == .image;
                const previous = &resources[id];
                const next = use.access.state();
                var found: ?Transition = null;
                for (plan.boundaries[p].items()) |candidate| {
                    if (candidate.resource != id) continue;
                    found = try resolveBarrier(candidate, builder.resources[id].initial, image);
                    break;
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
                }
                previous.layout = next.layout;
            }
        }
        return total;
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
    try std.testing.expectError(error.NotImplemented, builder.history(mock_image));
    const image = try builder.create(mock_image);
    const buffer = try builder.create(mock_buffer);
    try mockPass(&builder, "Copy before write", .{ .image = image.bind(.transfer_src), .buffer = buffer.bind(.transfer_dst) });
    try mockPass(&builder, "Host", .{ .buffer = buffer.bind(.host_read) });
    try std.testing.expectError(error.UninitializedGraphResource, Plan.compile(&builder));
}
