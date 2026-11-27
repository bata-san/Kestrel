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

        var features_13: vk.VkPhysicalDeviceVulkan13Features = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
        };
        inline for (caps.required_13) |field| @field(features_13, field[0]) = vk.VK_TRUE;
        var features_12: vk.VkPhysicalDeviceVulkan12Features = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
            .pNext = &features_13,
        };
        inline for (caps.required_12) |field| @field(features_12, field[0]) = vk.VK_TRUE;

        // Slang implements SV_VertexID as VertexIndex minus BaseVertex.
        const draw_parameters: vk.VkPhysicalDeviceShaderDrawParametersFeatures = .{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_DRAW_PARAMETERS_FEATURES,
            .pNext = &features_12,
            .shaderDrawParameters = vk.VK_TRUE,
        };
        const extensions = [_][*:0]const u8{vk.VK_KHR_SWAPCHAIN_EXTENSION_NAME};
        const info: vk.VkDeviceCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            .pNext = &draw_parameters,
            .queueCreateInfoCount = count,
            .pQueueCreateInfos = &queues,
            .enabledExtensionCount = if (windowed) extensions.len else 0,
            .ppEnabledExtensionNames = if (windowed) &extensions else null,
        };
        var handle: vk.VkDevice = null;
        try loader.check(instance.dispatch.vkCreateDevice(physical.handle, &info, null, &handle), "vkCreateDevice");
        const resolve = instance.dispatch.vkGetDeviceProcAddr;
        const destroy_device = try loader.require("vkDestroyDevice", resolve, handle);
        errdefer destroy_device(handle, null);
        const dispatch = try loader.Device.load(resolve, handle, instance.debug_utils, windowed);

        var memory: vk.VkPhysicalDeviceMemoryProperties = undefined;
        instance.dispatch.vkGetPhysicalDeviceMemoryProperties(physical.handle, &memory);
        const device: Device = .{
            .memory = memory,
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
