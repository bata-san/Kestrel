const std = @import("std");

pub const Vertex = extern struct { position: [4]f32, surface: [4]f32 };
pub const Instance = extern struct { center: [3]f32, image: u32 };
pub const CubePush = extern struct {
    vertices: Address(Vertex),
    instances: Address(Instance),
    mesh_indices: Address(u32),
    inverse_aspect: f32,
    sampler_index: u32,
};
pub const Mode = enum(u32) { extract, downsample, upsample, composite };
pub const Extent = extern struct { width: u32, height: u32 };
pub const PostPush = extern struct {
    source: u32,
    base: u32 = 0,
    destination: u32 = 0,
    mode: Mode = .extract,
    input_size: Extent,
    output_size: Extent,
    adapted: Address([2]f32) = .{ .value = 0 },
    ev100: f32 = 14,
    compensation: f32 = 0,
    automatic: u32 = 0,
    padding: u32 = 0,
};

pub fn Address(comptime T: type) type {
    return extern struct {
        value: u64,
        pub const pointee = T;
    };
}

pub const Matrix = extern struct {
    c0: [4]f32,
    c1: [4]f32,
    c2: [4]f32,
    c3: [4]f32,

    pub fn from(m: [16]f32) Matrix {
        return .{ .c0 = m[0..4].*, .c1 = m[4..8].*, .c2 = m[8..12].*, .c3 = m[12..16].* };
    }
};
pub const SurfaceMap = extern struct {
    image: u32 = 0xffffffff,
    sampler_index: u32 = 0,
    uv_set: u32 = 0,
    reconstruct_z: u32 = 0,
    uv_linear: [4]f32 = .{ 1, 0, 0, 1 },
    uv_offset: [2]f32 = .{ 0, 0 },
};
pub const Surface = extern struct {
    base: [4]f32 = @splat(1),
    emission: [3]f32 = @splat(0),
    roughness: f32 = 1,
    metallic: f32 = 1,
    normal_scale: f32 = 1,
    occlusion_strength: f32 = 1,
    cutoff: f32 = 0.5,
    alpha: u32 = 0,
    two_sided: u32 = 0,
    transmission: f32 = 0,
    ior: f32 = 1.5,
    thickness: f32 = 0,
    /// Precomputed once from IOR for forward shading and secondary hits.
    dielectric_f0: f32 = 0.04,
    attenuation: [4]f32 = .{ 1, 1, 1, 0 },
    thin_transmission_tint: [4]f32 = .{ 1, 1, 1, 1 },
    base_map: SurfaceMap = .{},
    mr_map: SurfaceMap = .{},
    normal_map: SurfaceMap = .{},
    ao_map: SurfaceMap = .{},
    emission_map: SurfaceMap = .{},
    transmission_map: SurfaceMap = .{},
    thickness_map: SurfaceMap = .{},
};
pub const Placement = extern struct { world: Matrix, normal: Matrix, flags: u32 };
pub const Punctual = extern struct {
    position: [3]f32 = @splat(0),
    kind: u32 = 0,
    direction: [3]f32,
    range: f32 = 0,
    color: [3]f32 = @splat(1),
    intensity: f32,
    inner_cos: f32 = 1,
    outer_cos: f32 = 0,
};
pub const DebugVertex = extern struct { position: [3]f32, color: [3]f32 };
pub const SceneStreams = extern struct {
    positions: Address(f32),
    normals: Address(f32),
    tangents: Address([4]f32),
    uv0: Address([2]f32),
    uv1: Address([2]f32),
    colors: Address([4]f32),
    surfaces: Address(Surface),
    placements: Address(Placement),
    lights: Address(Punctual),
    lines: Address(DebugVertex),
    indices: Address(u32) = .{ .value = 0 },
    rt_instances: Address(RtInstance) = .{ .value = 0 },
    emissive_lights: Address(EmissiveLight) = .{ .value = 0 },
    emissive_grid: Address([4]u32) = .{ .value = 0 },
    emissive_grid_min: [3]f32 = @splat(0),
    emissive_count: u32 = 0,
    emissive_grid_inv_size: [3]f32 = @splat(0),
    rt_instance_count: u32 = 0,
    light_count: u32,
    padding: u32 = 0,
};
pub const hdr_unit = 1024;

pub const ScenePush = extern struct {
    vp: Matrix,
    streams: Address(SceneStreams),
    dfg: Address([2]f32),
    frame: Address(LightingFrame),
    shadows: [4]u32 = @splat(0),
    instance_id: u32 = 0,
    material_id: u32 = 0,
    debug_view: u32 = 0,
    vertex_base: u32 = 0,
    /// GTAO for the opaque permutation, current opaque HDR for the transparent permutation.
    gtao_or_backdrop_image: u32 = 0xffffffff,
    gi_image: u32 = 0xffffffff,
};
pub const RtInstance = extern struct {
    first_index: u32,
    vertex_base: u32,
    material_id: u32,
    placement_id: u32,
};
pub const EmissiveLight = extern struct {
    position: [3]f32,
    radius: f32,
    radiance: [3]f32,
    range: f32,
};
pub const ReflectionInfo = extern struct {
    ssr_image: u32 = 0xffffffff,
    color_image: u32 = 0xffffffff,
    depth_image: u32 = 0xffffffff,
    flags: u32 = 0,
};
pub const LightingFrame = extern struct {
    environment: Address([4]f32),
    aerial: Address(AerialSample),
    voxel_mip0: Address([4]f32) = .{ .value = 0 },
    voxel_mip1: Address([4]f32) = .{ .value = 0 },
    reflection: Address(ReflectionInfo) = .{ .value = 0 },
    padding0: u32 = 0,
    padding1: u32 = 0,
    vp: Matrix,
    prev_vp: Matrix,
    inverse_vp: Matrix,
    shadow0: Matrix,
    shadow1: Matrix,
    shadow2: Matrix,
    shadow3: Matrix,
    splits: [4]f32,
    texels: [4]f32,
    eye: [3]f32,
    orthographic: u32,
    view_direction: [3]f32,
    near_plane: f32,
    sun: [3]f32,
    shadow_size: u32,
    grid_origin: [3]f32 = @splat(0),
    voxel_size: f32 = 0.25,
    viewport: Extent,
    mip_bias: f32 = 0,
    frame_index: u32 = 0,
};
pub const AerialSample = extern struct { radiance: [4]f32, transmittance: [4]f32 };
pub const AtmospherePush = extern struct {
    transmittance: Address([4]f32) = .{ .value = 0 },
    scattering: Address([4]f32) = .{ .value = 0 },
    sky: Address([4]f32) = .{ .value = 0 },
    cube: Address([4]f32) = .{ .value = 0 },
    environment: Address([4]f32) = .{ .value = 0 },
    aerial: Address(AerialSample) = .{ .value = 0 },
    frame: Address(LightingFrame) = .{ .value = 0 },
    sun: [3]f32 = @splat(0),
    altitude: f32 = 0,
    debug_view: u32 = 0,
    padding: u32 = 0,
};
pub const DfgPush = extern struct { destination: Address([2]f32) };
pub const HizPush = extern struct {
    frame: Address(LightingFrame),
    source: u32,
    destination: u32,
    input_size: Extent,
    output_size: Extent,
};
pub const GtaoPush = extern struct {
    vp: Matrix,
    frame: Address(LightingFrame),
    hiz: [4]u32,
    hiz4: u32,
    source_image: u32,
    destination_image: u32,
    normal_image: u32 = 0,
    size: Extent,
};
pub const GiPush = extern struct {
    streams: Address(SceneStreams),
    indices: Address(u32),
    frame: Address(LightingFrame),
    albedo_accum: Address(u32),
    emissive_accum: Address(u32),
    voxel_mip0: Address([4]f32),
    voxel_mip1: Address([4]f32),
    grid_origin: [3]f32,
    voxel_size: f32,
    first_index: u32 = 0,
    tri_count: u32 = 0,
    vertex_base: u32 = 0,
    instance_id: u32 = 0,
    material_id: u32 = 0,
    depth_image: u32 = 0,
    normal_image: u32 = 0,
    source_image: u32 = 0,
    destination_image: u32 = 0,
    full_size: Extent,
    half_size: Extent,
    padding: u32 = 0,
};
pub const ExposurePush = extern struct {
    histogram: Address(u32),
    adapted: Address([2]f32) = .{ .value = 0 },
    size: Extent,
    image: u32 = 0,
    delta_seconds: f32 = 0,
};
pub const TonePush = extern struct {
    adapted: Address([2]f32),
    histogram: Address(u32),
    sky: Address([4]f32),
    image: u32,
    bloom: u32,
    shadows: [4]u32,
    size: Extent,
    ev100: f32,
    compensation: f32,
    automatic: u32,
    tone_map: u32,
    srgb_attachment: u32,
    debug_view: u32,
};
pub const SsrPush = extern struct {
    frame: Address(LightingFrame),
    streams: Address(SceneStreams),
    hiz: [4]u32,
    hdr_mips: [4]u32,
    shadows: [4]u32,
    normal_image: u32,
    ssr_output: u32,
    flags: u32,
    padding: u32 = 0,
    size: Extent,
};
pub const UpscalePush = extern struct {
    prev_vp: Matrix,
    frame: Address(LightingFrame),
    color_image: u32,
    depth_image: u32,
    history_image: u32,
    destination_image: u32,
    render_size: Extent,
    display_size: Extent,
    jitter: [2]f32,
    sharpness: f32,
    flags: u32,
};
pub const UiSdfInstance = extern struct {
    rect_min: [2]f32,
    rect_max: [2]f32,
    clip_min: [2]f32,
    clip_max: [2]f32,
    fill_rgba: [4]f32,
    border_rgba: [4]f32,
    shadow_rgba: [4]f32,
    radius: [4]f32,
    uv_min: [2]f32,
    uv_max: [2]f32,
    border_width: f32,
    shadow_blur: f32,
    shadow_offset_y: f32,
    vibrancy_amount: f32,
    texture_slot: u32,
    kind: u32,
    pad0: u32 = 0,
    pad1: u32 = 0,
};
pub const UiBlurPush = extern struct {
    source_image: u32,
    destination_image: u32,
    sampler_index: u32,
    pad: u32 = 0,
    dst_size: Extent,
};
pub const UiSdfPush = extern struct {
    instances: Address(UiSdfInstance),
    viewport: [2]f32,
    backdrop_image: u32,
    sampler_index: u32,
};
pub const UiVectorVertex = extern struct {
    pos: [2]f32,
    color: [4]f32,
};
pub const UiVectorPush = extern struct {
    vertices: Address(UiVectorVertex),
    viewport: [2]f32,
    pad: [2]f32 = .{ 0, 0 },
};

pub const types = .{
    Vertex,        Instance,       CubePush,       Extent,        PostPush, Matrix,    SurfaceMap,    Surface,        Placement,
    Punctual,      DebugVertex,    SceneStreams,   ScenePush,     DfgPush,  TonePush,  RtInstance,    EmissiveLight,  ReflectionInfo,
    LightingFrame, AerialSample,   AtmospherePush, ExposurePush,  HizPush,  GtaoPush,  GiPush,        SsrPush,        UpscalePush,
    UiSdfInstance, UiSdfPush,      UiBlurPush,     UiVectorVertex, UiVectorPush,
};

pub fn name(comptime T: type) []const u8 {
    const full = @typeName(T);
    return full[(std.mem.findScalarLast(u8, full, '.') orelse unreachable) + 1 ..];
}

fn slangType(comptime T: type) []const u8 {
    return switch (T) {
        f32 => "float",
        u32, Mode => "uint",
        [2]f32 => "float2",
        [3]f32 => "float3",
        [4]f32 => "float4",
        [4]u32 => "uint4",
        else => if (@hasDecl(T, "pointee")) slangType(T.pointee) ++ "*" else name(T),
    };
}

pub const declarations = result: {
    @setEvalBranchQuota(80_000);
    var source: []const u8 = std.fmt.comptimePrint("// Generated from Zig GPU types.\nstatic const float hdrUnit = {d}.0;\n", .{hdr_unit});
    for (types) |T| {
        source = source ++ "struct " ++ name(T) ++ "\n{\n";
        const info = @typeInfo(T).@"struct";
        for (info.field_names, info.field_types) |field_name, field_type| {
            source = source ++ "    " ++ slangType(field_type) ++ " " ++ field_name ++ ";\n";
        }
        source = source ++ "};\n\n";
    }
    break :result source;
};

pub const reflection_probe = result: {
    @setEvalBranchQuota(80_000);
    var source: []const u8 = "#include \"gpu_types.slang\"\n";
    for (types) |T| {
        const type_name = name(T);
        source = source ++ "struct Probe" ++ type_name ++ " { uint prefix; " ++ type_name ++ " value; uint suffix; };\n" ++
            "StructuredBuffer<Probe" ++ type_name ++ "> probe" ++ type_name ++ ";\n";
    }
    break :result source ++ "[shader(\"compute\")] [numthreads(1, 1, 1)] void computeMain() {}\n";
};
