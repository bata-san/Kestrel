//! FBX loader: ufbx scene -> `asset.gltf.Scene` (the same output as the glTF loader).
//!
//! - Units and axes: ufbx converts to meters, +Y up, right-handed (see `parse.zig`).
//!   Geometric transforms (pivots) stay out of the mesh and are part of each
//!   instance's world matrix (`ufbx_node.geometry_to_world`), so instances share meshes.
//! - Meshes: one primitive per material part, triangulated by ufbx. UVs are flipped
//!   to the glTF convention (origin top-left). Tangents are always generated with
//!   MikkTSpace; FBX tangents are ignored.
//! - Materials: ufbx's PBR mapping (3ds Max Physical, Blender, ...) plus 3ds Max
//!   USD Preview Surface properties (`3dsMax|main|...`). Texture files are found
//!   by file name (case-insensitive) in `Options.texture_search_dirs`, with a
//!   fallback on the `<name>_BaseColor.png` naming used by Intel's New Sponza.

const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const parse = @import("parse.zig");
const types = @import("../gltf/types.zig");
const geometry = @import("../gltf/geometry.zig");
const gltf_loader = @import("../gltf/loader.zig");
const image = @import("../image/root.zig");
const texture = @import("../texture.zig");

const c = parse.c;
const builtin = @import("builtin");
const log = core.log;
const math = core.math;
const time = platform.time;
const Arena = core.memory.Arena;
const Vec2 = math.Vec2;
const Vec3 = math.Vec3;
const Vec4 = math.Vec4;
const Mat4 = math.Mat4;
const Aabb = math.Aabb;
const none = types.none;

pub const Options = struct {
    /// Read, decode and mip the images referenced by materials.
    load_images: bool = true,
    /// Build full mip chains (otherwise only level 0).
    generate_mips: bool = true,
    /// Generate MikkTSpace tangents (always on for FBX unless disabled here).
    generate_tangents: bool = true,
    /// Cook images in parallel on this scheduler (null: on the calling thread).
    scheduler: ?*core.jobs.Scheduler = null,
    /// `.bc`: BC7 for color / linear images, BC5 for normal maps.
    compress: texture.Compression = .none,
    /// Largest side of mip 0; larger images drop their top mip levels. 0 = no limit.
    max_texture_size: u32 = 2048,
    /// Directory of the cooked texture cache (KTX2). null disables the cache.
    cache_dir: ?[]const u8 = null,
    /// Directories searched recursively for texture files by file name (case-insensitive).
    /// The FBX file's directory is searched after them. FBX files store the author's
    /// absolute paths, which are only used for their file name.
    texture_search_dirs: []const []const u8 = &.{},
    /// Omit nodes whose names start with this prefix, preserving shared meshes used by any other node.
    exclude_node_prefix: ?[]const u8 = null,

    pub fn textureSettings(self: Options) texture.Settings {
        return .{
            .generate_mips = self.generate_mips,
            .compress = self.compress,
            .max_size = self.max_texture_size,
            .cache_dir = self.cache_dir,
        };
    }
};

const scratch_reserve: usize = 16 << 30;
/// Directory levels searched below each texture search directory.
const max_search_depth = 8;

/// Optional <file>.fbx.materials.json. Indices follow the FBX material table.
/// This keeps explicit authoring available for legacy exporters that only write opacity.
const MaterialOverride = struct {
    material: u32,
    transmission: ?f32 = null,
    roughness: ?f32 = null,
    ior: ?f32 = null,
    thickness: ?f32 = null,
    tint: ?[3]f32 = null,
};

pub fn loadFile(out: *Arena, path: []const u8, options: Options) !types.Scene {
    var scratch = try Arena.init(scratch_reserve);
    defer scratch.deinit() catch {};
    const start = time.now();
    const bytes = try readFile(&scratch, path);
    const read_ns = time.ticksToNs(time.now() - start);
    const base_dir = std.fs.path.dirname(path) orelse ".";
    const sidecar = try std.fmt.allocPrint(scratch.allocator(), "{s}.materials.json", .{path});
    const override_bytes = readFile(&scratch, sidecar) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const overrides = if (override_bytes) |json|
        try std.json.parseFromSliceLeaky([]const MaterialOverride, scratch.allocator(), json, .{})
    else
        &.{};
    var scene = try loadWithScratch(out, &scratch, bytes, path, base_dir, options, overrides);
    scene.stats.timings.buffers_ns += read_ns;
    scene.stats.timings.total_ns += read_ns;
    return scene;
}

/// Load from memory. `base_dir` (optional) is searched for textures after
/// `options.texture_search_dirs`.
pub fn loadMemory(out: *Arena, bytes: []const u8, base_dir: ?[]const u8, options: Options) !types.Scene {
    var scratch = try Arena.init(scratch_reserve);
    defer scratch.deinit() catch {};
    return loadWithScratch(out, &scratch, bytes, "memory.fbx", base_dir, options, &.{});
}

fn readFile(arena: *Arena, path: []const u8) ![]u8 {
    const file = try platform.file.File.openRead(path);
    defer file.close();
    const size = try file.size();
    if (size > std.math.maxInt(u32)) return error.FileTooLarge;
    const bytes = try arena.allocSlice(u8, @intCast(size));
    try file.readAll(bytes);
    return bytes;
}

fn loadWithScratch(out: *Arena, scratch: *Arena, bytes: []const u8, name: []const u8, base_dir: ?[]const u8, options: Options, overrides: []const MaterialOverride) !types.Scene {
    var temp = try Arena.init(scratch_reserve);
    defer temp.deinit() catch {};
    const out_mark = out.mark();
    errdefer out.resetTo(out_mark);
    var loader: Loader = .{
        .out = out,
        .scratch = scratch,
        .temp = &temp,
        .base_dir = base_dir,
        .options = options,
        .fbx = undefined,
        .material_overrides = overrides,
    };
    return loader.run(bytes, name);
}

/// Texture slots read from a material.
const Slot = enum { base_color, opacity, roughness, metalness, normal, emissive, occlusion, specular };
const slot_count = @typeInfo(Slot).@"enum".field_names.len;

/// File-name suffixes of the texture naming rule (`<stem>_BaseColor.png`, ...).
const name_rule = [slot_count][]const u8{ "_BaseColor", "_Opacity", "_Roughness", "_Metalness", "_Normal", "_Emissive", "_AO", "_Specular" };

/// Material property names (the part after the last '|', lowercase) that carry
/// a texture for each slot. Covers 3ds Max USD Preview Surface, Physical
/// Material, ORCA/Falcor PBR (`SpecularColor` = ORM) and glTF material property names.
const prop_names = [slot_count][]const []const u8{
    &.{ "diffusecolor", "diffusecolor_map", "base_color_map", "basecolor_map", "basecolormap" },
    &.{ "opacity", "opacity_map", "cutout_map", "alpha_map" },
    &.{ "roughness_map", "roughnessmap" },
    &.{ "metallic_map", "metalness_map", "metalnessmap" },
    &.{ "normalmap", "normal_map", "bump_map" },
    &.{ "emissivecolor", "emissivecolor_map", "emission_map", "emit_color_map", "emissionmap" },
    &.{ "occlusion_map", "ao_map", "ambientocclusionmap" },
    &.{ "specularcolor", "specularcolor_map", "specular_map", "specularmap" },
};

const pbr_maps = [slot_count]c_int{
    c.UFBX_MATERIAL_PBR_BASE_COLOR,
    c.UFBX_MATERIAL_PBR_OPACITY,
    c.UFBX_MATERIAL_PBR_ROUGHNESS,
    c.UFBX_MATERIAL_PBR_METALNESS,
    c.UFBX_MATERIAL_PBR_NORMAL_MAP,
    c.UFBX_MATERIAL_PBR_EMISSION_COLOR,
    c.UFBX_MATERIAL_PBR_AMBIENT_OCCLUSION,
    c.UFBX_MATERIAL_PBR_SPECULAR_COLOR,
};

/// One cooked image: up to two source files, a channel selection and a kind.
const ImageSpec = struct {
    paths: [2]?[]const u8,
    swizzle: [4]texture.Pick,
    kind: image.Kind,
    wrap_u: types.Wrap,
    wrap_v: types.Wrap,

    fn eql(a: ImageSpec, b: ImageSpec) bool {
        for (a.paths, b.paths) |x, y| {
            if ((x == null) != (y == null)) return false;
            if (x != null and !std.mem.eql(u8, x.?, y.?)) return false;
        }
        return std.mem.eql(texture.Pick, &a.swizzle, &b.swizzle) and a.kind == b.kind and
            a.wrap_u == b.wrap_u and a.wrap_v == b.wrap_v;
    }
};

/// Geometry of one material part of a ufbx mesh, shared by every instance.
const Part = struct {
    part_index: u32,
    vertex_offset: u32,
    vertex_count: u32,
    index_offset: u32,
    index_count: u32,
    bounds: Aabb,
    attributes: u32,
};

const MeshGeometry = struct {
    parts: []Part,
    /// Output meshes already created for this ufbx mesh, with their material lists.
    variants: std.ArrayList(Variant) = .empty,
};

const Variant = struct { materials: []const u32, mesh: u32 };

const Loader = struct {
    out: *Arena,
    scratch: *Arena,
    temp: *Arena,
    base_dir: ?[]const u8,
    options: Options,
    fbx: *c.ufbx_scene,
    material_overrides: []const MaterialOverride,
    stats: types.LoadStats = .{},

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
    image_specs: std.ArrayList(ImageSpec) = .empty,
    instances: std.ArrayList(types.Instance) = .empty,
    cameras: std.ArrayList(types.Camera) = .empty,
    lights: std.ArrayList(types.Light) = .empty,
    missing: std.ArrayList([]const u8) = .empty,
    /// Lowercase file name -> full path, from the texture search directories.
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
    default_material: u32 = none,
    /// Per ufbx mesh (by typed_id): its parts and output variants.
    geometry: []MeshGeometry = &.{},

    fn sa(self: *Loader) std.mem.Allocator {
        return self.scratch.allocator();
    }

    fn run(self: *Loader, bytes: []const u8, name: []const u8) !types.Scene {
        const start = time.now();
        self.stats.file_bytes = bytes.len;
        var stage = time.now();
        self.fbx = parse.parse(self.scratch, self.temp, bytes, name) catch |err| {
            report(.err, .{ .event = .fbx_parse_failed, .reason = parse.lastError() });
            return err;
        };
        // ufbx frees its temporary memory before returning.
        self.temp.reset();
        self.stats.timings.parse_ns = lap(&stage);

        try self.indexTextureFiles();
        try self.loadMaterials();
        self.stats.timings.json_ns = lap(&stage);
        try self.loadMeshes();
        self.stats.timings.meshes_ns = lap(&stage);
        const image_data = try self.loadImages();
        stage = time.now();
        const bounds = try self.loadNodes();
        self.stats.timings.scene_ns = lap(&stage);

        const missing = try self.out.allocSlice([]const u8, self.missing.items.len);
        for (self.missing.items, missing) |src, *dst| dst.* = try dupe(self.out, src);
        self.stats.missing_textures = missing;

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

    // ------------------------------------------------------------ texture files

    fn indexTextureFiles(self: *Loader) !void {
        for (self.options.texture_search_dirs) |dir| try self.indexDirectory(dir, 0);
        if (self.base_dir) |dir| try self.indexDirectory(dir, 0);
    }

    const Walk = struct {
        loader: *Loader,
        dir: []const u8,
        depth: u32,
        subdirs: *std.ArrayList([]const u8),

        fn visit(self: *Walk, entry: platform.file.DirEntry) !void {
            const a = self.loader.sa();
            const full = try std.mem.concat(a, u8, &.{ self.dir, "/", entry.name });
            if (entry.is_directory) {
                try self.subdirs.append(a, full);
                return;
            }
            const key = try std.ascii.allocLowerString(a, entry.name);
            const gop = try self.loader.files.getOrPut(a, key);
            if (!gop.found_existing) gop.value_ptr.* = full;
        }
    };

    fn indexDirectory(self: *Loader, dir: []const u8, depth: u32) !void {
        var subdirs: std.ArrayList([]const u8) = .empty;
        var walk: Walk = .{ .loader = self, .dir = dir, .depth = depth, .subdirs = &subdirs };
        platform.file.forEachEntry(dir, &walk, Walk.visit) catch |err| switch (err) {
            error.FileNotFound => {
                report(.warn, .{ .event = .texture_dir_not_found, .path = dir });
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                report(.warn, .{ .event = .texture_dir_unreadable, .path = dir, .reason = err });
                return;
            },
        };
        if (depth + 1 >= max_search_depth) return;
        for (subdirs.items) |sub| try self.indexDirectory(sub, depth + 1);
    }

    /// Full path of a texture file by name (case-insensitive), or null.
    fn classifyDdsAlpha(self: *Loader, path: []const u8) image.dds.AlphaKind {
        const mark = self.temp.mark();
        defer self.temp.resetTo(mark);
        const file = platform.file.File.openRead(path) catch return .@"opaque";
        defer file.close();
        const size = file.size() catch return .@"opaque";
        if (size < 128 or size > 64 << 20) return .@"opaque";
        const bytes = self.temp.allocSlice(u8, @intCast(size)) catch return .@"opaque";
        file.readAll(bytes) catch return .@"opaque";
        return image.dds.classifyAlpha(bytes);
    }

    fn ddsHasNonZeroRed(self: *Loader, path: []const u8) bool {
        const mark = self.temp.mark();
        defer self.temp.resetTo(mark);
        const file = platform.file.File.openRead(path) catch return false;
        defer file.close();
        const size = file.size() catch return false;
        if (size < 128 or size > 64 << 20) return false;
        const bytes = self.temp.allocSlice(u8, @intCast(size)) catch return false;
        file.readAll(bytes) catch return false;
        return image.dds.hasNonZeroRed(bytes);
    }

    fn findFile(self: *Loader, file_name: []const u8) !?[]const u8 {
        if (file_name.len == 0) return null;
        const key = try std.ascii.allocLowerString(self.temp.allocator(), file_name);
        return self.files.get(key);
    }

    // ------------------------------------------------------------ materials

    fn loadMaterials(self: *Loader) !void {
        const lists = self.fbx.unnamed_0.unnamed_0;
        const fbx_materials = parse.slice(lists.materials);
        try self.materials.ensureTotalCapacity(self.sa(), fbx_materials.len + 1);
        for (fbx_materials) |m| {
            self.materials.appendAssumeCapacity(try self.material(m));
        }
        for (self.material_overrides) |entry| {
            if (entry.material >= fbx_materials.len) return error.InvalidMaterialOverride;
            const target = &self.materials.items[entry.material];
            if (entry.transmission) |v| target.transmission = try unitMaterialValue(v);
            if (entry.roughness) |v| target.roughness_factor = try unitMaterialValue(v);
            if (entry.ior) |v| {
                if (!std.math.isFinite(v) or v < 1) return error.InvalidMaterialOverride;
                target.ior = v;
            }
            if (entry.thickness) |v| {
                if (!std.math.isFinite(v) or v < 0) return error.InvalidMaterialOverride;
                target.thickness = v;
            }
            if (entry.tint) |v| target.thin_transmission_tint = .{
                try unitMaterialValue(v[0]), try unitMaterialValue(v[1]), try unitMaterialValue(v[2]), 0,
            };
        }
    }

    fn unitMaterialValue(value: f32) !f32 {
        if (!std.math.isFinite(value) or value < 0 or value > 1) return error.InvalidMaterialOverride;
        return value;
    }

    fn defaultMaterial(self: *Loader) !u32 {
        if (self.default_material == none) {
            self.default_material = @intCast(self.materials.items.len);
            try self.materials.append(self.sa(), .{});
        }
        return self.default_material;
    }

    /// The file texture behind a material texture (shader textures such as a
    /// 3ds Max Normal Bump wrap the actual file).
    fn fileTexture(tex: [*c]c.ufbx_texture) ?*c.ufbx_texture {
        if (tex == null) return null;
        if (tex.*.type == c.UFBX_TEXTURE_FILE) return tex;
        const files = parse.slice(tex.*.file_textures);
        if (files.len != 0) return files[0];
        return null;
    }

    fn slotTexture(m: *c.ufbx_material, slot: Slot) ?*c.ufbx_texture {
        const maps: [*]const c.ufbx_material_map = @ptrCast(&m.pbr);
        const map = maps[@intCast(pbr_maps[@backingInt(slot)])];
        if (fileTexture(map.texture)) |t| return t;
        for (parse.slice(m.textures)) |entry| {
            const prop = parse.string(entry.material_prop);
            const leaf = if (std.mem.findScalarLast(u8, prop, '|')) |bar| prop[bar + 1 ..] else prop;
            for (prop_names[@backingInt(slot)]) |candidate| {
                if (std.ascii.eqlIgnoreCase(leaf, candidate)) {
                    if (fileTexture(entry.texture)) |t| return t;
                }
            }
        }
        return null;
    }

    fn pbrValue(m: *c.ufbx_material, index: c_int) [4]f32 {
        const maps: [*]const c.ufbx_material_map = @ptrCast(&m.pbr);
        const v: *const [4]f64 = @ptrCast(&maps[@intCast(index)].unnamed_0.value_vec4);
        return .{ @floatCast(v[0]), @floatCast(v[1]), @floatCast(v[2]), @floatCast(v[3]) };
    }

    fn pbrHasValue(m: *c.ufbx_material, index: c_int) bool {
        const maps: [*]const c.ufbx_material_map = @ptrCast(&m.pbr);
        return maps[@intCast(index)].has_value;
    }

    /// A `3dsMax|main|<name>` property (USD Preview Surface in 3ds Max), or null.
    fn maxProp(m: *c.ufbx_material, name: []const u8) ?[4]f32 {
        var buffer: [96]u8 = undefined;
        const full = std.fmt.bufPrint(&buffer, "3dsMax|main|{s}", .{name}) catch return null;
        const prop = c.ufbx_find_prop_len(&m.unnamed_0.element.props, full.ptr, full.len);
        if (prop == null) return null;
        const v = prop.*.unnamed_0.value_real_arr;
        return .{ @floatCast(v[0]), @floatCast(v[1]), @floatCast(v[2]), @floatCast(v[3]) };
    }

    /// File name of a ufbx texture (the directory part of FBX paths is the author's).
    fn textureFileName(tex: *c.ufbx_texture) []const u8 {
        var name = parse.string(tex.filename);
        if (name.len == 0) name = parse.string(tex.relative_filename);
        if (name.len == 0) name = parse.string(tex.absolute_filename);
        return baseName(name);
    }

    const Resolved = struct { path: ?[]const u8 = null, name: []const u8 = "", tex: ?*c.ufbx_texture = null };

    fn material(self: *Loader, m: *c.ufbx_material) !types.Material {
        var result: types.Material = .{};
        const mat_name = parse.string(m.unnamed_0.element.name);

        // Resolve every slot's file: material mapping first, then the naming rule.
        var resolved: [slot_count]Resolved = @splat(.{});
        var stems: [slot_count + 1][]const u8 = undefined;
        var stem_count: usize = 0;
        for (&resolved, 0..) |*r, s| {
            const tex = slotTexture(m, @fromBackingInt(@intCast(s))) orelse continue;
            r.tex = tex;
            r.name = textureFileName(tex);
            r.path = try self.findFile(r.name);
            if (r.path == null) {
                try self.noteMissing(mat_name, r.name);
            } else if (stripSuffix(stem(r.name), name_rule[s])) |prefix| {
                stems[stem_count] = prefix;
                stem_count += 1;
            }
        }
        stems[stem_count] = stripMaterialSuffix(mat_name);
        stem_count += 1;
        for (&resolved, 0..) |*r, s| {
            if (r.path != null) continue;
            // Only slots the material uses (or the core PBR set) are filled by the rule.
            const slot: Slot = @fromBackingInt(@intCast(s));
            if (r.tex == null and slot != .base_color and slot != .normal and slot != .roughness and slot != .metalness and slot != .specular and slot != .emissive) continue;
            const exts = [_][]const u8{ ".dds", ".png", ".jpg", ".jpeg", ".tga" };
            outer: for (stems[0..stem_count]) |prefix| {
                for (exts) |ext| {
                    var buffer: [512]u8 = undefined;
                    const guess = std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ prefix, name_rule[s], ext }) catch continue;
                    if (try self.findFile(guess)) |path| {
                        r.path = path;
                        r.name = try dupe(self.scratch, guess);
                        if (r.tex == null) report(.info, .{ .event = .texture_from_naming_rule, .material = mat_name, .file = guess });
                        break :outer;
                    }
                }
            }
        }

        // Scalars: ufbx's PBR values, overridden by USD Preview Surface properties.
        const base = pbrValue(m, c.UFBX_MATERIAL_PBR_BASE_COLOR);
        var base_factor: f32 = if (pbrHasValue(m, c.UFBX_MATERIAL_PBR_BASE_FACTOR)) pbrValue(m, c.UFBX_MATERIAL_PBR_BASE_FACTOR)[0] else 1;
        var color = [4]f32{ base[0] * base_factor, base[1] * base_factor, base[2] * base_factor, 1 };
        var roughness = pbrValue(m, c.UFBX_MATERIAL_PBR_ROUGHNESS)[0];
        var metalness = pbrValue(m, c.UFBX_MATERIAL_PBR_METALNESS)[0];
        const emission = pbrValue(m, c.UFBX_MATERIAL_PBR_EMISSION_COLOR);
        const emission_factor: f32 = if (pbrHasValue(m, c.UFBX_MATERIAL_PBR_EMISSION_FACTOR)) pbrValue(m, c.UFBX_MATERIAL_PBR_EMISSION_FACTOR)[0] else 1;
        var emissive = [3]f32{ emission[0] * emission_factor, emission[1] * emission_factor, emission[2] * emission_factor };
        var opacity: f32 = 1;
        if (pbrHasValue(m, c.UFBX_MATERIAL_PBR_OPACITY)) opacity = pbrValue(m, c.UFBX_MATERIAL_PBR_OPACITY)[0];
        var opacity_threshold: f32 = 0;
        if (maxProp(m, "diffuseColor")) |v| {
            base_factor = 1;
            color = .{ v[0], v[1], v[2], 1 };
            if (maxProp(m, "roughness")) |r| roughness = r[0];
            if (maxProp(m, "metallic")) |r| metalness = r[0];
            if (maxProp(m, "emissiveColor")) |e| emissive = .{ e[0], e[1], e[2] };
            if (maxProp(m, "opacity")) |o| opacity = o[0];
            if (maxProp(m, "opacityThreshold")) |t| opacity_threshold = t[0];
        }
        if (m.features.unnamed_0.unnamed_0.double_sided.enabled) result.double_sided = 1;

        const r_base = resolved[@backingInt(Slot.base_color)];
        const r_opacity = resolved[@backingInt(Slot.opacity)];
        const r_rough = resolved[@backingInt(Slot.roughness)];
        const r_metal = resolved[@backingInt(Slot.metalness)];
        const r_normal = resolved[@backingInt(Slot.normal)];
        const r_emissive = resolved[@backingInt(Slot.emissive)];
        const r_occlusion = resolved[@backingInt(Slot.occlusion)];
        const r_specular = resolved[@backingInt(Slot.specular)];

        // Base color (+ opacity map in alpha). A texture replaces the color value.
        if (r_base.path != null or r_opacity.path != null) {
            var spec: ImageSpec = .{ .paths = .{ r_base.path, null }, .swizzle = texture.identity, .kind = .srgb_color, .wrap_u = .repeat, .wrap_v = .repeat };
            if (r_opacity.path) |op| {
                if (r_base.path != null) {
                    spec.paths[1] = op;
                    spec.swizzle = .{ .r0, .g0, .b0, .r1 };
                } else {
                    spec.paths[0] = op;
                    spec.swizzle = .{ .one, .one, .one, .r0 };
                }
            }
            setWrap(&spec, r_base.tex orelse r_opacity.tex);
            result.base_color = try self.textureRef(spec, r_base.tex orelse r_opacity.tex);
            if (r_base.path != null) color = .{ 1, 1, 1, 1 };
        }
        result.base_color_factor = Vec4.init(color[0], color[1], color[2], if (r_opacity.path != null) 1 else std.math.clamp(opacity, 0, 1));
        if (r_opacity.path != null or opacity < 1) {
            if (opacity_threshold > 0) {
                result.alpha_mode = .mask;
                result.alpha_cutoff = opacity_threshold;
            } else {
                result.alpha_mode = .blend;
            }
        } else if (r_base.path) |bp| {
            // ORCA / Bistro convention: opacity is embedded in BaseColor.dds alpha channel.
            if (endsWithIgnoreCase(bp, ".dds")) {
                switch (self.classifyDdsAlpha(bp)) {
                    .@"opaque" => {},
                    .mask => {
                        result.alpha_mode = .mask;
                        result.alpha_cutoff = 0.5;
                        result.double_sided = 1;
                    },
                    .blend => {
                        result.alpha_mode = .blend;
                    },
                }
            }
        }

        // Classic Lambert/Phong multiply TransparencyFactor by TransparentColor.
        // Some exporters write a factor of one on every material and omit the
        // default black color. Modern PBR shaders author an independent weight.
        // FBX has an independent transmission color. Diffuse maps on clear
        // surfaces are often black because the material contributes no diffuse light.
        result.thin_transmission_tint = .{ 1, 1, 1, 0 };
        if (pbrHasValue(m, c.UFBX_MATERIAL_PBR_TRANSMISSION_FACTOR)) {
            const weight = pbrValue(m, c.UFBX_MATERIAL_PBR_TRANSMISSION_FACTOR)[0];
            const tint = pbrValue(m, c.UFBX_MATERIAL_PBR_TRANSMISSION_COLOR);
            const has_tint = pbrHasValue(m, c.UFBX_MATERIAL_PBR_TRANSMISSION_COLOR);
            const legacy = m.shader_type == c.UFBX_SHADER_FBX_LAMBERT or m.shader_type == c.UFBX_SHADER_FBX_PHONG;
            const strength = if (legacy)
                if (has_tint) @max(tint[0], @max(tint[1], tint[2])) else 0
            else
                1;
            result.transmission = std.math.clamp(weight * strength, 0, 1);
            if (has_tint and strength > 0) result.thin_transmission_tint = .{
                std.math.clamp(tint[0] / strength, 0, 1),
                std.math.clamp(tint[1] / strength, 0, 1),
                std.math.clamp(tint[2] / strength, 0, 1),
                0,
            };
        }
        if (pbrHasValue(m, c.UFBX_MATERIAL_PBR_SPECULAR_IOR)) {
            const ior = pbrValue(m, c.UFBX_MATERIAL_PBR_SPECULAR_IOR)[0];
            if (std.math.isFinite(ior) and ior >= 1) result.ior = ior;
        }

        // Metallic-roughness: G = roughness, B = metalness (glTF).
        // Supports New Sponza packed `<rough><metal>.png` and ORCA/Bistro packed `*_Specular.dds` (R=AO, G=Roughness, B=Metalness).
        result.roughness_factor = std.math.clamp(roughness, 0, 1);
        result.metallic_factor = std.math.clamp(metalness, 0, 1);
        const use_packed_specular = r_rough.path == null and r_metal.path == null and r_specular.path != null;
        if (r_rough.path != null or r_metal.path != null) {
            var spec: ImageSpec = .{ .paths = .{ null, null }, .swizzle = .{ .one, .one, .one, .one }, .kind = .linear, .wrap_u = .repeat, .wrap_v = .repeat };
            var packed_path: ?[]const u8 = null;
            if (r_rough.path != null and r_metal.path != null) {
                var buffer: [1024]u8 = undefined;
                const packed_name = std.fmt.bufPrint(&buffer, "{s}{s}.png", .{ stem(r_rough.name), stem(r_metal.name) }) catch "";
                packed_path = try self.findFile(packed_name);
            }
            if (packed_path) |p| {
                spec.paths[0] = p;
                spec.swizzle = .{ .one, .g0, .b0, .one };
            } else if (r_rough.path != null and r_metal.path != null) {
                spec.paths = .{ r_rough.path, r_metal.path };
                spec.swizzle = .{ .one, .r0, .r1, .one };
            } else if (r_rough.path) |p| {
                spec.paths[0] = p;
                spec.swizzle = .{ .one, .r0, .one, .one };
            } else {
                spec.paths[0] = r_metal.path;
                spec.swizzle = .{ .one, .one, .r0, .one };
            }
            setWrap(&spec, r_rough.tex orelse r_metal.tex);
            result.metallic_roughness = try self.textureRef(spec, r_rough.tex orelse r_metal.tex);
            if (r_rough.path != null) result.roughness_factor = 1;
            if (r_metal.path != null) result.metallic_factor = 1;
        } else if (use_packed_specular) {
            var spec: ImageSpec = .{ .paths = .{ r_specular.path, null }, .swizzle = .{ .one, .g0, .b0, .one }, .kind = .linear, .wrap_u = .repeat, .wrap_v = .repeat };
            setWrap(&spec, r_specular.tex);
            result.metallic_roughness = try self.textureRef(spec, r_specular.tex);
            result.roughness_factor = 1;
            result.metallic_factor = 1;
        }

        if (r_normal.path) |p| {
            // DDS normal maps (e.g. DirectX BC5/ATI2 in ORCA Bistro) store -Y in green; flip to OpenGL/glTF +Y.
            const normal_swizzle: [4]texture.Pick = if (endsWithIgnoreCase(p, ".dds"))
                .{ .r0, .inv_g0, .b0, .a0 }
            else
                texture.identity;
            var spec: ImageSpec = .{ .paths = .{ p, null }, .swizzle = normal_swizzle, .kind = .normal, .wrap_u = .repeat, .wrap_v = .repeat };
            setWrap(&spec, r_normal.tex);
            result.normal = try self.textureRef(spec, r_normal.tex);
        }
        if (r_occlusion.path) |p| {
            var spec: ImageSpec = .{ .paths = .{ p, null }, .swizzle = texture.identity, .kind = .linear, .wrap_u = .repeat, .wrap_v = .repeat };
            setWrap(&spec, r_occlusion.tex);
            result.occlusion = try self.textureRef(spec, r_occlusion.tex);
        } else if (use_packed_specular) {
            // Only bind R as AO when the packed specular texture actually contains non-zero occlusion data
            // (Bistro v5.2 leaves R = 0 unused, which would zero out all indirect lighting if bound as AO).
            const p = r_specular.path.?;
            if (!endsWithIgnoreCase(p, ".dds") or self.ddsHasNonZeroRed(p)) {
                var spec: ImageSpec = .{ .paths = .{ p, null }, .swizzle = .{ .r0, .r0, .r0, .one }, .kind = .linear, .wrap_u = .repeat, .wrap_v = .repeat };
                setWrap(&spec, r_specular.tex);
                result.occlusion = try self.textureRef(spec, r_specular.tex);
            }
        }
        if (r_emissive.path) |p| {
            var spec: ImageSpec = .{ .paths = .{ p, null }, .swizzle = texture.identity, .kind = .srgb_color, .wrap_u = .repeat, .wrap_v = .repeat };
            setWrap(&spec, r_emissive.tex);
            result.emissive = try self.textureRef(spec, r_emissive.tex);
            if (emissive[0] == 0 and emissive[1] == 0 and emissive[2] == 0) emissive = .{ 1, 1, 1 };
        }
        // glTF keeps the emissive factor in [0, 1]; the excess goes to emissive_strength.
        const peak = @max(emissive[0], @max(emissive[1], emissive[2]));
        if (peak > 1) {
            result.emissive_strength = peak;
            emissive = .{ emissive[0] / peak, emissive[1] / peak, emissive[2] / peak };
        }
        result.emissive_factor = Vec3.init(@max(emissive[0], 0), @max(emissive[1], 0), @max(emissive[2], 0));
        return result;
    }

    fn setWrap(spec: *ImageSpec, tex: ?*c.ufbx_texture) void {
        const t = tex orelse return;
        spec.wrap_u = if (t.wrap_u == c.UFBX_WRAP_CLAMP) .clamp_to_edge else .repeat;
        spec.wrap_v = if (t.wrap_v == c.UFBX_WRAP_CLAMP) .clamp_to_edge else .repeat;
    }

    fn noteMissing(self: *Loader, material_name: []const u8, file_name: []const u8) !void {
        for (self.missing.items) |known| if (std.mem.eql(u8, known, file_name)) return;
        report(.warn, .{ .event = .texture_not_found, .material = material_name, .file = file_name });
        try self.missing.append(self.sa(), try dupe(self.scratch, file_name));
    }

    fn textureRef(self: *Loader, spec: ImageSpec, tex: ?*c.ufbx_texture) !types.TextureRef {
        var ref: types.TextureRef = .{};
        for (self.image_specs.items, 0..) |known, i| {
            if (known.eql(spec)) {
                ref.texture = @intCast(i);
                break;
            }
        } else {
            ref.texture = @intCast(self.image_specs.items.len);
            try self.image_specs.append(self.sa(), spec);
            try self.textures.append(self.sa(), .{
                .image = ref.texture,
                .sampler = .{ .wrap_u = spec.wrap_u, .wrap_v = spec.wrap_v },
            });
        }
        if (tex) |t| if (t.has_uv_transform) {
            ref.uv_transform = flippedUvTransform(t.uv_to_texture);
        };
        return ref;
    }

    // ------------------------------------------------------------ meshes

    /// Build every instanced ufbx mesh (in parallel on the scheduler), then
    /// concatenate the per-mesh streams into the scene streams.
    fn loadMeshes(self: *Loader) !void {
        const lists = self.fbx.unnamed_0.unnamed_0;
        const fbx_meshes = parse.slice(lists.meshes);
        self.geometry = try self.sa().alloc(MeshGeometry, fbx_meshes.len);
        const built = try self.sa().alloc(Built, fbx_meshes.len);
        @memset(built, .{});
        defer for (built) |*b| if (b.arena) |*arena| arena.deinit() catch {};
        var jobs: MeshJobs = .{ .loader = self, .meshes = fbx_meshes, .built = built };
        if (self.options.scheduler) |s| s.parallelFor(fbx_meshes.len, 1, &jobs, MeshJobs.run) else jobs.run(0, fbx_meshes.len);

        const gpa = self.sa();
        for (built, self.geometry) |*b, *g| {
            g.* = .{ .parts = &.{} };
            if (b.err) |err| return err;
            if (b.parts.len == 0) continue;
            const base_vertex = self.positions.items.len;
            const base_index = self.indices.items.len;
            if (base_vertex + b.positions.items.len > std.math.maxInt(u32) or
                base_index + b.indices.items.len > std.math.maxInt(u32)) return error.SceneTooLarge;
            for (b.parts) |*part| {
                part.vertex_offset += @intCast(base_vertex);
                part.index_offset += @intCast(base_index);
            }
            g.parts = try gpa.dupe(Part, b.parts);
            try self.positions.appendSlice(gpa, b.positions.items);
            try self.normals.appendSlice(gpa, b.normals.items);
            try self.tangents.appendSlice(gpa, b.tangents.items);
            try self.uv0.appendSlice(gpa, b.uv0.items);
            try self.uv1.appendSlice(gpa, b.uv1.items);
            try self.colors.appendSlice(gpa, b.colors.items);
            try self.indices.appendSlice(gpa, b.indices.items);
            self.stats.generated_normals += b.generated_normals;
            self.stats.generated_tangents += b.generated_tangents;
        }
    }

    /// Material of a mesh material slot for an instance without creating the
    /// default material (read-only, used from mesh jobs).
    fn partMaterialIfAny(self: *const Loader, mesh: *c.ufbx_mesh, node: *c.ufbx_node, slot: u32) u32 {
        const node_materials = parse.slice(node.materials);
        const list = if (node_materials.len != 0) node_materials else parse.slice(mesh.materials);
        if (slot >= list.len or list[slot] == null) return none;
        const index = list[slot].*.unnamed_0.element.typed_id;
        return if (index < self.materials.items.len) index else none;
    }

    /// Output material of a mesh material slot for an instance (FBX binds materials
    /// to nodes; a node without its own list uses the mesh's).
    fn partMaterial(self: *Loader, mesh: *c.ufbx_mesh, node: *c.ufbx_node, slot: u32) !u32 {
        const node_materials = parse.slice(node.materials);
        const list = if (node_materials.len != 0) node_materials else parse.slice(mesh.materials);
        if (slot >= list.len or list[slot] == null) return self.defaultMaterial();
        return list[slot].*.unnamed_0.element.typed_id;
    }

    /// Output mesh for a node: meshes are shared between instances with the same materials.
    fn meshFor(self: *Loader, node: *c.ufbx_node) !?u32 {
        const mesh = node.mesh orelse return null;
        const g = &self.geometry[mesh.*.unnamed_0.element.typed_id];
        if (g.parts.len == 0) return null;
        const materials = try self.sa().alloc(u32, g.parts.len);
        for (g.parts, materials) |part, *m| m.* = try self.partMaterial(mesh, node, part.part_index);
        for (g.variants.items) |v| {
            if (std.mem.eql(u32, v.materials, materials)) return v.mesh;
        }
        const index: u32 = @intCast(self.meshes.items.len);
        const first: u32 = @intCast(self.primitives.items.len);
        for (g.parts, materials) |part, m| {
            try self.primitives.append(self.sa(), .{
                .bounds = part.bounds,
                .vertex_offset = part.vertex_offset,
                .vertex_count = part.vertex_count,
                .index_offset = part.index_offset,
                .index_count = part.index_count,
                .material = m,
                .attributes = part.attributes,
            });
        }
        try self.meshes.append(self.sa(), .{ .first_primitive = first, .primitive_count = @intCast(g.parts.len) });
        try g.variants.append(self.sa(), .{ .materials = materials, .mesh = index });
        return index;
    }

    // ------------------------------------------------------------ nodes

    fn includesNode(self: *const Loader, node: *const c.ufbx_node) bool {
        const prefix = self.options.exclude_node_prefix orelse return true;
        return !std.mem.startsWith(u8, parse.string(node.unnamed_0.element.name), prefix);
    }

    fn loadNodes(self: *Loader) !Aabb {
        var bounds = Aabb.empty;
        const lists = self.fbx.unnamed_0.unnamed_0;
        for (parse.slice(lists.nodes)) |node| {
            if (!self.includesNode(node)) continue;
            const index = node.*.unnamed_0.element.typed_id;
            if (try self.meshFor(node)) |mesh_index| {
                const world = matrix(node.*.geometry_to_world);
                const det = world.upperLeft().determinant();
                try self.instances.append(self.sa(), .{
                    .world = world,
                    .normal = gltf_loader.normalMatrix(world),
                    .mesh = mesh_index,
                    .node = index,
                    .flags = if (det < 0) types.InstanceFlags.mirrored else 0,
                });
                const mesh = self.meshes.items[mesh_index];
                for (self.primitives.items[mesh.first_primitive..][0..mesh.primitive_count]) |prim| {
                    if (!prim.bounds.isEmpty()) bounds = bounds.merge(prim.bounds.transform(world));
                }
            }
            if (node.*.camera) |camera| try self.cameras.append(self.sa(), self.convertCamera(camera, node));
            if (node.*.light) |light| {
                if (convertLight(light, node)) |l| try self.lights.append(self.sa(), l) else {
                    report(.warn, .{ .event = .light_type_unsupported, .type = light.*.type });
                }
            }
        }
        return bounds;
    }

    fn convertCamera(self: *Loader, camera: *c.ufbx_camera, node: *c.ufbx_node) types.Camera {
        // ufbx scales geometry but not the clip planes: convert them from file units.
        const unit: f32 = if (self.fbx.settings.unit_meters > 0) @floatCast(self.fbx.settings.unit_meters) else 1;
        const fov: *const [2]f64 = @ptrCast(&camera.field_of_view_deg);
        const ortho: *const [2]f64 = @ptrCast(&camera.orthographic_size);
        const perspective = camera.projection_mode == c.UFBX_PROJECTION_MODE_PERSPECTIVE;
        return .{
            .world = matrix(node.node_to_world),
            .kind = if (perspective) .perspective else .orthographic,
            .node = node.unnamed_0.element.typed_id,
            .yfov = if (perspective) @floatCast(fov[1] * std.math.pi / 180.0) else 0,
            .aspect_ratio = @floatCast(camera.aspect_ratio),
            .znear = @as(f32, @floatCast(camera.near_plane)) * unit,
            .zfar = @as(f32, @floatCast(camera.far_plane)) * unit,
            .xmag = if (perspective) 0 else @as(f32, @floatCast(ortho[0])) * 0.5 * unit,
            .ymag = if (perspective) 0 else @as(f32, @floatCast(ortho[1])) * 0.5 * unit,
        };
    }

    // ------------------------------------------------------------ images

    const ImageData = struct { images: []types.Image, mips: []types.MipLevel, pixels: []u8 };

    fn loadImages(self: *Loader) !ImageData {
        const specs = self.image_specs.items;
        if (!self.options.load_images or specs.len == 0) {
            const images = try self.out.allocSlice(types.Image, specs.len);
            for (specs, images, 0..) |spec, *img, i| img.* = .{
                .data_offset = 0,
                .data_size = 0,
                .width = 0,
                .height = 0,
                .first_mip = 0,
                .mip_count = 0,
                .color_space = if (spec.kind == .srgb_color) .srgb else .linear,
                .kind = spec.kind,
                .source = @intCast(i),
            };
            return .{ .images = images, .mips = &.{}, .pixels = &.{} };
        }
        const requests = try self.sa().alloc(texture.Request, specs.len);
        for (specs, requests, 0..) |spec, *request, i| {
            request.* = .{ .swizzle = spec.swizzle, .kind = spec.kind, .source = @intCast(i) };
            for (spec.paths, &request.inputs) |path, *input| {
                if (path) |p| input.* = .{ .file = p };
            }
        }
        var cook_stats: texture.Stats = .{};
        const output = try texture.cook(self.out, self.temp, requests, self.options.textureSettings(), self.options.scheduler, &cook_stats);
        self.stats.timings.image_read_ns = cook_stats.prepare_ns;
        self.stats.timings.image_process_ns = cook_stats.process_ns;
        gltf_loader.addCookStats(&self.stats, cook_stats);
        self.stats.pixel_bytes = output.pixels.len;
        return .{ .images = output.images, .mips = output.mips, .pixels = output.pixels };
    }
};

/// Streams of one ufbx mesh, built by a mesh job in its own arena.
/// Part offsets are relative to these streams until concatenation.
const Built = struct {
    arena: ?Arena = null,
    parts: []Part = &.{},
    positions: std.ArrayList(Vec3) = .empty,
    normals: std.ArrayList(Vec3) = .empty,
    tangents: std.ArrayList(Vec4) = .empty,
    uv0: std.ArrayList(Vec2) = .empty,
    uv1: std.ArrayList(Vec2) = .empty,
    colors: std.ArrayList(Vec4) = .empty,
    indices: std.ArrayList(u32) = .empty,
    generated_normals: u32 = 0,
    generated_tangents: u32 = 0,
    err: ?anyerror = null,
};

/// Reserve of each mesh job's arenas (virtual; committed on use).
const mesh_arena_reserve: usize = 8 << 30;

const MeshJobs = struct {
    loader: *const Loader,
    meshes: []const [*c]c.ufbx_mesh,
    built: []Built,

    fn run(self: *MeshJobs, start: usize, end: usize) void {
        for (start..end) |i| {
            const mesh: *c.ufbx_mesh = @as(?*c.ufbx_mesh, self.meshes[i]) orelse continue;
            const instances = parse.slice(mesh.unnamed_0.unnamed_0.instances);
            const first_node = for (instances) |node| {
                if (self.loader.includesNode(node)) break node;
            } else continue;
            const b = &self.built[i];
            b.arena = Arena.init(mesh_arena_reserve) catch |err| {
                b.err = err;
                continue;
            };
            var temp = Arena.init(mesh_arena_reserve) catch |err| {
                b.err = err;
                continue;
            };
            defer temp.deinit() catch {};
            build(self.loader, b, &temp, mesh, first_node) catch |err| {
                b.err = err;
            };
        }
    }

    fn build(loader: *const Loader, b: *Built, temp: *Arena, mesh: *c.ufbx_mesh, first_node: *c.ufbx_node) !void {
        const gpa = b.arena.?.allocator();
        var parts: std.ArrayList(Part) = .empty;
        const fbx_parts = parse.slice(mesh.material_parts);
        // The first retained instance decides the material's normal-map UV set for tangent generation.
        const triangles = try gpa.alloc(u32, mesh.max_face_triangles * 3);
        const uv_sets = parse.slice(mesh.uv_sets);
        for (fbx_parts) |part| {
            if (part.num_triangles == 0) continue;
            const mark = temp.mark();
            defer temp.resetTo(mark);
            const ta = temp.allocator();
            const corners = part.num_triangles * 3;
            if (corners > std.math.maxInt(u32)) return error.SceneTooLarge;
            var streams = try geometry.Streams.alloc(ta, corners);
            var n: usize = 0;
            var attributes: u32 = 0;
            if (mesh.vertex_normal.exists) attributes |= if (mesh.generated_normals) types.Attribute.generated_normal else types.Attribute.normal;
            if (uv_sets.len >= 1) attributes |= types.Attribute.texcoord0;
            if (uv_sets.len >= 2) attributes |= types.Attribute.texcoord1;
            if (mesh.vertex_color.exists) attributes |= types.Attribute.color0;
            for (parse.slice(part.face_indices)) |face_index| {
                const face = mesh.faces.data[face_index];
                const count = c.ufbx_triangulate_face(triangles.ptr, triangles.len, mesh, face);
                for (triangles[0 .. count * 3]) |corner| {
                    streams.positions[n] = vec3(attrib3(mesh.vertex_position, corner));
                    streams.normals[n] = if (mesh.vertex_normal.exists) normalize(vec3(attrib3(mesh.vertex_normal, corner))) else Vec3.unit_z;
                    streams.uv0[n] = if (uv_sets.len >= 1) flipV(vec2(attrib2(uv_sets[0].vertex_uv, corner))) else Vec2.zero;
                    streams.uv1[n] = if (uv_sets.len >= 2) flipV(vec2(attrib2(uv_sets[1].vertex_uv, corner))) else Vec2.zero;
                    streams.colors[n] = if (mesh.vertex_color.exists) vec4(attrib4(mesh.vertex_color, corner)) else Vec4.init(1, 1, 1, 1);
                    streams.tangents[n] = Vec4.init(1, 0, 0, 1);
                    n += 1;
                }
            }
            streams = shrink(streams, n);
            if (n == 0) continue;
            if (!mesh.vertex_normal.exists) {
                geometry.flatNormals(streams);
                attributes |= types.Attribute.generated_normal;
            }
            if (attributes & types.Attribute.generated_normal != 0) b.generated_normals += 1;
            if (loader.options.generate_tangents) {
                const mat_index = loader.partMaterialIfAny(mesh, first_node, part.index);
                const materials = loader.materials.items;
                const set = if (mat_index != none and materials[mat_index].normal.texture != none) materials[mat_index].normal.texcoord else 0;
                const has_uv = (set == 0 and uv_sets.len >= 1) or (set == 1 and uv_sets.len >= 2);
                if (has_uv) {
                    try geometry.mikkTangents(temp, streams, if (set == 0) streams.uv0 else streams.uv1);
                } else {
                    geometry.fallbackTangents(streams);
                }
                attributes |= types.Attribute.generated_tangent;
                b.generated_tangents += 1;
            }
            const welded = try geometry.weld(ta, streams);
            const vertex_offset = b.positions.items.len;
            if (vertex_offset + welded.streams.len() > std.math.maxInt(u32) or
                b.indices.items.len + welded.indices.len > std.math.maxInt(u32)) return error.SceneTooLarge;
            var bounds = Aabb.empty;
            for (welded.streams.positions) |p| {
                if (std.math.isFinite(p.x) and std.math.isFinite(p.y) and std.math.isFinite(p.z)) bounds = bounds.extend(p);
            }
            try parts.append(gpa, .{
                .part_index = part.index,
                .vertex_offset = @intCast(vertex_offset),
                .vertex_count = @intCast(welded.streams.len()),
                .index_offset = @intCast(b.indices.items.len),
                .index_count = @intCast(welded.indices.len),
                .bounds = bounds,
                .attributes = attributes,
            });
            try b.positions.appendSlice(gpa, welded.streams.positions);
            try b.normals.appendSlice(gpa, welded.streams.normals);
            try b.tangents.appendSlice(gpa, welded.streams.tangents);
            try b.uv0.appendSlice(gpa, welded.streams.uv0);
            try b.uv1.appendSlice(gpa, welded.streams.uv1);
            try b.colors.appendSlice(gpa, welded.streams.colors);
            try b.indices.appendSlice(gpa, welded.indices);
        }
        b.parts = parts.items;
    }
};

fn convertLight(light: *c.ufbx_light, node: *c.ufbx_node) ?types.Light {
    const kind: types.LightKind = switch (light.type) {
        c.UFBX_LIGHT_POINT => .point,
        c.UFBX_LIGHT_DIRECTIONAL => .directional,
        c.UFBX_LIGHT_SPOT => .spot,
        else => return null,
    };
    const world = matrix(node.node_to_world);
    const dir = world.transformDir(vec3(light.local_direction));
    const len_sq = dir.lengthSq();
    // FBX cone angles are full angles in degrees; glTF uses half angles in radians.
    const to_half_radians = std.math.pi / 360.0;
    return .{
        .position = world.getTranslation(),
        .kind = kind,
        .direction = if (len_sq > 0) dir.scale(1.0 / @sqrt(len_sq)) else Vec3.forward,
        .range = 0,
        .color = vec3(light.color),
        .intensity = @floatCast(light.intensity),
        .inner_cone_angle = if (kind == .spot) @floatCast(light.inner_angle * to_half_radians) else 0,
        .outer_cone_angle = if (kind == .spot) @floatCast(light.outer_angle * to_half_radians) else 0,
        .node = node.unnamed_0.element.typed_id,
    };
}

// ---------------------------------------------------------------- helpers

fn endsWithIgnoreCase(text: []const u8, suffix: []const u8) bool {
    if (text.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(text[text.len - suffix.len ..], suffix);
}

fn attrib3(a: c.ufbx_vertex_vec3, corner: u32) c.ufbx_vec3 {
    return a.values.data[a.indices.data[corner]];
}
fn attrib2(a: c.ufbx_vertex_vec2, corner: u32) c.ufbx_vec2 {
    return a.values.data[a.indices.data[corner]];
}
fn attrib4(a: c.ufbx_vertex_vec4, corner: u32) c.ufbx_vec4 {
    return a.values.data[a.indices.data[corner]];
}

fn vec2(v: c.ufbx_vec2) Vec2 {
    const a: *const [2]f64 = @ptrCast(&v);
    return Vec2.init(@floatCast(a[0]), @floatCast(a[1]));
}
fn vec3(v: c.ufbx_vec3) Vec3 {
    const a: *const [3]f64 = @ptrCast(&v);
    return Vec3.init(@floatCast(a[0]), @floatCast(a[1]), @floatCast(a[2]));
}
fn vec4(v: c.ufbx_vec4) Vec4 {
    const a: *const [4]f64 = @ptrCast(&v);
    return Vec4.init(@floatCast(a[0]), @floatCast(a[1]), @floatCast(a[2]), @floatCast(a[3]));
}

fn normalize(v: Vec3) Vec3 {
    const len_sq = v.lengthSq();
    if (!(len_sq > 1e-20) or !std.math.isFinite(len_sq)) return Vec3.unit_z;
    return v.scale(1.0 / @sqrt(len_sq));
}

/// FBX UVs have their origin at the bottom left; glTF (and Kestrel) at the top left.
fn flipV(uv: Vec2) Vec2 {
    return Vec2.init(uv.x, 1.0 - uv.y);
}

/// ufbx 3x4 column-major matrix -> Mat4.
fn matrix(m: c.ufbx_matrix) Mat4 {
    const a: *const [12]f64 = @ptrCast(&m);
    var out = Mat4.identity;
    for (0..4) |col| {
        for (0..3) |row| out.m[col * 4 + row] = @floatCast(a[col * 3 + row]);
    }
    return out;
}

/// The FBX UV -> texture transform expressed for flipped V on both sides:
/// T' = F * T * F with F(u, v) = (u, 1 - v). Returned as the column-major 3x2 of `TextureRef`.
fn flippedUvTransform(m: c.ufbx_matrix) [6]f32 {
    const a: *const [12]f64 = @ptrCast(&m);
    // 2D affine part: uv' = (a0, a1) * u + (a3, a4) * v + (a9, a10).
    const t = [6]f64{ a[0], a[1], a[3], a[4], a[9], a[10] };
    // F * T * F: u' = t0 u + t2 (1 - v) + t4; v' = 1 - (t1 u + t3 (1 - v) + t5).
    return .{
        @floatCast(t[0]),
        @floatCast(-t[1]),
        @floatCast(-t[2]),
        @floatCast(t[3]),
        @floatCast(t[2] + t[4]),
        @floatCast(1.0 - t[3] - t[5]),
    };
}

fn shrink(s: geometry.Streams, n: usize) geometry.Streams {
    return .{
        .positions = s.positions[0..n],
        .normals = s.normals[0..n],
        .tangents = s.tangents[0..n],
        .uv0 = s.uv0[0..n],
        .uv1 = s.uv1[0..n],
        .colors = s.colors[0..n],
    };
}

fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.findLastAny(u8, path, "/\\") orelse return path;
    return path[slash + 1 ..];
}

/// File name without its extension.
fn stem(name: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return name;
    return name[0..dot];
}

fn stripSuffix(name: []const u8, suffix: []const u8) ?[]const u8 {
    if (name.len <= suffix.len or !std.ascii.endsWithIgnoreCase(name, suffix)) return null;
    return name[0 .. name.len - suffix.len];
}

/// Material names in New Sponza end in "_usd"; textures do not.
fn stripMaterialSuffix(name: []const u8) []const u8 {
    for ([_][]const u8{ "_usd", "_mat", "_material" }) |suffix| {
        if (stripSuffix(name, suffix)) |s| return s;
    }
    return name;
}

fn dupe(arena: *Arena, s: []const u8) ![]const u8 {
    const copy = try arena.allocSlice(u8, s.len);
    @memcpy(copy, s);
    return copy;
}

fn report(comptime level: log.Level, fields: anytype) void {
    if (builtin.is_test) return;
    log.write(level, .fbx, fields);
}

fn lap(stage: *time.Ticks) u64 {
    const now = time.now();
    const ns = time.ticksToNs(now - stage.*);
    stage.* = now;
    return ns;
}

test "uv transform conjugation by the V flip" {
    // A pure V offset of 0.25 in FBX space becomes -0.25 in flipped space.
    var m = std.mem.zeroes(c.ufbx_matrix);
    const a: *[12]f64 = @ptrCast(&m);
    a[0] = 1;
    a[4] = 1;
    a[10] = 0.25;
    const t = flippedUvTransform(m);
    try std.testing.expectEqualSlices(f32, &.{ 1, 0, 0, 1, 0, -0.25 }, &t);
    // Scale by 2 in V: v_tex = 2 v -> flipped: v' = 1 - 2 (1 - v) = 2 v - 1.
    a[10] = 0;
    a[4] = 2;
    const s = flippedUvTransform(m);
    try std.testing.expectEqualSlices(f32, &.{ 1, 0, 0, 2, 0, -1 }, &s);
}

test "naming helpers" {
    try std.testing.expectEqualStrings("a_BaseColor.png", baseName("C:\\x\\y/a_BaseColor.png"));
    try std.testing.expectEqualStrings("a_BaseColor", stem("a_BaseColor.png"));
    try std.testing.expectEqualStrings("brick", stripSuffix("brick_basecolor", "_BaseColor").?);
    try std.testing.expectEqualStrings("floor_01", stripMaterialSuffix("floor_01_usd"));
}
