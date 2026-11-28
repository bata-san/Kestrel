const std = @import("std");
const core = @import("core");
const log = core.log;
const vk = @import("vulkan_c");
const loader = @import("vk/loader.zig");

const validation_layer = "VK_LAYER_KHRONOS_validation";

// GPU-assisted validation reports its own configuration and adjusted limits as warnings.
const informational_warning_ids = [_][]const u8{ "VALIDATION-SETTINGS", "WARNING-Setting-Limit-Adjusted" };

pub const ValidationCounts = extern struct {
    errors: u32,
    warnings: u32,
    info: u32,
};

pub const Validation = struct {
    errors: u32 = 0,
    warnings: u32 = 0,
    info: u32 = 0,

    pub fn counts(self: *const Validation) ValidationCounts {
        return .{
            .errors = @atomicLoad(u32, &self.errors, .monotonic),
            .warnings = @atomicLoad(u32, &self.warnings, .monotonic),
            .info = @atomicLoad(u32, &self.info, .monotonic),
        };
    }
};

pub const Instance = struct {
    handle: vk.VkInstance,
    dispatch: loader.Instance.Type,
    messenger: vk.VkDebugUtilsMessengerEXT = null,
    debug_utils: bool,
    sync_validation: bool,

    pub fn create(
        dll: loader.Loader,
        scratch: *core.memory.Arena,
        windowed: bool,
        validation: ?*Validation,
        shader_debug_printf: bool,
    ) !Instance {
        const mark = scratch.mark();
        defer scratch.resetTo(mark);
        var version: u32 = 0;
        try loader.check(dll.global.vkEnumerateInstanceVersion(&version), "vkEnumerateInstanceVersion");
        if (version < loader.api_version or version >> 29 != 0) {
            log.write(.err, .vulkan, .{ .event = .unsupported_loader_version, .api_version = version, .required = "Vulkan 1.3" });
            return error.VulkanVersionUnavailable;
        }

        const available = try extensions(dll.global, scratch, null);
        var enabled: [4][*:0]const u8 = undefined;
        var count: u32 = 0;
        if (windowed) {
            for ([_][:0]const u8{ vk.VK_KHR_SURFACE_EXTENSION_NAME, vk.VK_KHR_WIN32_SURFACE_EXTENSION_NAME }) |name| {
                try requireExtension(available, name);
                enabled[count] = name;
                count += 1;
            }
        }

        var debug_utils = hasExtension(available, vk.VK_EXT_DEBUG_UTILS_EXTENSION_NAME);
        var debug: vk.VkDebugUtilsMessengerCreateInfoEXT = undefined;
        const setting_enabled: vk.VkBool32 = vk.VK_TRUE;
        const layer_settings = [_]vk.VkLayerSettingEXT{
            .{
                .pLayerName = validation_layer,
                .pSettingName = "validate_sync",
                .type = vk.VK_LAYER_SETTING_TYPE_BOOL32_EXT,
                .valueCount = 1,
                .pValues = &setting_enabled,
            },
            .{
                .pLayerName = validation_layer,
                .pSettingName = "printf_enable",
                .type = vk.VK_LAYER_SETTING_TYPE_BOOL32_EXT,
                .valueCount = 1,
                .pValues = &setting_enabled,
            },
        };
        var settings: vk.VkLayerSettingsCreateInfoEXT = .{
            .sType = vk.VK_STRUCTURE_TYPE_LAYER_SETTINGS_CREATE_INFO_EXT,
            .settingCount = if (shader_debug_printf) 2 else 1,
            .pSettings = &layer_settings,
        };
        const sync_feature: vk.VkValidationFeatureEnableEXT = vk.VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT;
        var features: vk.VkValidationFeaturesEXT = .{
            .sType = vk.VK_STRUCTURE_TYPE_VALIDATION_FEATURES_EXT,
            .enabledValidationFeatureCount = 1,
            .pEnabledValidationFeatures = &sync_feature,
        };
        var sync_validation = false;
        var next: ?*const anyopaque = null;
        const layers = [_][*:0]const u8{validation_layer};
        if (validation) |counters| {
            const available_layers = try loader.enumerate(vk.VkLayerProperties, scratch, "vkEnumerateInstanceLayerProperties", dll.global.vkEnumerateInstanceLayerProperties, .{});
            for (available_layers) |layer| {
                if (std.mem.eql(u8, std.mem.sliceTo(&layer.layerName, 0), validation_layer)) break;
            } else {
                log.write(.err, .vulkan, .{ .event = .missing_layer, .name = validation_layer });
                return error.VulkanValidationLayerUnavailable;
            }
            const layer_extensions = try extensions(dll.global, scratch, validation_layer);
            if (!hasExtension(layer_extensions, vk.VK_EXT_DEBUG_UTILS_EXTENSION_NAME))
                try requireExtension(available, vk.VK_EXT_DEBUG_UTILS_EXTENSION_NAME);
            debug_utils = true;

            debug = .{
                .sType = vk.VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
                .messageSeverity = @as(u32, vk.VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT | vk.VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT) |
                    (if (shader_debug_printf) @as(u32, vk.VK_DEBUG_UTILS_MESSAGE_SEVERITY_INFO_BIT_EXT) else 0),
                .messageType = vk.VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT | vk.VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT | vk.VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT,
                .pfnUserCallback = validationCallback,
                .pUserData = counters,
            };
            next = &debug;
            if (hasExtension(layer_extensions, vk.VK_EXT_LAYER_SETTINGS_EXTENSION_NAME)) {
                enabled[count] = vk.VK_EXT_LAYER_SETTINGS_EXTENSION_NAME;
                count += 1;
                settings.pNext = next;
                next = &settings;
                sync_validation = true;
            } else if (shader_debug_printf) {
                return error.ShaderDebugPrintfLayerSettingsUnavailable;
            } else if (hasExtension(layer_extensions, vk.VK_EXT_VALIDATION_FEATURES_EXTENSION_NAME)) {
                enabled[count] = vk.VK_EXT_VALIDATION_FEATURES_EXTENSION_NAME;
                count += 1;
                features.pNext = next;
                next = &features;
                sync_validation = true;
            }
            if (sync_validation) {
                log.write(.info, .vulkan, .{ .event = .synchronization_validation_enabled });
            } else {
                log.write(.warn, .vulkan, .{ .event = .synchronization_validation_unavailable });
            }
        }

        if (debug_utils) {
            enabled[count] = vk.VK_EXT_DEBUG_UTILS_EXTENSION_NAME;
            count += 1;
        }

        const app: vk.VkApplicationInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_APPLICATION_INFO,
            .pApplicationName = "Kestrel",
            .apiVersion = loader.api_version,
        };
        const info: vk.VkInstanceCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
            .pNext = next,
            .pApplicationInfo = &app,
            .enabledLayerCount = if (validation != null) 1 else 0,
            .ppEnabledLayerNames = if (validation != null) &layers else null,
            .enabledExtensionCount = count,
            .ppEnabledExtensionNames = if (count != 0) &enabled else null,
        };
        var handle: vk.VkInstance = null;
        try loader.check(dll.global.vkCreateInstance(&info, null, &handle), "vkCreateInstance");
        const destroy_instance = try loader.require("vkDestroyInstance", dll.resolve, handle);
        errdefer destroy_instance(handle, null);
        const dispatch = try loader.Instance.load(dll.resolve, handle, validation != null, windowed, false);

        var instance: Instance = .{ .handle = handle, .dispatch = dispatch, .debug_utils = debug_utils, .sync_validation = sync_validation };
        if (validation != null) {
            const create_messenger = dispatch.vkCreateDebugUtilsMessengerEXT orelse return error.VulkanFunctionUnavailable;
            if (dispatch.vkDestroyDebugUtilsMessengerEXT == null) return error.VulkanFunctionUnavailable;
            try loader.check(create_messenger(handle, &debug, null, &instance.messenger), "vkCreateDebugUtilsMessengerEXT");
        }
        return instance;
    }

    pub fn destroy(self: Instance) void {
        if (self.dispatch.vkDestroyDebugUtilsMessengerEXT) |destroy_messenger|
            destroy_messenger(self.handle, self.messenger, null);
        self.dispatch.vkDestroyInstance(self.handle, null);
    }
};

fn extensions(global: loader.Global.Type, scratch: *core.memory.Arena, layer: ?[*:0]const u8) ![]vk.VkExtensionProperties {
    return loader.enumerate(vk.VkExtensionProperties, scratch, "vkEnumerateInstanceExtensionProperties", global.vkEnumerateInstanceExtensionProperties, .{layer});
}

pub fn hasExtension(available: []const vk.VkExtensionProperties, name: []const u8) bool {
    for (available) |property| {
        if (std.mem.eql(u8, std.mem.sliceTo(&property.extensionName, 0), name)) return true;
    }
    return false;
}

fn requireExtension(available: []const vk.VkExtensionProperties, name: []const u8) !void {
    if (hasExtension(available, name)) return;
    log.write(.err, .vulkan, .{ .event = .missing_instance_extension, .name = name });
    return error.VulkanInstanceExtensionUnavailable;
}

fn validationCallback(
    severity: vk.VkDebugUtilsMessageSeverityFlagBitsEXT,
    _: vk.VkDebugUtilsMessageTypeFlagsEXT,
    data: [*c]const vk.VkDebugUtilsMessengerCallbackDataEXT,
    user_data: ?*anyopaque,
) callconv(.winapi) vk.VkBool32 {
    const counters: *Validation = @ptrCast(@alignCast(user_data.?));
    const id = text(data.*.pMessageIdName);
    const message = text(data.*.pMessage);
    const fields = .{ .event = .validation_message, .id = id[0..@min(id.len, 128)], .message = message[0..@min(message.len, 768)] };
    if (severity == vk.VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT) {
        _ = @atomicRmw(u32, &counters.errors, .Add, 1, .monotonic);
        log.write(.err, .vulkan, fields);
    } else if (severity == vk.VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT) {
        for (informational_warning_ids) |allowed| {
            if (std.mem.eql(u8, allowed, id)) {
                _ = @atomicRmw(u32, &counters.info, .Add, 1, .monotonic);
                log.write(.info, .vulkan, fields);
                return vk.VK_FALSE;
            }
        }
        _ = @atomicRmw(u32, &counters.warnings, .Add, 1, .monotonic);
        log.write(.warn, .vulkan, fields);
    } else if (std.mem.find(u8, id, "DEBUG-PRINTF") != null or std.mem.find(u8, id, "DebugPrintf") != null) {
        _ = @atomicRmw(u32, &counters.info, .Add, 1, .monotonic);
        log.write(.info, .vulkan, .{ .event = .shader_debug_printf, .message = fields.message });
    }
    return vk.VK_FALSE;
}

fn text(value: [*c]const u8) []const u8 {
    return if (value == null) "" else std.mem.span(@as([*:0]const u8, @ptrCast(value)));
}
