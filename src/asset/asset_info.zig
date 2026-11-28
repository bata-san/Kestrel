//! `zig build asset-info -Doptimize=fast -- <scene.fbx|.gltf|.glb>... [options]`
//! Loads one or more scenes and prints statistics and the load time breakdown.
//!
//! Options:
//!   --compress bc|none   texture compression (BC7 / BC5) or RGBA8 (default none)
//!   --cache-dir <dir>    cooked texture cache (KTX2); without it nothing is cached
//!   --search-dir <dir>   FBX texture search directory (repeatable)
//!   --max-size <n>       largest texture side (default 2048, 0 = no limit)
//!   --no-images, --no-mips, --single-thread
//!   --bc-quality         compress each mip 0 on one thread and report PSNR and speed
//!   --materials          list every material's texture slots and factors
//!   --dump-fbx           print the raw ufbx view of an FBX file instead of loading it

const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const asset = @import("asset");

const gltf = asset.gltf;
const Arena = core.memory.Arena;

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    platform.console.write(text);
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn mib(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    return run(init.args) catch |err| {
        print("asset-info: {s}\n", .{@errorName(err)});
        return 1;
    };
}

const usage_text =
    \\usage: asset-info <scene.fbx|.gltf|.glb>... [--compress bc|none] [--cache-dir <dir>]
    \\       [--search-dir <dir>]... [--max-size <n>] [--no-images] [--no-mips] [--single-thread] [--materials] [--bc-quality] [--dump-fbx]
    \\
;

fn run(args: std.process.Args) !u8 {
    var arena = try Arena.init(64 << 30);
    defer arena.deinit() catch {};
    var iter = try std.process.Args.Iterator.initAllocator(args, arena.allocator());
    defer iter.deinit();
    _ = iter.skip();
    var paths: std.ArrayList([]const u8) = .empty;
    var search_dirs: std.ArrayList([]const u8) = .empty;
    var options: asset.SceneOptions = .{};
    var dump_fbx = false;
    var list_materials = false;
    var bc_quality = false;
    var single_thread = false;
    const a = arena.allocator();
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--dump-fbx")) {
            dump_fbx = true;
        } else if (std.mem.eql(u8, arg, "--bc-quality")) {
            bc_quality = true;
        } else if (std.mem.eql(u8, arg, "--materials")) {
            list_materials = true;
        } else if (std.mem.eql(u8, arg, "--no-images")) {
            options.load_images = false;
        } else if (std.mem.eql(u8, arg, "--no-mips")) {
            options.generate_mips = false;
        } else if (std.mem.eql(u8, arg, "--single-thread")) {
            single_thread = true;
        } else if (std.mem.eql(u8, arg, "--compress")) {
            const value = iter.next() orelse return usage();
            if (std.mem.eql(u8, value, "bc")) {
                options.compress = .bc;
            } else if (std.mem.eql(u8, value, "none")) {
                options.compress = .none;
            } else return usage();
        } else if (std.mem.eql(u8, arg, "--cache-dir")) {
            options.cache_dir = try a.dupe(u8, iter.next() orelse return usage());
        } else if (std.mem.eql(u8, arg, "--search-dir")) {
            try search_dirs.append(a, try a.dupe(u8, iter.next() orelse return usage()));
        } else if (std.mem.eql(u8, arg, "--max-size")) {
            options.max_texture_size = std.fmt.parseInt(u32, iter.next() orelse return usage(), 10) catch return usage();
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return usage();
        } else {
            try paths.append(a, try a.dupe(u8, arg));
        }
    }
    if (paths.items.len == 0) return usage();
    options.texture_search_dirs = search_dirs.items;
    // The quality check compresses the RGBA8 mip 0 itself.
    if (bc_quality) options.compress = .none;

    if (dump_fbx) {
        for (paths.items) |file| {
            const handle = try platform.file.File.openRead(file);
            defer handle.close();
            const bytes = try arena.allocSlice(u8, @intCast(try handle.size()));
            try handle.readAll(bytes);
            try asset.fbx.dump(file, bytes);
        }
        return 0;
    }

    var scheduler: ?*core.jobs.Scheduler = null;
    if (!single_thread) scheduler = try core.jobs.Scheduler.init(&arena, .{});
    defer if (scheduler) |s| s.deinit();
    options.scheduler = scheduler;
    const threads: u32 = if (scheduler) |s| s.worker_count + 1 else 1;

    var total_ns: u64 = 0;
    var total = Totals{};
    for (paths.items) |file| {
        const mark = arena.mark();
        const scene = try asset.loadScene(&arena, file, options);
        const out_bytes = arena.stats().used - mark;
        total_ns += scene.stats.timings.total_ns;
        report(file, &scene, out_bytes, threads);
        if (list_materials) printMaterials(&scene);
        if (bc_quality) try bcQuality(&arena, &scene);
        total.add(&scene);
    }
    if (paths.items.len > 1) {
        print("\ntotal         meshes {d}, primitives {d}, triangles {d}, materials {d}, textures {d}, images {d}, missing textures {d}\n", .{
            total.meshes, total.primitives, total.triangles, total.materials, total.textures, total.images, total.missing,
        });
        print("total         pixels {d:.1} MiB, load {d:.1} ms\n", .{ mib(total.pixel_bytes), ms(total_ns) });
    }
    return 0;
}

const Totals = struct {
    meshes: u64 = 0,
    primitives: u64 = 0,
    triangles: u64 = 0,
    materials: u64 = 0,
    textures: u64 = 0,
    images: u64 = 0,
    missing: u64 = 0,
    pixel_bytes: u64 = 0,

    fn add(self: *Totals, scene: *const gltf.Scene) void {
        self.meshes += scene.meshes.len;
        self.primitives += scene.primitives.len;
        self.triangles += scene.triangleCount();
        self.materials += scene.materials.len;
        self.textures += scene.textures.len;
        self.images += scene.images.len;
        self.missing += scene.stats.missing_textures.len;
        self.pixel_bytes += scene.pixels.len;
    }
};

fn report(file: []const u8, scene: *const gltf.Scene, out_bytes: u64, threads: u32) void {
    var vertex_total: u64 = 0;
    for (scene.primitives) |p| vertex_total += p.vertex_count;
    var instanced_triangles: u64 = 0;
    for (scene.instances) |inst| {
        const mesh = scene.meshes[inst.mesh];
        for (scene.primitives[mesh.first_primitive..][0..mesh.primitive_count]) |p| instanced_triangles += p.index_count / 3;
    }
    var format_count = [_]u64{ 0, 0, 0 };
    var format_bytes = [_]u64{ 0, 0, 0 };
    var srgb_images: usize = 0;
    for (scene.images) |img| {
        format_count[@backingInt(img.format)] += 1;
        format_bytes[@backingInt(img.format)] += img.data_size;
        if (img.color_space == .srgb) srgb_images += 1;
    }
    var lights = [_]usize{ 0, 0, 0 };
    for (scene.lights) |l| lights[@backingInt(l.kind)] += 1;
    const s = scene.stats;
    const t = s.timings;

    print("file          {s} ({d:.2} MiB)\n", .{ file, mib(s.file_bytes) });
    print("meshes        {d}\n", .{scene.meshes.len});
    print("primitives    {d} (skipped {d}, generated normals {d}, generated tangents {d})\n", .{ scene.primitives.len, s.skipped_primitives, s.generated_normals, s.generated_tangents });
    print("vertices      {d}\n", .{vertex_total});
    print("triangles     {d} (instanced {d})\n", .{ scene.triangleCount(), instanced_triangles });
    print("materials     {d}\n", .{scene.materials.len});
    print("textures      {d}\n", .{scene.textures.len});
    print("images        {d} (sRGB {d}, linear {d}), mips {d}, pixels {d:.1} MiB\n", .{
        scene.images.len, srgb_images, scene.images.len - srgb_images, scene.mips.len, mib(scene.pixels.len),
    });
    print("  by format   rgba8 {d} ({d:.1} MiB), bc7 {d} ({d:.1} MiB), bc5 {d} ({d:.1} MiB)\n", .{
        format_count[0], mib(format_bytes[0]), format_count[1], mib(format_bytes[1]), format_count[2], mib(format_bytes[2]),
    });
    print("  sources     {d:.1} MiB encoded; cache hits {d}, misses {d}, rejected {d}\n", .{
        mib(s.image_source_bytes), s.cache_hits, s.cache_misses, s.cache_rejected,
    });
    print("missing tex   {d}\n", .{s.missing_textures.len});
    for (s.missing_textures) |name| print("              {s}\n", .{name});
    print("instances     {d}\n", .{scene.instances.len});
    print("cameras       {d}\n", .{scene.cameras.len});
    print("lights        {d} (directional {d}, point {d}, spot {d})\n", .{ scene.lights.len, lights[0], lights[1], lights[2] });
    print("bounds        min ({d:.3}, {d:.3}, {d:.3}) max ({d:.3}, {d:.3}, {d:.3})\n", .{
        scene.bounds.min.x, scene.bounds.min.y, scene.bounds.min.z,
        scene.bounds.max.x, scene.bounds.max.y, scene.bounds.max.z,
    });
    print("output        {d:.1} MiB in the arena\n", .{mib(out_bytes)});
    print("time (ms)     total {d:.1} = read {d:.1} + parse {d:.1} + materials/json {d:.1} + meshes {d:.1} + image prepare {d:.1} + images {d:.1} + scene {d:.1}\n", .{
        ms(t.total_ns),         ms(t.buffers_ns), ms(t.parse_ns), ms(t.json_ns), ms(t.meshes_ns), ms(t.image_read_ns),
        ms(t.image_process_ns), ms(t.scene_ns),
    });
    print("images (ms)   wall {d:.1} on {d} thread(s); CPU sums: hash {d:.1}, decode {d:.1}, mips {d:.1}, compress {d:.1}, cache read {d:.1}, cache write {d:.1}\n", .{
        ms(t.image_process_ns), threads,             ms(t.image_hash_ns),  ms(t.image_decode_ns), ms(t.mip_ns),
        ms(t.compress_ns),      ms(t.cache_read_ns), ms(t.cache_write_ns),
    });
}

fn slot(scene: *const gltf.Scene, ref: gltf.TextureRef) []const u8 {
    if (ref.texture >= scene.textures.len) return "-";
    const index = scene.textures[ref.texture].image;
    if (index >= scene.images.len) return "-";
    return @tagName(scene.images[index].format);
}

fn printMaterials(scene: *const gltf.Scene) void {
    for (scene.materials, 0..) |m, i| {
        print("material {d:>3}  base {s:<5} mr {s:<5} normal {s:<5} occl {s:<5} emis {s:<5}  color ({d:.2}, {d:.2}, {d:.2}, {d:.2}) metal {d:.2} rough {d:.2} emissive ({d:.2}, {d:.2}, {d:.2}) x{d:.2} alpha {s} {d:.2}{s} transmission {d:.3} ior {d:.3} thickness {d:.3}\n", .{
            i,                                                slot(scene, m.base_color), slot(scene, m.metallic_roughness), slot(scene, m.normal), slot(scene, m.occlusion), slot(scene, m.emissive),
            m.base_color_factor.x,                            m.base_color_factor.y,     m.base_color_factor.z,             m.base_color_factor.w, m.metallic_factor,        m.roughness_factor,
            m.emissive_factor.x,                              m.emissive_factor.y,       m.emissive_factor.z,               m.emissive_strength,   @tagName(m.alpha_mode),   m.alpha_cutoff,
            if (m.double_sided != 0) " double-sided" else "", m.transmission,            m.ior,                             m.thickness,
        });
    }
}

/// Compress every image's mip 0 on one thread (BC7, BC5 for normal maps), decode
/// it back and report PSNR and encoder speed per image kind.
fn bcQuality(arena: *Arena, scene: *const gltf.Scene) !void {
    const bc = asset.image.bc;
    const Acc = struct { images: u32 = 0, texels: u64 = 0, ns: u64 = 0, sq: f64 = 0, samples: f64 = 0, min_psnr: f64 = std.math.inf(f64) };
    var acc = [_]Acc{ .{}, .{}, .{} };
    for (scene.images) |img| {
        const mip = scene.mips[img.first_mip];
        const rgba = scene.pixels[@intCast(mip.offset)..][0..@intCast(mip.size)];
        const format: bc.Format = if (img.kind == .normal) .bc5 else .bc7;
        const channels: []const usize = if (img.kind == .normal) &.{ 0, 1 } else &.{ 0, 1, 2, 3 };
        const mark = arena.mark();
        defer arena.resetTo(mark);
        const blocks = try arena.allocSlice(u8, @intCast(bc.levelBytes(mip.width, mip.height)));
        const decoded = try arena.allocSlice(u8, rgba.len);
        const start = platform.time.now();
        bc.compressLevel(format, rgba, mip.width, mip.height, blocks, .{});
        const ns = platform.time.ticksToNs(platform.time.now() - start);
        try bc.decompressLevel(format, blocks, mip.width, mip.height, decoded);
        var sq: f64 = 0;
        var i: usize = 0;
        while (i < rgba.len) : (i += 4) {
            for (channels) |ch| {
                const d = @as(f64, @floatFromInt(rgba[i + ch])) - @as(f64, @floatFromInt(decoded[i + ch]));
                sq += d * d;
            }
        }
        const samples: f64 = @floatFromInt(rgba.len / 4 * channels.len);
        const a = &acc[@backingInt(img.kind)];
        a.images += 1;
        a.texels += @as(u64, mip.width) * mip.height;
        a.ns += ns;
        a.sq += sq;
        a.samples += samples;
        a.min_psnr = @min(a.min_psnr, psnrOf(sq / samples));
    }
    const names = [_][]const u8{ "sRGB color (BC7, RGBA)", "linear (BC7, RGBA)", "normal (BC5, RG)" };
    for (acc, names) |a, name| {
        if (a.images == 0) continue;
        const seconds = @as(f64, @floatFromInt(a.ns)) / 1e9;
        print("bc quality    {s}: {d} images, mip 0 PSNR {d:.2} dB (worst image {d:.2} dB), {d:.1} Mtexel/s on one thread\n", .{
            name, a.images, psnrOf(a.sq / a.samples), a.min_psnr, @as(f64, @floatFromInt(a.texels)) / 1e6 / seconds,
        });
    }
}

fn psnrOf(mse: f64) f64 {
    if (mse == 0) return std.math.inf(f64);
    return 10.0 * std.math.log10(255.0 * 255.0 / mse);
}

fn usage() u8 {
    print(usage_text, .{});
    return 2;
}
