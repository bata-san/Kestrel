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
const scene_world = @import("scene_world.zig");
const filesystem = @import("filesystem.zig");
const log_console = @import("log_console.zig");

const Rect = dock.Rect;
const Colors = widgets.Colors;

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

/// Component-based Unity-like Game Engine Editor for Kestrel:
/// - Built 100% from reusable `widgets.zig` components + `dock.zig` resizable 4-pane layout
/// - Real ECS `EditorScene` (GameObjects + composable Components: Transform, Camera, Light,
///   Volume, MeshRenderer, ZigBehaviour, Canvas)
/// - Real `FileSystemBrowser` scanning actual disk directories via `platform.file.forEachEntry`
/// - Real `EditorLog` ring-buffer console + live RenderGraph + live C-ABI ScriptHost DLL control
/// - IBM Plex Sans JP typography + dynamic zero-alloc NanoSVG Lucide icons (`IconCache`)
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
    editor_scene: scene_world.EditorScene,
    fs: filesystem.FileSystemBrowser,
    console: log_console.EditorLog = .{},
    layout: dock.DockLayout = .{},
    ui_state: widgets.UiState = .{},

    // Interactive editor state
    playing: bool = true,
    step_requested: bool = false,
    reload_dll_requested: bool = false,
    active_tool: TransformTool = .move,
    local_space: bool = false,
    grid_snap: bool = true,
    viewport_tab: u8 = 0, // 0=Scene, 1=Game, 2=2D UI Board
    right_tab: u8 = 0, // 0=Inspector, 1=Lighting/Render
    bottom_tab: u8 = 0, // 0=Project, 1=Console, 2=Timeline, 3=RenderGraph

    // Collapsible Inspector sections
    sec_transform: bool = true,
    sec_light: bool = true,
    sec_volume: bool = true,
    sec_camera: bool = true,
    sec_renderer: bool = true,
    sec_script: bool = true,
    sec_canvas: bool = true,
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

        var ed_scene = try scene_world.EditorScene.init(std.heap.page_allocator, scene_label);
        errdefer ed_scene.deinit();

        var fs = filesystem.FileSystemBrowser.init("src");
        if (fs.entry_count == 0) fs.navigate(".");

        var console: log_console.EditorLog = .{};
        console.pushFmt(.ok, "Kestrel Editor initialized (scene='{s}', ECS entities={d})", .{ scene_label, ed_scene.entityCount() });
        console.push(.info, "UI pipeline: IBM Plex Sans JP + 32 NanoSVG Lucide icons (0 per-frame allocs)");
        console.push(.info, "Drop .svg / .png / .dds onto window to import onto 2D UI Board");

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
            .editor_scene = ed_scene,
            .fs = fs,
            .console = console,
        };
    }

    pub fn retire(self: *KestrelEditor) void {
        self.editor_scene.deinit();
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
                self.console.push(.ok, "ScriptHost loaded kestrel_game.dll (C-ABI hot-reload ready)");
            }
            self.console.pushFmt(.info, "RenderGraph active: aliasing={s}, async={s}", .{
                if (snap.rg_aliasing) "on" else "off",
                @tagName(snap.rg_async),
            });
        }
        if (snap.dropped_files > self.last_dropped_count) {
            self.last_dropped_count = snap.dropped_files;
            self.console.pushFmt(.ok, "Imported dropped asset onto UI Board (total drops: {d})", .{snap.dropped_files});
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

        // 1. Top Toolbar (Menu + Transform Tools + Centered Unity Play/Pause/Step + Live Telemetry)
        self.drawTopBar(&ui, reg.top_bar, snap);

        // 2. Left Dock: Unity-style Hierarchy backed by real ECS `EditorScene`
        self.drawHierarchy(&ui, reg.hierarchy);

        // 3. Center Viewport Bar + Transparent Live 3D Scene Cutout / 2D UI Board
        self.drawViewportChrome(&ui, reg.viewport_bar, reg.viewport, view, snap);

        // 4. Bottom Dock: Unity-style Project (real FS) / Console / Timeline / RenderGraph
        self.drawBottomDock(&ui, reg.bottom_panel, view, graph, snap);

        // 5. Right Dock: Unity-style Full-Height Inspector / Lighting & Render
        self.drawRightDock(&ui, reg.right_panel, view, graph, snap);

        // 6. Interactive Resizable Dock Splitters
        ui.splitterV(widgets.hashId("split_left", 1), reg.left_v_splitter, &self.layout.left_w, 200.0, w * 0.32, false);
        ui.splitterV(widgets.hashId("split_right", 2), reg.right_v_splitter, &self.layout.right_w, 250.0, w * 0.34, true);
        ui.splitterH(widgets.hashId("split_bottom", 3), reg.bottom_h_splitter, &self.layout.bottom_h, 130.0, h * 0.45, true);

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

        // Left: Clean wordmark (no hexagon logo) + Unity menu bar
        ui.text(r.x + 14.0, r.y + 11.0, "KESTREL", 12.0, Colors.text_hi);
        ui.dividerV(r.x + 76.0, r.y + 9.0, r.h - 18.0);

        const menus = [_][]const u8{ "File", "Edit", "Assets", "GameObject", "Component", "Window" };
        var mx = r.x + 88.0;
        for (menus, 0..) |m, i| {
            const mw = ui.measureText(m, 11.5) + 14.0;
            _ = ui.button(widgets.hashId(m, 100 + i), .{ .x = mx, .y = r.y + 6.0, .w = mw, .h = 26.0 }, m, null, .ghost);
            mx += mw + 2.0;
        }

        // Transform Tool Group (Unity top-left tool strip)
        ui.dividerV(mx + 6.0, r.y + 9.0, r.h - 18.0);
        var tx = mx + 16.0;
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

        // Center: Classic Unity Play / Pause / Step / Reload DLL Transport
        const transport_w: f32 = 176.0;
        const cx = r.x + (r.w - transport_w) * 0.5;
        ui.roundedRect(.{ .x = cx - 4.0, .y = r.y + 4.0, .w = transport_w + 8.0, .h = 30.0 }, 7.0, Colors.bg_1, Colors.border, 1.0);
        if (ui.button(widgets.hashId("play_btn", 0), .{ .x = cx, .y = r.y + 6.0, .w = 72.0, .h = 26.0 }, if (self.playing) "Play" else "Paused", if (self.playing) .play else .pause, if (self.playing) .primary else .secondary)) {
            self.playing = !self.playing;
            self.console.push(.info, if (self.playing) "Play Mode resumed" else "Play Mode paused");
        }
        if (ui.iconButton(widgets.hashId("step_btn", 0), .{ .x = cx + 76.0, .y = r.y + 6.0, .w = 28.0, .h = 26.0 }, .chevron_right, false)) {
            self.step_requested = true;
        }
        if (ui.button(widgets.hashId("reload_dll", 0), .{ .x = cx + 108.0, .y = r.y + 6.0, .w = 68.0, .h = 26.0 }, "Reload", .refresh, .secondary)) {
            self.reload_dll_requested = true;
            self.console.push(.info, "Requested kestrel_game.dll hot-reload");
        }

        // Right: Live GPU/CPU/VRAM Telemetry (100% real from main.zig)
        var tel_buf: [96]u8 = undefined;
        const tel = std.fmt.bufPrint(&tel_buf, "{d:.0} fps   {d:.2} ms CPU   {d:.2} ms GPU   {d:.0} MB VRAM", .{
            snap.fps,
            snap.cpu_ms,
            snap.gpu_ms,
            snap.vram_mb,
        }) catch "";
        ui.textRight(r.right() - 16.0, r.y + 11.0, tel, 11.5, Colors.text_mid);
    }

    // =========================================================================
    // 2. Left Dock: Unity Hierarchy (real ECS EditorScene)
    // =========================================================================
    fn drawHierarchy(self: *KestrelEditor, ui: *widgets.UiContext, r: Rect) void {
        ui.panel(r, Colors.bg_1);
        const prev_clip = ui.pushClip(r);
        defer ui.popClip(prev_clip);

        // Panel Tab Header
        const hdr = r.splitTop(32.0);
        var dummy_tab: u8 = 0;
        _ = ui.tabBar(200, hdr.top, &.{"Hierarchy"}, &dummy_tab);

        // Live Entity count badge on header right
        var cnt_buf: [24]u8 = undefined;
        const cnt_txt = std.fmt.bufPrint(&cnt_buf, "{d} obj", .{self.editor_scene.entityCount()}) catch "";
        ui.textRight(hdr.top.right() - 10.0, hdr.top.y + 9.0, cnt_txt, 10.5, Colors.text_lo);

        // Action toolbar: + Create | Dup | Del
        const body = hdr.rest.inset(8.0, 8.0);
        const bar_split = body.splitTop(26.0);
        if (ui.button(widgets.hashId("hier_add", 0), .{ .x = bar_split.top.x, .y = bar_split.top.y, .w = 74.0, .h = 24.0 }, "Create", .plus, .secondary)) {
            const parent = if (!self.editor_scene.selected.isNone()) self.editor_scene.selected else self.editor_scene.root;
            if (self.editor_scene.createGameObject(parent, "GameObject", .{ .mesh_renderer = true })) |_| {
                self.console.push(.ok, "Created new ECS GameObject");
            } else |_| {}
        }
        if (ui.iconButton(widgets.hashId("hier_dup", 0), .{ .x = bar_split.top.x + 78.0, .y = bar_split.top.y, .w = 24.0, .h = 24.0 }, .copy, false)) {
            if (self.editor_scene.duplicateSelected()) |dup| {
                if (dup != null) self.console.push(.info, "Duplicated selected GameObject");
            } else |_| {}
        }
        if (ui.button(widgets.hashId("hier_del", 0), .{ .x = bar_split.top.x + 106.0, .y = bar_split.top.y, .w = 24.0, .h = 24.0 }, "", .trash, .danger)) {
            if (self.editor_scene.deleteSelected()) |deleted| {
                if (deleted) self.console.push(.warn, "Deleted selected GameObject");
            } else |_| {}
        }

        // Search input
        const search_split = bar_split.rest.splitTop(32.0);
        ui.searchField(.{ .x = search_split.top.x, .y = search_split.top.y + 4.0, .w = search_split.top.w, .h = 24.0 }, "Filter GameObjects...");

        // Real ECS Tree Rows
        var rows: [64]scene_world.VisibleRow = undefined;
        const n_rows = self.editor_scene.collectVisibleRows(&rows);
        var ry = search_split.rest.y + 4.0;
        const row_h: f32 = 24.0;

        for (rows[0..n_rows], 0..) |row, idx| {
            if (ry + row_h > r.bottom() - 6.0) break;
            const meta = self.editor_scene.scene.world.getMut(row.entity, scene_world.GameObjectMeta) orelse continue;
            const name = self.editor_scene.scene.nameOf(row.entity) orelse "GameObject";
            const selected = row.entity.eql(self.editor_scene.selected);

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
                meta.primaryIcon(),
                if (meta.active) meta.primaryTint() else Colors.text_lo,
                name,
                right_tag,
            );
            if (act == .clicked) {
                self.editor_scene.selected = row.entity;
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
        // Viewport Tab Bar (`Scene` | `Game` | `2D UI Board`)
        _ = ui.tabBar(300, bar, &.{ "Scene", "Game", "2D UI Board" }, &self.viewport_tab);

        // Right-side live viewport controls: DebugView cycler + FOV readout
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

        // If user switched to `2D UI Board` tab, render the infinite drop-board canvas
        if (self.viewport_tab == 2) {
            ui.panel(vp, Colors.bg_0);
            const card: Rect = .{ .x = vp.x + 28.0, .y = vp.y + 24.0, .w = 340.0, .h = 132.0 };
            ui.roundedRect(card, 8.0, Colors.bg_1, Colors.border_hi, 1.0);
            ui.icon(.layout, card.x + 14.0, card.y + 14.0, 16.0, Colors.accent);
            ui.text(card.x + 38.0, card.y + 14.0, "Infinite 2D Drop-Board & UI Canvas", 12.5, Colors.text_hi);
            var dbuf: [64]u8 = undefined;
            const dtxt = std.fmt.bufPrint(&dbuf, "Nodes: {d}   Dropped Assets: {d}", .{ self.doc.root_count, snap.dropped_files }) catch "";
            ui.text(card.x + 14.0, card.y + 46.0, dtxt, 11.5, Colors.text_mid);
            ui.text(card.x + 14.0, card.y + 72.0, "Drop .svg / .png / .dds files directly onto window", 11.0, Colors.text_lo);
            ui.text(card.x + 14.0, card.y + 94.0, "NanoSVG + earcut vector editing & runtime promotion", 11.0, Colors.text_lo);
            return;
        }

        // Live 3D Scene View: transparent center so real Vulkan PBR scene renders cleanly!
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

        // Bottom-left compact live Selection & Frame status pill
        const sel_name = if (!self.editor_scene.selected.isNone())
            (self.editor_scene.scene.nameOf(self.editor_scene.selected) orelse "GameObject")
        else
            "None";
        var pill_buf: [96]u8 = undefined;
        const pill_txt = if (self.editor_scene.scene.world.get(self.editor_scene.selected, engine.scene.LocalTransform)) |lt|
            std.fmt.bufPrint(&pill_buf, "{s}   ({d:.1}, {d:.1}, {d:.1})   Frame {d}", .{
                sel_name,
                lt.value.translation.x,
                lt.value.translation.y,
                lt.value.translation.z,
                snap.frame_index,
            }) catch sel_name
        else
            sel_name;

        const pw = ui.measureText(pill_txt, 11.0) + 28.0;
        const pill: Rect = .{ .x = vp.x + 12.0, .y = vp.bottom() - 34.0, .w = pw, .h = 24.0 };
        ui.roundedRect(pill, 6.0, .{ 0.045, 0.047, 0.058, 0.86 }, Colors.border, 1.0);
        ui.dot(pill.x + 10.0, pill.y + 12.0, 3.5, Colors.emerald);
        ui.text(pill.x + 19.0, pill.y + 5.5, pill_txt, 11.0, Colors.text_hi);
    }

    // =========================================================================
    // 4. Bottom Dock: Unity Project (real FS) / Console / Timeline / RenderGraph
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
        _ = ui.tabBar(400, hdr.top, &.{ "Project", "Console", "Timeline", "RenderGraph" }, &self.bottom_tab);

        const content = hdr.rest.inset(10.0, 8.0);
        switch (self.bottom_tab) {
            0 => self.drawProjectBrowser(ui, content),
            1 => self.drawConsole(ui, content),
            2 => self.drawTimeline(ui, content, snap),
            else => self.drawRenderGraphTable(ui, content, view, graph, snap),
        }
    }

    fn drawProjectBrowser(self: *KestrelEditor, ui: *widgets.UiContext, r: Rect) void {
        // Top path bar with real Up + Refresh + Breadcrumb + Search
        const top_split = r.splitTop(28.0);
        if (ui.iconButton(widgets.hashId("fs_up", 0), .{ .x = top_split.top.x, .y = top_split.top.y, .w = 24.0, .h = 24.0 }, .chevron_up, false)) {
            self.fs.navigateUp();
        }
        if (ui.iconButton(widgets.hashId("fs_ref", 0), .{ .x = top_split.top.x + 28.0, .y = top_split.top.y, .w = 24.0, .h = 24.0 }, .refresh, false)) {
            self.fs.refresh();
        }

        var path_buf: [128]u8 = undefined;
        const ptxt = std.fmt.bufPrint(&path_buf, "Project / {s}", .{self.fs.cwd()}) catch self.fs.cwd();
        ui.text(top_split.top.x + 62.0, top_split.top.y + 5.0, ptxt, 11.5, Colors.text_hi);

        const search_w: f32 = @min(280.0, top_split.top.w * 0.35);
        ui.searchField(.{ .x = top_split.top.right() - search_w, .y = top_split.top.y, .w = search_w, .h = 24.0 }, "Search assets or drop files...");

        // Unity 2-column Project view: Left quick folders | Right live disk entries
        const cols = top_split.rest.splitLeft(190.0);
        const quick_dirs = [_]struct { label: []const u8, path: []const u8 }{
            .{ .label = "src", .path = "src" },
            .{ .label = "src/ui", .path = "src/ui" },
            .{ .label = "src/engine", .path = "src/engine" },
            .{ .label = "src/renderer", .path = "src/renderer" },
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

        // Right column: real scanned entries from `platform.file.forEachEntry`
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
            .{ .name = "Main Camera : FOV", .k0 = 0.15, .k1 = 0.58, .col = Colors.purple },
            .{ .name = "UI Canvas : Opacity / Spring", .k0 = 0.02, .k1 = 0.44, .col = Colors.emerald },
            .{ .name = "Game Manager : Script Signal", .k0 = 0.25, .k1 = 0.85, .col = Colors.accent },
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
        // Live playhead vertical bar
        const ph = @mod(self.timeline_playhead + @as(f32, @floatFromInt(snap.frame_index % 120)) * 0.002, 1.0);
        const px = lane_x + lane_w * ph;
        ui.roundedRect(.{ .x = px, .y = body.y + 2.0, .w = 2.0, .h = body.h - 4.0 }, 1.0, Colors.red, Colors.clear, 0);
    }

    fn drawRenderGraphTable(
        self: *KestrelEditor,
        ui: *widgets.UiContext,
        r: Rect,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        _ = self;
        _ = graph;
        const rows = [_]struct { ic: icons.Icon, name: []const u8, status: []const u8 }{
            .{ .ic = .cpu, .name = "RenderGraph (64-pass Vulkan, VRAM Aliasing, Async Compute)", .status = if (snap.rg_aliasing) "Aliased" else "Unaliased" },
            .{ .ic = .sun, .name = "Hybrid PBR + Voxel GI + GTAO + Hi-Z SSR / RTX", .status = @tagName(view.rt_mode) },
            .{ .ic = .layers, .name = "UI Component Engine + NanoSVG IconCache + IBM Plex Sans JP", .status = "0 Allocs" },
            .{ .ic = .code, .name = "Zig ScriptHost (C-ABI Shadow-Copy Hot-Reload DLL)", .status = if (snap.script_dll_loaded) "DLL Loaded" else "Static" },
            .{ .ic = .sliders, .name = "Post-Process (AgX / Histogram Exposure / RCAS / TAA)", .status = @tagName(view.tone_map) },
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
    // 5. Right Dock: Unity-style Full-Height Inspector / Lighting & Render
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

        // Inspector Tab: dynamically bound to selected ECS GameObject!
        const sel = self.editor_scene.selected;
        if (sel.isNone() or !self.editor_scene.scene.isNode(sel)) {
            ui.text(body.x, body.y + 8.0, "Select a GameObject in Hierarchy to inspect.", 11.5, Colors.text_lo);
            return;
        }

        const meta = self.editor_scene.scene.world.getMut(sel, scene_world.GameObjectMeta) orelse return;
        const name = self.editor_scene.scene.nameOf(sel) orelse "GameObject";

        // GameObject Header Card (Active toggle + Icon + Name + Tag)
        var y = body.y;
        const hdr_card: Rect = .{ .x = body.x, .y = y, .w = body.w, .h = 54.0 };
        ui.roundedRect(hdr_card, 6.0, Colors.bg_2, Colors.border, 1.0);
        ui.icon(meta.primaryIcon(), hdr_card.x + 10.0, hdr_card.y + 10.0, 16.0, meta.primaryTint());
        ui.text(hdr_card.x + 32.0, hdr_card.y + 10.0, name, 12.5, Colors.text_hi);
        _ = ui.toggleSwitch(widgets.hashId("go_active", 0), .{ .x = hdr_card.right() - 40.0, .y = hdr_card.y + 8.0, .w = 32.0, .h = 20.0 }, "", &meta.active);

        ui.text(hdr_card.x + 10.0, hdr_card.y + 32.0, "Tag", 10.5, Colors.text_lo);
        ui.badge(.{ .x = hdr_card.x + 34.0, .y = hdr_card.y + 30.0, .w = 78.0, .h = 17.0 }, meta.tag.label(), Colors.bg_3, Colors.text_mid);
        ui.text(hdr_card.x + 124.0, hdr_card.y + 32.0, "Layer", 10.5, Colors.text_lo);
        ui.badge(.{ .x = hdr_card.x + 158.0, .y = hdr_card.y + 30.0, .w = 58.0, .h = 17.0 }, "Default", Colors.bg_3, Colors.text_mid);
        y += 64.0;

        // Component 1: Transform (Always present on every Unity GameObject, live ECS bound!)
        _ = ui.sectionHeader(widgets.hashId("sec_tr", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Transform", &self.sec_transform, "ECS");
        y += 28.0;
        if (self.sec_transform) {
            if (self.editor_scene.scene.world.get(sel, engine.scene.LocalTransform)) |lt| {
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
                    self.editor_scene.applyLocalTransform(sel, pos, rot, scl);
                }
            }
        }

        // Component 2: Light (Live bound to View sun_elevation, sun_azimuth, shadow_distance)
        if (meta.components.light and y + 120.0 < r.bottom()) {
            var deg_buf: [16]u8 = undefined;
            const dtxt = std.fmt.bufPrint(&deg_buf, "{d:.0} deg", .{view.sun_elevation}) catch "";
            _ = ui.sectionHeader(widgets.hashId("sec_light", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Light (Directional)", &self.sec_light, dtxt);
            y += 28.0;
            if (self.sec_light) {
                // Live sky preview card
                const sky_r: Rect = .{ .x = body.x, .y = y, .w = body.w, .h = 62.0 };
                ui.gradientRect(sky_r, 6.0, 4, .{ 0.25, 0.50, 0.88, 1.0 }, .{ 0.72, 0.62, 0.58, 1.0 });
                var sbuf: [48]u8 = undefined;
                const stxt = std.fmt.bufPrint(&sbuf, "Elev {d:.1} deg  |  Azim {d:.0} deg", .{ view.sun_elevation, @mod(view.sun_azimuth, 360.0) }) catch "";
                ui.text(sky_r.x + 10.0, sky_r.y + 10.0, stxt, 11.5, Colors.text_hi);
                ui.text(sky_r.x + 10.0, sky_r.y + 30.0, "Physical Atmosphere + Cascaded Shadows", 10.5, .{ 0.92, 0.94, 0.98, 0.85 });
                const sx = sky_r.x + 16.0 + (sky_r.w - 32.0) * std.math.clamp(@mod(view.sun_azimuth, 360.0) / 360.0, 0.0, 1.0);
                const sy = sky_r.y + sky_r.h - 10.0 - (sky_r.h - 22.0) * std.math.clamp(view.sun_elevation / 90.0, 0.0, 1.0);
                ui.dot(sx, sy, 5.5, Colors.white_btn);
                ui.dot(sx, sy, 3.0, Colors.accent);
                y += 70.0;

                var az = @mod(view.sun_azimuth, 360.0);
                if (ui.sliderFloat(widgets.hashId("s_az", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Azimuth", &az, 0.0, 360.0, "deg", false)) {
                    view.sun_azimuth = az;
                }
                y += 26.0;
                _ = ui.sliderFloat(widgets.hashId("s_el", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Elevation", &view.sun_elevation, 2.0, 88.0, "deg", false);
                y += 26.0;
                _ = ui.sliderFloat(widgets.hashId("s_sd", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Shadow Dist", &view.shadow_distance, 10.0, 200.0, "m", false);
                y += 30.0;
            }
        }

        // Component 3: Volume / Post-Process (Live bound to View exposure, EV100, RCAS, ToneMap)
        if (meta.components.volume and y + 110.0 < r.bottom()) {
            _ = ui.sectionHeader(widgets.hashId("sec_vol", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Volume (PostProcess)", &self.sec_volume, @tagName(view.tone_map));
            y += 28.0;
            if (self.sec_volume) {
                _ = ui.sliderFloat(widgets.hashId("s_ev", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "EV100", &view.ev100, 8.0, 18.0, "EV", true);
                y += 26.0;
                var auto_exp = view.exposure == .auto;
                if (ui.toggleSwitch(widgets.hashId("t_autoexp", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Auto Exposure", &auto_exp)) {
                    view.exposure = if (auto_exp) .auto else .manual;
                }
                y += 26.0;
                _ = ui.sliderFloat(widgets.hashId("s_ec", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Exp Comp", &view.exposure_compensation, -3.0, 3.0, "EV", false);
                y += 26.0;
                _ = ui.sliderFloat(widgets.hashId("s_rcas", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "RCAS Sharp", &view.sharpness, 0.0, 1.0, "x", false);
                y += 30.0;
            }
        }

        // Component 4: Camera (Live bound to View.camera)
        if (meta.components.camera and y + 60.0 < r.bottom()) {
            _ = ui.sectionHeader(widgets.hashId("sec_cam", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "Camera", &self.sec_camera, "Perspective");
            y += 28.0;
            if (self.sec_camera) {
                var fov_deg = std.math.radiansToDegrees(view.camera.fov);
                if (ui.sliderFloat(widgets.hashId("s_fov", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Field of View", &fov_deg, 20.0, 110.0, "deg", false)) {
                    view.camera.fov = std.math.degreesToRadians(fov_deg);
                }
                y += 30.0;
            }
        }

        // Component 5: MeshRenderer (Live bound to View.draw_lines)
        if (meta.components.mesh_renderer and y + 54.0 < r.bottom()) {
            _ = ui.sectionHeader(widgets.hashId("sec_mr", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "MeshRenderer", &self.sec_renderer, "PBR");
            y += 28.0;
            if (self.sec_renderer) {
                _ = ui.toggleSwitch(widgets.hashId("t_lines", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 22.0 }, "Debug Wireframe Lines", &view.draw_lines);
                y += 28.0;
            }
        }

        // Component 6: ZigBehaviour (Live bound to C-ABI ScriptHost DLL!)
        if (meta.components.zig_behaviour and y + 84.0 < r.bottom()) {
            _ = ui.sectionHeader(widgets.hashId("sec_scr", 0), .{ .x = body.x, .y = y, .w = body.w, .h = 24.0 }, "ZigBehaviour (Script)", &self.sec_script, if (snap.script_dll_loaded) "DLL" else "Static");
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

        // Live RenderGraph Quick Section at bottom of Inspector when room permits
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

        // Classic Unity "+ Add Component" button at bottom of Inspector!
        if (y + 30.0 <= r.bottom()) {
            if (ui.button(widgets.hashId("btn_add_comp", 0), .{ .x = body.x + 24.0, .y = y + 4.0, .w = body.w - 48.0, .h = 26.0 }, "Add Component", .plus, .secondary)) {
                if (self.editor_scene.attachNextComponent(sel)) |comp_name| {
                    self.console.pushFmt(.ok, "Attached {s} component to {s}", .{ comp_name, name });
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
