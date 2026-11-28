const log = @import("core").log;
const vk = @import("vulkan_c");
const caps = @import("caps.zig");
const loader = @import("vk/loader.zig");
const Instance = @import("instance.zig").Instance;

pub const Device = struct {
    handle: vk.VkDevice,
    dispatch: loader.Device.Type,
    graphics: vk.VkQueue,
    compute: vk.VkQueue,
    transfer: vk.VkQueue,
    memory: vk.VkPhysicalDeviceMemoryProperties,
    physical: vk.VkPhysicalDevice,
    get_memory_properties: @typeInfo(vk.PFN_vkGetPhysicalDeviceMemoryProperties2).optional.child,
    memory_budget: bool,
    limits: vk.VkPhysicalDeviceLimits,
    caps: caps.Caps,
    rt_enabled: bool,
    pipeline_cache_uuid: [vk.VK_UUID_SIZE]u8,
    families: caps.QueueFamilies,

    pub fn create(instance: Instance, physical: caps.PhysicalDevice, windowed: bool) !Device {
        const priority: f32 = 1.0;
        const families = physical.caps.queues;
        var queues: [3]vk.VkDeviceQueueCreateInfo = undefined;
        var count: u32 = 0;
        for ([_]caps.QueueFamily{ families.graphics, families.compute_only, families.transfer_only }) |family| {
            if (!family.available) continue;
            queues[count] = .{
                .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                .queueFamilyIndex = family.index,
                .queueCount = 1,
                .pQueuePriorities = &priority,
            };
            count += 1;
        }

        const rt_enabled = caps.rtRayQuerySupported(physical.caps);
        var ray_query_features: vk.VkPhysicalDeviceRayQueryFeaturesKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RAY_QUERY_FEATURES_KHR,
            .rayQuery = vk.VK_TRUE,
        };
        var as_features: vk.VkPhysicalDeviceAccelerationStructureFeaturesKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_FEATURES_KHR,
            .pNext = &ray_query_features,
            .accelerationStructure = vk.VK_TRUE,
            .descriptorBindingAccelerationStructureUpdateAfterBind = @intFromBool(physical.caps.descriptor_binding_as_update_after_bind),
        };
        var features_13: vk.VkPhysicalDeviceVulkan13Features = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
            .pNext = if (rt_enabled) @as(?*anyopaque, &as_features) else null,
        };
        inline for (caps.required_13) |field| @field(features_13, field[0]) = vk.VK_TRUE;
        var features_12: vk.VkPhysicalDeviceVulkan12Features = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
            .pNext = &features_13,
        };
        inline for (caps.required_12) |field| @field(features_12, field[0]) = vk.VK_TRUE;

        features_12.descriptorBindingUpdateUnusedWhilePending = @intFromBool(physical.caps.descriptor_binding_update_unused_while_pending);

        // Slang implements SV_VertexID as VertexIndex minus BaseVertex.
        const draw_parameters: vk.VkPhysicalDeviceShaderDrawParametersFeatures = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_DRAW_PARAMETERS_FEATURES,
            .pNext = &features_12,
            .shaderDrawParameters = vk.VK_TRUE,
        };
        var extensions: [6][*:0]const u8 = undefined;
        var extension_count: u32 = 0;
        if (windowed) {
            extensions[extension_count] = vk.VK_KHR_SWAPCHAIN_EXTENSION_NAME;
            extension_count += 1;
        }
        if (physical.caps.memory_budget) {
            extensions[extension_count] = vk.VK_EXT_MEMORY_BUDGET_EXTENSION_NAME;
            extension_count += 1;
        }
        if (physical.caps.calibrated_timestamps_khr or physical.caps.calibrated_timestamps_ext) {
            extensions[extension_count] = if (physical.caps.calibrated_timestamps_khr)
                vk.VK_KHR_CALIBRATED_TIMESTAMPS_EXTENSION_NAME
            else
                vk.VK_EXT_CALIBRATED_TIMESTAMPS_EXTENSION_NAME;
            extension_count += 1;
        }
        if (rt_enabled) {
            extensions[extension_count] = vk.VK_KHR_DEFERRED_HOST_OPERATIONS_EXTENSION_NAME;
            extension_count += 1;
            extensions[extension_count] = vk.VK_KHR_ACCELERATION_STRUCTURE_EXTENSION_NAME;
            extension_count += 1;
            extensions[extension_count] = vk.VK_KHR_RAY_QUERY_EXTENSION_NAME;
            extension_count += 1;
        }
        const features: vk.VkPhysicalDeviceFeatures = .{
            .textureCompressionBC = @intFromBool(physical.caps.texture_compression_bc),
            .samplerAnisotropy = @intFromBool(physical.caps.sampler_anisotropy),
        };
        const info: vk.VkDeviceCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            .pNext = &draw_parameters,
            .queueCreateInfoCount = count,
            .pQueueCreateInfos = &queues,
            .enabledExtensionCount = extension_count,
            .ppEnabledExtensionNames = &extensions,
            .pEnabledFeatures = &features,
        };
        var handle: vk.VkDevice = null;
        try loader.check(instance.dispatch.vkCreateDevice(physical.handle, &info, null, &handle), "vkCreateDevice");
        const resolve = instance.dispatch.vkGetDeviceProcAddr;
        const destroy_device = try loader.require("vkDestroyDevice", resolve, handle);
        errdefer destroy_device(handle, null);
        const dispatch = try loader.Device.load(resolve, handle, instance.debug_utils, windowed, rt_enabled);

        var memory: vk.VkPhysicalDeviceMemoryProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_PROPERTIES_2 };
        instance.dispatch.vkGetPhysicalDeviceMemoryProperties2(physical.handle, &memory);
        var properties: vk.VkPhysicalDeviceProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2 };
        instance.dispatch.vkGetPhysicalDeviceProperties2(physical.handle, &properties);
        const device: Device = .{
            .memory = memory.memoryProperties,
            .physical = physical.handle,
            .get_memory_properties = instance.dispatch.vkGetPhysicalDeviceMemoryProperties2,
            .memory_budget = physical.caps.memory_budget,
            .limits = properties.properties.limits,
            .caps = physical.caps,
            .rt_enabled = rt_enabled,
            .pipeline_cache_uuid = properties.properties.pipelineCacheUUID,
            .families = families,
            .handle = handle,
            .dispatch = dispatch,
            .graphics = try getQueue(dispatch, handle, families.graphics),
            .compute = try getQueue(dispatch, handle, families.compute_only),
            .transfer = try getQueue(dispatch, handle, families.transfer_only),
        };
        try device.setDebugName(vk.VK_OBJECT_TYPE_DEVICE, @intFromPtr(handle), "Kestrel device");
        try device.setDebugName(vk.VK_OBJECT_TYPE_QUEUE, @intFromPtr(device.graphics), "Graphics queue");
        if (device.compute != null) try device.setDebugName(vk.VK_OBJECT_TYPE_QUEUE, @intFromPtr(device.compute), "Async compute queue");
        if (device.transfer != null) try device.setDebugName(vk.VK_OBJECT_TYPE_QUEUE, @intFromPtr(device.transfer), "Dedicated transfer queue");
        return device;
    }

    pub fn destroy(self: Device) void {
        self.dispatch.vkDestroyDevice(self.handle, null);
    }

    pub fn setDebugName(self: Device, object_type: vk.VkObjectType, handle: u64, name: [*:0]const u8) !void {
        const set_name = self.dispatch.vkSetDebugUtilsObjectNameEXT orelse return;
        const info: vk.VkDebugUtilsObjectNameInfoEXT = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEBUG_UTILS_OBJECT_NAME_INFO_EXT,
            .objectType = object_type,
            .objectHandle = handle,
            .pObjectName = name,
        };
        try loader.check(set_name(self.handle, &info), "vkSetDebugUtilsObjectNameEXT");
    }
};

fn getQueue(dispatch: loader.Device.Type, handle: vk.VkDevice, family: caps.QueueFamily) !vk.VkQueue {
    if (!family.available) return null;
    var queue: vk.VkQueue = null;
    dispatch.vkGetDeviceQueue(handle, family.index, 0, &queue);
    if (queue == null) {
        log.write(.err, .vulkan, .{ .event = .missing_queue, .family = family.index });
        return error.VulkanQueueUnavailable;
    }
    return queue;
}
