const builtin = @import("builtin");
const platform = @import("platform");
const std = @import("std");
const manifest = @import("shader_manifest");
const gpu = @import("gpu_types.zig");
const Value = std.json.Value;
const invalid = error.InvalidShaderReflection;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    const dir = std.Io.Dir.cwd();
    if (std.mem.eql(u8, args[1], "reload-test")) return runReloadTest(init, args[2]);
    if (std.mem.eql(u8, args[1], "compile")) {
        const argv = try allocator.alloc([]const u8, args.len - 1);
        @memcpy(argv[0 .. args.len - 3], args[3..]);
        argv[args.len - 3 ..][0..2].* = .{ "-depfile", args[2] };
        var child = try std.process.spawn(init.io, .{ .argv = argv });
        defer child.kill(init.io);
        const result = try child.wait(init.io);
        if (result != .exited or result.exited != 0) return error.ShaderCompileFailed;
        const spirv = try dir.readFileAlloc(init.io, args[args.len - 1], allocator, .limited(16 * 1024 * 1024));
        try manifest.checkSpirv(spirv);
        const raw = try dir.readFileAlloc(init.io, args[2], allocator, .limited(1024 * 1024));
        const normalized = try normalizeDependencies(allocator, raw);
        try dir.writeFile(init.io, .{ .sub_path = args[2], .data = normalized });
        return;
    }
    const bytes = try dir.readFileAlloc(init.io, args[1], allocator, .limited(1024 * 1024));
    const json = try std.json.parseFromSlice(Value, allocator, bytes, .{});
    try verify(json.value);
}

// Slang emits make-style escaped drive letters and backslashes. Zig accepts
// quoted prerequisites with forward slashes, including paths containing spaces.
fn normalizeDependencies(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const separator = std.mem.indexOf(u8, raw, ": ") orelse return error.InvalidShaderDepfile;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, "shader:");
    var quoted = false;
    var i = separator + 2;
    while (i < raw.len) : (i += 1) {
        var c = raw[i];
        if (std.ascii.isWhitespace(c)) {
            if (quoted) try out.append(allocator, '"');
            quoted = false;
            continue;
        }
        if (c == '\\' and i + 1 < raw.len) {
            i += 1;
            c = raw[i];
            if (c == '\\') c = '/';
        }
        if (!quoted) {
            try out.appendSlice(allocator, " \"");
            quoted = true;
        }
        try out.append(allocator, c);
    }
    if (quoted) try out.append(allocator, '"');
    try out.append(allocator, '\n');
    return out.items;
}

fn get(value: Value, key: []const u8) !Value {
    return if (value == .object) value.object.get(key) orelse invalid else invalid;
}

fn items(value: Value) ![]const Value {
    return if (value == .array) value.array.items else invalid;
}

fn named(array: Value, key: []const u8, name: []const u8) !Value {
    for (try items(array)) |item| {
        const tag = try get(item, key);
        if (tag == .string and std.mem.eql(u8, tag.string, name)) return item;
    }
    return invalid;
}

fn expectInt(value: Value, expected: usize, type_name: []const u8, property: []const u8) !void {
    if (value == .integer and value.integer == expected) return;
    std.log.err("{s} {s}: expected {d}, reflected {any}", .{ type_name, property, expected, value });
    return error.ShaderLayoutMismatch;
}

fn verify(root: Value) !void {
    const parameters = try get(root, "parameters");
    inline for (gpu.types) |T| {
        const type_name = comptime gpu.name(T);
        const parameter = try named(parameters, "name", "probe" ++ type_name);
        const wrapper = try get(try get(parameter, "type"), "resultType");
        const member = try named(try get(wrapper, "fields"), "name", "value");
        const actual = try get(member, "type");
        const size = try named(try get(actual, "sizes"), "kind", "uniform");
        try expectInt(try get(size, "value"), @sizeOf(T), type_name, "size");
        try expectInt(try get(size, "alignment"), @alignOf(T), type_name, "alignment");
        const fields = try get(actual, "fields");
        inline for (@typeInfo(T).@"struct".fields) |field| {
            const reflected = try named(fields, "name", field.name);
            const binding = try get(reflected, "binding");
            try expectInt(try get(binding, "offset"), @offsetOf(T, field.name), type_name, field.name ++ " offset");
            try expectInt(try get(binding, "size"), @sizeOf(field.type), type_name, field.name ++ " size");
        }
    }
}

fn runReloadTest(init: std.process.Init, executable: []const u8) !void {
    const allocator = init.arena.allocator();
    const dir = std.Io.Dir.cwd();
    var random: [12]u8 = undefined;
    init.io.random(&random);
    try dir.createDirPath(init.io, ".zig-cache/tmp");
    const scratch = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/shader-reload-{s}", .{std.fmt.bytesToHex(random, .lower)});
    try dir.createDir(init.io, scratch, .default_dir);
    defer dir.deleteTree(init.io, scratch) catch {};
    const source = try dir.openDir(init.io, "shaders", .{ .iterate = true });
    defer source.close(init.io);
    const target = try dir.openDir(init.io, scratch, .{});
    defer target.close(init.io);
    var entries = try source.walk(allocator);
    defer entries.deinit();
    while (try entries.next(init.io)) |entry| {
        switch (entry.kind) {
            .directory => try target.createDir(init.io, entry.path, .default_dir),
            .file => try entry.dir.copyFile(entry.basename, target, entry.path, init.io, .{}),
            else => {},
        }
    }
    const result = try std.process.run(allocator, init.io, .{
        .argv = &.{ executable, "--headless", "--frames", "5", "--shader-dir", scratch, "--gpu-test-shader-reload", "--check-zero-alloc", "--check-no-sync-pipeline", "--shader-debug-printf" },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    if (builtin.os.tag == .windows) {
        // Zig 0.16 treats inherited stderr as synchronous and panics if an
        // overlapped pipe returns STATUS_PENDING while relaying the child log.
        platform.console.write(result.stdout);
        platform.console.write(result.stderr);
    } else {
        std.debug.print("{s}{s}", .{ result.stdout, result.stderr });
    }
    if (result.term != .exited or result.term.exited != 0) return error.HotReloadGpuTestFailed;
    if (std.mem.indexOf(u8, result.stderr, "event=shader_compile_failed") == null or
        std.mem.indexOf(u8, result.stderr, "event=shader_compiler_output") == null)
        return error.ShaderCompileDiagnosticMissing;
    if (std.mem.indexOf(u8, result.stderr, "event=shader_debug_printf") == null or
        std.mem.indexOf(u8, result.stderr, "Kestrel triangle fragment") == null)
        return error.ShaderDebugPrintfMissing;
}
