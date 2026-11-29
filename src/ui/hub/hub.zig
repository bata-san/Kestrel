//! Kestrel Hub — Unity Hub-inspired Project & Engine Version Manager.
//! Built with the exact Kestrel Studio visual language:
//! - Clay v0.14 declarative flexbox layout (zero heap allocations per frame)
//! - Kestrel Vulkan 2D SDF Render Pass (`ui_sdf` + `ui_blur` + `ui_vector`)
//! - IBM Plex Sans JP font atlas + NanoSVG/earcut Lucide icons
//! - Persistent `%LOCALAPPDATA%\KestrelHub\hub_state.json`, template scaffolding,
//!   drag-and-drop project/binary import, and SHA-256 verified GitHub Releases installer.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const renderer = @import("renderer");

const Arena = core.memory.Arena;
const model = @import("../model.zig");
const font_mod = @import("../font.zig");
const icons = @import("../icons.zig");
const render_pass = @import("../render_pass.zig");
const clay_ui = @import("../clay_backend.zig");
pub const store_mod = @import("store.zig");

const c = clay_ui.c;
const Colors = clay_ui.Colors;
const ClayContext = clay_ui.ClayContext;
const HubStore = store_mod.HubStore;
const TemplateKind = store_mod.TemplateKind;
const RtPreference = store_mod.RtPreference;
const UpscalerPreference = store_mod.UpscalerPreference;
const FixedStr = store_mod.FixedStr;

pub const max_instances: usize = 6144;
pub const max_vector_vertices: usize = 32768;
pub const max_vector_indices: usize = 65536;

pub const HubTab = enum(u8) {
    projects = 0,
    installs = 1,
    templates = 2,
    settings = 3,
};

pub const ProjectFilter = enum(u8) {
    all = 0,
    pinned = 1,
    pbr = 2,
    physics = 3,
    model = 4,
};

pub const StatusKind = enum(u8) {
    info = 0,
    ok = 1,
    warn = 2,
    err = 3,
};

pub const HubSnapshot = struct {
    fps: f64 = 0,
    gpu_name: []const u8 = "Vulkan GPU",
    app_version: []const u8 = "0.1.0",
    update_status: u32 = 0,
    update_tag: []const u8 = "",
    update_progress: u32 = 0,
    input: clay_ui.UiInput = .{},
};

pub const KestrelHub = struct {
    blur_pipeline: rhi.Pipeline,
    sdf_pipeline: rhi.Pipeline,
    vector_pipeline: rhi.Pipeline,
    font: font_mod.FontAtlas,
    icon_cache: icons.IconCache,
    clay_ctx: ClayContext,

    host_instances: []model.UiSdfInstance,
    instance_buffers: [rhi.frames_in_flight]rhi.Buffer,
    instance_buffer_bytes: u64,
    instance_count: u32 = 0,

    host_vector_verts: []model.VectorVertex,
    host_vector_indices: []u32,
    vector_vbs: [rhi.frames_in_flight]rhi.Buffer,
    vector_vb_bytes: u64,
    vector_ibs: [rhi.frames_in_flight]rhi.Buffer,
    vector_ib_bytes: u64,
    vector_vertex_count: u32 = 0,
    vector_index_count: u32 = 0,
    buffer_slot: usize = 0,

    store: HubStore,
    active_tab: HubTab = .projects,
    project_filter: ProjectFilter = .all,

    // Interactive drawers & zero-alloc input buffers
    show_new_project: bool = false,
    show_add_project: bool = false,
    show_locate_install: bool = false,

    search_buf: [128]u8 = @splat(0),
    search_len: usize = 0,

    new_proj_name: [96]u8 = @splat(0),
    new_proj_name_len: usize = 0,
    new_proj_dir: [384]u8 = @splat(0),
    new_proj_dir_len: usize = 0,
    new_proj_model: [384]u8 = @splat(0),
    new_proj_model_len: usize = 0,
    new_proj_template: TemplateKind = .pbr_studio,
    new_proj_rt: RtPreference = .auto,
    new_proj_upscaler: UpscalerPreference = .taa,
    new_proj_ver_idx: usize = 0,

    add_proj_path: [384]u8 = @splat(0),
    add_proj_path_len: usize = 0,

    locate_exe_path: [384]u8 = @splat(0),
    locate_exe_path_len: usize = 0,
    locate_exe_label: [48]u8 = @splat(0),
    locate_exe_label_len: usize = 0,

    settings_proj_dir: [384]u8 = @splat(0),
    settings_proj_dir_len: usize = 0,
    settings_repo: [128]u8 = @splat(0),
    settings_repo_len: usize = 0,

    // Live status feedback toast
    status_msg: FixedStr(192) = .{},
    status_kind: StatusKind = .info,

    // Signals consumed by `main.zig`
    update_requested: bool = false,
    restart_requested: bool = false,
    close_requested: bool = false,
    allow_network: bool = false,
    initial_fetch_started: bool = false,

    pub fn init(
        persistent: *Arena,
        scratch: *Arena,
        pipelines: renderer.ShaderPipelines.Handles,
        hub_home: ?[]const u8,
        app_version: []const u8,
        release_repo: []const u8,
        allow_network: bool,
    ) !KestrelHub {
        const font = try font_mod.FontAtlas.init(scratch);
        errdefer font.retire();

        const icon_cache = try icons.IconCache.init(persistent, scratch);
        const clay_ctx = try ClayContext.init(persistent, null);

        const host_instances = try persistent.allocSlice(model.UiSdfInstance, max_instances);
        const inst_buf_bytes: u64 = @intCast(max_instances * @sizeOf(model.UiSdfInstance));
        const host_vector_verts = try persistent.allocSlice(model.VectorVertex, max_vector_vertices);
        const host_vector_indices = try persistent.allocSlice(u32, max_vector_indices);
        const vb_size: u64 = @intCast(max_vector_vertices * @sizeOf(model.VectorVertex));
        const ib_size: u64 = @intCast(max_vector_indices * @sizeOf(u32));

        var inst_bufs: [rhi.frames_in_flight]rhi.Buffer = @splat(.none);
        var vector_vbs: [rhi.frames_in_flight]rhi.Buffer = @splat(.none);
        var vector_ibs: [rhi.frames_in_flight]rhi.Buffer = @splat(.none);
        errdefer {
            for (inst_bufs) |b| if (b.bits != rhi.Buffer.none.bits) rhi.destroyBuffer(b) catch {};
            for (vector_vbs) |b| if (b.bits != rhi.Buffer.none.bits) rhi.destroyBuffer(b) catch {};
            for (vector_ibs) |b| if (b.bits != rhi.Buffer.none.bits) rhi.destroyBuffer(b) catch {};
        }
        for (0..rhi.frames_in_flight) |slot| {
            inst_bufs[slot] = try rhi.createBuffer(.{
                .size = inst_buf_bytes,
                .usage = .{ .storage = true, .transfer_dst = true },
                .device_address = true,
                .name = "Hub UI SDF instances",
            });
            vector_vbs[slot] = try rhi.createBuffer(.{
                .size = vb_size,
                .usage = .{ .storage = true, .transfer_dst = true },
                .device_address = true,
                .name = "Hub UI vector vertices",
            });
            vector_ibs[slot] = try rhi.createBuffer(.{
                .size = ib_size,
                .usage = .{ .index = true, .storage = true, .transfer_dst = true },
                .name = "Hub UI vector indices",
            });
        }

        const store = HubStore.init(hub_home, app_version, release_repo);

        var hub: KestrelHub = .{
            .blur_pipeline = pipelines.get("ui_blur"),
            .sdf_pipeline = pipelines.get("ui_sdf"),
            .vector_pipeline = pipelines.get("ui_vector"),
            .font = font,
            .icon_cache = icon_cache,
            .clay_ctx = clay_ctx,
            .host_instances = host_instances,
            .instance_buffers = inst_bufs,
            .instance_buffer_bytes = inst_buf_bytes,
            .host_vector_verts = host_vector_verts,
            .host_vector_indices = host_vector_indices,
            .vector_vbs = vector_vbs,
            .vector_vb_bytes = vb_size,
            .vector_ibs = vector_ibs,
            .vector_ib_bytes = ib_size,
            .store = store,
            .allow_network = allow_network,
        };
        hub.syncFormDefaults();
        hub.setStatus(.info, "Ready — drag & drop a project folder or kestrel.exe to import");
        return hub;
    }

    pub fn retire(self: *KestrelHub) void {
        self.store.deinit();
        self.font.retire();
        for (self.instance_buffers) |b| rhi.destroyBuffer(b) catch {};
        for (self.vector_vbs) |b| rhi.destroyBuffer(b) catch {};
        for (self.vector_ibs) |b| rhi.destroyBuffer(b) catch {};
    }

    pub fn hook(self: *const KestrelHub) renderer.OverlayHook {
        return .{ .ctx = self, .add = addCallback };
    }

    pub fn hasFocusedInput(self: *const KestrelHub) bool {
        return self.clay_ctx.focused_id != 0;
    }

    /// Handle OS file/folder drag-and-drop onto the Kestrel Hub window.
    pub fn handleDroppedPath(self: *KestrelHub, path: []const u8) void {
        if (platform.file.isDirectory(path)) {
            if (self.store.addExistingProject(path)) |idx| {
                self.active_tab = .projects;
                self.setStatusFmt(.ok, "Imported project '{s}' from dropped folder", .{self.store.projects[idx].name.slice()});
            } else |err| {
                self.setStatusFmt(.err, "Failed to import folder ({s})", .{@errorName(err)});
            }
            return;
        }
        if (std.mem.endsWith(u8, path, ".exe") or std.mem.endsWith(u8, path, ".EXE")) {
            if (self.store.addLocalInstall(path, "")) |idx| {
                self.active_tab = .installs;
                self.setStatusFmt(.ok, "Registered engine binary '{s}'", .{self.store.installs[idx].tag.slice()});
            } else |err| {
                self.setStatusFmt(.err, "Failed to register binary ({s})", .{@errorName(err)});
            }
            return;
        }
        if (std.mem.endsWith(u8, path, ".glb") or std.mem.endsWith(u8, path, ".gltf") or std.mem.endsWith(u8, path, ".fbx")) {
            self.active_tab = .projects;
            self.openNewProjectDrawer(.model_viewer);
            setBuf(&self.new_proj_model, &self.new_proj_model_len, path);
            self.setStatusFmt(.ok, "Loaded 3D asset '{s}' into New Project form", .{store_mod.pathBasename(path)});
            return;
        }
        self.setStatus(.warn, "Drop a project folder, kestrel.exe binary, or .glb/.fbx model");
    }

    pub fn update(self: *KestrelHub, extent: rhi.Extent2D, snap: HubSnapshot) void {
        // Trigger initial background GitHub Releases fetch once on first interactive frame
        if (self.allow_network and self.store.settings.auto_check_releases and !self.initial_fetch_started) {
            self.initial_fetch_started = true;
            self.store.releases.startFetch(self.store.settings.release_repo.slice());
        }

        // Poll completed background release install (zero allocations)
        if (self.store.pollReleaseInstall()) |installed_tag| {
            self.setStatusFmt(.ok, "Installed Kestrel {s} (SHA-256 verified)", .{installed_tag});
        } else if (self.store.releases.currentState() == .install_failed and self.store.releases.last_error.len > 0) {
            self.setStatusFmt(.err, "Release install failed: {s}", .{self.store.releases.last_error.slice()});
            self.store.releases.state.store(@intFromEnum(store_mod.ReleaseTaskState.ready), .release);
        }

        const w: f32 = @floatFromInt(extent.width);
        const h: f32 = @floatFromInt(extent.height);
        const dt: f32 = if (snap.fps > 1.0) @floatCast(1.0 / snap.fps) else (1.0 / 60.0);

        self.clay_ctx.bindFont(&self.font);
        self.clay_ctx.beginLayout(.{ w, h }, snap.input, dt);

        self.clay_ctx.open(clay_ui.idStr("HubRoot"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_1),
        });

        self.buildTopBar(snap);

        // Main horizontal body: Left Sidebar | Right Content Area
        self.clay_ctx.open(clay_ui.idStr("HubBody"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        self.buildSidebar(snap);
        self.buildMainContent(snap);
        self.clay_ctx.close(); // HubBody

        self.buildStatusBar(snap);
        self.clay_ctx.close(); // HubRoot

        // Blur text input when user clicks outside all text inputs
        if (snap.input.mouse_pressed and !self.clay_ctx.focus_claimed_this_frame) {
            self.clay_ctx.focused_id = 0;
        }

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
        self.buffer_slot = (self.buffer_slot + 1) % rhi.frames_in_flight;
    }

    // =========================================================================
    // 1. Top Studio Chrome Bar (Matches KestrelEditor TopBar)
    // =========================================================================
    fn buildTopBar(self: *KestrelHub, snap: HubSnapshot) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("HubTopBar"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(34) },
                .padding = clay_ui.padXY(14, 0),
                .childGap = 10,
                .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_LEFT), .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(Colors.bg_0),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .bottom = 1 } },
        });

        ui.icon(.aperture, 15, Colors.accent_mid);
        ui.text("KESTREL HUB", 12, Colors.text_hi);
        ui.badge(ui.fmt("v{s}", .{snap.app_version}), Colors.bg_2, Colors.text_mid);
        ui.dividerV(18);

        const tab_title = switch (self.active_tab) {
            .projects => "Projects",
            .installs => "Engine Installs & Releases",
            .templates => "Studio Templates",
            .settings => "Hub Preferences",
        };
        ui.text(tab_title, 11, Colors.text_mid);

        ui.spacer();

        // Self-update button / status badge
        if (snap.update_status == 3 and snap.update_tag.len > 0) {
            if (ui.button(clay_ui.idStr("HubSelfUpdate"), ui.fmt("Update Hub {s}", .{snap.update_tag}), .sparkles, .primary, null, 24)) {
                self.update_requested = true;
                self.setStatusFmt(.info, "Downloading Kestrel {s} (SHA-256 verified)...", .{snap.update_tag});
            }
        } else if (snap.update_status == 4) {
            ui.badge(ui.fmt("Updating {d}%", .{snap.update_progress}), Colors.amber_bg, Colors.amber);
        } else if (snap.update_status == 5) {
            if (ui.button(clay_ui.idStr("HubSelfRestart"), ui.fmt("Restart {s}", .{snap.update_tag}), .refresh, .active, null, 24)) {
                self.restart_requested = true;
            }
        }

        if (ui.button(clay_ui.idStr("TopRefreshRel"), "Sync Releases", .refresh, .secondary, null, 24)) {
            self.triggerReleaseRefresh();
        }
        if (self.active_tab != .projects) {
            if (ui.button(clay_ui.idStr("TopNewProj"), "New Project", .plus, .primary, null, 24)) {
                self.active_tab = .projects;
                self.openNewProjectDrawer(self.new_proj_template);
            }
        }

        ui.close();
    }

    // =========================================================================
    // 2. Left Navigation Sidebar (Unity Hub layout × Kestrel Charcoal Tokens)
    // =========================================================================
    fn buildSidebar(self: *KestrelHub, snap: HubSnapshot) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("HubSidebar"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingFixed(218), .height = clay_ui.sizingGrow(0, 0) },
                .padding = .{ .left = 10, .right = 10, .top = 12, .bottom = 12 },
                .childGap = 6,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_0),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .right = 1 } },
        });

        ui.text("WORKSPACE", 10, Colors.text_lo);

        self.sidebarNavItem(.projects, "Projects", .layers, ui.fmt("{d}", .{self.store.project_count}));
        self.sidebarNavItem(.installs, "Installs", .cpu, ui.fmt("{d}", .{self.store.install_count}));
        self.sidebarNavItem(.templates, "Templates", .sparkles, "4");
        self.sidebarNavItem(.settings, "Settings", .sliders, "");

        // Spacer pushes bottom system card down
        ui.open(null, .{ .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) } } });
        ui.close();

        // Active Engine & System Info Card
        ui.open(clay_ui.idStr("SidebarEngineCard"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .padding = clay_ui.padAll(10),
                .childGap = 6,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_1),
            .cornerRadius = clay_ui.radiusAll(4),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });

        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .childGap = 6,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        ui.dot(7, Colors.emerald);
        ui.text("DEFAULT ENGINE", 10, Colors.text_lo);
        ui.spacer();
        ui.text(self.store.defaultVersionTag(), 10, Colors.emerald);
        ui.close();

        ui.text(snap.gpu_name, 10, Colors.text_mid);
        ui.dividerH();

        if (ui.button(clay_ui.idStr("BtnLaunchDefault"), "Launch Studio", .play, .secondary, null, 24)) {
            if (self.store.install_count > 0) {
                var def_idx: usize = 0;
                for (self.store.installs[0..self.store.install_count], 0..) |inst, i| {
                    if (inst.is_default) {
                        def_idx = i;
                        break;
                    }
                }
                if (self.store.launchStandaloneInstall(def_idx)) {
                    self.setStatusFmt(.ok, "Launched Kestrel Studio ({s})", .{self.store.installs[def_idx].tag.slice()});
                    if (self.store.settings.close_hub_on_launch) self.close_requested = true;
                } else |err| {
                    self.setStatusFmt(.err, "Launch failed: {s}", .{@errorName(err)});
                }
            } else {
                self.setStatus(.warn, "No engine binary registered yet");
            }
        }
        if (ui.button(clay_ui.idStr("BtnOpenHubDir"), "Hub Data Folder", .folder, .ghost, null, 22)) {
            platform.process.openInExplorer(self.store.hub_home.slice()) catch {
                self.setStatus(.err, "Could not open Hub data folder");
            };
        }

        ui.close(); // SidebarEngineCard
        ui.close(); // HubSidebar
    }

    fn sidebarNavItem(self: *KestrelHub, tab: HubTab, label: []const u8, ic: icons.Icon, count_badge: []const u8) void {
        const ui = &self.clay_ctx;
        const nid = clay_ui.idIdx("HubNav", @intFromEnum(tab));
        const active = self.active_tab == tab;
        const over = ui.hovered(nid);

        ui.open(nid, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(32) },
                .padding = .{ .left = 8, .right = 10, .top = 0, .bottom = 0 },
                .childGap = 8,
                .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_LEFT), .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(if (active) Colors.bg_2 else if (over) Colors.bg_1 else Colors.clear),
            .cornerRadius = clay_ui.radiusAll(3),
            .border = if (active) .{
                .color = clay_ui.color(Colors.border),
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
            } else .{},
        });

        // Left accent pill bar for active nav item
        ui.open(null, .{
            .layout = .{ .sizing = .{ .width = clay_ui.sizingFixed(3), .height = clay_ui.sizingFixed(16) } },
            .backgroundColor = clay_ui.color(if (active) Colors.accent_mid else Colors.clear),
            .cornerRadius = clay_ui.radiusAll(1.5),
        });
        ui.close();

        ui.icon(ic, 14, if (active) Colors.text_hi else if (over) Colors.text_hi else Colors.text_mid);
        ui.text(label, 12, if (active or over) Colors.text_hi else Colors.text_mid);
        ui.spacer();
        if (count_badge.len > 0) {
            ui.badge(count_badge, if (active) Colors.accent_dim else Colors.bg_2, if (active) Colors.text_hi else Colors.text_mid);
        }
        ui.close();

        if (ui.clicked(nid)) {
            self.active_tab = tab;
        }
    }

    // =========================================================================
    // 3. Main Workspace Switcher
    // =========================================================================
    fn buildMainContent(self: *KestrelHub, snap: HubSnapshot) void {
        _ = snap;
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("HubMainScroll"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) },
                .padding = clay_ui.padAll(18),
                .childGap = 12,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_1),
            .clip = .{ .vertical = true, .childOffset = c.Clay_GetScrollOffset() },
        });

        switch (self.active_tab) {
            .projects => self.buildProjectsTab(),
            .installs => self.buildInstallsTab(),
            .templates => self.buildTemplatesTab(),
            .settings => self.buildSettingsTab(),
        }

        ui.close();
    }

    // =========================================================================
    // 3A. Projects Tab
    // =========================================================================
    fn buildProjectsTab(self: *KestrelHub) void {
        const ui = &self.clay_ctx;

        // Header & Search Toolbar
        ui.open(clay_ui.idStr("ProjHeaderRow"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(30) },
                .childGap = 8,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        _ = ui.textInput(
            clay_ui.idStr("ProjSearchInput"),
            &self.search_buf,
            &self.search_len,
            "Search projects by name or path...",
            .search,
            clay_ui.sizingFixed(280),
            28,
        );

        const filters = [_]struct { f: ProjectFilter, lbl: []const u8 }{
            .{ .f = .all, .lbl = "All" },
            .{ .f = .pinned, .lbl = "Pinned" },
            .{ .f = .pbr, .lbl = "PBR" },
            .{ .f = .physics, .lbl = "Physics" },
            .{ .f = .model, .lbl = "Model" },
        };
        for (filters, 0..) |item, i| {
            if (ui.button(
                clay_ui.idIdx("ProjFilter", @intCast(i)),
                item.lbl,
                null,
                if (self.project_filter == item.f) .active else .secondary,
                null,
                26,
            )) {
                self.project_filter = item.f;
            }
        }

        ui.spacer();
        if (ui.button(clay_ui.idStr("BtnAddExisting"), "Add from Disk", .folder, .secondary, null, 28)) {
            self.show_add_project = !self.show_add_project;
            if (self.show_add_project) self.show_new_project = false;
        }
        if (ui.button(clay_ui.idStr("BtnNewProjMain"), "New Project", .plus, .primary, null, 28)) {
            if (self.show_new_project) {
                self.show_new_project = false;
            } else {
                self.openNewProjectDrawer(self.new_proj_template);
            }
        }
        ui.close();

        // Inline New Project Drawer
        if (self.show_new_project) {
            self.buildNewProjectDrawer();
        }

        // Inline Import Existing Folder Drawer
        if (self.show_add_project) {
            self.buildAddProjectDrawer();
        }

        // Active Release Download progress banner (visible from any tab if downloading!)
        self.buildActiveInstallBanner();

        // Project Table Header
        if (self.store.project_count > 0) {
            ui.open(null, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(22) },
                    .padding = clay_ui.padXY(14, 0),
                    .childGap = 10,
                    .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                    .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                },
            });
            ui.text("PROJECT", 10, Colors.text_lo);
            ui.spacer();
            ui.text("ENGINE / RENDER", 10, Colors.text_lo);
            ui.open(null, .{ .layout = .{ .sizing = .{ .width = clay_ui.sizingFixed(176), .height = clay_ui.sizingFixed(1) } } });
            ui.close();
            ui.close();
        }

        // Render pinned projects first, then unpinned
        var visible_count: usize = 0;
        for ([2]bool{ true, false }) |want_pinned| {
            var idx: usize = 0;
            while (idx < self.store.project_count) : (idx += 1) {
                if (self.store.projects[idx].pinned != want_pinned) continue;
                if (!self.matchesFilter(&self.store.projects[idx])) continue;
                visible_count += 1;
                if (self.buildProjectRow(idx)) {
                    // Project removed; break to avoid index shift issues this frame
                    break;
                }
            }
        }

        if (visible_count == 0) {
            self.buildEmptyProjectsCard();
        }
    }

    fn buildNewProjectDrawer(self: *KestrelHub) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("NewProjDrawer"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .padding = clay_ui.padAll(14),
                .childGap = 10,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_2),
            .cornerRadius = clay_ui.radiusAll(4),
            .border = .{ .color = clay_ui.color(Colors.accent), .width = .{ .left = 1, .right = 1, .top = 2, .bottom = 1 } },
        });

        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .childGap = 8,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        ui.icon(.sparkles, 14, Colors.accent_mid);
        ui.text("Create New Kestrel Project", 13, Colors.text_hi);
        ui.spacer();
        if (ui.iconButton(clay_ui.idStr("CloseNewProj"), .close, false, 22)) {
            self.show_new_project = false;
        }
        ui.close();

        // Template Pills Row
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .childGap = 6,
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        const templates = [_]TemplateKind{ .pbr_studio, .physics_sandbox, .compute_graph, .model_viewer };
        for (templates, 0..) |tpl, i| {
            const active = self.new_proj_template == tpl;
            if (ui.button(
                clay_ui.idIdx("NewTplBtn", @intCast(i)),
                tpl.displayName(),
                templateIcon(tpl),
                if (active) .primary else .secondary,
                null,
                26,
            )) {
                self.new_proj_template = tpl;
            }
        }
        ui.close();

        // Name & Location Row
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .childGap = 10,
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        ui.open(null, .{
            .layout = .{ .sizing = .{ .width = clay_ui.sizingFixed(240), .height = clay_ui.sizingFit(0, 0) }, .childGap = 4, .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM) },
        });
        ui.text("Project Name", 10, Colors.text_mid);
        _ = ui.textInput(clay_ui.idStr("NewProjName"), &self.new_proj_name, &self.new_proj_name_len, "MyKestrelGame", .box, clay_ui.sizingGrow(0, 0), 28);
        ui.close();

        ui.open(null, .{
            .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) }, .childGap = 4, .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM) },
        });
        ui.text("Parent Location", 10, Colors.text_mid);
        _ = ui.textInput(clay_ui.idStr("NewProjDir"), &self.new_proj_dir, &self.new_proj_dir_len, "C:\\Users\\...\\KestrelProjects", .folder, clay_ui.sizingGrow(0, 0), 28);
        ui.close();
        ui.close();

        // Optional 3D Model Path when Model Viewer template is selected
        if (self.new_proj_template == .model_viewer) {
            ui.open(null, .{
                .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) }, .childGap = 4, .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM) },
            });
            ui.text("3D Asset Path (.glb / .gltf / .fbx — optional, or drag & drop)", 10, Colors.text_mid);
            _ = ui.textInput(clay_ui.idStr("NewProjModel"), &self.new_proj_model, &self.new_proj_model_len, "E:\\KestrelAssets\\Bistro_v5_2\\BistroExterior.fbx", .file, clay_ui.sizingGrow(0, 0), 28);
            ui.close();
        }

        // Engine Version + RT Mode + Upscaler + Action Buttons Row
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .childGap = 8,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        const sel_ver = self.selectedNewProjectVersion();
        if (ui.button(clay_ui.idStr("NewProjVerBtn"), ui.fmt("Engine: {s}", .{sel_ver}), .cpu, .secondary, null, 26)) {
            if (self.store.install_count > 0) {
                self.new_proj_ver_idx = (self.new_proj_ver_idx + 1) % self.store.install_count;
            }
        }
        if (ui.button(clay_ui.idStr("NewProjRtBtn"), ui.fmt("RT: {s}", .{self.new_proj_rt.displayName()}), .sun, .secondary, null, 26)) {
            self.new_proj_rt = self.new_proj_rt.next();
        }
        if (ui.button(clay_ui.idStr("NewProjUpBtn"), ui.fmt("Upscaler: {s}", .{self.new_proj_upscaler.displayName()}), .sliders, .secondary, null, 26)) {
            self.new_proj_upscaler = self.new_proj_upscaler.next();
        }

        ui.spacer();
        if (ui.button(clay_ui.idStr("BtnCancelNewProj"), "Cancel", null, .ghost, null, 28)) {
            self.show_new_project = false;
        }
        if (ui.button(clay_ui.idStr("BtnCreateOnly"), "Create", .check, .secondary, null, 28)) {
            self.submitNewProject(false);
        }
        if (ui.button(clay_ui.idStr("BtnCreateOpen"), "Create & Open", .play, .primary, null, 28)) {
            self.submitNewProject(true);
        }
        ui.close();

        ui.close(); // NewProjDrawer
    }

    fn buildAddProjectDrawer(self: *KestrelHub) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("AddProjDrawer"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .padding = clay_ui.padAll(12),
                .childGap = 8,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_2),
            .cornerRadius = clay_ui.radiusAll(4),
            .border = .{ .color = clay_ui.color(Colors.border_hi), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });
        ui.text("Add Existing Project Folder (or drag & drop any folder onto this window)", 11, Colors.text_hi);
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .childGap = 8,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        const inp = ui.textInput(clay_ui.idStr("AddProjPath"), &self.add_proj_path, &self.add_proj_path_len, "Paste folder path (Ctrl+V supported)...", .folder, clay_ui.sizingGrow(0, 0), 28);
        if (ui.button(clay_ui.idStr("BtnImportProj"), "Import", .plus, .primary, null, 28) or inp.submitted) {
            if (self.store.addExistingProject(self.add_proj_path[0..self.add_proj_path_len])) |idx| {
                self.setStatusFmt(.ok, "Added project '{s}'", .{self.store.projects[idx].name.slice()});
                self.add_proj_path_len = 0;
                self.show_add_project = false;
            } else |err| {
                self.setStatusFmt(.err, "Import failed: {s}", .{@errorName(err)});
            }
        }
        if (ui.button(clay_ui.idStr("BtnCancelImport"), "Cancel", null, .ghost, null, 28)) {
            self.show_add_project = false;
        }
        ui.close();
        ui.close();
    }

    fn buildProjectRow(self: *KestrelHub, idx: usize) bool {
        const ui = &self.clay_ctx;
        const proj = &self.store.projects[idx];
        const row_id = clay_ui.idIdx("ProjRow", @intCast(idx));
        const over = ui.hovered(row_id);
        const dir_ok = platform.file.isDirectory(proj.path.slice());

        ui.open(row_id, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(58) },
                .padding = .{ .left = 10, .right = 12, .top = 8, .bottom = 8 },
                .childGap = 10,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(if (over) Colors.bg_3 else Colors.bg_2),
            .cornerRadius = clay_ui.radiusAll(4),
            .border = .{
                .color = clay_ui.color(if (over) Colors.border_hi else Colors.border),
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
            },
        });

        // Pinned accent strip
        ui.open(null, .{
            .layout = .{ .sizing = .{ .width = clay_ui.sizingFixed(3), .height = clay_ui.sizingFixed(34) } },
            .backgroundColor = clay_ui.color(if (proj.pinned) Colors.amber else templateTint(proj.template)),
            .cornerRadius = clay_ui.radiusAll(1.5),
        });
        ui.close();

        // Template icon tile
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingFixed(34), .height = clay_ui.sizingFixed(34) },
                .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_CENTER), .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
            },
            .backgroundColor = clay_ui.color(Colors.bg_0),
            .cornerRadius = clay_ui.radiusAll(4),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });
        ui.icon(templateIcon(proj.template), 16, templateTint(proj.template));
        ui.close();

        // Project Name + Path column
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(160, 0), .height = clay_ui.sizingFit(0, 0) },
                .childGap = 3,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .clip = .{ .horizontal = true },
        });
        ui.open(null, .{
            .layout = .{ .childGap = 6, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) }, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
        });
        ui.text(proj.name.slice(), 13, Colors.text_hi);
        ui.badge(proj.template.shortBadge(), Colors.bg_0, templateTint(proj.template));
        if (!dir_ok) {
            ui.badge("MISSING", Colors.red_bg, Colors.red);
        }
        ui.close();
        ui.text(proj.path.slice(), 10, Colors.text_lo);
        ui.close();

        // Engine version & RT mode quick toggles
        if (ui.button(clay_ui.idIdx("ProjVer", @intCast(idx)), proj.engine_version.slice(), .cpu, .secondary, null, 24)) {
            self.store.cycleProjectVersion(idx);
            self.setStatusFmt(.info, "Switched '{s}' to engine {s}", .{ proj.name.slice(), proj.engine_version.slice() });
        }
        if (ui.button(clay_ui.idIdx("ProjRt", @intCast(idx)), proj.rt_mode.displayName(), null, .secondary, null, 24)) {
            self.store.cycleProjectRtMode(idx);
        }

        // Actions
        if (ui.iconButton(clay_ui.idIdx("ProjPin", @intCast(idx)), .sparkles, proj.pinned, 26)) {
            self.store.togglePin(idx);
        }
        if (ui.button(clay_ui.idIdx("ProjOpen", @intCast(idx)), "Open", .play, .primary, 72, 26)) {
            if (self.store.launchProject(idx, true)) {
                self.setStatusFmt(.ok, "Launched '{s}' with Kestrel {s}", .{ proj.name.slice(), proj.engine_version.slice() });
                if (self.store.settings.close_hub_on_launch) self.close_requested = true;
            } else |err| {
                self.setStatusFmt(.err, "Launch failed: {s}", .{@errorName(err)});
            }
        }
        if (ui.iconButton(clay_ui.idIdx("ProjDir", @intCast(idx)), .folder, false, 26)) {
            platform.process.openInExplorer(proj.path.slice()) catch {
                self.setStatus(.err, "Could not open folder in Explorer");
            };
        }
        if (ui.iconButton(clay_ui.idIdx("ProjTerm", @intCast(idx)), .terminal, false, 26)) {
            platform.process.openTerminalAt(proj.path.slice()) catch {
                self.setStatus(.err, "Could not open terminal");
            };
        }
        if (ui.iconButton(clay_ui.idIdx("ProjDup", @intCast(idx)), .copy, false, 26)) {
            if (self.store.duplicateProject(idx)) |new_idx| {
                self.setStatusFmt(.ok, "Duplicated project as '{s}'", .{self.store.projects[new_idx].name.slice()});
            } else |err| {
                self.setStatusFmt(.err, "Duplicate failed: {s}", .{@errorName(err)});
            }
        }
        var removed = false;
        if (ui.button(clay_ui.idIdx("ProjRm", @intCast(idx)), "", .trash, .danger, 26, 26)) {
            var removed_name: FixedStr(96) = proj.name;
            self.store.removeProject(idx);
            self.setStatusFmt(.warn, "Removed '{s}' from Hub list (files preserved on disk)", .{removed_name.slice()});
            removed = true;
        }

        ui.close();
        return removed;
    }

    fn buildEmptyProjectsCard(self: *KestrelHub) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("EmptyProjectsCard"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(210) },
                .padding = clay_ui.padAll(24),
                .childGap = 10,
                .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_CENTER), .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_2),
            .cornerRadius = clay_ui.radiusAll(6),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });
        ui.icon(.layers, 28, Colors.accent_mid);
        ui.text(if (self.store.project_count == 0) "No Kestrel Projects Yet" else "No Projects Match Filter", 14, Colors.text_hi);
        ui.text("Create a new studio project from a template or drag & drop an existing project folder onto this window.", 11, Colors.text_mid);
        ui.open(null, .{
            .layout = .{ .childGap = 8, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
        });
        if (ui.button(clay_ui.idStr("EmptyNewPbr"), "New 3D PBR Studio", .sparkles, .primary, null, 28)) {
            self.openNewProjectDrawer(.pbr_studio);
        }
        if (ui.button(clay_ui.idStr("EmptyNewPhys"), "New Physics Sandbox", .box, .secondary, null, 28)) {
            self.openNewProjectDrawer(.physics_sandbox);
        }
        if (ui.button(clay_ui.idStr("EmptyAddDir"), "Add Existing Folder", .folder, .secondary, null, 28)) {
            self.show_add_project = true;
        }
        ui.close();
        ui.close();
    }

    // =========================================================================
    // 3B. Installs & Official GitHub Releases Tab
    // =========================================================================
    fn buildInstallsTab(self: *KestrelHub) void {
        const ui = &self.clay_ctx;

        self.buildActiveInstallBanner();

        // Section 1: Installed Engine Versions
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(28) },
                .childGap = 8,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        ui.icon(.cpu, 14, Colors.emerald);
        ui.text("Installed Engine Versions", 13, Colors.text_hi);
        ui.badge(ui.fmt("{d} installed", .{self.store.install_count}), Colors.bg_2, Colors.text_mid);
        ui.spacer();
        if (ui.button(clay_ui.idStr("BtnLocateExe"), "Locate Local Binary", .folder, .secondary, null, 26)) {
            self.show_locate_install = !self.show_locate_install;
        }
        ui.close();

        if (self.show_locate_install) {
            ui.open(clay_ui.idStr("LocateExeDrawer"), .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                    .padding = clay_ui.padAll(12),
                    .childGap = 8,
                    .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
                },
                .backgroundColor = clay_ui.color(Colors.bg_2),
                .cornerRadius = clay_ui.radiusAll(4),
                .border = .{ .color = clay_ui.color(Colors.border_hi), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
            });
            ui.text("Register Local kestrel.exe (or drag & drop a .exe onto this window)", 11, Colors.text_hi);
            ui.open(null, .{
                .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) }, .childGap = 8, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
            });
            _ = ui.textInput(clay_ui.idStr("LocateLabel"), &self.locate_exe_label, &self.locate_exe_label_len, "Label (e.g. dev-local)", .code, clay_ui.sizingFixed(160), 28);
            const path_res = ui.textInput(clay_ui.idStr("LocatePath"), &self.locate_exe_path, &self.locate_exe_path_len, "Full path to kestrel.exe...", .file, clay_ui.sizingGrow(0, 0), 28);
            if (ui.button(clay_ui.idStr("BtnAddExe"), "Register", .plus, .primary, null, 28) or path_res.submitted) {
                if (self.store.addLocalInstall(
                    self.locate_exe_path[0..self.locate_exe_path_len],
                    self.locate_exe_label[0..self.locate_exe_label_len],
                )) |idx| {
                    self.setStatusFmt(.ok, "Registered engine '{s}'", .{self.store.installs[idx].tag.slice()});
                    self.locate_exe_path_len = 0;
                    self.locate_exe_label_len = 0;
                    self.show_locate_install = false;
                } else |err| {
                    self.setStatusFmt(.err, "Could not register binary: {s}", .{@errorName(err)});
                }
            }
            ui.close();
            ui.close();
        }

        var idx: usize = 0;
        while (idx < self.store.install_count) : (idx += 1) {
            const inst = &self.store.installs[idx];
            const rid = clay_ui.idIdx("InstRow", @intCast(idx));
            const over = ui.hovered(rid);
            const mb = @as(f64, @floatFromInt(inst.size_bytes)) / (1024.0 * 1024.0);

            ui.open(rid, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(54) },
                    .padding = clay_ui.padXY(12, 8),
                    .childGap = 10,
                    .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                    .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                },
                .backgroundColor = clay_ui.color(if (over) Colors.bg_3 else Colors.bg_2),
                .cornerRadius = clay_ui.radiusAll(4),
                .border = .{ .color = clay_ui.color(if (inst.is_default) Colors.emerald else Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
            });

            ui.icon(.cpu, 16, if (inst.is_default) Colors.emerald else Colors.accent_mid);
            ui.open(null, .{
                .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(160, 0), .height = clay_ui.sizingFit(0, 0) }, .childGap = 3, .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM) },
                .clip = .{ .horizontal = true },
            });
            ui.open(null, .{
                .layout = .{ .childGap = 6, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) }, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
            });
            ui.text(ui.fmt("Kestrel {s}", .{inst.tag.slice()}), 13, Colors.text_hi);
            if (inst.is_default) ui.badge("DEFAULT", Colors.emerald_bg, Colors.emerald);
            if (inst.sha256_verified) ui.badge("SHA-256", Colors.bg_0, Colors.cyan);
            ui.badge(if (inst.source == .github) "GITHUB" else "LOCAL", Colors.bg_0, Colors.text_mid);
            if (inst.size_bytes > 0) ui.text(ui.fmt("{d:.1} MB", .{mb}), 10, Colors.text_lo);
            ui.close();
            ui.text(inst.exe_path.slice(), 10, Colors.text_lo);
            ui.close();

            if (!inst.is_default) {
                if (ui.button(clay_ui.idIdx("InstDef", @intCast(idx)), "Set Default", .check, .secondary, null, 24)) {
                    self.store.setDefaultInstall(idx);
                    self.setStatusFmt(.ok, "Default engine set to {s}", .{inst.tag.slice()});
                }
            }
            if (ui.button(clay_ui.idIdx("InstRun", @intCast(idx)), "Launch", .play, .secondary, null, 24)) {
                if (self.store.launchStandaloneInstall(idx)) {
                    self.setStatusFmt(.ok, "Launched Kestrel {s}", .{inst.tag.slice()});
                } else |err| {
                    self.setStatusFmt(.err, "Launch failed: {s}", .{@errorName(err)});
                }
            }
            if (ui.iconButton(clay_ui.idIdx("InstDir", @intCast(idx)), .folder, false, 24)) {
                if (store_mod.parentDir(inst.exe_path.slice())) |pdir| {
                    platform.process.openInExplorer(pdir) catch {};
                }
            }
            if (self.store.install_count > 1) {
                if (ui.button(clay_ui.idIdx("InstRm", @intCast(idx)), "", .trash, .danger, 24, 24)) {
                    var rm_tag = inst.tag;
                    self.store.removeInstall(idx, inst.source == .github);
                    self.setStatusFmt(.warn, "Removed engine install {s}", .{rm_tag.slice()});
                    break;
                }
            }
            ui.close();
        }

        ui.dividerH();

        // Section 2: Official GitHub Releases Browser
        const rel_state = self.store.releases.currentState();
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(28) },
                .childGap = 8,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        ui.icon(.globe, 14, Colors.cyan);
        ui.text(ui.fmt("Official GitHub Releases ({s})", .{self.store.settings.release_repo.slice()}), 13, Colors.text_hi);
        switch (rel_state) {
            .fetching => ui.badge("FETCHING...", Colors.amber_bg, Colors.amber),
            .ready => ui.badge(ui.fmt("{d} releases", .{self.store.releases.release_count}), Colors.emerald_bg, Colors.emerald),
            .fetch_failed => ui.badge(if (self.store.releases.last_error.len > 0) self.store.releases.last_error.slice() else "OFFLINE", Colors.red_bg, Colors.red),
            .installing => ui.badge(ui.fmt("INSTALLING {d}%", .{self.store.releases.progressPercent()}), Colors.amber_bg, Colors.amber),
            else => ui.badge("NOT SYNCED", Colors.bg_2, Colors.text_lo),
        }
        ui.spacer();
        if (ui.button(clay_ui.idStr("BtnRefreshReleases"), "Refresh", .refresh, .secondary, null, 24)) {
            self.triggerReleaseRefresh();
        }
        ui.close();

        if (self.store.releases.release_count == 0) {
            ui.open(null, .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(72) },
                    .padding = clay_ui.padAll(14),
                    .childAlignment = .{ .x = @intCast(c.CLAY_ALIGN_X_CENTER), .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                    .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
                },
                .backgroundColor = clay_ui.color(Colors.bg_2),
                .cornerRadius = clay_ui.radiusAll(4),
                .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
            });
            ui.text(if (rel_state == .fetching) "Querying GitHub Releases API..." else "No remote releases loaded yet — click Refresh to fetch official Kestrel releases.", 11, Colors.text_mid);
            ui.close();
        } else {
            for (self.store.releases.releases[0..self.store.releases.release_count], 0..) |rel, i| {
                const already = self.store.isTagInstalled(rel.tag.slice());
                const can_dl = rel.exe_url.len > 0 and rel.checksums_url.len > 0;
                const is_this_installing = rel_state == .installing and self.store.releases.target_release.tag.eql(rel.tag.slice());
                const mb = @as(f64, @floatFromInt(rel.exe_size)) / (1024.0 * 1024.0);

                ui.open(clay_ui.idIdx("RemoteRel", @intCast(i)), .{
                    .layout = .{
                        .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(50) },
                        .padding = clay_ui.padXY(12, 8),
                        .childGap = 10,
                        .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                        .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                    },
                    .backgroundColor = clay_ui.color(Colors.bg_2),
                    .cornerRadius = clay_ui.radiusAll(4),
                    .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
                });

                ui.icon(.sparkles, 14, if (i == 0) Colors.accent_mid else Colors.text_lo);
                ui.text(rel.tag.slice(), 13, Colors.text_hi);
                if (i == 0 and !rel.prerelease) ui.badge("LATEST", Colors.accent_dim, Colors.text_hi);
                if (rel.prerelease) ui.badge("PRE-RELEASE", Colors.amber_bg, Colors.amber);
                if (rel.published_date.len > 0) ui.text(rel.published_date.slice(), 10, Colors.text_lo);
                if (rel.exe_size > 0) ui.text(ui.fmt("{d:.1} MB", .{mb}), 10, Colors.text_mid);
                ui.spacer();

                if (is_this_installing) {
                    ui.badge(ui.fmt("Downloading {d}%", .{self.store.releases.progressPercent()}), Colors.amber_bg, Colors.amber);
                } else if (already) {
                    ui.badge("Installed", Colors.emerald_bg, Colors.emerald);
                } else if (!can_dl) {
                    ui.badge("No Win64 Asset", Colors.bg_0, Colors.text_lo);
                } else {
                    if (ui.button(clay_ui.idIdx("RelInstall", @intCast(i)), "Install", .plus, .primary, 84, 26)) {
                        if (!self.store.releases.isBusy()) {
                            self.store.releases.startInstall(self.store.hub_home.slice(), rel);
                            self.setStatusFmt(.info, "Downloading Kestrel {s} (SHA-256 verified)...", .{rel.tag.slice()});
                        }
                    }
                }
                ui.close();
            }
        }
    }

    fn buildActiveInstallBanner(self: *KestrelHub) void {
        if (self.store.releases.currentState() != .installing) return;
        const ui = &self.clay_ctx;
        const pct = self.store.releases.progressPercent();
        ui.open(clay_ui.idStr("InstallProgressBanner"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .padding = clay_ui.padAll(12),
                .childGap = 6,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_2),
            .cornerRadius = clay_ui.radiusAll(4),
            .border = .{ .color = clay_ui.color(Colors.amber), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });
        ui.open(null, .{
            .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) }, .childGap = 8, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
        });
        ui.dot(7, Colors.amber);
        ui.text(ui.fmt("Installing Kestrel {s} from GitHub Releases (verifying SHA-256)...", .{self.store.releases.target_release.tag.slice()}), 11, Colors.text_hi);
        ui.spacer();
        ui.text(ui.fmt("{d}%", .{pct}), 11, Colors.amber);
        ui.close();
        ui.progressBar(@as(f32, @floatFromInt(pct)) / 100.0, Colors.accent_mid, 6);
        ui.close();
    }

    // =========================================================================
    // 3C. Templates Gallery Tab (2x2 Studio Cards)
    // =========================================================================
    fn buildTemplatesTab(self: *KestrelHub) void {
        const ui = &self.clay_ctx;
        ui.text("Choose a Kestrel Studio starter template to scaffold a ready-to-run project.", 11, Colors.text_mid);

        const rows = [2][2]TemplateKind{
            .{ .pbr_studio, .physics_sandbox },
            .{ .compute_graph, .model_viewer },
        };
        for (rows, 0..) |pair, r_idx| {
            ui.open(clay_ui.idIdx("TplRow", @intCast(r_idx)), .{
                .layout = .{
                    .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                    .childGap = 12,
                    .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
                },
            });
            for (pair) |tpl| {
                self.buildTemplateCard(tpl);
            }
            ui.close();
        }
    }

    fn buildTemplateCard(self: *KestrelHub, tpl: TemplateKind) void {
        const ui = &self.clay_ctx;
        const cid = clay_ui.idIdx("TplCard", @intFromEnum(tpl));
        const over = ui.hovered(cid);

        ui.open(cid, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(186) },
                .padding = clay_ui.padAll(14),
                .childGap = 8,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_2),
            .cornerRadius = clay_ui.radiusAll(5),
            .border = .{ .color = clay_ui.color(if (over) Colors.accent_mid else Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });

        // Header banner with subtle gradient
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(42) },
                .padding = clay_ui.padXY(10, 0),
                .childGap = 10,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .custom = .{ .customData = ui.pushCustom(.{ .gradient = .{
                .top = Colors.bg_3,
                .bottom = Colors.bg_0,
                .radius = 4,
            } }) },
        });
        ui.icon(templateIcon(tpl), 18, templateTint(tpl));
        ui.text(tpl.displayName(), 13, Colors.text_hi);
        ui.spacer();
        ui.badge(tpl.shortBadge(), Colors.bg_0, templateTint(tpl));
        ui.close();

        // Description (wrapped cleanly)
        ui.open(null, .{
            .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingGrow(0, 0) } },
        });
        c.Clay__OpenTextElement(clay_ui.clayStr(tpl.description()), .{
            .userData = null,
            .textColor = clay_ui.color(Colors.text_mid),
            .fontId = 0,
            .fontSize = 11,
            .letterSpacing = 0,
            .lineHeight = 16,
            .wrapMode = @intCast(c.CLAY_TEXT_WRAP_WORDS),
            .textAlignment = @intCast(c.CLAY_TEXT_ALIGN_LEFT),
        });
        ui.close();

        // Footer actions
        ui.open(null, .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(26) },
                .childGap = 6,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
        });
        ui.badge(ui.fmt("scene: {s}", .{tpl.sceneArg()}), Colors.bg_0, Colors.text_lo);
        ui.spacer();
        if (ui.button(clay_ui.idIdx("UseTplBtn", @intFromEnum(tpl)), "Use Template", .plus, .primary, null, 26)) {
            self.active_tab = .projects;
            self.openNewProjectDrawer(tpl);
        }
        ui.close();

        ui.close();
    }

    // =========================================================================
    // 3D. Settings Tab
    // =========================================================================
    fn buildSettingsTab(self: *KestrelHub) void {
        const ui = &self.clay_ctx;

        ui.open(clay_ui.idStr("SettingsCard"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) },
                .padding = clay_ui.padAll(16),
                .childGap = 12,
                .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM),
            },
            .backgroundColor = clay_ui.color(Colors.bg_2),
            .cornerRadius = clay_ui.radiusAll(5),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 } },
        });

        ui.text("General & Storage", 13, Colors.text_hi);

        ui.open(null, .{ .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) }, .childGap = 4, .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM) } });
        ui.text("Default Projects Directory", 10, Colors.text_mid);
        ui.open(null, .{ .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) }, .childGap = 8, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) } });
        _ = ui.textInput(clay_ui.idStr("SetProjDir"), &self.settings_proj_dir, &self.settings_proj_dir_len, "C:\\Users\\...\\KestrelProjects", .folder, clay_ui.sizingGrow(0, 0), 28);
        if (ui.button(clay_ui.idStr("SetOpenProjDir"), "Open", .folder, .secondary, null, 28)) {
            platform.process.openInExplorer(self.settings_proj_dir[0..self.settings_proj_dir_len]) catch {};
        }
        ui.close();
        ui.close();

        ui.open(null, .{ .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) }, .childGap = 4, .layoutDirection = @intCast(c.CLAY_TOP_TO_BOTTOM) } });
        ui.text("GitHub Releases Repository (owner/repo)", 10, Colors.text_mid);
        _ = ui.textInput(clay_ui.idStr("SetRepo"), &self.settings_repo, &self.settings_repo_len, "bata-san/Kestrel", .globe, clay_ui.sizingFixed(320), 28);
        ui.close();

        ui.dividerH();
        ui.text("Default Launch Options", 13, Colors.text_hi);

        ui.open(null, .{
            .layout = .{ .childGap = 8, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) }, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
        });
        ui.text("Ray Tracing Mode:", 11, Colors.text_mid);
        for ([_]RtPreference{ .auto, .rtx, .gtx }, 0..) |m, i| {
            if (ui.button(clay_ui.idIdx("SetRt", @intCast(i)), m.displayName(), null, if (self.store.settings.default_rt_mode == m) .primary else .secondary, null, 24)) {
                self.store.settings.default_rt_mode = m;
            }
        }
        ui.dividerV(18);
        ui.text("Upscaler:", 11, Colors.text_mid);
        for ([_]UpscalerPreference{ .taa, .dlaa, .off }, 0..) |u, i| {
            if (ui.button(clay_ui.idIdx("SetUp", @intCast(i)), u.displayName(), null, if (self.store.settings.default_upscaler == u) .primary else .secondary, null, 24)) {
                self.store.settings.default_upscaler = u;
            }
        }
        ui.close();

        _ = ui.toggleSwitch(clay_ui.idStr("SetAutoRel"), "Automatically sync GitHub Releases on Hub startup", &self.store.settings.auto_check_releases);
        _ = ui.toggleSwitch(clay_ui.idStr("SetCloseLaunch"), "Close Kestrel Hub automatically after opening a project", &self.store.settings.close_hub_on_launch);

        ui.dividerH();
        ui.open(null, .{
            .layout = .{ .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFit(0, 0) }, .childGap = 8, .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) }, .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT) },
        });
        ui.text(ui.fmt("Hub State: {s}", .{self.store.state_path.slice()}), 10, Colors.text_lo);
        ui.spacer();
        if (ui.button(clay_ui.idStr("BtnSaveSettings"), "Save Preferences", .check, .primary, null, 28)) {
            self.store.settings.default_projects_dir.set(self.settings_proj_dir[0..self.settings_proj_dir_len]);
            self.store.settings.release_repo.set(self.settings_repo[0..self.settings_repo_len]);
            setBuf(&self.new_proj_dir, &self.new_proj_dir_len, self.store.settings.default_projects_dir.slice());
            self.store.save() catch {};
            self.setStatus(.ok, "Saved Hub preferences");
        }
        ui.close();

        ui.close();
    }

    // =========================================================================
    // 4. Bottom Studio Status Bar (Exact Match to KestrelEditor StatusBar)
    // =========================================================================
    fn buildStatusBar(self: *KestrelHub, snap: HubSnapshot) void {
        const ui = &self.clay_ctx;
        ui.open(clay_ui.idStr("HubStatusBar"), .{
            .layout = .{
                .sizing = .{ .width = clay_ui.sizingGrow(0, 0), .height = clay_ui.sizingFixed(24) },
                .padding = clay_ui.padXY(12, 0),
                .childGap = 8,
                .childAlignment = .{ .y = @intCast(c.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(c.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = clay_ui.color(Colors.bg_0),
            .border = .{ .color = clay_ui.color(Colors.border), .width = .{ .top = 1 } },
        });

        const dot_col = switch (self.status_kind) {
            .info => Colors.accent_mid,
            .ok => Colors.emerald,
            .warn => Colors.amber,
            .err => Colors.red,
        };
        ui.dot(6, dot_col);
        ui.text(self.status_msg.slice(), 10, Colors.text_mid);
        ui.spacer();
        ui.text(ui.fmt("Projects: {d}  |  Installs: {d}  |  Default: {s}  |  {d:.0} fps  |  Clay: {d}", .{
            self.store.project_count,
            self.store.install_count,
            self.store.defaultVersionTag(),
            snap.fps,
            self.clay_ctx.last_command_count,
        }), 10, Colors.text_lo);
        ui.close();
    }

    // =========================================================================
    // Helpers
    // =========================================================================
    fn syncFormDefaults(self: *KestrelHub) void {
        setBuf(&self.new_proj_name, &self.new_proj_name_len, "MyKestrelProject");
        setBuf(&self.new_proj_dir, &self.new_proj_dir_len, self.store.settings.default_projects_dir.slice());
        setBuf(&self.settings_proj_dir, &self.settings_proj_dir_len, self.store.settings.default_projects_dir.slice());
        setBuf(&self.settings_repo, &self.settings_repo_len, self.store.settings.release_repo.slice());
        self.new_proj_rt = self.store.settings.default_rt_mode;
        self.new_proj_upscaler = self.store.settings.default_upscaler;
    }

    fn openNewProjectDrawer(self: *KestrelHub, tpl: TemplateKind) void {
        self.show_new_project = true;
        self.show_add_project = false;
        self.new_proj_template = tpl;
        self.new_proj_rt = self.store.settings.default_rt_mode;
        self.new_proj_upscaler = self.store.settings.default_upscaler;
        setBuf(&self.new_proj_dir, &self.new_proj_dir_len, self.store.settings.default_projects_dir.slice());
        if (self.new_proj_name_len == 0) {
            setBuf(&self.new_proj_name, &self.new_proj_name_len, "MyKestrelProject");
        }
    }

    fn selectedNewProjectVersion(self: *const KestrelHub) []const u8 {
        if (self.store.install_count > 0) {
            const idx = self.new_proj_ver_idx % self.store.install_count;
            return self.store.installs[idx].tag.slice();
        }
        return self.store.defaultVersionTag();
    }

    fn submitNewProject(self: *KestrelHub, launch_after: bool) void {
        const res = self.store.createProject(
            self.new_proj_name[0..self.new_proj_name_len],
            self.new_proj_dir[0..self.new_proj_dir_len],
            self.new_proj_template,
            self.selectedNewProjectVersion(),
            self.new_proj_rt,
            self.new_proj_upscaler,
            self.new_proj_model[0..self.new_proj_model_len],
        );
        if (res) |idx| {
            self.show_new_project = false;
            const pname = self.store.projects[idx].name.slice();
            if (launch_after) {
                if (self.store.launchProject(idx, true)) {
                    self.setStatusFmt(.ok, "Created & launched '{s}'", .{pname});
                    if (self.store.settings.close_hub_on_launch) self.close_requested = true;
                } else |err| {
                    self.setStatusFmt(.warn, "Created '{s}', but launch failed ({s})", .{ pname, @errorName(err) });
                }
            } else {
                self.setStatusFmt(.ok, "Created project '{s}'", .{pname});
            }
        } else |err| {
            self.setStatusFmt(.err, "Could not create project ({s})", .{@errorName(err)});
        }
    }

    fn triggerReleaseRefresh(self: *KestrelHub) void {
        if (!self.allow_network) {
            self.setStatus(.warn, "Network sync disabled in headless/offline mode");
            return;
        }
        if (self.store.releases.isBusy()) return;
        self.store.releases.startFetch(self.store.settings.release_repo.slice());
        self.setStatusFmt(.info, "Syncing GitHub Releases from {s}...", .{self.store.settings.release_repo.slice()});
    }

    fn matchesFilter(self: *const KestrelHub, proj: *const store_mod.ProjectEntry) bool {
        switch (self.project_filter) {
            .all => {},
            .pinned => if (!proj.pinned) return false,
            .pbr => if (proj.template != .pbr_studio) return false,
            .physics => if (proj.template != .physics_sandbox) return false,
            .model => if (proj.template != .model_viewer) return false,
        }
        const q = std.mem.trim(u8, self.search_buf[0..self.search_len], " \t");
        if (q.len == 0) return true;
        return containsIgnoreCase(proj.name.slice(), q) or containsIgnoreCase(proj.path.slice(), q);
    }

    fn setStatus(self: *KestrelHub, kind: StatusKind, msg: []const u8) void {
        self.status_kind = kind;
        self.status_msg.set(msg);
    }

    fn setStatusFmt(self: *KestrelHub, kind: StatusKind, comptime fmt_str: []const u8, args: anytype) void {
        self.status_kind = kind;
        var tmp: [192]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, fmt_str, args) catch return;
        self.status_msg.set(s);
    }

    // =========================================================================
    // RenderGraph Callback -> Kestrel Vulkan 2D SDF Render Pass
    // =========================================================================
    fn addCallback(ctx: *const anyopaque, builder: *rg.Builder, extent: rhi.Extent2D, output: rg.Resource) anyerror!void {
        const self: *const KestrelHub = @ptrCast(@alignCast(ctx));
        const slot = self.buffer_slot;
        const inst_res = try builder.import(.{ .buffer = .{
            .size = self.instance_buffer_bytes,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "Hub UI SDF instances",
        } }, .{ .buffer = self.instance_buffers[slot] }, .after(.graphics_storage_read));

        const vb_res = try builder.import(.{ .buffer = .{
            .size = self.vector_vb_bytes,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "Hub UI vector vertices",
        } }, .{ .buffer = self.vector_vbs[slot] }, .after(.graphics_storage_read));

        const ib_res = try builder.import(.{ .buffer = .{
            .size = self.vector_ib_bytes,
            .usage = .{ .index = true, .storage = true, .transfer_dst = true },
            .name = "Hub UI vector indices",
        } }, .{ .buffer = self.vector_ibs[slot] }, .after(.vertex_index_storage_read));

        const inst_bytes = std.mem.sliceAsBytes(self.host_instances[0..self.instance_count]);
        const v_bytes = std.mem.sliceAsBytes(self.host_vector_verts[0..self.vector_vertex_count]);
        const i_bytes = std.mem.sliceAsBytes(self.host_vector_indices[0..self.vector_index_count]);

        try render_pass.addUiPassOpaque(builder, output, inst_res, vb_res, ib_res, .{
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

fn templateIcon(tpl: TemplateKind) icons.Icon {
    return switch (tpl) {
        .pbr_studio => .sun,
        .physics_sandbox => .box,
        .compute_graph => .cpu,
        .model_viewer => .globe,
    };
}

fn templateTint(tpl: TemplateKind) [4]f32 {
    return switch (tpl) {
        .pbr_studio => Colors.amber,
        .physics_sandbox => Colors.emerald,
        .compute_graph => Colors.purple,
        .model_viewer => Colors.cyan,
    };
}

fn setBuf(dst: []u8, len: *usize, src: []const u8) void {
    const n = @min(dst.len, src.len);
    if (n > 0) @memcpy(dst[0..n], src[0..n]);
    len.* = n;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}
