const vk = @import("vulkan_c");
const Device = @import("../device.zig").Device;
const check = @import("../vk/loader.zig").check;

pub const Kind = enum(u32) { storage_buffer, storage_image, sampler, sampled_image };
const legacy_sampler_count = 12;
pub const sampler_count = legacy_sampler_count + 2 * 2 * 3 * 3 * 3;

pub fn textureSampler(mag: u32, min: u32, mip: u32, u: u32, v: u32) u32 {
    return legacy_sampler_count + ((((mag * 2 + min) * 3 + mip) * 3 + u) * 3 + v);
}

const addresses = [_]vk.VkSamplerAddressMode{
    vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
    vk.VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT,
    vk.VK_SAMPLER_ADDRESS_MODE_REPEAT,
};
const types = [4]vk.VkDescriptorType{
    vk.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
    vk.VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,
    vk.VK_DESCRIPTOR_TYPE_SAMPLER,
    vk.VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
};
pub const stages = vk.VK_SHADER_STAGE_VERTEX_BIT | vk.VK_SHADER_STAGE_FRAGMENT_BIT | vk.VK_SHADER_STAGE_COMPUTE_BIT;

pub const Backend = struct {
    layout: vk.VkDescriptorSetLayout = null,
    pool: vk.VkDescriptorPool = null,
    set: vk.VkDescriptorSet = null,
    samplers: [sampler_count]vk.VkSampler = @splat(null),
    counts: [4]u32 = @splat(0),

    pub fn init(device: *const Device) !Backend {
        const limits = device.caps.update_after_bind;
        var self: Backend = .{ .counts = .{
            @min(1024, limits.maxPerStageDescriptorUpdateAfterBindStorageBuffers, limits.maxDescriptorSetUpdateAfterBindStorageBuffers),
            @min(1024, limits.maxPerStageDescriptorUpdateAfterBindStorageImages, limits.maxDescriptorSetUpdateAfterBindStorageImages),
            sampler_count,
            @min(4096, limits.maxPerStageDescriptorUpdateAfterBindSampledImages, limits.maxDescriptorSetUpdateAfterBindSampledImages),
        } };
        if (@min(limits.maxPerStageDescriptorUpdateAfterBindSamplers, limits.maxDescriptorSetUpdateAfterBindSamplers) < sampler_count)
            return error.InsufficientBindlessSamplers;
        const total_limit = @min(limits.maxPerStageUpdateAfterBindResources, limits.maxUpdateAfterBindDescriptorsInAllPools);
        if (total_limit <= sampler_count + 2) return error.InsufficientBindlessDescriptors;
        const per_type = (total_limit - sampler_count) / 3;
        self.counts[0] = @min(self.counts[0], per_type);
        self.counts[1] = @min(self.counts[1], per_type);
        self.counts[3] = @min(self.counts[3], total_limit - sampler_count - self.counts[0] - self.counts[1]);
        errdefer self.deinit(device);

        const binding_count: u32 = if (device.rt_enabled) types.len + 1 else types.len;
        var layout_bindings: [types.len + 1]vk.VkDescriptorSetLayoutBinding = undefined;
        var flags: [types.len + 1]vk.VkDescriptorBindingFlags = undefined;
        var pool_sizes: [types.len + 1]vk.VkDescriptorPoolSize = undefined;
        for (types, self.counts, 0..) |descriptor_type, count, i| {
            if (count == 0) return error.InsufficientBindlessDescriptors;
            layout_bindings[i] = .{
                .binding = @intCast(i),
                .descriptorType = descriptor_type,
                .descriptorCount = count,
                .stageFlags = stages,
            };
            flags[i] = vk.VK_DESCRIPTOR_BINDING_UPDATE_AFTER_BIND_BIT | vk.VK_DESCRIPTOR_BINDING_PARTIALLY_BOUND_BIT;
            if (device.caps.descriptor_binding_update_unused_while_pending) flags[i] |= vk.VK_DESCRIPTOR_BINDING_UPDATE_UNUSED_WHILE_PENDING_BIT;
            // Vulkan permits variable descriptor count only on the highest binding.
            if (!device.rt_enabled and i == types.len - 1) flags[i] |= vk.VK_DESCRIPTOR_BINDING_VARIABLE_DESCRIPTOR_COUNT_BIT;
            pool_sizes[i] = .{ .type = descriptor_type, .descriptorCount = count };
        }
        if (device.rt_enabled) {
            layout_bindings[types.len] = .{
                .binding = types.len,
                .descriptorType = vk.VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR,
                .descriptorCount = 1,
                .stageFlags = stages,
            };
            flags[types.len] = vk.VK_DESCRIPTOR_BINDING_PARTIALLY_BOUND_BIT;
            if (device.caps.descriptor_binding_as_update_after_bind)
                flags[types.len] |= vk.VK_DESCRIPTOR_BINDING_UPDATE_AFTER_BIND_BIT;
            pool_sizes[types.len] = .{
                .type = vk.VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR,
                .descriptorCount = 1,
            };
        }
        const binding_flags: vk.VkDescriptorSetLayoutBindingFlagsCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO,
            .bindingCount = binding_count,
            .pBindingFlags = &flags,
        };
        const layout_info: vk.VkDescriptorSetLayoutCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .pNext = &binding_flags,
            .flags = vk.VK_DESCRIPTOR_SET_LAYOUT_CREATE_UPDATE_AFTER_BIND_POOL_BIT,
            .bindingCount = binding_count,
            .pBindings = &layout_bindings,
        };
        const d = &device.dispatch;
        try check(d.vkCreateDescriptorSetLayout(device.handle, &layout_info, null, &self.layout), "vkCreateDescriptorSetLayout");
        try device.setDebugName(vk.VK_OBJECT_TYPE_DESCRIPTOR_SET_LAYOUT, @intFromPtr(self.layout), "Bindless global layout");

        const pool_info: vk.VkDescriptorPoolCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
            .flags = vk.VK_DESCRIPTOR_POOL_CREATE_UPDATE_AFTER_BIND_BIT,
            .maxSets = 1,
            .poolSizeCount = binding_count,
            .pPoolSizes = &pool_sizes,
        };
        try check(d.vkCreateDescriptorPool(device.handle, &pool_info, null, &self.pool), "vkCreateDescriptorPool");
        try device.setDebugName(vk.VK_OBJECT_TYPE_DESCRIPTOR_POOL, @intFromPtr(self.pool), "Bindless global pool");
        const variable_count: vk.VkDescriptorSetVariableDescriptorCountAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_VARIABLE_DESCRIPTOR_COUNT_ALLOCATE_INFO,
            .descriptorSetCount = 1,
            .pDescriptorCounts = &self.counts[@backingInt(Kind.sampled_image)],
        };
        const allocate: vk.VkDescriptorSetAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
            .pNext = if (device.rt_enabled) null else @as(?*const anyopaque, &variable_count),
            .descriptorPool = self.pool,
            .descriptorSetCount = 1,
            .pSetLayouts = &self.layout,
        };
        try check(d.vkAllocateDescriptorSets(device.handle, &allocate, &self.set), "vkAllocateDescriptorSets");
        try device.setDebugName(vk.VK_OBJECT_TYPE_DESCRIPTOR_SET, @intFromPtr(self.set), "Bindless global table");
        try self.initSamplers(device);
        return self;
    }

    fn initSamplers(self: *Backend, device: *const Device) !void {
        for (&self.samplers, 0..) |*sampler, i| {
            const nearest = i % 2 == 1;
            const address: vk.VkSamplerAddressMode = if ((i / 2) % 2 == 0) vk.VK_SAMPLER_ADDRESS_MODE_REPEAT else vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
            const asset_sampler = i >= legacy_sampler_count;
            const config = i -| legacy_sampler_count;
            const mip = (config / 9) % 3;
            const asset_linear_mip = asset_sampler and ((config / 27) % 2 != 0) and (mip != 0);
            const anisotropy: f32 = if (device.caps.sampler_anisotropy and (asset_linear_mip or (!asset_sampler and i >= 4)))
                @min(device.limits.maxSamplerAnisotropy, if (asset_linear_mip or i >= 8) @as(f32, 16) else 4)
            else
                1;
            const info: vk.VkSamplerCreateInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
                .magFilter = if (if (asset_sampler) config / 54 == 0 else nearest) vk.VK_FILTER_NEAREST else vk.VK_FILTER_LINEAR,
                .minFilter = if (if (asset_sampler) (config / 27) % 2 == 0 else nearest) vk.VK_FILTER_NEAREST else vk.VK_FILTER_LINEAR,
                .mipmapMode = if (if (asset_sampler) mip != 2 else nearest) vk.VK_SAMPLER_MIPMAP_MODE_NEAREST else vk.VK_SAMPLER_MIPMAP_MODE_LINEAR,
                .addressModeU = if (asset_sampler) addresses[(config / 3) % 3] else address,
                .addressModeV = if (asset_sampler) addresses[config % 3] else address,
                .addressModeW = address,
                .anisotropyEnable = @intFromBool(anisotropy > 1),
                .maxAnisotropy = anisotropy,
                // Nearest mip selection keeps LOD 0 while allowing independent minification filtering.
                .maxLod = if (asset_sampler and mip == 0) 0.25 else vk.VK_LOD_CLAMP_NONE,
            };
            try check(device.dispatch.vkCreateSampler(device.handle, &info, null, sampler), "vkCreateSampler");
            var name: [48]u8 = undefined;
            try device.setDebugName(vk.VK_OBJECT_TYPE_SAMPLER, @intFromPtr(sampler.*), try @import("std").mem.printSentinel(&name, "Bindless sampler {d}", .{i}, 0));
            const image: vk.VkDescriptorImageInfo = .{ .sampler = sampler.* };
            self.write(device, .sampler, @intCast(i), &image, null);
        }
    }

    pub fn deinit(self: Backend, device: *const Device) void {
        const d = &device.dispatch;
        if (self.pool != null) d.vkDestroyDescriptorPool(device.handle, self.pool, null);
        if (self.layout != null) d.vkDestroyDescriptorSetLayout(device.handle, self.layout, null);
        for (self.samplers) |sampler| {
            if (sampler != null) d.vkDestroySampler(device.handle, sampler, null);
        }
    }

    pub fn write(
        self: Backend,
        device: *const Device,
        kind: Kind,
        index: u32,
        image: ?*const vk.VkDescriptorImageInfo,
        buffer: ?*const vk.VkDescriptorBufferInfo,
    ) void {
        const binding = @backingInt(kind);
        const info: vk.VkWriteDescriptorSet = .{
            .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = self.set,
            .dstBinding = binding,
            .dstArrayElement = index,
            .descriptorCount = 1,
            .descriptorType = types[binding],
            .pImageInfo = image,
            .pBufferInfo = buffer,
        };
        device.dispatch.vkUpdateDescriptorSets(device.handle, 1, &info, 0, null);
    }

    pub fn writeAccelerationStructure(
        self: Backend,
        device: *const Device,
        handle: vk.VkAccelerationStructureKHR,
    ) void {
        if (!device.rt_enabled or handle == null) return;
        const as_write: vk.VkWriteDescriptorSetAccelerationStructureKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_ACCELERATION_STRUCTURE_KHR,
            .accelerationStructureCount = 1,
            .pAccelerationStructures = &handle,
        };
        const info: vk.VkWriteDescriptorSet = .{
            .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .pNext = &as_write,
            .dstSet = self.set,
            .dstBinding = types.len,
            .dstArrayElement = 0,
            .descriptorCount = 1,
            .descriptorType = vk.VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR,
        };
        device.dispatch.vkUpdateDescriptorSets(device.handle, 1, &info, 0, null);
    }

    pub fn configurePipelineLayout(self: *const Backend, info: *vk.VkPipelineLayoutCreateInfo) void {
        info.setLayoutCount = 1;
        info.pSetLayouts = &self.layout;
    }

    pub fn bind(self: Backend, device: *const Device, command: vk.VkCommandBuffer, layout: vk.VkPipelineLayout, point: vk.VkPipelineBindPoint) void {
        device.dispatch.vkCmdBindDescriptorSets(command, point, layout, 0, 1, &self.set, 0, null);
    }
};
