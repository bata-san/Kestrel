const vk = @import("vulkan_c");
const context = @import("context.zig");
const objects = @import("objects.zig");
const CommandBuffer = context.CommandBuffer;

pub const Stage = struct {
    pub const none: u64 = 0;
    pub const vertex: u64 = vk.VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT;
    pub const fragment: u64 = vk.VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT;
    pub const compute: u64 = vk.VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT;
    pub const index_input: u64 = vk.VK_PIPELINE_STAGE_2_INDEX_INPUT_BIT;
    pub const indirect: u64 = vk.VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT;
    pub const color_output: u64 = vk.VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT;
    pub const depth_tests: u64 = vk.VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | vk.VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT;
    pub const copy: u64 = vk.VK_PIPELINE_STAGE_2_COPY_BIT;
    pub const clear: u64 = vk.VK_PIPELINE_STAGE_2_CLEAR_BIT;
    pub const host: u64 = vk.VK_PIPELINE_STAGE_2_HOST_BIT;
    pub const all_commands: u64 = vk.VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT;
};

pub const Access = struct {
    pub const none: u64 = 0;
    pub const depth_read: u64 = vk.VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT;
    pub const index_read: u64 = vk.VK_ACCESS_2_INDEX_READ_BIT;
    pub const indirect_read: u64 = vk.VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT;
    pub const sampled_read: u64 = vk.VK_ACCESS_2_SHADER_SAMPLED_READ_BIT;
    pub const storage_read: u64 = vk.VK_ACCESS_2_SHADER_STORAGE_READ_BIT;
    pub const storage_write: u64 = vk.VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT;
    pub const memory_write: u64 = vk.VK_ACCESS_2_MEMORY_WRITE_BIT;
    pub const color_read: u64 = vk.VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT;
    pub const color_write: u64 = vk.VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT;
    pub const depth_read_write: u64 = vk.VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT | vk.VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT;
    pub const memory_read: u64 = vk.VK_ACCESS_2_MEMORY_READ_BIT;
    pub const transfer_read: u64 = vk.VK_ACCESS_2_TRANSFER_READ_BIT;
    pub const transfer_write: u64 = vk.VK_ACCESS_2_TRANSFER_WRITE_BIT;
    pub const host_read: u64 = vk.VK_ACCESS_2_HOST_READ_BIT;
};

pub const Layout = enum(u32) {
    undefined = vk.VK_IMAGE_LAYOUT_UNDEFINED,
    present = vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
    general = vk.VK_IMAGE_LAYOUT_GENERAL,
    color_attachment = vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
    depth_attachment = vk.VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
    depth_read = vk.VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL,
    shader_read = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
    transfer_src = vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
    transfer_dst = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
};

pub const Scope = extern struct {
    stages: u64 = Stage.none,
    access: u64 = Access.none,
};

pub const MemoryBarrier = extern struct {
    src: Scope,
    dst: Scope,
};

pub const Ownership = extern struct {
    source: u32 = vk.VK_QUEUE_FAMILY_IGNORED,
    destination: u32 = vk.VK_QUEUE_FAMILY_IGNORED,
};

pub const BufferBarrier = extern struct {
    buffer: objects.Buffer,
    src: Scope,
    dst: Scope,
    ownership: Ownership = .{},
    offset: u64 = 0,
    size: u64 = vk.VK_WHOLE_SIZE,
};

pub const TextureBarrier = extern struct {
    texture: objects.Texture,
    src: Scope,
    dst: Scope,
    ownership: Ownership = .{},
    old_layout: Layout,
    new_layout: Layout,
    range: objects.Subresources = .{},
};

const max_barriers = 32;

/// Emit one synchronization2 dependency. Layouts and access scopes come from the caller.
pub fn pipelineBarrier(
    id: CommandBuffer,
    memory: []const MemoryBarrier,
    buffers: []const BufferBarrier,
    textures: []const TextureBarrier,
) !void {
    if (memory.len > max_barriers or buffers.len > max_barriers or textures.len > max_barriers)
        return error.TooManyBarriers;
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    var native_memory: [max_barriers]vk.VkMemoryBarrier2 = undefined;
    for (memory, 0..) |barrier, index| {
        native_memory[index] = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
            .srcStageMask = barrier.src.stages,
            .srcAccessMask = barrier.src.access,
            .dstStageMask = barrier.dst.stages,
            .dstAccessMask = barrier.dst.access,
        };
    }
    var native_buffers: [max_barriers]vk.VkBufferMemoryBarrier2 = undefined;
    for (buffers, 0..) |barrier, index| {
        const buffer = ctx.objects.buffer.get(barrier.buffer) orelse return error.InvalidBuffer;
        if (barrier.offset >= buffer.size or barrier.size == 0 or
            (barrier.size != vk.VK_WHOLE_SIZE and barrier.size > buffer.size - barrier.offset))
            return error.BufferRangeOutOfBounds;
        native_buffers[index] = .{
            .sType = vk.VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER_2,
            .srcStageMask = barrier.src.stages,
            .srcAccessMask = barrier.src.access,
            .dstStageMask = barrier.dst.stages,
            .dstAccessMask = barrier.dst.access,
            .srcQueueFamilyIndex = barrier.ownership.source,
            .dstQueueFamilyIndex = barrier.ownership.destination,
            .buffer = buffer.handle,
            .offset = barrier.offset,
            .size = barrier.size,
        };
    }
    var native_textures: [max_barriers]vk.VkImageMemoryBarrier2 = undefined;
    for (textures, 0..) |barrier, index| {
        const texture = ctx.objects.texture.get(barrier.texture) orelse return error.InvalidTexture;
        if (!objects.validRange(texture, barrier.range)) return error.InvalidSubresources;
        native_textures[index] = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
            .srcStageMask = barrier.src.stages,
            .srcAccessMask = barrier.src.access,
            .dstStageMask = barrier.dst.stages,
            .dstAccessMask = barrier.dst.access,
            .oldLayout = @backingInt(barrier.old_layout),
            .newLayout = @backingInt(barrier.new_layout),
            .srcQueueFamilyIndex = barrier.ownership.source,
            .dstQueueFamilyIndex = barrier.ownership.destination,
            .image = texture.handle,
            .subresourceRange = objects.nativeRange(barrier.range),
        };
    }
    const dependency: vk.VkDependencyInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
        .memoryBarrierCount = @intCast(memory.len),
        .pMemoryBarriers = &native_memory,
        .bufferMemoryBarrierCount = @intCast(buffers.len),
        .pBufferMemoryBarriers = &native_buffers,
        .imageMemoryBarrierCount = @intCast(textures.len),
        .pImageMemoryBarriers = &native_textures,
    };
    ctx.device.dispatch.vkCmdPipelineBarrier2(handle, &dependency);
}

pub fn beginLabel(id: CommandBuffer, name: [*:0]const u8) !void {
    const ctx = try context.get();
    const label = ctx.device.dispatch.vkCmdBeginDebugUtilsLabelEXT orelse return;
    if (ctx.device.dispatch.vkCmdEndDebugUtilsLabelEXT == null) return;
    const handle = try context.recordingHandle(ctx, id);
    const info: vk.VkDebugUtilsLabelEXT = .{
        .sType = vk.VK_STRUCTURE_TYPE_DEBUG_UTILS_LABEL_EXT,
        .pLabelName = name,
    };
    label(handle, &info);
}

pub fn endLabel(id: CommandBuffer) !void {
    const ctx = try context.get();
    const end = ctx.device.dispatch.vkCmdEndDebugUtilsLabelEXT orelse return;
    if (ctx.device.dispatch.vkCmdBeginDebugUtilsLabelEXT == null) return;
    end(try context.recordingHandle(ctx, id));
}

pub const Extent2D = extern struct { width: u32, height: u32 };

pub const ColorTarget = extern struct {
    view: objects.TextureView,
    layout: Layout,
    clear: [4]f32 = @splat(0),
    load: bool = false,
};

pub fn beginRendering(id: CommandBuffer, extent: Extent2D, target: ColorTarget) !void {
    return beginRenderingWithDepth(id, extent, target, null);
}

pub const DepthTarget = extern struct {
    view: objects.TextureView,
    load: bool = false,
    store: bool = false,
};

pub fn beginRenderingWithDepth(id: CommandBuffer, extent: Extent2D, color: ?ColorTarget, depth: ?DepthTarget) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    if (extent.width == 0 or extent.height == 0) return error.InvalidRenderExtent;
    var attachment: vk.VkRenderingAttachmentInfo = undefined;
    if (color) |target| {
        const view = ctx.objects.view.get(target.view) orelse return error.InvalidTextureView;
        const texture = ctx.objects.texture.get(view.owner).?;
        if (!texture.usage.color_attachment) return error.InvalidTextureUsage;
        if (view.mip_count != 1 or (view.kind != .view_2d and view.kind != .array_2d))
            return error.IncompatibleColorTarget;
        if (target.layout != .color_attachment and target.layout != .general)
            return error.IncompatibleImageLayout;
        if (extent.width > view.width or extent.height > view.height)
            return error.InvalidRenderExtent;
        attachment = .{
            .sType = vk.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = view.handle,
            .imageLayout = @backingInt(target.layout),
            .loadOp = if (target.load) vk.VK_ATTACHMENT_LOAD_OP_LOAD else vk.VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = vk.VK_ATTACHMENT_STORE_OP_STORE,
            .clearValue = .{ .color = .{ .float32 = target.clear } },
        };
    }
    var depth_attachment: vk.VkRenderingAttachmentInfo = undefined;
    if (depth) |target| {
        const depth_view = ctx.objects.view.get(target.view) orelse return error.InvalidTextureView;
        const depth_texture = ctx.objects.texture.get(depth_view.owner).?;
        if (depth_texture.format != .d32_float or !depth_texture.usage.depth_stencil_attachment or
            depth_view.kind != .view_2d or depth_view.mip_count != 1 or
            extent.width > depth_view.width or extent.height > depth_view.height) return error.IncompatibleDepthTarget;
        depth_attachment = .{
            .sType = vk.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = depth_view.handle,
            .imageLayout = if (target.load) vk.VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL else vk.VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
            .loadOp = if (target.load) vk.VK_ATTACHMENT_LOAD_OP_LOAD else vk.VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = if (target.load) vk.VK_ATTACHMENT_STORE_OP_NONE else if (target.store) vk.VK_ATTACHMENT_STORE_OP_STORE else vk.VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .clearValue = .{ .depthStencil = .{ .depth = 0 } },
        };
    }
    const info: vk.VkRenderingInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_RENDERING_INFO,
        .renderArea = .{ .extent = .{ .width = extent.width, .height = extent.height } },
        .layerCount = 1,
        .colorAttachmentCount = @intFromBool(color != null),
        .pColorAttachments = if (color != null) &attachment else null,
        .pDepthAttachment = if (depth != null) &depth_attachment else null,
    };
    ctx.device.dispatch.vkCmdBeginRendering(handle, &info);
}

pub fn endRendering(id: CommandBuffer) !void {
    const ctx = try context.get();
    ctx.device.dispatch.vkCmdEndRendering(try context.recordingHandle(ctx, id));
}

/// Record a small inline buffer upload on the transfer copy stage.
pub fn updateBuffer(id: CommandBuffer, destination: objects.Buffer, offset: u64, data: []const u8) !void {
    const ctx = try context.get();
    const command = try context.recordingHandle(ctx, id);
    const buffer = ctx.objects.buffer.get(destination) orelse return error.InvalidBuffer;
    if (!buffer.usage.transfer_dst) return error.InvalidBufferUsage;
    if (data.len == 0 or data.len > 65536 or (data.len | offset) % 4 != 0)
        return error.InvalidBufferUpdate;
    if (offset > buffer.size or data.len > buffer.size - offset) return error.BufferRangeOutOfBounds;
    ctx.device.dispatch.vkCmdUpdateBuffer(command, buffer.handle, offset, data.len, data.ptr);
}

/// Copy the first color mip and layer into a tightly packed buffer.
pub fn copyTextureToBuffer(
    id: CommandBuffer,
    source: objects.Texture,
    layout: Layout,
    destination: objects.Buffer,
    extent: Extent2D,
) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    const texture = ctx.objects.texture.get(source) orelse return error.InvalidTexture;
    const buffer = ctx.objects.buffer.get(destination) orelse return error.InvalidBuffer;
    if (!texture.usage.transfer_src) return error.InvalidTextureUsage;
    if (!buffer.usage.transfer_dst) return error.InvalidBufferUsage;
    if (texture.format == .d32_float) return error.IncompatibleCopyFormat;
    if (layout != .transfer_src and layout != .general) return error.IncompatibleImageLayout;
    if (extent.width == 0 or extent.height == 0 or extent.width > texture.width or extent.height > texture.height)
        return error.InvalidCopyExtent;
    if (@as(u64, extent.width) * extent.height > buffer.size / 4) return error.BufferRangeOutOfBounds;
    const region: vk.VkBufferImageCopy = .{
        .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
        .imageExtent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
    };
    ctx.device.dispatch.vkCmdCopyImageToBuffer(handle, texture.handle, @backingInt(layout), buffer.handle, 1, &region);
}
