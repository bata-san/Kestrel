//! Kestrel Unity-like Game Engine Runtime (`EngineRuntime`).
//! Owns the authoritative ECS `GameScene`, Jolt `physics.World` lifecycle,
//! Unity-style Edit <-> Play Mode snapshot & restore, Undo/Redo stack,
//! GUID `AssetRegistry`, and bidirectional sync to `renderer.render_scene.View`.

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
const Transform = core.math.Transform;
const Vec3 = core.math.Vec3;
const Quat = core.math.Quat;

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

    fn spawnWithDefaults(
        self: *EngineRuntime,
        local: Transform,
        parent: ?Entity,
        name: []const u8,
        header: components.GameObjectHeader,
        cam: components.CameraComponent,
        light: components.LightComponent,
        vol: components.PostProcessVolume,
        mr: components.MeshRenderer,
        rb: components.Rigidbody,
        col: components.Collider,
        scr: components.ScriptComponent,
        canvas: components.UiCanvas,
    ) !Entity {
        const e = try self.scene.spawnNode(local, parent, .{
            header,
            cam,
            light,
            vol,
            mr,
            rb,
            col,
            scr,
            canvas,
        });
        try self.scene.setName(e, name);
        return e;
    }

    fn populateDefaultScene(self: *EngineRuntime, scene_label: []const u8) !void {
        var root_buf: [31]u8 = undefined;
        const root_name = std.fmt.bufPrint(&root_buf, "{s}.kestrel", .{scene_label[0..@min(scene_label.len, 22)]}) catch "main.kestrel";

        const root = try self.spawnWithDefaults(
            Transform.identity,
            null,
            root_name,
            .{ .expanded = true, .tag = .untagged },
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
        );
        self.root = root;

        _ = try self.spawnWithDefaults(
            .{ .translation = Vec3.init(0, 2.5, 6.0) },
            root,
            "Main Camera",
            .{ .expanded = false, .tag = .main_camera, .components = .{ .camera = true } },
            .{ .fov_deg = 45.0, .is_main = true },
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
        );

        const sun = try self.spawnWithDefaults(
            .{ .translation = Vec3.init(0, 8.0, 4.0) },
            root,
            "Directional Light",
            .{ .expanded = false, .tag = .light, .components = .{ .light = true, .volume = true }, .euler_deg = .{ 45, 325, 0 } },
            .{},
            .{ .kind = .directional, .elevation_deg = 45.0, .azimuth_deg = 325.0, .shadow_distance = 80.0 },
            .{ .ev100 = 14.0, .auto_exposure = true, .rcas_sharpness = 0.72 },
            .{},
            .{},
            .{},
            .{},
            .{},
        );

        _ = try self.spawnWithDefaults(
            Transform.identity,
            root,
            "Global Volume",
            .{ .expanded = false, .tag = .environment, .layer = .post_processing, .components = .{ .volume = true } },
            .{},
            .{},
            .{ .ev100 = 14.0, .auto_exposure = true, .rcas_sharpness = 0.72 },
            .{},
            .{},
            .{},
            .{},
            .{},
        );

        const geom = try self.spawnWithDefaults(
            Transform.identity,
            root,
            "Scene Geometry",
            .{ .expanded = true, .tag = .untagged, .components = .{ .mesh_renderer = true, .collider = true } },
            .{},
            .{},
            .{},
            .{ .cast_shadows = true, .receive_shadows = true },
            .{ .motion = .static },
            .{ .shape = .box, .half_extents = .{ 12.0, 0.25, 12.0 } },
            .{},
            .{},
        );

        _ = try self.spawnWithDefaults(
            .{ .translation = Vec3.init(0.0, 4.0, 0.0) },
            geom,
            "Physics Crate",
            .{ .expanded = false, .tag = .player, .components = .{ .mesh_renderer = true, .rigidbody = true, .collider = true } },
            .{},
            .{},
            .{},
            .{ .cast_shadows = true, .receive_shadows = true },
            .{ .motion = .dynamic, .mass = 2.0, .use_gravity = true },
            .{ .shape = .box, .half_extents = .{ 0.5, 0.5, 0.5 } },
            .{},
            .{},
        );

        _ = try self.spawnWithDefaults(
            Transform.identity,
            geom,
            "Game Manager",
            .{ .expanded = false, .tag = .player, .components = .{ .script = true } },
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
            .{ .enabled = true, .script_id = 1 },
            .{},
        );

        _ = try self.spawnWithDefaults(
            Transform.identity,
            root,
            "UI Canvas",
            .{ .expanded = false, .tag = .ui, .layer = .ui, .components = .{ .ui_canvas = true } },
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
            .{ .sort_order = 0, .scale_factor = 1.0 },
        );

        self.scene.updateTransforms(null);
        self.selected = sun;
    }

    // =========================================================================
    // Unity-Style Edit <-> Play Mode Lifecycle (with Snapshot/Restore & Jolt)
    // =========================================================================
    pub fn enterPlayMode(self: *EngineRuntime) !void {
        if (self.mode == .play) return;
        if (self.mode == .paused) {
            self.mode = .play;
            return;
        }

        // Capture exact Edit-mode scene before simulation mutates anything
        self.play_snapshot = serializer.SceneSnapshot.capture(&self.scene, self.root, self.selected);
        self.play_elapsed_sec = 0.0;
        self.fixed_ticks = 0;

        // Spin up real Jolt Physics world and register all Rigidbody / Collider GameObjects
        var pw = try physics.World.init(1024);
        errdefer pw.deinit();
        self.physics_body_count = 0;

        var rows: [256]VisibleRow = undefined;
        const n = self.collectVisibleRows(&rows);
        for (rows[0..n]) |row| {
            const hdr = self.scene.world.get(row.entity, components.GameObjectHeader) orelse continue;
            if (!hdr.active) continue;
            if (!hdr.components.rigidbody and !hdr.components.collider) continue;

            const lt = self.scene.world.get(row.entity, scene_mod.LocalTransform) orelse continue;
            const rb = self.scene.world.getMut(row.entity, components.Rigidbody) orelse continue;
            const col = self.scene.world.get(row.entity, components.Collider) orelse continue;

            const motion: physics.Motion = if (hdr.components.rigidbody) rb.motion else .static;
            const body = pw.add(.{
                .position = .{ .x = lt.value.translation.x, .y = lt.value.translation.y, .z = lt.value.translation.z },
                .size = .{ .x = col.half_extents[0], .y = col.half_extents[1], .z = col.half_extents[2] },
                .rotation = .{ .x = lt.value.rotation.x, .y = lt.value.rotation.y, .z = lt.value.rotation.z, .w = lt.value.rotation.w },
                .friction = rb.friction,
                .restitution = rb.restitution,
                .shape = col.shape,
                .motion = motion,
                .sensor = @intFromBool(col.is_trigger),
            }) catch continue;
            rb.runtime_body = body;
            self.physics_body_count += 1;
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

    /// Runs one fixed simulation step: Jolt Physics -> ECS LocalTransform/Rigidbody sync -> WorldTransform update.
    pub fn fixedUpdate(self: *EngineRuntime, dt: f32) void {
        self.play_elapsed_sec += dt;
        self.fixed_ticks += 1;

        if (self.physics_world) |*pw| {
            pw.step() catch {};

            var rows: [256]VisibleRow = undefined;
            const n = self.collectVisibleRows(&rows);
            for (rows[0..n]) |row| {
                const hdr = self.scene.world.get(row.entity, components.GameObjectHeader) orelse continue;
                if (!hdr.active or !hdr.components.rigidbody) continue;
                const rb = self.scene.world.getMut(row.entity, components.Rigidbody) orelse continue;
                if (rb.runtime_body == .invalid or rb.motion == .static) continue;

                const st = pw.get(rb.runtime_body) catch continue;
                rb.linear_velocity = .{ st.velocity.x, st.velocity.y, st.velocity.z };
                if (self.scene.world.getMut(row.entity, scene_mod.LocalTransform)) |lt| {
                    lt.value.translation = Vec3.init(st.position.x, st.position.y, st.position.z);
                    lt.value.rotation = Quat.init(st.rotation.x, st.rotation.y, st.rotation.z, st.rotation.w);
                }
            }
        }
        self.scene.updateTransforms(null);
    }

    /// Synchronizes ECS `LightComponent`, `PostProcessVolume`, `CameraComponent`, and `MeshRenderer`
    /// directly into the Vulkan renderer's `View`.
    pub fn syncToRendererView(self: *EngineRuntime, view: *renderer.render_scene.View) void {
        var rows: [256]VisibleRow = undefined;
        const n = self.collectVisibleRows(&rows);
        for (rows[0..n]) |row| {
            const hdr = self.scene.world.get(row.entity, components.GameObjectHeader) orelse continue;
            if (!hdr.active) continue;

            if (hdr.components.light) {
                if (self.scene.world.get(row.entity, components.LightComponent)) |light| {
                    if (light.kind == .directional) {
                        view.sun_elevation = light.elevation_deg;
                        view.sun_azimuth = light.azimuth_deg;
                        view.shadow_distance = light.shadow_distance;
                    }
                }
            }
            if (hdr.components.volume) {
                if (self.scene.world.get(row.entity, components.PostProcessVolume)) |vol| {
                    if (vol.is_global) {
                        view.ev100 = vol.ev100;
                        view.exposure = if (vol.auto_exposure) .auto else .manual;
                        view.exposure_compensation = vol.exposure_compensation;
                        view.sharpness = vol.rcas_sharpness;
                    }
                }
            }
            if (hdr.components.camera) {
                if (self.scene.world.get(row.entity, components.CameraComponent)) |cam| {
                    if (cam.is_main) {
                        view.camera.fov = std.math.degreesToRadians(cam.fov_deg);
                    }
                }
            }
        }
    }

    // =========================================================================
    // Authoring Operations (Hierarchy, Transform, Components, Undo/Redo, Save)
    // =========================================================================
    pub fn createGameObject(self: *EngineRuntime, parent: ?Entity, name_prefix: []const u8, mask: components.ComponentMask) !Entity {
        const target_parent = parent orelse self.root;
        var buf: [31]u8 = undefined;
        const nm = std.fmt.bufPrint(&buf, "{s} ({d})", .{ name_prefix[0..@min(name_prefix.len, 22)], self.spawn_counter }) catch "GameObject";
        self.spawn_counter += 1;

        const e = try self.spawnWithDefaults(
            Transform.identity,
            target_parent,
            nm,
            .{ .expanded = true, .components = mask },
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
            .{},
        );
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
        const cam = if (self.scene.world.get(self.selected, components.CameraComponent)) |p| p.* else components.CameraComponent{};
        const light = if (self.scene.world.get(self.selected, components.LightComponent)) |p| p.* else components.LightComponent{};
        const vol = if (self.scene.world.get(self.selected, components.PostProcessVolume)) |p| p.* else components.PostProcessVolume{};
        const mr = if (self.scene.world.get(self.selected, components.MeshRenderer)) |p| p.* else components.MeshRenderer{};
        var rb = if (self.scene.world.get(self.selected, components.Rigidbody)) |p| p.* else components.Rigidbody{};
        rb.runtime_body = .invalid;
        const col = if (self.scene.world.get(self.selected, components.Collider)) |p| p.* else components.Collider{};
        const scr = if (self.scene.world.get(self.selected, components.ScriptComponent)) |p| p.* else components.ScriptComponent{};
        const canvas = if (self.scene.world.get(self.selected, components.UiCanvas)) |p| p.* else components.UiCanvas{};
        const src_name = self.scene.nameOf(self.selected) orelse "GameObject";

        var new_lt = lt;
        new_lt.value.translation.x += 1.0;

        var buf: [31]u8 = undefined;
        const nm = std.fmt.bufPrint(&buf, "{s} ({d})", .{ src_name[0..@min(src_name.len, 22)], self.spawn_counter }) catch "GameObject";
        self.spawn_counter += 1;

        const copy = try self.spawnWithDefaults(new_lt.value, parent, nm, hdr, cam, light, vol, mr, rb, col, scr, canvas);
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
        const hdr = self.scene.world.getMut(e, components.GameObjectHeader) orelse return null;
        const before = hdr.components;
        const added: ?[]const u8 = if (!hdr.components.mesh_renderer) blk: {
            hdr.components.mesh_renderer = true;
            break :blk "MeshRenderer";
        } else if (!hdr.components.rigidbody) blk: {
            hdr.components.rigidbody = true;
            break :blk "Rigidbody";
        } else if (!hdr.components.collider) blk: {
            hdr.components.collider = true;
            break :blk "Collider";
        } else if (!hdr.components.script) blk: {
            hdr.components.script = true;
            break :blk "ScriptComponent";
        } else if (!hdr.components.light) blk: {
            hdr.components.light = true;
            break :blk "Light";
        } else if (!hdr.components.volume) blk: {
            hdr.components.volume = true;
            break :blk "PostProcessVolume";
        } else if (!hdr.components.camera) blk: {
            hdr.components.camera = true;
            break :blk "Camera";
        } else if (!hdr.components.ui_canvas) blk: {
            hdr.components.ui_canvas = true;
            break :blk "UiCanvas";
        } else null;

        if (added != null) {
            self.undo.push(.{ .set_components = .{ .entity = e, .before = before, .after = hdr.components } });
        }
        return added;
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
                if (self.scene.world.getMut(c.entity, components.GameObjectHeader)) |h| h.components = c.before;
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
                if (self.scene.world.getMut(c.entity, components.GameObjectHeader)) |h| h.components = c.after;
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

    /// Casts a physics ray in Play Mode and returns the hit ECS `Entity` + world hit point.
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

        var rows: [256]VisibleRow = undefined;
        const n = self.collectVisibleRows(&rows);
        for (rows[0..n]) |row| {
            const rb = self.scene.world.get(row.entity, components.Rigidbody) orelse continue;
            if (rb.runtime_body == hit.body) {
                return .{
                    .entity = row.entity,
                    .fraction = hit.fraction,
                    .point = .{ hit.point.x, hit.point.y, hit.point.z },
                };
            }
        }
        return null;
    }

    /// Unity-style Prefab instantiation: spawns a reusable template (`physics_box`, `point_light`, `script_actor`).
    pub const PrefabKind = enum { physics_box, point_light, script_actor };

    pub fn instantiatePrefab(self: *EngineRuntime, kind: PrefabKind, pos: [3]f32) !Entity {
        var buf: [31]u8 = undefined;
        const idx = self.spawn_counter;
        self.spawn_counter += 1;
        const e = switch (kind) {
            .physics_box => try self.spawnWithDefaults(
                .{ .translation = Vec3.init(pos[0], pos[1], pos[2]) },
                self.root,
                std.fmt.bufPrint(&buf, "PhysicsBox ({d})", .{idx}) catch "PhysicsBox",
                .{ .tag = .player, .components = .{ .mesh_renderer = true, .rigidbody = true, .collider = true } },
                .{},
                .{},
                .{},
                .{},
                .{ .motion = .dynamic, .mass = 1.5 },
                .{ .shape = .box, .half_extents = .{ 0.5, 0.5, 0.5 } },
                .{},
                .{},
            ),
            .point_light => try self.spawnWithDefaults(
                .{ .translation = Vec3.init(pos[0], pos[1], pos[2]) },
                self.root,
                std.fmt.bufPrint(&buf, "PointLight ({d})", .{idx}) catch "PointLight",
                .{ .tag = .light, .components = .{ .light = true } },
                .{},
                .{ .kind = .point, .intensity = 2.5, .range = 18.0 },
                .{},
                .{},
                .{},
                .{},
                .{},
                .{},
            ),
            .script_actor => try self.spawnWithDefaults(
                .{ .translation = Vec3.init(pos[0], pos[1], pos[2]) },
                self.root,
                std.fmt.bufPrint(&buf, "ScriptActor ({d})", .{idx}) catch "ScriptActor",
                .{ .tag = .player, .components = .{ .mesh_renderer = true, .script = true } },
                .{},
                .{},
                .{},
                .{},
                .{},
                .{},
                .{ .enabled = true, .script_id = idx },
                .{},
            ),
        };
        self.scene.updateTransforms(null);
        self.selected = e;
        return e;
    }

    pub fn entityCount(self: *const EngineRuntime) u32 {
        return self.scene.world.stats().entities;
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

test "EngineRuntime Edit->Play (real Jolt gravity) -> Stop snapshot restore & Undo/Redo" {
    var rt = try EngineRuntime.init(std.testing.allocator, "spheres");
    defer rt.deinit();

    const crate = rt.scene.findByName("Physics Crate").?;
    const start_y = rt.scene.world.get(crate, scene_mod.LocalTransform).?.value.translation.y;
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), start_y, 1e-4);

    // Enter Play Mode: Jolt Physics steps dynamic crate downward under gravity!
    try rt.enterPlayMode();
    try std.testing.expectEqual(Mode.play, rt.mode);
    try std.testing.expect(rt.physics_body_count >= 2);
    for (0..20) |_| rt.fixedUpdate(physics.fixed_dt);
    const sim_y = rt.scene.world.get(crate, scene_mod.LocalTransform).?.value.translation.y;
    try std.testing.expect(sim_y < start_y - 0.1);

    // Exit Play Mode: exact Edit-mode snapshot restored!
    try rt.exitPlayMode();
    try std.testing.expectEqual(Mode.edit, rt.mode);
    const restored_crate = rt.scene.findByName("Physics Crate").?;
    const restored_y = rt.scene.world.get(restored_crate, scene_mod.LocalTransform).?.value.translation.y;
    try std.testing.expectApproxEqAbs(start_y, restored_y, 1e-4);

    // Undo / Redo test on Transform edit
    rt.applyLocalTransform(restored_crate, .{ 10.0, 4.0, 0.0 }, .{ 0, 0, 0 }, .{ 1, 1, 1 }, true);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), rt.scene.world.get(restored_crate, scene_mod.LocalTransform).?.value.translation.x, 1e-4);
    try std.testing.expect(rt.undoLast());
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), rt.scene.world.get(restored_crate, scene_mod.LocalTransform).?.value.translation.x, 1e-4);
    try std.testing.expect(rt.redoLast());
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), rt.scene.world.get(restored_crate, scene_mod.LocalTransform).?.value.translation.x, 1e-4);
}
