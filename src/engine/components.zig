//! First-class Unity-like GameObject & Component data model for Kestrel's ECS.
//! Every entity in `GameWorld` has `LocalTransform`, `WorldTransform`, `Hierarchy`,
//! `Depth`, `DebugName`, and `GameObjectHeader`, plus any combination of optional
//! runtime components attached via `ComponentMask` & ECS component storage.

const std = @import("std");
const physics = @import("physics/root.zig");

/// Bitmask of attached Unity-like components on a GameObject.
/// `Transform` (`LocalTransform` + `WorldTransform`) is always present.
pub const ComponentMask = bitpack struct(u16) {
    camera: bool = false,
    light: bool = false,
    volume: bool = false,
    mesh_renderer: bool = false,
    rigidbody: bool = false,
    collider: bool = false,
    script: bool = false,
    ui_canvas: bool = false,
    _pad: u8 = 0,
};

pub const Tag = enum(u8) {
    untagged,
    main_camera,
    light,
    environment,
    player,
    enemy,
    ui,

    pub fn label(self: Tag) []const u8 {
        return switch (self) {
            .untagged => "Untagged",
            .main_camera => "MainCamera",
            .light => "Light",
            .environment => "Environment",
            .player => "Player",
            .enemy => "Enemy",
            .ui => "UI",
        };
    }
};

pub const Layer = enum(u8) {
    default = 0,
    transparent_fx = 1,
    ignore_raycast = 2,
    water = 4,
    ui = 5,
    post_processing = 8,

    pub fn label(self: Layer) []const u8 {
        return switch (self) {
            .default => "Default",
            .transparent_fx => "TransparentFX",
            .ignore_raycast => "IgnoreRaycast",
            .water => "Water",
            .ui => "UI",
            .post_processing => "PostProcess",
        };
    }
};

/// Core Unity-style GameObject metadata attached to every scene entity.
pub const GameObjectHeader = extern struct {
    active: bool = true,
    expanded: bool = true,
    tag: Tag = .untagged,
    layer: Layer = .default,
    components: ComponentMask = .{},
    _pad: u16 = 0,
    /// Authoring Euler angles in degrees (X=pitch, Y=yaw, Z=roll) kept in sync with `LocalTransform.rotation`.
    euler_deg: [3]f32 = .{ 0, 0, 0 },

    pub fn componentCount(self: *const GameObjectHeader) u32 {
        var n: u32 = 1; // Transform is always present
        if (self.components.camera) n += 1;
        if (self.components.light) n += 1;
        if (self.components.volume) n += 1;
        if (self.components.mesh_renderer) n += 1;
        if (self.components.rigidbody) n += 1;
        if (self.components.collider) n += 1;
        if (self.components.script) n += 1;
        if (self.components.ui_canvas) n += 1;
        return n;
    }
};

pub const CameraComponent = extern struct {
    fov_deg: f32 = 45.0,
    near_clip: f32 = 0.05,
    far_clip: f32 = 500.0,
    is_main: bool = true,
    _pad: [3]u8 = @splat(0),
};

pub const LightKind = enum(u8) {
    directional = 0,
    point = 1,
    spot = 2,

    pub fn label(self: LightKind) []const u8 {
        return switch (self) {
            .directional => "Directional",
            .point => "Point",
            .spot => "Spot",
        };
    }
};

pub const LightComponent = extern struct {
    kind: LightKind = .directional,
    cast_shadows: bool = true,
    _pad: [2]u8 = @splat(0),
    color: [3]f32 = .{ 1.0, 0.96, 0.90 },
    intensity: f32 = 1.0,
    elevation_deg: f32 = 45.0,
    azimuth_deg: f32 = 325.0,
    shadow_distance: f32 = 80.0,
    range: f32 = 25.0,
};

pub const PostProcessVolume = extern struct {
    is_global: bool = true,
    auto_exposure: bool = true,
    _pad: [2]u8 = @splat(0),
    ev100: f32 = 14.0,
    exposure_compensation: f32 = 0.0,
    rcas_sharpness: f32 = 0.72,
};

pub const invalid_placement: u32 = 0xffffffff;

pub const MeshRenderer = extern struct {
    mesh_asset_id: u64 = 0,
    material_asset_id: u64 = 0,
    /// Live index into the Vulkan PBR renderer's `placements` buffer (`invalid_placement` if unbound).
    placement_index: u32 = invalid_placement,
    cast_shadows: bool = true,
    receive_shadows: bool = true,
    debug_wireframe: bool = false,
    _pad: u8 = 0,
};

pub const Rigidbody = extern struct {
    motion: physics.Motion = .dynamic,
    use_gravity: bool = true,
    _pad: [3]u8 = @splat(0),
    mass: f32 = 1.0,
    friction: f32 = 0.25,
    restitution: f32 = 0.1,
    linear_velocity: [3]f32 = .{ 0, 0, 0 },
    /// Runtime Jolt body handle populated when entering Play Mode (`physics.Body.invalid` in Edit Mode).
    runtime_body: physics.Body = .invalid,
};

pub const Collider = extern struct {
    shape: physics.Shape = .box,
    is_trigger: bool = false,
    _pad: [3]u8 = @splat(0),
    half_extents: [3]f32 = .{ 0.5, 0.5, 0.5 },
    center: [3]f32 = .{ 0, 0, 0 },
};

pub const ScriptComponent = extern struct {
    enabled: bool = true,
    started: bool = false,
    _pad: [2]u8 = @splat(0),
    script_id: u32 = 0,
    orbit_speed: f32 = 0.65,
    orbit_radius: f32 = 2.0,
};

pub const UiCanvas = extern struct {
    sort_order: i32 = 0,
    scale_factor: f32 = 1.0,
};

/// Complete list of Unity-like gameplay/engine components registered on `GameWorld`.
pub const engine_components = [_]type{
    GameObjectHeader,
    CameraComponent,
    LightComponent,
    PostProcessVolume,
    MeshRenderer,
    Rigidbody,
    Collider,
    ScriptComponent,
    UiCanvas,
};
