const std = @import("std");
const vk = @import("vulkan_c");
const context = @import("context.zig");
const objects = @import("objects.zig");
const commands = @import("commands.zig");

pub const capacity = 64 * 1024 * 1024;
const max_resources = 32;
const max_intervals = 64;
const copy_write: commands.Scope = .{ .stages = commands.Stage.copy, .access = commands.Access.transfer_write };
const graphics_use: commands.Scope = .{ .stages = commands.Stage.all_commands, .access = vk.VK_ACCESS_2_MEMORY_READ_BIT | vk.VK_ACCESS_2_MEMORY_WRITE_BIT };

const Interval = struct { end: u64, value: u64 };

pub const State = struct {
    staging: objects.Buffer = .none,
    ring_size: u64 = capacity,
    open: bool = false,
    head: u64 = 0,
    tail: u64 = 0,
    first: usize = 0,
    count: usize = 0,
    intervals: [max_intervals]Interval = undefined,

    fn reclaim(self: *State, ctx: *context.Context, queue: context.Queue) !void {
        if (self.count == 0) return;
        var completed: u64 = 0;
        const timeline = ctx.queues[@backingInt(queue)].timeline;
        try @import("vk/loader.zig").check(
            ctx.device.dispatch.vkGetSemaphoreCounterValue(ctx.device.handle, timeline, &completed),
            "vkGetSemaphoreCounterValue",
        );
        while (self.count != 0 and self.intervals[self.first].value <= completed) {
            self.tail = self.intervals[self.first].end;
            self.first = (self.first + 1) % max_intervals;
            self.count -= 1;
        }
    }

    fn waitOldest(self: *State, ctx: *context.Context, queue: context.Queue) !void {
        if (self.count == 0) return error.UploadBatchExceedsRingCapacity;
        try context.waitValue(queue, self.intervals[self.first].value);
        try self.reclaim(ctx, queue);
    }
};

/// Create the persistent staging buffer at load time, before opening a frame.
pub fn prepare() !void {
    return prepareSized(0);
}

pub fn prepareSized(minimum: u64) !void {
    const ctx = try context.get();
    if (ctx.frame_open) return error.UploadPreparationDuringFrame;
    if (ctx.upload.staging.bits != objects.Buffer.none.bits) {
        if (minimum > ctx.upload.ring_size) return error.UploadRingAlreadyPrepared;
        return;
    }
    ctx.upload.ring_size = try std.math.ceilPowerOfTwo(u64, @max(capacity, minimum));
    ctx.upload.staging = try objects.createBuffer(.{
        .size = ctx.upload.ring_size,
        .usage = .{ .transfer_src = true },
        .memory = .staging,
        .name = "Upload ring staging",
    });
}

pub const Batch = struct {
    graphics: context.CommandBuffer,
    copy: context.CommandBuffer,
    queue: context.Queue,
    begin: u64,
    head: u64,
    buffers: [max_resources]commands.BufferBarrier = undefined,
    images: [max_resources]commands.TextureBarrier = undefined,
    buffer_count: usize = 0,
    image_count: usize = 0,

    /// Start one batch inside an open RHI frame. Targets must be new, unused resources.
    /// Finish or cancel before ending the frame.
    pub fn start() !Batch {
        const ctx = try context.get();
        const state = &ctx.upload;
        if (state.open) return error.UploadBatchAlreadyOpen;
        if (state.staging.bits == objects.Buffer.none.bits) return error.UploadNotPrepared;
        const queue: context.Queue = if (ctx.device.transfer != null) .transfer else .graphics;
        try state.reclaim(ctx, queue);
        if (state.count == 0) {
            state.head = 0;
            state.tail = 0;
        }
        const graphics = try context.beginCommands(.graphics, 0);
        const copy = if (queue == .graphics) graphics else try context.beginCommands(queue, 0);
        state.open = true;
        return .{ .queue = queue, .graphics = graphics, .copy = copy, .begin = state.head, .head = state.head };
    }

    pub fn cancel(_: *Batch) void {
        const ctx = context.get() catch unreachable;
        ctx.upload.open = false;
    }

    fn reserve(self: *Batch, ctx: *context.Context, size: u64) !u64 {
        const state = &ctx.upload;
        const ring_size = state.ring_size;
        if (size > ring_size) return error.UploadExceedsRingCapacity;
        const alignment = @max(16, ctx.device.limits.nonCoherentAtomSize);
        var start_offset = std.mem.alignForward(u64, self.head, alignment);
        if (start_offset % ring_size + size > ring_size) start_offset = std.mem.alignForward(u64, start_offset, ring_size);
        const end = start_offset + size;
        if (self.head == self.begin and state.count == 0) {
            self.begin = start_offset;
            state.tail = start_offset;
        }
        while (end - state.tail > ring_size or state.count == max_intervals) {
            try state.waitOldest(ctx, self.queue);
            if (self.head == self.begin and state.count == 0) {
                self.begin = start_offset;
                state.tail = start_offset;
            }
        }
        self.head = end;
        return start_offset % ring_size;
    }

    fn ownership(self: Batch, ctx: *const context.Context) commands.Ownership {
        return if (self.queue == .transfer) .{
            .source = ctx.device.families.transfer_only.index,
            .destination = ctx.device.families.graphics.index,
        } else .{};
    }

    /// Upload a buffer in full. Upload placement can write directly to mapped device-local memory.
    pub fn buffer(self: *Batch, id: objects.Buffer, data: []const u8) !void {
        const ctx = try context.get();
        const target = ctx.objects.buffer.get(id) orelse return error.InvalidBuffer;
        if (data.len != target.size) return error.InvalidUploadSize;
        try self.bufferRange(id, 0, data);
    }

    /// Upload an unused range. Split buffers larger than the staging ring across batches.
    /// Do not submit consumers of the target until its initial upload is complete.
    pub fn bufferRange(self: *Batch, id: objects.Buffer, destination: u64, data: []const u8) !void {
        const ctx = try context.get();
        if (!ctx.upload.open) return error.UploadBatchClosed;
        if (self.buffer_count == self.buffers.len) return error.UploadBatchFull;
        const target = ctx.objects.buffer.get(id) orelse return error.InvalidBuffer;
        if (data.len == 0 or destination >= target.size or data.len > target.size - destination)
            return error.InvalidUploadSize;
        for (self.buffers[0..self.buffer_count]) |previous| {
            if (previous.buffer.bits == id.bits and destination < previous.offset + previous.size and
                previous.offset < destination + data.len) return error.OverlappingUploadTarget;
        }
        var barrier: commands.BufferBarrier = .{
            .buffer = id,
            .src = .{},
            .dst = graphics_use,
            .offset = destination,
            .size = data.len,
        };
        if (target.placement == .upload and ctx.memory.mapped(target.memory) != null) {
            const mapped = ctx.memory.mapped(target.memory).?;
            @memcpy(mapped[destination..][0..data.len], data);
            try ctx.memory.cache(&ctx.device, target.memory, destination, data.len, true);
            barrier.src = .{ .stages = commands.Stage.host, .access = vk.VK_ACCESS_2_HOST_WRITE_BIT };
        } else {
            if (!target.usage.transfer_dst) return error.InvalidBufferUsage;
            const source = ctx.objects.buffer.get(ctx.upload.staging).?;
            const offset = try self.reserve(ctx, data.len);
            const mapped = ctx.memory.mapped(source.memory).?;
            @memcpy(mapped[offset..][0..data.len], data);
            try ctx.memory.cache(&ctx.device, source.memory, offset, data.len, true);
            const region: vk.VkBufferCopy = .{ .srcOffset = offset, .dstOffset = destination, .size = data.len };
            const handle = try context.recordingHandle(ctx, self.copy);
            ctx.device.dispatch.vkCmdCopyBuffer(handle, source.handle, target.handle, 1, &region);
            barrier.src = copy_write;
            barrier.ownership = self.ownership(ctx);
        }
        self.buffers[self.buffer_count] = barrier;
        self.buffer_count += 1;
    }

    /// Upload tightly packed color texels or BC blocks, mip-major, with all layers per mip.
    pub fn texture(self: *Batch, id: objects.Texture, data: []const u8, final: commands.Layout) !void {
        const ctx = try context.get();
        const target = ctx.objects.texture.get(id) orelse return error.InvalidTexture;
        try self.textureMips(id, 0, target.mip_count, data, final);
    }

    /// Upload a contiguous range of unused mips, including every array layer in each mip.
    pub fn textureMips(self: *Batch, id: objects.Texture, first: u32, count: u32, data: []const u8, final: commands.Layout) !void {
        const ctx = try context.get();
        if (!ctx.upload.open) return error.UploadBatchClosed;
        if (self.image_count == self.images.len) return error.UploadBatchFull;
        const target = ctx.objects.texture.get(id) orelse return error.InvalidTexture;
        if (count == 0 or first >= target.mip_count or count > target.mip_count - first)
            return error.InvalidSubresources;
        for (self.images[0..self.image_count]) |previous| {
            if (previous.texture.bits == id.bits and first < previous.range.first_mip + previous.range.mip_count and
                previous.range.first_mip < first + count) return error.OverlappingUploadTarget;
        }
        if (!target.usage.transfer_dst or target.format == .d32_float) return error.IncompatibleUploadTexture;
        if ((final != .shader_read and final != .general) or (final == .shader_read and !target.usage.sampled))
            return error.IncompatibleImageLayout;
        var regions: [32]vk.VkBufferImageCopy = undefined;
        const size = try packMipCopies(target.format, target.width, target.height, target.depth, target.layers, first, regions[0..count]);
        if (size != data.len) return error.InvalidUploadSize;
        const offset = try self.reserve(ctx, size);
        const source = ctx.objects.buffer.get(ctx.upload.staging).?;
        const mapped = ctx.memory.mapped(source.memory).?;
        @memcpy(mapped[offset..][0..data.len], data);
        try ctx.memory.cache(&ctx.device, source.memory, offset, size, true);
        for (regions[0..count]) |*region| region.bufferOffset += offset;
        const range: objects.Subresources = .{ .first_mip = first, .mip_count = count, .layer_count = target.layers };
        try commands.pipelineBarrier(self.copy, &.{}, &.{}, &.{.{
            .texture = id,
            .src = .{},
            .dst = copy_write,
            .old_layout = .undefined,
            .new_layout = .transfer_dst,
            .range = range,
        }});
        const handle = try context.recordingHandle(ctx, self.copy);
        ctx.device.dispatch.vkCmdCopyBufferToImage(handle, source.handle, target.handle, vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, count, &regions);
        self.images[self.image_count] = .{
            .texture = id,
            .src = copy_write,
            .dst = graphics_use,
            .old_layout = .transfer_dst,
            .new_layout = final,
            .ownership = self.ownership(ctx),
            .range = range,
        };
        self.image_count += 1;
    }

    /// Submit copies and graphics-side visibility/ownership barriers. The return value is a graphics timeline value.
    pub fn finish(self: *Batch) !u64 {
        const ctx = try context.get();
        if (!ctx.upload.open) return error.UploadBatchClosed;
        defer self.cancel();
        const buffers = self.buffers[0..self.buffer_count];
        const images = self.images[0..self.image_count];
        var waits: []const context.SubmitWait = &.{};
        var transfer_wait: [1]context.SubmitWait = undefined;
        const staging_used = self.head != self.begin;
        if (self.queue == .transfer and staging_used) {
            for (buffers) |*barrier| {
                if (barrier.src.stages != commands.Stage.copy) continue;
                var release = barrier.*;
                release.dst = .{};
                try commands.pipelineBarrier(self.copy, &.{}, &.{release}, &.{});
                barrier.src = .{};
            }
            for (images) |*barrier| {
                var release = barrier.*;
                release.dst = .{};
                try commands.pipelineBarrier(self.copy, &.{}, &.{}, &.{release});
                barrier.src = .{};
            }
        }
        try commands.pipelineBarrier(self.graphics, &.{}, buffers, images);
        try context.endCommands(self.graphics);
        if (self.queue == .transfer and staging_used) {
            try context.endCommands(self.copy);
            const value = try context.submit(.transfer, &.{self.copy}, &.{});
            self.commit(&ctx.upload, value);
            transfer_wait[0] = .{ .queue = .transfer, .value = value };
            waits = &transfer_wait;
        }
        const value = try context.submit(.graphics, &.{self.graphics}, waits);
        if (self.queue == .graphics and staging_used) self.commit(&ctx.upload, value);
        return value;
    }

    fn commit(self: Batch, state: *State, value: u64) void {
        const index = (state.first + state.count) % max_intervals;
        state.intervals[index] = .{ .end = self.head, .value = value };
        state.head = self.head;
        state.count += 1;
    }
};

fn packMipCopies(format: objects.Format, width0: u32, height0: u32, depth0: u32, layers: u32, first: u32, regions: []vk.VkBufferImageCopy) !u64 {
    var size: u64 = 0;
    for (regions, 0..) |*region, i| {
        const mip: u5 = @intCast(first + i);
        const width = @max(1, width0 >> mip);
        const height = @max(1, height0 >> mip);
        const depth = @max(1, depth0 >> mip);
        region.* = .{
            .bufferOffset = size,
            .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .mipLevel = mip, .layerCount = layers },
            .imageExtent = .{ .width = width, .height = height, .depth = depth },
        };
        size = try std.math.add(u64, size, try mipByteSize(format, width, height, depth, layers));
    }
    return size;
}

pub fn mipByteSize(format: objects.Format, width: u32, height: u32, depth: u32, layers: u32) !u64 {
    const w: u64 = width;
    const h: u64 = height;
    const plane = switch (format) {
        .bc5_unorm, .bc7_unorm, .bc7_srgb => try std.math.mul(u64, ((w + 3) / 4) * ((h + 3) / 4), 16),
        .rgba32_float => try std.math.mul(u64, w * h, 16),
        .rgba16_float => try std.math.mul(u64, w * h, 8),
        .r32_float, .rgba8_unorm, .rgba8_srgb, .bgra8_unorm, .bgra8_srgb => try std.math.mul(u64, w * h, 4),
        .d32_float => return error.IncompatibleUploadTexture,
    };
    return std.math.mul(u64, try std.math.mul(u64, plane, depth), layers);
}

test "BC mip packing uses whole blocks and preserves texel extents" {
    for ([_]objects.Format{ .bc7_srgb, .bc7_unorm, .bc5_unorm }) |format| {
        try std.testing.expectEqual(96, try mipByteSize(format, 9, 5, 1, 1));
        try std.testing.expectEqual(16, try mipByteSize(format, 4, 2, 1, 1));
        try std.testing.expectEqual(16, try mipByteSize(format, 2, 1, 1, 1));
        try std.testing.expectEqual(32, try mipByteSize(format, 1, 1, 1, 2));
    }
    try std.testing.expectEqual(180, try mipByteSize(.rgba8_srgb, 9, 5, 1, 1));
}

test "compressed image copies keep odd texel extents and aligned offsets" {
    for ([_]objects.Format{ .bc7_srgb, .bc7_unorm, .bc5_unorm }) |format| {
        var copies: [4]vk.VkBufferImageCopy = undefined;
        try std.testing.expectEqual(144, try packMipCopies(format, 9, 5, 1, 1, 0, &copies));
        try std.testing.expectEqual([4]u64{ 0, 96, 112, 128 }, .{
            copies[0].bufferOffset, copies[1].bufferOffset, copies[2].bufferOffset, copies[3].bufferOffset,
        });
        try std.testing.expectEqual(9, copies[0].imageExtent.width);
        try std.testing.expectEqual(5, copies[0].imageExtent.height);
        try std.testing.expectEqual(2, copies[1].imageExtent.height);
        try std.testing.expectEqual(1, copies[3].imageExtent.width);
        try std.testing.expectEqual(1, copies[3].imageExtent.height);
        try std.testing.expectEqual(0, copies[0].bufferRowLength);
        try std.testing.expectEqual(0, copies[0].bufferImageHeight);
        try std.testing.expectEqual(64, try packMipCopies(format, 9, 5, 1, 2, 2, copies[0..2]));
        try std.testing.expectEqual(2, copies[0].imageSubresource.mipLevel);
        try std.testing.expectEqual(2, copies[0].imageSubresource.layerCount);
        try std.testing.expectEqual(32, copies[1].bufferOffset);
    }
}
