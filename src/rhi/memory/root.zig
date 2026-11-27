const std = @import("std");
const vk = @import("vulkan_c");
const core = @import("core");
const Device = @import("../device.zig").Device;
const check = @import("../vk/loader.zig").check;
const tlsf = @import("tlsf.zig");

const block_size = 64 * 1024 * 1024;
const max_blocks = 128;
const nodes_per_block = 2048;

pub const Placement = enum(u32) { device, readback, staging, upload };
/// Marks a resource bound inside a heap owned by another object. Releasing it frees nothing.
pub const placed_block = std.math.maxInt(u32);
pub const Allocation = extern struct {
    handle: vk.VkDeviceMemory = null,
    offset: u64 = 0,
    block: u32 = 0,
    node: u32 = 0,
};

const Block = struct {
    handle: vk.VkDeviceMemory = null,
    mapped: ?[*]u8 = null,
    size: u64 = 0,
    type_index: u32 = 0,
    optimal: bool = false,
    addressable: bool = false,
    dedicated: bool = false,
    ranges: tlsf.Tlsf = undefined,
};

pub const Heap = struct {
    device_local: bool = false,
    block_count: u32 = 0,
    allocated_bytes: u64 = 0,
    occupied_bytes: u64 = 0,
    buffer_bytes: u64 = 0,
    image_bytes: u64 = 0,
    budget_bytes: ?u64 = null,
    driver_usage_bytes: ?u64 = null,
};

pub const Stats = struct {
    heap_count: u32,
    heaps: [vk.VK_MAX_MEMORY_HEAPS]Heap,

    pub fn jsonStringify(self: Stats, json: anytype) !void {
        try json.write(self.heaps[0..self.heap_count]);
    }
};

pub const Allocator = struct {
    blocks: []Block,
    nodes: []tlsf.Node,

    pub fn init(arena: *core.memory.Arena) !Allocator {
        const blocks = try arena.allocSlice(Block, max_blocks);
        @memset(blocks, .{});
        return .{ .blocks = blocks, .nodes = try arena.allocSlice(tlsf.Node, max_blocks * nodes_per_block) };
    }

    pub fn deinit(self: *Allocator, device: *const Device) void {
        for (self.blocks) |*block| {
            if (block.handle != null) destroyBlock(device, block);
        }
    }

    pub fn allocate(
        self: *Allocator,
        device: *const Device,
        req: vk.VkMemoryRequirements,
        dedicated_req: vk.VkMemoryDedicatedRequirements,
        placement: Placement,
        buffer: vk.VkBuffer,
        image: vk.VkImage,
        addressable: bool,
        name: [*:0]const u8,
    ) !Allocation {
        const index = try memoryType(device, req, placement);
        const flags = device.memory.memoryTypes[index].propertyFlags;
        const needs_map = placement == .readback or placement == .staging or
            (placement == .upload and flags & vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT != 0);
        const atom = if (needs_map and flags & vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT == 0) device.limits.nonCoherentAtomSize else 1;
        const size = std.mem.alignForward(u64, req.size, atom);
        const alignment = @max(atom, req.alignment);
        const dedicated = dedicated_req.requiresDedicatedAllocation != 0 or size > block_size / 2;
        const optimal = image != null;
        var free: ?usize = null;
        for (self.blocks, 0..) |*block, i| {
            if (block.handle == null) {
                if (free == null) free = i;
                continue;
            }
            // Linear and optimal resources never share memory, including on large granularity devices.
            if (dedicated or block.dedicated or block.type_index != index or block.optimal != optimal or
                block.addressable != addressable or (block.mapped != null) != needs_map) continue;
            if (block.ranges.allocate(size, alignment)) |range| {
                return .{ .handle = block.handle, .offset = range.offset, .block = @intCast(i), .node = range.id };
            }
        }
        const i = free orelse return error.GpuMemoryBlockCapacityExceeded;
        const heap = device.memory.memoryHeaps[device.memory.memoryTypes[index].heapIndex];
        const pooled_size = @max(size, @min(block_size, heap.size / 8));
        const allocation_size = if (dedicated) req.size else pooled_size;
        const targets: vk.VkMemoryDedicatedAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
            .buffer = buffer,
            .image = image,
        };
        const address_flags: vk.VkMemoryAllocateFlagsInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO,
            .pNext = if (dedicated) &targets else null,
            .flags = vk.VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT,
        };
        const info: vk.VkMemoryAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .pNext = if (addressable) &address_flags else if (dedicated) &targets else null,
            .allocationSize = allocation_size,
            .memoryTypeIndex = index,
        };
        var handle: vk.VkDeviceMemory = null;
        const d = &device.dispatch;
        try check(d.vkAllocateMemory(device.handle, &info, null, &handle), "vkAllocateMemory");
        errdefer d.vkFreeMemory(device.handle, handle, null);
        try device.setDebugName(vk.VK_OBJECT_TYPE_DEVICE_MEMORY, @intFromPtr(handle), if (dedicated) name else "Kestrel GPU memory block");
        var ptr: ?*anyopaque = null;
        if (needs_map) try check(d.vkMapMemory(device.handle, handle, 0, vk.VK_WHOLE_SIZE, 0, &ptr), "vkMapMemory");
        const block = &self.blocks[i];
        block.* = .{
            .handle = handle,
            .mapped = @ptrCast(ptr),
            .size = allocation_size,
            .type_index = index,
            .optimal = optimal,
            .addressable = addressable,
            .dedicated = dedicated,
        };
        if (dedicated) return .{ .handle = handle, .block = @intCast(i) };
        block.ranges = tlsf.Tlsf.init(self.nodes[i * nodes_per_block ..][0..nodes_per_block], allocation_size);
        const range = block.ranges.allocate(size, alignment).?;
        return .{ .handle = handle, .offset = range.offset, .block = @intCast(i), .node = range.id };
    }

    /// Reserve one dedicated device-local block whose ranges the caller assigns to placed resources.
    pub fn allocateHeap(self: *Allocator, device: *const Device, size: u64, type_bits: u32, name: [*:0]const u8) !Allocation {
        if (size == 0) return error.InvalidHeapSize;
        const req: vk.VkMemoryRequirements = .{ .size = size, .alignment = 1, .memoryTypeBits = type_bits };
        const index = try memoryType(device, req, .device);
        const i = for (self.blocks, 0..) |block, i| {
            if (block.handle == null) break i;
        } else return error.GpuMemoryBlockCapacityExceeded;
        const info: vk.VkMemoryAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = size,
            .memoryTypeIndex = index,
        };
        var handle: vk.VkDeviceMemory = null;
        const d = &device.dispatch;
        try check(d.vkAllocateMemory(device.handle, &info, null, &handle), "vkAllocateMemory");
        errdefer d.vkFreeMemory(device.handle, handle, null);
        try device.setDebugName(vk.VK_OBJECT_TYPE_DEVICE_MEMORY, @intFromPtr(handle), name);
        self.blocks[i] = .{ .handle = handle, .size = size, .type_index = index, .dedicated = true };
        return .{ .handle = handle, .block = @intCast(i) };
    }

    pub fn typeIndex(self: *const Allocator, allocation: Allocation) u32 {
        return self.blocks[allocation.block].type_index;
    }

    pub fn release(self: *Allocator, device: *const Device, allocation: Allocation) void {
        if (allocation.block == placed_block) return;
        const block = &self.blocks[allocation.block];
        if (block.dedicated) {
            destroyBlock(device, block);
        } else {
            block.ranges.release(allocation.node);
            if (block.ranges.used_bytes == 0) destroyBlock(device, block);
        }
    }

    fn destroyBlock(device: *const Device, block: *Block) void {
        const d = &device.dispatch;
        if (block.mapped != null) d.vkUnmapMemory(device.handle, block.handle);
        d.vkFreeMemory(device.handle, block.handle, null);
        block.handle = null;
    }

    pub fn mapped(self: *const Allocator, allocation: Allocation) ?[*]u8 {
        if (allocation.block == placed_block) return null;
        const base = self.blocks[allocation.block].mapped orelse return null;
        return base + @as(usize, @intCast(allocation.offset));
    }

    pub fn cache(self: *const Allocator, device: *const Device, allocation: Allocation, offset: u64, size: u64, write: bool) !void {
        const block = &self.blocks[allocation.block];
        const flags = device.memory.memoryTypes[block.type_index].propertyFlags;
        if (flags & vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT != 0) return;
        const atom = device.limits.nonCoherentAtomSize;
        const first = std.mem.alignBackward(u64, allocation.offset + offset, atom);
        const end = @min(block.size, std.mem.alignForward(u64, allocation.offset + offset + size, atom));
        const range: vk.VkMappedMemoryRange = .{
            .sType = vk.VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE,
            .memory = allocation.handle,
            .offset = first,
            .size = end - first,
        };
        const d = &device.dispatch;
        if (write) {
            try check(d.vkFlushMappedMemoryRanges(device.handle, 1, &range), "vkFlushMappedMemoryRanges");
        } else {
            try check(d.vkInvalidateMappedMemoryRanges(device.handle, 1, &range), "vkInvalidateMappedMemoryRanges");
        }
    }

    pub fn stats(self: *const Allocator, device: *const Device) Stats {
        var result: Stats = .{ .heap_count = device.memory.memoryHeapCount, .heaps = @splat(.{}) };
        var budget: vk.VkPhysicalDeviceMemoryBudgetPropertiesEXT = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_BUDGET_PROPERTIES_EXT,
        };
        if (device.memory_budget) {
            var props: vk.VkPhysicalDeviceMemoryProperties2 = .{
                .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_PROPERTIES_2,
                .pNext = &budget,
            };
            device.get_memory_properties(device.physical, &props);
        }
        for (result.heaps[0..result.heap_count], 0..) |*heap, i| {
            heap.device_local = device.memory.memoryHeaps[i].flags & vk.VK_MEMORY_HEAP_DEVICE_LOCAL_BIT != 0;
            if (device.memory_budget) {
                heap.budget_bytes = budget.heapBudget[i];
                heap.driver_usage_bytes = budget.heapUsage[i];
            }
        }
        for (self.blocks) |block| {
            if (block.handle == null) continue;
            const heap = &result.heaps[device.memory.memoryTypes[block.type_index].heapIndex];
            heap.block_count += 1;
            heap.allocated_bytes += block.size;
            const occupied = if (block.dedicated) block.size else block.ranges.used_bytes;
            heap.occupied_bytes += occupied;
            if (block.optimal) {
                heap.image_bytes += occupied;
            } else {
                heap.buffer_bytes += occupied;
            }
        }
        return result;
    }
};

fn memoryType(device: *const Device, req: vk.VkMemoryRequirements, placement: Placement) !u32 {
    const required: u32 = switch (placement) {
        .device, .upload => vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
        .readback, .staging => vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT,
    };
    const preferred: u32 = switch (placement) {
        .device => 0,
        .upload => vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT,
        .readback => vk.VK_MEMORY_PROPERTY_HOST_CACHED_BIT,
        .staging => vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
    };
    var fallback: ?u32 = null;
    for (0..device.memory.memoryTypeCount) |i| {
        const index: u5 = @intCast(i);
        if (req.memoryTypeBits & (@as(u32, 1) << index) == 0) continue;
        const memory_type = device.memory.memoryTypes[i];
        if (req.size > device.memory.memoryHeaps[memory_type.heapIndex].size) continue;
        const flags = memory_type.propertyFlags;
        if (flags & required != required) continue;
        if (flags & preferred == preferred) return index;
        if (fallback == null) fallback = index;
    }
    return fallback orelse error.NoCompatibleMemoryType;
}

test {
    _ = tlsf;
}
