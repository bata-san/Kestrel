const std = @import("std");
const rhi = @import("rhi");
const renderer = @import("renderer");
const log = @import("core").log;

pub const extent: rhi.Extent2D = .{ .width = 256, .height = 256 };
pub const pixel_count = extent.width * extent.height;
pub const pixel_size = 4;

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

    fn frameTarget(self: Target) renderer.FrameTarget {
        return .{
            .image = .{ .texture = self.texture, .view = self.view },
            .format = .rgba8_unorm,
            .extent = extent,
            .initial = if (self.rendered) .after(.color_output) else .{},
        };
    }

    fn draw(self: *Target, pass: *const renderer.Scene, graph: *renderer.FrameGraph, waits: []const rhi.SubmitWait) !u64 {
        const value = try submit(graph, pass, self.frameTarget(), waits);
        self.rendered = true;
        return value;
    }
};

fn submit(graph: *renderer.FrameGraph, pass: ?*const renderer.Scene, target: renderer.FrameTarget, waits: []const rhi.SubmitWait) !u64 {
    try graph.build(pass, target);
    try rhi.beginFrame();
    defer rhi.endFrame();
    const cmd = try rhi.beginCommands(.graphics, 0);
    try graph.graph.execute(cmd);
    try rhi.endCommands(cmd);
    const value = try rhi.submit(.graphics, &.{cmd}, waits);
    graph.graph.submitted();
    return value;
}

pub const Offscreen = struct {
    targets: [rhi.frames_in_flight]Target,
    next: u32 = 0,
    last: ?u32 = null,

    pub fn init() !Offscreen {
        var pass: Offscreen = undefined;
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

    pub fn prepare(self: *const Offscreen, pass: *const renderer.Scene, graph: *renderer.FrameGraph) !void {
        try graph.build(pass, self.targets[self.next].frameTarget());
    }

    pub fn draw(self: *Offscreen, pass: *const renderer.Scene, graph: *renderer.FrameGraph) !void {
        _ = try self.targets[self.next].draw(pass, graph, &.{});
        self.last = self.next;
        self.next = (self.next + 1) % rhi.frames_in_flight;
    }

    /// Capture once after drawing is finished, leaving the last target in transfer layout.
    pub fn readback(self: *const Offscreen, pixels: []u8, paranoid: bool) !void {
        if (pixels.len != pixel_count * pixel_size) return error.InvalidReadbackSize;
        const target = self.targets[self.last orelse return error.NoScreenshotFrame];
        const staging = try rhi.createBuffer(.{
            .size = pixels.len,
            .usage = .{ .transfer_dst = true },
            .memory = .readback,
            .name = "Headless readback buffer",
        });
        errdefer rhi.destroyBuffer(staging) catch {};
        var graph: renderer.FrameGraph = .{};
        graph.graph.paranoid = paranoid;
        var frame = target.frameTarget();
        frame.staging = staging;
        const value = try submit(&graph, null, frame, &.{});
        try rhi.waitValue(.graphics, value);
        try rhi.readBuffer(staging, pixels);
        try rhi.destroyBuffer(staging);
    }

    pub fn retire(self: Offscreen) !void {
        for (self.targets) |target| try target.retire();
    }
};

pub fn verifyPixels(pixels: []const u8) ![64]u8 {
    const Point = struct { x: u32, y: u32, rgba: [4]u8 };
    for ([_]Point{
        .{ .x = 128, .y = 128, .rgba = .{ 255, 128, 0, 255 } },
        .{ .x = 32, .y = 32, .rgba = .{ 0, 0, 0, 255 } },
    }) |point| {
        const offset = (point.y * extent.width + point.x) * pixel_size;
        const actual = pixels[offset..][0..pixel_size];
        if (!std.mem.eql(u8, actual, &point.rgba)) {
            log.write(.err, .app, .{ .event = .unexpected_triangle_pixel, .x = point.x, .y = point.y, .expected_rgba = std.mem.readInt(u32, &point.rgba, .big), .actual_rgba = std.mem.readInt(u32, actual, .big) });
            return error.UnexpectedTrianglePixel;
        }
    }
    return pixelHash(pixels);
}

pub fn pixelHash(pixels: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pixels, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn verifyDeferredDestruction(pass: *const renderer.Scene) !void {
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
    var graph: renderer.FrameGraph = .{};
    const pending = try target.draw(pass, &graph, &.{.{ .semaphore = gate, .value = 1 }});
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

pub fn verifyBindingRetirement() !void {
    try rhi.waitIdle();
    if (try rhi.collectDestructions() != 0) return error.CompletedObjectsNotDestroyed;
    const buffer = try rhi.createBuffer(.{
        .size = 256,
        .usage = .{ .storage = true },
        .name = "GPU test bindless storage buffer",
    });
    const old_slot = try rhi.registerStorageBuffer(buffer);
    const old_index = try rhi.bindingIndex(old_slot);
    const gate = try rhi.createSemaphore("GPU test bindless retirement gate", 0);
    var blocked = false;
    errdefer if (blocked) rhi.signalSemaphore(gate, 1) catch {};
    const pending = submitted: {
        try rhi.beginFrame();
        defer rhi.endFrame();
        break :submitted try rhi.submit(.graphics, &.{}, &.{.{ .semaphore = gate, .value = 1 }});
    };
    blocked = true;
    if (rhi.destroyBuffer(buffer)) |_| {
        return error.BoundBufferWasDestroyed;
    } else |err| {
        if (err != error.BufferHasLiveBindings) return err;
    }
    try rhi.retireBinding(old_slot);
    if (try rhi.collectDestructions() != 1) return error.UnexpectedPendingDestructionCount;
    try rhi.signalSemaphore(gate, 1);
    blocked = false;
    try rhi.waitValue(.graphics, pending);
    if (try rhi.collectDestructions() != 0) return error.CompletedObjectsNotDestroyed;

    const new_slot = try rhi.registerStorageBuffer(buffer);
    if (old_slot == new_slot or try rhi.bindingIndex(new_slot) != old_index) return error.BindingSlotNotRecycled;
    if (rhi.bindingIndex(old_slot)) |_| {
        return error.StaleBindingWasAccepted;
    } else |err| {
        if (err != error.InvalidBinding) return err;
    }
    try rhi.retireBinding(new_slot);
    try rhi.destroyBuffer(buffer);
    try rhi.destroySemaphore(gate);
}
