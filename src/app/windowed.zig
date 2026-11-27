const std = @import("std");
const rhi = @import("rhi");
const ClientSize = @import("platform").window.ClientSize;
const renderer = @import("renderer");
const png = @import("png.zig");

const Capture = extern struct {
    buffer: rhi.Buffer,
    extent: rhi.Extent2D,
    value: u64,
};

pub const Windowed = struct {
    staging: rhi.Buffer = .none,
    staging_size: u64 = 0,
    last: ?Capture = null,

    pub fn configure(self: *Windowed, size: ClientSize, mode: rhi.PresentMode, capture: bool) !?rhi.Extent2D {
        const extent = (try rhi.configureSwapchain(.{ .width = size.width, .height = size.height }, mode)) orelse return null;
        if (capture) try self.ensureStaging(extent);
        return extent;
    }

    fn ensureStaging(self: *Windowed, extent: rhi.Extent2D) !void {
        const size = byteCount(extent);
        if (size <= self.staging_size) return;
        const buffer = try rhi.createBuffer(.{
            .size = size,
            .usage = .{ .transfer_dst = true },
            .memory = .readback,
            .name = "Window screenshot buffer",
        });
        errdefer rhi.destroyBuffer(buffer) catch {};
        if (self.staging.bits != rhi.Buffer.none.bits and !self.isLast(self.staging))
            try rhi.destroyBuffer(self.staging);
        self.staging = buffer;
        self.staging_size = size;
    }

    pub fn draw(self: *Windowed, pass: *const renderer.Scene, graph: *renderer.FrameGraph, extent: rhi.Extent2D, format: rhi.Format) !bool {
        const result = (try self.drawFrame(pass, graph, extent, format)) orelse return false;
        if (self.staging.bits != rhi.Buffer.none.bits) {
            if (self.last) |last| {
                if (last.buffer.bits != self.staging.bits) try rhi.destroyBuffer(last.buffer);
            }
            self.last = .{ .buffer = self.staging, .extent = extent, .value = result.value };
        }
        return result.presented;
    }

    pub fn prepare(self: *const Windowed, pass: *const renderer.Scene, graph: *renderer.FrameGraph, extent: rhi.Extent2D, format: rhi.Format) !void {
        const capture = self.staging.bits != rhi.Buffer.none.bits;
        try graph.build(pass, .{
            .image = .{},
            .format = format,
            .extent = extent,
            .initial = .acquired(),
            .staging = if (capture) self.staging else null,
            .staging_reused = capture and self.isLast(self.staging),
            .present = true,
        });
    }

    fn drawFrame(self: *const Windowed, pass: *const renderer.Scene, graph: *renderer.FrameGraph, extent: rhi.Extent2D, format: rhi.Format) !?rhi.Presentation {
        try self.prepare(pass, graph, extent, format);
        try rhi.beginFrame();
        defer rhi.endFrame();
        const image = (try rhi.acquireSwapchainImage()) orelse return null;
        try graph.bindColor(.{ .texture = image.texture, .view = image.view });
        const cmd = try rhi.beginCommands(.graphics, 0);
        try graph.graph.execute(cmd);
        try rhi.endCommands(cmd);
        const result = try rhi.submitAndPresent(cmd);
        graph.graph.submitted();
        return result;
    }

    pub fn writeScreenshot(self: Windowed, allocator: std.mem.Allocator, path: []const u8, format: rhi.Format) !void {
        const last = self.last orelse return error.NoScreenshotFrame;
        const pixels = try allocator.alloc(u8, @intCast(byteCount(last.extent)));
        defer allocator.free(pixels);
        try rhi.waitValue(.graphics, last.value);
        try rhi.readBuffer(last.buffer, pixels);
        if (format == .bgra8_srgb or format == .bgra8_unorm) {
            var offset: usize = 0;
            while (offset < pixels.len) : (offset += 4)
                std.mem.swap(u8, &pixels[offset], &pixels[offset + 2]);
        }
        try png.write(path, last.extent.width, last.extent.height, pixels);
    }

    pub fn retire(self: Windowed) !void {
        if (self.staging.bits != rhi.Buffer.none.bits) try rhi.destroyBuffer(self.staging);
        if (self.last) |last| {
            if (last.buffer.bits != self.staging.bits) try rhi.destroyBuffer(last.buffer);
        }
    }

    fn isLast(self: Windowed, buffer: rhi.Buffer) bool {
        const last = self.last orelse return false;
        return last.buffer.bits == buffer.bits;
    }
};

fn byteCount(extent: rhi.Extent2D) u64 {
    return @as(u64, extent.width) * extent.height * 4;
}
