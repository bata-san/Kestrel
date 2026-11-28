const vk = @import("vulkan_c");
const core = @import("core");
const context = @import("../context.zig");
const objects = @import("../objects.zig");
const Device = @import("../device.zig").Device;
const descriptor_sets = @import("descriptor_sets.zig");

pub const Backend = descriptor_sets.Backend;
pub const Kind = descriptor_sets.Kind;
pub const Sampler = enum(u32) {
    linear_repeat,
    nearest_repeat,
    linear_clamp,
    nearest_clamp,
    linear_repeat_aniso4,
    nearest_repeat_aniso4,
    linear_clamp_aniso4,
    nearest_clamp_aniso4,
    linear_repeat_aniso16,
    nearest_repeat_aniso16,
    linear_clamp_aniso16,
    nearest_clamp_aniso16,
};

const Slots = core.memory.TaggedHandlePool(u32, opaque {});
pub const Slot = enum(u32) {
    none = 0,
    _,

    const kind_shift = 18;
    const kind_mask = 3 << kind_shift;

    fn make(kind_value: Kind, handle: Slots.Id) Slot {
        return @fromBackingInt(@intCast(handle.bits | (@as(u32, @backingInt(kind_value)) << kind_shift)));
    }

    fn kind(self: Slot) Kind {
        return @fromBackingInt(@intCast((@backingInt(self) & kind_mask) >> kind_shift));
    }

    fn id(self: Slot) Slots.Id {
        return .{ .bits = @backingInt(self) & ~@as(u32, kind_mask) };
    }
};

pub const Table = struct {
    backend: Backend,
    slots: [4]Slots,

    pub fn init(arena: *core.memory.Arena, device: *const Device) !Table {
        const backend = try Backend.init(device);
        errdefer backend.deinit(device);
        var slots: [4]Slots = undefined;
        for (&slots, backend.counts, 0..) |*pool, count, i| {
            pool.* = try Slots.init(arena, if (i == @backingInt(Kind.sampler)) 1 else count);
        }
        return .{ .backend = backend, .slots = slots };
    }

    pub fn recycle(self: *Table, slot: Slot) void {
        _ = self.slots[@backingInt(slot.kind())].remove(slot.id());
    }
};

fn ensureUpdatesSafe(ctx: *context.Context) !void {
    if (!ctx.device.caps.descriptor_binding_update_unused_while_pending) try context.waitIdle();
}

pub fn registerStorageBuffer(id: objects.Buffer) !Slot {
    const ctx = try context.get();
    const buffer = ctx.objects.buffer.get(id) orelse return error.InvalidBuffer;
    if (!buffer.usage.storage or buffer.size > ctx.device.limits.maxStorageBufferRange) return error.InvalidBufferUsage;
    try ensureUpdatesSafe(ctx);
    const slot = Slot.make(.storage_buffer, try ctx.bindings.slots[@backingInt(Kind.storage_buffer)].add(id.bits));
    const info: vk.VkDescriptorBufferInfo = .{ .buffer = buffer.handle, .range = buffer.size };
    ctx.bindings.backend.write(&ctx.device, slot.kind(), descriptorIndex(slot), null, &info);
    buffer.bindings += 1;
    return slot;
}

pub fn registerTexture(id: objects.TextureView, kind: Kind) !Slot {
    if (kind != .sampled_image and kind != .storage_image) return error.InvalidBindingKind;
    const ctx = try context.get();
    const view = ctx.objects.view.get(id) orelse return error.InvalidTextureView;
    const texture = ctx.objects.texture.get(view.owner).?;
    if ((kind == .sampled_image and !texture.usage.sampled) or (kind == .storage_image and !texture.usage.storage))
        return error.InvalidTextureUsage;
    try ensureUpdatesSafe(ctx);
    const slot = Slot.make(kind, try ctx.bindings.slots[@backingInt(kind)].add(id.bits));
    const info: vk.VkDescriptorImageInfo = .{
        .imageView = view.handle,
        .imageLayout = if (kind == .sampled_image) vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL else vk.VK_IMAGE_LAYOUT_GENERAL,
    };
    ctx.bindings.backend.write(&ctx.device, kind, descriptorIndex(slot), &info, null);
    view.bindings += 1;
    return slot;
}

const retired_flag: u32 = 0;

pub fn retire(slot: Slot) !void {
    if (slot.kind() == .sampler) return error.InvalidBindingKind;
    const ctx = try context.get();
    if (ctx.frame_open) return error.DestroyDuringFrame;
    const entry = ctx.bindings.slots[@backingInt(slot.kind())].get(slot.id()) orelse return error.InvalidBinding;
    const bits = entry.*;
    if (bits == retired_flag) return error.InvalidBinding;
    try ctx.enqueue(.{ .binding = slot });
    entry.* = retired_flag;
    switch (slot.kind()) {
        .storage_buffer => ctx.objects.buffer.get(.{ .bits = bits }).?.bindings -= 1,
        .sampled_image, .storage_image => ctx.objects.view.get(.{ .bits = bits }).?.bindings -= 1,
        .sampler => unreachable,
    }
}

pub fn index(slot: Slot) !u32 {
    const ctx = try context.get();
    const entry = ctx.bindings.slots[@backingInt(slot.kind())].get(slot.id()) orelse return error.InvalidBinding;
    if (entry.* == retired_flag) return error.InvalidBinding;
    return descriptorIndex(slot);
}

fn descriptorIndex(slot: Slot) u32 {
    return slot.id().index();
}
