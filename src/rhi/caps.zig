const std = @import("std");
const core = @import("core");
const log = core.log;
const vk = @import("vulkan_c");
const loader = @import("vk/loader.zig");
const instance = @import("instance.zig");

pub const Tier = enum(u32) { T0, T1, T2 };

pub const QueueFamily = extern struct {
    index: u32 = 0,
    available: bool = false,
    compute: bool = false,
    timestamp_bits: u32 = 0,
};

pub const QueueFamilies = extern struct {
    graphics: QueueFamily = .{},
    compute_only: QueueFamily = .{},
    transfer_only: QueueFamily = .{},
};

pub const DescriptorLimits = extern struct {
    maxUpdateAfterBindDescriptorsInAllPools: u32 = 0,
    maxPerStageDescriptorUpdateAfterBindSamplers: u32 = 0,
    maxPerStageDescriptorUpdateAfterBindUniformBuffers: u32 = 0,
    maxPerStageDescriptorUpdateAfterBindStorageBuffers: u32 = 0,
    maxPerStageDescriptorUpdateAfterBindSampledImages: u32 = 0,
    maxPerStageDescriptorUpdateAfterBindStorageImages: u32 = 0,
    maxPerStageDescriptorUpdateAfterBindInputAttachments: u32 = 0,
    maxPerStageUpdateAfterBindResources: u32 = 0,
    maxDescriptorSetUpdateAfterBindSamplers: u32 = 0,
    maxDescriptorSetUpdateAfterBindUniformBuffers: u32 = 0,
    maxDescriptorSetUpdateAfterBindUniformBuffersDynamic: u32 = 0,
    maxDescriptorSetUpdateAfterBindStorageBuffers: u32 = 0,
    maxDescriptorSetUpdateAfterBindStorageBuffersDynamic: u32 = 0,
    maxDescriptorSetUpdateAfterBindSampledImages: u32 = 0,
    maxDescriptorSetUpdateAfterBindStorageImages: u32 = 0,
    maxDescriptorSetUpdateAfterBindInputAttachments: u32 = 0,
};

pub const Caps = extern struct {
    api_version: u32 = 0,
    vendor_id: u32 = 0,
    device_id: u32 = 0,
    driver_version: u32 = 0,
    device_name: [vk.VK_MAX_PHYSICAL_DEVICE_NAME_SIZE]u8 = @splat(0),
    discrete: bool = false,
    descriptor_indexing: bool = false,
    descriptor_binding_partially_bound: bool = false,
    descriptor_binding_variable_descriptor_count: bool = false,
    descriptor_binding_update_unused_while_pending: bool = false,
    descriptor_binding_sampled_image_update_after_bind: bool = false,
    descriptor_binding_storage_buffer_update_after_bind: bool = false,
    descriptor_binding_storage_image_update_after_bind: bool = false,
    shader_sampled_image_array_non_uniform_indexing: bool = false,
    shader_storage_buffer_array_non_uniform_indexing: bool = false,
    shader_storage_image_array_non_uniform_indexing: bool = false,
    runtime_descriptor_array: bool = false,
    update_after_bind: DescriptorLimits = .{},
    timeline_semaphore: bool = false,
    buffer_device_address: bool = false,
    scalar_block_layout: bool = false,
    synchronization2: bool = false,
    dynamic_rendering: bool = false,
    shader_draw_parameters: bool = false,
    shader_buffer_int64_atomics: bool = false,
    shader_image_atomic_int64_ext: bool = false,
    shader_image_int64_atomics: bool = false,
    mesh_shader_ext: bool = false,
    mesh_shader: bool = false,
    ray_query_ext: bool = false,
    ray_query: bool = false,
    acceleration_structure_ext: bool = false,
    acceleration_structure: bool = false,
    deferred_host_operations_ext: bool = false,
    descriptor_binding_as_update_after_bind: bool = false,
    min_as_scratch_alignment: u32 = 256,
    memory_budget: bool = false,
    calibrated_timestamps_khr: bool = false,
    calibrated_timestamps_ext: bool = false,
    texture_compression_bc: bool = false,
    sampler_anisotropy: bool = false,
    descriptor_heap: bool = false,
    queues: QueueFamilies = .{},
    subgroup_size: u32 = 0,

    pub fn jsonStringify(self: Caps, json: anytype) !void {
        try json.beginObject();
        inline for (@typeInfo(Caps).@"struct".field_names) |field| {
            try json.objectField(field);
            if (comptime std.mem.eql(u8, field, "device_name")) {
                try json.write(std.mem.sliceTo(&self.device_name, 0));
            } else {
                try json.write(@field(self, field));
            }
        }
        try json.endObject();
    }
};

pub fn tier(caps: Caps) Tier {
    if (!caps.mesh_shader) return .T0;
    if (caps.ray_query and caps.acceleration_structure) return .T2;
    return .T1;
}

pub fn rtRayQuerySupported(caps: Caps) bool {
    return caps.ray_query_ext and caps.ray_query and
        caps.acceleration_structure_ext and caps.acceleration_structure and
        caps.deferred_host_operations_ext;
}

// This mapping is shared by device screening and device creation.
pub const required_12 = .{
    .{ "descriptorIndexing", "descriptor_indexing" },
    .{ "descriptorBindingPartiallyBound", "descriptor_binding_partially_bound" },
    .{ "descriptorBindingVariableDescriptorCount", "descriptor_binding_variable_descriptor_count" },
    .{ "descriptorBindingSampledImageUpdateAfterBind", "descriptor_binding_sampled_image_update_after_bind" },
    .{ "descriptorBindingStorageBufferUpdateAfterBind", "descriptor_binding_storage_buffer_update_after_bind" },
    .{ "descriptorBindingStorageImageUpdateAfterBind", "descriptor_binding_storage_image_update_after_bind" },
    .{ "shaderSampledImageArrayNonUniformIndexing", "shader_sampled_image_array_non_uniform_indexing" },
    .{ "shaderStorageBufferArrayNonUniformIndexing", "shader_storage_buffer_array_non_uniform_indexing" },
    .{ "shaderStorageImageArrayNonUniformIndexing", "shader_storage_image_array_non_uniform_indexing" },
    .{ "runtimeDescriptorArray", "runtime_descriptor_array" },
    .{ "timelineSemaphore", "timeline_semaphore" },
    .{ "bufferDeviceAddress", "buffer_device_address" },
    .{ "scalarBlockLayout", "scalar_block_layout" },
};

pub const required_13 = .{
    .{ "synchronization2", "synchronization2" },
    .{ "dynamicRendering", "dynamic_rendering" },
};

pub const PhysicalDevice = struct {
    handle: vk.VkPhysicalDevice,
    caps: Caps,
};

pub fn select(
    dispatch: loader.Instance.Type,
    handle: vk.VkInstance,
    surface: vk.VkSurfaceKHR,
    scratch: *core.memory.Arena,
) !PhysicalDevice {
    const mark = scratch.mark();
    defer scratch.resetTo(mark);
    const devices = try loader.enumerate(vk.VkPhysicalDevice, scratch, "vkEnumeratePhysicalDevices", dispatch.vkEnumeratePhysicalDevices, .{handle});
    if (devices.len == 0) return error.NoVulkanPhysicalDevices;
    var best: ?PhysicalDevice = null;
    for (devices) |physical| {
        const caps = (try query(dispatch, physical, surface, scratch)) orelse continue;
        if (!eligible(caps)) continue;

        if (best == null or (caps.discrete and !best.?.caps.discrete))
            best = .{ .handle = physical, .caps = caps };
    }
    return best orelse error.NoSuitableVulkanDevice;
}

fn eligible(caps: Caps) bool {
    const name = std.mem.sliceTo(&caps.device_name, 0);
    var supported = true;
    if (!atLeast(caps.api_version, loader.api_version)) {
        missing(name, "Vulkan 1.3");
        supported = false;
    }
    if (!caps.queues.graphics.available) {
        missing(name, "graphics queue");
        supported = false;
    }
    if (!caps.shader_draw_parameters) {
        missing(name, "shaderDrawParameters");
        supported = false;
    }
    inline for (required_12 ++ required_13) |field| {
        if (!@field(caps, field[1])) {
            missing(name, field[0]);
            supported = false;
        }
    }
    return supported;
}

fn missing(device: []const u8, feature: []const u8) void {
    log.write(.warn, .vulkan, .{ .event = .missing_device_requirement, .device = device, .feature = feature });
}

fn atLeast(version: u32, required: u32) bool {
    return version >> 29 == 0 and version >= required;
}

fn query(dispatch: loader.Instance.Type, handle: vk.VkPhysicalDevice, surface: vk.VkSurfaceKHR, scratch: *core.memory.Arena) !?Caps {
    const mark = scratch.mark();
    defer scratch.resetTo(mark);

    var properties: vk.VkPhysicalDeviceProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2 };
    dispatch.vkGetPhysicalDeviceProperties2(handle, &properties);
    const version = properties.properties.apiVersion;
    const has_11 = atLeast(version, vk.VK_API_VERSION_1_1);
    const has_12 = atLeast(version, vk.VK_API_VERSION_1_2);
    const has_13 = atLeast(version, loader.api_version);

    var subgroup: vk.VkPhysicalDeviceSubgroupProperties = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES };
    var indexing: vk.VkPhysicalDeviceDescriptorIndexingProperties = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_PROPERTIES };
    if (has_11) properties.pNext = &subgroup;
    if (has_12) subgroup.pNext = &indexing;
    if (has_11) dispatch.vkGetPhysicalDeviceProperties2(handle, &properties);

    const extensions = try loader.enumerate(vk.VkExtensionProperties, scratch, "vkEnumerateDeviceExtensionProperties", dispatch.vkEnumerateDeviceExtensionProperties, .{ handle, @as(?[*:0]const u8, null) });
    if (surface != null and !instance.hasExtension(extensions, vk.VK_KHR_SWAPCHAIN_EXTENSION_NAME)) {
        missing(std.mem.sliceTo(&properties.properties.deviceName, 0), vk.VK_KHR_SWAPCHAIN_EXTENSION_NAME);
        return null;
    }
    var features: vk.VkPhysicalDeviceFeatures2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 };
    var draw_parameters: vk.VkPhysicalDeviceShaderDrawParametersFeatures = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_DRAW_PARAMETERS_FEATURES };
    var features_12: vk.VkPhysicalDeviceVulkan12Features = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES };
    var features_13: vk.VkPhysicalDeviceVulkan13Features = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES };
    var image_atomics: vk.VkPhysicalDeviceShaderImageAtomicInt64FeaturesEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_IMAGE_ATOMIC_INT64_FEATURES_EXT };
    var mesh: vk.VkPhysicalDeviceMeshShaderFeaturesEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MESH_SHADER_FEATURES_EXT };
    var ray_query: vk.VkPhysicalDeviceRayQueryFeaturesKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RAY_QUERY_FEATURES_KHR };
    var acceleration: vk.VkPhysicalDeviceAccelerationStructureFeaturesKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_FEATURES_KHR };

    const image_atomics_ext = instance.hasExtension(extensions, vk.VK_EXT_SHADER_IMAGE_ATOMIC_INT64_EXTENSION_NAME);
    const mesh_ext = instance.hasExtension(extensions, vk.VK_EXT_MESH_SHADER_EXTENSION_NAME);
    const ray_query_ext = instance.hasExtension(extensions, vk.VK_KHR_RAY_QUERY_EXTENSION_NAME);
    const acceleration_ext = instance.hasExtension(extensions, vk.VK_KHR_ACCELERATION_STRUCTURE_EXTENSION_NAME);
    const deferred_host_ext = instance.hasExtension(extensions, vk.VK_KHR_DEFERRED_HOST_OPERATIONS_EXTENSION_NAME);
    var min_as_scratch_alignment: u32 = 256;
    if (acceleration_ext) {
        var as_props: vk.VkPhysicalDeviceAccelerationStructurePropertiesKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_PROPERTIES_KHR,
        };
        var prop2: vk.VkPhysicalDeviceProperties2 = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
            .pNext = &as_props,
        };
        dispatch.vkGetPhysicalDeviceProperties2(handle, &prop2);
        min_as_scratch_alignment = @max(as_props.minAccelerationStructureScratchOffsetAlignment, 16);
    }
    if (has_11) prepend(&features.pNext, &draw_parameters);
    if (has_12) prepend(&features.pNext, &features_12);
    if (has_13) prepend(&features.pNext, &features_13);
    if (image_atomics_ext) prepend(&features.pNext, &image_atomics);
    if (mesh_ext) prepend(&features.pNext, &mesh);
    if (ray_query_ext) prepend(&features.pNext, &ray_query);
    if (acceleration_ext) prepend(&features.pNext, &acceleration);
    dispatch.vkGetPhysicalDeviceFeatures2(handle, &features);

    const props = properties.properties;
    var caps: Caps = .{
        .api_version = version,
        .vendor_id = props.vendorID,
        .device_id = props.deviceID,
        .driver_version = props.driverVersion,
        .device_name = props.deviceName,
        .discrete = props.deviceType == vk.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU,
        .descriptor_binding_variable_descriptor_count = features_12.descriptorBindingVariableDescriptorCount != 0,
        .descriptor_binding_update_unused_while_pending = features_12.descriptorBindingUpdateUnusedWhilePending != 0,
        .shader_draw_parameters = draw_parameters.shaderDrawParameters != 0,
        .shader_buffer_int64_atomics = features_12.shaderBufferInt64Atomics != 0,
        .shader_image_atomic_int64_ext = image_atomics_ext,
        .shader_image_int64_atomics = image_atomics.shaderImageInt64Atomics != 0,
        .mesh_shader_ext = mesh_ext,
        .mesh_shader = mesh.meshShader != 0,
        .ray_query_ext = ray_query_ext,
        .ray_query = ray_query.rayQuery != 0,
        .acceleration_structure_ext = acceleration_ext,
        .acceleration_structure = acceleration.accelerationStructure != 0,
        .deferred_host_operations_ext = deferred_host_ext,
        .descriptor_binding_as_update_after_bind = acceleration.descriptorBindingAccelerationStructureUpdateAfterBind != 0,
        .min_as_scratch_alignment = min_as_scratch_alignment,
        .texture_compression_bc = features.features.textureCompressionBC != 0,
        .sampler_anisotropy = features.features.samplerAnisotropy != 0,
        .memory_budget = instance.hasExtension(extensions, vk.VK_EXT_MEMORY_BUDGET_EXTENSION_NAME),
        .calibrated_timestamps_khr = instance.hasExtension(extensions, vk.VK_KHR_CALIBRATED_TIMESTAMPS_EXTENSION_NAME),
        .calibrated_timestamps_ext = instance.hasExtension(extensions, vk.VK_EXT_CALIBRATED_TIMESTAMPS_EXTENSION_NAME),
        .descriptor_heap = instance.hasExtension(extensions, vk.VK_EXT_DESCRIPTOR_HEAP_EXTENSION_NAME),
        .queues = try queryQueues(dispatch, handle, surface, scratch),
        .subgroup_size = subgroup.subgroupSize,
    };
    inline for (@typeInfo(DescriptorLimits).@"struct".field_names) |field| {
        @field(caps.update_after_bind, field) = @field(indexing, field);
    }
    inline for (required_12) |field| {
        @field(caps, field[1]) = @field(features_12, field[0]) != 0;
    }
    inline for (required_13) |field| {
        @field(caps, field[1]) = @field(features_13, field[0]) != 0;
    }
    return caps;
}

fn prepend(head: *?*anyopaque, node: anytype) void {
    node.pNext = head.*;
    head.* = node;
}

fn queryQueues(dispatch: loader.Instance.Type, handle: vk.VkPhysicalDevice, surface: vk.VkSurfaceKHR, scratch: *core.memory.Arena) !QueueFamilies {
    var count: u32 = 0;
    dispatch.vkGetPhysicalDeviceQueueFamilyProperties(handle, &count, null);
    if (count == 0) return .{};
    const families = try scratch.allocSlice(vk.VkQueueFamilyProperties, count);
    dispatch.vkGetPhysicalDeviceQueueFamilyProperties(handle, &count, families.ptr);

    var queues: QueueFamilies = .{};
    for (families[0..count], 0..) |family, index| {
        if (family.queueCount == 0) continue;
        const compute = family.queueFlags & vk.VK_QUEUE_COMPUTE_BIT != 0;
        const available: QueueFamily = .{ .index = @intCast(index), .available = true, .compute = compute, .timestamp_bits = family.timestampValidBits };
        const graphics = family.queueFlags & vk.VK_QUEUE_GRAPHICS_BIT != 0;
        var can_present: vk.VkBool32 = vk.VK_TRUE;
        if (graphics and surface != null) {
            try loader.check(dispatch.vkGetPhysicalDeviceSurfaceSupportKHR.?(handle, available.index, surface, &can_present), "vkGetPhysicalDeviceSurfaceSupportKHR");
        }
        const transfer = family.queueFlags & vk.VK_QUEUE_TRANSFER_BIT != 0;
        if (graphics and can_present != 0 and (!queues.graphics.available or (compute and !queues.graphics.compute)))
            queues.graphics = available;
        if (!graphics and compute and !queues.compute_only.available) queues.compute_only = available;
        if (!graphics and !compute and transfer and !queues.transfer_only.available) queues.transfer_only = available;
    }
    return queues;
}

test "rendering tiers follow capabilities rather than GPU names" {
    // Pascal, GTX 16, and RTX class feature sets.
    try std.testing.expectEqual(Tier.T0, tier(.{}));
    try std.testing.expectEqual(Tier.T1, tier(.{ .mesh_shader = true }));
    try std.testing.expectEqual(Tier.T2, tier(.{ .mesh_shader = true, .ray_query = true, .acceleration_structure = true }));
    try std.testing.expectEqual(Tier.T1, tier(.{ .mesh_shader = true, .ray_query = true }));
    try std.testing.expectEqual(Tier.T0, tier(.{ .ray_query = true, .acceleration_structure = true }));
}
