const std = @import("std");
const rhi = @import("rhi");

pub const extent: rhi.Extent2D = .{ .width = 256, .height = 256 };
pub const pixel_count = extent.width * extent.height;
pub const pixel_size = 4;
const clear = [4]f32{ 1, 128.0 / 255.0, 0, 1 };
const color_write: rhi.Scope = .{ .stages = rhi.Stage.color_output, .access = rhi.Access.color_write };
const copy_read: rhi.Scope = .{ .stages = rhi.Stage.copy, .access = rhi.Access.transfer_read };
const copy_write: rhi.Scope = .{ .stages = rhi.Stage.copy, .access = rhi.Access.transfer_write };
const host_read: rhi.Scope = .{ .stages = rhi.Stage.host, .access = rhi.Access.host_read };

const Target = extern struct {
    texture: rhi.Texture,
    view: rhi.TextureView,
    rendered: bool = false,

    fn init(name: [*:0]const u8) !Target {
        const texture = try rhi.createTexture(.{
            .width = extent.width,
            .height = extent.height,
            .format = .rgba8_unorm,
            .usage = .{ .color_attachment = true, .transfer_src = true },
            .name = name,
        });
        errdefer rhi.destroyTexture(texture) catch {};
        const view = try rhi.createTextureView(.{ .texture = texture, .name = name });
        return .{ .texture = texture, .view = view };
    }

    fn retire(self: Target) !void {
        try rhi.destroyTextureView(self.view);
        try rhi.destroyTexture(self.texture);
    }

    fn draw(self: *Target, waits: []const rhi.SubmitWait) !u64 {
        try rhi.beginFrame();
        defer rhi.endFrame();
        const cmd = try rhi.beginCommands(.graphics, 0);
        try rhi.beginLabel(cmd, "Offscreen clear");
        try rhi.pipelineBarrier(cmd, &.{}, &.{}, &.{.{
            .texture = self.texture,
            .src = if (self.rendered) color_write else .{},
            .dst = color_write,
            .old_layout = if (self.rendered) .color_attachment else .undefined,
            .new_layout = .color_attachment,
        }});
        try rhi.beginRendering(cmd, extent, .{ .view = self.view, .layout = .color_attachment, .clear = clear });
        try rhi.endRendering(cmd);
        try rhi.endLabel(cmd);
        try rhi.endCommands(cmd);
        const value = try rhi.submit(.graphics, &.{cmd}, waits);
        self.rendered = true;
        return value;
    }

    fn copyTo(self: Target, staging: rhi.Buffer) !u64 {
        try rhi.beginFrame();
        defer rhi.endFrame();
        const cmd = try rhi.beginCommands(.graphics, 0);
        try rhi.beginLabel(cmd, "Offscreen readback");
        try rhi.pipelineBarrier(cmd, &.{}, &.{}, &.{.{
            .texture = self.texture,
            .src = color_write,
            .dst = copy_read,
            .old_layout = .color_attachment,
            .new_layout = .transfer_src,
        }});
        try rhi.copyTextureToBuffer(cmd, self.texture, .transfer_src, staging, extent);
        try rhi.pipelineBarrier(cmd, &.{}, &.{.{
            .buffer = staging,
            .src = copy_write,
            .dst = host_read,
        }}, &.{});
        try rhi.endLabel(cmd);
        try rhi.endCommands(cmd);
        return rhi.submit(.graphics, &.{cmd}, &.{});
    }
};

pub const ClearPass = struct {
    targets: [rhi.frames_in_flight]Target,
    next: u32 = 0,
    last: ?u32 = null,

    pub fn init() !ClearPass {
        var pass: ClearPass = undefined;
        pass.next = 0;
        pass.last = null;
        var initialized: usize = 0;
        errdefer for (pass.targets[0..initialized]) |target| target.retire() catch {};
        for (&pass.targets, 0..) |*target, index| {
            var name: [64]u8 = undefined;
            target.* = try Target.init(try std.fmt.bufPrintZ(&name, "Headless color target {d}", .{index}));
            initialized += 1;
        }
        return pass;
    }

    pub fn draw(self: *ClearPass) !void {
        _ = try self.targets[self.next].draw(&.{});
        self.last = self.next;
        self.next = (self.next + 1) % rhi.frames_in_flight;
    }

    /// Capture once after drawing is finished, leaving the last target in transfer layout.
    pub fn readback(self: *const ClearPass, pixels: []u8) !void {
        if (pixels.len != pixel_count * pixel_size) return error.InvalidReadbackSize;
        const target = self.targets[self.last orelse return error.NoScreenshotFrame];
        const staging = try rhi.createBuffer(.{
            .size = pixels.len,
            .usage = .{ .transfer_dst = true },
            .memory = .readback,
            .name = "Headless readback buffer",
        });
        errdefer rhi.destroyBuffer(staging) catch {};
        const value = try target.copyTo(staging);
        try rhi.waitValue(.graphics, value);
        try rhi.readBuffer(staging, pixels);
        try rhi.destroyBuffer(staging);
    }

    pub fn retire(self: ClearPass) !void {
        for (self.targets) |target| try target.retire();
    }
};

pub fn verifyPixels(pixels: []const u8) !void {
    for (0..pixel_count) |index| {
        const pixel = pixels[index * pixel_size ..][0..pixel_size];
        if (!std.mem.eql(u8, pixel, &.{ 255, 128, 0, 255 })) {
            @import("core").log.write(.err, .app, .{
                .event = .unexpected_clear_pixel,
                .x = index % extent.width,
                .y = index / extent.width,
                .red = pixel[0],
                .green = pixel[1],
                .blue = pixel[2],
                .alpha = pixel[3],
            });
            return error.UnexpectedClearPixel;
        }
    }
}

pub fn verifyDeferredDestruction() !void {
    try rhi.waitIdle();
    if (try rhi.collectDestructions() != 0) return error.CompletedObjectsNotDestroyed;
    const addressable = try rhi.createBuffer(.{
        .size = 256,
        .usage = .{ .storage = true },
        .device_address = true,
        .name = "GPU test addressable buffer",
    });
    if (try rhi.bufferDeviceAddress(addressable) == 0) return error.MissingBufferDeviceAddress;
    try rhi.destroyBuffer(addressable);

    const gate = try rhi.createSemaphore("GPU test retirement gate", 0);
    var blocked = false;
    // Release the queue before app teardown, including on a failed assertion.
    errdefer if (blocked) rhi.signalSemaphore(gate, 1) catch {};
    var target = try Target.init("GPU test pending color target");
    const pending = try target.draw(&.{.{ .semaphore = gate, .value = 1 }});
    blocked = true;
    try target.retire();
    if (try rhi.collectDestructions() != 2) return error.UnexpectedPendingDestructionCount;

    try rhi.signalSemaphore(gate, 1);
    blocked = false;
    try rhi.waitValue(.graphics, pending);
    if (try rhi.collectDestructions() != 0) return error.CompletedObjectsNotDestroyed;
    try rhi.destroySemaphore(gate);
    if (try rhi.collectDestructions() != 0) return error.CompletedObjectsNotDestroyed;
}
