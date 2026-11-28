//! The subset of the glTF 2.0 JSON schema the loader reads. Parsed with
//! `std.json` (unknown fields are ignored). Field names follow the spec.

const std = @import("std");

pub const Document = struct {
    asset: Asset,
    extensionsUsed: []const []const u8 = &.{},
    extensionsRequired: []const []const u8 = &.{},
    scene: ?u32 = null,
    scenes: []const SceneDef = &.{},
    nodes: []const Node = &.{},
    meshes: []const Mesh = &.{},
    accessors: []const Accessor = &.{},
    bufferViews: []const BufferView = &.{},
    buffers: []const Buffer = &.{},
    images: []const Image = &.{},
    samplers: []const Sampler = &.{},
    textures: []const Texture = &.{},
    materials: []const Material = &.{},
    cameras: []const Camera = &.{},
    extensions: ?DocumentExtensions = null,
};

pub const Asset = struct {
    version: []const u8,
    minVersion: ?[]const u8 = null,
};

pub const SceneDef = struct {
    nodes: []const u32 = &.{},
};

pub const Node = struct {
    camera: ?u32 = null,
    children: []const u32 = &.{},
    mesh: ?u32 = null,
    matrix: ?[16]f32 = null,
    rotation: ?[4]f32 = null,
    scale: ?[3]f32 = null,
    translation: ?[3]f32 = null,
    extensions: ?NodeExtensions = null,
};

pub const NodeExtensions = struct {
    KHR_lights_punctual: ?struct { light: u32 } = null,
};

pub const Mesh = struct {
    primitives: []const Primitive,
};

pub const Primitive = struct {
    attributes: Attributes,
    indices: ?u32 = null,
    material: ?u32 = null,
    mode: u32 = 4,
};

pub const Attributes = struct {
    POSITION: ?u32 = null,
    NORMAL: ?u32 = null,
    TANGENT: ?u32 = null,
    TEXCOORD_0: ?u32 = null,
    TEXCOORD_1: ?u32 = null,
    COLOR_0: ?u32 = null,
};

pub const Accessor = struct {
    bufferView: ?u32 = null,
    byteOffset: u64 = 0,
    componentType: u32,
    normalized: bool = false,
    count: u64,
    type: []const u8,
    max: ?[]const f64 = null,
    min: ?[]const f64 = null,
    sparse: ?Sparse = null,
};

pub const Sparse = struct {
    count: u64,
    indices: struct {
        bufferView: u32,
        byteOffset: u64 = 0,
        componentType: u32,
    },
    values: struct {
        bufferView: u32,
        byteOffset: u64 = 0,
    },
};

pub const BufferView = struct {
    buffer: u32,
    byteOffset: u64 = 0,
    byteLength: u64,
    byteStride: ?u32 = null,
};

pub const Buffer = struct {
    uri: ?[]const u8 = null,
    byteLength: u64,
};

pub const Image = struct {
    uri: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    bufferView: ?u32 = null,
};

pub const Sampler = struct {
    magFilter: ?u32 = null,
    minFilter: ?u32 = null,
    wrapS: u32 = 10497,
    wrapT: u32 = 10497,
};

pub const Texture = struct {
    sampler: ?u32 = null,
    source: ?u32 = null,
};

pub const TextureTransform = struct {
    offset: [2]f32 = .{ 0, 0 },
    rotation: f32 = 0,
    scale: [2]f32 = .{ 1, 1 },
    texCoord: ?u32 = null,
};

pub const TextureInfoExtensions = struct {
    KHR_texture_transform: ?TextureTransform = null,
};

pub const TextureInfo = struct {
    index: u32,
    texCoord: u32 = 0,
    /// normalTexture only.
    scale: f32 = 1,
    /// occlusionTexture only.
    strength: f32 = 1,
    extensions: ?TextureInfoExtensions = null,
};

pub const PbrMetallicRoughness = struct {
    baseColorFactor: [4]f32 = .{ 1, 1, 1, 1 },
    baseColorTexture: ?TextureInfo = null,
    metallicFactor: f32 = 1,
    roughnessFactor: f32 = 1,
    metallicRoughnessTexture: ?TextureInfo = null,
};

pub const MaterialExtensions = struct {
    KHR_materials_emissive_strength: ?struct { emissiveStrength: f32 = 1 } = null,
    KHR_materials_transmission: ?struct {
        transmissionFactor: f32 = 0,
        transmissionTexture: ?TextureInfo = null,
    } = null,
    KHR_materials_ior: ?struct { ior: f32 = 1.5 } = null,
    KHR_materials_volume: ?struct {
        thicknessFactor: f32 = 0,
        thicknessTexture: ?TextureInfo = null,
        attenuationDistance: ?f32 = null,
        attenuationColor: [3]f32 = @splat(1),
    } = null,
};

pub const Material = struct {
    pbrMetallicRoughness: ?PbrMetallicRoughness = null,
    normalTexture: ?TextureInfo = null,
    occlusionTexture: ?TextureInfo = null,
    emissiveTexture: ?TextureInfo = null,
    emissiveFactor: [3]f32 = .{ 0, 0, 0 },
    alphaMode: []const u8 = "OPAQUE",
    alphaCutoff: f32 = 0.5,
    doubleSided: bool = false,
    extensions: ?MaterialExtensions = null,
};

pub const Camera = struct {
    type: []const u8,
    perspective: ?struct {
        aspectRatio: ?f32 = null,
        yfov: f32,
        zfar: ?f32 = null,
        znear: f32,
    } = null,
    orthographic: ?struct {
        xmag: f32,
        ymag: f32,
        zfar: f32,
        znear: f32,
    } = null,
};

pub const DocumentExtensions = struct {
    KHR_lights_punctual: ?struct { lights: []const Light = &.{} } = null,
};

pub const Light = struct {
    type: []const u8,
    color: [3]f32 = .{ 1, 1, 1 },
    intensity: f32 = 1,
    range: ?f32 = null,
    spot: ?struct {
        innerConeAngle: f32 = 0,
        outerConeAngle: f32 = std.math.pi / 4.0,
    } = null,
};

pub const parse_options: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .duplicate_field_behavior = .use_last,
};
