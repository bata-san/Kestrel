const std = @import("std");
const platform = @import("platform");
const log = @import("core").log;
const vk = @import("vulkan_c");
const Arena = @import("core").memory.Arena;

pub const api_version = vk.VK_API_VERSION_1_3;

const Function = struct {
    name: [:0]const u8,
    debug: bool = false,
    wsi: bool = false,
    rt: bool = false,
};

pub const Global = Dispatch(&.{
    .{ .name = "vkEnumerateInstanceVersion" },
    .{ .name = "vkEnumerateInstanceLayerProperties" },
    .{ .name = "vkEnumerateInstanceExtensionProperties" },
    .{ .name = "vkCreateInstance" },
});

pub const Instance = Dispatch(&.{
    .{ .name = "vkDestroyInstance" },
    .{ .name = "vkCreateWin32SurfaceKHR", .wsi = true },
    .{ .name = "vkDestroySurfaceKHR", .wsi = true },
    .{ .name = "vkGetPhysicalDeviceSurfaceSupportKHR", .wsi = true },
    .{ .name = "vkGetPhysicalDeviceSurfaceCapabilitiesKHR", .wsi = true },
    .{ .name = "vkGetPhysicalDeviceSurfaceFormatsKHR", .wsi = true },
    .{ .name = "vkGetPhysicalDeviceSurfacePresentModesKHR", .wsi = true },
    .{ .name = "vkEnumeratePhysicalDevices" },
    .{ .name = "vkGetPhysicalDeviceProperties2" },
    .{ .name = "vkGetPhysicalDeviceFeatures2" },
    .{ .name = "vkGetPhysicalDeviceMemoryProperties2" },
    .{ .name = "vkGetPhysicalDeviceQueueFamilyProperties" },
    .{ .name = "vkEnumerateDeviceExtensionProperties" },
    .{ .name = "vkCreateDevice" },
    .{ .name = "vkGetDeviceProcAddr" },
    .{ .name = "vkCreateDebugUtilsMessengerEXT", .debug = true },
    .{ .name = "vkDestroyDebugUtilsMessengerEXT", .debug = true },
});

pub const Device = Dispatch(&.{
    .{ .name = "vkDestroyDevice" },
    .{ .name = "vkCreateSwapchainKHR", .wsi = true },
    .{ .name = "vkDestroySwapchainKHR", .wsi = true },
    .{ .name = "vkGetSwapchainImagesKHR", .wsi = true },
    .{ .name = "vkAcquireNextImageKHR", .wsi = true },
    .{ .name = "vkQueuePresentKHR", .wsi = true },
    .{ .name = "vkCreateShaderModule" },
    .{ .name = "vkDestroyShaderModule" },
    .{ .name = "vkCreatePipelineLayout" },
    .{ .name = "vkDestroyPipelineLayout" },
    .{ .name = "vkCreateGraphicsPipelines" },
    .{ .name = "vkDestroyPipeline" },
    .{ .name = "vkCmdBindPipeline" },
    .{ .name = "vkCmdDispatch" },
    .{ .name = "vkCreateComputePipelines" },
    .{ .name = "vkCreatePipelineCache" },
    .{ .name = "vkGetPipelineCacheData" },
    .{ .name = "vkDestroyPipelineCache" },
    .{ .name = "vkCmdSetViewport" },
    .{ .name = "vkCmdSetScissor" },
    .{ .name = "vkCmdDraw" },
    .{ .name = "vkGetDeviceQueue" },
    .{ .name = "vkDeviceWaitIdle" },
    .{ .name = "vkCreateSemaphore" },
    .{ .name = "vkDestroySemaphore" },
    .{ .name = "vkGetSemaphoreCounterValue" },
    .{ .name = "vkWaitSemaphores" },
    .{ .name = "vkSignalSemaphore" },
    .{ .name = "vkQueueSubmit2" },
    .{ .name = "vkCreateCommandPool" },
    .{ .name = "vkDestroyCommandPool" },
    .{ .name = "vkResetCommandPool" },
    .{ .name = "vkAllocateCommandBuffers" },
    .{ .name = "vkBeginCommandBuffer" },
    .{ .name = "vkEndCommandBuffer" },
    .{ .name = "vkCreateBuffer" },
    .{ .name = "vkDestroyBuffer" },
    .{ .name = "vkGetBufferMemoryRequirements2" },
    .{ .name = "vkBindBufferMemory" },
    .{ .name = "vkGetBufferDeviceAddress" },
    .{ .name = "vkCreateImage" },
    .{ .name = "vkDestroyImage" },
    .{ .name = "vkGetImageMemoryRequirements2" },
    .{ .name = "vkBindImageMemory" },
    .{ .name = "vkGetDeviceBufferMemoryRequirements" },
    .{ .name = "vkGetDeviceImageMemoryRequirements" },
    .{ .name = "vkCreateImageView" },
    .{ .name = "vkDestroyImageView" },
    .{ .name = "vkAllocateMemory" },
    .{ .name = "vkFreeMemory" },
    .{ .name = "vkMapMemory" },
    .{ .name = "vkUnmapMemory" },
    .{ .name = "vkInvalidateMappedMemoryRanges" },
    .{ .name = "vkFlushMappedMemoryRanges" },
    .{ .name = "vkCmdUpdateBuffer" },
    .{ .name = "vkCmdCopyBuffer" },
    .{ .name = "vkCmdCopyBufferToImage" },
    .{ .name = "vkCmdDrawIndexed" },
    .{ .name = "vkCmdSetCullMode" },
    .{ .name = "vkCreateQueryPool" },
    .{ .name = "vkDestroyQueryPool" },
    .{ .name = "vkGetQueryPoolResults" },
    .{ .name = "vkCmdResetQueryPool" },
    .{ .name = "vkCmdWriteTimestamp2" },
    .{ .name = "vkCmdSetFrontFace" },
    .{ .name = "vkCmdBindIndexBuffer" },
    .{ .name = "vkCmdPushConstants" },
    .{ .name = "vkCreateDescriptorPool" },
    .{ .name = "vkDestroyDescriptorPool" },
    .{ .name = "vkCreateDescriptorSetLayout" },
    .{ .name = "vkDestroyDescriptorSetLayout" },
    .{ .name = "vkAllocateDescriptorSets" },
    .{ .name = "vkUpdateDescriptorSets" },
    .{ .name = "vkCmdBindDescriptorSets" },
    .{ .name = "vkCreateSampler" },
    .{ .name = "vkDestroySampler" },
    .{ .name = "vkCmdPipelineBarrier2" },
    .{ .name = "vkCmdBeginRendering" },
    .{ .name = "vkCmdEndRendering" },
    .{ .name = "vkCmdCopyImageToBuffer" },
    .{ .name = "vkSetDebugUtilsObjectNameEXT", .debug = true },
    .{ .name = "vkCmdBeginDebugUtilsLabelEXT", .debug = true },
    .{ .name = "vkCmdEndDebugUtilsLabelEXT", .debug = true },
    .{ .name = "vkGetAccelerationStructureBuildSizesKHR", .rt = true },
    .{ .name = "vkCreateAccelerationStructureKHR", .rt = true },
    .{ .name = "vkDestroyAccelerationStructureKHR", .rt = true },
    .{ .name = "vkGetAccelerationStructureDeviceAddressKHR", .rt = true },
    .{ .name = "vkCmdBuildAccelerationStructuresKHR", .rt = true },
});

fn Pfn(comptime name: [:0]const u8) type {
    return @field(vk, "PFN_" ++ name);
}

fn Dispatch(comptime functions: []const Function) type {
    var names: [functions.len][]const u8 = undefined;
    var types: [functions.len]type = undefined;
    var attrs: [functions.len]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    for (functions, 0..) |function, index| {
        names[index] = function.name;
        const P = Pfn(function.name);
        types[index] = if (function.debug or function.wsi or function.rt) P else @typeInfo(P).optional.child;
    }
    const Table = @Struct(.auto, null, &names, &types, &attrs);
    return struct {
        pub fn load(resolve: anytype, handle: anytype, debug: bool, wsi: bool, rt: bool) !Table {
            var table: Table = undefined;
            inline for (functions) |function| {
                @field(table, function.name) = if ((function.debug and !debug) or (function.wsi and !wsi) or (function.rt and !rt))
                    null
                else
                    try require(function.name, resolve, handle);
            }
            return table;
        }

        pub const Type = Table;
    };
}

pub fn require(comptime name: [:0]const u8, resolve: anytype, handle: anytype) !@typeInfo(Pfn(name)).optional.child {
    const address = resolve(handle, name) orelse {
        log.write(.err, .vulkan, .{ .event = .missing_function, .name = name });
        return error.VulkanFunctionUnavailable;
    };
    return @ptrCast(address);
}

pub const Loader = struct {
    library: platform.library.Library,
    resolve: @typeInfo(vk.PFN_vkGetInstanceProcAddr).optional.child,
    global: Global.Type,

    pub fn open() !Loader {
        const library = try platform.library.Library.openSystem("vulkan-1.dll");
        errdefer library.close();
        const resolve = try require("vkGetInstanceProcAddr", platform.library.Library.symbol, library);
        return .{
            .library = library,
            .resolve = resolve,
            .global = try Global.load(resolve, @as(vk.VkInstance, null), false, false, false),
        };
    }
};

pub fn check(result: vk.VkResult, comptime operation: []const u8) !void {
    if (result == vk.VK_SUCCESS) return;
    log.write(.err, .vulkan, .{ .event = .call_failed, .operation = operation, .result = result });
    return error.VulkanCallFailed;
}

/// Enumerations returning VK_INCOMPLETE can grow between the count and data calls.
pub fn enumerate(
    comptime T: type,
    arena: *Arena,
    comptime operation: [:0]const u8,
    function: anytype,
    args: anytype,
) ![]T {
    const mark = arena.mark();
    errdefer arena.resetTo(mark);
    while (true) {
        var count: u32 = 0;
        try check(@call(.auto, function, args ++ .{ &count, @as([*c]T, null) }), operation);
        if (count == 0) return &.{};
        const values = try arena.allocSlice(T, count);
        const result = @call(.auto, function, args ++ .{ &count, values.ptr });
        if (result != vk.VK_INCOMPLETE) {
            try check(result, operation);
            return values[0..count];
        }
        arena.resetTo(mark);
    }
}
