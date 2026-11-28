const core = @import("core");
const gpu = @import("../gpu_types.zig");
const rhi = @import("rhi");

pub const Alpha = enum(u32) { solid, mask, blend };
pub const DebugView = enum(u32) { shaded, baseColor, normal, roughness, metallic, occlusion, emissive, lighting, uv, cascades, shadowMap, histogram, skyView };
pub const Exposure = enum { auto, manual };
pub const ToneMap = enum(u32) { agx, agx_punchy, tony, aces };
pub const Upscaler = enum(u32) { off, taa, fsr, dlaa, dlss, xess };
pub const UpscalerQuality = enum(u32) { native, quality, balanced, performance };
pub const RtMode = enum(u32) { auto, rtx, gtx };

pub const Camera = extern struct {
    eye: core.math.Vec3,
    direction: core.math.Vec3,
    up: core.math.Vec3 = .unit_y,
    fov: f32 = 0.78539816,
    aspect: f32 = 0,
    near: f32 = 0.01,
    far: f32 = @import("std").math.inf(f32),
    xmag: f32 = 0,
    ymag: f32 = 0,

    pub fn viewProjection(self: Camera, aspect: f32) core.math.Mat4 {
        const Mat4 = core.math.Mat4;
        const ratio = if (self.aspect > 0) self.aspect else aspect;
        const projection = if (self.xmag > 0)
            Mat4.orthographicReversedZ(-self.xmag, self.xmag, -self.ymag, self.ymag, self.near, self.far)
        else if (self.far < @import("std").math.inf(f32))
            Mat4.perspectiveReversedZ(self.fov, ratio, self.near, self.far)
        else
            Mat4.perspectiveReversedZInfinite(self.fov, ratio, self.near);
        return projection.mul(Mat4.lookTo(self.eye, self.direction, self.up));
    }
};

pub const View = struct {
    camera: Camera,
    debug_view: DebugView = .shaded,
    tone_map: ToneMap = .agx,
    ev100: f32 = 14,
    exposure: Exposure = .auto,
    exposure_compensation: f32 = 0,
    delta_seconds: f32 = 1.0 / 60.0,
    sun_elevation: f32 = 45,
    sun_azimuth: f32 = -35,
    shadow_distance: f32 = 80,
    draw_lines: bool = false,
    upscaler: Upscaler = .taa,
    upscaler_quality: UpscalerQuality = .quality,
    sharpness: f32 = 0.72,
    rt_mode: RtMode = .auto,
};

pub const Draw = extern struct {
    first: u32,
    count: u32,
    base: u32,
    placement: u32,
    material: u32,
    alpha: Alpha,
    two_sided: bool,
    mirrored: bool,
};

pub const Transparent = extern struct { draw: u32, placement: u32, center: core.math.Vec3, depth: f32 = 0 };

pub const Mip = extern struct { width: u32, height: u32, offset: u64, size: u64 };
pub const Image = struct {
    width: u32,
    height: u32,
    format: rhi.Format,
    mips: []const Mip,
};

/// CPU extraction handed to the renderer at load time.
pub const Data = struct {
    positions: []const core.math.Vec3,
    normals: []const core.math.Vec3,
    tangents: []const core.math.Vec4,
    uv0: []const core.math.Vec2,
    uv1: []const core.math.Vec2,
    colors: []const core.math.Vec4,
    indices: []const u32,
    surfaces: []const gpu.Surface,
    placements: []const gpu.Placement,
    draws: []const Draw,
    transparent: []const Transparent,
    lights: []const gpu.Punctual,
    cameras: []const Camera,
    lines: []const gpu.DebugVertex,
    bounds: core.math.Aabb,
    images: []const Image,
    pixels: []const u8,
};

pub const Surface = gpu.Surface;
pub const SurfaceMap = gpu.SurfaceMap;
pub const Placement = gpu.Placement;
pub const Matrix = gpu.Matrix;
pub const Punctual = gpu.Punctual;
pub const DebugVertex = gpu.DebugVertex;

pub fn xyz(v: core.math.Vec3) [3]f32 {
    return .{ v.x, v.y, v.z };
}
