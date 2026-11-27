const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const vk = @import("vulkan_c");
const Device = @import("device.zig").Device;
const check = @import("vk/loader.zig").check;

const magic = "KPC1";
const header_size = 48;
const vk_header_size = 32;
const max_size = 16 * 1024 * 1024;

const Identity = struct {
    vendor: u32,
    device: u32,
    driver: u32,
    uuid: [vk.VK_UUID_SIZE]u8,

    fn matches(self: Identity, data: []const u8) bool {
        if (data.len < header_size + vk_header_size or !std.mem.eql(u8, data[0..4], magic)) return false;
        const payload = data[header_size..];
        if (read32(data, 4) != self.driver or read32(data, 8) != payload.len) return false;
        if (read32(payload, 0) != vk_header_size or read32(payload, 4) != vk.VK_PIPELINE_CACHE_HEADER_VERSION_ONE) return false;
        if (read32(payload, 8) != self.vendor or read32(payload, 12) != self.device or
            !std.mem.eql(u8, payload[16..32], &self.uuid)) return false;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});
        return std.mem.eql(u8, data[16..48], &digest);
    }
};

fn read32(data: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], .little);
}

fn writeHeader(data: []u8, driver: u32) void {
    @memcpy(data[0..4], magic);
    std.mem.writeInt(u32, data[4..8], driver, .little);
    std.mem.writeInt(u32, data[8..12], @intCast(data.len - header_size), .little);
    @memset(data[12..16], 0);
    std.crypto.hash.sha2.Sha256.hash(data[header_size..], data[16..48], .{});
}

pub const DiskCache = struct {
    handle: vk.VkPipelineCache = null,
    path: [4096]u8 = undefined,
    path_len: usize = 0,
    loaded: bool = false,

    pub fn init(device: *const Device, arena: *core.memory.Arena) !DiskCache {
        var self: DiskCache = .{};
        var root: [3500]u8 = undefined;
        if (platform.file.environment(std.unicode.utf8ToUtf16LeStringLiteral("LOCALAPPDATA"), &root)) |dir| {
            const path = try std.fmt.bufPrint(&self.path, "{s}/Kestrel/pipeline-cache/{x}-{x}.bin", .{ dir, device.caps.vendor_id, device.caps.device_id });
            self.path_len = path.len;
        } else |_| {}

        const mark = arena.mark();
        defer arena.resetTo(mark);
        var info: vk.VkPipelineCacheCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO };
        if (self.path_len != 0) load: {
            const file = platform.file.File.openRead(self.path[0..self.path_len]) catch break :load;
            defer file.close();
            const data = file.readToEnd(try arena.allocSlice(u8, max_size + header_size)) catch break :load;
            const identity: Identity = .{
                .vendor = device.caps.vendor_id,
                .device = device.caps.device_id,
                .driver = device.caps.driver_version,
                .uuid = device.pipeline_cache_uuid,
            };
            if (!identity.matches(data)) break :load;
            const payload = data[header_size..];
            info.initialDataSize = payload.len;
            info.pInitialData = payload.ptr;
            if (device.dispatch.vkCreatePipelineCache(device.handle, &info, null, &self.handle) == vk.VK_SUCCESS) {
                self.loaded = true;
                return self;
            }
            info.initialDataSize = 0;
            info.pInitialData = null;
            self.handle = null;
        }
        try check(device.dispatch.vkCreatePipelineCache(device.handle, &info, null, &self.handle), "vkCreatePipelineCache");
        return self;
    }

    pub fn deinit(self: *DiskCache, device: *const Device, arena: *core.memory.Arena) void {
        defer device.dispatch.vkDestroyPipelineCache(device.handle, self.handle, null);
        if (self.path_len == 0) return;
        self.save(device, arena) catch |err| {
            core.log.write(.info, .vulkan, .{ .event = .pipeline_cache_save_failed, .reason = err });
        };
    }

    fn save(self: *DiskCache, device: *const Device, arena: *core.memory.Arena) !void {
        var size: usize = 0;
        const query = device.dispatch.vkGetPipelineCacheData;
        try check(query(device.handle, self.handle, &size, null), "vkGetPipelineCacheData");
        if (size < vk_header_size or size > max_size) return;
        const mark = arena.mark();
        defer arena.resetTo(mark);
        const buffer = try arena.allocSlice(u8, header_size + size);
        try check(query(device.handle, self.handle, &size, buffer[header_size..].ptr), "vkGetPipelineCacheData");
        const data = buffer[0 .. header_size + size];
        writeHeader(data, device.caps.driver_version);
        const destination = self.path[0..self.path_len];
        var temporary: [4200]u8 = undefined;
        const path = try std.fmt.bufPrint(&temporary, "{s}.{d}.tmp", .{ destination, platform.file.processId() });
        defer platform.file.delete(path);
        {
            const file = try platform.file.File.create(path);
            defer file.close();
            try file.writeAll(data);
        }
        try platform.file.replace(path, destination);
    }
};

test "pipeline cache rejects invalid identity and corrupt data" {
    const id: Identity = .{ .vendor = 7, .device = 9, .driver = 12, .uuid = @splat(0xAB) };
    var bytes: [header_size + vk_header_size + 1]u8 = @splat(0);
    const payload = bytes[header_size..];
    std.mem.writeInt(u32, payload[0..4], vk_header_size, .little);
    std.mem.writeInt(u32, payload[4..8], vk.VK_PIPELINE_CACHE_HEADER_VERSION_ONE, .little);
    std.mem.writeInt(u32, payload[8..12], id.vendor, .little);
    std.mem.writeInt(u32, payload[12..16], id.device, .little);
    @memcpy(payload[16..32], &id.uuid);
    writeHeader(&bytes, id.driver);
    try std.testing.expect(id.matches(&bytes));
    try std.testing.expect(!id.matches(&.{}));
    try std.testing.expect(!id.matches(bytes[0 .. bytes.len - 1]));
    var other = id;
    other.uuid[0] ^= 1;
    try std.testing.expect(!other.matches(&bytes));
    payload[vk_header_size] ^= 1;
    try std.testing.expect(!id.matches(&bytes));
}
