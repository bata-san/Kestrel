//! Human-readable `.kestrel` Scene Serializer & In-Memory Play Mode Snapshot/Restore.
//! True sparse archetype serialization: only attaches ECS components present on each GameObject.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const ecs = @import("ecs/root.zig");
const scene_mod = @import("scene/root.zig");
const components = @import("components.zig");

const Entity = ecs.Entity;
const Transform = core.math.Transform;
const Vec3 = core.math.Vec3;
const Quat = core.math.Quat;

pub const GameScene = scene_mod.Scene(&components.engine_components);

pub const SerializedNode = struct {
    parent_index: i32 = -1,
    name_buf: [31]u8 = @splat(0),
    name_len: u8 = 0,
    pos: [3]f32 = .{ 0, 0, 0 },
    euler_deg: [3]f32 = .{ 0, 0, 0 },
    scale: [3]f32 = .{ 1, 1, 1 },
    header: components.GameObjectHeader = .{},
    camera: components.CameraComponent = .{},
    light: components.LightComponent = .{},
    volume: components.PostProcessVolume = .{},
    mesh_renderer: components.MeshRenderer = .{},
    rigidbody: components.Rigidbody = .{},
    collider: components.Collider = .{},
    script: components.ScriptComponent = .{},
    ui_canvas: components.UiCanvas = .{},

    pub fn name(self: *const SerializedNode) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// In-memory scene snapshot used for Unity-style Edit <-> Play Mode snapshot & restore
/// as well as `.kestrel` disk persistence. Preserves exact sparse ECS archetypes.
pub const SceneSnapshot = struct {
    pub const max_nodes = 256;
    nodes: [max_nodes]SerializedNode = undefined,
    count: usize = 0,
    selected_index: i32 = -1,

    pub fn capture(gs: *GameScene, root: Entity, selected: Entity) SceneSnapshot {
        var snap: SceneSnapshot = .{};
        if (!root.isNone() and gs.isNode(root)) {
            snap.walkCapture(gs, root, -1, selected);
        }
        return snap;
    }

    fn walkCapture(self: *SceneSnapshot, gs: *GameScene, e: Entity, parent_idx: i32, selected: Entity) void {
        if (self.count >= max_nodes) return;
        const my_idx: i32 = @intCast(self.count);
        if (e.eql(selected)) self.selected_index = my_idx;

        var node: SerializedNode = .{ .parent_index = parent_idx };
        if (gs.nameOf(e)) |nm| {
            const n = @min(nm.len, node.name_buf.len);
            @memcpy(node.name_buf[0..n], nm[0..n]);
            node.name_len = @intCast(n);
        }
        if (gs.world.get(e, scene_mod.LocalTransform)) |lt| {
            node.pos = .{ lt.value.translation.x, lt.value.translation.y, lt.value.translation.z };
            node.scale = .{ lt.value.scale.x, lt.value.scale.y, lt.value.scale.z };
        }
        if (gs.world.get(e, components.GameObjectHeader)) |h| {
            node.header = h.*;
            node.euler_deg = h.euler_deg;
        }
        // Capture only actually attached ECS components (true sparse archetype!)
        node.header.components = .{
            .camera = gs.world.has(e, components.CameraComponent),
            .light = gs.world.has(e, components.LightComponent),
            .volume = gs.world.has(e, components.PostProcessVolume),
            .mesh_renderer = gs.world.has(e, components.MeshRenderer),
            .rigidbody = gs.world.has(e, components.Rigidbody),
            .collider = gs.world.has(e, components.Collider),
            .script = gs.world.has(e, components.ScriptComponent),
            .ui_canvas = gs.world.has(e, components.UiCanvas),
        };
        if (gs.world.get(e, components.CameraComponent)) |c| node.camera = c.*;
        if (gs.world.get(e, components.LightComponent)) |l| node.light = l.*;
        if (gs.world.get(e, components.PostProcessVolume)) |v| node.volume = v.*;
        if (gs.world.get(e, components.MeshRenderer)) |m| node.mesh_renderer = m.*;
        if (gs.world.get(e, components.Rigidbody)) |rb| {
            node.rigidbody = rb.*;
            node.rigidbody.runtime_body = .invalid;
        }
        if (gs.world.get(e, components.Collider)) |co| node.collider = co.*;
        if (gs.world.get(e, components.ScriptComponent)) |sc| {
            node.script = sc.*;
            node.script.started = false;
        }
        if (gs.world.get(e, components.UiCanvas)) |uc| node.ui_canvas = uc.*;

        self.nodes[self.count] = node;
        self.count += 1;

        var child = gs.firstChild(e);
        while (child) |c| {
            self.walkCapture(gs, c, my_idx, selected);
            child = gs.nextSibling(c);
        }
    }

    pub const RestoreResult = struct {
        root: Entity,
        selected: Entity,
    };

    pub fn restoreInto(self: *const SceneSnapshot, gs: *GameScene, old_root: Entity) !RestoreResult {
        if (!old_root.isNone() and gs.isNode(old_root)) {
            try gs.destroyImmediate(old_root, .recursive);
        }

        var spawned: [max_nodes]Entity = @splat(Entity.none);
        for (self.nodes[0..self.count], 0..) |*node, i| {
            const parent: ?Entity = if (node.parent_index >= 0 and node.parent_index < @as(i32, @intCast(i)))
                spawned[@intCast(node.parent_index)]
            else
                null;

            const rx = std.math.degreesToRadians(node.euler_deg[0]);
            const ry = std.math.degreesToRadians(node.euler_deg[1]);
            const rz = std.math.degreesToRadians(node.euler_deg[2]);
            const rot = Quat.fromAxisAngle(Vec3.unit_y, ry)
                .mul(Quat.fromAxisAngle(Vec3.unit_x, rx))
                .mul(Quat.fromAxisAngle(Vec3.unit_z, rz))
                .normalize();

            const local: Transform = .{
                .translation = Vec3.init(node.pos[0], node.pos[1], node.pos[2]),
                .rotation = rot,
                .scale = Vec3.init(@max(node.scale[0], 0.001), @max(node.scale[1], 0.001), @max(node.scale[2], 0.001)),
            };

            // Spawn with ONLY GameObjectHeader, then sparsely attach only enabled components
            const e = try gs.spawnNode(local, parent, .{node.header});
            try gs.setName(e, node.name());

            const m = node.header.components;
            if (m.camera) _ = try gs.world.add(e, node.camera);
            if (m.light) _ = try gs.world.add(e, node.light);
            if (m.volume) _ = try gs.world.add(e, node.volume);
            if (m.mesh_renderer) _ = try gs.world.add(e, node.mesh_renderer);
            if (m.rigidbody) _ = try gs.world.add(e, node.rigidbody);
            if (m.collider) _ = try gs.world.add(e, node.collider);
            if (m.script) _ = try gs.world.add(e, node.script);
            if (m.ui_canvas) _ = try gs.world.add(e, node.ui_canvas);

            spawned[i] = e;
        }
        gs.updateTransforms(null);

        const root = if (self.count > 0) spawned[0] else Entity.none;
        const selected = if (self.selected_index >= 0 and @as(usize, @intCast(self.selected_index)) < self.count)
            spawned[@intCast(self.selected_index)]
        else
            root;
        return .{ .root = root, .selected = selected };
    }

    /// Formats the snapshot into a clean human-readable `.kestrel` scene text buffer.
    pub fn formatText(self: *const SceneSnapshot, out: []u8) ![]const u8 {
        var pos: usize = 0;
        const hdr = try std.fmt.bufPrint(out[pos..], "# Kestrel Scene v1\nnode_count={d}\nselected={d}\n", .{ self.count, self.selected_index });
        pos += hdr.len;

        for (self.nodes[0..self.count], 0..) |*n, i| {
            const mask_bits: u16 = @bitCast(n.header.components);
            const line = try std.fmt.bufPrint(
                out[pos..],
                "node[{d}] parent={d} name=\"{s}\" active={d} tag={d} mask=0x{x:0>4} pos={d:.3},{d:.3},{d:.3} rot={d:.2},{d:.2},{d:.2} scale={d:.3},{d:.3},{d:.3} placement={d}\n",
                .{
                    i,
                    n.parent_index,
                    n.name(),
                    @intFromBool(n.header.active),
                    @intFromEnum(n.header.tag),
                    mask_bits,
                    n.pos[0],
                    n.pos[1],
                    n.pos[2],
                    n.euler_deg[0],
                    n.euler_deg[1],
                    n.euler_deg[2],
                    n.scale[0],
                    n.scale[1],
                    n.scale[2],
                    n.mesh_renderer.placement_index,
                },
            );
            pos += line.len;
        }
        return out[0..pos];
    }

    pub fn saveToFile(self: *const SceneSnapshot, path: []const u8) !usize {
        var buf: [32 * 1024]u8 = undefined;
        const text = try self.formatText(&buf);
        const f = try platform.file.File.create(path);
        defer f.close();
        try f.writeAll(text);
        return text.len;
    }

    pub fn parseText(text: []const u8) !SceneSnapshot {
        var snap: SceneSnapshot = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \r\t");
            if (line.len == 0 or line[0] == '#') continue;
            if (std.mem.startsWith(u8, line, "selected=")) {
                snap.selected_index = std.fmt.parseInt(i32, line["selected=".len..], 10) catch -1;
                continue;
            }
            if (!std.mem.startsWith(u8, line, "node[")) continue;
            if (snap.count >= max_nodes) break;

            var node: SerializedNode = .{};
            if (extractField(line, "parent=")) |v| node.parent_index = std.fmt.parseInt(i32, v, 10) catch -1;
            if (extractQuoted(line, "name=\"")) |nm| {
                const n = @min(nm.len, node.name_buf.len);
                @memcpy(node.name_buf[0..n], nm[0..n]);
                node.name_len = @intCast(n);
            }
            if (extractField(line, "active=")) |v| node.header.active = (std.fmt.parseInt(u8, v, 10) catch 1) != 0;
            if (extractField(line, "tag=")) |v| {
                const tv = std.fmt.parseInt(u8, v, 10) catch 0;
                node.header.tag = @enumFromInt(tv);
            }
            if (extractField(line, "mask=0x")) |v| {
                const bits = std.fmt.parseInt(u16, v, 16) catch 0;
                node.header.components = @bitCast(bits);
            }
            if (extractField(line, "pos=")) |v| node.pos = parseVec3(v);
            if (extractField(line, "rot=")) |v| {
                node.euler_deg = parseVec3(v);
                node.header.euler_deg = node.euler_deg;
            }
            if (extractField(line, "scale=")) |v| node.scale = parseVec3(v);
            if (extractField(line, "placement=")) |v| {
                node.mesh_renderer.placement_index = std.fmt.parseInt(u32, v, 10) catch components.invalid_placement;
            }

            snap.nodes[snap.count] = node;
            snap.count += 1;
        }
        return snap;
    }

    pub fn loadFromFile(path: []const u8) !SceneSnapshot {
        const f = try platform.file.File.openRead(path);
        defer f.close();
        var buf: [32 * 1024]u8 = undefined;
        const data = try f.readToEnd(&buf);
        return parseText(data);
    }
};

fn extractField(line: []const u8, key: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, line, key) orelse return null) + key.len;
    const rest = line[start..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    return rest[0..end];
}

fn extractQuoted(line: []const u8, key: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, line, key) orelse return null) + key.len;
    const rest = line[start..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return rest[0..end];
}

fn parseVec3(s: []const u8) [3]f32 {
    var out: [3]f32 = .{ 0, 0, 0 };
    var it = std.mem.splitScalar(u8, s, ',');
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i >= 3) break;
        out[i] = std.fmt.parseFloat(f32, tok) catch 0;
    }
    return out;
}

test "SceneSnapshot captures and restores sparse ECS archetypes with full fidelity" {
    var gs = try GameScene.init(std.testing.allocator, .{});
    defer gs.deinit();

    const root = try gs.spawnNode(Transform.identity, null, .{
        components.GameObjectHeader{ .tag = .untagged },
    });
    try gs.setName(root, "Main.scene");

    const child = try gs.spawnNode(.{ .translation = Vec3.init(3.0, 4.0, -5.0) }, root, .{
        components.GameObjectHeader{ .tag = .player, .components = .{ .mesh_renderer = true, .rigidbody = true }, .euler_deg = .{ 0, 90, 0 } },
    });
    _ = try gs.world.add(child, components.MeshRenderer{ .placement_index = 2 });
    _ = try gs.world.add(child, components.Rigidbody{ .mass = 2.5 });
    try gs.setName(child, "Player");
    gs.updateTransforms(null);

    const snap = SceneSnapshot.capture(&gs, root, child);
    try std.testing.expectEqual(@as(usize, 2), snap.count);
    try std.testing.expectEqual(@as(i32, 1), snap.selected_index);

    var text_buf: [4096]u8 = undefined;
    const text = try snap.formatText(&text_buf);
    const parsed = try SceneSnapshot.parseText(text);
    try std.testing.expectEqual(@as(usize, 2), parsed.count);
    try std.testing.expectEqualStrings("Player", parsed.nodes[1].name());
    try std.testing.expectEqual(@as(u32, 2), parsed.nodes[1].mesh_renderer.placement_index);

    gs.world.getMut(child, scene_mod.LocalTransform).?.value.translation.x = 999.0;
    const res = try snap.restoreInto(&gs, root);
    try std.testing.expect(gs.world.has(res.selected, components.MeshRenderer));
    try std.testing.expect(gs.world.has(res.selected, components.Rigidbody));
    try std.testing.expect(!gs.world.has(res.selected, components.CameraComponent));
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), gs.world.get(res.selected, scene_mod.LocalTransform).?.value.translation.x, 1e-4);
}
