const std = @import("std");
const rhi = @import("rhi");
const platform = @import("platform");
const core = @import("core");
const renderer = @import("renderer");
const log = @import("core").log;

pub const extent: rhi.Extent2D = .{ .width = 256, .height = 256 };
pub const pixel_count = extent.width * extent.height;
pub const pixel_size = 4;

pub fn verifySkyPixels(pixels: []const u8, size: rhi.Extent2D) !void {
    // Average horizontal strips and blocks of rows to suppress the output dither.
    // The change between adjacent slopes is measured in 8-bit luma per pixel.
    const rows = 16;
    const columns = 8;
    if (size.height < rows * 8 or size.width < columns * 8) return error.SkyTestExtentTooSmall;
    const width = size.width / columns;
    var worst: f64 = 0;
    for (0..columns) |column| {
        var first: f64 = 0;
        var previous: f64 = 0;
        var slope: f64 = 0;
        for (1..size.height / rows - 1) |block| {
            var sum: u64 = 0;
            for (block * rows..(block + 1) * rows) |y| {
                for (column * width..(column + 1) * width) |x| {
                    const p = pixels[(y * size.width + x) * pixel_size ..][0..pixel_size];
                    sum += @as(u32, p[0]) * 2126 + @as(u32, p[1]) * 7152 + @as(u32, p[2]) * 722;
                }
            }
            const mean = @as(f64, @floatFromInt(sum)) / (10000 * rows * @as(f64, @floatFromInt(width)));
            if (block == 1) first = mean;
            const next_slope = (mean - previous) / rows;
            if (block > 2) worst = @max(worst, @abs(next_slope - slope));
            slope = next_slope;
            previous = mean;
        }
        if (previous - first < 4) return error.SkyImageMissingGradient;
    }
    log.write(.info, .app, .{ .event = .sky_image_slope, .max_jump = worst });
    if (!(worst < 0.0055)) return error.SkyImageSlopeDiscontinuity;
}

const Target = extern struct {
    texture: rhi.Texture,
    view: rhi.TextureView,
    extent: rhi.Extent2D,
    rendered: bool = false,

    fn init(name: [*:0]const u8, size: rhi.Extent2D) !Target {
        const texture = try rhi.createTexture(.{
            .width = size.width,
            .height = size.height,
            .format = .rgba8_unorm,
            .usage = .{ .color_attachment = true, .transfer_src = true, .sampled = true },
            .name = name,
        });
        errdefer rhi.destroyTexture(texture) catch {};
        const view = try rhi.createTextureView(.{ .texture = texture, .name = name });
        return .{ .texture = texture, .view = view, .extent = size };
    }

    fn retire(self: Target) !void {
        try rhi.destroyTextureView(self.view);
        try rhi.destroyTexture(self.texture);
    }

    fn frameTarget(self: Target) renderer.FrameTarget {
        return .{
            .image = .{ .texture = self.texture, .view = self.view },
            .format = .rgba8_unorm,
            .extent = self.extent,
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

    pub fn init(size: rhi.Extent2D) !Offscreen {
        var pass: Offscreen = undefined;
        pass.next = 0;
        pass.last = null;
        var initialized: usize = 0;
        errdefer for (pass.targets[0..initialized]) |target| target.retire() catch {};
        for (&pass.targets, 0..) |*target, index| {
            var name: [64]u8 = undefined;
            target.* = try Target.init(try std.mem.printSentinel(&name, "Headless color target {d}", .{index}, 0), size);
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
        const target = self.targets[self.last orelse return error.NoScreenshotFrame];
        if (pixels.len != @as(usize, target.extent.width) * target.extent.height * pixel_size) return error.InvalidReadbackSize;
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
    var target = try Target.init("GPU test pending color target", extent);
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

pub fn verifyBcUploads() !void {
    const formats = [_]rhi.Format{ .bc7_srgb, .bc7_unorm, .bc5_unorm };
    var textures: [formats.len]rhi.Texture = @splat(.none);
    defer for (textures) |texture| {
        if (texture.bits != 0) rhi.destroyTexture(texture) catch {};
    };
    for (&textures, formats) |*texture, format| {
        texture.* = try rhi.createTexture(.{
            .width = 9,
            .height = 5,
            .mip_count = 4,
            .format = format,
            .usage = .{ .sampled = true, .transfer_dst = true },
            .name = "GPU test BC mip chain",
        });
    }
    var bc7: [144]u8 = @splat(0);
    for (0..bc7.len / 16) |block| bc7[block * 16] = 0x40; // Mode 6 with zero endpoints.
    const bc5: [144]u8 = @splat(0);
    try rhi.prepareUpload();
    try rhi.beginFrame();
    defer rhi.endFrame();
    var batch = try rhi.UploadBatch.start();
    errdefer batch.cancel();
    for (textures, formats) |texture, format| {
        try batch.texture(texture, if (format == .bc5_unorm) &bc5 else &bc7, .shader_read);
    }
    const ready = try batch.finish();
    try rhi.waitValue(.graphics, ready);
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

pub fn verifyShaderReload(
    dir: []const u8,
    reload: *renderer.shader_reload.Reload,
    pipelines: *renderer.ShaderPipelines.Handles,
    pass: *renderer.Scene,
    offscreen: *Offscreen,
    graph: *renderer.FrameGraph,
    counting: *core.memory.CountingAllocator,
) !void {
    var pixels: [pixel_count * pixel_size]u8 = undefined;
    try captureReloadPixel(pass, &pixels, .{ 255, 128, 0, 255 });
    var path_buffer: [4096]u8 = undefined;
    const shader = try std.fmt.bufPrint(&path_buffer, "{s}/triangle.slang", .{dir});
    var source_buffer: [8192]u8 = undefined;
    const original = block: {
        const input = try platform.file.File.openRead(shader);
        defer input.close();
        break :block try input.readToEnd(&source_buffer);
    };
    defer {
        if (platform.file.File.create(shader)) |restored| {
            defer restored.close();
            restored.writeAll(original) catch {};
        } else |_| {}
    }
    const old_color = "1.0, 128.0 / 255.0, 0.0, 1.0";
    const new_color = "0.0, 1.0, 0.0, 1.0";
    const offset = std.mem.find(u8, original, old_color) orelse return error.ReloadFixtureColorMissing;
    {
        const changed = try platform.file.File.create(shader);
        defer changed.close();
        try changed.writeAll(original[0..offset]);
        try changed.writeAll(new_color);
        try changed.writeAll(original[offset + old_color.len ..]);
    }
    const baseline_generation = reload.generation;
    const baseline_failures = reload.failures;
    const start = platform.time.now();
    while (reload.generation == baseline_generation) {
        if (reload.failures != baseline_failures) return error.UnexpectedShaderCompileFailure;
        try drawReloadTestFrame(reload, pipelines, pass, offscreen, graph, counting, start);
    }
    try captureReloadPixel(pass, &pixels, .{ 0, 255, 0, 255 });
    const updated_generation = reload.generation;
    {
        const broken = try platform.file.File.create(shader);
        defer broken.close();
        try broken.writeAll("this intentionally fails to compile\n");
    }
    const broken_start = platform.time.now();
    while (reload.failures == baseline_failures) {
        if (reload.generation != updated_generation) return error.BrokenShaderWasApplied;
        try drawReloadTestFrame(reload, pipelines, pass, offscreen, graph, counting, broken_start);
    }
    try captureReloadPixel(pass, &pixels, .{ 0, 255, 0, 255 });
    log.write(.info, .app, .{ .event = .shader_reload_gpu_test_passed });
}

fn captureReloadPixel(pass: *const renderer.Scene, pixels: []u8, expected: [4]u8) !void {
    var target = try Offscreen.init(extent);
    defer target.retire() catch {};
    var graph: renderer.FrameGraph = .{};
    defer graph.retire() catch {};
    try target.draw(pass, &graph);
    try target.readback(pixels, false);
    const center = (128 * extent.width + 128) * pixel_size;
    if (!std.mem.eql(u8, pixels[center..][0..pixel_size], &expected)) {
        log.write(.err, .app, .{
            .event = .unexpected_reload_pixel,
            .expected_rgba = std.mem.readInt(u32, &expected, .big),
            .actual_rgba = std.mem.readInt(u32, pixels[center..][0..4], .big),
        });
        return error.UnexpectedReloadPixel;
    }
}

fn drawReloadTestFrame(
    reload: *renderer.shader_reload.Reload,
    pipelines: *renderer.ShaderPipelines.Handles,
    pass: *renderer.Scene,
    offscreen: *Offscreen,
    graph: *renderer.FrameGraph,
    counting: *core.memory.CountingAllocator,
    start: platform.time.Ticks,
) !void {
    if (platform.time.ticksToNs(platform.time.now() - start) > 15 * std.time.ns_per_s)
        return error.ShaderReloadTimedOut;
    rhi.markMainFrame(true);
    defer rhi.markMainFrame(false);
    const allocations = counting.allocationCount();
    if (try reload.poll(.rgba8_unorm, pipelines)) pass.usePipelines(pipelines.*);
    try offscreen.draw(pass, graph);
    if (counting.allocationCount() != allocations) return error.ShaderReloadFrameAllocated;
    platform.time.sleepPrecise(8 * std.time.ns_per_ms);
}
