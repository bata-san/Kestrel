const std = @import("std");
const core = @import("core");
const vk = @import("vulkan_c");
const check = @import("vk/loader.zig").check;
const context = @import("context.zig");
const objects = @import("objects.zig");
const upload = @import("upload.zig");
const commands = @import("commands.zig");

pub const GeometryInput = struct {
    vertex_buffer: objects.Buffer,
    vertex_offset: u64,
    vertex_stride: u32,
    max_vertex: u32,
    index_buffer: objects.Buffer,
    index_offset: u64,
    triangle_count: u32,
    opaque_geometry: bool,
};

pub const InstanceInput = struct {
    blas_index: u32,
    transform: [3][4]f32,
    custom_index: u32,
    mask: u8,
    disable_cull: bool,
    force_opaque: bool,
};

/// Exact 64-byte Vulkan VkAccelerationStructureInstanceKHR layout (avoids C bitfield portability issues).
const AsInstance = extern struct {
    transform: [3][4]f32,
    custom_index_and_mask: u32,
    sbt_offset_and_flags: u32,
    blas_address: u64,
};

comptime {
    std.debug.assert(@sizeOf(AsInstance) == 64);
}

pub const SceneAccelerationStructure = struct {
    blas_handles: []vk.VkAccelerationStructureKHR = &.{},
    blas_buffer: objects.Buffer = .none,
    tlas_handle: vk.VkAccelerationStructureKHR = null,
    tlas_buffer: objects.Buffer = .none,

    pub fn valid(self: SceneAccelerationStructure) bool {
        return self.tlas_handle != null;
    }

    pub fn retire(self: *SceneAccelerationStructure) void {
        if (self.tlas_handle == null and self.blas_handles.len == 0 and self.blas_buffer.bits == 0 and self.tlas_buffer.bits == 0)
            return;
        const ctx = context.get() catch return;
        context.waitIdle() catch {};
        const d = &ctx.device.dispatch;
        if (d.vkDestroyAccelerationStructureKHR) |destroy_as| {
            if (self.tlas_handle != null) destroy_as(ctx.device.handle, self.tlas_handle, null);
            for (self.blas_handles) |h| {
                if (h != null) destroy_as(ctx.device.handle, h, null);
            }
        }
        self.tlas_handle = null;
        self.blas_handles = &.{};
        if (self.tlas_buffer.bits != 0) objects.destroyBuffer(self.tlas_buffer) catch {};
        if (self.blas_buffer.bits != 0) objects.destroyBuffer(self.blas_buffer) catch {};
        self.tlas_buffer = .none;
        self.blas_buffer = .none;
    }
};

pub fn supported() bool {
    const ctx = context.get() catch return false;
    return ctx.device.rt_enabled;
}

/// Build deduplicated BLAS array (packed into one device buffer) and scene TLAS, then bind TLAS to bindless binding 4.
/// Runs once at scene load outside per-frame recording; temporary scratch and instance buffers are released before return.
pub fn build(
    persistent: *core.memory.Arena,
    scratch_arena: *core.memory.Arena,
    geometries: []const GeometryInput,
    instances: []const InstanceInput,
) !SceneAccelerationStructure {
    const ctx = try context.get();
    if (!ctx.device.rt_enabled or geometries.len == 0 or instances.len == 0) return .{};

    const d = &ctx.device.dispatch;
    const device = ctx.device.handle;
    const get_sizes = d.vkGetAccelerationStructureBuildSizesKHR.?;
    const create_as = d.vkCreateAccelerationStructureKHR.?;
    const get_as_addr = d.vkGetAccelerationStructureDeviceAddressKHR.?;
    const cmd_build = d.vkCmdBuildAccelerationStructuresKHR.?;

    const mark = scratch_arena.mark();
    defer scratch_arena.resetTo(mark);

    const scratch_align: u64 = @max(ctx.device.caps.min_as_scratch_alignment, 256);
    const blas_offsets = try scratch_arena.allocSlice(u64, geometries.len);
    const blas_sizes = try scratch_arena.allocSlice(u64, geometries.len);
    const blas_scratch_sizes = try scratch_arena.allocSlice(u64, geometries.len);
    const blas_geoms = try scratch_arena.allocSlice(vk.VkAccelerationStructureGeometryKHR, geometries.len);
    const blas_ranges = try scratch_arena.allocSlice(vk.VkAccelerationStructureBuildRangeInfoKHR, geometries.len);

    var total_blas_bytes: u64 = 0;
    var max_single_scratch: u64 = 0;

    for (geometries, 0..) |geom, i| {
        const v_addr = try objects.bufferDeviceAddress(geom.vertex_buffer) + geom.vertex_offset;
        const i_addr = try objects.bufferDeviceAddress(geom.index_buffer) + geom.index_offset;
        blas_geoms[i] = .{
            .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR,
            .geometryType = vk.VK_GEOMETRY_TYPE_TRIANGLES_KHR,
            .flags = if (geom.opaque_geometry) vk.VK_GEOMETRY_OPAQUE_BIT_KHR else 0,
            .geometry = .{ .triangles = .{
                .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_TRIANGLES_DATA_KHR,
                .vertexFormat = vk.VK_FORMAT_R32G32B32_SFLOAT,
                .vertexData = .{ .deviceAddress = v_addr },
                .vertexStride = geom.vertex_stride,
                .maxVertex = geom.max_vertex,
                .indexType = vk.VK_INDEX_TYPE_UINT32,
                .indexData = .{ .deviceAddress = i_addr },
            } },
        };
        blas_ranges[i] = .{
            .primitiveCount = geom.triangle_count,
            .primitiveOffset = 0,
            .firstVertex = 0,
            .transformOffset = 0,
        };
        const build_info: vk.VkAccelerationStructureBuildGeometryInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR,
            .type = vk.VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR,
            .flags = vk.VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR,
            .mode = vk.VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR,
            .geometryCount = 1,
            .pGeometries = &blas_geoms[i],
        };
        var size_info: vk.VkAccelerationStructureBuildSizesInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR,
        };
        const prim_count: u32 = geom.triangle_count;
        get_sizes(device, vk.VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, &build_info, &prim_count, &size_info);

        total_blas_bytes = std.mem.alignForward(u64, total_blas_bytes, 256);
        blas_offsets[i] = total_blas_bytes;
        blas_sizes[i] = size_info.accelerationStructureSize;
        blas_scratch_sizes[i] = std.mem.alignForward(u64, size_info.buildScratchSize, scratch_align);
        total_blas_bytes += size_info.accelerationStructureSize;
        max_single_scratch = @max(max_single_scratch, blas_scratch_sizes[i]);
    }

    var result: SceneAccelerationStructure = .{};
    errdefer result.retire();

    result.blas_buffer = try objects.createBuffer(.{
        .size = @max(total_blas_bytes, 256),
        .usage = .{},
        .device_address = true,
        .acceleration_structure_storage = true,
        .name = "Scene BLAS storage",
    });
    const blas_vk_buf = ctx.objects.buffer.get(result.blas_buffer).?.handle;
    result.blas_handles = try persistent.allocSlice(vk.VkAccelerationStructureKHR, geometries.len);
    @memset(result.blas_handles, null);

    const blas_addresses = try scratch_arena.allocSlice(u64, geometries.len);
    for (0..geometries.len) |i| {
        const create_info: vk.VkAccelerationStructureCreateInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_CREATE_INFO_KHR,
            .buffer = blas_vk_buf,
            .offset = blas_offsets[i],
            .size = blas_sizes[i],
            .type = vk.VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR,
        };
        try check(create_as(device, &create_info, null, &result.blas_handles[i]), "vkCreateAccelerationStructureKHR(BLAS)");
        const addr_info: vk.VkAccelerationStructureDeviceAddressInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_DEVICE_ADDRESS_INFO_KHR,
            .accelerationStructure = result.blas_handles[i],
        };
        blas_addresses[i] = get_as_addr(device, &addr_info);
    }

    // Populate device-local instance buffer for TLAS build.
    const host_instances = try scratch_arena.allocSlice(AsInstance, instances.len);
    for (instances, host_instances) |inst, *dst| {
        var flags: u32 = 0;
        if (inst.disable_cull) flags |= vk.VK_GEOMETRY_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT_KHR;
        if (inst.force_opaque) flags |= vk.VK_GEOMETRY_INSTANCE_FORCE_OPAQUE_BIT_KHR;
        dst.* = .{
            .transform = inst.transform,
            .custom_index_and_mask = (inst.custom_index & 0x00ffffff) | (@as(u32, inst.mask) << 24),
            .sbt_offset_and_flags = flags << 24,
            .blas_address = blas_addresses[inst.blas_index],
        };
    }

    const inst_bytes: u64 = @intCast(instances.len * @sizeOf(AsInstance));
    const inst_buf = try objects.createBuffer(.{
        .size = @max(inst_bytes, 64),
        .usage = .{ .transfer_dst = true },
        .device_address = true,
        .acceleration_structure_build_input = true,
        .name = "TLAS build instances",
    });
    defer objects.destroyBuffer(inst_buf) catch {};

    try upload.prepareSized(@max(upload.capacity, inst_bytes));
    try uploadBufferSlice(inst_buf, std.mem.sliceAsBytes(host_instances));

    const tlas_geom: vk.VkAccelerationStructureGeometryKHR = .{
        .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR,
        .geometryType = vk.VK_GEOMETRY_TYPE_INSTANCES_KHR,
        .flags = 0,
        .geometry = .{ .instances = .{
            .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_INSTANCES_DATA_KHR,
            .arrayOfPointers = vk.VK_FALSE,
            .data = .{ .deviceAddress = try objects.bufferDeviceAddress(inst_buf) },
        } },
    };
    const tlas_size_query: vk.VkAccelerationStructureBuildGeometryInfoKHR = .{
        .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR,
        .type = vk.VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR,
        .flags = vk.VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR,
        .mode = vk.VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR,
        .geometryCount = 1,
        .pGeometries = &tlas_geom,
    };
    var tlas_sizes: vk.VkAccelerationStructureBuildSizesInfoKHR = .{
        .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR,
    };
    const inst_count: u32 = @intCast(instances.len);
    get_sizes(device, vk.VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, &tlas_size_query, &inst_count, &tlas_sizes);

    result.tlas_buffer = try objects.createBuffer(.{
        .size = @max(tlas_sizes.accelerationStructureSize, 256),
        .usage = .{},
        .device_address = true,
        .acceleration_structure_storage = true,
        .name = "Scene TLAS storage",
    });
    const tlas_vk_buf = ctx.objects.buffer.get(result.tlas_buffer).?.handle;
    const tlas_create: vk.VkAccelerationStructureCreateInfoKHR = .{
        .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_CREATE_INFO_KHR,
        .buffer = tlas_vk_buf,
        .offset = 0,
        .size = tlas_sizes.accelerationStructureSize,
        .type = vk.VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR,
    };
    try check(create_as(device, &tlas_create, null, &result.tlas_handle), "vkCreateAccelerationStructureKHR(TLAS)");

    // Reusable scratch buffer: cap at max(16 MiB, largest single BLAS, TLAS scratch) and batch BLAS builds cleanly.
    const tlas_scratch = std.mem.alignForward(u64, tlas_sizes.buildScratchSize, scratch_align);
    const scratch_budget = @max(@as(u64, 16 * 1024 * 1024), @max(max_single_scratch, tlas_scratch));
    const scratch_buf = try objects.createBuffer(.{
        .size = scratch_budget + scratch_align,
        .usage = .{ .storage = true },
        .device_address = true,
        .name = "AS build scratch",
    });
    defer objects.destroyBuffer(scratch_buf) catch {};
    const scratch_base = std.mem.alignForward(u64, try objects.bufferDeviceAddress(scratch_buf), scratch_align);

    // Record batched BLAS builds + barrier + TLAS build on graphics queue.
    try context.beginFrame();
    const cmd_id = try context.beginCommands(.graphics, 0);
    const cmd_vk = try context.recordingHandle(ctx, cmd_id);

    const max_batch = 64;
    var batch_infos: [max_batch]vk.VkAccelerationStructureBuildGeometryInfoKHR = undefined;
    var batch_range_ptrs: [max_batch][*c]const vk.VkAccelerationStructureBuildRangeInfoKHR = undefined;

    var cursor: usize = 0;
    while (cursor < geometries.len) {
        var batch_count: usize = 0;
        var scratch_used: u64 = 0;
        while (cursor < geometries.len and batch_count < max_batch) {
            const need = blas_scratch_sizes[cursor];
            if (batch_count > 0 and scratch_used + need > scratch_budget) break;
            batch_infos[batch_count] = .{
                .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR,
                .type = vk.VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR,
                .flags = vk.VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR,
                .mode = vk.VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR,
                .dstAccelerationStructure = result.blas_handles[cursor],
                .geometryCount = 1,
                .pGeometries = &blas_geoms[cursor],
                .scratchData = .{ .deviceAddress = scratch_base + scratch_used },
            };
            batch_range_ptrs[batch_count] = &blas_ranges[cursor];
            scratch_used += need;
            batch_count += 1;
            cursor += 1;
        }
        cmd_build(cmd_vk, @intCast(batch_count), &batch_infos, &batch_range_ptrs);

        const as_barrier: vk.VkMemoryBarrier2 = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
            .srcStageMask = vk.VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
            .srcAccessMask = vk.VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR,
            .dstStageMask = vk.VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
            .dstAccessMask = vk.VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR | vk.VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR,
        };
        const dep: vk.VkDependencyInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
            .memoryBarrierCount = 1,
            .pMemoryBarriers = &as_barrier,
        };
        d.vkCmdPipelineBarrier2(cmd_vk, &dep);
    }

    const tlas_build: vk.VkAccelerationStructureBuildGeometryInfoKHR = .{
        .sType = vk.VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR,
        .type = vk.VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR,
        .flags = vk.VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR,
        .mode = vk.VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR,
        .dstAccelerationStructure = result.tlas_handle,
        .geometryCount = 1,
        .pGeometries = &tlas_geom,
        .scratchData = .{ .deviceAddress = scratch_base },
    };
    const tlas_range: vk.VkAccelerationStructureBuildRangeInfoKHR = .{
        .primitiveCount = inst_count,
        .primitiveOffset = 0,
        .firstVertex = 0,
        .transformOffset = 0,
    };
    const tlas_range_ptr: [*c]const vk.VkAccelerationStructureBuildRangeInfoKHR = &tlas_range;
    cmd_build(cmd_vk, 1, &tlas_build, &tlas_range_ptr);

    const read_barrier: vk.VkMemoryBarrier2 = .{
        .sType = vk.VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
        .srcStageMask = vk.VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
        .srcAccessMask = vk.VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR,
        .dstStageMask = vk.VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | vk.VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
        .dstAccessMask = vk.VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR,
    };
    const read_dep: vk.VkDependencyInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
        .memoryBarrierCount = 1,
        .pMemoryBarriers = &read_barrier,
    };
    d.vkCmdPipelineBarrier2(cmd_vk, &read_dep);

    try context.endCommands(cmd_id);
    const done = try context.submit(.graphics, &.{cmd_id}, &.{});
    context.endFrame();
    try context.waitValue(.graphics, done);

    ctx.bindings.backend.writeAccelerationStructure(&ctx.device, result.tlas_handle);
    core.log.write(.info, .vulkan, .{
        .event = .acceleration_structure_built,
        .blas_count = geometries.len,
        .instances = instances.len,
        .blas_bytes = total_blas_bytes,
        .tlas_bytes = tlas_sizes.accelerationStructureSize,
    });
    return result;
}

fn uploadBufferSlice(dst: objects.Buffer, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(bytes.len, offset + upload.capacity);
        try context.beginFrame();
        defer context.endFrame();
        var batch = try upload.Batch.start();
        errdefer batch.cancel();
        try batch.bufferRange(dst, offset, bytes[offset..end]);
        _ = try batch.finish();
        offset = end;
    }
}
