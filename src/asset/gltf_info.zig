//! `zig build gltf-info -Doptimize=ReleaseFast -- <path.gltf|path.glb> [--no-images] [--no-mips] [--single-thread]`
//! Loads a glTF file and prints scene statistics and the load time breakdown.

const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const asset = @import("asset");

const gltf = asset.gltf;
const Arena = core.memory.Arena;

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    platform.console.write(text);
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    return run(init.args) catch |err| {
        print("gltf-info: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn run(args: std.process.Args) !u8 {
    var arena = try Arena.init(64 << 30);
    defer arena.deinit() catch {};
    var iter = try std.process.Args.Iterator.initAllocator(args, arena.allocator());
    defer iter.deinit();
    _ = iter.skip();
    var path: ?[]const u8 = null;
    var options: gltf.Options = .{};
    var single_thread = false;
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--no-images")) {
            options.load_images = false;
        } else if (std.mem.eql(u8, arg, "--no-mips")) {
            options.generate_mips = false;
        } else if (std.mem.eql(u8, arg, "--single-thread")) {
            single_thread = true;
        } else if (path == null) {
            path = arg;
        } else {
            print("usage: gltf-info <path.gltf|path.glb> [--no-images] [--no-mips] [--single-thread]\n", .{});
            return 2;
        }
    }
    const file = path orelse {
        print("usage: gltf-info <path.gltf|path.glb> [--no-images] [--no-mips] [--single-thread]\n", .{});
        return 2;
    };

    // Images are decoded and mipped on the job system unless --single-thread.
    var scheduler: ?*core.jobs.Scheduler = null;
    if (!single_thread) scheduler = try core.jobs.Scheduler.init(&arena, .{});
    defer if (scheduler) |s| s.deinit();
    options.scheduler = scheduler;
    const threads: u32 = if (scheduler) |s| s.worker_count + 1 else 1;

    const mark = arena.mark();
    const scene = try gltf.loadFile(&arena, file, options);
    const out_bytes = arena.stats().used - mark;

    var vertex_total: u64 = 0;
    for (scene.primitives) |p| vertex_total += p.vertex_count;
    var srgb_images: usize = 0;
    var instanced_triangles: u64 = 0;
    for (scene.images) |img| {
        if (img.color_space == .srgb) srgb_images += 1;
    }
    for (scene.instances) |inst| {
        const mesh = scene.meshes[inst.mesh];
        for (scene.primitives[mesh.first_primitive..][0..mesh.primitive_count]) |p| instanced_triangles += p.index_count / 3;
    }
    var lights = [_]usize{ 0, 0, 0 };
    for (scene.lights) |l| lights[@intFromEnum(l.kind)] += 1;
    const s = scene.stats;
    const t = s.timings;

    print("file          {s} ({d:.2} MiB)\n", .{ file, @as(f64, @floatFromInt(s.file_bytes)) / (1024.0 * 1024.0) });
    print("meshes        {d}\n", .{scene.meshes.len});
    print("primitives    {d} (skipped {d}, generated normals {d}, generated tangents {d})\n", .{ scene.primitives.len, s.skipped_primitives, s.generated_normals, s.generated_tangents });
    print("vertices      {d}\n", .{vertex_total});
    print("triangles     {d} (instanced {d})\n", .{ scene.triangleCount(), instanced_triangles });
    print("materials     {d}\n", .{scene.materials.len});
    print("textures      {d}\n", .{scene.textures.len});
    print("images        {d} (sRGB {d}, linear {d}, unused in file {d}), mips {d}, pixels {d:.1} MiB\n", .{
        scene.images.len,                                              srgb_images, scene.images.len - srgb_images, s.unused_images, scene.mips.len,
        @as(f64, @floatFromInt(scene.pixels.len)) / (1024.0 * 1024.0),
    });
    print("instances     {d}\n", .{scene.instances.len});
    print("cameras       {d}\n", .{scene.cameras.len});
    print("lights        {d} (directional {d}, point {d}, spot {d})\n", .{ scene.lights.len, lights[0], lights[1], lights[2] });
    print("bounds        min ({d:.3}, {d:.3}, {d:.3}) max ({d:.3}, {d:.3}, {d:.3})\n", .{
        scene.bounds.min.x, scene.bounds.min.y, scene.bounds.min.z,
        scene.bounds.max.x, scene.bounds.max.y, scene.bounds.max.z,
    });
    print("output        {d:.1} MiB in the arena\n", .{@as(f64, @floatFromInt(out_bytes)) / (1024.0 * 1024.0)});
    print("time (ms)     total {d:.1} = json {d:.1} + buffers {d:.1} + meshes {d:.1} + image read {d:.1} + images {d:.1} + scene {d:.1}\n", .{
        ms(t.total_ns),         ms(t.json_ns),  ms(t.buffers_ns), ms(t.meshes_ns), ms(t.image_read_ns),
        ms(t.image_process_ns), ms(t.scene_ns),
    });
    print("images (ms)   wall {d:.1} on {d} thread(s); CPU sums: decode {d:.1}, mips {d:.1}\n", .{
        ms(t.image_process_ns), threads, ms(t.image_decode_ns), ms(t.mip_ns),
    });
    return 0;
}
