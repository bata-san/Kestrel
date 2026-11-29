const std = @import("std");
const platform = @import("platform");
const icons = @import("../icons.zig");
const widgets = @import("../widgets.zig");

pub const max_entries = 64;
pub const max_name = 64;
pub const max_path = 256;

pub const FsEntry = struct {
    name_buf: [max_name]u8 = @splat(0),
    name_len: u8 = 0,
    is_dir: bool = false,
    size: u64 = 0,

    pub fn name(self: *const FsEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn icon(self: *const FsEntry) icons.Icon {
        if (self.is_dir) return .folder;
        const n = self.name();
        if (std.mem.endsWith(u8, n, ".zig")) return .code;
        if (std.mem.endsWith(u8, n, ".slang")) return .sparkles;
        if (std.mem.endsWith(u8, n, ".svg") or std.mem.endsWith(u8, n, ".png") or std.mem.endsWith(u8, n, ".dds")) return .layers;
        return .file;
    }

    pub fn tint(self: *const FsEntry) [4]f32 {
        if (self.is_dir) return widgets.Colors.amber;
        const n = self.name();
        if (std.mem.endsWith(u8, n, ".zig")) return widgets.Colors.emerald;
        if (std.mem.endsWith(u8, n, ".slang")) return widgets.Colors.purple;
        if (std.mem.endsWith(u8, n, ".svg")) return widgets.Colors.cyan;
        return widgets.Colors.text_mid;
    }
};

/// Real project filesystem browser powered by `platform.file.forEachEntry`.
/// Zero hardcoded fake trees: scans actual directories and files on disk.
pub const FileSystemBrowser = struct {
    cwd_buf: [max_path]u8 = @splat(0),
    cwd_len: usize = 0,
    entries: [max_entries]FsEntry = undefined,
    entry_count: usize = 0,
    selected_idx: ?usize = null,

    pub fn init(initial_dir: []const u8) FileSystemBrowser {
        var self: FileSystemBrowser = .{};
        self.navigate(initial_dir);
        return self;
    }

    pub fn cwd(self: *const FileSystemBrowser) []const u8 {
        return self.cwd_buf[0..self.cwd_len];
    }

    pub fn navigate(self: *FileSystemBrowser, dir: []const u8) void {
        const n = @min(dir.len, self.cwd_buf.len);
        @memcpy(self.cwd_buf[0..n], dir[0..n]);
        self.cwd_len = n;
        self.selected_idx = null;
        self.refresh();
    }

    pub fn navigateInto(self: *FileSystemBrowser, child_name: []const u8) void {
        var next_buf: [max_path]u8 = undefined;
        const cur = self.cwd();
        const next = if (std.mem.eql(u8, cur, "."))
            std.fmt.bufPrint(&next_buf, "{s}", .{child_name}) catch return
        else
            std.fmt.bufPrint(&next_buf, "{s}/{s}", .{ cur, child_name }) catch return;
        self.navigate(next);
    }

    pub fn navigateUp(self: *FileSystemBrowser) void {
        const cur = self.cwd();
        if (std.mem.eql(u8, cur, ".") or cur.len == 0) return;
        if (std.mem.lastIndexOfScalar(u8, cur, '/')) |idx| {
            var tmp: [max_path]u8 = undefined;
            @memcpy(tmp[0..idx], cur[0..idx]);
            self.navigate(tmp[0..idx]);
        } else {
            self.navigate(".");
        }
    }

    pub fn refresh(self: *FileSystemBrowser) void {
        self.entry_count = 0;
        const Collector = struct {
            browser: *FileSystemBrowser,
            fn onEntry(ctx: @This(), entry: platform.file.DirEntry) anyerror!void {
                if (ctx.browser.entry_count >= max_entries) return;
                // Skip hidden dot-dirs like .git / .zig-cache
                if (entry.name.len > 0 and entry.name[0] == '.') return;
                var item: FsEntry = .{
                    .is_dir = entry.is_directory,
                    .size = entry.size,
                };
                const n = @min(entry.name.len, max_name);
                @memcpy(item.name_buf[0..n], entry.name[0..n]);
                item.name_len = @intCast(n);
                ctx.browser.entries[ctx.browser.entry_count] = item;
                ctx.browser.entry_count += 1;
            }
        };

        platform.file.forEachEntry(self.cwd(), Collector{ .browser = self }, Collector.onEntry) catch {};

        // Sort directories first, then alphabetical
        const slice = self.entries[0..self.entry_count];
        std.mem.sort(FsEntry, slice, {}, struct {
            fn lessThan(_: void, a: FsEntry, b: FsEntry) bool {
                if (a.is_dir != b.is_dir) return a.is_dir;
                return std.mem.order(u8, a.name(), b.name()) == .lt;
            }
        }.lessThan);
    }
};
