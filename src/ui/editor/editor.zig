const std = @import("std");
const core = @import("core");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const renderer = @import("renderer");
const engine = @import("engine");

const Arena = core.memory.Arena;
const model = @import("../model.zig");
const font_mod = @import("../font.zig");
const icons = @import("../icons.zig");
const render_pass = @import("../render_pass.zig");
const dock = @import("../dock.zig");
const widgets = @import("../widgets.zig");
const filesystem = @import("filesystem.zig");
const log_console = @import("log_console.zig");

const Rect = dock.Rect;
const Colors = widgets.Colors;
const components = engine.components;
const runtime_mod = engine.runtime;

pub const max_instances: usize = 6144;
pub const max_vector_vertices: usize = 32768;
pub const max_vector_indices: usize = 65536;

/// Live per-frame engine metrics & input fed directly from `main.zig` (zero mocks).
pub const LiveSnapshot = struct {
    scene_name: []const u8 = "spheres",
    fps: f64 = 0,
    cpu_ms: f64 = 0,
    gpu_ms: f64 = 0,
    vram_mb: f64 = 0,
    rg_hits: u64 = 0,
    rg_misses: u64 = 0,
    rg_aliasing: bool = true,
    rg_async: rg.AsyncCompute = .auto,
    script_ticks: u64 = 0,
    script_reloads: u32 = 0,
    script_dll_loaded: bool = false,
    dropped_files: u32 = 0,
    frame_index: u64 = 0,
    mouse_x: f32 = -1,
    mouse_y: f32 = -1,
    mouse_down: bool = false,
    mouse_pressed: bool = false,
    mouse_released: bool = false,
    wheel_y: f32 = 0,
};

pub const TransformTool = enum(u8) {
    hand,
    move,
    rotate,
    scale,
};

fn headerIcon(hdr: *const components.GameObjectHeader) icons.Icon {
    if (hdr.components.camera) return .camera;
    if (hdr.components.light) return .sun;
    if (hdr.components.volume) return .globe;
    if (hdr.components.rigidbody) return .box;
    if (hdr.components.script and !hdr.components.mesh_renderer) return .code;
    if (hdr.components.ui_canvas) return .layout;
    if (hdr.components.mesh_renderer) return .layers;
    return .box;
}

fn headerTint(hdr: *const components.GameObjectHeader) [4]f32 {
    if (!hdr.active) return Colors.text_lo;
    if (hdr.components.camera) return Colors.purple;
    if (hdr.components.light) return Colors.amber;
    if (hdr.components.volume) return Colors.cyan;
    if (hdr.components.rigidbody) return Colors.red;
    if (hdr.components.script and !hdr.components.mesh_renderer) return Colors.emerald;
    if (hdr.components.ui_canvas) return Colors.text_hi;
    if (hdr.components.mesh_renderer) return Colors.accent;
    return Colors.text_mid;
}

/// Unity-like Component-Based Game Engine Editor bound directly to `engine.runtime.EngineRuntime`:
/// - Real ECS GameObject + Component world (`Transform`, `Camera`, `Light`, `PostProcessVolume`,
///   `MeshRenderer`, `Rigidbody`, `Collider`, `ScriptComponent`, `UiCanvas`)
/// - Real Edit <-> Play Mode lifecycle with automatic Scene Snapshot/Restore & Jolt Physics
/// - Real Undo/Redo command stack & `.kestrel` Scene Disk Save
/// - Real `FileSystemBrowser` (`platform.file.forEachEntry`) & GUID `AssetRegistry`
/// - IBM Plex Sans JP + 32 dynamic zero-alloc NanoSVG Lucide icons (`IconCache`)
pub const KestrelEditor = struct {
    blur_pipeline: rhi.Pipeline,
    sdf_pipeline: rhi.Pipeline,
    vector_pipeline: rhi.Pipeline,
    font: font_mod.FontAtlas,
    icon_cache: icons.IconCache,

    host_instances: []model.UiSdfInstance,
    instance_buffer: rhi.Buffer,
    instance_buffer_bytes: u64,
    instance_count: u32 = 0,

    host_vector_verts: []model.VectorVertex,
    host_vector_indices: []u32,
    vector_vb: rhi.Buffer,
    vector_vb_bytes: u64,
    vector_ib: rhi.Buffer,
    vector_ib_bytes: u64,
    vector_vertex_count: u32 = 0,
    vector_index_count: u32 = 0,

    doc: model.UiDocument,
    runtime: runtime_mod.EngineRuntime,
    fs: filesystem.FileSystemBrowser,
    console: log_console.EditorLog = .{},
    layout: dock.DockLayout = .{},
    ui_state: widgets.UiState = .{},

    step_requested: bool = false,
    reload_dll_requested: bool = false,
    active_tool: TransformTool = .move,
    local_space: bool = false,
    grid_snap: bool = true,
    viewport_tab: u8 = 0, // 0=Scene, 1=Game, 2=2D UI Board
    right_tab: u8 = 0, // 0=Inspector, 1=Lighting & RG
    bottom_tab: u8 = 0, // 0=Project, 1=Console, 2=Timeline, 3=Engine / RG

    sec_transform: bool = true,
    sec_light: bool = true,
    sec_volume: bool = true,
    sec_camera: bool = true,
    sec_renderer: bool = true,
    sec_rigidbody: bool = true,
    sec_collider: bool = true,
    sec_script: bool = true,
    sec_rg: bool = true,

    timeline_playhead: f32 = 0.28,
    logged_init: bool = false,
    last_dropped_count: u32 = 0,

    pub fn init(
        persistent: *Arena,
        scratch: *Arena,
        pipelines: renderer.ShaderPipelines.Handles,
        scene_label: []const u8,
    ) !KestrelEditor {
        const font = try font_mod.FontAtlas.init(scratch);
        errdefer font.retire();

        const icon_cache = try icons.IconCache.init(persistent, scratch);

        const host_instances = try persistent.allocSlice(model.UiSdfInstance, max_instances);
        const inst_buf_bytes: u64 = @intCast(max_instances * @sizeOf(model.UiSdfInstance));
        const inst_buf = try rhi.createBuffer(.{
            .size = inst_buf_bytes,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI SDF instances",
        });
        errdefer rhi.destroyBuffer(inst_buf) catch {};

        const host_vector_verts = try persistent.allocSlice(model.VectorVertex, max_vector_vertices);
        const host_vector_indices = try persistent.allocSlice(u32, max_vector_indices);
        const vb_size: u64 = @intCast(max_vector_vertices * @sizeOf(model.VectorVertex));
        const ib_size: u64 = @intCast(max_vector_indices * @sizeOf(u32));

        const vector_vb = try rhi.createBuffer(.{
            .size = vb_size,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI dynamic vector vertices",
        });
        errdefer rhi.destroyBuffer(vector_vb) catch {};

        const vector_ib = try rhi.createBuffer(.{
            .size = ib_size,
            .usage = .{ .index = true, .storage = true, .transfer_dst = true },
            .name = "UI dynamic vector indices",
        });
        errdefer rhi.destroyBuffer(vector_ib) catch {};

        const doc = try model.UiDocument.init(persistent, .{
            .nodes = 128,
            .paths = 64,
            .cubic_segs = 1024,
            .vector_vertices = 8192,
            .vector_indices = 16384,
        });

        var rt = try runtime_mod.EngineRuntime.init(std.heap.page_allocator, scene_label);
        errdefer rt.deinit();

        var fs = filesystem.FileSystemBrowser.init("src");
        if (fs.entry_count == 0) fs.navigate(".");

        var console: log_console.EditorLog = .{};
        console.pushFmt(.ok, "EngineRuntime ready: scene='{s}', ECS={d} objs ({d} archetypes), Assets={d} GUIDs", .{
            scene_label,
            rt.entityCount(),
            rt.archetypeCount(),
            rt.assets.count,
        });
        console.push(.info, "Unity-like lifecycle: Edit <-> Play snapshot/restore + Jolt Physics + C-ABI v2");

        return .{
            .blur_pipeline = pipelines.get("ui_blur"),
            .sdf_pipeline = pipelines.get("ui_sdf"),
            .vector_pipeline = pipelines.get("ui_vector"),
            .font = font,
            .icon_cache = icon_cache,
            .host_instances = host_instances,
            .instance_buffer = inst_buf,
            .instance_buffer_bytes = inst_buf_bytes,
            .host_vector_verts = host_vector_verts,
            .host_vector_indices = host_vector_indices,
            .vector_vb = vector_vb,
            .vector_vb_bytes = vb_size,
            .vector_ib = vector_ib,
            .vector_ib_bytes = ib_size,
            .doc = doc,
            .runtime = rt,
            .fs = fs,
            .console = console,
        };
    }

    pub fn retire(self: *KestrelEditor) void {
        self.runtime.deinit();
        self.font.retire();
        rhi.destroyBuffer(self.instance_buffer) catch {};
        rhi.destroyBuffer(self.vector_vb) catch {};
        rhi.destroyBuffer(self.vector_ib) catch {};
    }

    pub fn hook(self: *const KestrelEditor) renderer.OverlayHook {
        return .{ .ctx = self, .add = addCallback };
    }

    pub fn update(
        self: *KestrelEditor,
        extent: rhi.Extent2D,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        if (!self.logged_init and snap.frame_index >= 1) {
            self.logged_init = true;
            if (snap.script_dll_loaded) {
                self.console.push(.ok, "ScriptHost loaded kestrel_game.dll (C-ABI v2 GameObject control)");
            }
        }
        if (snap.dropped_files > self.last_dropped_count) {
            self.last_dropped_count = snap.dropped_files;
            self.console.pushFmt(.ok, "Imported dropped asset onto 2D UI Board (drops={d})", .{snap.dropped_files});
        }

        const w: f32 = @floatFromInt(extent.width);
        const h: f32 = @floatFromInt(extent.height);
        const input: widgets.UiInput = .{
            .mouse_x = snap.mouse_x,
            .mouse_y = snap.mouse_y,
            .mouse_down = snap.mouse_down,
            .mouse_pressed = snap.mouse_pressed,
            .mouse_released = snap.mouse_released,
            .wheel_y = snap.wheel_y,
        };
        self.ui_state.beginFrame(input);

        var inst_count: usize = 0;
        var vec_v_count: usize = 0;
        var vec_i_count: usize = 0;

        var ui = widgets.UiContext.init(
            self.host_instances,
            &inst_count,
            self.host_vector_verts,
            &vec_v_count,
            self.host_vector_indices,
            &vec_i_count,
            &self.font,
            &self.icon_cache,
            &self.ui_state,
            input,
            .{ w, h },
        );

        const reg = self.layout.solve(w, h);

        self.drawTopBar(&ui, reg.top_bar, snap);
        self.drawHierarchy(&ui, reg.hierarchy);
        self.drawViewportChrome(&ui, reg.viewport_bar, reg.viewport, view, snap);
        self.drawBottomDock(&ui, reg.bottom_panel, view, graph, snap);
        self.drawRightDock(&ui, reg.right_panel, view, graph, snap);

        ui.splitterV(widgets.hashId("split_left", 1), reg.left_v_splitter, &self.layout.left_w, 200.0, w * 0.32, false);
        ui.splitterV(widgets.hashId("split_right", 2), reg.right_v_splitter, &self.layout.right_w, 250.0, w * 0.34, true);
        ui.splitterH(widgets.hashId("split_bottom", 3), reg.bottom_h_splitter, &self.layout.bottom_h, 130.0, h * 0.45, true);

        // Push authoritative ECS Light / Volume / Camera components to the Vulkan renderer View
        self.runtime.syncToRendererView(view);

        self.ui_state.endFrame(input);
        self.instance_count = @intCast(inst_count);
        self.vector_vertex_count = @intCast(vec_v_count);
        self.vector_index_count = @intCast(vec_i_count);
    }

    // =========================================================================
    // 1. Top Toolbar
    // =========================================================================
    fn drawTopBar(self: *KestrelEditor, ui: *widgets.UiContext, r: Rect, snap: LiveSnapshot) void {
        ui.panel(r, Colors.bg_0);
        ui.dividerH(r.x, r.bottom() - 1.0, r.w);

        ui.text(r.x + 14.0, r.y + 11.0, "KESTREL", 12.0, Colors.text_hi);
        ui.dividerV(r.x + 76.0, r.y + 9.0, r.h - 18.0);

        // Real File/Edit Actions: Save .kestrel, Undo, Redo
        var mx = r.x + 86.0;
        if (ui.button(widgets.hashId("btn_save", 0), .{ .x = mx, .y = r.y + 6.0, .w = 48.0, .h = 26.0 }, "Save", null, .secondary)) {
            if (self.runtime.saveScene()) |bytes| {
                self.console.pushFmt(.ok, "Saved scene '{s}' ({d} bytes)", .{ self.runtime.scenePath(), bytes });
            } else |err| {
                self.console.pushFmt(.err, "Save failed: {s}", .{@errorName(err)});
            }
        }
        mx += 52.0;
        if (ui.button(widgets.hashId("btn_load", 0), .{ .x = mx, .y = r.y + 6.0, .w = 48.0, .h = 26.0 }, "Load", null, .secondary)) {
            if (self.runtime.loadScene()) |cnt| {
                self.console.pushFmt(.ok, "Loaded '{s}' ({d} GameObjects)", .{ self.runtime.scenePath(), cnt });
            } else |err| {
                self.console.pushFmt(.err, "Load failed: {s}", .{@errorName(err)});
            }
        }
        mx += 52.0;
        if (ui.button(widgets.hashId("btn_undo", 0), .{ .x = mx, .y = r.y + 6.0, .w = 48.0, .h = 26.0 }, "Undo", null, if (self.runtime.undo.canUndo()) .secondary else .ghost)) {
            if (self.runtime.undoLast()) self.console.push(.info, "Undo applied");
        }
        mx += 52.0;
        if (ui.button(widgets.hashId("btn_redo", 0), .{ .x = mx, .y = r.y + 6.0, .w = 48.0, .h = 26.0 }, "Redo", null, if (self.runtime.undo.canRedo()) .secondary else .ghost)) {
            if (self.runtime.redoLast()) self.console.push(.info, "Redo applied");
        }
        mx += 56.0;

        // Transform Tool Group
        ui.dividerV(mx, r.y + 9.0, r.h - 18.0);
        var tx = mx + 10.0;
        const tools = [_]struct { t: TransformTool, ic: icons.Icon }{
            .{ .t = .hand, .ic = .pointer },
            .{ .t = .move, .ic = .move },
            .{ .t = .rotate, .ic = .rotate },
            .{ .t = .scale, .ic = .scale },
        };
        for (tools, 0..) |item, i| {
            if (ui.iconButton(widgets.hashId("tool", i), .{ .x = tx, .y = r.y + 6.0, .w = 26.0, .h = 26.0 }, item.ic, self.active_tool == item.t)) {
                self.active_tool = item.t;
            }
            tx += 28.0;
        }
        tx += 6.0;
        if (ui.button(widgets.hashId("space_mode", 0), .{ .x = tx, .y = r.y + 6.0, .w = 54.0, .h = 26.0 }, if (self.local_space) "Local" else "Global", null, .secondary)) {
            self.local_space = !self.local_space;
        }
        tx += 58.0;
        if (ui.button(widgets.hashId("grid_snap", 0), .{ .x = tx, .y = r.y + 6.0, .w = 58.0, .h = 26.0 }, "Snap", .grid, if (self.grid_snap) .active else .secondary)) {
            self.grid_snap = !self.grid_snap;
        }

        // Center: Classic Unity Play/Stop | Pause | Step | Reload DLL Transport
        const transport_w: f32 = 224.0;
        const cx = r.x + (r.w - transport_w) * 0.5;
        ui.roundedRect(.{ .x = cx - 4.0, .y = r.y + 4.0, .w = transport_w + 8.0, .h = 30.0 }, 7.0, Colors.bg_1, Colors.border, 1.0);
        const in_play = self.runtime.mode != .edit;
        if (ui.button(widgets.hashId("play_btn", 0), .{ .x = cx, .y = r.y + 6.0, .w = 72.0, .h = 26.0 }, if (in_play) "Stop" else "Play", .play, if (in_play) .active else .primary)) {
            if (in_play) {
                self.runtime.exitPlayMode() catch {};
                self.console.push(.info, "Exited Play Mode (Edit-mode scene snapshot restored)");
            } else {
                self.runtime.enterPlayMode() catch {};
                self.console.pushFmt(.ok, "Entered Play Mode (Jolt Physics bodies={d})", .{self.runtime.physics_body_count});
            }
        }
        if (ui.iconButton(widgets.hashId("pause_btn", 0), .{ .x = cx + 76.0, .y = r.y + 6.0, .w = 28.0, .h = 26.0 }, .pause, self.runtime.mode == .paused)) {
            self.runtime.togglePause();
        }
        if (ui.iconButton(widgets.hashId("step_btn", 0), .{ .x = cx + 108.0, .y = r.y + 6.0, .w = 28.0, .h = 26.0 }, .chevron_right, false)) {
            self.step_requested = true;
        }
        if (ui.button(widgets.hashId("reload_dll", 0), .{ .x = cx + 140.0, .y = r.y + 6.0, .w = 84.0, .h = 26.0 }, "Reload DLL", .refresh, .secondary)) {
            self.reload_dll_requested = true;
            self.console.push(.info, "Requested kestrel_game.dll hot-reload");
        }

        // Mode Badge + Live GPU/CPU/VRAM Telemetry
        const mode_bg = switch (self.runtime.mode) {
            .edit => Colors.bg_2,
            .play => Colors.emerald_bg,
            .paused => Colors.amber_bg,
        };
        const mode_fg = switch (self.runtime.mode) {
            .edit => Colors.text_mid,
            .play => Colors.emerald,
            .paused => Colors.amber,
        };
        var tel_buf: [96]u8 = undefined;
        const tel = std.fmt.bufPrint(&tel_buf, "{d:.0} fps   {d:.2} ms CPU   {d:.2} ms GPU   {d:.0} MB VRAM", .{
            snap.fps,
            snap.cpu_ms,
            snap.gpu_ms,
            snap.vram_mb,
        }) catch "";
        const tel_w = ui.measureText(tel, 11.5);
        ui.badge(.{ .x = r.right() - tel_w - 76.0, .y = r.y + 10.0, .w = 48.0, .h = 18.0 }, self.runtime.mode.label(), mode_bg, mode_fg);
        ui.textRight(r.right() - 16.0, r.y + 11.0, tel, 11.5, Colors.text_mid);
    }

    // =========================================================================
    // 2. Left Dock: Unity Hierarchy (authoritative `EngineRuntime.scene`)
    // =========================================================================
    fn drawHierarchy(self: *KestrelEditor, ui: *widgets.UiContext, r: Rect) void {
        ui.panel(r, Colors.bg_1);
        const prev_clip = ui.pushClip(r);
        defer ui.popClip(prev_clip);

        const hdr = r.splitTop(32.0);
        var dummy_tab: u8 = 0;
        _ = ui.tabBar(200, hdr.top, &.{"Hierarchy"}, &dummy_tab);

        var cnt_buf: [24]u8 = undefined;
        const cnt_txt = std.fmt.bufPrint(&cnt_buf, "{d} obj", .{self.runtime.entityCount()}) catch "";
        ui.textRight(hdr.top.right() - 10.0, hdr.top.y + 9.0, cnt_txt, 10.5, Colors.text_lo);

        const body = hdr.rest.inset(8.0, 8.0);
        const bar_split = body.splitTop(26.0);
        if (ui.button(widgets.hashId("hier_add", 0), .{ .x = bar_split.top.x, .y = bar_split.top.y, .w = 74.0, .h = 24.0 }, "Create", .plus, .secondary)) {
            const parent = if (!self.runtime.selected.isNone()) self.runtime.selected else self.runtime.root;
            if (self.runtime.createGameObject(parent, "GameObject", .{ .mesh_renderer = true })) |_| {
                self.console.push(.ok, "Created new ECS GameObject");
            } else |_| {}
        }
        if (ui.iconButton(widgets.hashId("hier_dup", 0), .{ .x = bar_split.top.x + 78.0, .y = bar_split.top.y, .w = 24.0, .h = 24.0 }, .copy, false)) {
            if (self.runtime.duplicateSelected()) |dup| {
                if (dup != null) self.console.push(.info, "Duplicated selected GameObject");
            } else |_| {}
        }
        if (ui.button(widgets.hashId("hier_del", 0), .{ .x = bar_split.top.x + 106.0, .y = bar_split.top.y, .w = 24.0, .h = 24.0 }, "", .trash, .danger)) {
            if (self.runtime.deleteSelected()) |deleted| {
                if (deleted) self.console.push(.warn, "Deleted selected GameObject");
            } else |_| {}
        }
        if (ui.button(widgets.hashId("hier_prefab", 0), .{ .x = bar_split.top.x + 136.0, .y = bar_split.top.y, .w = 80.0, .h = 24.0 }, "+ Prefab", null, .secondary)) {
            if (self.runtime.instantiatePrefab(.physics_box, .{ 0.0, 5.0, 0.0 })) |_| {
                self.console.push(.ok, "Instantiated PhysicsBox prefab (Rigidbody + Collider)");
            } else |_| {}
        }

        const search_split = bar_split.rest.splitTop(32.0);
        ui.searchField(.{ .x = search_split.top.x, .y = search_split.top.y + 4.0, .w = search_split.top.w, .h = 24.0 }, "Filter GameObjects...");

        var rows: [64]runtime_mod.VisibleRow = undefined;
        const n_rows = self.runtime.collectVisibleRows(&rows);
        var ry = search_split.rest.y + 4.0;
        const row_h: f32 = 24.0;

        for (rows[0..n_rows], 0..) |row, idx| {
            if (ry + row_h > r.bottom() - 6.0) break;
            const meta = self.runtime.scene.world.getMut(row.entity, components.GameObjectHeader) orelse continue;
            const name = self.runtime.scene.nameOf(row.entity) orelse "GameObject";
            const selected = row.entity.eql(self.runtime.selected);

            var tag_buf: [16]u8 = undefined;
            const right_tag: ?[]const u8 = if (row.depth == 0)
                "Scene"
            else
                std.fmt.bufPrint(&tag_buf, "{d}c", .{meta.componentCount()}) catch null;

            const act = ui.treeRow(
                widgets.hashId("ecs_row", idx),
                .{ .x = search_split.rest.x, .y = ry, .w = search_split.rest.w, .h = row_h },
                row.depth,
                row.has_children,
                &meta.expanded,
                selected,
                headerIcon(meta),
                headerTint(meta),
                name,
                right_tag,
            );
            if (act == .clicked) {
                self.runtime.selected = row.entity;
            }
            ry += row_h + 1.0;
        }
    }

    // =========================================================================
    // 3. Center Viewport Bar & Live 3D Cutout / 2D UI Board
    // =========================================================================
    fn drawViewportChrome(
        self: *KestrelEditor,
        ui: *widgets.UiContext,
        bar: Rect,
        vp: Rect,
        view: *renderer.render_scene.View,
        snap: LiveSnapshot,
    ) void {
        _ = ui.tabBar(300, bar, &.{ "Scene", "Game", "2D UI Board" }, &self.viewport_tab);

        var fmt_buf: [48]u8 = undefined;
        const fov_txt = std.fmt.bufPrint(&fmt_buf, "FOV {d:.0}", .{std.math.radiansToDegrees(view.camera.fov)}) catch "FOV 45";
        const fov_r: Rect = .{ .x = bar.right() - 78.0, .y = bar.y + 4.0, .w = 68.0, .h = 26.0 };
        _ = ui.button(widgets.hashId("vp_fov", 0), fov_r, fov_txt, .camera, .ghost);

        const dbg_r: Rect = .{ .x = fov_r.x - 94.0, .y = bar.y + 4.0, .w = 88.0, .h = 26.0 };
        if (ui.button(widgets.hashId("vp_dbg", 0), dbg_r, @tagName(view.debug_view), .eye, .secondary)) {
            const all_views = std.enums.values(renderer.render_scene.DebugView);
            const next_val = (@intFromEnum(view.debug_view) + 1) % all_views.len;
            view.debug_view = @enumFromInt(next_val);
        }

        if (self.viewport_tab == 2) {
            ui.panel(vp, Colors.bg_0);
            const card: Rect = .{ .x = vp.x + 28.0, .y = vp.y + 24.0, .w = 360.0, .h = 132.0 };
            ui.roundedRect(card, 8.0, Colors.bg_1, Colors.border_hi, 1.0);
            ui.icon(.layout, card.x + 14.0, card.y + 14.0, 16.0, Colors.accent);
            ui.text(card.x + 38.0, card.y + 14.0, "Infinite 2D Drop-Board & UI Canvas", 12.5, Colors.text_hi);
            var dbuf: [64]u8 = undefined;
            const dtxt = std.fmt.bufPrint(&dbuf, "Board Roots: {d}   Dropped Assets: {d}", .{ self.doc.root_count, snap.dropped_files }) catch "";
            ui.text(card.x + 14.0, card.y + 46.0, dtxt, 11.5, Colors.text_mid);
            ui.text(card.x + 14.0, card.y + 72.0, "Drop .svg / .png / .dds files directly onto window", 11.0, Colors.text_lo);
            ui.text(card.x + 14.0, card.y + 94.0, "NanoSVG + earcut vector editing & runtime promotion", 11.0, Colors.text_lo);
            return;
        }

        // Top-right 3D Scene Orientation Gizmo
        const gx = vp.right() - 48.0;
        const gy = vp.y + 46.0;
        ui.roundedRect(.{ .x = gx - 26.0, .y = gy - 26.0, .w = 52.0, .h = 52.0 }, 26.0, .{ 0.04, 0.04, 0.05, 0.55 }, Colors.border, 1.0);
        ui.roundedRect(.{ .x = gx, .y = gy - 1.0, .w = 18.0, .h = 2.0 }, 1.0, Colors.red, Colors.clear, 0);
        ui.roundedRect(.{ .x = gx - 1.0, .y = gy - 18.0, .w = 2.0, .h = 18.0 }, 1.0, Colors.emerald, Colors.clear, 0);
        ui.roundedRect(.{ .x = gx - 12.0, .y = gy + 4.0, .w = 12.0, .h = 2.0 }, 1.0, Colors.accent, Colors.clear, 0);
        ui.dot(gx + 18.0, gy, 5.5, Colors.red);
        ui.dot(gx, gy - 18.0, 5.5, Colors.emerald);
        ui.dot(gx - 12.0, gy + 5.0, 5.5, Colors.accent);
        ui.text(gx + 15.0, gy - 5.5, "X", 9.0, Colors.text_hi);
        ui.text(gx - 3.0, gy - 23.5, "Y", 9.0, Colors.text_hi);
        ui.text(gx - 15.0, gy - 0.5, "Z", 9.0, Colors.text_hi);

        // Bottom-left compact live Selection & Engine Mode pill
        const sel_name = if (!self.runtime.selected.isNone())
            (self.runtime.scene.nameOf(self.runtime.selected) orelse "GameObject")
        else
            "None";
        var pill_buf: [112]u8 = undefined;
        const pill_txt = if (self.runtime.scene.world.get(self.runtime.selected, engine.scene.LocalTransform)) |lt|
            std.fmt.bufPrint(&pill_buf, "{s}   ({d:.1}, {d:.1}, {d:.1})   Jolt: {d} bodies   Frame {d}", .{
                sel_name,
                lt.value.translation.x,
                lt.value.translation.y,
                lt.value.translation.z,
                self.runtime.physics_body_count,
                snap.frame_index,
            }) catch sel_name
        else
            sel_name;

        const pw = ui.measureText(pill_txt, 11.0) + 28.0;
        const pill: Rect = .{ .x = vp.x + 12.0, .y = vp.bottom() - 34.0, .w = pw, .h = 24.0 };
        ui.roundedRect(pill, 6.0, .{ 0.045, 0.047, 0.058, 0.86 }, Colors.border, 1.0);
        ui.dot(pill.x + 10.0, pill.y + 12.0, 3.5, if (self.runtime.mode == .play) Colors.emerald else Colors.accent);
        ui.text(pill.x + 19.0, pill.y + 5.5, pill_txt, 11.0, Colors.text_hi);
    }

    // =========================================================================
    // 4. Bottom Dock: Unity Project / Console / Timeline / Engine & RG
    // =========================================================================
    fn drawBottomDock(
        self: *KestrelEditor,
        ui: *widgets.UiContext,
        r: Rect,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        ui.panel(r, Colors.bg_1);
        const prev_clip = ui.pushClip(r);
        defer ui.popClip(prev_clip);

        const hdr = r.splitTop(32.0);
        _ = ui.tabBar(400, hdr.top, &.{ "Project", "Console", "Timeline", "Engine & RG" }, &self.bottom_tab);

        const content = hdr.rest.inset(10.0, 8.0);
        switch (self.bottom_tab) {
            0 => self.drawProjectBrowser(ui, content),
            1 => self.drawConsole(ui, content),
            2 => self.drawTimeline(ui, content, snap),
            else => self.drawEngineTable(ui, content, view, graph, snap),
        }
    }

    fn drawProjectBrowser(self: *KestrelEditor, ui: *widgets.UiContext, r: Rect) void {
        const top_split = r.splitTop(28.0);
        if (ui.iconButton(widgets.hashId("fs_up", 0), .{ .x = top_split.top.x, .y = top_split.top.y, .w = 24.0, .h = 24.0 }, .chevron_up, false)) {
            self.fs.navigateUp();
        }
        if (ui.iconButton(widgets.hashId("fs_ref", 0), .{ .x = top_split.top.x + 28.0, .y = top_split.top.y, .w = 24.0, .h = 24.0 }, .refresh, false)) {
            self.fs.refresh();
            self.runtime.refreshAssets();
        }

        var path_buf: [144]u8 = undefined;
        const ptxt = std.fmt.bufPrint(&path_buf, "Project / {s}   ({d} indexed GUIDs)", .{ self.fs.cwd(), self.runtime.assets.count }) catch self.fs.cwd();
        ui.text(top_split.top.x + 62.0, top_split.top.y + 5.0, ptxt, 11.5, Colors.text_hi);

        const search_w: f32 = @min(280.0, top_split.top.w * 0.35);
        ui.searchField(.{ .x = top_split.top.right() - search_w, .y = top_split.top.y, .w = search_w, .h = 24.0 }, "Search assets or drop files...");

        const cols = top_split.rest.splitLeft(190.0);
        const quick_dirs = [_]struct { label: []const u8, path: []const u8 }{
            .{ .label = "src", .path = "src" },
            .{ .label = "src/engine", .path = "src/engine" },
            .{ .label = "src/ui", .path = "src/ui" },
            .{ .label = "src/game", .path = "src/game" },
            .{ .label = "shaders", .path = "shaders" },
            .{ .label = "assets/fonts", .path = "assets/fonts" },
        };
        var qy = cols.left.y + 4.0;
        for (quick_dirs, 0..) |qd, i| {
            const active = std.mem.eql(u8, self.fs.cwd(), qd.path);
            var dummy_exp = false;
            const act = ui.treeRow(
                widgets.hashId("fs_quick", i),
                .{ .x = cols.left.x, .y = qy, .w = cols.left.w - 8.0, .h = 22.0 },
                0,
                false,
                &dummy_exp,
                active,
                .folder,
                Colors.amber,
                qd.label,
                null,
            );
            if (act == .clicked) self.fs.navigate(qd.path);
            qy += 23.0;
        }

        ui.dividerV(cols.left.right() - 2.0, cols.left.y + 2.0, cols.left.h - 4.0);

        const right = cols.rest.inset(8.0, 4.0);
        const col_w: f32 = 220.0;
        const max_cols: usize = @max(1, @as(usize, @intFromFloat(@floor(right.w / col_w))));
        const row_h: f32 = 24.0;
        const max_rows: usize = @max(1, @as(usize, @intFromFloat(@floor(right.h / row_h))));

        for (0..self.fs.entry_count) |idx| {
            const col_i = idx / max_rows;
            const row_i = idx % max_rows;
            if (col_i >= max_cols) break;

            const entry = &self.fs.entries[idx];
            const er: Rect = .{
                .x = right.x + @as(f32, @floatFromInt(col_i)) * col_w,
                .y = right.y + @as(f32, @floatFromInt(row_i)) * row_h,
                .w = col_w - 8.0,
                .h = row_h - 2.0,
            };

            var sz_buf: [20]u8 = undefined;
            const right_lbl: ?[]const u8 = if (entry.is_dir)
                "Dir"
            else if (entry.size >= 1024)
                std.fmt.bufPrint(&sz_buf, "{d} KB", .{entry.size / 1024}) catch null
            else
                std.fmt.bufPrint(&sz_buf, "{d} B", .{entry.size}) catch null;

            var dummy_exp = false;
            const sel = if (self.fs.selected_idx) |si| si == idx else false;
            const act = ui.treeRow(
                widgets.hashId("fs_entry", idx),
                er,
                0,
                false,
                &dummy_exp,
                sel,
                entry.icon(),
                entry.tint(),
                entry.name(),
                right_lbl,
            );
            if (act == .clicked) {
                if (entry.is_dir) {
                    self.fs.navigateInto(entry.name());
                    break;
                } else {
                    self.fs.selected_idx = idx;
                }
            }
        }
    }

    fn drawConsole(self: *KestrelEditor, ui: *widgets.UiContext, r: Rect) void {
        var y = r.y + 2.0;
        const row_h: f32 = 24.0;
        for (0..self.console.count) |i| {
            if (y + row_h > r.bottom()) break;
            const e = self.console.get(i);
            ui.badge(.{ .x = r.x, .y = y + 3.0, .w = 44.0, .h = 18.0 }, e.severity.tag(), e.severity.bg(), e.severity.fg());
            ui.text(r.x + 54.0, y + 5.0, e.message(), 11.5, Colors.text_hi);
            y += row_h;
        }
    }

    fn drawTimeline(self: *KestrelEditor, ui: *widgets.UiContext, r: Rect, snap: LiveSnapshot) void {
        const hdr = r.splitTop(26.0);
        ui.icon(.film, hdr.top.x + 2.0, hdr.top.y + 5.0, 14.0, Colors.accent);
        ui.text(hdr.top.x + 22.0, hdr.top.y + 5.0, "Keyframe Timeline (ui.motion.Timeline)", 11.5, Colors.text_hi);
        _ = ui.sliderFloat(widgets.hashId("tl_scrub", 0), .{ .x = hdr.top.x + 260.0, .y = hdr.top.y + 2.0, .w = 240.0, .h = 20.0 }, "Playhead", &self.timeline_playhead, 0.0, 1.0, "s", false);

        const body = hdr.rest;
        const tracks = [_]struct { name: []const u8, k0: f32, k1: f32, col: [4]f32 }{
            .{ .name = "Directional Light : Rotation", .k0 = 0.08, .k1 = 0.72, .col = Colors.amber },
            .{ .name = "Physics Crate : Rigidbody", .k0 = 0.12, .k1 = 0.64, .col = Colors.red },
            .{ .name = "Main Camera : FOV", .k0 = 0.18, .k1 = 0.58, .col = Colors.purple },
            .{ .name = "Game Manager : C-ABI Script", .k0 = 0.25, .k1 = 0.85, .col = Colors.emerald },
        };
        const label_w: f32 = 210.0;
        const lane_x = body.x + label_w;
        const lane_w = @max(100.0, body.w - label_w - 8.0);
        var ty = body.y + 6.0;
        for (tracks) |tr| {
            if (ty + 26.0 > body.bottom()) break;
            ui.roundedRect(.{ .x = body.x, .y = ty, .w = body.w, .h = 24.0 }, 4.0, Colors.bg_2, Colors.clear, 0);
            ui.text(body.x + 8.0, ty + 5.0, tr.name, 11.0, Colors.text_mid);
            const bar_x = lane_x + lane_w * tr.k0;
            const bar_w = lane_w * (tr.k1 - tr.k0);
            ui.roundedRect(.{ .x = bar_x, .y = ty + 6.0, .w = bar_w, .h = 12.0 }, 4.0, .{ tr.col[0], tr.col[1], tr.col[2], 0.25 }, tr.col, 1.0);
            ui.dot(bar_x, ty + 12.0, 4.0, tr.col);
            ui.dot(bar_x + bar_w, ty + 12.0, 4.0, tr.col);
            ty += 28.0;
        }
        const ph = @mod(self.timeline_playhead + @as(f32, @floatFromInt(snap.frame_index % 120)) * 0.002, 1.0);
        const px = lane_x + lane_w * ph;
        ui.roundedRect(.{ .x = px, .y = body.y + 2.0, .w = 2.0, .h = body.h - 4.0 }, 1.0, Colors.red, Colors.clear, 0);
    }

    fn drawEngineTable(
        self: *KestrelEditor,
        ui: *widgets.UiContext,
        r: Rect,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        _ = view;
        _ = graph;
        var ecs_buf: [32]u8 = undefined;
        var phys_buf: [32]u8 = undefined;
        var sync_buf: [32]u8 = undefined;
        const ecs_tag = std.fmt.bufPrint(&ecs_buf, "{d}o/{d}a", .{ self.runtime.entityCount(), self.runtime.archetypeCount() }) catch "ECS";
        const phys_tag = std.fmt.bufPrint(&phys_buf, "{d} bodies", .{self.runtime.physics_body_count}) catch "Jolt";
        const sync_tag = std.fmt.bufPrint(&sync_buf, "{d} synced", .{self.runtime.synced_mesh_count}) catch "PBR";

        const rows = [_]struct { ic: icons.Icon, name: []const u8, status: []const u8 }{
            .{ .ic = .box, .name = "EngineRuntime (Sparse Archetype ECS + SoA Query + Undo/Redo + .kestrel)", .status = ecs_tag },
            .{ .ic = .layers, .name = "ECS MeshRenderer -> Vulkan PBR Placements (Live GPU Upload)", .status = sync_tag },
            .{ .ic = .box, .name = "Jolt Physics World (Query-Driven Rigidbody + Collider Sync)", .status = phys_tag },
            .{ .ic = .cpu, .name = "RenderGraph (64-pass Vulkan, VRAM Aliasing, Async Compute)", .status = if (snap.rg_aliasing) "Aliased" else "Unaliased" },
            .{ .ic = .code, .name = "Zig ScriptHost C-ABI v2 (Shadow-Copy Hot-Reload + ECS Transform API)", .status = if (snap.script_dll_loaded) "DLL Loaded" else "Static" },
        };
        var y = r.y + 4.0;
        for (rows) |row| {
            if (y + 26.0 > r.bottom()) break;
            ui.roundedRect(.{ .x = r.x, .y = y, .w = r.w, .h = 24.0 }, 4.0, Colors.bg_2, Colors.clear, 0);
            ui.icon(row.ic, r.x + 8.0, y + 5.0, 14.0, Colors.text_mid);
            ui.text(r.x + 30.0, y + 5.0, row.name, 11.5, Colors.text_hi);
            ui.badge(.{ .x = r.right() - 88.0, .y = y + 3.0, .w = 80.0, .h = 18.0 }, row.status, Colors.emerald_bg, Colors.emerald);
            y += 28.0;
        }
    }

    // =========================================================================
    // 5. Right Dock: Unity-style Full-Height Inspector / Lighting & RG
    // =========================================================================
    fn drawRightDock(
        self: *KestrelEditor,
        ui: *widgets.UiContext,
        r: Rect,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        ui.panel(r, Colors.bg_1);
        const prev_clip = ui.pushClip(r);
        defer ui.popClip(prev_clip);

        const hdr = r.splitTop(32.0);
        _ = ui.tabBar(500, hdr.top, &.{ "Inspector", "Lighting & RG" }, &self.right_tab);

        const body = hdr.rest.inset(12.0, 10.0);
        if (self.right_tab == 1) {
            self.drawRenderSettingsTab(ui, body, view, graph, snap);
            return;
        }

        const sel = self.runtime.selected;
        if (sel.isNone() or !self.runtime.scene.isNode(sel)) {
            ui.text(body.x, body.y + 8.0, "Select a GameObject in Hierarchy to inspect.", 11.5, Colors.text_lo);
            return;
        }

        const meta = self.runtime.scene.world.getMut(sel, components.GameObjectHeader) orelse return;
        const name = self.runtime.scene.nameOf(sel) orelse "GameObject";

        // GameObject Header Card
        var y = body.y;
        const hdr_card: Rect = .{ .x = body.x, .y = y, .w = body.w, .h = 54.0 };
        ui.roundedRect(hdr_card, 6.0, Colors.bg_2, Colors.border, 1.0);
        ui.icon(headerIcon(meta), hdr_card.x + 10.0, hdr_card.y + 10.0, 16.0, headerTint(meta));
        ui.text(hdr_card.x + 32.0, hdr_card.y + 10.0, name, 12.5, Colors.text_hi);
        const old_active = meta.active;
        if (ui.toggleSwitch(widgets.hashId("go_active", 0), .{ .x = hdr_card.right() - 40.0, .y = hdr_card.y + 8.0, .w = 32.0, .h = 20.0 }, "", &meta.active)) {
            self.runtime.undo.push(.{ .set_active = .{ .entity = sel, .before = old_active, .after = meta.active } });
        }

        ui.text(hdr_card.x + 10.0, hdr_card.y + 32.0, "Tag", 10.5, Colors.text_lo);
        ui.badge(.{ .x = hdr_card.x + 34.0, .y = hdr_card.y + 30.0, .w = 78.0, .h = 17.0 }, meta.tag.label(), Colors.bg_3, Colors.text_mid);
        ui.text(hdr_card.x + 124.0, hdr_card.y + 32.0, "Layer", 10.5, Colors.text_lo);
        ui.badge(.{ .x = hdr_card.x + 158.0, .y = hdr_card.y + 30.0, .w = 72.0, .h = 17.0 }, meta.layer.label(), Colors.bg_3, Colors.text_mid);
        y += 64.0;

        // 1. Transform Component (real ECS LocalTransform)
        _ = ui.sectionHeader(widgets.hashId("sec_tr", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Transform", &self.sec_transform, "ECS");
        y += 28.0;
        if (self.sec_transform) {
            if (self.runtime.scene.world.get(sel, engine.scene.LocalTransform)) |lt| {
                var pos: [3]f32 = .{ lt.value.translation.x, lt.value.translation.y, lt.value.translation.z };
                var rot: [3]f32 = meta.euler_deg;
                var scl: [3]f32 = .{ lt.value.scale.x, lt.value.scale.y, lt.value.scale.z };
                var dirty = false;
                if (ui.vec3Row(600, .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Position", &pos, 0.05)) dirty = true;
                y += 26.0;
                if (ui.vec3Row(610, .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Rotation", &rot, 0.5)) dirty = true;
                y += 26.0;
                if (ui.vec3Row(620, .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Scale", &scl, 0.02)) dirty = true;
                y += 30.0;
                if (dirty) {
                    self.runtime.applyLocalTransform(sel, pos, rot, scl, true);
                }
            }
        }

        // 2. Light Component (real ECS LightComponent -> synced to View)
        if (meta.components.light and y + 120.0 < r.bottom()) {
            if (self.runtime.scene.world.getMut(sel, components.LightComponent)) |light| {
                var deg_buf: [16]u8 = undefined;
                const dtxt = std.fmt.bufPrint(&deg_buf, "{d:.0} deg", .{light.elevation_deg}) catch "";
                _ = ui.sectionHeader(widgets.hashId("sec_light", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Light (Directional)", &self.sec_light, dtxt);
                y += 28.0;
                if (self.sec_light) {
                    const sky_r: Rect = .{ .x = body.x, .y = y, .w = body.w, .h = 62.0 };
                    ui.gradientRect(sky_r, 6.0, 4, .{ 0.25, 0.50, 0.88, 1.0 }, .{ 0.72, 0.62, 0.58, 1.0 });
                    var sbuf: [48]u8 = undefined;
                    const stxt = std.fmt.bufPrint(&sbuf, "Elev {d:.1} deg  |  Azim {d:.0} deg", .{ light.elevation_deg, @mod(light.azimuth_deg, 360.0) }) catch "";
                    ui.text(sky_r.x + 10.0, sky_r.y + 10.0, stxt, 11.5, Colors.text_hi);
                    ui.text(sky_r.x + 10.0, sky_r.y + 30.0, "ECS LightComponent -> Vulkan Sun & Shadows", 10.5, .{ 0.92, 0.94, 0.98, 0.85 });
                    const sx = sky_r.x + 16.0 + (sky_r.w - 32.0) * std.math.clamp(@mod(light.azimuth_deg, 360.0) / 360.0, 0.0, 1.0);
                    const sy = sky_r.y + sky_r.h - 10.0 - (sky_r.h - 22.0) * std.math.clamp(light.elevation_deg / 90.0, 0.0, 1.0);
                    ui.dot(sx, sy, 5.5, Colors.white_btn);
                    ui.dot(sx, sy, 3.0, Colors.accent);
                    y += 70.0;

                    _ = ui.sliderFloat(widgets.hashId("s_az", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Azimuth", &light.azimuth_deg, 0.0, 360.0, "deg", false);
                    y += 26.0;
                    _ = ui.sliderFloat(widgets.hashId("s_el", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Elevation", &light.elevation_deg, 2.0, 88.0, "deg", false);
                    y += 26.0;
                    _ = ui.sliderFloat(widgets.hashId("s_sd", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Shadow Dist", &light.shadow_distance, 10.0, 200.0, "m", false);
                    y += 30.0;
                }
            }
        }

        // 3. PostProcessVolume Component (real ECS PostProcessVolume -> synced to View)
        if (meta.components.volume and y + 110.0 < r.bottom()) {
            if (self.runtime.scene.world.getMut(sel, components.PostProcessVolume)) |vol| {
                _ = ui.sectionHeader(widgets.hashId("sec_vol", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Volume (PostProcess)", &self.sec_volume, @tagName(view.tone_map));
                y += 28.0;
                if (self.sec_volume) {
                    _ = ui.sliderFloat(widgets.hashId("s_ev", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "EV100", &vol.ev100, 8.0, 18.0, "EV", true);
                    y += 26.0;
                    _ = ui.toggleSwitch(widgets.hashId("t_autoexp", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Auto Exposure", &vol.auto_exposure);
                    y += 26.0;
                    _ = ui.sliderFloat(widgets.hashId("s_ec", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Exp Comp", &vol.exposure_compensation, -3.0, 3.0, "EV", false);
                    y += 26.0;
                    _ = ui.sliderFloat(widgets.hashId("s_rcas", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "RCAS Sharp", &vol.rcas_sharpness, 0.0, 1.0, "x", false);
                    y += 30.0;
                }
            }
        }

        // 4. Camera Component (real ECS CameraComponent)
        if (meta.components.camera and y + 60.0 < r.bottom()) {
            if (self.runtime.scene.world.getMut(sel, components.CameraComponent)) |cam| {
                _ = ui.sectionHeader(widgets.hashId("sec_cam", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Camera", &self.sec_camera, if (cam.is_main) "Main" else "Sub");
                y += 28.0;
                if (self.sec_camera) {
                    _ = ui.sliderFloat(widgets.hashId("s_fov", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Field of View", &cam.fov_deg, 20.0, 110.0, "deg", false);
                    y += 30.0;
                }
            }
        }

        // 5. Rigidbody Component (real Jolt Physics!)
        if (meta.components.rigidbody and y + 90.0 < r.bottom()) {
            if (self.runtime.scene.world.getMut(sel, components.Rigidbody)) |rb| {
                _ = ui.sectionHeader(widgets.hashId("sec_rb", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Rigidbody (Jolt)", &self.sec_rigidbody, @tagName(rb.motion));
                y += 28.0;
                if (self.sec_rigidbody) {
                    _ = ui.sliderFloat(widgets.hashId("s_mass", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Mass", &rb.mass, 0.1, 50.0, "kg", false);
                    y += 26.0;
                    _ = ui.toggleSwitch(widgets.hashId("t_grav", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Use Gravity", &rb.use_gravity);
                    y += 28.0;
                }
            }
        }

        // 6. Collider Component (real Jolt Shape)
        if (meta.components.collider and y + 64.0 < r.bottom()) {
            if (self.runtime.scene.world.getMut(sel, components.Collider)) |col| {
                _ = ui.sectionHeader(widgets.hashId("sec_col", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Collider (Jolt)", &self.sec_collider, @tagName(col.shape));
                y += 28.0;
                if (self.sec_collider) {
                    _ = ui.toggleSwitch(widgets.hashId("t_trig", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Is Trigger", &col.is_trigger);
                    y += 26.0;
                }
            }
        }

        // 7. MeshRenderer Component (Live Vulkan PBR Placement Binding)
        if (meta.components.mesh_renderer and y + 84.0 < r.bottom()) {
            if (self.runtime.scene.world.getMut(sel, components.MeshRenderer)) |mr| {
                var pl_buf: [24]u8 = undefined;
                const pl_tag = if (mr.placement_index != components.MeshRenderer.invalid_placement)
                    std.fmt.bufPrint(&pl_buf, "GPU #{d}", .{mr.placement_index}) catch "Bound"
                else
                    "Unbound";
                _ = ui.sectionHeader(widgets.hashId("sec_mr", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "MeshRenderer (PBR)", &self.sec_renderer, pl_tag);
                y += 28.0;
                if (self.sec_renderer) {
                    var btn_buf: [48]u8 = undefined;
                    const btn_lbl = if (mr.placement_index != components.MeshRenderer.invalid_placement)
                        std.fmt.bufPrint(&btn_buf, "GPU Placement: #{d} (Next)", .{mr.placement_index}) catch "Cycle GPU Placement"
                    else
                        "GPU Placement: Unbound (Bind #0)";
                    if (ui.button(widgets.hashId("btn_bind_pl", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, btn_lbl, .layers, .secondary)) {
                        if (mr.placement_index == components.MeshRenderer.invalid_placement) {
                            mr.placement_index = 0;
                        } else if (mr.placement_index >= 7) {
                            mr.placement_index = components.MeshRenderer.invalid_placement;
                        } else {
                            mr.placement_index += 1;
                        }
                    }
                    y += 28.0;
                    _ = ui.toggleSwitch(widgets.hashId("t_lines", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Debug Wireframe Lines", &view.draw_lines);
                    y += 28.0;
                }
            }
        }

        // 8. ScriptComponent (real C-ABI v2 ScriptHost DLL)
        if (meta.components.script and y + 84.0 < r.bottom()) {
            _ = ui.sectionHeader(widgets.hashId("sec_scr", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "ScriptComponent (C-ABI v2)", &self.sec_script, if (snap.script_dll_loaded) "DLL" else "Static");
            y += 28.0;
            if (self.sec_script) {
                var sbuf: [64]u8 = undefined;
                const stxt = std.fmt.bufPrint(&sbuf, "Fixed Ticks: {d}   Reloads: {d}", .{ snap.script_ticks, snap.script_reloads }) catch "";
                ui.dot(body.x + 6.0, y + 8.0, 4.0, if (snap.script_dll_loaded) Colors.emerald else Colors.amber);
                ui.text(body.x + 16.0, y + 1.0, if (snap.script_dll_loaded) "kestrel_game.dll (Hot-Reload)" else "Static fallback", 11.5, Colors.text_hi);
                y += 20.0;
                ui.text(body.x, y, stxt, 11.0, Colors.text_mid);
                y += 22.0;
                if (ui.button(widgets.hashId("btn_reload_comp", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Hot-Reload DLL", .refresh, .secondary)) {
                    self.reload_dll_requested = true;
                }
                y += 30.0;
            }
        }

        // RenderGraph Quick Section when room permits
        if (y + 92.0 < r.bottom()) {
            var rgh: [32]u8 = undefined;
            const hit_txt = std.fmt.bufPrint(&rgh, "{d} hits", .{snap.rg_hits}) catch "";
            _ = ui.sectionHeader(widgets.hashId("sec_rg_q", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "RenderGraph (Live)", &self.sec_rg, hit_txt);
            y += 28.0;
            if (self.sec_rg) {
                var aliasing = snap.rg_aliasing;
                if (ui.toggleSwitch(widgets.hashId("t_alias", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "VRAM Aliasing", &aliasing)) {
                    if (graph) |g| g.graph.aliasing = aliasing;
                }
                y += 24.0;
                var async_on = snap.rg_async != .off;
                if (ui.toggleSwitch(widgets.hashId("t_async", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Async Compute", &async_on)) {
                    if (graph) |g| g.graph.async_compute = if (async_on) .auto else .off;
                }
                y += 28.0;
            }
        }

        // Classic Unity "+ Add Component" button
        if (y + 30.0 <= r.bottom()) {
            if (ui.button(widgets.hashId("btn_add_comp", 0), .{ .x = body.x + 24.0, .y = y + 4.0, .w = body.w - 48.0, .h = 26.0 }, "Add Component", .plus, .secondary)) {
                if (self.runtime.attachNextComponent(sel)) |comp_name| {
                    self.console.pushFmt(.ok, "Attached {s} to {s}", .{ comp_name, name });
                }
            }
        }
    }

    fn drawRenderSettingsTab(
        self: *KestrelEditor,
        ui: *widgets.UiContext,
        body: Rect,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        _ = self;
        var y = body.y;
        ui.text(body.x, y, "RenderGraph & Pipeline Settings", 12.5, Colors.text_hi);
        y += 26.0;

        var aliasing = snap.rg_aliasing;
        if (ui.toggleSwitch(widgets.hashId("rg_alias2", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Transient VRAM Aliasing", &aliasing)) {
            if (graph) |g| g.graph.aliasing = aliasing;
        }
        y += 28.0;
        var async_on = snap.rg_async != .off;
        if (ui.toggleSwitch(widgets.hashId("rg_async2", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Vulkan Async Compute", &async_on)) {
            if (graph) |g| g.graph.async_compute = if (async_on) .auto else .off;
        }
        y += 32.0;

        var buf: [64]u8 = undefined;
        const stats_txt = std.fmt.bufPrint(&buf, "Graph Cache: {d} hits / {d} misses", .{ snap.rg_hits, snap.rg_misses }) catch "";
        ui.text(body.x, y, stats_txt, 11.5, Colors.text_mid);
        y += 24.0;
        const up_txt = std.fmt.bufPrint(&buf, "Upscaler: {s} ({s})", .{ @tagName(view.upscaler), @tagName(view.upscaler_quality) }) catch "";
        ui.text(body.x, y, up_txt, 11.5, Colors.text_mid);
        y += 24.0;
        const rt_txt = std.fmt.bufPrint(&buf, "Ray Tracing Mode: {s}", .{@tagName(view.rt_mode)}) catch "";
        ui.text(body.x, y, rt_txt, 11.5, Colors.text_mid);
    }

    // =========================================================================
    // RenderGraph Callback
    // =========================================================================
    fn addCallback(ctx: *const anyopaque, builder: *rg.Builder, extent: rhi.Extent2D, output: rg.Resource) anyerror!void {
        const self: *const KestrelEditor = @ptrCast(@alignCast(ctx));
        const inst_res = try builder.import(.{ .buffer = .{
            .size = self.instance_buffer_bytes,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI SDF instances",
        } }, .{ .buffer = self.instance_buffer }, .after(.transfer_dst));

        const vb_res = try builder.import(.{ .buffer = .{
            .size = self.vector_vb_bytes,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI dynamic vector vertices",
        } }, .{ .buffer = self.vector_vb }, .after(.transfer_dst));

        const ib_res = try builder.import(.{ .buffer = .{
            .size = self.vector_ib_bytes,
            .usage = .{ .index = true, .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI dynamic vector indices",
        } }, .{ .buffer = self.vector_ib }, .after(.transfer_dst));

        const inst_bytes = std.mem.sliceAsBytes(self.host_instances[0..self.instance_count]);
        const v_bytes = std.mem.sliceAsBytes(self.host_vector_verts[0..self.vector_vertex_count]);
        const i_bytes = std.mem.sliceAsBytes(self.host_vector_indices[0..self.vector_index_count]);

        try render_pass.addUiPassWithBlur(builder, output, inst_res, vb_res, ib_res, .{
            .blur_pipeline = self.blur_pipeline,
            .sdf_pipeline = self.sdf_pipeline,
            .vector_pipeline = self.vector_pipeline,
            .viewport = extent,
            .instance_bytes = inst_bytes,
            .instance_count = self.instance_count,
            .sampler_index = self.font.sampler_index,
            .vector_vertex_bytes = v_bytes,
            .vector_index_bytes = i_bytes,
            .vector_index_count = self.vector_index_count,
        });
    }
};
