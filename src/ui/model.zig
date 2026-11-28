const std = @import("std");
const core = @import("core");
const Arena = core.memory.Arena;
const Handle = core.memory.Handle;
const TaggedHandlePool = core.memory.TaggedHandlePool;

pub const NodeTag = struct {};
pub const PathTag = struct {};
pub const NodeId = Handle(NodeTag);
pub const PathId = Handle(PathTag);

pub const invalid_slot: u32 = 0xffff_ffff;

/// Board references, reusable components, live game HUD, and the editor itself
/// all share a single Node pool and layout solver.
pub const Space = enum(u8) {
    board_reference,
    board_component,
    runtime_ui,
    editor_chrome,
};

pub const Kind = enum(u8) {
    frame,
    vector_shape,
    image,
    text,
};

pub const NodeFlags = bitpack struct(u32) {
    visible: bool = true,
    clip_children: bool = false,
    interactive: bool = false,
    backdrop_blur: bool = false,
    vector_dirty: bool = false,
    _pad: u27 = 0,
};

/// Anchor + offset constraints unify free-form infinite-board placement and
/// responsive screen-space HUD layout without DOM/CSS overhead.
pub const RectConstraint = extern struct {
    anchor_min: [2]f32 = .{ 0, 0 },
    anchor_max: [2]f32 = .{ 0, 0 },
    offset_min: [2]f32 = .{ 0, 0 },
    offset_max: [2]f32 = .{ 160, 44 },
    pivot: [2]f32 = .{ 0.5, 0.5 },
    rotation: f32 = 0,
    z_order: i32 = 0,
};

/// Apple HIG x shadcn/ui surface tokens consumed directly by the 2D SDF shader.
pub const SurfaceStyle = extern struct {
    fill_rgba: [4]f32 = .{ 0.09, 0.09, 0.11, 0.88 },
    border_rgba: [4]f32 = .{ 1.0, 1.0, 1.0, 0.10 },
    shadow_rgba: [4]f32 = .{ 0.0, 0.0, 0.0, 0.35 },
    radius: [4]f32 = .{ 10, 10, 10, 10 },
    border_width: f32 = 1.0,
    shadow_blur: f32 = 18.0,
    shadow_offset_y: f32 = 6.0,
    vibrancy_amount: f32 = 0.0,
};

pub const CubicSeg = extern struct {
    p0: [2]f32,
    c1: [2]f32,
    c2: [2]f32,
    p3: [2]f32,
};

pub const VectorVertex = extern struct {
    pos: [2]f32,
    color: [4]f32,
};

pub const VectorPath = struct {
    segs_offset: u32 = 0,
    segs_count: u32 = 0,
    fill_rgba: [4]f32 = .{ 1, 1, 1, 1 },
    stroke_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    stroke_width: f32 = 0,
    closed: bool = true,
    mesh_vb_offset: u32 = 0,
    mesh_vb_count: u32 = 0,
    mesh_ib_offset: u32 = 0,
    mesh_index_count: u32 = 0,
};

pub const Node = extern struct {
    parent: NodeId = .none,
    first_child: NodeId = .none,
    next_sibling: NodeId = .none,

    space: Space = .board_reference,
    kind: Kind = .frame,
    _pad: [2]u8 = .{ 0, 0 },
    flags: NodeFlags = .{},

    constraint: RectConstraint = .{},
    style: SurfaceStyle = .{},

    computed_min: [2]f32 = .{ 0, 0 },
    computed_max: [2]f32 = .{ 0, 0 },

    path: PathId = .none,
    texture_slot: u32 = invalid_slot,
    state_machine_index: u32 = invalid_slot,
};

/// GPU-ready 2D SDF quad instance uploaded once per frame via BDA.
pub const UiSdfInstance = extern struct {
    rect_min: [2]f32,
    rect_max: [2]f32,
    clip_min: [2]f32,
    clip_max: [2]f32,
    fill_rgba: [4]f32,
    border_rgba: [4]f32,
    shadow_rgba: [4]f32,
    radius: [4]f32,
    uv_min: [2]f32 = .{ 0, 0 },
    uv_max: [2]f32 = .{ 1, 1 },
    border_width: f32,
    shadow_blur: f32,
    shadow_offset_y: f32,
    vibrancy_amount: f32,
    texture_slot: u32,
    kind: u32,
    pad0: u32 = 0,
    pad1: u32 = 0,
};

pub const Capacity = struct {
    nodes: usize = 4096,
    paths: usize = 1024,
    cubic_segs: usize = 32768,
    vector_vertices: usize = 65536,
    vector_indices: usize = 131072,
};

/// Flat, arena-backed document storing the infinite drop board, runtime UI,
/// editable SVG cubic paths, and cached tessellated vector meshes.
pub const UiDocument = struct {
    nodes: TaggedHandlePool(Node, NodeTag),
    paths: TaggedHandlePool(VectorPath, PathTag),

    roots: []NodeId,
    root_count: usize = 0,

    cubic_segs: []CubicSeg,
    cubic_seg_count: usize = 0,

    vector_vertices: []VectorVertex,
    vector_vertex_count: usize = 0,

    vector_indices: []u32,
    vector_index_count: usize = 0,

    camera_pos: [2]f32 = .{ 0, 0 },
    camera_zoom: f32 = 1.0,

    pub fn init(persistent: *Arena, cap: Capacity) !UiDocument {
        return .{
            .nodes = try TaggedHandlePool(Node, NodeTag).init(persistent, cap.nodes),
            .paths = try TaggedHandlePool(VectorPath, PathTag).init(persistent, cap.paths),
            .roots = try persistent.allocSlice(NodeId, cap.nodes),
            .cubic_segs = try persistent.allocSlice(CubicSeg, cap.cubic_segs),
            .vector_vertices = try persistent.allocSlice(VectorVertex, cap.vector_vertices),
            .vector_indices = try persistent.allocSlice(u32, cap.vector_indices),
        };
    }

    pub fn createNode(self: *UiDocument, initial: Node) !NodeId {
        var node = initial;
        const desired_parent = node.parent;
        if (desired_parent.bits != 0 and !self.nodes.isValid(desired_parent)) return error.InvalidParent;
        node.parent = .none;
        node.first_child = .none;
        node.next_sibling = .none;

        const id = try self.nodes.add(node);
        if (desired_parent.bits != 0) {
            self.attachChild(desired_parent, id);
        } else {
            self.addRoot(id);
        }
        return id;
    }

    pub fn createPath(self: *UiDocument, segs: []const CubicSeg, style: VectorPath) !PathId {
        if (segs.len > self.cubic_segs.len - self.cubic_seg_count) return error.OutOfMemory;
        const offset: u32 = @intCast(self.cubic_seg_count);
        var path = style;
        path.segs_offset = offset;
        path.segs_count = @intCast(segs.len);
        const id = try self.paths.add(path);
        @memcpy(self.cubic_segs[self.cubic_seg_count .. self.cubic_seg_count + segs.len], segs);
        self.cubic_seg_count += segs.len;
        return id;
    }

    pub fn getCubicSegs(self: *const UiDocument, path_id: PathId) []const CubicSeg {
        const idx = path_id.index();
        if (!self.paths.isValid(path_id)) return &.{};
        const p = self.paths.values[idx];
        return self.cubic_segs[p.segs_offset .. p.segs_offset + p.segs_count];
    }

    pub fn getCubicSegsMut(self: *UiDocument, path_id: PathId) []CubicSeg {
        const p = self.paths.get(path_id) orelse return &.{};
        return self.cubic_segs[p.segs_offset .. p.segs_offset + p.segs_count];
    }

    pub fn reparent(self: *UiDocument, child_id: NodeId, new_parent: NodeId) void {
        const child = self.nodes.get(child_id) orelse return;
        if (child.parent.bits == new_parent.bits or !self.validParent(child_id, new_parent)) return;
        self.detachFromParent(child_id);
        if (new_parent.bits != 0) {
            self.attachChild(new_parent, child_id);
        } else {
            self.addRoot(child_id);
        }
    }

    fn validParent(self: *UiDocument, child_id: NodeId, new_parent: NodeId) bool {
        var ancestor = new_parent;
        while (ancestor.bits != 0) {
            if (ancestor.bits == child_id.bits) return false;
            ancestor = (self.nodes.get(ancestor) orelse return false).parent;
        }
        return true;
    }

    /// Seamlessly promotes a board reference/component to live runtime UI via drag & drop
    /// without allocating or copying payload data.
    pub fn promoteToRuntime(
        self: *UiDocument,
        node_id: NodeId,
        runtime_parent: NodeId,
        drop_screen_pos: [2]f32,
    ) void {
        const node = self.nodes.get(node_id) orelse return;
        if (!self.validParent(node_id, runtime_parent)) return;
        const width = @max(node.computed_max[0] - node.computed_min[0], node.constraint.offset_max[0] - node.constraint.offset_min[0]);
        const height = @max(node.computed_max[1] - node.computed_min[1], node.constraint.offset_max[1] - node.constraint.offset_min[1]);

        self.reparent(node_id, runtime_parent);
        self.setSpaceRecursive(node_id, .runtime_ui);
        node.constraint.anchor_min = .{ 0, 0 };
        node.constraint.anchor_max = .{ 0, 0 };
        node.constraint.offset_min = drop_screen_pos;
        node.constraint.offset_max = .{ drop_screen_pos[0] + width, drop_screen_pos[1] + height };
    }

    pub fn screenToCanvas(self: *const UiDocument, screen_pos: [2]f32) [2]f32 {
        const inv_zoom = 1.0 / @max(self.camera_zoom, 0.01);
        return .{
            screen_pos[0] * inv_zoom + self.camera_pos[0],
            screen_pos[1] * inv_zoom + self.camera_pos[1],
        };
    }

    pub fn canvasToScreen(self: *const UiDocument, canvas_pos: [2]f32) [2]f32 {
        return .{
            (canvas_pos[0] - self.camera_pos[0]) * self.camera_zoom,
            (canvas_pos[1] - self.camera_pos[1]) * self.camera_zoom,
        };
    }

    /// Solves anchor-offset constraints top-down for every root tree (zero allocations).
    pub fn solveLayout(self: *UiDocument, viewport: [2]f32) void {
        for (self.roots[0..self.root_count]) |root_id| {
            const root = self.nodes.get(root_id) orelse continue;
            const parent_min = [2]f32{ 0, 0 };
            const parent_max = switch (root.space) {
                .runtime_ui, .editor_chrome => viewport,
                .board_reference, .board_component => [2]f32{ 0, 0 },
            };
            self.solveSubtree(root_id, parent_min, parent_max);
        }
    }

    /// Direct-manipulation hit-test returning the topmost interactive node at `screen_pos`.
    pub fn hitTest(self: *UiDocument, screen_pos: [2]f32) NodeId {
        const canvas_pos = self.screenToCanvas(screen_pos);
        var best: NodeId = .none;
        var best_z: i32 = std.math.minInt(i32);

        for (self.roots[0..self.root_count]) |root_id| {
            self.hitTestSubtree(root_id, screen_pos, canvas_pos, &best, &best_z);
        }
        return best;
    }

    /// Frustum-culls infinite-board nodes and packs visible 2D SDF / image / text quads
    /// into a scratch buffer for a single instanced GPU draw call.
    pub fn collectVisibleInstances(
        self: *UiDocument,
        scratch: *Arena,
        viewport: [2]f32,
    ) ![]UiSdfInstance {
        const view_min = self.screenToCanvas(.{ 0, 0 });
        const view_max = self.screenToCanvas(viewport);

        const max_out = self.nodes.capacity;
        const out = try scratch.allocSlice(UiSdfInstance, max_out);
        var count: usize = 0;

        for (self.roots[0..self.root_count]) |root_id| {
            self.collectSubtree(root_id, viewport, view_min, view_max, .{ 0, 0 }, viewport, out, &count);
        }
        return out[0..count];
    }

    fn solveSubtree(self: *UiDocument, id: NodeId, parent_min: [2]f32, parent_max: [2]f32) void {
        const node = self.nodes.get(id) orelse return;
        const pw = parent_max[0] - parent_min[0];
        const ph = parent_max[1] - parent_min[1];
        const c = node.constraint;

        node.computed_min = .{
            parent_min[0] + pw * c.anchor_min[0] + c.offset_min[0],
            parent_min[1] + ph * c.anchor_min[1] + c.offset_min[1],
        };
        node.computed_max = .{
            parent_min[0] + pw * c.anchor_max[0] + c.offset_max[0],
            parent_min[1] + ph * c.anchor_max[1] + c.offset_max[1],
        };

        var child = node.first_child;
        while (child.bits != 0) {
            const next = if (self.nodes.get(child)) |cn| cn.next_sibling else NodeId.none;
            self.solveSubtree(child, node.computed_min, node.computed_max);
            child = next;
        }
    }

    fn hitTestSubtree(
        self: *UiDocument,
        id: NodeId,
        screen_pos: [2]f32,
        canvas_pos: [2]f32,
        best: *NodeId,
        best_z: *i32,
    ) void {
        const node = self.nodes.get(id) orelse return;
        if (!node.flags.visible) return;

        const pt = switch (node.space) {
            .runtime_ui, .editor_chrome => screen_pos,
            .board_reference, .board_component => canvas_pos,
        };
        const inside = pt[0] >= node.computed_min[0] and pt[0] <= node.computed_max[0] and
            pt[1] >= node.computed_min[1] and pt[1] <= node.computed_max[1];

        if (node.flags.interactive and inside and node.constraint.z_order >= best_z.*) {
            best.* = id;
            best_z.* = node.constraint.z_order;
        }

        if (node.flags.clip_children and !inside) return;

        var child = node.first_child;
        while (child.bits != 0) {
            const next = if (self.nodes.get(child)) |cn| cn.next_sibling else NodeId.none;
            self.hitTestSubtree(child, screen_pos, canvas_pos, best, best_z);
            child = next;
        }
    }

    fn collectSubtree(
        self: *UiDocument,
        id: NodeId,
        viewport: [2]f32,
        view_min: [2]f32,
        view_max: [2]f32,
        clip_min: [2]f32,
        clip_max: [2]f32,
        out: []UiSdfInstance,
        count: *usize,
    ) void {
        const node = self.nodes.get(id) orelse return;
        if (!node.flags.visible) return;

        const is_board = (node.space == .board_reference or node.space == .board_component);
        if (is_board) {
            const pad = node.style.shadow_blur + node.style.border_width;
            if (node.computed_max[0] + pad < view_min[0] or node.computed_min[0] - pad > view_max[0] or
                node.computed_max[1] + pad < view_min[1] or node.computed_min[1] - pad > view_max[1])
            {
                return;
            }
        }

        const rmin = if (is_board) self.canvasToScreen(node.computed_min) else node.computed_min;
        const rmax = if (is_board) self.canvasToScreen(node.computed_max) else node.computed_max;
        const zoom = if (is_board) self.camera_zoom else 1.0;

        if (node.kind != .vector_shape and count.* < out.len) {
            out[count.*] = .{
                .rect_min = rmin,
                .rect_max = rmax,
                .clip_min = clip_min,
                .clip_max = clip_max,
                .fill_rgba = node.style.fill_rgba,
                .border_rgba = node.style.border_rgba,
                .shadow_rgba = node.style.shadow_rgba,
                .radius = .{
                    node.style.radius[0] * zoom,
                    node.style.radius[1] * zoom,
                    node.style.radius[2] * zoom,
                    node.style.radius[3] * zoom,
                },
                .border_width = node.style.border_width * zoom,
                .shadow_blur = node.style.shadow_blur * zoom,
                .shadow_offset_y = node.style.shadow_offset_y * zoom,
                .vibrancy_amount = if (node.flags.backdrop_blur) node.style.vibrancy_amount else 0.0,
                .texture_slot = node.texture_slot,
                .kind = @backingInt(node.kind),
            };
            count.* += 1;
        }

        const next_clip_min = if (node.flags.clip_children)
            [2]f32{ @max(clip_min[0], rmin[0]), @max(clip_min[1], rmin[1]) }
        else
            clip_min;
        const next_clip_max = if (node.flags.clip_children)
            [2]f32{ @min(clip_max[0], rmax[0]), @min(clip_max[1], rmax[1]) }
        else
            clip_max;

        var child = node.first_child;
        while (child.bits != 0) {
            const next = if (self.nodes.get(child)) |cn| cn.next_sibling else NodeId.none;
            self.collectSubtree(child, viewport, view_min, view_max, next_clip_min, next_clip_max, out, count);
            child = next;
        }
    }

    fn setSpaceRecursive(self: *UiDocument, id: NodeId, space: Space) void {
        const node = self.nodes.get(id) orelse return;
        node.space = space;
        var child = node.first_child;
        while (child.bits != 0) {
            const next = if (self.nodes.get(child)) |cn| cn.next_sibling else NodeId.none;
            self.setSpaceRecursive(child, space);
            child = next;
        }
    }

    fn addRoot(self: *UiDocument, id: NodeId) void {
        if (self.root_count < self.roots.len) {
            self.roots[self.root_count] = id;
            self.root_count += 1;
        }
    }

    fn removeRoot(self: *UiDocument, id: NodeId) void {
        for (self.roots[0..self.root_count], 0..) |root_id, i| {
            if (root_id.bits == id.bits) {
                self.roots[i] = self.roots[self.root_count - 1];
                self.root_count -= 1;
                return;
            }
        }
    }

    fn attachChild(self: *UiDocument, parent_id: NodeId, child_id: NodeId) void {
        const parent = self.nodes.get(parent_id) orelse return;
        const child = self.nodes.get(child_id) orelse return;
        child.parent = parent_id;
        child.next_sibling = .none;
        if (parent.first_child.bits == 0) {
            parent.first_child = child_id;
            return;
        }
        var cur = parent.first_child;
        while (self.nodes.get(cur)) |cn| {
            if (cn.next_sibling.bits == 0) {
                cn.next_sibling = child_id;
                return;
            }
            cur = cn.next_sibling;
        }
    }

    fn detachFromParent(self: *UiDocument, child_id: NodeId) void {
        const child = self.nodes.get(child_id) orelse return;
        if (child.parent.bits == 0) {
            self.removeRoot(child_id);
            child.next_sibling = .none;
            return;
        }
        const parent = self.nodes.get(child.parent) orelse return;
        if (parent.first_child.bits == child_id.bits) {
            parent.first_child = child.next_sibling;
        } else {
            var cur = parent.first_child;
            while (self.nodes.get(cur)) |cn| {
                if (cn.next_sibling.bits == child_id.bits) {
                    cn.next_sibling = child.next_sibling;
                    break;
                }
                cur = cn.next_sibling;
            }
        }
        child.parent = .none;
        child.next_sibling = .none;
    }
};
