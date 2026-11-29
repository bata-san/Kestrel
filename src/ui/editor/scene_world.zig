const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const icons = @import("../icons.zig");
const widgets = @import("../widgets.zig");

const Entity = engine.ecs.Entity;
const Transform = core.math.Transform;
const Vec3 = core.math.Vec3;
const Quat = core.math.Quat;

/// Unity-like composable component bitflags attached to any GameObject entity.
/// Every GameObject implicitly has a `Transform` (`LocalTransform` + `WorldTransform`).
pub const ComponentMask = bitpack struct(u16) {
    camera: bool = false,
    light: bool = false,
    volume: bool = false,
    mesh_renderer: bool = false,
    zig_behaviour: bool = false,
    ui_canvas: bool = false,
    _pad: u10 = 0,
};

pub const Tag = enum(u8) {
    untagged,
    main_camera,
    light,
    environment,
    player,
    ui,

    pub fn label(self: Tag) []const u8 {
        return switch (self) {
            .untagged => "Untagged",
            .main_camera => "MainCamera",
            .light => "Light",
            .environment => "Environment",
            .player => "Player",
            .ui => "UI",
        };
    }
};

/// Unity-like GameObject metadata component stored directly in Kestrel's ECS `Scene`.
pub const GameObjectMeta = extern struct {
    active: bool = true,
    expanded: bool = true,
    tag: Tag = .untagged,
    layer: u8 = 0,
    components: ComponentMask = .{},
    _pad: u16 = 0,
    euler_deg: [3]f32 = .{ 0, 0, 0 },

    pub fn primaryIcon(self: *const GameObjectMeta) icons.Icon {
        if (self.components.camera) return .camera;
        if (self.components.light) return .sun;
        if (self.components.volume) return .globe;
        if (self.components.zig_behaviour and !self.components.mesh_renderer) return .code;
        if (self.components.ui_canvas) return .layout;
        if (self.components.mesh_renderer) return .layers;
        return .box;
    }

    pub fn primaryTint(self: *const GameObjectMeta) [4]f32 {
        if (self.components.camera) return widgets.Colors.purple;
        if (self.components.light) return widgets.Colors.amber;
        if (self.components.volume) return widgets.Colors.cyan;
        if (self.components.zig_behaviour and !self.components.mesh_renderer) return widgets.Colors.emerald;
        if (self.components.ui_canvas) return widgets.Colors.text_hi;
        if (self.components.mesh_renderer) return widgets.Colors.accent;
        return widgets.Colors.text_mid;
    }

    pub fn componentCount(self: *const GameObjectMeta) u32 {
        var n: u32 = 1; // Transform is always present
        if (self.components.camera) n += 1;
        if (self.components.light) n += 1;
        if (self.components.volume) n += 1;
        if (self.components.mesh_renderer) n += 1;
        if (self.components.zig_behaviour) n += 1;
        if (self.components.ui_canvas) n += 1;
        return n;
    }
};

pub const GameScene = engine.scene.Scene(&.{GameObjectMeta});

pub const VisibleRow = struct {
    entity: Entity,
    depth: u32,
    has_children: bool,
};

/// Real ECS-backed Unity-like GameObject + Component scene world owned by Kestrel Editor.
/// All GameObjects live in `engine.scene.Scene` with real `LocalTransform`, `WorldTransform`,
/// `Parent`, `Hierarchy`, `Depth`, `DebugName`, and `GameObjectMeta` components.
pub const EditorScene = struct {
    scene: GameScene,
    root: Entity = Entity.none,
    selected: Entity = Entity.none,
    spawn_counter: u32 = 1,

    pub fn init(allocator: std.mem.Allocator, scene_label: []const u8) !EditorScene {
        var gs = try GameScene.init(allocator, .{});
        errdefer gs.deinit();

        var self: EditorScene = .{ .scene = gs };
        try self.populateDefaultScene(scene_label);
        return self;
    }

    pub fn deinit(self: *EditorScene) void {
        self.scene.deinit();
    }

    fn populateDefaultScene(self: *EditorScene, scene_label: []const u8) !void {
        var root_name_buf: [31]u8 = undefined;
        const root_name = std.fmt.bufPrint(&root_name_buf, "{s}.scene", .{scene_label[0..@min(scene_label.len, 24)]}) catch "Main.scene";

        const root = try self.scene.spawnNode(Transform.identity, null, .{
            GameObjectMeta{ .expanded = true, .tag = .untagged },
        });
        try self.scene.setName(root, root_name);
        self.root = root;

        const cam = try self.scene.spawnNode(.{ .translation = Vec3.init(0, 2.5, 6.0) }, root, .{
            GameObjectMeta{ .expanded = false, .tag = .main_camera, .components = .{ .camera = true } },
        });
        try self.scene.setName(cam, "Main Camera");

        const sun = try self.scene.spawnNode(.{ .translation = Vec3.init(0, 8.0, 4.0) }, root, .{
            GameObjectMeta{
                .expanded = false,
                .tag = .light,
                .components = .{ .light = true, .volume = true },
                .euler_deg = .{ 45, -35, 0 },
            },
        });
        try self.scene.setName(sun, "Directional Light");

        const vol = try self.scene.spawnNode(Transform.identity, root, .{
            GameObjectMeta{ .expanded = false, .tag = .environment, .components = .{ .volume = true } },
        });
        try self.scene.setName(vol, "Global Volume");

        const mesh = try self.scene.spawnNode(Transform.identity, root, .{
            GameObjectMeta{ .expanded = true, .tag = .untagged, .components = .{ .mesh_renderer = true } },
        });
        try self.scene.setName(mesh, "Scene Geometry");

        const gm = try self.scene.spawnNode(Transform.identity, mesh, .{
            GameObjectMeta{ .expanded = false, .tag = .player, .components = .{ .zig_behaviour = true } },
        });
        try self.scene.setName(gm, "Game Manager");

        const ui_canvas = try self.scene.spawnNode(Transform.identity, root, .{
            GameObjectMeta{ .expanded = false, .tag = .ui, .components = .{ .ui_canvas = true } },
        });
        try self.scene.setName(ui_canvas, "UI Canvas");

        self.scene.updateTransforms(null);
        // Select Directional Light by default so Inspector shows Transform + Light + Volume live controls
        self.selected = sun;
    }

    pub fn createGameObject(self: *EditorScene, parent: ?Entity, name_prefix: []const u8, mask: ComponentMask) !Entity {
        const target_parent = parent orelse self.root;
        const e = try self.scene.spawnNode(Transform.identity, target_parent, .{
            GameObjectMeta{ .expanded = true, .components = mask },
        });
        var buf: [31]u8 = undefined;
        const nm = std.fmt.bufPrint(&buf, "{s} ({d})", .{ name_prefix[0..@min(name_prefix.len, 22)], self.spawn_counter }) catch "GameObject";
        self.spawn_counter += 1;
        try self.scene.setName(e, nm);
        if (self.scene.world.getMut(target_parent, GameObjectMeta)) |pm| {
            pm.expanded = true;
        }
        self.scene.updateTransforms(null);
        self.selected = e;
        return e;
    }

    pub fn duplicateSelected(self: *EditorScene) !?Entity {
        if (self.selected.isNone() or self.selected.eql(self.root)) return null;
        const parent = self.scene.parentOf(self.selected) orelse self.root;
        const lt = if (self.scene.world.get(self.selected, engine.scene.LocalTransform)) |ptr| ptr.* else engine.scene.LocalTransform{};
        const meta = if (self.scene.world.get(self.selected, GameObjectMeta)) |ptr| ptr.* else GameObjectMeta{};
        const src_name = self.scene.nameOf(self.selected) orelse "GameObject";

        var new_lt = lt;
        new_lt.value.translation.x += 1.0;

        const copy = try self.scene.spawnNode(new_lt.value, parent, .{meta});
        var buf: [31]u8 = undefined;
        const nm = std.fmt.bufPrint(&buf, "{s} ({d})", .{ src_name[0..@min(src_name.len, 22)], self.spawn_counter }) catch "GameObject";
        self.spawn_counter += 1;
        try self.scene.setName(copy, nm);
        self.scene.updateTransforms(null);
        self.selected = copy;
        return copy;
    }

    pub fn deleteSelected(self: *EditorScene) !bool {
        if (self.selected.isNone() or self.selected.eql(self.root)) return false;
        const parent = self.scene.parentOf(self.selected) orelse self.root;
        try self.scene.destroyImmediate(self.selected, .recursive);
        self.scene.updateTransforms(null);
        self.selected = parent;
        return true;
    }

    pub fn attachNextComponent(self: *EditorScene, e: Entity) ?[]const u8 {
        const meta = self.scene.world.getMut(e, GameObjectMeta) orelse return null;
        if (!meta.components.mesh_renderer) {
            meta.components.mesh_renderer = true;
            return "MeshRenderer";
        }
        if (!meta.components.zig_behaviour) {
            meta.components.zig_behaviour = true;
            return "ZigBehaviour";
        }
        if (!meta.components.light) {
            meta.components.light = true;
            return "Light";
        }
        if (!meta.components.volume) {
            meta.components.volume = true;
            return "Volume";
        }
        if (!meta.components.camera) {
            meta.components.camera = true;
            return "Camera";
        }
        if (!meta.components.ui_canvas) {
            meta.components.ui_canvas = true;
            return "Canvas";
        }
        return null;
    }

    pub fn applyLocalTransform(self: *EditorScene, e: Entity, pos: [3]f32, euler_deg: [3]f32, scale: [3]f32) void {
        if (self.scene.world.getMut(e, GameObjectMeta)) |m| {
            m.euler_deg = euler_deg;
        }
        if (self.scene.world.getMut(e, engine.scene.LocalTransform)) |lt| {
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

    pub fn entityCount(self: *const EditorScene) u32 {
        return self.scene.world.stats().entities;
    }

    pub fn collectVisibleRows(self: *EditorScene, out: []VisibleRow) usize {
        var count: usize = 0;
        if (!self.root.isNone() and self.scene.isNode(self.root)) {
            self.walk(self.root, 0, out, &count);
        }
        return count;
    }

    fn walk(self: *EditorScene, e: Entity, depth: u32, out: []VisibleRow, count: *usize) void {
        if (count.* >= out.len) return;
        const child_count = self.scene.childCount(e);
        out[count.*] = .{
            .entity = e,
            .depth = depth,
            .has_children = child_count > 0,
        };
        count.* += 1;

        const expanded = if (self.scene.world.get(e, GameObjectMeta)) |m| m.expanded else true;
        if (!expanded or child_count == 0) return;

        var child = self.scene.firstChild(e);
        while (child) |c| {
            self.walk(c, depth + 1, out, count);
            child = self.scene.nextSibling(c);
        }
    }
};

test "EditorScene Unity-style GameObject creation, component attachment, transform & deletion" {
    var ed = try EditorScene.init(std.testing.allocator, "spheres");
    defer ed.deinit();

    const initial_count = ed.entityCount();
    try std.testing.expect(initial_count >= 7);

    const go = try ed.createGameObject(ed.root, "Cube", .{ .mesh_renderer = true });
    try std.testing.expectEqual(initial_count + 1, ed.entityCount());

    const added = ed.attachNextComponent(go);
    try std.testing.expect(added != null);
    try std.testing.expect(ed.scene.world.get(go, GameObjectMeta).?.components.zig_behaviour);

    ed.applyLocalTransform(go, .{ 1.5, 2.5, -3.0 }, .{ 10, 20, 30 }, .{ 2, 2, 2 });
    const lt = ed.scene.world.get(go, engine.scene.LocalTransform).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), lt.value.translation.x, 1e-4);

    const dup = (try ed.duplicateSelected()).?;
    try std.testing.expectEqual(initial_count + 2, ed.entityCount());
    try std.testing.expect(ed.selected.eql(dup));

    try std.testing.expect(try ed.deleteSelected());
    try std.testing.expectEqual(initial_count + 1, ed.entityCount());
}
