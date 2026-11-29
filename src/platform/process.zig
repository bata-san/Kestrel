const std = @import("std");
const file = @import("file.zig");
const Handle = file.Handle;

const SecurityAttributes = extern struct {
    size: u32 = @sizeOf(SecurityAttributes),
    descriptor: ?*anyopaque = null,
    inherit: i32 = 1,
};

const StartupInfo = extern struct {
    size: u32 = @sizeOf(StartupInfo),
    reserved: ?[*]u16 = null,
    desktop: ?[*]u16 = null,
    title: ?[*]u16 = null,
    x: u32 = 0,
    y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    columns: u32 = 0,
    rows: u32 = 0,
    fill: u32 = 0,
    flags: u32 = 0x100, // STARTF_USESTDHANDLES
    show: u16 = 0,
    reserved_bytes: u16 = 0,
    reserved_data: ?[*]u8 = null,
    stdin: ?Handle = null,
    stdout: ?Handle = null,
    stderr: ?Handle = null,
};

const StartupInfoEx = extern struct {
    startup: StartupInfo,
    attributes: *anyopaque,
};

const ProcessInfo = extern struct { process: Handle, thread: Handle, pid: u32, tid: u32 };

extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, *const SecurityAttributes, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) i32;
extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) i32;
extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
extern "kernel32" fn CreateProcessW(?[*:0]const u16, [*:0]u16, ?*anyopaque, ?*anyopaque, i32, u32, ?*anyopaque, ?[*:0]const u16, *const StartupInfo, *ProcessInfo) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn TerminateProcess(Handle, u32) callconv(.winapi) i32;
extern "kernel32" fn GetExitCodeProcess(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn GetModuleFileNameW(?*anyopaque, [*]u16, u32) callconv(.winapi) u32;
extern "kernel32" fn MoveFileExW([*:0]const u16, [*:0]const u16, u32) callconv(.winapi) i32;
extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) i32;

pub const Result = struct { exit_code: u32, output: []const u8 };

/// Capture both output streams to a temporary file, preserving their order.
pub fn run(args: []const []const u8, capture_path: []const u8, output: []u8, timeout_ms: u32) !Result {
    var capture_buffer: [32768]u16 = undefined;
    const capture = try file.resolvePath(capture_path, &capture_buffer);
    var exe_buffer: [32768]u16 = undefined;
    const executable = try file.resolvePath(args[0], &exe_buffer);
    var command: [32768]u16 = undefined;
    const command_line = try prepareCommandLine(args, &command);
    const security: SecurityAttributes = .{};
    const stdin = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), 0x80000000, 3, &security, 3, 0x80, null);
    if (@intFromPtr(stdin) == file.invalid_handle) return error.ChildInputOpenFailed;
    defer _ = CloseHandle(stdin);

    var exit_code: u32 = 0;
    {
        const capture_handle = CreateFileW(capture, 0x40000000, 1, &security, 2, 0x80, null);
        if (@intFromPtr(capture_handle) == file.invalid_handle) return error.ChildOutputOpenFailed;
        defer _ = CloseHandle(capture_handle);
        const handles = [_]Handle{ stdin, capture_handle };
        var attribute_size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &attribute_size);
        var attribute_buffer: [512]u8 align(@alignOf(usize)) = undefined;
        if (attribute_size == 0 or attribute_size > attribute_buffer.len or
            InitializeProcThreadAttributeList(&attribute_buffer, 1, 0, &attribute_size) == 0)
            return error.ChildAttributesFailed;
        defer DeleteProcThreadAttributeList(&attribute_buffer);
        if (UpdateProcThreadAttribute(&attribute_buffer, 0, 0x00020002, &handles, @sizeOf(@TypeOf(handles)), null, null) == 0)
            return error.ChildAttributesFailed;

        const startup: StartupInfoEx = .{
            .startup = .{ .size = @sizeOf(StartupInfoEx), .stdin = stdin, .stdout = capture_handle, .stderr = capture_handle },
            .attributes = &attribute_buffer,
        };
        var process: ProcessInfo = undefined;
        if (CreateProcessW(executable, command_line.ptr, null, null, 1, 0x08000000 | 0x00080000, null, null, &startup.startup, &process) == 0)
            return error.ChildProcessCreateFailed;
        _ = CloseHandle(process.thread);
        defer _ = CloseHandle(process.process);
        if (WaitForSingleObject(process.process, timeout_ms) != 0) {
            _ = TerminateProcess(process.process, 1);
            _ = WaitForSingleObject(process.process, 0xffffffff);
            return error.ChildProcessWaitFailed;
        }
        if (GetExitCodeProcess(process.process, &exit_code) == 0) return error.ChildExitCodeFailed;
    }
    const captured = try file.File.openRead(capture_path);
    defer captured.close();
    const bytes = captured.readToEnd(output) catch |err| switch (err) {
        error.FileTooLarge => output,
        else => return err,
    };
    return .{ .exit_code = exit_code, .output = bytes };
}

/// Return the UTF-8 absolute path of the currently running executable.
pub fn currentExecutablePath(out: []u8) ![]const u8 {
    var wide: [32768]u16 = undefined;
    const len = GetModuleFileNameW(null, &wide, @intCast(wide.len));
    if (len == 0 or len >= wide.len) return error.ExecutablePathUnavailable;
    if (@as(usize, len) * 3 > out.len) return error.PathTooLong;
    const utf8_len = std.unicode.wtf16LeToWtf8(out, wide[0..len]);
    return out[0..utf8_len];
}

/// Atomically rename/move a file (supports replacing a running Windows executable via rename-to-backup).
pub fn moveReplace(src_path: []const u8, dst_path: []const u8) !void {
    var src_buf: [32768]u16 = undefined;
    var dst_buf: [32768]u16 = undefined;
    const src = try file.resolvePath(src_path, &src_buf);
    const dst = try file.resolvePath(dst_path, &dst_buf);
    const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
    const MOVEFILE_WRITE_THROUGH: u32 = 0x8;
    if (MoveFileExW(src, dst, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) == 0)
        return error.FileMoveFailed;
}

/// Best-effort file deletion (ignores missing files).
pub fn deleteIfExists(path: []const u8) void {
    var wide_buf: [32768]u16 = undefined;
    const wide = file.resolvePath(path, &wide_buf) catch return;
    _ = DeleteFileW(wide);
}

/// Launch a detached child process (used to relaunch Kestrel after an atomic self-update).
pub fn spawnDetached(args: []const []const u8) !void {
    return spawnDetachedInDir(args, null);
}

/// Launch a detached child process with an optional working directory.
pub fn spawnDetachedInDir(args: []const []const u8, cwd: ?[]const u8) !void {
    if (args.len == 0) return error.InvalidChildArgument;
    var exe_buffer: [32768]u16 = undefined;
    const executable = try file.resolvePath(args[0], &exe_buffer);
    var cwd_buffer: [32768]u16 = undefined;
    const cwd_wide: ?[*:0]const u16 = if (cwd) |dir| (try file.resolvePath(dir, &cwd_buffer)).ptr else null;
    var command: [32768]u16 = undefined;
    const command_line = try prepareCommandLine(args, &command);
    var startup: StartupInfo = .{ .flags = 0 };
    var process: ProcessInfo = undefined;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x00000200;
    if (CreateProcessW(executable, command_line.ptr, null, null, 0, CREATE_NEW_PROCESS_GROUP, null, cwd_wide, &startup, &process) == 0)
        return error.ChildProcessCreateFailed;
    _ = CloseHandle(process.thread);
    _ = CloseHandle(process.process);
}

/// Open a file or directory in Windows Explorer.
pub fn openInExplorer(path: []const u8) !void {
    var command: [32768]u16 = undefined;
    const command_line = try prepareCommandLine(&.{ "explorer.exe", path }, &command);
    var startup: StartupInfo = .{ .flags = 0 };
    var process: ProcessInfo = undefined;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x00000200;
    if (CreateProcessW(null, command_line.ptr, null, null, 0, CREATE_NEW_PROCESS_GROUP, null, null, &startup, &process) == 0)
        return error.ChildProcessCreateFailed;
    _ = CloseHandle(process.thread);
    _ = CloseHandle(process.process);
}

/// Open a new Windows Command Prompt rooted at `dir_path`.
pub fn openTerminalAt(dir_path: []const u8) !void {
    var cwd_buffer: [32768]u16 = undefined;
    const cwd_wide = try file.resolvePath(dir_path, &cwd_buffer);
    var command: [32768]u16 = undefined;
    const command_line = try prepareCommandLine(&.{"cmd.exe"}, &command);
    var startup: StartupInfo = .{ .flags = 0 };
    var process: ProcessInfo = undefined;
    const CREATE_NEW_CONSOLE: u32 = 0x00000010;
    if (CreateProcessW(null, command_line.ptr, null, null, 0, CREATE_NEW_CONSOLE, null, cwd_wide.ptr, &startup, &process) == 0)
        return error.ChildProcessCreateFailed;
    _ = CloseHandle(process.thread);
    _ = CloseHandle(process.process);
}

fn prepareCommandLine(args: []const []const u8, buffer: *[32768]u16) ![:0]u16 {
    var bytes: [32768]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    for (args, 0..) |arg, index| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidChildArgument;
        if (index != 0) try writer.writeByte(' ');
        try writer.writeByte('"');
        var backslashes: usize = 0;
        for (arg) |c| {
            if (c == '\\') {
                backslashes += 1;
                continue;
            }
            try writer.splatByteAll('\\', if (c == '"') backslashes * 2 + 1 else backslashes);
            backslashes = 0;
            try writer.writeByte(c);
        }
        try writer.splatByteAll('\\', backslashes * 2);
        try writer.writeByte('"');
    }
    const len = try std.unicode.wtf8ToWtf16Le(buffer[0 .. buffer.len - 1], writer.buffered());
    buffer[len] = 0;
    return buffer[0..len :0];
}
