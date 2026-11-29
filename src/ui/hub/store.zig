//! Kestrel Hub Persistent Store, Project Scaffolding, Engine Install Registry & GitHub Releases Worker.
//! Zero per-frame allocations on the UI thread: all network I/O runs on dedicated background threads
//! communicating through atomic state flags and fixed-capacity buffers.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");

pub const max_projects: usize = 64;
pub const max_installs: usize = 24;
pub const max_remote_releases: usize = 16;
pub const asset_exe_name = "kestrel-windows-x86_64.exe";
pub const asset_checksums_name = "SHA256SUMS.txt";

pub const TemplateKind = enum(u8) {
    pbr_studio = 0,
    physics_sandbox = 1,
    compute_graph = 2,
    model_viewer = 3,

    pub fn displayName(self: TemplateKind) []const u8 {
        return switch (self) {
            .pbr_studio => "3D PBR Studio",
            .physics_sandbox => "Physics & ECS",
            .compute_graph => "Compute & RG",
            .model_viewer => "3D Asset Viewer",
        };
    }

    pub fn shortBadge(self: TemplateKind) []const u8 {
        return switch (self) {
            .pbr_studio => "PBR 3D",
            .physics_sandbox => "PHYSICS",
            .compute_graph => "COMPUTE",
            .model_viewer => "MODEL",
        };
    }

    pub fn sceneArg(self: TemplateKind) []const u8 {
        return switch (self) {
            .pbr_studio => "spheres",
            .physics_sandbox => "cubes",
            .compute_graph => "graph10",
            .model_viewer => "model",
        };
    }

    pub fn description(self: TemplateKind) []const u8 {
        return switch (self) {
            .pbr_studio => "Physically based PBR metallic/glass studio with Bruneton sky, VCT GI, GTAO, and hybrid RT.",
            .physics_sandbox => "Sparse Archetype ECS + Jolt Physics rigidbodies with Edit/Play snapshot restore and C-ABI scripts.",
            .compute_graph => "High-throughput RenderGraph aliasing + compute glow stress test and GPU timing diagnostics.",
            .model_viewer => "glTF / FBX architectural viewer with BC7 cooking, KTX2 caching, and Studio inspector overlay.",
        };
    }

    pub fn idName(self: TemplateKind) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(s: []const u8) TemplateKind {
        if (std.mem.eql(u8, s, "physics_sandbox")) return .physics_sandbox;
        if (std.mem.eql(u8, s, "compute_graph")) return .compute_graph;
        if (std.mem.eql(u8, s, "model_viewer")) return .model_viewer;
        return .pbr_studio;
    }
};

pub const RtPreference = enum(u8) {
    auto = 0,
    rtx = 1,
    gtx = 2,

    pub fn argName(self: RtPreference) []const u8 {
        return @tagName(self);
    }

    pub fn displayName(self: RtPreference) []const u8 {
        return switch (self) {
            .auto => "Auto",
            .rtx => "RTX",
            .gtx => "GTX",
        };
    }

    pub fn next(self: RtPreference) RtPreference {
        return @enumFromInt((@intFromEnum(self) + 1) % 3);
    }

    pub fn fromString(s: []const u8) RtPreference {
        if (std.mem.eql(u8, s, "rtx")) return .rtx;
        if (std.mem.eql(u8, s, "gtx")) return .gtx;
        return .auto;
    }
};

pub const UpscalerPreference = enum(u8) {
    taa = 0,
    dlaa = 1,
    off = 2,

    pub fn argName(self: UpscalerPreference) []const u8 {
        return @tagName(self);
    }

    pub fn displayName(self: UpscalerPreference) []const u8 {
        return switch (self) {
            .taa => "TAA",
            .dlaa => "DLAA",
            .off => "Off",
        };
    }

    pub fn next(self: UpscalerPreference) UpscalerPreference {
        return @enumFromInt((@intFromEnum(self) + 1) % 3);
    }

    pub fn fromString(s: []const u8) UpscalerPreference {
        if (std.mem.eql(u8, s, "dlaa")) return .dlaa;
        if (std.mem.eql(u8, s, "off")) return .off;
        return .taa;
    }
};

pub const InstallSource = enum(u8) {
    local = 0,
    github = 1,

    pub fn name(self: InstallSource) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(s: []const u8) InstallSource {
        if (std.mem.eql(u8, s, "github")) return .github;
        return .local;
    }
};

pub fn FixedStr(comptime cap: usize) type {
    return struct {
        buf: [cap]u8 = @splat(0),
        len: usize = 0,

        pub fn set(self: *@This(), src: []const u8) void {
            const n = @min(src.len, cap);
            if (n > 0) @memcpy(self.buf[0..n], src[0..n]);
            self.len = n;
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn eql(self: *const @This(), other: []const u8) bool {
            return std.mem.eql(u8, self.slice(), other);
        }
    };
}

pub const ProjectEntry = struct {
    name: FixedStr(96) = .{},
    path: FixedStr(384) = .{},
    engine_version: FixedStr(48) = .{},
    scene_file: FixedStr(128) = .{},
    model_path: FixedStr(384) = .{},
    template: TemplateKind = .pbr_studio,
    rt_mode: RtPreference = .auto,
    upscaler: UpscalerPreference = .taa,
    pinned: bool = false,
    open_count: u32 = 0,
};

pub const InstallEntry = struct {
    tag: FixedStr(48) = .{},
    exe_path: FixedStr(384) = .{},
    source: InstallSource = .local,
    size_bytes: u64 = 0,
    sha256_verified: bool = false,
    is_default: bool = false,
};

pub const RemoteRelease = struct {
    tag: FixedStr(48) = .{},
    title: FixedStr(96) = .{},
    published_date: FixedStr(16) = .{},
    exe_url: FixedStr(512) = .{},
    checksums_url: FixedStr(512) = .{},
    exe_size: u64 = 0,
    prerelease: bool = false,
};

pub const HubSettings = struct {
    default_projects_dir: FixedStr(384) = .{},
    release_repo: FixedStr(128) = .{},
    default_rt_mode: RtPreference = .auto,
    default_upscaler: UpscalerPreference = .taa,
    auto_check_releases: bool = true,
    close_hub_on_launch: bool = false,
};

pub const ProjectManifest = struct {
    name: FixedStr(96) = .{},
    template: TemplateKind = .pbr_studio,
    engine_version: FixedStr(48) = .{},
    scene_file: FixedStr(128) = .{},
    model_path: FixedStr(384) = .{},
    rt_mode: RtPreference = .auto,
    upscaler: UpscalerPreference = .taa,
};

/// Read `<project_dir>/kestrel_project.json` when launching Kestrel with `--project <DIR>`.
pub fn loadProjectManifest(allocator: std.mem.Allocator, project_dir: []const u8) !ProjectManifest {
    var path_buf: [512]u8 = undefined;
    const manifest_path = try std.fmt.bufPrint(&path_buf, "{s}\\kestrel_project.json", .{trimTrailSlash(project_dir)});
    const f = try platform.file.File.openRead(manifest_path);
    defer f.close();
    var raw: [16 * 1024]u8 = undefined;
    const bytes = try f.readToEnd(&raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidProjectManifest;
    const obj = parsed.value.object;

    var m: ProjectManifest = .{};
    if (getJsonStr(obj, "name")) |s| m.name.set(s);
    if (getJsonStr(obj, "template")) |s| m.template = TemplateKind.fromString(s);
    if (getJsonStr(obj, "engine_version")) |s| m.engine_version.set(s);
    if (getJsonStr(obj, "scene_file")) |s| m.scene_file.set(s);
    if (getJsonStr(obj, "model_path")) |s| m.model_path.set(s);
    if (getJsonStr(obj, "rt_mode")) |s| m.rt_mode = RtPreference.fromString(s);
    if (getJsonStr(obj, "upscaler")) |s| m.upscaler = UpscalerPreference.fromString(s);
    if (m.scene_file.len == 0) m.scene_file.set("scenes/main.kestrel");
    return m;
}

pub const ReleaseTaskState = enum(u32) {
    idle = 0,
    fetching = 1,
    ready = 2,
    fetch_failed = 3,
    installing = 4,
    installed_pending_commit = 5,
    install_failed = 6,
};

/// Lock-free background worker for listing GitHub Releases and installing SHA-256 verified Kestrel binaries.
pub const ReleaseManager = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(@intFromEnum(ReleaseTaskState.idle)),
    progress: platform.http.Progress = .{},
    releases: [max_remote_releases]RemoteRelease = @splat(.{}),
    release_count: usize = 0,

    // Pending install job parameters (immutable while worker runs)
    repo: FixedStr(128) = .{},
    hub_home: FixedStr(384) = .{},
    target_release: RemoteRelease = .{},
    installed_exe_path: FixedStr(384) = .{},
    installed_bytes: u64 = 0,
    last_error: FixedStr(96) = .{},

    thread: ?std.Thread = null,

    pub fn currentState(self: *const ReleaseManager) ReleaseTaskState {
        return @enumFromInt(self.state.load(.acquire));
    }

    pub fn progressPercent(self: *const ReleaseManager) u32 {
        return self.progress.percent.load(.acquire);
    }

    pub fn isBusy(self: *const ReleaseManager) bool {
        const st = self.currentState();
        return st == .fetching or st == .installing;
    }

    pub fn startFetch(self: *ReleaseManager, repo: []const u8) void {
        if (self.isBusy()) return;
        self.joinFinished();
        self.repo.set(repo);
        self.last_error.len = 0;
        self.state.store(@intFromEnum(ReleaseTaskState.fetching), .release);
        self.thread = std.Thread.spawn(.{}, fetchWorker, .{self}) catch {
            self.last_error.set("ThreadSpawnFailed");
            self.state.store(@intFromEnum(ReleaseTaskState.fetch_failed), .release);
            return;
        };
    }

    pub fn startInstall(self: *ReleaseManager, hub_home: []const u8, release: RemoteRelease) void {
        if (self.isBusy()) return;
        self.joinFinished();
        self.hub_home.set(hub_home);
        self.target_release = release;
        self.installed_exe_path.len = 0;
        self.installed_bytes = 0;
        self.last_error.len = 0;
        self.progress.bytes_downloaded.store(0, .release);
        self.progress.total_bytes.store(release.exe_size, .release);
        self.progress.percent.store(0, .release);
        self.state.store(@intFromEnum(ReleaseTaskState.installing), .release);
        self.thread = std.Thread.spawn(.{}, installWorker, .{self}) catch {
            self.last_error.set("ThreadSpawnFailed");
            self.state.store(@intFromEnum(ReleaseTaskState.install_failed), .release);
            return;
        };
    }

    pub fn joinFinished(self: *ReleaseManager) void {
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    pub fn deinit(self: *ReleaseManager) void {
        self.joinFinished();
    }

    fn fetchWorker(self: *ReleaseManager) void {
        var arena = core.memory.Arena.init(null) catch {
            self.last_error.set("ArenaInitFailed");
            self.state.store(@intFromEnum(ReleaseTaskState.fetch_failed), .release);
            return;
        };
        defer arena.deinit() catch {};

        var url_buf: [320]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "https://api.github.com/repos/{s}/releases?per_page=16", .{self.repo.slice()}) catch {
            self.last_error.set("InvalidRepoUrl");
            self.state.store(@intFromEnum(ReleaseTaskState.fetch_failed), .release);
            return;
        };

        const body_buf = arena.allocSlice(u8, 512 * 1024) catch {
            self.last_error.set("OutOfMemory");
            self.state.store(@intFromEnum(ReleaseTaskState.fetch_failed), .release);
            return;
        };
        const resp = platform.http.getBytes(url, "Kestrel-Hub", "application/vnd.github+json", body_buf, 10_000) catch |err| {
            self.last_error.set(@errorName(err));
            self.state.store(@intFromEnum(ReleaseTaskState.fetch_failed), .release);
            return;
        };
        if (resp.status_code != 200) {
            var code_buf: [48]u8 = undefined;
            const msg = std.fmt.bufPrint(&code_buf, "HTTP {d}", .{resp.status_code}) catch "HttpError";
            self.last_error.set(msg);
            self.state.store(@intFromEnum(ReleaseTaskState.fetch_failed), .release);
            return;
        }

        const count = parseReleasesListJson(arena.allocator(), resp.body, &self.releases) catch |err| {
            self.last_error.set(@errorName(err));
            self.state.store(@intFromEnum(ReleaseTaskState.fetch_failed), .release);
            return;
        };
        self.release_count = count;
        self.state.store(@intFromEnum(ReleaseTaskState.ready), .release);
    }

    fn installWorker(self: *ReleaseManager) void {
        var arena = core.memory.Arena.init(null) catch {
            self.last_error.set("ArenaInitFailed");
            self.state.store(@intFromEnum(ReleaseTaskState.install_failed), .release);
            return;
        };
        defer arena.deinit() catch {};

        self.installReleaseImpl(arena.allocator()) catch |err| {
            self.last_error.set(@errorName(err));
            self.state.store(@intFromEnum(ReleaseTaskState.install_failed), .release);
            return;
        };
        self.state.store(@intFromEnum(ReleaseTaskState.installed_pending_commit), .release);
    }

    fn installReleaseImpl(self: *ReleaseManager, allocator: std.mem.Allocator) !void {
        const exe_url = self.target_release.exe_url.slice();
        const sums_url = self.target_release.checksums_url.slice();
        const tag = self.target_release.tag.slice();
        if (exe_url.len == 0) return error.MissingWindowsAsset;
        if (sums_url.len == 0) return error.MissingChecksumsAsset;
        if (tag.len == 0 or !isSafePathSegment(tag)) return error.InvalidReleaseTag;

        const sums_buf = try allocator.alloc(u8, 64 * 1024);
        const sums_resp = try platform.http.getBytes(sums_url, "Kestrel-Hub", null, sums_buf, 15_000);
        if (sums_resp.status_code != 200) return error.ChecksumsDownloadFailed;
        const expected_sha = try findExpectedSha256(sums_resp.body, asset_exe_name);

        var dir_buf: [512]u8 = undefined;
        const install_dir = try std.fmt.bufPrint(&dir_buf, "{s}\\installs\\{s}", .{ trimTrailSlash(self.hub_home.slice()), tag });
        var dir: platform.file.Directory = undefined;
        try dir.init(install_dir);

        var tmp_buf: [544]u8 = undefined;
        var dst_buf: [544]u8 = undefined;
        const tmp_path = try std.fmt.bufPrint(&tmp_buf, "{s}\\kestrel.exe.download", .{install_dir});
        const dst_path = try std.fmt.bufPrint(&dst_buf, "{s}\\kestrel.exe", .{install_dir});
        errdefer platform.process.deleteIfExists(tmp_path);

        const dl = try platform.http.downloadToFile(exe_url, "Kestrel-Hub", tmp_path, 180_000, &self.progress);
        if (dl.status_code != 200 or dl.bytes == 0) return error.BinaryDownloadFailed;
        if (!std.mem.eql(u8, &dl.sha256_hex, &expected_sha)) return error.ChecksumMismatch;

        try platform.process.moveReplace(tmp_path, dst_path);
        self.installed_exe_path.set(dst_path);
        self.installed_bytes = dl.bytes;
    }
};

pub const HubStore = struct {
    hub_home: FixedStr(384) = .{},
    state_path: FixedStr(416) = .{},
    projects: [max_projects]ProjectEntry = @splat(.{}),
    project_count: usize = 0,
    installs: [max_installs]InstallEntry = @splat(.{}),
    install_count: usize = 0,
    settings: HubSettings = .{},
    releases: ReleaseManager = .{},

    pub fn init(custom_home: ?[]const u8, current_version: []const u8, default_repo: []const u8) HubStore {
        var self: HubStore = .{};
        self.settings.release_repo.set(default_repo);

        // Resolve hub storage directory (%LOCALAPPDATA%\KestrelHub or --hub-home)
        var env_buf: [384]u8 = undefined;
        if (custom_home) |ch| {
            self.hub_home.set(trimTrailSlash(ch));
        } else if (platform.file.environment(std.unicode.utf8ToUtf16LeStringLiteral("LOCALAPPDATA"), &env_buf)) |local_app| {
            var home_buf: [384]u8 = undefined;
            if (std.fmt.bufPrint(&home_buf, "{s}\\KestrelHub", .{trimTrailSlash(local_app)})) |p| {
                self.hub_home.set(p);
            } else |_| self.hub_home.set(".kestrel-hub");
        } else |_| {
            self.hub_home.set(".kestrel-hub");
        }

        // Resolve default projects directory (%USERPROFILE%\KestrelProjects)
        if (platform.file.environment(std.unicode.utf8ToUtf16LeStringLiteral("USERPROFILE"), &env_buf)) |profile| {
            var proj_buf: [384]u8 = undefined;
            if (std.fmt.bufPrint(&proj_buf, "{s}\\KestrelProjects", .{trimTrailSlash(profile)})) |p| {
                self.settings.default_projects_dir.set(p);
            } else |_| self.settings.default_projects_dir.set("KestrelProjects");
        } else |_| {
            self.settings.default_projects_dir.set("KestrelProjects");
        }

        var st_buf: [416]u8 = undefined;
        if (std.fmt.bufPrint(&st_buf, "{s}\\hub_state.json", .{self.hub_home.slice()})) |sp| {
            self.state_path.set(sp);
        } else |_| {}

        self.load() catch {};
        self.discoverLocalInstalls(current_version);
        self.ensureDefaultInstall();
        self.save() catch {};
        return self;
    }

    pub fn deinit(self: *HubStore) void {
        self.releases.deinit();
    }

    /// Poll background release installer and commit newly installed binary on the main thread.
    /// Returns the installed tag slice if an install just completed.
    pub fn pollReleaseInstall(self: *HubStore) ?[]const u8 {
        if (self.releases.currentState() != .installed_pending_commit) return null;
        self.releases.joinFinished();
        const tag = self.releases.target_release.tag.slice();
        const exe = self.releases.installed_exe_path.slice();
        if (tag.len > 0 and exe.len > 0) {
            _ = self.upsertInstall(tag, exe, .github, self.releases.installed_bytes, true);
            self.ensureDefaultInstall();
            self.save() catch {};
        }
        self.releases.state.store(@intFromEnum(ReleaseTaskState.ready), .release);
        return tag;
    }

    pub fn defaultInstall(self: *const HubStore) ?*const InstallEntry {
        for (self.installs[0..self.install_count]) |*inst| {
            if (inst.is_default) return inst;
        }
        return if (self.install_count > 0) &self.installs[0] else null;
    }

    pub fn defaultVersionTag(self: *const HubStore) []const u8 {
        if (self.defaultInstall()) |inst| return inst.tag.slice();
        return "v0.1.0";
    }

    pub fn findInstallByTag(self: *const HubStore, tag: []const u8) ?*const InstallEntry {
        for (self.installs[0..self.install_count]) |*inst| {
            if (inst.tag.eql(tag)) return inst;
        }
        return null;
    }

    pub fn isTagInstalled(self: *const HubStore, tag: []const u8) bool {
        return self.findInstallByTag(tag) != null;
    }

    pub fn setDefaultInstall(self: *HubStore, idx: usize) void {
        if (idx >= self.install_count) return;
        for (self.installs[0..self.install_count], 0..) |*inst, i| {
            inst.is_default = (i == idx);
        }
        self.save() catch {};
    }

    pub fn removeInstall(self: *HubStore, idx: usize, delete_managed_file: bool) void {
        if (idx >= self.install_count) return;
        const entry = self.installs[idx];
        if (delete_managed_file and entry.source == .github and entry.exe_path.len > 0) {
            platform.file.delete(entry.exe_path.slice());
            if (parentDir(entry.exe_path.slice())) |pdir| {
                platform.file.removeDirectory(pdir);
            }
        }
        var i = idx;
        while (i + 1 < self.install_count) : (i += 1) {
            self.installs[i] = self.installs[i + 1];
        }
        self.install_count -= 1;
        self.ensureDefaultInstall();
        self.save() catch {};
    }

    pub fn addLocalInstall(self: *HubStore, exe_path_raw: []const u8, label_raw: []const u8) !usize {
        const exe_path = std.mem.trim(u8, exe_path_raw, " \t\r\n\"");
        if (exe_path.len == 0 or !platform.file.exists(exe_path) or platform.file.isDirectory(exe_path)) {
            return error.InvalidExecutablePath;
        }
        var file_size: u64 = 0;
        if (platform.file.File.openRead(exe_path)) |f| {
            file_size = f.size() catch 0;
            f.close();
        } else |_| {}

        var tag_buf: [48]u8 = undefined;
        const trimmed_label = std.mem.trim(u8, label_raw, " \t\r\n");
        const tag = if (trimmed_label.len > 0) trimmed_label else blk: {
            break :blk std.fmt.bufPrint(&tag_buf, "local-{d}", .{self.install_count + 1}) catch "local";
        };
        const idx = self.upsertInstall(tag, exe_path, .local, file_size, false);
        self.ensureDefaultInstall();
        self.save() catch {};
        return idx;
    }

    pub fn createProject(
        self: *HubStore,
        name_raw: []const u8,
        parent_dir_raw: []const u8,
        template: TemplateKind,
        engine_version_raw: []const u8,
        rt_mode: RtPreference,
        upscaler: UpscalerPreference,
        model_path_raw: []const u8,
    ) !usize {
        const name = std.mem.trim(u8, name_raw, " \t\r\n");
        if (name.len == 0 or !isSafePathSegment(name)) return error.InvalidProjectName;
        const parent = trimTrailSlash(std.mem.trim(u8, parent_dir_raw, " \t\r\n\""));
        if (parent.len == 0) return error.InvalidProjectPath;

        var proj_dir_buf: [512]u8 = undefined;
        const proj_dir = try std.fmt.bufPrint(&proj_dir_buf, "{s}\\{s}", .{ parent, name });

        // Create directory layout: <proj>/, scenes/, assets/, scripts/
        var d: platform.file.Directory = undefined;
        try d.init(proj_dir);
        var sub_buf: [544]u8 = undefined;
        for ([_][]const u8{ "scenes", "assets", "scripts" }) |sub| {
            const sub_path = try std.fmt.bufPrint(&sub_buf, "{s}\\{s}", .{ proj_dir, sub });
            try d.init(sub_path);
        }

        const eng_ver = if (engine_version_raw.len > 0) engine_version_raw else self.defaultVersionTag();
        const model_path = std.mem.trim(u8, model_path_raw, " \t\r\n\"");

        // Write scenes/main.kestrel (compatible with `engine.scene_serializer.SceneSnapshot.parseText`)
        const scene_path = try std.fmt.bufPrint(&sub_buf, "{s}\\scenes\\main.kestrel", .{proj_dir});
        try writeTemplateSceneFile(scene_path, name, template);

        // Write kestrel_project.json
        var entry: ProjectEntry = .{
            .template = template,
            .rt_mode = rt_mode,
            .upscaler = upscaler,
        };
        entry.name.set(name);
        entry.path.set(proj_dir);
        entry.engine_version.set(eng_ver);
        entry.scene_file.set("scenes/main.kestrel");
        entry.model_path.set(model_path);
        try writeProjectManifestFile(&entry);

        const idx = self.upsertProject(entry);
        self.save() catch {};
        return idx;
    }

    pub fn addExistingProject(self: *HubStore, dir_raw: []const u8) !usize {
        const dir = trimTrailSlash(std.mem.trim(u8, dir_raw, " \t\r\n\""));
        if (dir.len == 0 or !platform.file.isDirectory(dir)) return error.DirectoryNotFound;

        var entry: ProjectEntry = .{
            .rt_mode = self.settings.default_rt_mode,
            .upscaler = self.settings.default_upscaler,
        };
        entry.path.set(dir);
        entry.engine_version.set(self.defaultVersionTag());
        entry.scene_file.set("scenes/main.kestrel");

        var arena = try core.memory.Arena.init(null);
        defer arena.deinit() catch {};
        if (loadProjectManifest(arena.allocator(), dir)) |manifest| {
            entry.name = manifest.name;
            entry.template = manifest.template;
            if (manifest.engine_version.len > 0) entry.engine_version = manifest.engine_version;
            if (manifest.scene_file.len > 0) entry.scene_file = manifest.scene_file;
            entry.model_path = manifest.model_path;
            entry.rt_mode = manifest.rt_mode;
            entry.upscaler = manifest.upscaler;
        } else |_| {
            entry.name.set(pathBasename(dir));
        }
        if (entry.name.len == 0) entry.name.set("Kestrel Project");

        const idx = self.upsertProject(entry);
        self.save() catch {};
        return idx;
    }

    pub fn duplicateProject(self: *HubStore, idx: usize) !usize {
        if (idx >= self.project_count) return error.InvalidProjectIndex;
        const src = self.projects[idx];
        var new_name_buf: [96]u8 = undefined;
        const new_name = try std.fmt.bufPrint(&new_name_buf, "{s}_copy", .{src.name.slice()});
        const parent = parentDir(src.path.slice()) orelse self.settings.default_projects_dir.slice();
        return self.createProject(
            new_name,
            parent,
            src.template,
            src.engine_version.slice(),
            src.rt_mode,
            src.upscaler,
            src.model_path.slice(),
        );
    }

    pub fn removeProject(self: *HubStore, idx: usize) void {
        if (idx >= self.project_count) return;
        var i = idx;
        while (i + 1 < self.project_count) : (i += 1) {
            self.projects[i] = self.projects[i + 1];
        }
        self.project_count -= 1;
        self.save() catch {};
    }

    pub fn togglePin(self: *HubStore, idx: usize) void {
        if (idx >= self.project_count) return;
        self.projects[idx].pinned = !self.projects[idx].pinned;
        self.save() catch {};
    }

    pub fn cycleProjectVersion(self: *HubStore, idx: usize) void {
        if (idx >= self.project_count or self.install_count == 0) return;
        const cur = self.projects[idx].engine_version.slice();
        var next_i: usize = 0;
        for (self.installs[0..self.install_count], 0..) |*inst, i| {
            if (inst.tag.eql(cur)) {
                next_i = (i + 1) % self.install_count;
                break;
            }
        }
        self.projects[idx].engine_version = self.installs[next_i].tag;
        writeProjectManifestFile(&self.projects[idx]) catch {};
        self.save() catch {};
    }

    pub fn cycleProjectRtMode(self: *HubStore, idx: usize) void {
        if (idx >= self.project_count) return;
        self.projects[idx].rt_mode = self.projects[idx].rt_mode.next();
        writeProjectManifestFile(&self.projects[idx]) catch {};
        self.save() catch {};
    }

    pub fn launchProject(self: *HubStore, idx: usize, open_editor: bool) !void {
        if (idx >= self.project_count) return error.InvalidProjectIndex;
        const proj = &self.projects[idx];
        const exe = self.resolveExeForTag(proj.engine_version.slice()) orelse return error.EngineBinaryNotFound;

        var args_buf: [16][]const u8 = undefined;
        var argc: usize = 0;
        args_buf[argc] = exe;
        argc += 1;
        if (open_editor) {
            args_buf[argc] = "--ui-demo";
            argc += 1;
        }
        args_buf[argc] = "--project";
        argc += 1;
        args_buf[argc] = proj.path.slice();
        argc += 1;
        args_buf[argc] = "--scene";
        argc += 1;
        if (proj.template == .model_viewer and proj.model_path.len > 0) {
            args_buf[argc] = "model";
            argc += 1;
            args_buf[argc] = "--model";
            argc += 1;
            args_buf[argc] = proj.model_path.slice();
            argc += 1;
        } else {
            args_buf[argc] = if (proj.template == .model_viewer) "spheres" else proj.template.sceneArg();
            argc += 1;
        }
        args_buf[argc] = "--rt-mode";
        argc += 1;
        args_buf[argc] = proj.rt_mode.argName();
        argc += 1;
        args_buf[argc] = "--upscaler";
        argc += 1;
        args_buf[argc] = proj.upscaler.argName();
        argc += 1;

        try platform.process.spawnDetachedInDir(args_buf[0..argc], parentDir(exe));
        proj.open_count += 1;
        self.save() catch {};
    }

    pub fn launchStandaloneInstall(self: *const HubStore, idx: usize) !void {
        if (idx >= self.install_count) return error.InvalidInstallIndex;
        const exe = self.installs[idx].exe_path.slice();
        if (!platform.file.exists(exe)) return error.EngineBinaryNotFound;
        try platform.process.spawnDetachedInDir(&.{ exe, "--ui-demo", "--scene", "spheres" }, parentDir(exe));
    }

    fn resolveExeForTag(self: *const HubStore, tag: []const u8) ?[]const u8 {
        if (self.findInstallByTag(tag)) |inst| {
            if (platform.file.exists(inst.exe_path.slice())) return inst.exe_path.slice();
        }
        if (self.defaultInstall()) |def| {
            if (platform.file.exists(def.exe_path.slice())) return def.exe_path.slice();
        }
        for (self.installs[0..self.install_count]) |*inst| {
            if (platform.file.exists(inst.exe_path.slice())) return inst.exe_path.slice();
        }
        return null;
    }

    fn discoverLocalInstalls(self: *HubStore, current_version: []const u8) void {
        // 1. Discover sibling `kestrel.exe` next to currently running executable (or self if kestrel.exe)
        var cur_buf: [512]u8 = undefined;
        if (platform.process.currentExecutablePath(&cur_buf)) |cur_exe| {
            const base = pathBasename(cur_exe);
            var candidate_buf: [512]u8 = undefined;
            const target_exe: ?[]const u8 = if (eqlIgnoreCase(base, "kestrel.exe"))
                cur_exe
            else if (parentDir(cur_exe)) |pdir| blk: {
                const sib = std.fmt.bufPrint(&candidate_buf, "{s}\\kestrel.exe", .{pdir}) catch break :blk null;
                break :blk if (platform.file.exists(sib)) sib else cur_exe;
            } else cur_exe;

            if (target_exe) |exe| {
                var fsize: u64 = 0;
                if (platform.file.File.openRead(exe)) |f| {
                    fsize = f.size() catch 0;
                    f.close();
                } else |_| {}
                var tag_buf: [48]u8 = undefined;
                const tag = std.fmt.bufPrint(&tag_buf, "v{s}", .{current_version}) catch "v0.1.0";
                // Only add if no install already points to this exact path
                var found_path = false;
                for (self.installs[0..self.install_count]) |*inst| {
                    if (eqlIgnoreCase(inst.exe_path.slice(), exe)) {
                        found_path = true;
                        inst.size_bytes = fsize;
                        break;
                    }
                }
                if (!found_path) {
                    _ = self.upsertInstall(tag, exe, .local, fsize, false);
                }
            }
        } else |_| {}

        // 2. Scan `<hub_home>/installs/<tag>/kestrel.exe`
        var installs_dir_buf: [512]u8 = undefined;
        const installs_dir = std.fmt.bufPrint(&installs_dir_buf, "{s}\\installs", .{self.hub_home.slice()}) catch return;
        const ScanCtx = struct {
            store: *HubStore,
            base_dir: []const u8,
            fn visit(ctx: @This(), entry: platform.file.DirEntry) anyerror!void {
                if (!entry.is_directory) return;
                var exe_buf: [544]u8 = undefined;
                const exe = std.fmt.bufPrint(&exe_buf, "{s}\\{s}\\kestrel.exe", .{ ctx.base_dir, entry.name }) catch return;
                if (!platform.file.exists(exe)) return;
                var fsize: u64 = 0;
                if (platform.file.File.openRead(exe)) |f| {
                    fsize = f.size() catch 0;
                    f.close();
                } else |_| {}
                _ = ctx.store.upsertInstall(entry.name, exe, .github, fsize, true);
            }
        };
        platform.file.forEachEntry(installs_dir, ScanCtx{ .store = self, .base_dir = installs_dir }, ScanCtx.visit) catch {};
    }

    fn ensureDefaultInstall(self: *HubStore) void {
        for (self.installs[0..self.install_count]) |inst| {
            if (inst.is_default) return;
        }
        if (self.install_count > 0) self.installs[0].is_default = true;
    }

    fn upsertProject(self: *HubStore, entry: ProjectEntry) usize {
        for (self.projects[0..self.project_count], 0..) |*existing, i| {
            if (eqlIgnoreCase(existing.path.slice(), entry.path.slice())) {
                existing.* = entry;
                return i;
            }
        }
        if (self.project_count < max_projects) {
            const idx = self.project_count;
            self.projects[idx] = entry;
            self.project_count += 1;
            return idx;
        }
        self.projects[max_projects - 1] = entry;
        return max_projects - 1;
    }

    fn upsertInstall(self: *HubStore, tag: []const u8, exe_path: []const u8, source: InstallSource, size_bytes: u64, verified: bool) usize {
        for (self.installs[0..self.install_count], 0..) |*existing, i| {
            if (existing.tag.eql(tag) or eqlIgnoreCase(existing.exe_path.slice(), exe_path)) {
                const was_def = existing.is_default;
                existing.tag.set(tag);
                existing.exe_path.set(exe_path);
                existing.source = source;
                existing.size_bytes = size_bytes;
                existing.sha256_verified = verified;
                existing.is_default = was_def;
                return i;
            }
        }
        var item: InstallEntry = .{
            .source = source,
            .size_bytes = size_bytes,
            .sha256_verified = verified,
            .is_default = (self.install_count == 0),
        };
        item.tag.set(tag);
        item.exe_path.set(exe_path);
        if (self.install_count < max_installs) {
            const idx = self.install_count;
            self.installs[idx] = item;
            self.install_count += 1;
            return idx;
        }
        self.installs[max_installs - 1] = item;
        return max_installs - 1;
    }

    pub fn save(self: *const HubStore) !void {
        if (self.state_path.len == 0) return;
        var buf: [64 * 1024]u8 = undefined;
        const json_bytes = try self.serializeJson(&buf);
        const f = try platform.file.File.create(self.state_path.slice());
        defer f.close();
        try f.writeAll(json_bytes);
    }

    pub fn load(self: *HubStore) !void {
        if (self.state_path.len == 0) return;
        const f = try platform.file.File.openRead(self.state_path.slice());
        defer f.close();
        var raw: [64 * 1024]u8 = undefined;
        const bytes = try f.readToEnd(&raw);
        var arena = try core.memory.Arena.init(null);
        defer arena.deinit() catch {};
        try self.deserializeJson(arena.allocator(), bytes);
    }

    pub fn serializeJson(self: *const HubStore, out: []u8) ![]const u8 {
        var w = std.Io.Writer.fixed(out);
        try w.writeAll("{\n  \"schema\": 1,\n  \"settings\": {\n");
        try writeJsonFieldStr(&w, "    ", "default_projects_dir", self.settings.default_projects_dir.slice(), true);
        try writeJsonFieldStr(&w, "    ", "release_repo", self.settings.release_repo.slice(), true);
        try writeJsonFieldStr(&w, "    ", "default_rt_mode", self.settings.default_rt_mode.argName(), true);
        try writeJsonFieldStr(&w, "    ", "default_upscaler", self.settings.default_upscaler.argName(), true);
        try w.print("    \"auto_check_releases\": {s},\n", .{if (self.settings.auto_check_releases) "true" else "false"});
        try w.print("    \"close_hub_on_launch\": {s}\n", .{if (self.settings.close_hub_on_launch) "true" else "false"});
        try w.writeAll("  },\n  \"installs\": [\n");
        for (self.installs[0..self.install_count], 0..) |*inst, i| {
            try w.writeAll("    {\n");
            try writeJsonFieldStr(&w, "      ", "tag", inst.tag.slice(), true);
            try writeJsonFieldStr(&w, "      ", "exe_path", inst.exe_path.slice(), true);
            try writeJsonFieldStr(&w, "      ", "source", inst.source.name(), true);
            try w.print("      \"size_bytes\": {d},\n", .{inst.size_bytes});
            try w.print("      \"sha256_verified\": {s},\n", .{if (inst.sha256_verified) "true" else "false"});
            try w.print("      \"is_default\": {s}\n", .{if (inst.is_default) "true" else "false"});
            try w.writeAll(if (i + 1 < self.install_count) "    },\n" else "    }\n");
        }
        try w.writeAll("  ],\n  \"projects\": [\n");
        for (self.projects[0..self.project_count], 0..) |*proj, i| {
            try w.writeAll("    {\n");
            try writeJsonFieldStr(&w, "      ", "name", proj.name.slice(), true);
            try writeJsonFieldStr(&w, "      ", "path", proj.path.slice(), true);
            try writeJsonFieldStr(&w, "      ", "engine_version", proj.engine_version.slice(), true);
            try writeJsonFieldStr(&w, "      ", "scene_file", proj.scene_file.slice(), true);
            try writeJsonFieldStr(&w, "      ", "model_path", proj.model_path.slice(), true);
            try writeJsonFieldStr(&w, "      ", "template", proj.template.idName(), true);
            try writeJsonFieldStr(&w, "      ", "rt_mode", proj.rt_mode.argName(), true);
            try writeJsonFieldStr(&w, "      ", "upscaler", proj.upscaler.argName(), true);
            try w.print("      \"pinned\": {s},\n", .{if (proj.pinned) "true" else "false"});
            try w.print("      \"open_count\": {d}\n", .{proj.open_count});
            try w.writeAll(if (i + 1 < self.project_count) "    },\n" else "    }\n");
        }
        try w.writeAll("  ]\n}\n");
        return w.buffered();
    }

    pub fn deserializeJson(self: *HubStore, allocator: std.mem.Allocator, bytes: []const u8) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidHubState;
        const root = parsed.value.object;

        if (root.get("settings")) |sv| {
            if (sv == .object) {
                if (getJsonStr(sv.object, "default_projects_dir")) |s| if (s.len > 0) self.settings.default_projects_dir.set(s);
                if (getJsonStr(sv.object, "release_repo")) |s| if (s.len > 0) self.settings.release_repo.set(s);
                if (getJsonStr(sv.object, "default_rt_mode")) |s| self.settings.default_rt_mode = RtPreference.fromString(s);
                if (getJsonStr(sv.object, "default_upscaler")) |s| self.settings.default_upscaler = UpscalerPreference.fromString(s);
                if (getJsonBool(sv.object, "auto_check_releases")) |b| self.settings.auto_check_releases = b;
                if (getJsonBool(sv.object, "close_hub_on_launch")) |b| self.settings.close_hub_on_launch = b;
            }
        }

        if (root.get("installs")) |iv| {
            if (iv == .array) {
                self.install_count = 0;
                for (iv.array.items) |item| {
                    if (item != .object or self.install_count >= max_installs) continue;
                    var inst: InstallEntry = .{};
                    if (getJsonStr(item.object, "tag")) |s| inst.tag.set(s);
                    if (getJsonStr(item.object, "exe_path")) |s| inst.exe_path.set(s);
                    if (getJsonStr(item.object, "source")) |s| inst.source = InstallSource.fromString(s);
                    if (getJsonU64(item.object, "size_bytes")) |sz| inst.size_bytes = sz;
                    if (getJsonBool(item.object, "sha256_verified")) |b| inst.sha256_verified = b;
                    if (getJsonBool(item.object, "is_default")) |b| inst.is_default = b;
                    if (inst.tag.len > 0 and inst.exe_path.len > 0) {
                        self.installs[self.install_count] = inst;
                        self.install_count += 1;
                    }
                }
            }
        }

        if (root.get("projects")) |pv| {
            if (pv == .array) {
                self.project_count = 0;
                for (pv.array.items) |item| {
                    if (item != .object or self.project_count >= max_projects) continue;
                    var proj: ProjectEntry = .{};
                    if (getJsonStr(item.object, "name")) |s| proj.name.set(s);
                    if (getJsonStr(item.object, "path")) |s| proj.path.set(s);
                    if (getJsonStr(item.object, "engine_version")) |s| proj.engine_version.set(s);
                    if (getJsonStr(item.object, "scene_file")) |s| proj.scene_file.set(s);
                    if (getJsonStr(item.object, "model_path")) |s| proj.model_path.set(s);
                    if (getJsonStr(item.object, "template")) |s| proj.template = TemplateKind.fromString(s);
                    if (getJsonStr(item.object, "rt_mode")) |s| proj.rt_mode = RtPreference.fromString(s);
                    if (getJsonStr(item.object, "upscaler")) |s| proj.upscaler = UpscalerPreference.fromString(s);
                    if (getJsonBool(item.object, "pinned")) |b| proj.pinned = b;
                    if (getJsonU64(item.object, "open_count")) |oc| proj.open_count = @intCast(@min(oc, std.math.maxInt(u32)));
                    if (proj.name.len > 0 and proj.path.len > 0) {
                        self.projects[self.project_count] = proj;
                        self.project_count += 1;
                    }
                }
            }
        }
    }
};

/// Parse GitHub `/repos/<owner>/<repo>/releases` JSON array into fixed-capacity `RemoteRelease` entries.
pub fn parseReleasesListJson(allocator: std.mem.Allocator, json_bytes: []const u8, out: *[max_remote_releases]RemoteRelease) !usize {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidReleasesJson;

    var count: usize = 0;
    for (parsed.value.array.items) |item| {
        if (item != .object or count >= max_remote_releases) continue;
        const obj = item.object;
        if (getJsonBool(obj, "draft") orelse false) continue;
        const tag_s = getJsonStr(obj, "tag_name") orelse continue;

        var rel: RemoteRelease = .{};
        rel.tag.set(tag_s);
        if (getJsonStr(obj, "name")) |nm| {
            rel.title.set(if (nm.len > 0) nm else tag_s);
        } else {
            rel.title.set(tag_s);
        }
        if (getJsonStr(obj, "published_at")) |pub_at| {
            rel.published_date.set(pub_at[0..@min(pub_at.len, 10)]);
        }
        rel.prerelease = getJsonBool(obj, "prerelease") orelse false;

        if (obj.get("assets")) |assets_val| {
            if (assets_val == .array) {
                for (assets_val.array.items) |asset| {
                    if (asset != .object) continue;
                    const nm = getJsonStr(asset.object, "name") orelse continue;
                    const dl = getJsonStr(asset.object, "browser_download_url") orelse continue;
                    if (std.mem.eql(u8, nm, asset_exe_name)) {
                        rel.exe_url.set(dl);
                        rel.exe_size = getJsonU64(asset.object, "size") orelse 0;
                    } else if (std.mem.eql(u8, nm, asset_checksums_name)) {
                        rel.checksums_url.set(dl);
                    }
                }
            }
        }
        out[count] = rel;
        count += 1;
    }
    return count;
}

pub fn findExpectedSha256(sums_text: []const u8, filename: []const u8) !([64]u8) {
    var lines = std.mem.splitScalar(u8, sums_text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len < 66) continue;
        const hash_part = line[0..64];
        const rest = std.mem.trimStart(u8, line[64..], " \t*");
        if (!std.mem.eql(u8, rest, filename)) continue;
        var out: [64]u8 = undefined;
        for (hash_part, 0..) |ch, i| {
            if (!std.ascii.isHex(ch)) return error.InvalidChecksumFormat;
            out[i] = std.ascii.toLower(ch);
        }
        return out;
    }
    return error.ChecksumEntryNotFound;
}

fn writeProjectManifestFile(entry: *const ProjectEntry) !void {
    var path_buf: [512]u8 = undefined;
    const manifest_path = try std.fmt.bufPrint(&path_buf, "{s}\\kestrel_project.json", .{trimTrailSlash(entry.path.slice())});
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.writeAll("{\n  \"schema\": 1,\n");
    try writeJsonFieldStr(&w, "  ", "name", entry.name.slice(), true);
    try writeJsonFieldStr(&w, "  ", "template", entry.template.idName(), true);
    try writeJsonFieldStr(&w, "  ", "engine_version", entry.engine_version.slice(), true);
    try writeJsonFieldStr(&w, "  ", "scene_file", entry.scene_file.slice(), true);
    try writeJsonFieldStr(&w, "  ", "model_path", entry.model_path.slice(), true);
    try writeJsonFieldStr(&w, "  ", "rt_mode", entry.rt_mode.argName(), true);
    try writeJsonFieldStr(&w, "  ", "upscaler", entry.upscaler.argName(), false);
    try w.writeAll("}\n");

    const f = try platform.file.File.create(manifest_path);
    defer f.close();
    try f.writeAll(w.buffered());
}

fn writeTemplateSceneFile(path: []const u8, project_name: []const u8, template: TemplateKind) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.print("# Kestrel Scene v1 — {s} ({s})\n", .{ project_name, template.displayName() });
    try w.writeAll("selected=1\n");
    try w.writeAll("node[0] parent=-1 name=\"SceneRoot\" active=1 tag=0 mask=0x0000 pos=0,0,0 rot=0,0,0 scale=1,1,1 placement=4294967295\n");
    try w.writeAll("node[1] parent=0 name=\"MainCamera\" active=1 tag=1 mask=0x0001 pos=0,2.5,-7 rot=12,0,0 scale=1,1,1 placement=4294967295\n");
    try w.writeAll("node[2] parent=0 name=\"DirectionalSun\" active=1 tag=0 mask=0x0002 pos=0,10,0 rot=46,155,0 scale=1,1,1 placement=4294967295\n");
    try w.writeAll("node[3] parent=0 name=\"SkyVolume\" active=1 tag=0 mask=0x0004 pos=0,0,0 rot=0,0,0 scale=1,1,1 placement=4294967295\n");
    if (template == .physics_sandbox) {
        try w.writeAll("node[4] parent=0 name=\"PhysicsCube\" active=1 tag=0 mask=0x0038 pos=0,4.0,0 rot=15,30,0 scale=1,1,1 placement=0\n");
    } else {
        try w.writeAll("node[4] parent=0 name=\"HeroMesh\" active=1 tag=0 mask=0x0008 pos=0,1.0,0 rot=0,0,0 scale=1,1,1 placement=0\n");
    }
    const f = try platform.file.File.create(path);
    defer f.close();
    try f.writeAll(w.buffered());
}

fn writeJsonFieldStr(w: *std.Io.Writer, indent: []const u8, key: []const u8, val: []const u8, comma: bool) !void {
    try w.print("{s}\"{s}\": \"", .{ indent, key });
    for (val) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (ch >= 0x20) try w.writeByte(ch),
        }
    }
    try w.writeAll(if (comma) "\",\n" else "\"\n");
}

fn getJsonStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getJsonBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getJsonU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    if (v == .integer and v.integer >= 0) return @intCast(v.integer);
    return null;
}

pub fn trimTrailSlash(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 3 and (path[end - 1] == '\\' or path[end - 1] == '/')) : (end -= 1) {}
    return path[0..end];
}

pub fn parentDir(path: []const u8) ?[]const u8 {
    const trimmed = trimTrailSlash(path);
    var i = trimmed.len;
    while (i > 0) {
        i -= 1;
        if (trimmed[i] == '\\' or trimmed[i] == '/') {
            if (i == 0) return null;
            return trimmed[0..i];
        }
    }
    return null;
}

pub fn pathBasename(path: []const u8) []const u8 {
    const trimmed = trimTrailSlash(path);
    var i = trimmed.len;
    while (i > 0) {
        i -= 1;
        if (trimmed[i] == '\\' or trimmed[i] == '/') return trimmed[i + 1 ..];
    }
    return trimmed;
}

pub fn isSafePathSegment(s: []const u8) bool {
    if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |ch| {
        if (ch == '/' or ch == '\\' or ch == ':' or ch == '*' or ch == '?' or ch == '"' or ch == '<' or ch == '>' or ch == '|') {
            return false;
        }
    }
    return true;
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

test "hub store JSON round-trip and project creation" {
    const hub_root = ".zig-cache/kestrel-test/hub-store-test";
    const projects_root = ".zig-cache/kestrel-test/hub-projects-test";

    var store = HubStore.init(hub_root, "0.1.0", "bata-san/Kestrel");
    defer store.deinit();
    store.project_count = 0;

    const idx = try store.createProject("NeonBistro", projects_root, .pbr_studio, "v0.1.0", .rtx, .dlaa, "");
    try std.testing.expectEqual(@as(usize, 0), idx);
    try std.testing.expectEqual(@as(usize, 1), store.project_count);
    try std.testing.expectEqualStrings("NeonBistro", store.projects[0].name.slice());

    // Verify manifest file round-trip
    const manifest = try loadProjectManifest(std.testing.allocator, store.projects[0].path.slice());
    try std.testing.expectEqualStrings("NeonBistro", manifest.name.slice());
    try std.testing.expectEqual(TemplateKind.pbr_studio, manifest.template);
    try std.testing.expectEqual(RtPreference.rtx, manifest.rt_mode);
    try std.testing.expectEqual(UpscalerPreference.dlaa, manifest.upscaler);

    // Verify hub_state.json round-trip
    var json_buf: [16384]u8 = undefined;
    const serialized = try store.serializeJson(&json_buf);
    var reloaded: HubStore = .{};
    try reloaded.deserializeJson(std.testing.allocator, serialized);
    try std.testing.expectEqual(@as(usize, 1), reloaded.project_count);
    try std.testing.expectEqualStrings("NeonBistro", reloaded.projects[0].name.slice());
}

test "parseReleasesListJson parses multiple releases and skips drafts" {
    const sample =
        \\[
        \\  {
        \\    "tag_name": "v0.2.0-rc.1",
        \\    "name": "Kestrel v0.2.0-rc.1",
        \\    "published_at": "2026-11-30T10:00:00Z",
        \\    "draft": false,
        \\    "prerelease": true,
        \\    "assets": [
        \\      {"name": "kestrel-windows-x86_64.exe", "size": 6900000, "browser_download_url": "https://github.com/bata-san/Kestrel/releases/download/v0.2.0-rc.1/kestrel-windows-x86_64.exe"},
        \\      {"name": "SHA256SUMS.txt", "size": 186, "browser_download_url": "https://github.com/bata-san/Kestrel/releases/download/v0.2.0-rc.1/SHA256SUMS.txt"}
        \\    ]
        \\  },
        \\  {
        \\    "tag_name": "v0.9.9-draft",
        \\    "draft": true,
        \\    "prerelease": false,
        \\    "assets": []
        \\  },
        \\  {
        \\    "tag_name": "v0.1.0",
        \\    "name": "Kestrel v0.1.0",
        \\    "published_at": "2026-11-29T09:57:34Z",
        \\    "draft": false,
        \\    "prerelease": false,
        \\    "assets": [
        \\      {"name": "kestrel-windows-x86_64.exe", "size": 6826496, "browser_download_url": "https://github.com/bata-san/Kestrel/releases/download/v0.1.0/kestrel-windows-x86_64.exe"},
        \\      {"name": "SHA256SUMS.txt", "size": 186, "browser_download_url": "https://github.com/bata-san/Kestrel/releases/download/v0.1.0/SHA256SUMS.txt"}
        \\    ]
        \\  }
        \\]
    ;
    var list: [max_remote_releases]RemoteRelease = @splat(.{});
    const count = try parseReleasesListJson(std.testing.allocator, sample, &list);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("v0.2.0-rc.1", list[0].tag.slice());
    try std.testing.expect(list[0].prerelease);
    try std.testing.expectEqualStrings("2026-11-30", list[0].published_date.slice());
    try std.testing.expectEqualStrings("v0.1.0", list[1].tag.slice());
    try std.testing.expect(!list[1].prerelease);
    try std.testing.expectEqual(@as(u64, 6826496), list[1].exe_size);
}
