//! Kestrel Unity-like Game Engine Runtime (`EngineRuntime`).
//! - True sparse ECS Archetypes (`world.add` / `world.remove` per component — zero wasted columns)
//! - Query-driven SoA chunk loops (`world.query` for Physics, View sync, and PBR Placement sync)
//! - Direct `MeshRenderer` + `WorldTransform` -> Vulkan PBR `placements` GPU sync
//! - Unity-style Edit <-> Play Mode Snapshot/Restore + Jolt Physics + Undo/Redo + `.kestrel` Save/Load

const std = @import("std");
const core = @import("core");
const ecs = @import("ecs/root.zig");
const scene_mod = @import("scene/root.zig");
const physics = @import("physics/root.zig");
const renderer = @import("renderer");

pub const components = @import("components.zig");
pub const asset_registry = @import("asset_registry.zig");
pub const undo_mod = @import("undo.zig");
pub const serializer = @import("scene_serializer.zig");

const Entity = ecs.Entity;
const Write = ecs.Write;
const Transform = core.math.Transform;
const Vec3 = core.math.Vec3;
const Vec4 = core.math.Vec4;
const Quat = core.math.Quat;
const Mat3 = core.math.Mat3;
const Mat4 = core.math.Mat4;

pub const GameScene = serializer.GameScene;

pub const Mode = enum(u8) {
    edit,
    play,
    paused,

    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .edit => "Edit",
            .play => "Play",
            .paused => "Paused",
        };
    }
};

pub const VisibleRow = struct {
    entity: Entity,
    depth: u32,
    has_children: bool,
};

pub const EngineRuntime = struct {
    scene: GameScene,
    root: Entity = Entity.none,
    selected: Entity = Entity.none,
    spawn_counter: u32 = 1,

    mode: Mode = .edit,
    play_snapshot: ?serializer.SceneSnapshot = null,
    physics_world: ?physics.World = null,
    physics_body_count: u32 = 0,
    play_elapsed_sec: f32 = 0.0,
    fixed_ticks: u64 = 0,
    synced_mesh_count: u32 = 0,

    undo: undo_mod.UndoStack = .{},
    assets: asset_registry.AssetRegistry = .{},
    scene_path_buf: [128]u8 = @splat(0),
    scene_path_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, scene_label: []const u8) !EngineRuntime {
        var gs = try GameScene.init(allocator, .{});
        errdefer gs.deinit();

        var self: EngineRuntime = .{ .scene = gs };
        const default_path = std.fmt.bufPrint(&self.scene_path_buf, "assets/scenes/{s}.kestrel", .{scene_label[0..@min(scene_label.len, 32)]}) catch "assets/scenes/main.kestrel";
        self.scene_path_len = default_path.len;

        try self.populateDefaultScene(scene_label);
        self.refreshAssets();
        return self;
    }

    pub fn deinit(self: *EngineRuntime) void {
        if (self.physics_world) |*pw| {
            pw.deinit();
            self.physics_world = null;
        }
        self.scene.deinit();
    }

    pub fn scenePath(self: *const EngineRuntime) []const u8 {
        return self.scene_path_buf[0..self.scene_path_len];
    }

    pub fn refreshAssets(self: *EngineRuntime) void {
        self.assets.clear();
        self.assets.scanDirectory("assets/fonts");
        self.assets.scanDirectory("assets/scenes");
        self.assets.scanDirectory("shaders");
        self.assets.scanDirectory("src/game");
    }

    fn spawnEmpty(self: *EngineRuntime, local: Transform, parent: ?Entity, name: []const u8, header: components.GameObjectHeader) !Entity {
        var h = header;
        h.components = .{};
        const e = try self.scene.spawnNode(local, parent, .{h});
        try self.scene.setName(e, name);
        return e;
    }

    /// True ECS archetype attachment: calls `world.add` and updates `GameObjectHeader.components`.
    pub fn addComponent(self: *EngineRuntime, e: Entity, value: anytype) !void {
        const T = @TypeOf(value);
        _ = try self.scene.world.add(e, value);
        if (self.scene.world.getMut(e, components.GameObjectHeader)) |hdr| {
            setMaskBit(&hdr.components, T, true);
        }
    }

    /// True ECS archetype detachment: calls `world.remove` and updates `GameObjectHeader.components`.
    pub fn removeComponent(self: *EngineRuntime, e: Entity, comptime T: type) !void {
        _ = try self.scene.world.remove(e, T);
        if (self.scene.world.getMut(e, components.GameObjectHeader)) |hdr| {
            setMaskBit(&hdr.components, T, false);
        }
    }

    fn setMaskBit(mask: *components.ComponentMask, comptime T: type, val: bool) void {
        if (T == components.CameraComponent) mask.camera = val;
        if (T == components.LightComponent) mask.light = val;
        if (T == components.PostProcessVolume) mask.volume = val;
        if (T == components.MeshRenderer) mask.mesh_renderer = val;
        if (T == components.Rigidbody) mask.rigidbody = val;
        if (T == components.Collider) mask.collider = val;
        if (T == components.ScriptComponent) mask.script = val;
        if (T == components.UiCanvas) mask.ui_canvas = val;
    }

    fn populateDefaultScene(self: *EngineRuntime, scene_label: []const u8) !void {
        var root_buf: [31]u8 = undefined;
        const root_name = std.fmt.bufPrint(&root_buf, "{s}.kestrel", .{scene_label[0..@min(scene_label.len, 22)]}) catch "main.kestrel";

        // Archetype 1: Scene Root (Transform + Header only)
        const root = try self.spawnEmpty(Transform.identity, null, root_name, .{ .expanded = true, .tag = .untagged });
        self.root = root;

        // Archetype 2: Camera
        const cam = try self.spawnEmpty(.{ .translation = Vec3.init(0, 2.5, 6.0) }, root, "Main Camera", .{ .expanded = false, .tag = .main_camera });
        try self.addComponent(cam, components.CameraComponent{ .fov_deg = 45.0, .is_main = true });

        // Archetype 3: Light + Volume
        const sun = try self.spawnEmpty(.{ .translation = Vec3.init(0, 8.0, 4.0) }, root, "Directional Light", .{ .expanded = false, .tag = .light, .euler_deg = .{ 45, 325, 0 } });
        try self.addComponent(sun, components.LightComponent{ .kind = .directional, .elevation_deg = 45.0, .azimuth_deg = 325.0, .shadow_distance = 80.0 });
        try self.addComponent(sun, components.PostProcessVolume{ .ev100 = 14.0, .auto_exposure = true, .rcas_sharpness = 0.72 });

        // Archetype 4: Volume only
        const vol = try self.spawnEmpty(Transform.identity, root, "Global Volume", .{ .expanded = false, .tag = .environment, .layer = .post_processing });
        try self.addComponent(vol, components.PostProcessVolume{ .ev100 = 14.0, .auto_exposure = true, .rcas_sharpness = 0.72 });

        // Archetype 5: Static Collider + MeshRenderer (Floor)
        const geom = try self.spawnEmpty(.{ .translation = Vec3.init(0, -0.25, 0) }, root, "Scene Floor", .{ .expanded = true, .tag = .untagged });
        try self.addComponent(geom, components.MeshRenderer{ .placement_index = components.invalid_placement });
        try self.addComponent(geom, components.Collider{ .shape = .box, .half_extents = .{ 12.0, 0.25, 12.0 } });

        // Archetype 6: Dynamic Physics + Live PBR MeshRenderer bound to placement #0!
        // Moving this GameObject in Inspector OR dropping it via Jolt Physics in Play Mode
        // updates placement #0 directly in the Vulkan PBR viewport!
        const crate = try self.spawnEmpty(.{ .translation = Vec3.init(-3.0, 0.65, -3.0) }, geom, "Physics Sphere 0", .{ .expanded = false, .tag = .player });
        try self.addComponent(crate, components.MeshRenderer{ .placement_index = 0, .cast_shadows = true, .receive_shadows = true });
        try self.addComponent(crate, components.Rigidbody{ .motion = .dynamic, .mass = 2.0, .use_gravity = true });
        try self.addComponent(crate, components.Collider{ .shape = .sphere, .half_extents = .{ 0.45, 0.45, 0.45 } });

        // Archetype 7: Scripted GameObject (C-ABI v2 `kestrel_game.dll` drives its position in Play Mode!)
        const gm = try self.spawnEmpty(.{ .translation = Vec3.init(0.0, 1.0, 0.0) }, geom, "Game Manager", .{ .expanded = false, .tag = .player });
        try self.addComponent(gm, components.ScriptComponent{ .enabled = true, .script_id = 1 });

        // Archetype 8: UI Canvas
        const canvas = try self.spawnEmpty(Transform.identity, root, "UI Canvas", .{ .expanded = false, .tag = .ui, .layer = .ui });
        try self.addComponent(canvas, components.UiCanvas{ .sort_order = 0, .scale_factor = 1.0 });

        self.scene.updateTransforms(null);
        self.selected = sun;
    }

    // =========================================================================
    // Step 2: Query-Driven Play Mode Lifecycle (Jolt Physics + Snapshot/Restore)
    // =========================================================================
    pub fn enterPlayMode(self: *EngineRuntime) !void {
        if (self.mode == .play) return;
        if (self.mode == .paused) {
            self.mode = .play;
            return;
        }

        self.play_snapshot = serializer.SceneSnapshot.capture(&self.scene, self.root, self.selected);
        self.play_elapsed_sec = 0.0;
        self.fixed_ticks = 0;

        var pw = try physics.World.init(1024);
        errdefer pw.deinit();
        self.physics_body_count = 0;

        // Query 1: Dynamic / Kinematic Rigidbodies with Colliders (SoA chunk iteration)
        var dyn_q = self.scene.world.query(.{
            components.GameObjectHeader,
            scene_mod.LocalTransform,
            Write(components.Rigidbody),
            components.Collider,
        }, .{});
        while (dyn_q.next()) |chunk| {
            const hdrs = chunk.read(components.GameObjectHeader);
            const lts = chunk.read(scene_mod.LocalTransform);
            const rbs = chunk.write(components.Rigidbody);
            const cols = chunk.read(components.Collider);
            for (0..chunk.len()) |i| {
                if (!hdrs[i].active) continue;
                const body = pw.add(.{
                    .position = .{ .x = lts[i].value.translation.x, .y = lts[i].value.translation.y, .z = lts[i].value.translation.z },
                    .size = .{ .x = cols[i].half_extents[0], .y = cols[i].half_extents[1], .z = cols[i].half_extents[2] },
                    .rotation = .{ .x = lts[i].value.rotation.x, .y = lts[i].value.rotation.y, .z = lts[i].value.rotation.z, .w = lts[i].value.rotation.w },
                    .friction = rbs[i].friction,
                    .restitution = rbs[i].restitution,
                    .shape = cols[i].shape,
                    .motion = rbs[i].motion,
                    .sensor = @intFromBool(cols[i].is_trigger),
                }) catch continue;
                rbs[i].runtime_body = body;
                self.physics_body_count += 1;
            }
        }

        // Query 2: Static Colliders without Rigidbody (SoA chunk iteration with `.without`)
        var static_q = self.scene.world.query(.{
            components.GameObjectHeader,
            scene_mod.LocalTransform,
            components.Collider,
        }, .{ .without = .{components.Rigidbody} });
        while (static_q.next()) |chunk| {
            const hdrs = chunk.read(components.GameObjectHeader);
            const lts = chunk.read(scene_mod.LocalTransform);
            const cols = chunk.read(components.Collider);
            for (0..chunk.len()) |i| {
                if (!hdrs[i].active) continue;
                _ = pw.add(.{
                    .position = .{ .x = lts[i].value.translation.x, .y = lts[i].value.translation.y, .z = lts[i].value.translation.z },
                    .size = .{ .x = cols[i].half_extents[0], .y = cols[i].half_extents[1], .z = cols[i].half_extents[2] },
                    .rotation = .{ .x = lts[i].value.rotation.x, .y = lts[i].value.rotation.y, .z = lts[i].value.rotation.z, .w = lts[i].value.rotation.w },
                    .shape = cols[i].shape,
                    .motion = .static,
                    .sensor = @intFromBool(cols[i].is_trigger),
                }) catch continue;
                self.physics_body_count += 1;
            }
        }

        self.physics_world = pw;
        self.mode = .play;
    }

    pub fn exitPlayMode(self: *EngineRuntime) !void {
        if (self.mode == .edit) return;

        if (self.physics_world) |*pw| {
            pw.deinit();
            self.physics_world = null;
        }
        self.physics_body_count = 0;

        if (self.play_snapshot) |*snap| {
            const res = try snap.restoreInto(&self.scene, self.root);
            self.root = res.root;
            self.selected = res.selected;
            self.play_snapshot = null;
        }
        self.mode = .edit;
    }

    pub fn togglePause(self: *EngineRuntime) void {
        if (self.mode == .play) {
            self.mode = .paused;
        } else if (self.mode == .paused) {
            self.mode = .play;
        }
    }

    /// Query-driven fixed simulation step: Jolt Physics -> SoA chunk writeback -> WorldTransform update.
    pub fn fixedUpdate(self: *EngineRuntime, dt: f32) void {
        self.play_elapsed_sec += dt;
        self.fixed_ticks += 1;

        if (self.physics_world) |*pw| {
            pw.step() catch {};

            var q = self.scene.world.query(.{
                components.GameObjectHeader,
                Write(scene_mod.LocalTransform),
                Write(components.Rigidbody),
            }, .{});
            while (q.next()) |chunk| {
                const hdrs = chunk.read(components.GameObjectHeader);
                const lts = chunk.write(scene_mod.LocalTransform);
                const rbs = chunk.write(components.Rigidbody);
                for (0..chunk.len()) |i| {
                    if (!hdrs[i].active) continue;
                    if (rbs[i].runtime_body == .invalid or rbs[i].motion == .static) continue;
                    const st = pw.get(rbs[i].runtime_body) catch continue;
                    rbs[i].linear_velocity = .{ st.velocity.x, st.velocity.y, st.velocity.z };
                    lts[i].value.translation = Vec3.init(st.position.x, st.position.y, st.position.z);
                    lts[i].value.rotation = Quat.init(st.rotation.x, st.rotation.y, st.rotation.z, st.rotation.w);
                }
            }
        }
        self.scene.updateTransforms(null);
    }

    // =========================================================================
    // Step 1: Query-Driven Vulkan Renderer Sync (View + Live Mesh Placements!)
    // =========================================================================
    pub fn syncToRendererView(self: *EngineRuntime, view: *renderer.render_scene.View) void {
        var light_q = self.scene.world.query(.{ components.GameObjectHeader, components.LightComponent }, .{});
        while (light_q.next()) |chunk| {
            const hdrs = chunk.read(components.GameObjectHeader);
            const lights = chunk.read(components.LightComponent);
            for (0..chunk.len()) |i| {
                if (hdrs[i].active and lights[i].kind == .directional) {
                    view.sun_elevation = lights[i].elevation_deg;
                    view.sun_azimuth = lights[i].azimuth_deg;
                    view.shadow_distance = lights[i].shadow_distance;
                }
            }
        }

        var vol_q = self.scene.world.query(.{ components.GameObjectHeader, components.PostProcessVolume }, .{});
        while (vol_q.next()) |chunk| {
            const hdrs = chunk.read(components.GameObjectHeader);
            const vols = chunk.read(components.PostProcessVolume);
            for (0..chunk.len()) |i| {
                if (hdrs[i].active and vols[i].is_global) {
                    view.ev100 = vols[i].ev100;
                    view.exposure = if (vols[i].auto_exposure) .auto else .manual;
                    view.exposure_compensation = vols[i].exposure_compensation;
                    view.sharpness = vols[i].rcas_sharpness;
                }
            }
        }

        var cam_q = self.scene.world.query(.{ components.GameObjectHeader, components.CameraComponent }, .{});
        while (cam_q.next()) |chunk| {
            const hdrs = chunk.read(components.GameObjectHeader);
            const cams = chunk.read(components.CameraComponent);
            for (0..chunk.len()) |i| {
                if (hdrs[i].active and cams[i].is_main) {
                    view.camera.fov = std.math.degreesToRadians(cams[i].fov_deg);
                }
            }
        }
    }

    /// Streams every ECS `MeshRenderer` + `WorldTransform` directly into the Vulkan PBR
    /// renderer's `placements` GPU buffer using an archetype SoA query!
    pub fn syncMeshPlacements(self: *EngineRuntime, pass: *renderer.Scene) void {
        pass.clearPendingPlacements();
        const max_p = pass.placementCount();
        self.synced_mesh_count = 0;
        if (max_p == 0) return;

        var q = self.scene.world.query(.{
            components.GameObjectHeader,
            scene_mod.WorldTransform,
            components.MeshRenderer,
        }, .{});
        while (q.next()) |chunk| {
            const hdrs = chunk.read(components.GameObjectHeader);
            const wts = chunk.read(scene_mod.WorldTransform);
            const mrs = chunk.read(components.MeshRenderer);
            for (0..chunk.len()) |i| {
                const idx = mrs[i].placement_index;
                if (idx == components.invalid_placement or idx >= max_p) continue;

                const world_mat: Mat4 = if (hdrs[i].active)
                    wts[i].matrix
                else
                    Mat4.scaling(Vec3.init(0, 0, 0));
                const normal_mat = computeNormalMatrix(world_mat);
                pass.updatePlacement(idx, world_mat, normal_mat, 0);
                self.synced_mesh_count += 1;
            }
        }
    }

    fn computeNormalMatrix(world: Mat4) Mat4 {
        const c0 = Vec3.init(world.m[0], world.m[1], world.m[2]);
        const c1 = Vec3.init(world.m[4], world.m[5], world.m[6]);
        const c2 = Vec3.init(world.m[8], world.m[9], world.m[10]);
        const m3 = Mat3.fromCols(c0, c1, c2);
        const inv_t = if (m3.inverse()) |inv| inv.transpose() else Mat3.identity;
        const nc0 = inv_t.col(0);
        const nc1 = inv_t.col(1);
        const nc2 = inv_t.col(2);
        return Mat4.fromCols(
            Vec4.init(nc0.x, nc0.y, nc0.z, 0),
            Vec4.init(nc1.x, nc1.y, nc1.z, 0),
            Vec4.init(nc2.x, nc2.y, nc2.z, 0),
            Vec4.init(0, 0, 0, 1),
        );
    }

    // =========================================================================
    // Authoring Operations (Hierarchy, Transform, Components, Undo/Redo, Save/Load)
    // =========================================================================
    pub fn createGameObject(self: *EngineRuntime, parent: ?Entity, name_prefix: []const u8, mask: components.ComponentMask) !Entity {
        const target_parent = parent orelse self.root;
        var buf: [31]u8 = undefined;
        const nm = std.fmt.bufPrint(&buf, "{s} ({d})", .{ name_prefix[0..@min(name_prefix.len, 22)], self.spawn_counter }) catch "GameObject";
        self.spawn_counter += 1;

        const e = try self.spawnEmpty(Transform.identity, target_parent, nm, .{ .expanded = true });
        if (mask.camera) try self.addComponent(e, components.CameraComponent{});
        if (mask.light) try self.addComponent(e, components.LightComponent{});
        if (mask.volume) try self.addComponent(e, components.PostProcessVolume{});
        if (mask.mesh_renderer) try self.addComponent(e, components.MeshRenderer{});
        if (mask.rigidbody) try self.addComponent(e, components.Rigidbody{});
        if (mask.collider) try self.addComponent(e, components.Collider{});
        if (mask.script) try self.addComponent(e, components.ScriptComponent{});
        if (mask.ui_canvas) try self.addComponent(e, components.UiCanvas{});

        if (self.scene.world.getMut(target_parent, components.GameObjectHeader)) |pm| {
            pm.expanded = true;
        }
        self.scene.updateTransforms(null);
        self.selected = e;
        return e;
    }

    pub fn duplicateSelected(self: *EngineRuntime) !?Entity {
        if (self.selected.isNone() or self.selected.eql(self.root)) return null;
        const parent = self.scene.parentOf(self.selected) orelse self.root;
        const lt = if (self.scene.world.get(self.selected, scene_mod.LocalTransform)) |p| p.* else scene_mod.LocalTransform{};
        const hdr = if (self.scene.world.get(self.selected, components.GameObjectHeader)) |p| p.* else components.GameObjectHeader{};
        const src_name = self.scene.nameOf(self.selected) orelse "GameObject";

        var new_lt = lt;
        new_lt.value.translation.x += 1.0;

        var buf: [31]u8 = undefined;
        const nm = std.fmt.bufPrint(&buf, "{s} ({d})", .{ src_name[0..@min(src_name.len, 22)], self.spawn_counter }) catch "GameObject";
        self.spawn_counter += 1;

        const copy = try self.spawnEmpty(new_lt.value, parent, nm, hdr);
        if (self.scene.world.get(self.selected, components.CameraComponent)) |c| try self.addComponent(copy, c.*);
        if (self.scene.world.get(self.selected, components.LightComponent)) |l| try self.addComponent(copy, l.*);
        if (self.scene.world.get(self.selected, components.PostProcessVolume)) |v| try self.addComponent(copy, v.*);
        if (self.scene.world.get(self.selected, components.MeshRenderer)) |m| {
            var mc = m.*;
            mc.placement_index = components.invalid_placement;
            try self.addComponent(copy, mc);
        }
        if (self.scene.world.get(self.selected, components.Rigidbody)) |rb| {
            var rbc = rb.*;
            rbc.runtime_body = .invalid;
            try self.addComponent(copy, rbc);
        }
        if (self.scene.world.get(self.selected, components.Collider)) |co| try self.addComponent(copy, co.*);
        if (self.scene.world.get(self.selected, components.ScriptComponent)) |sc| try self.addComponent(copy, sc.*);
        if (self.scene.world.get(self.selected, components.UiCanvas)) |uc| try self.addComponent(copy, uc.*);

        self.scene.updateTransforms(null);
        self.selected = copy;
        return copy;
    }

    pub fn deleteSelected(self: *EngineRuntime) !bool {
        if (self.selected.isNone() or self.selected.eql(self.root)) return false;
        const parent = self.scene.parentOf(self.selected) orelse self.root;
        try self.scene.destroyImmediate(self.selected, .recursive);
        self.scene.updateTransforms(null);
        self.selected = parent;
        return true;
    }

    pub fn attachNextComponent(self: *EngineRuntime, e: Entity) ?[]const u8 {
        const hdr = self.scene.world.get(e, components.GameObjectHeader) orelse return null;
        const before = hdr.components;
        const added: ?[]const u8 = if (!before.mesh_renderer) blk: {
            self.addComponent(e, components.MeshRenderer{}) catch return null;
            break :blk "MeshRenderer";
        } else if (!before.rigidbody) blk: {
            self.addComponent(e, components.Rigidbody{}) catch return null;
            break :blk "Rigidbody";
        } else if (!before.collider) blk: {
            self.addComponent(e, components.Collider{}) catch return null;
            break :blk "Collider";
        } else if (!before.script) blk: {
            self.addComponent(e, components.ScriptComponent{}) catch return null;
            break :blk "ScriptComponent";
        } else if (!before.light) blk: {
            self.addComponent(e, components.LightComponent{}) catch return null;
            break :blk "Light";
        } else if (!before.volume) blk: {
            self.addComponent(e, components.PostProcessVolume{}) catch return null;
            break :blk "PostProcessVolume";
        } else if (!before.camera) blk: {
            self.addComponent(e, components.CameraComponent{}) catch return null;
            break :blk "Camera";
        } else if (!before.ui_canvas) blk: {
            self.addComponent(e, components.UiCanvas{}) catch return null;
            break :blk "UiCanvas";
        } else null;

        if (added != null) {
            const after = self.scene.world.get(e, components.GameObjectHeader).?.components;
            self.undo.push(.{ .set_components = .{ .entity = e, .before = before, .after = after } });
        }
        return added;
    }

    fn applyComponentMask(self: *EngineRuntime, e: Entity, target: components.ComponentMask) void {
        const cur = if (self.scene.world.get(e, components.GameObjectHeader)) |h| h.components else return;
        if (target.camera and !cur.camera) self.addComponent(e, components.CameraComponent{}) catch {};
        if (!target.camera and cur.camera) self.removeComponent(e, components.CameraComponent) catch {};
        if (target.light and !cur.light) self.addComponent(e, components.LightComponent{}) catch {};
        if (!target.light and cur.light) self.removeComponent(e, components.LightComponent) catch {};
        if (target.volume and !cur.volume) self.addComponent(e, components.PostProcessVolume{}) catch {};
        if (!target.volume and cur.volume) self.removeComponent(e, components.PostProcessVolume) catch {};
        if (target.mesh_renderer and !cur.mesh_renderer) self.addComponent(e, components.MeshRenderer{}) catch {};
        if (!target.mesh_renderer and cur.mesh_renderer) self.removeComponent(e, components.MeshRenderer) catch {};
        if (target.rigidbody and !cur.rigidbody) self.addComponent(e, components.Rigidbody{}) catch {};
        if (!target.rigidbody and cur.rigidbody) self.removeComponent(e, components.Rigidbody) catch {};
        if (target.collider and !cur.collider) self.addComponent(e, components.Collider{}) catch {};
        if (!target.collider and cur.collider) self.removeComponent(e, components.Collider) catch {};
        if (target.script and !cur.script) self.addComponent(e, components.ScriptComponent{}) catch {};
        if (!target.script and cur.script) self.removeComponent(e, components.ScriptComponent) catch {};
        if (target.ui_canvas and !cur.ui_canvas) self.addComponent(e, components.UiCanvas{}) catch {};
        if (!target.ui_canvas and cur.ui_canvas) self.removeComponent(e, components.UiCanvas) catch {};
    }

    pub fn applyLocalTransform(self: *EngineRuntime, e: Entity, pos: [3]f32, euler_deg: [3]f32, scale: [3]f32, record_undo: bool) void {
        if (record_undo) {
            if (self.scene.world.get(e, scene_mod.LocalTransform)) |lt| {
                const old_euler = if (self.scene.world.get(e, components.GameObjectHeader)) |h| h.euler_deg else [3]f32{ 0, 0, 0 };
                self.undo.push(.{ .transform = .{
                    .entity = e,
                    .before = .{
                        .pos = .{ lt.value.translation.x, lt.value.translation.y, lt.value.translation.z },
                        .euler_deg = old_euler,
                        .scale = .{ lt.value.scale.x, lt.value.scale.y, lt.value.scale.z },
                    },
                    .after = .{ .pos = pos, .euler_deg = euler_deg, .scale = scale },
                } });
            }
        }
        if (self.scene.world.getMut(e, components.GameObjectHeader)) |m| {
            m.euler_deg = euler_deg;
        }
        if (self.scene.world.getMut(e, scene_mod.LocalTransform)) |lt| {
            const rx = std.math.degreesToRadians(euler_deg[0]);
            const ry = std.math.degreesToRadians(euler_deg[1]);
            const rz = std.math.degreesToRadians(euler_deg[2]);
            const qx = Quat.fromAxisAngle(Vec3.unit_x, rx);
            const qy = Quat.fromAxisAngle(Vec3.unit_y, ry);
            const qz = Quat.fromAxisAngle(Vec3.unit_z, rz);
            lt.value = .{
                .translation = Vec3.init(pos[0], pos[1], pos[2]),
                .rotation = qy.mul(qx).mul(qz).normalize(),
                .scale = Vec3.init(@max(scale[0], 0.001), @max(scale[1], 0.001), @max(scale[2], 0.001)),
            };
            self.scene.updateTransforms(null);
        }
    }

    pub fn undoLast(self: *EngineRuntime) bool {
        const cmd = self.undo.popUndo() orelse return false;
        switch (cmd) {
            .transform => |t| {
                if (self.scene.isNode(t.entity)) {
                    self.applyLocalTransform(t.entity, t.before.pos, t.before.euler_deg, t.before.scale, false);
                }
            },
            .set_active => |a| {
                if (self.scene.world.getMut(a.entity, components.GameObjectHeader)) |h| h.active = a.before;
            },
            .set_components => |c| {
                if (self.scene.isNode(c.entity)) self.applyComponentMask(c.entity, c.before);
            },
        }
        return true;
    }

    pub fn redoLast(self: *EngineRuntime) bool {
        const cmd = self.undo.popRedo() orelse return false;
        switch (cmd) {
            .transform => |t| {
                if (self.scene.isNode(t.entity)) {
                    self.applyLocalTransform(t.entity, t.after.pos, t.after.euler_deg, t.after.scale, false);
                }
            },
            .set_active => |a| {
                if (self.scene.world.getMut(a.entity, components.GameObjectHeader)) |h| h.active = a.after;
            },
            .set_components => |c| {
                if (self.scene.isNode(c.entity)) self.applyComponentMask(c.entity, c.after);
            },
        }
        return true;
    }

    pub fn saveScene(self: *EngineRuntime) !usize {
        const snap = serializer.SceneSnapshot.capture(&self.scene, self.root, self.selected);
        return snap.saveToFile(self.scenePath());
    }

    pub fn loadScene(self: *EngineRuntime) !usize {
        if (self.mode != .edit) try self.exitPlayMode();
        const snap = try serializer.SceneSnapshot.loadFromFile(self.scenePath());
        const res = try snap.restoreInto(&self.scene, self.root);
        self.root = res.root;
        self.selected = res.selected;
        self.undo.clear();
        return snap.count;
    }

    pub const EntityRayHit = struct {
        entity: Entity,
        fraction: f32,
        point: [3]f32,
    };

    pub fn raycast(self: *EngineRuntime, origin: [3]f32, delta: [3]f32) ?EntityRayHit {
        const pw = &(self.physics_world orelse return null);
        const hit = pw.castRay(
            .{ .x = origin[0], .y = origin[1], .z = origin[2] },
            .{ .x = delta[0], .y = delta[1], .z = delta[2] },
        ) orelse return null;

        var q = self.scene.world.query(.{components.Rigidbody}, .{});
        while (q.next()) |chunk| {
            const ents = chunk.entities();
            const rbs = chunk.read(components.Rigidbody);
            for (0..chunk.len()) |i| {
                if (rbs[i].runtime_body == hit.body) {
                    return .{
                        .entity = ents[i],
                        .fraction = hit.fraction,
                        .point = .{ hit.point.x, hit.point.y, hit.point.z },
                    };
                }
            }
        }
        return null;
    }

    pub const PrefabKind = enum { physics_box, point_light, script_actor };

    pub fn instantiatePrefab(self: *EngineRuntime, kind: PrefabKind, pos: [3]f32) !Entity {
        var buf: [31]u8 = undefined;
        const idx = self.spawn_counter;
        self.spawn_counter += 1;
        const e = switch (kind) {
            .physics_box => blk: {
                const nm = std.fmt.bufPrint(&buf, "PhysicsBox ({d})", .{idx}) catch "PhysicsBox";
                const ent = try self.spawnEmpty(.{ .translation = Vec3.init(pos[0], pos[1], pos[2]) }, self.root, nm, .{ .tag = .player });
                try self.addComponent(ent, components.MeshRenderer{});
                try self.addComponent(ent, components.Rigidbody{ .motion = .dynamic, .mass = 1.5 });
                try self.addComponent(ent, components.Collider{ .shape = .box, .half_extents = .{ 0.5, 0.5, 0.5 } });
                break :blk ent;
            },
            .point_light => blk: {
                const nm = std.fmt.bufPrint(&buf, "PointLight ({d})", .{idx}) catch "PointLight";
                const ent = try self.spawnEmpty(.{ .translation = Vec3.init(pos[0], pos[1], pos[2]) }, self.root, nm, .{ .tag = .light });
                try self.addComponent(ent, components.LightComponent{ .kind = .point, .intensity = 2.5, .range = 18.0 });
                break :blk ent;
            },
            .script_actor => blk: {
                const nm = std.fmt.bufPrint(&buf, "ScriptActor ({d})", .{idx}) catch "ScriptActor";
                const ent = try self.spawnEmpty(.{ .translation = Vec3.init(pos[0], pos[1], pos[2]) }, self.root, nm, .{ .tag = .player });
                try self.addComponent(ent, components.MeshRenderer{});
                try self.addComponent(ent, components.ScriptComponent{ .enabled = true, .script_id = idx });
                break :blk ent;
            },
        };
        self.scene.updateTransforms(null);
        self.selected = e;
        return e;
    }

    pub fn entityCount(self: *const EngineRuntime) u32 {
        return self.scene.world.stats().entities;
    }

    pub fn archetypeCount(self: *const EngineRuntime) u32 {
        return self.scene.world.stats().archetypes;
    }

    pub fn collectVisibleRows(self: *EngineRuntime, out: []VisibleRow) usize {
        var count: usize = 0;
        if (!self.root.isNone() and self.scene.isNode(self.root)) {
            self.walk(self.root, 0, out, &count);
        }
        return count;
    }

    fn walk(self: *EngineRuntime, e: Entity, depth: u32, out: []VisibleRow, count: *usize) void {
        if (count.* >= out.len) return;
        const child_count = self.scene.childCount(e);
        out[count.*] = .{
            .entity = e,
            .depth = depth,
            .has_children = child_count > 0,
        };
        count.* += 1;

        const expanded = if (self.scene.world.get(e, components.GameObjectHeader)) |m| m.expanded else true;
        if (!expanded or child_count == 0) return;

        var child = self.scene.firstChild(e);
        while (child) |c| {
            self.walk(c, depth + 1, out, count);
            child = self.scene.nextSibling(c);
        }
    }
};

test "EngineRuntime true sparse archetypes, query-driven Jolt physics & snapshot restore" {
    var rt = try EngineRuntime.init(std.testing.allocator, "spheres");
    defer rt.deinit();

    // Verify true sparse ECS archetype separation (NOT all entities lumped into one bloated archetype!)
    try std.testing.expect(rt.archetypeCount() >= 5);

    const sphere = rt.scene.findByName("Physics Sphere 0").?;
    try std.testing.expect(rt.scene.world.has(sphere, components.MeshRenderer));
    try std.testing.expect(rt.scene.world.has(sphere, components.Rigidbody));
    try std.testing.expect(!rt.scene.world.has(sphere, components.CameraComponent));
    try std.testing.expectEqual(@as(u32, 0), rt.scene.world.get(sphere, components.MeshRenderer).?.placement_index);

    const start_y = rt.scene.world.get(sphere, scene_mod.LocalTransform).?.value.translation.y;

    // Enter Play Mode: query-driven Jolt physics steps sphere downward under gravity
    try rt.enterPlayMode();
    try std.testing.expectEqual(Mode.play, rt.mode);
    try std.testing.expect(rt.physics_body_count >= 2);
    for (0..20) |_| rt.fixedUpdate(physics.fixed_dt);
    const sim_y = rt.scene.world.get(sphere, scene_mod.LocalTransform).?.value.translation.y;
    try std.testing.expect(sim_y < start_y - 0.05);

    // Exit Play Mode: exact sparse archetype & Edit-mode transform restored!
    try rt.exitPlayMode();
    try std.testing.expectEqual(Mode.edit, rt.mode);
    const restored = rt.scene.findByName("Physics Sphere 0").?;
    try std.testing.expect(!rt.scene.world.has(restored, components.CameraComponent));
    try std.testing.expectApproxEqAbs(start_y, rt.scene.world.get(restored, scene_mod.LocalTransform).?.value.translation.y, 1e-4);

    // Component attach + Undo/Redo verifies real ECS archetype migration
    _ = rt.attachNextComponent(restored);
    try std.testing.expect(rt.scene.world.has(restored, components.ScriptComponent));
    try std.testing.expect(rt.undoLast());
    try std.testing.expect(!rt.scene.world.has(restored, components.ScriptComponent));
    try std.testing.expect(rt.redoLast());
    try std.testing.expect(rt.scene.world.has(restored, components.ScriptComponent));
}
