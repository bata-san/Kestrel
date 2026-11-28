//! Output of the glTF loader: flat, GPU-independent arrays that reference each
//! other by index. Everything lives in the arena passed to the loader and is
//! released with it.

const core = @import("core");
const image = @import("../image/root.zig");

const math = core.math;
const Vec2 = math.Vec2;
const Vec3 = math.Vec3;
const Vec4 = math.Vec4;
const Mat4 = math.Mat4;
const Aabb = math.Aabb;

/// Index value meaning "no reference".
pub const none: u32 = 0xffff_ffff;

pub const MipLevel = image.MipLevel;
pub const ImageKind = image.Kind;

/// A mesh is a contiguous range of primitives.
pub const Mesh = extern struct {
    first_primitive: u32,
    primitive_count: u32,
};

/// Bits of `Primitive.attributes`: which streams came from the file. Streams
/// that are not set hold generated (normal, tangent) or default values.
pub const Attribute = struct {
    pub const normal: u32 = 1 << 0;
    pub const tangent: u32 = 1 << 1;
    pub const texcoord0: u32 = 1 << 2;
    pub const texcoord1: u32 = 1 << 3;
    pub const color0: u32 = 1 << 4;
    /// Normals were generated (flat).
    pub const generated_normal: u32 = 1 << 8;
    /// Tangents were generated with MikkTSpace.
    pub const generated_tangent: u32 = 1 << 9;
};

/// A triangle list. Indices are relative to `vertex_offset` (use it as the base
/// vertex of an indexed draw); all vertex streams share the same vertex index.
pub const Primitive = extern struct {
    bounds: Aabb,
    vertex_offset: u32,
    vertex_count: u32,
    index_offset: u32,
    index_count: u32,
    /// Index into `Scene.materials`; always valid (a default material is added when needed).
    material: u32,
    attributes: u32,
};

pub const AlphaMode = enum(u32) { @"opaque", mask, blend };

/// A material texture slot. `texture == none` means the slot is unused.
pub const TextureRef = extern struct {
    texture: u32 = none,
    /// Which UV set to sample: 0 = `texcoords0`, 1 = `texcoords1`.
    texcoord: u32 = 0,
    /// KHR_texture_transform as a column-major 3x2 matrix:
    /// uv' = (m[0], m[1]) * u + (m[2], m[3]) * v + (m[4], m[5]).
    uv_transform: [6]f32 = .{ 1, 0, 0, 1, 0, 0 },
};

/// glTF metallic-roughness material. Factors multiply the texture values.
pub const Material = extern struct {
    base_color_factor: Vec4 = .{ .x = 1, .y = 1, .z = 1, .w = 1 },
    emissive_factor: Vec3 = Vec3.zero,
    /// KHR_materials_emissive_strength (1 when absent).
    emissive_strength: f32 = 1,
    metallic_factor: f32 = 1,
    roughness_factor: f32 = 1,
    normal_scale: f32 = 1,
    occlusion_strength: f32 = 1,
    alpha_cutoff: f32 = 0.5,
    alpha_mode: AlphaMode = .@"opaque",
    double_sided: u32 = 0,
    /// Optical transmission is independent of the geometric coverage in base alpha.
    transmission: f32 = 0,
    ior: f32 = 1.5,
    /// Zero represents a thin surface. Positive thickness is the fallback path length for a volume.
    thickness: f32 = 0,
    attenuation_color: Vec3 = Vec3.splatValue(1),
    attenuation_inv_distance: f32 = 0,
    /// RGB is the thin-surface transmission tint. W selects base-color tinting as used by glTF.
    thin_transmission_tint: [4]f32 = .{ 1, 1, 1, 1 },
    /// sRGB image. RGB = base color, A = alpha.
    base_color: TextureRef = .{},
    /// Linear image. G = roughness, B = metallic.
    metallic_roughness: TextureRef = .{},
    /// Linear image, tangent space, RGB = n * 0.5 + 0.5.
    normal: TextureRef = .{},
    /// Linear image. R = occlusion.
    occlusion: TextureRef = .{},
    /// sRGB image.
    emissive: TextureRef = .{},
    transmission_map: TextureRef = .{},
    thickness_map: TextureRef = .{},

    pub fn hasOpticalTransmission(self: Material) bool {
        // A fully metallic material has no dielectric lobe. A metallic
        // texture can still expose dielectric areas when its factor is one.
        return self.transmission > 0 and (self.metallic_factor < 1 or self.metallic_roughness.texture != none);
    }

    pub fn needsTransparentPass(self: Material) bool {
        return self.alpha_mode == .blend or self.hasOpticalTransmission();
    }
};

pub const Filter = enum(u32) { nearest, linear };
pub const Wrap = enum(u32) { repeat, clamp_to_edge, mirrored_repeat };

pub const Sampler = extern struct {
    mag_filter: Filter = .linear,
    min_filter: Filter = .linear,
    mipmap_mode: Filter = .linear,
    /// false when the glTF min filter asks for no mipmapping (NEAREST / LINEAR).
    use_mips: u32 = 1,
    wrap_u: Wrap = .repeat,
    wrap_v: Wrap = .repeat,
};

pub const ColorSpace = enum(u32) { srgb, linear };

/// Texel encoding of an image's data in `Scene.pixels`.
/// `rgba8`: 4 bytes per texel, rows packed. Upload as `R8G8B8A8_SRGB` / `_UNORM` by color space.
/// `bc7`: 16-byte 4x4 blocks. Upload as `BC7_SRGB_BLOCK` / `BC7_UNORM_BLOCK` by color space.
/// `bc5`: 16-byte 4x4 blocks (RG only, normal maps; z is reconstructed). Always `BC5_UNORM_BLOCK`.
/// Block-compressed mips are padded up to whole blocks; `MipLevel.width/height` stay the texel size.
pub const ImageFormat = enum(u32) { rgba8, bc7, bc5 };

pub const Texture = extern struct {
    image: u32,
    sampler: Sampler,
};

/// Image with its full mip chain in `Scene.pixels` (encoding given by `format`).
pub const Image = extern struct {
    /// Offset of mip 0 in `Scene.pixels`; the chain is contiguous.
    data_offset: u64,
    data_size: u64,
    width: u32,
    height: u32,
    /// First entry in `Scene.mips` (mip offsets there are absolute in `Scene.pixels`).
    first_mip: u32,
    mip_count: u32,
    /// sRGB or linear; combined with `format` to pick the Vulkan format.
    color_space: ColorSpace,
    kind: ImageKind,
    /// glTF image index this was decoded from.
    source: u32,
    format: ImageFormat = .rgba8,
};

pub const InstanceFlags = struct {
    /// The world matrix has a negative determinant: triangle winding is flipped.
    pub const mirrored: u32 = 1 << 0;
};

/// A mesh placed in the world. One per node that has a mesh.
pub const Instance = extern struct {
    world: Mat4,
    /// Inverse transpose of the upper 3x3 of `world`, stored in a Mat4 (w column zero).
    normal: Mat4,
    mesh: u32,
    node: u32,
    flags: u32,
    _pad: u32 = 0,
};

pub const CameraKind = enum(u32) { perspective, orthographic };

/// A camera placed in the world. The camera looks down its local -Z with +Y up.
pub const Camera = extern struct {
    world: Mat4,
    kind: CameraKind,
    node: u32,
    /// Perspective: vertical field of view in radians.
    yfov: f32,
    /// Perspective: width / height, 0 when the file leaves it to the viewport.
    aspect_ratio: f32,
    znear: f32,
    /// +inf for an infinite perspective projection.
    zfar: f32,
    /// Orthographic half extents.
    xmag: f32,
    ymag: f32,
};

pub const LightKind = enum(u32) { directional, point, spot };

/// KHR_lights_punctual light placed in the world.
pub const Light = extern struct {
    position: Vec3,
    kind: LightKind,
    /// World-space direction the light points to (local -Z), normalized.
    direction: Vec3,
    /// 0 means infinite range.
    range: f32,
    /// Linear RGB.
    color: Vec3,
    /// Directional: lux. Point and spot: candela.
    intensity: f32,
    inner_cone_angle: f32,
    outer_cone_angle: f32,
    node: u32,
    _pad: u32 = 0,
};

/// Wall-clock time spent in each loading stage.
pub const LoadTimings = struct {
    json_ns: u64 = 0,
    buffers_ns: u64 = 0,
    meshes_ns: u64 = 0,
    /// Reading (or locating) encoded image bytes and parsing their headers.
    image_read_ns: u64 = 0,
    /// Wall time of decoding plus mip generation for all images.
    image_process_ns: u64 = 0,
    /// Sum over images of decode time (CPU time when run in parallel).
    image_decode_ns: u64 = 0,
    /// Sum over images of mip generation time (CPU time when run in parallel).
    mip_ns: u64 = 0,
    scene_ns: u64 = 0,
    total_ns: u64 = 0,
    /// FBX: ufbx parsing (including unit / axis conversion).
    parse_ns: u64 = 0,
    /// Sum over images of hashing the source bytes (cache key).
    image_hash_ns: u64 = 0,
    /// Sum over images of BC7 / BC5 compression time.
    compress_ns: u64 = 0,
    /// Sum over images of cache lookups (read + validate + copy).
    cache_read_ns: u64 = 0,
    /// Sum over images of writing cache entries.
    cache_write_ns: u64 = 0,
};

pub const LoadStats = struct {
    timings: LoadTimings = .{},
    /// Primitives that were not triangles (points, lines) and were skipped.
    skipped_primitives: u32 = 0,
    generated_normals: u32 = 0,
    generated_tangents: u32 = 0,
    /// glTF images not referenced by any material (not decoded).
    unused_images: u32 = 0,
    file_bytes: u64 = 0,
    pixel_bytes: u64 = 0,
    /// Encoded bytes of all source images read for cooking.
    image_source_bytes: u64 = 0,
    cache_hits: u32 = 0,
    cache_misses: u32 = 0,
    /// Cache entries that were invalid (corrupt, truncated) and rebuilt.
    cache_rejected: u32 = 0,
    /// FBX: texture files referenced by materials that were not found (slots left empty).
    /// The strings live in the output arena.
    missing_textures: []const []const u8 = &.{},
};

pub const Scene = struct {
    meshes: []Mesh,
    primitives: []Primitive,
    /// Vertex streams (SoA). All have the same length; a primitive owns
    /// [vertex_offset, vertex_offset + vertex_count) in each of them.
    positions: []Vec3,
    normals: []Vec3,
    /// xyz = tangent, w = bitangent sign: bitangent = cross(normal, tangent.xyz) * w.
    tangents: []Vec4,
    texcoords0: []Vec2,
    texcoords1: []Vec2,
    /// Linear RGBA, (1, 1, 1, 1) when the primitive has no COLOR_0.
    colors: []Vec4,
    indices: []u32,
    materials: []Material,
    textures: []Texture,
    images: []Image,
    mips: []MipLevel,
    /// Texel data of every image and mip level (see `Image.format`).
    pixels: []u8,
    instances: []Instance,
    cameras: []Camera,
    lights: []Light,
    /// World-space bounds of all instances.
    bounds: Aabb,
    stats: LoadStats,

    pub fn triangleCount(self: *const Scene) u64 {
        return self.indices.len / 3;
    }
};
