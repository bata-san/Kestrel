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
const clay_ui = @import("../clay_backend.zig");
const filesystem = @import("filesystem.zig");
const log_console = @import("log_console.zig");

const c = clay_ui.c;
const Colors = clay_ui.Colors;
const ClayContext = clay_ui.ClayContext;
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
    app_version: []const u8 = "0.1.0",
    update_status: u32 = 0,
    update_tag: []const u8 = "",
    update_progress: u32 = 0,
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

/// Unity-like Component-Based Game Engine Editor powered by:
/// - **Clay v0.14** declarative flexbox layout engine (zero heap allocations per frame)
/// - **Kestrel Custom Vulkan 2D SDF Render Pass** (`ui_sdf` + `ui_blur` + `ui_vector`)
/// - **IBM Plex Sans JP** TrueType font atlas + 32 NanoSVG/earcut Lucide icons
/// - **Sparse Archetype ECS** (`EngineRuntime`) + Jolt Physics + Live PBR MeshRenderer sync
pub const KestrelEditor = struct {
    blur_pipeline: rhi.Pipeline,
    sdf_pipeline: rhi.Pipeline,
    vector_pipeline: rhi.Pipeline,
    font: font_mod.FontAtlas,
    icon_cache: icons.IconCache,
    clay_ctx: ClayContext,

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

    step_requested: bool = false,
    reload_dll_requested: bool = false,
    update_requested: bool = false,
    restart_requested: bool = false,
    hub_requested: bool = false,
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
        const clay_ctx = try ClayContext.init(persistent, null);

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
        console.pushFmt(.ok, "Clay v0.14 + Vulkan 2D SDF Editor ready: scene='{s}', ECS={d} objs ({d} archetypes)", .{
            scene_label,
            rt.entityCount(),
            rt.archetypeCount(),
        });
        console.pushFmt(.info, "Assets={d} GUIDs | Sparse Archetype ECS + Jolt Physics + Live PBR Mesh Sync", .{
            rt.assets.count,
        });

        return .{
            .blur_pipeline = pipelines.get("ui_blur"),
            .sdf_pipeline = pipelines.get("ui_sdf"),
            .vector_pipeline = pipelines.get("ui_vector"),
            .font = font,
            .icon_cache = icon_cache,
            .clay_ctx = clay_ctx,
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
        const input: clay_ui.UiInput = .{
            .mouse_x = snap.mouse_x,
            .mouse_y = snap.mouse_y,
            .mouse_down = snap.mouse_down,
            .mouse_pressed = snap.mouse_pressed,
            .mouse_released = snap.mouse_released,
            .wheel_y = snap.wheel_y,
        };
        const dt: f32 = if (snap.fps > 1.0) @floatCast(1.0 / snap.fps) else (1.0 / 60.0);

        self.clay_ctx.bindFont(&self.font);
        self.clay_ctx.beginLayout(.{ w, h }, input, dt);

        // =====================================================================
        // Standard Game Engine Layout (Blender x shadcn Hybrid on Clay v0.14)
        // Left Hierarchy | Center Viewport + Bottom Dock | Right Inspector
        // =====================================================================
        self.clay_ctx.open(clay_ui.idStr("EditorRoot"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
        });

        // 1. Top Toolbar
        self.buildTopBar(snap);

        // 2. Main Workspace Row (Left Hierarchy + Center Viewport/Bottom | Right Inspector)
        self.clay_ctx.open(clay_ui.idStr("WorkspaceRow"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .padding = .{ .left = 3, .right = 3, .top = 3, .bottom = 3 },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });

        // 2A. Left + Center + Bottom Column
        self.clay_ctx.open(clay_ui.idStr("MainLeftCol"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
        });
        self.clay_ctx.open(clay_ui.idStr("UpperRow"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        self.buildHierarchy(w);
        self.clay_ctx.splitterV(clay_ui.idStr("SplitLeft"), &self.layout.left_w, 200.0, w * 0.30, false);
        self.buildViewportChrome(view, snap);
        self.clay_ctx.close(); // UpperRow

        self.clay_ctx.splitterH(clay_ui.idStr("SplitBottom"), &self.layout.bottom_h, 130.0, h * 0.45, true);
        self.buildBottomDock(view, graph, snap);
        self.clay_ctx.close(); // MainLeftCol

        // 2B. Right Splitter + Full-Height Inspector
        self.clay_ctx.splitterV(clay_ui.idStr("SplitRight"), &self.layout.right_w, 270.0, w * 0.35, true);
        self.buildRightDock(view, graph, snap);

        self.clay_ctx.close(); // WorkspaceRow

        // 3. Bottom Engine Status Bar (22px)
        self.buildStatusBar(snap);

        self.clay_ctx.close(); // EditorRoot

        // Push authoritative ECS Light / Volume / Camera components to the Vulkan renderer View
        self.runtime.syncToRendererView(view);

        // Emit Clay render commands directly into Kestrel's Vulkan 2D SDF + NanoSVG buffers
        var inst_count: usize = 0;
        var vec_v_count: usize = 0;
        var vec_i_count: usize = 0;
        self.clay_ctx.endLayoutAndEmit(
            dt,
            &self.font,
            &self.icon_cache,
            self.host_instances,
            &inst_count,
            self.host_vector_verts,
            &vec_v_count,
            self.host_vector_indices,
            &vec_i_count,
        );
        self.instance_count = @intCast(inst_count);
        self.vector_vertex_count = @intCast(vec_v_count);
        self.vector_index_count = @intCast(vec_i_count);
    }

    // =========================================================================
    // 1. Top Toolbar
    // =========================================================================
    fn buildTopBar(self: *KestrelEditor, snap: LiveSnapshot) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("TopBar"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(26) },
                .padding = clay_ui.padXY(12, 0),
                .childGap = 8,
                .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_LEFT), .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(Colors.bg_0),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .bottom = 1 } },
        });

        ui.text("KESTREL", 12, Colors.text_hi);
        const ver_label = ui.fmt("v{s}", .{snap.app_version});
        ui.text(ver_label, 10, Colors.text_lo);
        if (ui.button(clay_ui.idStr("BtnOpenHub"), "Hub", .layout, .ghost, null, 22)) {
            self.hub_requested = true;
        }
        ui.dividerV(20);

        // File / Edit buttons
        ui.open(null, .{
            .layout = .{ .childGap = 4, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) }, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
        });
        if (ui.button(clay_ui.idStr("BtnSave"), "Save", null, .secondary, null, 26)) {
            if (self.runtime.saveScene()) |bytes| {
                self.console.pushFmt(.ok, "Saved scene '{s}' ({d} bytes)", .{ self.runtime.scenePath(), bytes });
            } else |err| {
                self.console.pushFmt(.err, "Save failed: {s}", .{@errorName(err)});
            }
        }
        if (ui.button(clay_ui.idStr("BtnLoad"), "Load", null, .secondary, null, 26)) {
            if (self.runtime.loadScene()) |cnt| {
                self.console.pushFmt(.ok, "Loaded '{s}' ({d} GameObjects)", .{ self.runtime.scenePath(), cnt });
            } else |err| {
                self.console.pushFmt(.err, "Load failed: {s}", .{@errorName(err)});
            }
        }
        if (ui.button(clay_ui.idStr("BtnUndo"), "Undo", null, if (self.runtime.undo.canUndo()) .secondary else .ghost, null, 26)) {
            if (self.runtime.undoLast()) self.console.push(.info, "Undo applied");
        }
        if (ui.button(clay_ui.idStr("BtnRedo"), "Redo", null, if (self.runtime.undo.canRedo()) .secondary else .ghost, null, 26)) {
            if (self.runtime.redoLast()) self.console.push(.info, "Redo applied");
        }
        ui.close();

        ui.dividerV(20);

        // Transform Tools
        ui.open(null, .{
            .layout = .{ .childGap = 3, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) }, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
        });
        const tools = [_]struct { t: TransformTool, ic: icons.Icon }{
            .{ .t = .hand, .ic = .pointer },
            .{ .t = .move, .ic = .move },
            .{ .t = .rotate, .ic = .rotate },
            .{ .t = .scale, .ic = .scale },
        };
        for (tools, 0..) |item, i| {
            if (ui.iconButton(clay_ui.idIdx("Tool", @intCast(i)), item.ic, self.active_tool == item.t, 26)) {
                self.active_tool = item.t;
            }
        }
        if (ui.button(clay_ui.idStr("SpaceMode"), if (self.local_space) "Local" else "Global", null, .secondary, null, 26)) {
            self.local_space = !self.local_space;
        }
        if (ui.button(clay_ui.idStr("GridSnap"), "Snap", .magnet, if (self.grid_snap) .active else .secondary, null, 26)) {
            self.grid_snap = !self.grid_snap;
        }
        ui.close();

        ui.spacer();

        // Center Transport Pill (Play / Pause / Step / Reload DLL)
        ui.open(clay_ui.idStr("TransportPill"), .{
            .layout = .{
                .padding = clay_ui.padXY(4, 2),
                .childGap = 4,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(Colors.bg_1),
            .cornerRadius = clay_ui.radiusAll(7),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });
        const in_play = self.runtime.mode != .edit;
        if (ui.button(clay_ui.idStr("PlayBtn"), if (in_play) "Stop" else "Play", .play, if (in_play) .active else .primary, 68, 26)) {
            if (in_play) {
                self.runtime.exitPlayMode() catch {};
                self.console.push(.info, "Exited Play Mode (Edit-mode scene snapshot restored)");
            } else {
                self.runtime.enterPlayMode() catch {};
                self.console.pushFmt(.ok, "Entered Play Mode (Jolt Physics bodies={d})", .{self.runtime.physics_body_count});
            }
        }
        if (ui.iconButton(clay_ui.idStr("PauseBtn"), .pause, self.runtime.mode == .paused, 26)) {
            self.runtime.togglePause();
        }
        if (ui.iconButton(clay_ui.idStr("StepBtn"), .chevron_right, false, 26)) {
            self.step_requested = true;
        }
        if (ui.button(clay_ui.idStr("ReloadDll"), "Reload DLL", .refresh, .secondary, null, 26)) {
            self.reload_dll_requested = true;
            self.console.push(.info, "Requested kestrel_game.dll hot-reload");
        }
        ui.close();

        ui.spacer();

        // Auto-Update status button (zero per-frame allocations)
        if (snap.update_status == 3 and snap.update_tag.len != 0) {
            const upd_lbl = ui.fmt("Update {s}", .{snap.update_tag});
            if (ui.button(clay_ui.idStr("BtnAutoUpdate"), upd_lbl, .sparkles, .primary, null, 22)) {
                self.update_requested = true;
                self.console.pushFmt(.info, "Downloading Kestrel {s} (SHA-256 verified)...", .{snap.update_tag});
            }
        } else if (snap.update_status == 4) {
            const prog_lbl = ui.fmt("Updating {d}%", .{snap.update_progress});
            ui.badge(prog_lbl, Colors.amber_bg, Colors.amber);
        } else if (snap.update_status == 5) {
            const rst_lbl = ui.fmt("Restart {s}", .{snap.update_tag});
            if (ui.button(clay_ui.idStr("BtnAutoRestart"), rst_lbl, .refresh, .active, null, 22)) {
                self.restart_requested = true;
            }
        }

        // Right Mode Badge + Live GPU/CPU/VRAM Telemetry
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
        ui.badge(self.runtime.mode.label(), mode_bg, mode_fg);
        const tel = ui.fmt("{d:.0} fps  {d:.2} ms CPU  {d:.2} ms GPU  {d:.0} MB", .{
            snap.fps,
            snap.cpu_ms,
            snap.gpu_ms,
            snap.vram_mb,
        });
        ui.text(tel, 11, Colors.text_mid);

        ui.close(); // TopBar
    }

    // =========================================================================
    // 2. Left Dock: Unity Hierarchy (Clay Vertical Scroll Container)
    // =========================================================================
    fn buildHierarchy(self: *KestrelEditor, viewport_w: f32) void {
        const ui = &self.clay_ctx;
        const left_w = std.math.clamp(self.layout.left_w, 200.0, viewport_w * 0.30);

        ui.open(clay_ui.idStr("HierarchyDock"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingFixed(left_w), .height = clay_ui.sizingGrow(0, 0) },
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_1),
            .cornerRadius = clay_ui.radiusAll(1),
            .clip = .{ .horizontal = true, .vertical = true },
        });

        // Header Bar
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(20) },
                .padding = clay_ui.padXY(10, 0),
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(Colors.bg_0),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .bottom = 1 } },
        });
        ui.text("Hierarchy", 11, Colors.text_hi);
        ui.spacer();
        ui.text(ui.fmt("{d} obj", .{self.runtime.entityCount()}), 10, Colors.text_lo);
        ui.close();

        // Body
        ui.open(clay_ui.idStr("HierarchyBody"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .padding = clay_ui.padAll(8),
                .childGap = 6,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
        });

        // Action Buttons Row
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(24) },
                .childGap = 4,
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        if (ui.button(clay_ui.idStr("HierAdd"), "Create", .plus, .secondary, null, 24)) {
            const parent = if (!self.runtime.selected.isNone()) self.runtime.selected else self.runtime.root;
            if (self.runtime.createGameObject(parent, "GameObject", .{ .mesh_renderer = true })) |_| {
                self.console.push(.ok, "Created new ECS GameObject");
            } else |_| {}
        }
        if (ui.iconButton(clay_ui.idStr("HierDup"), .copy, false, 24)) {
            if (self.runtime.duplicateSelected()) |dup| {
                if (dup != null) self.console.push(.info, "Duplicated selected GameObject");
            } else |_| {}
        }
        if (ui.button(clay_ui.idStr("HierDel"), "", .trash, .danger, 24, 24)) {
            if (self.runtime.deleteSelected()) |deleted| {
                if (deleted) self.console.push(.warn, "Deleted selected GameObject");
            } else |_| {}
        }
        if (ui.button(clay_ui.idStr("HierPrefab"), "+ Prefab", null, .secondary, null, 24)) {
            if (self.runtime.instantiatePrefab(.physics_box, .{ 0.0, 5.0, 0.0 })) |_| {
                self.console.push(.ok, "Instantiated PhysicsBox prefab (Rigidbody + Collider)");
            } else |_| {}
        }
        ui.close();

        ui.searchField("Filter GameObjects...", clay_ui.sizingGrow(0, 0));

        // Scrollable Entity Tree
        ui.open(clay_ui.idStr("HierarchyScroll"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .childGap = 1,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .clip = .{ .vertical = true, .childOffset = c.Clay_GetScrollOffset() },
        });
        var rows: [64]runtime_mod.VisibleRow = undefined;
        const n_rows = self.runtime.collectVisibleRows(&rows);
        for (rows[0..n_rows], 0..) |row, idx| {
            const meta = self.runtime.scene.world.getMut(row.entity, components.GameObjectHeader) orelse continue;
            const name = self.runtime.scene.nameOf(row.entity) orelse "GameObject";
            const selected = row.entity.eql(self.runtime.selected);
            const right_tag: ?[]const u8 = if (row.depth == 0)
                "Scene"
            else
                ui.fmt("{d}c", .{meta.componentCount()});

            const act = ui.treeRow(
                clay_ui.idIdx("EcsRow", @intCast(idx)),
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
        }
        ui.close(); // HierarchyScroll
        ui.close(); // HierarchyBody
        ui.close(); // HierarchyDock
    }

    // =========================================================================
    // 3. Center Viewport Bar & Transparent 3D Cutout / 2D UI Board
    // =========================================================================
    fn buildViewportChrome(self: *KestrelEditor, view: *renderer.render_scene.View, snap: LiveSnapshot) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("ViewportCol"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
        });

        // Viewport Bar (Tabs + DebugView + FOV)
        ui.open(clay_ui.idStr("ViewportBar"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(20) },
                .padding = .{ .left = 6, .right = 8, .top = 0, .bottom = 0 },
                .childGap = 6,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(Colors.bg_0),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .bottom = 1 } },
        });

        const vp_tabs = [_][]const u8{ "Scene", "Game", "2D UI Board" };
        for (vp_tabs, 0..) |lbl, i| {
            const tid = clay_ui.idIdx("VpTab", @intCast(i));
            const is_act = self.viewport_tab == @as(u8, @intCast(i));
            const over = ui.hovered(tid);
            ui.open(tid, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingFit(0, 0), .height = clay_ui.sizingFixed(30) },
                    .padding = clay_ui.padXY(10, 0),
                    .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_CENTER), .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                },
                .backgroundColor = clay_ui.color(if (is_act) Colors.bg_1 else if (over) Colors.bg_2 else Colors.clear),
                .border = if (is_act) .{ .color = clay_ui.color(Colors.accent), .width = .{ .bottom = 2 } } else .{},
            });
            ui.text(lbl, 11, if (is_act or over) Colors.text_hi else Colors.text_lo);
            ui.close();
            if (ui.clicked(tid)) self.viewport_tab = @intCast(i);
        }

        ui.spacer();

        if (ui.button(clay_ui.idStr("VpDbg"), @tagName(view.debug_view), .eye, .secondary, null, 24)) {
            const all_views = std.enums.values(renderer.render_scene.DebugView);
            const next_val = (@intFromEnum(view.debug_view) + 1) % all_views.len;
            view.debug_view = @enumFromInt(next_val);
        }
        const fov_txt = ui.fmt("FOV {d:.0}", .{std.math.radiansToDegrees(view.camera.fov)});
        _ = ui.button(clay_ui.idStr("VpFov"), fov_txt, .camera, .ghost, null, 24);
        ui.close(); // ViewportBar

        // Viewport Body (transparent over live Vulkan 3D PBR scene when tab 0/1)
        if (self.viewport_tab == 2) {
            ui.open(clay_ui.idStr("UiBoardArea"), .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                    .padding = clay_ui.padAll(24),
                },
                .backgroundColor = clay_ui.color(Colors.bg_0),
            });
            ui.open(null, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingFixed(380), .height = clay_ui.sizingFit(0, 0) },
                    .padding = clay_ui.padAll(16),
                    .childGap = 8,
                    .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
                },
                .backgroundColor = clay_ui.color(Colors.bg_1),
                .cornerRadius = clay_ui.radiusAll(8),
                .border = .{ .color = clay_ui.color(Colors.border_hi), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
            });
            ui.open(null, .{ .layout = .{ .childGap = 8, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) }, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) } });
            ui.icon(.layout, 16, Colors.accent);
            ui.text("Infinite 2D Drop-Board & UI Canvas", 12, Colors.text_hi);
            ui.close();
            ui.text(ui.fmt("Board Roots: {d}   Dropped Assets: {d}", .{ self.doc.root_count, snap.dropped_files }), 11, Colors.text_mid);
            ui.text("Drop .svg / .png / .dds files directly onto window", 11, Colors.text_lo);
            ui.text("Clay v0.14 Flexbox + Vulkan 2D SDF + NanoSVG vectors", 11, Colors.text_lo);
            ui.close();
            ui.close();
        } else {
            ui.open(clay_ui.idStr("Viewport3D"), .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                    .padding = clay_ui.padAll(12),
                    .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
                },
            });

            // Top-right shadcn 3D Orientation Gizmo + Persp Pill
            ui.open(null, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                    .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                },
            });
            ui.spacer();
            ui.open(null, .{
                .layout = .{
                    .childGap = 6,
                    .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_CENTER), .y = @intCast(c.CLAY_ALIGN_Y_TOP) },
                    .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
                },
            });
            ui.open(null, .{
                .layout = .{ .sizing = .{ .width = clay_ui.sizingFixed(72), .height = clay_ui.sizingFixed(72) } },
                .custom = .{ .customData = ui.pushCustom(.{ .gizmo = {} }) },
            });
            ui.close();
            ui.badge("Persp", .{ 0.035, 0.035, 0.043, 0.82 }, Colors.text_mid);
            ui.close();
            ui.close();

            // Vertical flex spacer pushing selection pill to bottom-left
            ui.open(null, .{ .layout = .{ .sizing = .{ .width = clay_ui.sizingFixed(1), .height = clay_ui.sizingGrow(0, 0) } } });
            ui.close();

            // Bottom-left Live Selection & Engine Telemetry Pill (with backdrop vibrancy!)
            const sel_name = if (!self.runtime.selected.isNone())
                (self.runtime.scene.nameOf(self.runtime.selected) orelse "GameObject")
            else
                "None";
            const pill_txt = if (self.runtime.scene.world.get(self.runtime.selected, engine.scene.LocalTransform)) |lt|
                ui.fmt("{s}   ({d:.1}, {d:.1}, {d:.1})   Jolt: {d} bodies   Frame {d}", .{
                    sel_name,
                    lt.value.translation.x,
                    lt.value.translation.y,
                    lt.value.translation.z,
                    self.runtime.physics_body_count,
                    snap.frame_index,
                })
            else
                sel_name;

            ui.open(clay_ui.idStr("SelectionPill"), .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingFit(0, 0), .height = clay_ui.sizingFixed(26) },
                    .padding = clay_ui.padXY(10, 0),
                    .childGap = 8,
                    .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                    .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                },
                .backgroundColor = clay_ui.color(.{ 0.045, 0.047, 0.058, 0.84 }),
                .cornerRadius = clay_ui.radiusAll(6),
                .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
                .userData = ui.pushExtra(.{ .vibrancy_amount = 0.65 }),
            });
            ui.dot(7, if (self.runtime.mode == .play) Colors.emerald else Colors.accent);
            ui.text(pill_txt, 11, Colors.text_hi);
            ui.close();

            ui.close(); // Viewport3D
        }

        ui.close(); // ViewportCol
    }

    // =========================================================================
    // 4. Bottom Dock: Project / Console / Timeline / Engine & RG
    // =========================================================================
    fn buildBottomDock(
        self: *KestrelEditor,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("BottomDock"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(self.layout.bottom_h) },
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_1),
            .cornerRadius = clay_ui.radiusAll(1),
            .clip = .{ .horizontal = true, .vertical = true },
        });

        _ = ui.tabBar("BotTab", &.{ "Project", "Console", "Timeline", "Engine & RG" }, &self.bottom_tab);

        ui.open(clay_ui.idStr("BottomContent"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .padding = clay_ui.padXY(10, 8),
                .childGap = 6,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .clip = .{ .vertical = true, .childOffset = c.Clay_GetScrollOffset() },
        });
        switch (self.bottom_tab) {
            0 => self.buildProjectBrowser(),
            1 => self.buildConsole(),
            2 => self.buildTimeline(snap),
            else => self.buildEngineTable(view, graph, snap),
        }
        ui.close(); // BottomContent
        ui.close(); // BottomDock
    }

    fn buildProjectBrowser(self: *KestrelEditor) void {
        const ui = &self.clay_ctx;
        // 1. Professional Asset Browser Toolbar (Nav + Breadcrumb + Search + View Controls)
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(26) },
                .childGap = 6,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        if (ui.iconButton(clay_ui.idStr("FsUp"), .chevron_up, false, 22)) self.fs.navigateUp();
        if (ui.iconButton(clay_ui.idStr("FsRef"), .refresh, false, 22)) {
            self.fs.refresh();
            self.runtime.refreshAssets();
        }
        // Breadcrumb pill well
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingFit(0, 0), .height = clay_ui.sizingFixed(22) },
                .padding = clay_ui.padXY(8, 0),
                .childGap = 5,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(Colors.bg_0),
            .cornerRadius = clay_ui.radiusAll(4),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });
        ui.icon(.folder, 12, Colors.text_lo);
        ui.text(ui.fmt("Assets  /  {s}", .{self.fs.cwd()}), 11, Colors.text_hi);
        ui.text(ui.fmt("({d} GUIDs)", .{self.runtime.assets.count}), 10, Colors.text_lo);
        ui.close();

        ui.spacer();
        ui.searchField("Search assets...", clay_ui.sizingFixed(190));
        _ = ui.iconButton(clay_ui.idStr("FsGrid"), .grid, true, 22);
        _ = ui.iconButton(clay_ui.idStr("FsFilter"), .sliders, false, 22);
        ui.close();

        // 2. 2-Pane Split: Left Asset Catalog Tree | Right Thumbnail Card Grid
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .childGap = 8,
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });

        // Left Catalog Tree
        ui.open(clay_ui.idStr("AssetCatalog"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingFixed(172), .height = clay_ui.sizingGrow(0, 0) },
                .padding = .{ .left = 2, .right = 6, .top = 2, .bottom = 2 },
                .childGap = 1,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .right = 1 } },
            .clip = .{ .vertical = true },
        });
        const catalogs = [_]struct { label: []const u8, path: []const u8, depth: u32, ic: icons.Icon }{
            .{ .label = "All Assets", .path = "src", .depth = 0, .ic = .layers },
            .{ .label = "Engine ECS", .path = "src/engine", .depth = 1, .ic = .box },
            .{ .label = "UI & Clay", .path = "src/ui", .depth = 1, .ic = .layout },
            .{ .label = "Game Scripts", .path = "src/game", .depth = 1, .ic = .code },
            .{ .label = "Shaders (Slang)", .path = "shaders", .depth = 1, .ic = .sparkles },
            .{ .label = "Fonts & Media", .path = "assets/fonts", .depth = 1, .ic = .folder },
        };
        for (catalogs, 0..) |cat, i| {
            var dummy_exp = true;
            const act = ui.treeRow(
                clay_ui.idIdx("FsQuick", @intCast(i)),
                cat.depth,
                cat.depth == 0,
                &dummy_exp,
                std.mem.eql(u8, self.fs.cwd(), cat.path),
                cat.ic,
                if (std.mem.eql(u8, self.fs.cwd(), cat.path)) Colors.accent else Colors.text_mid,
                cat.label,
                null,
            );
            if (act == .clicked) self.fs.navigate(cat.path);
        }
        ui.close();

        // Right Visual Thumbnail Card Grid (5 cards per row, scrollable)
        ui.open(clay_ui.idStr("AssetGrid"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .childGap = 8,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .clip = .{ .vertical = true, .childOffset = c.Clay_GetScrollOffset() },
        });
        var idx: usize = 0;
        const per_row: usize = 5;
        while (idx < self.fs.entry_count) : (idx += per_row) {
            ui.open(null, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(94) },
                    .childGap = 8,
                    .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                },
            });
            for (0..per_row) |col| {
                const i = idx + col;
                if (i >= self.fs.entry_count) break;
                const entry = &self.fs.entries[i];
                const sel = if (self.fs.selected_idx) |si| si == i else false;
                const cid = clay_ui.idIdx("AssetCard", @intCast(i));
                const over = ui.hovered(cid);

                ui.open(cid, .{
                    .layout = .{
                        .sizing = .{ .width = clay_ui.sizingFixed(108), .height = clay_ui.sizingFixed(92) },
                        .padding = clay_ui.padAll(4),
                        .childGap = 4,
                        .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
                    },
                    .backgroundColor = clay_ui.color(if (sel) Colors.bg_4 else if (over) Colors.bg_3 else Colors.bg_2),
                    .cornerRadius = clay_ui.radiusAll(1),
                    .border = .{
                        .color = clay_ui.color(if (sel) Colors.accent else if (over) Colors.border_hi else Colors.border),
                        .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
                    },
                });
                // Preview Well
                ui.open(null, .{
                    .layout = .{
                        .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(62) },
                        .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_CENTER), .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                    },
                    .backgroundColor = clay_ui.color(Colors.bg_0),
                    .cornerRadius = clay_ui.radiusAll(3),
                });
                ui.icon(entry.icon(), 26, if (sel) Colors.accent else Colors.text_mid);
                ui.close();

                // Caption
                ui.open(null, .{
                    .layout = .{
                        .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(16) },
                        .padding = clay_ui.padXY(2, 0),
                        .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_CENTER), .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                    },
                    .clip = .{ .horizontal = true },
                });
                ui.text(entry.name(), 10, if (sel) Colors.text_hi else Colors.text_mid);
                ui.close();

                ui.close(); // AssetCard

                if (ui.clicked(cid)) {
                    if (entry.is_dir) {
                        self.fs.navigateInto(entry.name());
                        break;
                    } else {
                        self.fs.selected_idx = i;
                    }
                }
            }
            ui.close();
        }
        ui.close(); // AssetGrid
        ui.close(); // 2-Pane Split
    }

    fn buildConsole(self: *KestrelEditor) void {
        const ui = &self.clay_ctx;
        for (0..self.console.count) |i| {
            const e = self.console.get(i);
            ui.open(null, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(22) },
                    .childGap = 8,
                    .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                    .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                },
            });
            ui.badge(e.severity.tag(), e.severity.bg(), e.severity.fg());
            ui.text(e.message(), 11, Colors.text_hi);
            ui.close();
        }
    }

    fn buildTimeline(self: *KestrelEditor, snap: LiveSnapshot) void {
        const ui = &self.clay_ctx;
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(24) },
                .childGap = 8,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        ui.icon(.film, 14, Colors.accent);
        ui.text("Keyframe Timeline (ui.motion.Timeline)", 11, Colors.text_hi);
        ui.open(null, .{ .layout = .{ .sizing = .{ .width = clay_ui.sizingFixed(240), .height = clay_ui.sizingFixed(22) } } });
        _ = ui.sliderFloat(clay_ui.idStr("TlScrub"), "Playhead", &self.timeline_playhead, 0.0, 1.0, "s", false);
        ui.close();
        ui.close();

        const ph = @mod(self.timeline_playhead + @as(f32, @floatFromInt(snap.frame_index % 120)) * 0.002, 1.0);
        const tracks = [_]struct { name: []const u8, k0: f32, k1: f32, col: [4]f32 }{
            .{ .name = "Directional Light : Rotation", .k0 = 0.08, .k1 = 0.72, .col = Colors.amber },
            .{ .name = "Physics Sphere 0 : Rigidbody", .k0 = 0.12, .k1 = 0.64, .col = Colors.red },
            .{ .name = "Main Camera : FOV", .k0 = 0.18, .k1 = 0.58, .col = Colors.purple },
            .{ .name = "Game Manager : C-ABI Script", .k0 = 0.25, .k1 = 0.85, .col = Colors.emerald },
        };
        for (tracks) |tr| {
            ui.open(null, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(24) },
                    .padding = clay_ui.padXY(8, 0),
                    .childGap = 8,
                    .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                    .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                },
                .backgroundColor = clay_ui.color(Colors.bg_2),
                .cornerRadius = clay_ui.radiusAll(4),
            });
            ui.open(null, .{ .layout = .{ .sizing = .{ .width = clay_ui.sizingFixed(200), .height = clay_ui.sizingFixed(20) }, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) } } });
            ui.text(tr.name, 11, Colors.text_mid);
            ui.close();
            ui.open(null, .{
                .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(24) } },
                .custom = .{ .customData = ui.pushCustom(.{ .timeline_bar = .{ .k0 = tr.k0, .k1 = tr.k1, .playhead = ph, .color = tr.col } }) },
            });
            ui.close();
            ui.close();
        }
    }

    fn buildEngineTable(self: *KestrelEditor, view: *renderer.render_scene.View, graph: ?*renderer.FrameGraph, snap: LiveSnapshot) void {
        _ = view;
        _ = graph;
        const ui = &self.clay_ctx;
        const ecs_tag = ui.fmt("{d}o/{d}a", .{ self.runtime.entityCount(), self.runtime.archetypeCount() });
        const sync_tag = ui.fmt("{d} synced", .{self.runtime.synced_mesh_count});
        const clay_tag = ui.fmt("{d} cmds", .{self.clay_ctx.last_command_count});
        const phys_tag = ui.fmt("{d} bodies", .{self.runtime.physics_body_count});

        const rows = [_]struct { ic: icons.Icon, name: []const u8, status: []const u8 }{
            .{ .ic = .layout, .name = "Clay v0.14 Flexbox Layout -> Custom Vulkan 2D SDF Render Pass", .status = clay_tag },
            .{ .ic = .box, .name = "EngineRuntime (Sparse Archetype ECS + SoA Query + Undo/Redo + .kestrel)", .status = ecs_tag },
            .{ .ic = .layers, .name = "ECS MeshRenderer -> Vulkan PBR Placements (Live GPU Upload)", .status = sync_tag },
            .{ .ic = .box, .name = "Jolt Physics World (Query-Driven Rigidbody + Collider Sync)", .status = phys_tag },
            .{ .ic = .cpu, .name = "RenderGraph (Vulkan VRAM Aliasing + Async Compute + UI Vibrancy)", .status = if (snap.rg_aliasing) "Aliased" else "Unaliased" },
        };
        for (rows) |row| {
            ui.open(null, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(24) },
                    .padding = clay_ui.padXY(8, 0),
                    .childGap = 8,
                    .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                    .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                },
                .backgroundColor = clay_ui.color(Colors.bg_2),
                .cornerRadius = clay_ui.radiusAll(4),
            });
            ui.icon(row.ic, 14, Colors.text_mid);
            ui.text(row.name, 11, Colors.text_hi);
            ui.spacer();
            ui.badge(row.status, Colors.emerald_bg, Colors.emerald);
            ui.close();
        }
    }

    // =========================================================================
    // 5. Right Dock: Unity-style Full-Height Inspector (Clay Vertical Scroll)
    // =========================================================================
    fn buildRightDock(
        self: *KestrelEditor,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("RightDock"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingFixed(self.layout.right_w), .height = clay_ui.sizingGrow(0, 0) },
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_1),
            .cornerRadius = clay_ui.radiusAll(1),
            .clip = .{ .horizontal = true, .vertical = true },
        });

        _ = ui.tabBar("RightTab", &.{ "Inspector", "Lighting & RG" }, &self.right_tab);

        ui.open(clay_ui.idStr("InspectorScroll"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .padding = clay_ui.padAll(10),
                .childGap = 8,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .clip = .{ .vertical = true, .childOffset = c.Clay_GetScrollOffset() },
        });

        if (self.right_tab == 1) {
            self.buildRenderSettingsTab(view, graph, snap);
        } else {
            self.buildInspectorTab(view, graph, snap);
        }

        ui.close(); // InspectorScroll
        ui.close(); // RightDock
    }

    fn buildInspectorTab(
        self: *KestrelEditor,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        const ui = &self.clay_ctx;
        const sel = self.runtime.selected;
        if (sel.isNone() or !self.runtime.scene.isNode(sel)) {
            ui.text("Select a GameObject in Hierarchy to inspect.", 11, Colors.text_lo);
            return;
        }

        const meta = self.runtime.scene.world.getMut(sel, components.GameObjectHeader) orelse return;
        const name = self.runtime.scene.nameOf(sel) orelse "GameObject";

        // GameObject Header Card
        ui.open(clay_ui.idStr("GoHeaderCard"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .padding = clay_ui.padAll(10),
                .childGap = 6,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_2),
            .cornerRadius = clay_ui.radiusAll(6),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(20) },
                .childGap = 6,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        ui.icon(headerIcon(meta), 15, headerTint(meta));
        ui.text(name, 12, Colors.text_hi);
        ui.spacer();
        const old_active = meta.active;
        if (ui.toggleSwitch(clay_ui.idStr("GoActive"), "", &meta.active)) {
            self.runtime.undo.push(.{ .set_active = .{ .entity = sel, .before = old_active, .after = meta.active } });
        }
        ui.close();

        ui.open(null, .{
            .layout = .{ .childGap = 6, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) }, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
        });
        ui.text("Tag", 10, Colors.text_lo);
        ui.badge(meta.tag.label(), Colors.bg_3, Colors.text_mid);
        ui.text("Layer", 10, Colors.text_lo);
        ui.badge(meta.layer.label(), Colors.bg_3, Colors.text_mid);
        ui.close();
        ui.close(); // GoHeaderCard

        // 1. Transform
        _ = ui.sectionHeader(clay_ui.idStr("SecTr"), "Transform", &self.sec_transform, "ECS");
        if (self.sec_transform) {
            if (self.runtime.scene.world.get(sel, engine.scene.LocalTransform)) |lt| {
                var pos: [3]f32 = .{ lt.value.translation.x, lt.value.translation.y, lt.value.translation.z };
                var rot: [3]f32 = meta.euler_deg;
                var scl: [3]f32 = .{ lt.value.scale.x, lt.value.scale.y, lt.value.scale.z };
                var dirty = false;
                if (ui.vec3Row("Pos", "Position", &pos, 0.05)) dirty = true;
                if (ui.vec3Row("Rot", "Rotation", &rot, 0.5)) dirty = true;
                if (ui.vec3Row("Scl", "Scale", &scl, 0.02)) dirty = true;
                if (dirty) self.runtime.applyLocalTransform(sel, pos, rot, scl, true);
            }
        }

        // 2. Light Component
        if (meta.components.light) {
            if (self.runtime.scene.world.getMut(sel, components.LightComponent)) |light| {
                _ = ui.sectionHeader(clay_ui.idStr("SecLight"), "Light (Directional)", &self.sec_light, ui.fmt("{d:.0} deg", .{light.elevation_deg}));
                if (self.sec_light) {
                    // Custom Sky Gradient Card
                    ui.open(null, .{
                        .layout = .{
                            .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(58) },
                            .padding = clay_ui.padAll(10),
                            .childGap = 4,
                            .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
                        },
                        .custom = .{ .customData = ui.pushCustom(.{ .gradient = .{
                            .top = .{ 0.25, 0.50, 0.88, 1.0 },
                            .bottom = .{ 0.72, 0.62, 0.58, 1.0 },
                            .radius = 6.0,
                            .sun_azim_deg = light.azimuth_deg,
                            .sun_elev_deg = light.elevation_deg,
                        } }) },
                    });
                    ui.text(ui.fmt("Elev {d:.1} deg | Azim {d:.0} deg", .{ light.elevation_deg, @mod(light.azimuth_deg, 360.0) }), 11, Colors.text_hi);
                    ui.text("ECS LightComponent -> Vulkan Sun", 10, .{ 0.92, 0.94, 0.98, 0.85 });
                    ui.close();

                    _ = ui.sliderFloat(clay_ui.idStr("SlAz"), "Azimuth", &light.azimuth_deg, 0.0, 360.0, "deg", false);
                    _ = ui.sliderFloat(clay_ui.idStr("SlEl"), "Elevation", &light.elevation_deg, 2.0, 88.0, "deg", false);
                    _ = ui.sliderFloat(clay_ui.idStr("SlSd"), "Shadow Dist", &light.shadow_distance, 10.0, 200.0, "m", false);
                }
            }
        }

        // 3. PostProcessVolume
        if (meta.components.volume) {
            if (self.runtime.scene.world.getMut(sel, components.PostProcessVolume)) |vol| {
                _ = ui.sectionHeader(clay_ui.idStr("SecVol"), "Volume (PostProcess)", &self.sec_volume, @tagName(view.tone_map));
                if (self.sec_volume) {
                    _ = ui.sliderFloat(clay_ui.idStr("SlEv"), "EV100", &vol.ev100, 8.0, 18.0, "EV", true);
                    _ = ui.toggleSwitch(clay_ui.idStr("TgAutoExp"), "Auto Exposure", &vol.auto_exposure);
                    _ = ui.sliderFloat(clay_ui.idStr("SlEc"), "Exp Comp", &vol.exposure_compensation, -3.0, 3.0, "EV", false);
                    _ = ui.sliderFloat(clay_ui.idStr("SlRcas"), "RCAS Sharp", &vol.rcas_sharpness, 0.0, 1.0, "x", false);
                }
            }
        }

        // 4. Camera
        if (meta.components.camera) {
            if (self.runtime.scene.world.getMut(sel, components.CameraComponent)) |cam| {
                _ = ui.sectionHeader(clay_ui.idStr("SecCam"), "Camera", &self.sec_camera, if (cam.is_main) "Main" else "Sub");
                if (self.sec_camera) {
                    _ = ui.sliderFloat(clay_ui.idStr("SlFov"), "Field of View", &cam.fov_deg, 20.0, 110.0, "deg", false);
                }
            }
        }

        // 5. Rigidbody (Jolt)
        if (meta.components.rigidbody) {
            if (self.runtime.scene.world.getMut(sel, components.Rigidbody)) |rb| {
                _ = ui.sectionHeader(clay_ui.idStr("SecRb"), "Rigidbody (Jolt)", &self.sec_rigidbody, @tagName(rb.motion));
                if (self.sec_rigidbody) {
                    _ = ui.sliderFloat(clay_ui.idStr("SlMass"), "Mass", &rb.mass, 0.1, 50.0, "kg", false);
                    _ = ui.toggleSwitch(clay_ui.idStr("TgGrav"), "Use Gravity", &rb.use_gravity);
                }
            }
        }

        // 6. Collider (Jolt)
        if (meta.components.collider) {
            if (self.runtime.scene.world.getMut(sel, components.Collider)) |col| {
                _ = ui.sectionHeader(clay_ui.idStr("SecCol"), "Collider (Jolt)", &self.sec_collider, @tagName(col.shape));
                if (self.sec_collider) {
                    _ = ui.toggleSwitch(clay_ui.idStr("TgTrig"), "Is Trigger", &col.is_trigger);
                }
            }
        }

        // 7. MeshRenderer (Live Vulkan PBR Placement Binding)
        if (meta.components.mesh_renderer) {
            if (self.runtime.scene.world.getMut(sel, components.MeshRenderer)) |mr| {
                const pl_tag = if (mr.placement_index != components.invalid_placement)
                    ui.fmt("GPU #{d}", .{mr.placement_index})
                else
                    "Unbound";
                _ = ui.sectionHeader(clay_ui.idStr("SecMr"), "MeshRenderer (PBR)", &self.sec_renderer, pl_tag);
                if (self.sec_renderer) {
                    const btn_lbl = if (mr.placement_index != components.invalid_placement)
                        ui.fmt("GPU Placement: #{d} (Next)", .{mr.placement_index})
                    else
                        "GPU Placement: Unbound (Bind #0)";
                    if (ui.button(clay_ui.idStr("BtnBindPl"), btn_lbl, .layers, .secondary, null, 24)) {
                        if (mr.placement_index == components.invalid_placement) {
                            mr.placement_index = 0;
                        } else if (mr.placement_index >= 7) {
                            mr.placement_index = components.invalid_placement;
                        } else {
                            mr.placement_index += 1;
                        }
                    }
                    _ = ui.toggleSwitch(clay_ui.idStr("TgLines"), "Debug Wireframe Lines", &view.draw_lines);
                }
            }
        }

        // 8. ScriptComponent (C-ABI v2)
        if (meta.components.script) {
            _ = ui.sectionHeader(clay_ui.idStr("SecScr"), "ScriptComponent (C-ABI v2)", &self.sec_script, if (snap.script_dll_loaded) "DLL" else "Static");
            if (self.sec_script) {
                ui.open(null, .{ .layout = .{ .childGap = 6, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) }, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) } });
                ui.dot(8, if (snap.script_dll_loaded) Colors.emerald else Colors.amber);
                ui.text(if (snap.script_dll_loaded) "kestrel_game.dll (Hot-Reload)" else "Static fallback", 11, Colors.text_hi);
                ui.close();
                ui.text(ui.fmt("Fixed Ticks: {d}   Reloads: {d}", .{ snap.script_ticks, snap.script_reloads }), 10, Colors.text_mid);
                if (ui.button(clay_ui.idStr("BtnReloadComp"), "Hot-Reload DLL", .refresh, .secondary, null, 24)) {
                    self.reload_dll_requested = true;
                }
            }
        }

        // RenderGraph Quick Section
        _ = ui.sectionHeader(clay_ui.idStr("SecRgQ"), "RenderGraph (Live)", &self.sec_rg, ui.fmt("{d} hits", .{snap.rg_hits}));
        if (self.sec_rg) {
            var aliasing = snap.rg_aliasing;
            if (ui.toggleSwitch(clay_ui.idStr("TgAlias"), "VRAM Aliasing", &aliasing)) {
                if (graph) |g| g.graph.aliasing = aliasing;
            }
            var async_on = snap.rg_async != .off;
            if (ui.toggleSwitch(clay_ui.idStr("TgAsync"), "Async Compute", &async_on)) {
                if (graph) |g| g.graph.async_compute = if (async_on) .auto else .off;
            }
        }

        // Classic Unity "+ Add Component"
        if (ui.button(clay_ui.idStr("BtnAddComp"), "Add Component", .plus, .secondary, null, 26)) {
            if (self.runtime.attachNextComponent(sel)) |comp_name| {
                self.console.pushFmt(.ok, "Attached {s} to {s}", .{ comp_name, name });
            }
        }
    }

    fn buildRenderSettingsTab(
        self: *KestrelEditor,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        const ui = &self.clay_ctx;
        ui.text("RenderGraph & Pipeline Settings", 12, Colors.text_hi);

        var aliasing = snap.rg_aliasing;
        if (ui.toggleSwitch(clay_ui.idStr("RgAlias2"), "Transient VRAM Aliasing", &aliasing)) {
            if (graph) |g| g.graph.aliasing = aliasing;
        }
        var async_on = snap.rg_async != .off;
        if (ui.toggleSwitch(clay_ui.idStr("RgAsync2"), "Vulkan Async Compute", &async_on)) {
            if (graph) |g| g.graph.async_compute = if (async_on) .auto else .off;
        }

        ui.dividerH();
        ui.text(ui.fmt("Graph Cache: {d} hits / {d} misses", .{ snap.rg_hits, snap.rg_misses }), 11, Colors.text_mid);
        ui.text(ui.fmt("Upscaler: {s} ({s})", .{ @tagName(view.upscaler), @tagName(view.upscaler_quality) }), 11, Colors.text_mid);
        ui.text(ui.fmt("Ray Tracing Mode: {s}", .{@tagName(view.rt_mode)}), 11, Colors.text_mid);
        ui.text(ui.fmt("Clay Render Commands: {d}", .{self.clay_ctx.last_command_count}), 11, Colors.text_mid);
    }

    fn buildStatusBar(self: *KestrelEditor, snap: LiveSnapshot) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("StatusBar"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(22) },
                .padding = clay_ui.padXY(10, 0),
                .childGap = 12,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(Colors.bg_0),
            .border = .{ .color = clay_ui.color(Colors.bg_gutter), .width = .{ .top = 1 } },
        });
        ui.text("LMB: Select   MMB: Orbit   Shift+MMB: Pan   Wheel: Zoom", 10, Colors.text_lo);
        ui.spacer();
        ui.text(ui.fmt("Objects: {d} ({d} arch)  |  GPU Sync: {d}  |  Jolt: {d}  |  {d:.0} fps  |  VRAM: {d:.0} MB  |  Clay: {d}", .{
            self.runtime.entityCount(),
            self.runtime.archetypeCount(),
            self.runtime.synced_mesh_count,
            self.runtime.physics_body_count,
            snap.fps,
            snap.vram_mb,
            self.clay_ctx.last_command_count,
        }), 10, Colors.text_mid);
        ui.close();
    }

    // =========================================================================
    // RenderGraph Callback -> Kestrel Custom Vulkan 2D SDF Render Pass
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
