//! glTF 2.0 loader: .gltf (JSON + external or data: URI buffers and images)
//! and .glb. Produces a flat `types.Scene` in the caller's arena.

const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const schema = @import("schema.zig");
const accessor = @import("accessor.zig");
const geometry = @import("geometry.zig");
const types = @import("types.zig");
const image = @import("../image/root.zig");

const log = core.log;
const builtin = @import("builtin");
const math = core.math;
const time = platform.time;
const Arena = core.memory.Arena;
const Vec2 = math.Vec2;
const Vec3 = math.Vec3;
const Vec4 = math.Vec4;
const Mat3 = math.Mat3;
const Mat4 = math.Mat4;
const Quat = math.Quat;
const Aabb = math.Aabb;
const none = types.none;

pub const Options = struct {
    /// Read, decode and mip the images referenced by materials.
    load_images: bool = true,
    /// Build full mip chains (otherwise only level 0).
    generate_mips: bool = true,
    /// Generate MikkTSpace tangents for primitives without TANGENT.
    generate_tangents: bool = true,
    /// Decode and mip images in parallel on this scheduler (null: on the calling thread).
    scheduler: ?*core.jobs.Scheduler = null,
};

/// Extensions the loader implements. Anything else in `extensionsRequired` is an error.
pub const supported_extensions = [_][]const u8{
    "KHR_texture_transform",
    "KHR_materials_emissive_strength",
    "KHR_lights_punctual",
    "KHR_mesh_quantization",
};

/// Virtual address space reserved for the loader's temporary arenas (committed on demand).
const scratch_reserve: usize = 16 << 30;

/// Load a .gltf or .glb file. External URIs resolve relative to the file's directory.
/// The result and everything it references live in `out`.
pub fn loadFile(out: *Arena, path: []const u8, options: Options) !types.Scene {
    var scratch = try Arena.init(scratch_reserve);
    defer scratch.deinit() catch {};
    const start = time.now();
    const bytes = try readFile(scratch.allocator(), path);
    const read_ns = time.ticksToNs(time.now() - start);
    const base_dir = std.fs.path.dirname(path) orelse ".";
    var scene = try loadWithScratch(out, &scratch, bytes, base_dir, options);
    scene.stats.timings.buffers_ns += read_ns;
    scene.stats.timings.total_ns += read_ns;
    return scene;
}

/// Load from memory. With `base_dir == null` only data: URIs and the GLB
/// binary chunk can be referenced.
pub fn loadMemory(out: *Arena, bytes: []const u8, base_dir: ?[]const u8, options: Options) !types.Scene {
    var scratch = try Arena.init(scratch_reserve);
    defer scratch.deinit() catch {};
    return loadWithScratch(out, &scratch, bytes, base_dir, options);
}

fn loadWithScratch(out: *Arena, scratch: *Arena, bytes: []const u8, base_dir: ?[]const u8, options: Options) !types.Scene {
    var temp = try Arena.init(scratch_reserve);
    defer temp.deinit() catch {};
    var loader: Loader = .{
        .out = out,
        .scratch = scratch,
        .temp = &temp,
        .base_dir = base_dir,
        .options = options,
        .doc = undefined,
        .ctx = undefined,
    };
    const out_mark = out.mark();
    errdefer out.resetTo(out_mark);
    return loader.run(bytes);
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = try platform.file.File.openRead(path);
    defer file.close();
    const size = try file.size();
    if (size > std.math.maxInt(u32)) return error.FileTooLarge;
    const bytes = try allocator.alloc(u8, @intCast(size));
    try file.readAll(bytes);
    return bytes;
}

const Glb = struct { json: []const u8, bin: ?[]const u8 };

const glb_magic: u32 = 0x46546C67; // "glTF"
const chunk_json: u32 = 0x4E4F534A;
const chunk_bin: u32 = 0x004E4942;

fn isGlb(bytes: []const u8) bool {
    return bytes.len >= 4 and std.mem.readInt(u32, bytes[0..4], .little) == glb_magic;
}

fn parseGlb(bytes: []const u8) error{ InvalidGlb, UnsupportedVersion }!Glb {
    if (bytes.len < 20) return error.InvalidGlb;
    const version = std.mem.readInt(u32, bytes[4..8], .little);
    if (version != 2) return error.UnsupportedVersion;
    const length = std.mem.readInt(u32, bytes[8..12], .little);
    if (length > bytes.len or length < 20) return error.InvalidGlb;
    const data = bytes[0..length];
    var offset: usize = 12;
    var json: ?[]const u8 = null;
    var bin: ?[]const u8 = null;
    var chunk_index: usize = 0;
    while (offset < data.len) : (chunk_index += 1) {
        if (data.len - offset < 8) return error.InvalidGlb;
        const chunk_len = std.mem.readInt(u32, data[offset..][0..4], .little);
        const chunk_type = std.mem.readInt(u32, data[offset + 4 ..][0..4], .little);
        offset += 8;
        if (chunk_len > data.len - offset) return error.InvalidGlb;
        const chunk = data[offset..][0..chunk_len];
        offset += chunk_len;
        if (chunk_index == 0) {
            if (chunk_type != chunk_json) return error.InvalidGlb;
            json = chunk;
        } else if (chunk_index == 1 and chunk_type == chunk_bin) {
            bin = chunk;
        }
    }
    return .{ .json = json orelse return error.InvalidGlb, .bin = bin };
}

const ImageKey = struct { source: u32, kind: image.Kind };

const ImageResult = struct {
    err: ?anyerror = null,
    decode_ns: u64 = 0,
    mip_ns: u64 = 0,
};

/// Decode + mip work for every image. Each image writes a disjoint part of
/// `pixels` and `mips`, so images can run on the job scheduler in parallel.
const ImageJobs = struct {
    keys: []const ImageKey,
    images: []const types.Image,
    encoded: []const []const u8,
    pixels: []u8,
    mips: []types.MipLevel,
    generate_mips: bool,
    results: []ImageResult,

    /// Worker entry: each image gets its own temporary arena.
    fn runRange(self: *ImageJobs, start: usize, end: usize) void {
        for (start..end) |i| {
            var temp = Arena.init(scratch_reserve) catch |err| {
                self.results[i] = .{ .err = err };
                continue;
            };
            defer temp.deinit() catch {};
            self.results[i] = self.process(&temp, i);
        }
    }

    fn process(self: *ImageJobs, temp: *Arena, i: usize) ImageResult {
        const mark = temp.mark();
        defer temp.resetTo(mark);
        const key = self.keys[i];
        const img = self.images[i];
        var result: ImageResult = .{};
        const decode_start = time.now();
        const decoded = image.decodeRgba8(temp, self.encoded[i]) catch |err| {
            report(.err, .{ .event = .image_decode_failed, .image = key.source, .reason = image.failureReason() });
            return .{ .err = err };
        };
        result.decode_ns = time.ticksToNs(time.now() - decode_start);
        if (decoded.width != img.width or decoded.height != img.height) return .{ .err = error.InvalidImage };
        const mip_start = time.now();
        const data = self.pixels[@intCast(img.data_offset)..][0..@intCast(img.data_size)];
        const levels = self.mips[img.first_mip..][0..img.mip_count];
        if (self.generate_mips) {
            image.buildMipChain(temp, decoded.pixels, img.width, img.height, key.kind, data, levels) catch |err| return .{ .err = err };
        } else {
            @memcpy(data, decoded.pixels);
            levels[0] = .{ .offset = 0, .size = data.len, .width = img.width, .height = img.height };
        }
        for (levels) |*level| level.offset += img.data_offset;
        result.mip_ns = time.ticksToNs(time.now() - mip_start);
        return result;
    }
};

const Loader = struct {
    out: *Arena,
    scratch: *Arena,
    temp: *Arena,
    base_dir: ?[]const u8,
    options: Options,
    doc: schema.Document,
    ctx: accessor.Context,
    stats: types.LoadStats = .{},

    // Accumulated in `scratch`, copied to `out` at the end.
    meshes: std.ArrayList(types.Mesh) = .empty,
    primitives: std.ArrayList(types.Primitive) = .empty,
    positions: std.ArrayList(Vec3) = .empty,
    normals: std.ArrayList(Vec3) = .empty,
    tangents: std.ArrayList(Vec4) = .empty,
    uv0: std.ArrayList(Vec2) = .empty,
    uv1: std.ArrayList(Vec2) = .empty,
    colors: std.ArrayList(Vec4) = .empty,
    indices: std.ArrayList(u32) = .empty,
    materials: std.ArrayList(types.Material) = .empty,
    textures: std.ArrayList(types.Texture) = .empty,
    image_keys: std.ArrayList(ImageKey) = .empty,
    instances: std.ArrayList(types.Instance) = .empty,
    cameras: std.ArrayList(types.Camera) = .empty,
    lights: std.ArrayList(types.Light) = .empty,
    /// (glTF texture, kind) -> output texture.
    texture_map: []u32 = &.{},
    /// (glTF image, kind) -> output image.
    image_map: []u32 = &.{},
    default_material: u32 = none,

    fn sa(self: *Loader) std.mem.Allocator {
        return self.scratch.allocator();
    }

    fn run(self: *Loader, bytes: []const u8) !types.Scene {
        const start = time.now();
        self.stats.file_bytes = bytes.len;

        var stage = time.now();
        var glb_bin: ?[]const u8 = null;
        var json = bytes;
        if (isGlb(bytes)) {
            const glb = try parseGlb(bytes);
            json = glb.json;
            glb_bin = glb.bin;
        }
        self.doc = std.json.parseFromSliceLeaky(schema.Document, self.sa(), json, schema.parse_options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                report(.err, .{ .event = .invalid_json, .reason = err });
                return error.InvalidJson;
            },
        };
        try self.checkVersionAndExtensions();
        self.stats.timings.json_ns = lap(&stage);

        try self.resolveBuffers(glb_bin);
        self.stats.timings.buffers_ns = lap(&stage);

        try self.loadMaterials();
        try self.loadMeshes();
        self.stats.timings.meshes_ns = lap(&stage);

        const image_data = try self.loadImages();
        stage = time.now();

        const bounds = try self.loadScene();
        self.stats.timings.scene_ns = lap(&stage);

        var scene: types.Scene = .{
            .meshes = try self.finish(types.Mesh, self.meshes.items),
            .primitives = try self.finish(types.Primitive, self.primitives.items),
            .positions = try self.finish(Vec3, self.positions.items),
            .normals = try self.finish(Vec3, self.normals.items),
            .tangents = try self.finish(Vec4, self.tangents.items),
            .texcoords0 = try self.finish(Vec2, self.uv0.items),
            .texcoords1 = try self.finish(Vec2, self.uv1.items),
            .colors = try self.finish(Vec4, self.colors.items),
            .indices = try self.finish(u32, self.indices.items),
            .materials = try self.finish(types.Material, self.materials.items),
            .textures = try self.finish(types.Texture, self.textures.items),
            .images = image_data.images,
            .mips = image_data.mips,
            .pixels = image_data.pixels,
            .instances = try self.finish(types.Instance, self.instances.items),
            .cameras = try self.finish(types.Camera, self.cameras.items),
            .lights = try self.finish(types.Light, self.lights.items),
            .bounds = bounds,
            .stats = undefined,
        };
        self.stats.timings.total_ns = time.ticksToNs(time.now() - start);
        scene.stats = self.stats;
        return scene;
    }

    fn finish(self: *Loader, comptime T: type, items: []const T) error{OutOfMemory}![]T {
        const result = try self.out.allocSlice(T, items.len);
        @memcpy(result, items);
        return result;
    }

    fn checkVersionAndExtensions(self: *Loader) !void {
        if (!versionSupported(self.doc.asset.minVersion orelse self.doc.asset.version)) {
            report(.err, .{ .event = .unsupported_version, .version = self.doc.asset.version });
            return error.UnsupportedVersion;
        }
        for (self.doc.extensionsRequired) |name| {
            if (!isSupportedExtension(name)) {
                report(.err, .{ .event = .unsupported_required_extension, .name = name });
                return error.UnsupportedExtension;
            }
        }
        for (self.doc.extensionsUsed) |name| {
            if (!isSupportedExtension(name)) report(.warn, .{ .event = .unsupported_extension_ignored, .name = name });
        }
    }

    fn resolveBuffers(self: *Loader, glb_bin: ?[]const u8) !void {
        const buffers = try self.sa().alloc([]const u8, self.doc.buffers.len);
        for (self.doc.buffers, buffers, 0..) |def, *data, i| {
            const raw: []const u8 = if (def.uri) |uri|
                try self.readUri(self.sa(), uri)
            else if (i == 0)
                glb_bin orelse return error.InvalidBuffer
            else
                return error.InvalidBuffer;
            if (raw.len < def.byteLength) return error.InvalidBuffer;
            data.* = raw[0..@intCast(def.byteLength)];
        }
        self.ctx = .{ .doc = &self.doc, .buffers = buffers };
    }

    /// Resolve a data: URI or a relative file URI.
    fn readUri(self: *Loader, allocator: std.mem.Allocator, uri: []const u8) ![]const u8 {
        if (std.mem.startsWith(u8, uri, "data:")) return decodeDataUri(allocator, uri);
        const base = self.base_dir orelse return error.UnsupportedUri;
        if (std.mem.indexOf(u8, uri, "://") != null or uri.len == 0 or uri[0] == '/' or uri[0] == '\\' or
            (uri.len >= 2 and uri[1] == ':')) return error.UnsupportedUri;
        const decoded = try percentDecode(allocator, uri);
        const path = try std.mem.concat(allocator, u8, &.{ base, "/", decoded });
        return readFile(allocator, path) catch |err| {
            report(.err, .{ .event = .uri_read_failed, .path = path, .reason = err });
            return err;
        };
    }

    fn loadMaterials(self: *Loader) !void {
        self.texture_map = try self.sa().alloc(u32, self.doc.textures.len * 3);
        @memset(self.texture_map, none);
        self.image_map = try self.sa().alloc(u32, self.doc.images.len * 3);
        @memset(self.image_map, none);
        try self.materials.ensureTotalCapacity(self.sa(), self.doc.materials.len + 1);
        for (self.doc.materials) |def| {
            var m: types.Material = .{};
            if (def.pbrMetallicRoughness) |pbr| {
                m.base_color_factor = Vec4.init(pbr.baseColorFactor[0], pbr.baseColorFactor[1], pbr.baseColorFactor[2], pbr.baseColorFactor[3]);
                m.metallic_factor = pbr.metallicFactor;
                m.roughness_factor = pbr.roughnessFactor;
                if (pbr.baseColorTexture) |info| m.base_color = try self.textureRef(info, .srgb_color);
                if (pbr.metallicRoughnessTexture) |info| m.metallic_roughness = try self.textureRef(info, .linear);
            }
            if (def.normalTexture) |info| {
                m.normal = try self.textureRef(info, .normal);
                m.normal_scale = info.scale;
            }
            if (def.occlusionTexture) |info| {
                m.occlusion = try self.textureRef(info, .linear);
                m.occlusion_strength = info.strength;
            }
            if (def.emissiveTexture) |info| m.emissive = try self.textureRef(info, .srgb_color);
            m.emissive_factor = Vec3.init(def.emissiveFactor[0], def.emissiveFactor[1], def.emissiveFactor[2]);
            if (def.extensions) |ext| {
                if (ext.KHR_materials_emissive_strength) |s| m.emissive_strength = s.emissiveStrength;
            }
            m.alpha_mode = if (std.mem.eql(u8, def.alphaMode, "OPAQUE"))
                .@"opaque"
            else if (std.mem.eql(u8, def.alphaMode, "MASK"))
                .mask
            else if (std.mem.eql(u8, def.alphaMode, "BLEND"))
                .blend
            else
                return error.InvalidMaterial;
            m.alpha_cutoff = def.alphaCutoff;
            m.double_sided = @intFromBool(def.doubleSided);
            self.materials.appendAssumeCapacity(m);
        }
    }

    fn textureRef(self: *Loader, info: schema.TextureInfo, kind: image.Kind) !types.TextureRef {
        if (info.index >= self.doc.textures.len) return error.InvalidTexture;
        var ref: types.TextureRef = .{ .texcoord = info.texCoord };
        if (info.extensions) |ext| if (ext.KHR_texture_transform) |t| {
            const c = @cos(t.rotation);
            const s = @sin(t.rotation);
            // T * R * S with R = mat3(cos, sin, 0, -sin, cos, 0, 0, 0, 1) (KHR_texture_transform).
            ref.uv_transform = .{ c * t.scale[0], s * t.scale[0], -s * t.scale[1], c * t.scale[1], t.offset[0], t.offset[1] };
            if (t.texCoord) |set| ref.texcoord = set;
        };
        if (ref.texcoord > 1) {
            report(.warn, .{ .event = .texcoord_set_unsupported, .set = ref.texcoord });
            ref.texcoord = 0;
        }
        const slot = info.index * 3 + @intFromEnum(kind);
        if (self.texture_map[slot] == none) {
            const def = self.doc.textures[info.index];
            const source = def.source orelse {
                report(.warn, .{ .event = .texture_without_source, .texture = info.index });
                return .{};
            };
            if (source >= self.doc.images.len) return error.InvalidTexture;
            const sampler: types.Sampler = if (def.sampler) |s| blk: {
                if (s >= self.doc.samplers.len) return error.InvalidTexture;
                break :blk try convertSampler(self.doc.samplers[s]);
            } else .{};
            const image_slot = source * 3 + @intFromEnum(kind);
            if (self.image_map[image_slot] == none) {
                self.image_map[image_slot] = @intCast(self.image_keys.items.len);
                try self.image_keys.append(self.sa(), .{ .source = source, .kind = kind });
            }
            self.texture_map[slot] = @intCast(self.textures.items.len);
            try self.textures.append(self.sa(), .{ .image = self.image_map[image_slot], .sampler = sampler });
        }
        ref.texture = self.texture_map[slot];
        return ref;
    }

    fn defaultMaterial(self: *Loader) !u32 {
        if (self.default_material == none) {
            self.default_material = @intCast(self.materials.items.len);
            try self.materials.append(self.sa(), .{});
        }
        return self.default_material;
    }

    fn loadMeshes(self: *Loader) !void {
        try self.meshes.ensureTotalCapacity(self.sa(), self.doc.meshes.len);
        for (self.doc.meshes) |mesh| {
            const first: u32 = @intCast(self.primitives.items.len);
            for (mesh.primitives) |prim| {
                const mark = self.temp.mark();
                defer self.temp.resetTo(mark);
                try self.loadPrimitive(prim);
            }
            self.meshes.appendAssumeCapacity(.{
                .first_primitive = first,
                .primitive_count = @as(u32, @intCast(self.primitives.items.len)) - first,
            });
        }
    }

    fn loadPrimitive(self: *Loader, prim: schema.Primitive) !void {
        const ta = self.temp.allocator();
        const mode: geometry.Mode = @enumFromInt(prim.mode);
        switch (mode) {
            .triangles, .triangle_strip, .triangle_fan => {},
            .points, .lines, .line_loop, .line_strip => {
                self.stats.skipped_primitives += 1;
                report(.warn, .{ .event = .primitive_skipped, .mode = prim.mode });
                return;
            },
            _ => return error.InvalidPrimitive,
        }
        const material: u32 = if (prim.material) |m| blk: {
            if (m >= self.doc.materials.len) return error.InvalidMaterial;
            break :blk m;
        } else try self.defaultMaterial();

        const position_index = prim.attributes.POSITION orelse {
            self.stats.skipped_primitives += 1;
            report(.warn, .{ .event = .primitive_without_position });
            return;
        };
        const positions = try accessor.read(f32, self.ctx, ta, position_index);
        if (positions.components != 3) return error.InvalidPrimitive;
        const n = positions.count;

        const raw_indices: []u32 = if (prim.indices) |index| blk: {
            const dense = try accessor.read(u32, self.ctx, ta, index);
            for (dense.values) |v| if (v >= n) return error.IndexOutOfRange;
            break :blk dense.values;
        } else blk: {
            const seq = try ta.alloc(u32, n);
            for (seq, 0..) |*v, i| v.* = @intCast(i);
            break :blk seq;
        };
        var indices = try geometry.toTriangleList(ta, mode, raw_indices);

        var streams = try geometry.Streams.alloc(ta, n);
        for (streams.positions, 0..) |*p, i| p.* = Vec3.init(positions.values[i * 3], positions.values[i * 3 + 1], positions.values[i * 3 + 2]);
        @memset(streams.normals, Vec3.unit_z);
        @memset(streams.tangents, Vec4.init(1, 0, 0, 1));
        @memset(streams.uv0, Vec2.zero);
        @memset(streams.uv1, Vec2.zero);
        @memset(streams.colors, Vec4.init(1, 1, 1, 1));

        var attributes: u32 = 0;
        const a = prim.attributes;
        if (a.NORMAL) |index| {
            const d = try self.readAttribute(ta, index, n, &.{3});
            for (streams.normals, 0..) |*v, i| v.* = Vec3.init(d[i * 3], d[i * 3 + 1], d[i * 3 + 2]);
            attributes |= types.Attribute.normal;
        }
        if (a.TANGENT) |index| {
            const d = try self.readAttribute(ta, index, n, &.{4});
            for (streams.tangents, 0..) |*v, i| v.* = Vec4.init(d[i * 4], d[i * 4 + 1], d[i * 4 + 2], d[i * 4 + 3]);
            attributes |= types.Attribute.tangent;
        }
        if (a.TEXCOORD_0) |index| {
            const d = try self.readAttribute(ta, index, n, &.{2});
            for (streams.uv0, 0..) |*v, i| v.* = Vec2.init(d[i * 2], d[i * 2 + 1]);
            attributes |= types.Attribute.texcoord0;
        }
        if (a.TEXCOORD_1) |index| {
            const d = try self.readAttribute(ta, index, n, &.{2});
            for (streams.uv1, 0..) |*v, i| v.* = Vec2.init(d[i * 2], d[i * 2 + 1]);
            attributes |= types.Attribute.texcoord1;
        }
        if (a.COLOR_0) |index| {
            const comps = self.doc.accessors[index].type;
            const four = std.mem.eql(u8, comps, "VEC4");
            const d = try self.readAttribute(ta, index, n, &.{ 3, 4 });
            for (streams.colors, 0..) |*v, i| {
                v.* = if (four)
                    Vec4.init(d[i * 4], d[i * 4 + 1], d[i * 4 + 2], d[i * 4 + 3])
                else
                    Vec4.init(d[i * 3], d[i * 3 + 1], d[i * 3 + 2], 1);
            }
            attributes |= types.Attribute.color0;
        }

        var unwelded = false;
        if (attributes & types.Attribute.normal == 0) {
            streams = try geometry.unweld(ta, streams, indices);
            unwelded = true;
            geometry.flatNormals(streams);
            attributes |= types.Attribute.generated_normal;
            self.stats.generated_normals += 1;
        }
        if (attributes & types.Attribute.tangent == 0 and self.options.generate_tangents and indices.len != 0) {
            const set = self.tangentUvSet(material);
            const has_uv = attributes & (if (set == 0) types.Attribute.texcoord0 else types.Attribute.texcoord1) != 0;
            if (has_uv) {
                if (!unwelded) {
                    streams = try geometry.unweld(ta, streams, indices);
                    unwelded = true;
                }
                try geometry.mikkTangents(self.temp, streams, if (set == 0) streams.uv0 else streams.uv1);
            } else {
                geometry.fallbackTangents(streams);
            }
            attributes |= types.Attribute.generated_tangent;
            self.stats.generated_tangents += 1;
        }
        if (unwelded) {
            const welded = try geometry.weld(ta, streams);
            streams = welded.streams;
            indices = welded.indices;
        }

        const vertex_offset = self.positions.items.len;
        if (vertex_offset + streams.len() > std.math.maxInt(u32) or
            self.indices.items.len + indices.len > std.math.maxInt(u32)) return error.SceneTooLarge;
        var bounds = Aabb.empty;
        for (streams.positions) |p| {
            if (std.math.isFinite(p.x) and std.math.isFinite(p.y) and std.math.isFinite(p.z)) bounds = bounds.extend(p);
        }
        try self.primitives.append(self.sa(), .{
            .bounds = bounds,
            .vertex_offset = @intCast(vertex_offset),
            .vertex_count = @intCast(streams.len()),
            .index_offset = @intCast(self.indices.items.len),
            .index_count = @intCast(indices.len),
            .material = material,
            .attributes = attributes,
        });
        const gpa = self.sa();
        try self.positions.appendSlice(gpa, streams.positions);
        try self.normals.appendSlice(gpa, streams.normals);
        try self.tangents.appendSlice(gpa, streams.tangents);
        try self.uv0.appendSlice(gpa, streams.uv0);
        try self.uv1.appendSlice(gpa, streams.uv1);
        try self.colors.appendSlice(gpa, streams.colors);
        try self.indices.appendSlice(gpa, indices);
    }

    /// The UV set the normal map samples (MikkTSpace input), 0 without a normal map.
    fn tangentUvSet(self: *Loader, material: u32) u32 {
        const m = self.materials.items[material];
        return if (m.normal.texture != none) m.normal.texcoord else 0;
    }

    fn readAttribute(self: *Loader, allocator: std.mem.Allocator, index: u32, n: usize, comps: []const u32) ![]f32 {
        const d = try accessor.read(f32, self.ctx, allocator, index);
        if (d.count != n) return error.InvalidPrimitive;
        if (std.mem.indexOfScalar(u32, comps, d.components) == null) return error.InvalidPrimitive;
        return d.values;
    }

    const ImageData = struct { images: []types.Image, mips: []types.MipLevel, pixels: []u8 };

    fn loadImages(self: *Loader) !ImageData {
        self.stats.unused_images = 0;
        for (0..self.doc.images.len) |i| {
            const used = for (0..3) |k| {
                if (self.image_map[i * 3 + k] != none) break true;
            } else false;
            if (!used) self.stats.unused_images += 1;
        }
        const keys = self.image_keys.items;
        const images = try self.out.allocSlice(types.Image, keys.len);
        for (keys, images) |key, *img| img.* = .{
            .data_offset = 0,
            .data_size = 0,
            .width = 0,
            .height = 0,
            .first_mip = 0,
            .mip_count = 0,
            .color_space = if (key.kind == .srgb_color) .srgb else .linear,
            .kind = key.kind,
            .source = key.source,
        };
        if (!self.options.load_images or keys.len == 0) return .{ .images = images, .mips = &.{}, .pixels = &.{} };

        // Read and probe every image to size the pixel and mip arrays exactly.
        var stage = time.now();
        const encoded = try self.sa().alloc([]const u8, keys.len);
        var total_bytes: u64 = 0;
        var total_mips: u64 = 0;
        for (keys, images, encoded) |key, *img, *bytes| {
            bytes.* = try self.imageBytes(key.source);
            const probe_mark = self.temp.mark();
            defer self.temp.resetTo(probe_mark);
            const info = image.probe(self.temp, bytes.*) catch |err| {
                report(.err, .{ .event = .image_unsupported, .image = key.source, .reason = image.failureReason() });
                return err;
            };
            img.width = info.width;
            img.height = info.height;
            img.mip_count = if (self.options.generate_mips) image.mipCount(info.width, info.height) else 1;
            img.first_mip = @intCast(total_mips);
            img.data_offset = total_bytes;
            img.data_size = if (self.options.generate_mips)
                image.mipChainBytes(info.width, info.height)
            else
                @as(u64, info.width) * info.height * 4;
            total_bytes += img.data_size;
            total_mips += img.mip_count;
        }
        if (total_bytes > std.math.maxInt(usize)) return error.OutOfMemory;
        self.stats.timings.image_read_ns = lap(&stage);

        const pixels = try self.out.allocSlice(u8, @intCast(total_bytes));
        const mips = try self.out.allocSlice(types.MipLevel, @intCast(total_mips));
        self.stats.pixel_bytes = total_bytes;

        var jobs: ImageJobs = .{
            .keys = keys,
            .images = images,
            .encoded = encoded,
            .pixels = pixels,
            .mips = mips,
            .generate_mips = self.options.generate_mips,
            .results = try self.sa().alloc(ImageResult, keys.len),
        };
        @memset(jobs.results, .{});
        if (self.options.scheduler) |scheduler| {
            scheduler.parallelFor(keys.len, 1, &jobs, ImageJobs.runRange);
        } else {
            for (0..keys.len) |i| jobs.results[i] = jobs.process(self.temp, i);
        }
        for (jobs.results) |result| {
            if (result.err) |err| return err;
            self.stats.timings.image_decode_ns += result.decode_ns;
            self.stats.timings.mip_ns += result.mip_ns;
        }
        self.stats.timings.image_process_ns = lap(&stage);
        return .{ .images = images, .mips = mips, .pixels = pixels };
    }
    fn imageBytes(self: *Loader, index: u32) ![]const u8 {
        const def = self.doc.images[index];
        if (def.bufferView) |view| return accessor.viewBytes(self.ctx, view);
        const uri = def.uri orelse return error.InvalidImage;
        return self.readUri(self.sa(), uri);
    }

    fn loadScene(self: *Loader) !Aabb {
        const nodes = self.doc.nodes;
        var roots: []const u32 = &.{};
        if (self.doc.scene) |s| {
            if (s >= self.doc.scenes.len) return error.InvalidScene;
            roots = self.doc.scenes[s].nodes;
        } else if (self.doc.scenes.len != 0) {
            roots = self.doc.scenes[0].nodes;
        } else {
            // No scene: every node that is nobody's child is a root.
            const is_child = try self.temp.allocator().alloc(bool, nodes.len);
            @memset(is_child, false);
            for (nodes) |node| for (node.children) |child| {
                if (child >= nodes.len) return error.InvalidNodeHierarchy;
                is_child[child] = true;
            };
            var list: std.ArrayList(u32) = .empty;
            for (is_child, 0..) |child, i| if (!child) try list.append(self.temp.allocator(), @intCast(i));
            roots = list.items;
        }

        const visited = try self.temp.allocator().alloc(bool, nodes.len);
        @memset(visited, false);
        const Item = struct { node: u32, parent: Mat4 };
        var stack: std.ArrayList(Item) = .empty;
        // Push in reverse so nodes are visited in file order.
        var r = roots.len;
        while (r > 0) {
            r -= 1;
            try stack.append(self.temp.allocator(), .{ .node = roots[r], .parent = Mat4.identity });
        }

        var bounds = Aabb.empty;
        while (stack.pop()) |item| {
            if (item.node >= nodes.len) return error.InvalidNodeHierarchy;
            if (visited[item.node]) return error.InvalidNodeHierarchy;
            visited[item.node] = true;
            const node = nodes[item.node];
            const world = item.parent.mul(localMatrix(node));

            if (node.mesh) |mesh_index| {
                if (mesh_index >= self.meshes.items.len) return error.InvalidMesh;
                const det = world.upperLeft().determinant();
                try self.instances.append(self.sa(), .{
                    .world = world,
                    .normal = normalMatrix(world),
                    .mesh = mesh_index,
                    .node = item.node,
                    .flags = if (det < 0) types.InstanceFlags.mirrored else 0,
                });
                const mesh = self.meshes.items[mesh_index];
                for (self.primitives.items[mesh.first_primitive..][0..mesh.primitive_count]) |prim| {
                    if (!prim.bounds.isEmpty()) bounds = bounds.merge(prim.bounds.transform(world));
                }
            }
            if (node.camera) |camera_index| try self.cameras.append(self.sa(), try self.camera(camera_index, world, item.node));
            if (node.extensions) |ext| if (ext.KHR_lights_punctual) |l| {
                try self.lights.append(self.sa(), try self.light(l.light, world, item.node));
            };
            // Push in reverse so children are visited in file order.
            var i = node.children.len;
            while (i > 0) {
                i -= 1;
                try stack.append(self.temp.allocator(), .{ .node = node.children[i], .parent = world });
            }
        }
        return bounds;
    }

    fn camera(self: *Loader, index: u32, world: Mat4, node: u32) !types.Camera {
        if (index >= self.doc.cameras.len) return error.InvalidCamera;
        const def = self.doc.cameras[index];
        var c: types.Camera = .{
            .world = world,
            .kind = .perspective,
            .node = node,
            .yfov = 0,
            .aspect_ratio = 0,
            .znear = 0,
            .zfar = std.math.inf(f32),
            .xmag = 0,
            .ymag = 0,
        };
        if (std.mem.eql(u8, def.type, "perspective")) {
            const p = def.perspective orelse return error.InvalidCamera;
            c.yfov = p.yfov;
            c.aspect_ratio = p.aspectRatio orelse 0;
            c.znear = p.znear;
            c.zfar = p.zfar orelse std.math.inf(f32);
        } else if (std.mem.eql(u8, def.type, "orthographic")) {
            const o = def.orthographic orelse return error.InvalidCamera;
            c.kind = .orthographic;
            c.xmag = o.xmag;
            c.ymag = o.ymag;
            c.znear = o.znear;
            c.zfar = o.zfar;
        } else return error.InvalidCamera;
        return c;
    }

    fn light(self: *Loader, index: u32, world: Mat4, node: u32) !types.Light {
        const ext = self.doc.extensions orelse return error.InvalidLight;
        const punctual = ext.KHR_lights_punctual orelse return error.InvalidLight;
        if (index >= punctual.lights.len) return error.InvalidLight;
        const def = punctual.lights[index];
        const kind: types.LightKind = if (std.mem.eql(u8, def.type, "directional"))
            .directional
        else if (std.mem.eql(u8, def.type, "point"))
            .point
        else if (std.mem.eql(u8, def.type, "spot"))
            .spot
        else
            return error.InvalidLight;
        const dir = world.transformDir(Vec3.forward);
        const len_sq = dir.lengthSq();
        const spot = def.spot orelse @TypeOf(def.spot.?){};
        return .{
            .position = world.getTranslation(),
            .kind = kind,
            .direction = if (len_sq > 0) dir.scale(1.0 / @sqrt(len_sq)) else Vec3.forward,
            .range = def.range orelse 0,
            .color = Vec3.init(def.color[0], def.color[1], def.color[2]),
            .intensity = def.intensity,
            .inner_cone_angle = if (kind == .spot) spot.innerConeAngle else 0,
            .outer_cone_angle = if (kind == .spot) spot.outerConeAngle else 0,
            .node = node,
        };
    }
};

/// Structured log line. Silent in unit tests, which provoke errors on purpose.
fn report(comptime level: log.Level, fields: anytype) void {
    if (builtin.is_test) return;
    log.write(level, .gltf, fields);
}

fn lap(stage: *time.Ticks) u64 {
    const now = time.now();
    const ns = time.ticksToNs(now - stage.*);
    stage.* = now;
    return ns;
}

fn versionSupported(version: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, version, '.') orelse return false;
    const major = std.fmt.parseUnsigned(u32, version[0..dot], 10) catch return false;
    const minor = std.fmt.parseUnsigned(u32, version[dot + 1 ..], 10) catch return false;
    _ = minor;
    return major == 2;
}

fn isSupportedExtension(name: []const u8) bool {
    for (supported_extensions) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

pub fn localMatrix(node: schema.Node) Mat4 {
    if (node.matrix) |m| return .{ .m = m };
    const t = node.translation orelse [3]f32{ 0, 0, 0 };
    const r = node.rotation orelse [4]f32{ 0, 0, 0, 1 };
    const s = node.scale orelse [3]f32{ 1, 1, 1 };
    var q = Quat.init(r[0], r[1], r[2], r[3]);
    if (q.length() > 0) q = q.normalize() else q = Quat.identity;
    return Mat4.fromTrs(Vec3.init(t[0], t[1], t[2]), q, Vec3.init(s[0], s[1], s[2]));
}

/// Inverse transpose of the upper 3x3, embedded in a Mat4. Singular matrices
/// fall back to the upper 3x3 itself.
pub fn normalMatrix(world: Mat4) Mat4 {
    const upper = world.upperLeft();
    const inv = upper.inverse() orelse return Mat4.fromMat3(upper);
    return Mat4.fromMat3(inv.transpose());
}

fn convertSampler(s: schema.Sampler) !types.Sampler {
    var out: types.Sampler = .{};
    if (s.magFilter) |f| out.mag_filter = switch (f) {
        9728 => .nearest,
        9729 => .linear,
        else => return error.InvalidSampler,
    };
    if (s.minFilter) |f| switch (f) {
        9728 => {
            out.min_filter = .nearest;
            out.use_mips = 0;
        },
        9729 => {
            out.min_filter = .linear;
            out.use_mips = 0;
        },
        9984 => {
            out.min_filter = .nearest;
            out.mipmap_mode = .nearest;
        },
        9985 => {
            out.min_filter = .linear;
            out.mipmap_mode = .nearest;
        },
        9986 => {
            out.min_filter = .nearest;
            out.mipmap_mode = .linear;
        },
        9987 => {
            out.min_filter = .linear;
            out.mipmap_mode = .linear;
        },
        else => return error.InvalidSampler,
    };
    out.wrap_u = try convertWrap(s.wrapS);
    out.wrap_v = try convertWrap(s.wrapT);
    return out;
}

fn convertWrap(w: u32) !types.Wrap {
    return switch (w) {
        10497 => .repeat,
        33071 => .clamp_to_edge,
        33648 => .mirrored_repeat,
        else => error.InvalidSampler,
    };
}

fn decodeDataUri(allocator: std.mem.Allocator, uri: []const u8) ![]u8 {
    const comma = std.mem.indexOfScalar(u8, uri, ',') orelse return error.InvalidDataUri;
    const header = uri[5..comma];
    if (!std.mem.endsWith(u8, header, ";base64")) return error.UnsupportedUri;
    const payload = uri[comma + 1 ..];
    const codecs = [_]std.base64.Codecs{ std.base64.standard, std.base64.standard_no_pad };
    for (codecs) |codec| {
        const size = codec.Decoder.calcSizeForSlice(payload) catch continue;
        const out = try allocator.alloc(u8, size);
        codec.Decoder.decode(out, payload) catch continue;
        return out;
    }
    return error.InvalidDataUri;
}

fn percentDecode(allocator: std.mem.Allocator, uri: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, uri.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < uri.len) : (n += 1) {
        if (uri[i] == '%') {
            if (i + 3 > uri.len) return error.InvalidUri;
            out[n] = std.fmt.parseUnsigned(u8, uri[i + 1 .. i + 3], 16) catch return error.InvalidUri;
            i += 3;
        } else {
            out[n] = uri[i];
            i += 1;
        }
    }
    return out[0..n];
}

test "percent decoding and data URIs" {
    var arena = try Arena.init(1 << 20);
    defer arena.deinit() catch unreachable;
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a b/c%", try percentDecode(a, "a%20b/c%25"));
    try std.testing.expectError(error.InvalidUri, percentDecode(a, "bad%2"));
    try std.testing.expectEqualStrings("hello", try decodeDataUri(a, "data:application/octet-stream;base64,aGVsbG8="));
    try std.testing.expectEqualStrings("hello", try decodeDataUri(a, "data:application/octet-stream;base64,aGVsbG8"));
    try std.testing.expectError(error.UnsupportedUri, decodeDataUri(a, "data:text/plain,hello"));
    try std.testing.expectError(error.InvalidDataUri, decodeDataUri(a, "data:;base64,@@@@"));
}

test "version check" {
    try std.testing.expect(versionSupported("2.0"));
    try std.testing.expect(versionSupported("2.1"));
    try std.testing.expect(!versionSupported("1.0"));
    try std.testing.expect(!versionSupported("3.0"));
    try std.testing.expect(!versionSupported("x"));
}
