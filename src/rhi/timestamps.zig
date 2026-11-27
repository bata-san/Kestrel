const vk = @import("vulkan_c");
const context = @import("context.zig");
const check = @import("vk/loader.zig").check;

pub const Pool = struct {
    handle: enum(u64) { _ },
    period_ns: f32,
    valid_bits: u32,

    pub fn init(count: u32) !Pool {
        const ctx = try context.get();
        const bits = ctx.device.families.graphics.timestamp_bits;
        if (bits == 0) return error.GraphicsTimestampsUnavailable;
        const info: vk.VkQueryPoolCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
            .queryType = vk.VK_QUERY_TYPE_TIMESTAMP,
            .queryCount = count,
        };
        var pool: vk.VkQueryPool = null;
        try check(ctx.device.dispatch.vkCreateQueryPool(ctx.device.handle, &info, null, &pool), "vkCreateQueryPool");
        return .{ .handle = @enumFromInt(@intFromPtr(pool)), .period_ns = ctx.device.limits.timestampPeriod, .valid_bits = bits };
    }

    pub fn deinit(self: Pool) void {
        const ctx = context.get() catch unreachable;
        ctx.device.dispatch.vkDestroyQueryPool(ctx.device.handle, self.native(), null);
    }

    fn native(self: Pool) vk.VkQueryPool {
        return @ptrFromInt(@intFromEnum(self.handle));
    }

    pub fn reset(self: Pool, id: context.CommandBuffer, first: u32, count: u32) !void {
        const ctx = try context.get();
        ctx.device.dispatch.vkCmdResetQueryPool(try context.recordingHandle(ctx, id), self.native(), first, count);
    }

    pub fn stamp(self: Pool, id: context.CommandBuffer, index: u32) !void {
        const ctx = try context.get();
        ctx.device.dispatch.vkCmdWriteTimestamp2(try context.recordingHandle(ctx, id), vk.VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, self.native(), index);
    }

    /// Read queries after the frame timeline that submitted them has completed.
    pub fn read(self: Pool, first: u32, results: []u64) !void {
        const ctx = try context.get();
        try check(ctx.device.dispatch.vkGetQueryPoolResults(ctx.device.handle, self.native(), first, @intCast(results.len), results.len * @sizeOf(u64), results.ptr, @sizeOf(u64), vk.VK_QUERY_RESULT_64_BIT), "vkGetQueryPoolResults");
    }

    pub fn elapsedNs(self: Pool, start: u64, end: u64) u64 {
        const mask = if (self.valid_bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @as(u6, @intCast(self.valid_bits))) - 1;
        return @intFromFloat(@as(f64, @floatFromInt((end -% start) & mask)) * self.period_ns);
    }
};

pub fn frameSlot() !u32 {
    const ctx = try context.get();
    if (!ctx.frame_open) return error.NoOpenFrame;
    return ctx.frame_index;
}
