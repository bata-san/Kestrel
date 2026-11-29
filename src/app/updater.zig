const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const app_options = @import("app_options");

pub const asset_exe_name = if (app_options.default_hub) "kestrel-hub-windows-x86_64.exe" else "kestrel-windows-x86_64.exe";
pub const asset_checksums_name = "SHA256SUMS.txt";

pub const SemVer = struct {
    major: u32,
    minor: u32,
    patch: u32,
    prerelease: bool = false,

    pub fn parse(raw: []const u8) !SemVer {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        const s = if (std.mem.startsWith(u8, trimmed, "v") or std.mem.startsWith(u8, trimmed, "V"))
            trimmed[1..]
        else
            trimmed;
        if (s.len == 0) return error.InvalidSemVer;

        // Strip build metadata (+...) before checking prerelease (-...).
        const no_build = if (std.mem.findScalar(u8, s, '+')) |idx| s[0..idx] else s;
        const dash = std.mem.findScalar(u8, no_build, '-');
        const core_part = if (dash) |idx| no_build[0..idx] else no_build;

        var it = std.mem.splitScalar(u8, core_part, '.');
        const maj_s = it.next() orelse return error.InvalidSemVer;
        const min_s = it.next() orelse return error.InvalidSemVer;
        const pat_s = it.next() orelse return error.InvalidSemVer;
        if (it.next() != null) return error.InvalidSemVer;

        return .{
            .major = try std.fmt.parseUnsigned(u32, maj_s, 10),
            .minor = try std.fmt.parseUnsigned(u32, min_s, 10),
            .patch = try std.fmt.parseUnsigned(u32, pat_s, 10),
            .prerelease = dash != null,
        };
    }

    /// Returns true if `candidate` is strictly newer than `current` per SemVer 2.0.0 precedence.
    pub fn isNewer(current: SemVer, candidate: SemVer) bool {
        if (candidate.major != current.major) return candidate.major > current.major;
        if (candidate.minor != current.minor) return candidate.minor > current.minor;
        if (candidate.patch != current.patch) return candidate.patch > current.patch;
        // Stable release (prerelease == false) is newer than a prerelease of the same X.Y.Z.
        return current.prerelease and !candidate.prerelease;
    }
};

pub const ReleaseInfo = struct {
    tag: [64]u8 = @splat(0),
    tag_len: usize = 0,
    exe_url: [512]u8 = @splat(0),
    exe_url_len: usize = 0,
    checksums_url: [512]u8 = @splat(0),
    checksums_url_len: usize = 0,
    exe_size: u64 = 0,

    pub fn tagSlice(self: *const ReleaseInfo) []const u8 {
        return self.tag[0..self.tag_len];
    }

    pub fn exeUrlSlice(self: *const ReleaseInfo) []const u8 {
        return self.exe_url[0..self.exe_url_len];
    }

    pub fn checksumsUrlSlice(self: *const ReleaseInfo) []const u8 {
        return self.checksums_url[0..self.checksums_url_len];
    }
};

fn copyInto(dst: []u8, src: []const u8) !usize {
    if (src.len > dst.len) return error.FieldTooLong;
    @memcpy(dst[0..src.len], src);
    return src.len;
}

/// Parse GitHub `/repos/<owner>/<repo>/releases/latest` JSON payload for Kestrel's Windows binary and SHA256SUMS.txt.
pub fn parseReleaseJson(allocator: std.mem.Allocator, json_bytes: []const u8) !ReleaseInfo {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidReleaseJson;
    const obj = parsed.value.object;
    const tag_val = obj.get("tag_name") orelse return error.MissingTagName;
    if (tag_val != .string) return error.InvalidReleaseJson;

    var info: ReleaseInfo = .{};
    info.tag_len = try copyInto(&info.tag, tag_val.string);

    if (obj.get("assets")) |assets_val| {
        if (assets_val == .array) {
            for (assets_val.array.items) |item| {
                if (item != .object) continue;
                const name_v = item.object.get("name") orelse continue;
                const url_v = item.object.get("browser_download_url") orelse continue;
                if (name_v != .string or url_v != .string) continue;
                if (std.mem.eql(u8, name_v.string, asset_exe_name)) {
                    info.exe_url_len = try copyInto(&info.exe_url, url_v.string);
                    if (item.object.get("size")) |sz| {
                        if (sz == .integer and sz.integer >= 0) info.exe_size = @intCast(sz.integer);
                    }
                } else if (std.mem.eql(u8, name_v.string, asset_checksums_name)) {
                    info.checksums_url_len = try copyInto(&info.checksums_url, url_v.string);
                }
            }
        }
    }
    return info;
}

/// Find the expected 64-char lowercase hex SHA-256 checksum for `filename` inside a standard `SHA256SUMS.txt`.
pub fn findExpectedSha256(sums_text: []const u8, filename: []const u8) !([64]u8) {
    var lines = std.mem.splitScalar(u8, sums_text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len < 66) continue;
        const hash_part = line[0..64];
        var valid_hex = true;
        var lowered: [64]u8 = undefined;
        for (hash_part, 0..) |ch, i| {
            if (!std.ascii.isHex(ch)) {
                valid_hex = false;
                break;
            }
            lowered[i] = std.ascii.toLower(ch);
        }
        if (!valid_hex) continue;
        var rest = std.mem.trimStart(u8, line[64..], " \t");
        if (std.mem.startsWith(u8, rest, "*")) rest = rest[1..];
        if (std.mem.eql(u8, rest, filename)) return lowered;
    }
    return error.ChecksumEntryNotFound;
}

pub const CheckOutcome = enum(u32) {
    up_to_date,
    update_available,
};

pub const CheckResult = struct {
    outcome: CheckOutcome,
    release: ReleaseInfo,
};

/// Query GitHub Releases for the latest Kestrel version and compare with the embedded build version.
pub fn checkLatest(allocator: std.mem.Allocator, timeout_ms: u32) !CheckResult {
    var url_buf: [256]u8 = undefined;
    const api_url = try std.fmt.bufPrint(&url_buf, "https://api.github.com/repos/{s}/releases/latest", .{app_options.release_repo});
    var ua_buf: [128]u8 = undefined;
    const ua = try std.fmt.bufPrint(&ua_buf, "Kestrel/{s}", .{app_options.version});

    const body_buf = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(body_buf);

    const resp = try platform.http.getBytes(api_url, ua, "application/vnd.github+json", body_buf, timeout_ms);
    if (resp.status_code == 404) return error.NoReleasesPublished;
    if (resp.status_code != 200) return error.GitHubApiError;

    const release = try parseReleaseJson(allocator, resp.body);
    const current = try SemVer.parse(app_options.version);
    const latest = try SemVer.parse(release.tagSlice());
    return .{
        .outcome = if (SemVer.isNewer(current, latest)) .update_available else .up_to_date,
        .release = release,
    };
}

/// Download the release executable, cryptographically verify its SHA-256 against SHA256SUMS.txt,
/// and atomically swap the running Windows executable (saving backup to `.old` for cleanup on next launch).
pub fn applyUpdate(allocator: std.mem.Allocator, release: *const ReleaseInfo, progress: ?*platform.http.Progress) !void {
    const exe_url = release.exeUrlSlice();
    const sums_url = release.checksumsUrlSlice();
    if (exe_url.len == 0) return error.ReleaseBinaryMissing;
    if (sums_url.len == 0) return error.ReleaseChecksumsMissing;

    var ua_buf: [128]u8 = undefined;
    const ua = try std.fmt.bufPrint(&ua_buf, "Kestrel/{s}", .{app_options.version});

    // 1. Fetch mandatory SHA256SUMS.txt first.
    const sums_buf = try allocator.alloc(u8, 32 * 1024);
    defer allocator.free(sums_buf);
    const sums_resp = try platform.http.getBytes(sums_url, ua, "text/plain", sums_buf, 15_000);
    if (sums_resp.status_code != 200) return error.ChecksumDownloadFailed;
    const expected_sha = try findExpectedSha256(sums_resp.body, asset_exe_name);

    // 2. Resolve current executable path and stage download alongside it as `<exe>.new`.
    var exe_path_buf: [4096]u8 = undefined;
    const exe_path = try platform.process.currentExecutablePath(&exe_path_buf);

    var new_path_buf: [4128]u8 = undefined;
    const new_path = try std.fmt.bufPrint(&new_path_buf, "{s}.new", .{exe_path});
    var old_path_buf: [4128]u8 = undefined;
    const old_path = try std.fmt.bufPrint(&old_path_buf, "{s}.old", .{exe_path});

    platform.process.deleteIfExists(new_path);
    errdefer platform.process.deleteIfExists(new_path);

    // 3. Stream download with on-the-fly SHA-256 hashing.
    const dl = try platform.http.downloadToFile(exe_url, ua, new_path, 120_000, progress);
    if (dl.status_code != 200 or dl.bytes == 0) return error.BinaryDownloadFailed;
    if (!std.mem.eql(u8, &dl.sha256_hex, &expected_sha)) {
        core.log.write(.err, .app, .{
            .event = .update_checksum_mismatch,
            .expected = &expected_sha,
            .actual = &dl.sha256_hex,
        });
        return error.ChecksumMismatch;
    }

    // 4. Atomic Windows self-replace: rename running `.exe` -> `.old`, then move `.new` -> `.exe` (with rollback).
    platform.process.deleteIfExists(old_path);
    try platform.process.moveReplace(exe_path, old_path);
    platform.process.moveReplace(new_path, exe_path) catch |err| {
        platform.process.moveReplace(old_path, exe_path) catch {};
        return err;
    };

    core.log.write(.info, .app, .{
        .event = .update_applied,
        .from = app_options.version,
        .to = release.tagSlice(),
        .bytes = dl.bytes,
        .sha256 = &dl.sha256_hex,
    });
}

/// Remove leftover `.old` / `.new` staging artifacts created by a previous self-update.
pub fn cleanupOldBinary() void {
    var exe_path_buf: [4096]u8 = undefined;
    const exe_path = platform.process.currentExecutablePath(&exe_path_buf) catch return;
    var tmp_buf: [4128]u8 = undefined;
    if (std.fmt.bufPrint(&tmp_buf, "{s}.old", .{exe_path})) |old_path| {
        platform.process.deleteIfExists(old_path);
    } else |_| {}
    if (std.fmt.bufPrint(&tmp_buf, "{s}.new", .{exe_path})) |new_path| {
        platform.process.deleteIfExists(new_path);
    } else |_| {}
}

/// Relaunch the freshly swapped executable as a detached process.
pub fn relaunchSelf() !void {
    var exe_path_buf: [4096]u8 = undefined;
    const exe_path = try platform.process.currentExecutablePath(&exe_path_buf);
    try platform.process.spawnDetached(&.{exe_path});
}

pub const UiStatus = enum(u32) {
    idle = 0,
    checking = 1,
    up_to_date = 2,
    update_available = 3,
    downloading = 4,
    ready_to_restart = 5,
    failed = 6,
};

/// Lock-free, zero-per-frame-allocation background auto-update controller for interactive windowed sessions.
pub const BackgroundUpdater = struct {
    status: std.atomic.Value(u32) = std.atomic.Value(u32).init(@intFromEnum(UiStatus.idle)),
    progress: platform.http.Progress = .{},
    release: ReleaseInfo = .{},
    thread: ?std.Thread = null,

    pub fn currentStatus(self: *const BackgroundUpdater) UiStatus {
        return @enumFromInt(self.status.load(.acquire));
    }

    pub fn latestTag(self: *const BackgroundUpdater) []const u8 {
        const st = self.currentStatus();
        if (st == .update_available or st == .downloading or st == .ready_to_restart)
            return self.release.tagSlice();
        return "";
    }

    pub fn progressPercent(self: *const BackgroundUpdater) u32 {
        return self.progress.percent.load(.acquire);
    }

    pub fn startCheck(self: *BackgroundUpdater) void {
        if (self.thread != null) return;
        self.status.store(@intFromEnum(UiStatus.checking), .release);
        self.thread = std.Thread.spawn(.{}, checkWorker, .{self}) catch {
            self.status.store(@intFromEnum(UiStatus.idle), .release);
            return;
        };
    }

    pub fn startDownload(self: *BackgroundUpdater) void {
        if (self.currentStatus() != .update_available) return;
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.status.store(@intFromEnum(UiStatus.downloading), .release);
        self.thread = std.Thread.spawn(.{}, downloadWorker, .{self}) catch {
            self.status.store(@intFromEnum(UiStatus.failed), .release);
            return;
        };
    }

    pub fn deinit(self: *BackgroundUpdater) void {
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn checkWorker(self: *BackgroundUpdater) void {
        var arena = core.memory.Arena.init(null) catch {
            self.status.store(@intFromEnum(UiStatus.idle), .release);
            return;
        };
        defer arena.deinit() catch {};
        const res = checkLatest(arena.allocator(), 5_000) catch {
            // Silent on offline / rate-limit / no releases yet so startup never feels noisy.
            self.status.store(@intFromEnum(UiStatus.idle), .release);
            return;
        };
        if (res.outcome == .update_available and res.release.exeUrlSlice().len != 0 and res.release.checksumsUrlSlice().len != 0) {
            self.release = res.release;
            self.status.store(@intFromEnum(UiStatus.update_available), .release);
            core.log.write(.info, .app, .{
                .event = .update_available,
                .current = app_options.version,
                .latest = self.release.tagSlice(),
            });
        } else {
            self.status.store(@intFromEnum(UiStatus.up_to_date), .release);
        }
    }

    fn downloadWorker(self: *BackgroundUpdater) void {
        var arena = core.memory.Arena.init(null) catch {
            self.status.store(@intFromEnum(UiStatus.failed), .release);
            return;
        };
        defer arena.deinit() catch {};
        applyUpdate(arena.allocator(), &self.release, &self.progress) catch |err| {
            core.log.write(.err, .app, .{ .event = .update_failed, .reason = err });
            self.status.store(@intFromEnum(UiStatus.failed), .release);
            return;
        };
        self.status.store(@intFromEnum(UiStatus.ready_to_restart), .release);
    }
};

test "SemVer parsing and precedence" {
    const v010 = try SemVer.parse("0.1.0");
    const v011 = try SemVer.parse("v0.1.1");
    const v020rc = try SemVer.parse("v0.2.0-rc.1");
    const v020 = try SemVer.parse("v0.2.0+build42");

    try std.testing.expect(SemVer.isNewer(v010, v011));
    try std.testing.expect(!SemVer.isNewer(v011, v010));
    try std.testing.expect(!SemVer.isNewer(v010, v010));
    try std.testing.expect(SemVer.isNewer(v011, v020rc));
    try std.testing.expect(SemVer.isNewer(v020rc, v020));
    try std.testing.expect(!SemVer.isNewer(v020, v020rc));
    try std.testing.expectError(error.InvalidSemVer, SemVer.parse("v1.2"));
}

test "parseReleaseJson extracts windows binary and SHA256SUMS" {
    const sample =
        \\{
        \\  "tag_name": "v0.2.0",
        \\  "assets": [
        \\    {"name": "kestrel-windows-x86_64.zip", "size": 9000000, "browser_download_url": "https://github.com/bata-san/Kestrel/releases/download/v0.2.0/kestrel-windows-x86_64.zip"},
        \\    {"name": "kestrel-windows-x86_64.exe", "size": 6500000, "browser_download_url": "https://github.com/bata-san/Kestrel/releases/download/v0.2.0/kestrel-windows-x86_64.exe"},
        \\    {"name": "SHA256SUMS.txt", "size": 256, "browser_download_url": "https://github.com/bata-san/Kestrel/releases/download/v0.2.0/SHA256SUMS.txt"}
        \\  ]
        \\}
    ;
    const info = try parseReleaseJson(std.testing.allocator, sample);
    try std.testing.expectEqualStrings("v0.2.0", info.tagSlice());
    try std.testing.expectEqual(@as(u64, 6500000), info.exe_size);
    try std.testing.expectEqualStrings("https://github.com/bata-san/Kestrel/releases/download/v0.2.0/kestrel-windows-x86_64.exe", info.exeUrlSlice());
    try std.testing.expectEqualStrings("https://github.com/bata-san/Kestrel/releases/download/v0.2.0/SHA256SUMS.txt", info.checksumsUrlSlice());
}

test "findExpectedSha256 parses standard and binary-mode checksum lines" {
    const sums =
        "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef *kestrel-windows-x86_64.exe\r\n" ++
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  kestrel-windows-x86_64.zip\n";
    const h1 = try findExpectedSha256(sums, asset_exe_name);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", &h1);
    try std.testing.expectError(error.ChecksumEntryNotFound, findExpectedSha256(sums, "missing.exe"));
}
