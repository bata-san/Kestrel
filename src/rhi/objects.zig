const std = @import("std");
const core = @import("core");
const vk = @import("vulkan_c");
const check = @import("vk/loader.zig").check;
const Device = @import("device.zig").Device;
const context = @import("context.zig");
const gpu_memory = @import("memory/root.zig");
const Pool = core.memory.TaggedHandlePool;
const swapchain = @import("swapchain.zig");

pub const Pipeline = PipelinePool.Id;
const PipelinePool = Pool(PipelineObject, opaque {});
pub const PipelineObject = extern struct { handle: vk.VkPipeline, layout: vk.VkPipelineLayout, bindless: bool, push_bytes: u32, compute: bool = false };

const BufferPool = Pool(BufferObject, opaque {});
pub const Buffer = BufferPool.Id;
const TexturePool = Pool(TextureObject, opaque {});
pub const Texture = TexturePool.Id;
const TextureViewPool = Pool(ViewObject, opaque {});
pub const TextureView = TextureViewPool.Id;
const SemaphorePool = Pool(SemaphoreObject, opaque {});
pub const Semaphore = SemaphorePool.Id;
const HeapPool = Pool(HeapObject, opaque {});
/// Device memory shared by placed resources whose lifetimes the caller keeps disjoint.
pub const AliasHeap = HeapPool.Id;

pub const BufferUsage = bitpack struct(u32) {
    transfer_src: bool = false,
    transfer_dst: bool = false,
    uniform_texel: bool = false,
    storage_texel: bool = false,
    uniform: bool = false,
    storage: bool = false,
    index: bool = false,
    vertex: bool = false,
    indirect: bool = false,
    reserved: u23 = 0,
};

pub const TextureUsage = bitpack struct(u32) {
    transfer_src: bool = false,
    transfer_dst: bool = false,
    sampled: bool = false,
    storage: bool = false,
    color_attachment: bool = false,
    depth_stencil_attachment: bool = false,
    reserved: u26 = 0,
};

pub const Format = enum(u32) {
    rgba8_unorm = vk.VK_FORMAT_R8G8B8A8_UNORM,
    rgba8_srgb = vk.VK_FORMAT_R8G8B8A8_SRGB,
    bgra8_unorm = vk.VK_FORMAT_B8G8R8A8_UNORM,
    bgra8_srgb = vk.VK_FORMAT_B8G8R8A8_SRGB,
    rgba16_float = vk.VK_FORMAT_R16G16B16A16_SFLOAT,
    r32_float = vk.VK_FORMAT_R32_SFLOAT,
    rgba32_float = vk.VK_FORMAT_R32G32B32A32_SFLOAT,
    bc7_srgb = vk.VK_FORMAT_BC7_SRGB_BLOCK,
    bc7_unorm = vk.VK_FORMAT_BC7_UNORM_BLOCK,
    bc5_unorm = vk.VK_FORMAT_BC5_UNORM_BLOCK,
    d32_float = vk.VK_FORMAT_D32_SFLOAT,
};

pub const Aspect = bitpack struct(u32) {
    color: bool = false,
    depth: bool = false,
    stencil: bool = false,
    reserved: u29 = 0,
};

pub const Subresources = extern struct {
    aspect: Aspect = .{ .color = true },
    first_mip: u32 = 0,
    mip_count: u32 = 1,
    first_layer: u32 = 0,
    layer_count: u32 = 1,
};

pub fn nativeRange(self: Subresources) vk.VkImageSubresourceRange {
    return .{
        .aspectMask = @bitCast(self.aspect),
        .baseMipLevel = self.first_mip,
        .levelCount = self.mip_count,
        .baseArrayLayer = self.first_layer,
        .layerCount = self.layer_count,
    };
}

pub const Memory = gpu_memory.Placement;
pub const TextureType = enum(u32) { image_2d = vk.VK_IMAGE_TYPE_2D, image_3d = vk.VK_IMAGE_TYPE_3D };
pub const ViewType = enum(u32) {
    view_2d = vk.VK_IMAGE_VIEW_TYPE_2D,
    view_3d = vk.VK_IMAGE_VIEW_TYPE_3D,
    cube = vk.VK_IMAGE_VIEW_TYPE_CUBE,
    array_2d = vk.VK_IMAGE_VIEW_TYPE_2D_ARRAY,
};

pub const BufferDesc = extern struct {
    size: u64,
    usage: BufferUsage,
    memory: Memory = .device,
    device_address: bool = false,
    acceleration_structure_storage: bool = false,
    acceleration_structure_build_input: bool = false,
    name: [*:0]const u8,
};

pub const TextureDesc = extern struct {
    width: u32,
    height: u32,
    depth: u32 = 1,
    layers: u32 = 1,
    mip_count: u32 = 1,
    format: Format,
    usage: TextureUsage,
    kind: TextureType = .image_2d,
    cube_compatible: bool = false,
    name: [*:0]const u8,
};

pub const TextureViewDesc = extern struct {
    texture: Texture,
    kind: ViewType = .view_2d,
    range: Subresources = .{},
    name: [*:0]const u8,
};

const Allocation = gpu_memory.Allocation;
const BufferObject = extern struct {
    handle: vk.VkBuffer,
    memory: Allocation,
    size: u64,
    usage: BufferUsage,
    placement: Memory,
    addressable: bool,
    bindings: u32 = 0,
};
const TextureObject = extern struct {
    handle: vk.VkImage,
    memory: Allocation,
    format: Format,
    usage: TextureUsage,
    width: u32,
    height: u32,
    depth: u32,
    mip_count: u32,
    layers: u32,
    kind: TextureType,
    cube_compatible: bool,
    views: u32 = 0,
};
const ViewObject = extern struct {
    handle: vk.VkImageView,
    owner: Texture,
    width: u32,
    height: u32,
    kind: ViewType,
    mip_count: u32,
    bindings: u32 = 0,
};
const SemaphoreObject = extern struct { handle: vk.VkSemaphore, timeline: bool };
const HeapObject = extern struct { memory: Allocation, size: u64, type_index: u32 };

pub const MemoryRequirements = extern struct {
    size: u64,
    alignment: u64,
    type_bits: u32,
    /// The driver requires a dedicated allocation, so the resource cannot be placed in a heap.
    dedicated: bool,
};

pub const AliasHeapDesc = extern struct {
    size: u64,
    type_bits: u32,
    name: [*:0]const u8,
};

pub const Retired = union(enum) {
    buffer: BufferObject,
    texture: TextureObject,
    view: ViewObject,
    semaphore: SemaphoreObject,
    pipeline: PipelineObject,
    swapchain: *swapchain.Generation,
    binding: @import("binding/root.zig").Slot,
    heap: HeapObject,

    pub fn destroy(self: Retired, ctx: *context.Context) void {
        const device = &ctx.device;
        const d = &device.dispatch;
        switch (self) {
            .buffer => |object| {
                d.vkDestroyBuffer(device.handle, object.handle, null);
                ctx.memory.release(device, object.memory);
            },
            .texture => |object| {
                if (object.memory.handle != null) {
                    d.vkDestroyImage(device.handle, object.handle, null);
                    ctx.memory.release(device, object.memory);
                }
            },
            .view => |object| d.vkDestroyImageView(device.handle, object.handle, null),
            .semaphore => |object| d.vkDestroySemaphore(device.handle, object.handle, null),
            .pipeline => |object| {
                if (object.handle != null) d.vkDestroyPipeline(device.handle, object.handle, null);
                if (object.layout != null) d.vkDestroyPipelineLayout(device.handle, object.layout, null);
            },
            .binding => |slot| ctx.bindings.recycle(slot),
            .heap => |object| ctx.memory.release(device, object.memory),
            .swapchain => |generation| generation.destroy(device),
        }
    }
};

pub const Storage = struct {
    buffer: BufferPool,
    texture: TexturePool,
    view: TextureViewPool,
    semaphore: SemaphorePool,
    pipeline: PipelinePool,
    heap: HeapPool,

    pub fn init(arena: *core.memory.Arena) !Storage {
        return .{
            .buffer = try .init(arena, 4096),
            .texture = try .init(arena, 4096),
            .view = try .init(arena, 4096),
            .semaphore = try .init(arena, 256),
            .pipeline = try .init(arena, 256),
            .heap = try .init(arena, 64),
        };
    }

    pub fn destroy(self: *Storage, ctx: *context.Context) void {
        inline for (.{ .view, .texture, .buffer, .semaphore, .pipeline, .heap }) |kind| {
            const pool = &@field(self, @tagName(kind));
            for (0..pool.capacity) |index| {
                if (pool.liveAt(@intCast(index))) |entry|
                    @unionInit(Retired, @tagName(kind), entry.*).destroy(ctx);
            }
        }
    }
};

fn bufferInfo(desc: BufferDesc) !vk.VkBufferCreateInfo {
    try requireName(desc.name);
    if (desc.size == 0) return error.InvalidBufferSize;
    const usage: u32 = @bitCast(desc.usage);
    const extra: u32 =
        (if (desc.device_address) @as(u32, vk.VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT) else 0) |
        (if (desc.acceleration_structure_storage) @as(u32, vk.VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR) else 0) |
        (if (desc.acceleration_structure_build_input) @as(u32, vk.VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR) else 0);
    const info: vk.VkBufferCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = desc.size,
        .usage = usage | extra,
        .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
    };
    if (info.usage == 0 or desc.usage.reserved != 0) return error.InvalidBufferUsage;
    return info;
}

pub fn createBuffer(desc: BufferDesc) !Buffer {
    const info = try bufferInfo(desc);
    const ctx = try context.get();
    const d = &ctx.device.dispatch;
    const device = ctx.device.handle;

    var handle: vk.VkBuffer = null;
    var memory: ?Allocation = null;
    try check(d.vkCreateBuffer(device, &info, null, &handle), "vkCreateBuffer");
    errdefer {
        d.vkDestroyBuffer(device, handle, null);
        if (memory) |allocation| ctx.memory.release(&ctx.device, allocation);
    }
    const query: vk.VkBufferMemoryRequirementsInfo2 = .{
        .sType = vk.VK_STRUCTURE_TYPE_BUFFER_MEMORY_REQUIREMENTS_INFO_2,
        .buffer = handle,
    };
    var dedicated: vk.VkMemoryDedicatedRequirements = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS };
    var requirements: vk.VkMemoryRequirements2 = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2, .pNext = &dedicated };
    d.vkGetBufferMemoryRequirements2(device, &query, &requirements);
    memory = try ctx.memory.allocate(&ctx.device, requirements.memoryRequirements, dedicated, desc.memory, handle, null, desc.device_address, desc.name);
    try check(d.vkBindBufferMemory(device, handle, memory.?.handle, memory.?.offset), "vkBindBufferMemory");
    try ctx.device.setDebugName(vk.VK_OBJECT_TYPE_BUFFER, @intFromPtr(handle), desc.name);
    return ctx.objects.buffer.add(.{
        .handle = handle,
        .memory = memory.?,
        .size = desc.size,
        .usage = desc.usage,
        .placement = desc.memory,
        .addressable = desc.device_address,
    });
}

fn textureInfo(ctx: *const context.Context, desc: TextureDesc) !vk.VkImageCreateInfo {
    try requireName(desc.name);
    if (desc.width == 0 or desc.height == 0 or desc.depth == 0 or desc.layers == 0)
        return error.InvalidTextureDimensions;
    const largest = @max(desc.width, desc.height, desc.depth);
    if (desc.mip_count == 0 or desc.mip_count > 32 - @clz(largest)) return error.InvalidMipCount;
    if ((desc.kind == .image_2d and desc.depth != 1) or (desc.kind == .image_3d and desc.layers != 1))
        return error.InvalidTextureDimensions;
    if (desc.cube_compatible and (desc.kind != .image_2d or desc.width != desc.height or desc.layers < 6))
        return error.InvalidCubeDimensions;
    if (@as(u32, @bitCast(desc.usage)) == 0 or desc.usage.reserved != 0) return error.InvalidTextureUsage;
    if (if (desc.format == .d32_float) desc.usage.color_attachment else desc.usage.depth_stencil_attachment)
        return error.InvalidTextureUsage;
    if ((desc.format == .bc7_srgb or desc.format == .bc7_unorm or desc.format == .bc5_unorm) and
        !ctx.device.caps.texture_compression_bc) return error.TextureCompressionBCUnavailable;
    return .{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .flags = if (desc.cube_compatible) vk.VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT else 0,
        .imageType = @backingInt(desc.kind),
        .format = @backingInt(desc.format),
        .extent = .{ .width = desc.width, .height = desc.height, .depth = desc.depth },
        .mipLevels = desc.mip_count,
        .arrayLayers = desc.layers,
        .samples = vk.VK_SAMPLE_COUNT_1_BIT,
        .tiling = vk.VK_IMAGE_TILING_OPTIMAL,
        .usage = @bitCast(desc.usage),
        .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
        .initialLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
    };
}

pub fn createTexture(desc: TextureDesc) !Texture {
    const ctx = try context.get();
    const info = try textureInfo(ctx, desc);
    const d = &ctx.device.dispatch;
    const device = ctx.device.handle;

    var handle: vk.VkImage = null;
    var memory: ?Allocation = null;
    try check(d.vkCreateImage(device, &info, null, &handle), "vkCreateImage");
    errdefer {
        d.vkDestroyImage(device, handle, null);
        if (memory) |allocation| ctx.memory.release(&ctx.device, allocation);
    }
    const query: vk.VkImageMemoryRequirementsInfo2 = .{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_REQUIREMENTS_INFO_2,
        .image = handle,
    };
    var dedicated: vk.VkMemoryDedicatedRequirements = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS };
    var requirements: vk.VkMemoryRequirements2 = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2, .pNext = &dedicated };
    d.vkGetImageMemoryRequirements2(device, &query, &requirements);
    memory = try ctx.memory.allocate(&ctx.device, requirements.memoryRequirements, dedicated, .device, null, handle, false, desc.name);
    try check(d.vkBindImageMemory(device, handle, memory.?.handle, memory.?.offset), "vkBindImageMemory");
    try ctx.device.setDebugName(vk.VK_OBJECT_TYPE_IMAGE, @intFromPtr(handle), desc.name);
    return addTexture(ctx, desc, handle, memory.?);
}

fn addTexture(ctx: *context.Context, desc: TextureDesc, handle: vk.VkImage, memory: Allocation) !Texture {
    return ctx.objects.texture.add(.{
        .handle = handle,
        .memory = memory,
        .format = desc.format,
        .usage = desc.usage,
        .width = desc.width,
        .height = desc.height,
        .depth = desc.depth,
        .mip_count = desc.mip_count,
        .layers = desc.layers,
        .kind = desc.kind,
        .cube_compatible = desc.cube_compatible,
    });
}

pub fn createTextureView(desc: TextureViewDesc) !TextureView {
    try requireName(desc.name);
    const ctx = try context.get();
    const texture = ctx.objects.texture.get(desc.texture) orelse return error.InvalidTexture;
    if (!texture.usage.sampled and !texture.usage.storage and !texture.usage.color_attachment and !texture.usage.depth_stencil_attachment)
        return error.TextureDoesNotSupportViews;
    if (!validRange(texture, desc.range)) return error.InvalidSubresources;
    const compatible = switch (desc.kind) {
        .view_2d => texture.kind == .image_2d and desc.range.layer_count == 1,
        .view_3d => texture.kind == .image_3d,
        .array_2d => texture.kind == .image_2d,
        .cube => texture.cube_compatible and desc.range.layer_count == 6,
    };
    if (!compatible) return error.IncompatibleTextureView;
    const info: vk.VkImageViewCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        .image = texture.handle,
        .viewType = @backingInt(desc.kind),
        .format = @backingInt(texture.format),
        .subresourceRange = nativeRange(desc.range),
    };
    var handle: vk.VkImageView = null;
    const device = &ctx.device;
    try check(device.dispatch.vkCreateImageView(device.handle, &info, null, &handle), "vkCreateImageView");
    errdefer device.dispatch.vkDestroyImageView(device.handle, handle, null);
    try device.setDebugName(vk.VK_OBJECT_TYPE_IMAGE_VIEW, @intFromPtr(handle), desc.name);
    const view = try ctx.objects.view.add(.{
        .handle = handle,
        .owner = desc.texture,
        .width = @max(1, texture.width >> @intCast(desc.range.first_mip)),
        .height = @max(1, texture.height >> @intCast(desc.range.first_mip)),
        .kind = desc.kind,
        .mip_count = desc.range.mip_count,
    });
    texture.views += 1;
    return view;
}

fn requirementsOf(requirements: vk.VkMemoryRequirements2, dedicated: vk.VkMemoryDedicatedRequirements) MemoryRequirements {
    return .{
        .size = requirements.memoryRequirements.size,
        .alignment = requirements.memoryRequirements.alignment,
        .type_bits = requirements.memoryRequirements.memoryTypeBits,
        .dedicated = dedicated.requiresDedicatedAllocation != 0,
    };
}

/// Query placement requirements without creating the resource. Valid outside frames and during them.
pub fn textureRequirements(desc: TextureDesc) !MemoryRequirements {
    const ctx = try context.get();
    const info = try textureInfo(ctx, desc);
    const query: vk.VkDeviceImageMemoryRequirements = .{
        .sType = vk.VK_STRUCTURE_TYPE_DEVICE_IMAGE_MEMORY_REQUIREMENTS,
        .pCreateInfo = &info,
    };
    var dedicated: vk.VkMemoryDedicatedRequirements = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS };
    var requirements: vk.VkMemoryRequirements2 = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2, .pNext = &dedicated };
    ctx.device.dispatch.vkGetDeviceImageMemoryRequirements(ctx.device.handle, &query, &requirements);
    return requirementsOf(requirements, dedicated);
}

pub fn bufferRequirements(desc: BufferDesc) !MemoryRequirements {
    const info = try bufferInfo(desc);
    const ctx = try context.get();
    const query: vk.VkDeviceBufferMemoryRequirements = .{
        .sType = vk.VK_STRUCTURE_TYPE_DEVICE_BUFFER_MEMORY_REQUIREMENTS,
        .pCreateInfo = &info,
    };
    var dedicated: vk.VkMemoryDedicatedRequirements = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS };
    var requirements: vk.VkMemoryRequirements2 = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2, .pNext = &dedicated };
    ctx.device.dispatch.vkGetDeviceBufferMemoryRequirements(ctx.device.handle, &query, &requirements);
    return requirementsOf(requirements, dedicated);
}

/// Allocate device-local memory for placed resources. Create heaps outside frame recording.
pub fn createAliasHeap(desc: AliasHeapDesc) !AliasHeap {
    try requireName(desc.name);
    const ctx = try context.get();
    const memory = try ctx.memory.allocateHeap(&ctx.device, desc.size, desc.type_bits, desc.name);
    errdefer ctx.memory.release(&ctx.device, memory);
    return ctx.objects.heap.add(.{ .memory = memory, .size = desc.size, .type_index = ctx.memory.typeIndex(memory) });
}

/// Retire placed resources before their heap. Destruction is deferred in retirement order.
pub fn destroyAliasHeap(id: AliasHeap) !void {
    try retire(.heap, id);
}

fn placedMemory(ctx: *context.Context, heap: AliasHeap, offset: u64, requirements: vk.VkMemoryRequirements) !Allocation {
    const object = ctx.objects.heap.get(heap) orelse return error.InvalidAliasHeap;
    if (requirements.memoryTypeBits & (@as(u32, 1) << @intCast(object.type_index)) == 0) return error.IncompatibleAliasHeap;
    if (offset % requirements.alignment != 0) return error.MisalignedPlacement;
    if (offset > object.size or requirements.size > object.size - offset) return error.PlacementOutOfBounds;
    return .{ .handle = object.memory.handle, .offset = offset, .block = gpu_memory.placed_block };
}

/// Bind a new buffer at an offset of an alias heap. Only device memory without device addresses can be placed.
pub fn createPlacedBuffer(desc: BufferDesc, heap: AliasHeap, offset: u64) !Buffer {
    if (desc.memory != .device or desc.device_address) return error.UnplaceableBuffer;
    const info = try bufferInfo(desc);
    const ctx = try context.get();
    const d = &ctx.device.dispatch;
    const device = ctx.device.handle;
    var handle: vk.VkBuffer = null;
    try check(d.vkCreateBuffer(device, &info, null, &handle), "vkCreateBuffer");
    errdefer d.vkDestroyBuffer(device, handle, null);
    const query: vk.VkBufferMemoryRequirementsInfo2 = .{
        .sType = vk.VK_STRUCTURE_TYPE_BUFFER_MEMORY_REQUIREMENTS_INFO_2,
        .buffer = handle,
    };
    var requirements: vk.VkMemoryRequirements2 = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2 };
    d.vkGetBufferMemoryRequirements2(device, &query, &requirements);
    const memory = try placedMemory(ctx, heap, offset, requirements.memoryRequirements);
    try check(d.vkBindBufferMemory(device, handle, memory.handle, memory.offset), "vkBindBufferMemory");
    try ctx.device.setDebugName(vk.VK_OBJECT_TYPE_BUFFER, @intFromPtr(handle), desc.name);
    return ctx.objects.buffer.add(.{
        .handle = handle,
        .memory = memory,
        .size = desc.size,
        .usage = desc.usage,
        .placement = desc.memory,
        .addressable = false,
    });
}

/// Bind a new texture at an offset of an alias heap. Its contents start undefined.
pub fn createPlacedTexture(desc: TextureDesc, heap: AliasHeap, offset: u64) !Texture {
    const ctx = try context.get();
    const info = try textureInfo(ctx, desc);
    const d = &ctx.device.dispatch;
    const device = ctx.device.handle;
    var handle: vk.VkImage = null;
    try check(d.vkCreateImage(device, &info, null, &handle), "vkCreateImage");
    errdefer d.vkDestroyImage(device, handle, null);
    const query: vk.VkImageMemoryRequirementsInfo2 = .{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_REQUIREMENTS_INFO_2,
        .image = handle,
    };
    var dedicated: vk.VkMemoryDedicatedRequirements = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS };
    var requirements: vk.VkMemoryRequirements2 = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2, .pNext = &dedicated };
    d.vkGetImageMemoryRequirements2(device, &query, &requirements);
    if (dedicated.requiresDedicatedAllocation != 0) return error.UnplaceableTexture;
    const memory = try placedMemory(ctx, heap, offset, requirements.memoryRequirements);
    try check(d.vkBindImageMemory(device, handle, memory.handle, memory.offset), "vkBindImageMemory");
    try ctx.device.setDebugName(vk.VK_OBJECT_TYPE_IMAGE, @intFromPtr(handle), desc.name);
    return addTexture(ctx, desc, handle, memory);
}

pub fn borrowSwapchainTexture(handle: vk.VkImage, desc: TextureDesc) !Texture {
    const ctx = try context.get();
    try ctx.device.setDebugName(vk.VK_OBJECT_TYPE_IMAGE, @intFromPtr(handle), desc.name);
    return ctx.objects.texture.add(.{
        .handle = handle,
        .memory = .{},
        .format = desc.format,
        .usage = desc.usage,
        .width = desc.width,
        .height = desc.height,
        .depth = desc.depth,
        .mip_count = 1,
        .layers = 1,
        .kind = .image_2d,
        .cube_compatible = false,
    });
}

pub fn createBinarySemaphore(name: [*:0]const u8) !Semaphore {
    return addSemaphore(name, null);
}

pub fn validRange(texture: *const TextureObject, range: Subresources) bool {
    const aspect: u32 = @bitCast(range.aspect);
    const supported: u32 = if (texture.format == .d32_float) vk.VK_IMAGE_ASPECT_DEPTH_BIT else vk.VK_IMAGE_ASPECT_COLOR_BIT;
    return aspect == supported and
        range.first_mip < texture.mip_count and range.mip_count > 0 and range.mip_count <= texture.mip_count - range.first_mip and
        range.first_layer < texture.layers and range.layer_count > 0 and range.layer_count <= texture.layers - range.first_layer;
}

pub fn createTimeline(device: *const Device, name: [*:0]const u8, initial: u64) !vk.VkSemaphore {
    const timeline: vk.VkSemaphoreTypeCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO,
        .semaphoreType = vk.VK_SEMAPHORE_TYPE_TIMELINE,
        .initialValue = initial,
    };
    return createNativeSemaphore(device, name, &timeline);
}

fn createNativeSemaphore(device: *const Device, name: [*:0]const u8, next: ?*const anyopaque) !vk.VkSemaphore {
    try requireName(name);
    const info: vk.VkSemaphoreCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO,
        .pNext = next,
    };
    var handle: vk.VkSemaphore = null;
    try check(device.dispatch.vkCreateSemaphore(device.handle, &info, null, &handle), "vkCreateSemaphore");
    errdefer device.dispatch.vkDestroySemaphore(device.handle, handle, null);
    try device.setDebugName(vk.VK_OBJECT_TYPE_SEMAPHORE, @intFromPtr(handle), name);
    return handle;
}

pub fn createSemaphore(name: [*:0]const u8, initial: u64) !Semaphore {
    return addSemaphore(name, initial);
}

fn addSemaphore(name: [*:0]const u8, initial: ?u64) !Semaphore {
    const ctx = try context.get();
    const handle = if (initial) |value| try createTimeline(&ctx.device, name, value) else try createNativeSemaphore(&ctx.device, name, null);
    errdefer ctx.device.dispatch.vkDestroySemaphore(ctx.device.handle, handle, null);
    return ctx.objects.semaphore.add(.{ .handle = handle, .timeline = initial != null });
}

pub fn signalSemaphore(semaphore: Semaphore, value: u64) !void {
    const ctx = try context.get();
    const object = ctx.objects.semaphore.get(semaphore) orelse return error.InvalidSemaphore;
    if (!object.timeline) return error.ExpectedTimelineSemaphore;
    const info: vk.VkSemaphoreSignalInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_SIGNAL_INFO,
        .semaphore = object.handle,
        .value = value,
    };
    try check(ctx.device.dispatch.vkSignalSemaphore(ctx.device.handle, &info), "vkSignalSemaphore");
}

pub fn destroyBuffer(id: Buffer) !void {
    const ctx = try context.get();
    const buffer = ctx.objects.buffer.get(id) orelse return error.InvalidHandle;
    if (buffer.bindings != 0) return error.BufferHasLiveBindings;
    try retire(.buffer, id);
}

pub fn destroyTexture(id: Texture) !void {
    const ctx = try context.get();
    const texture = ctx.objects.texture.get(id) orelse return error.InvalidTexture;
    if (texture.memory.handle == null) return error.BorrowedTexture;
    if (texture.views != 0) return error.TextureHasLiveViews;
    try retire(.texture, id);
}

pub fn destroyTextureView(id: TextureView) !void {
    const ctx = try context.get();
    const view = ctx.objects.view.get(id) orelse return error.InvalidTextureView;
    if (view.bindings != 0) return error.ViewHasLiveBindings;
    const owner = ctx.objects.texture.get(view.owner).?;
    try retire(.view, id);
    owner.views -= 1;
}

pub fn destroySemaphore(id: Semaphore) !void {
    try retire(.semaphore, id);
}

pub fn retire(comptime kind: std.meta.Tag(Retired), id: anytype) !void {
    const ctx = try context.get();
    // All uses must have been submitted before the retirement values are captured.
    if (ctx.frame_open) return error.FrameStillOpen;
    const pool = &@field(ctx.objects, @tagName(kind));
    const entry = pool.get(id) orelse return error.InvalidHandle;
    try ctx.enqueue(@unionInit(Retired, @tagName(kind), entry.*));
    _ = pool.remove(id);
}

pub fn bufferDeviceAddress(id: Buffer) !u64 {
    const ctx = try context.get();
    const buffer = ctx.objects.buffer.get(id) orelse return error.InvalidBuffer;
    if (!buffer.addressable) return error.BufferNotAddressable;
    const info: vk.VkBufferDeviceAddressInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO,
        .buffer = buffer.handle,
    };
    return ctx.device.dispatch.vkGetBufferDeviceAddress(ctx.device.handle, &info);
}

/// The caller waits for the submission containing the host-read barrier.
pub fn readBuffer(id: Buffer, bytes: []u8) !void {
    const ctx = try context.get();
    const buffer = ctx.objects.buffer.get(id) orelse return error.InvalidBuffer;
    if (buffer.placement != .readback) return error.BufferNotReadable;
    if (bytes.len > buffer.size) return error.BufferRangeOutOfBounds;
    if (bytes.len == 0) return;
    const data = ctx.memory.mapped(buffer.memory) orelse return error.BufferNotMapped;
    try ctx.memory.cache(&ctx.device, buffer.memory, 0, bytes.len, false);
    @memcpy(bytes, data[0..bytes.len]);
}

fn requireName(name: [*:0]const u8) !void {
    if (name[0] == 0) return error.EmptyDebugName;
}
