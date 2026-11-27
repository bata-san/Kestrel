const std = @import("std");
const options = @import("shader_options");
const manifest = @import("shader_manifest");
const platform = @import("platform");
const file = platform.file;
const time = platform.time;
const core = @import("core");
const rhi = @import("rhi");
const pipelines = @import("shader_pipelines.zig");
const gpu = @import("gpu_types.zig");

pub const enabled = options.reload;
const path_capacity = 4096;
const max_shader_size = 1024 * 1024;
const debounce_ns = 40 * std.time.ns_per_ms;

pub const Reload = struct {
    source: []const u8,
    work: []const u8,
    watch: platform.directory_watch.Watch,
    jobs: *core.jobs.Scheduler,
    buffers: [manifest.permutations.len][]align(4) u8,
    codes: pipelines.Codes = undefined,
    success: bool = false,
    counter: core.jobs.Counter = .{},
    phase: enum { idle, compiling, building } = .idle,
    replacement: pipelines.Handles = .{},
    first_change: ?time.Ticks = null,
    last_change: time.Ticks = 0,
    compiling_change: time.Ticks = 0,
    generation: u64 = 0,
    failures: u64 = 0,
    watch_failed: bool = false,

    /// Storage is allocated up front and kept alive through the last compile job.
    pub fn init(arena: *core.memory.Arena, source: []const u8) !*Reload {
        const self = try arena.create(Reload);
        var temp: [path_capacity - 128]u8 = undefined;
        const root = try file.tempPath(&temp);
        self.* = .{
            .source = source,
            .work = try std.fmt.allocPrint(arena.allocator(), "{s}/Kestrel-shaders-{d}-{d}", .{ root, file.processId(), time.now() }),
            .watch = undefined,
            .jobs = undefined,
            .buffers = undefined,
        };
        try self.watch.init(source);
        errdefer self.watch.deinit();
        errdefer self.removeWork();
        try self.writeDeclarations();
        for (&self.buffers) |*storage| {
            const words = try arena.allocSlice(u32, max_shader_size / 4);
            storage.* = std.mem.sliceAsBytes(words);
        }
        self.jobs = try core.jobs.Scheduler.init(arena, .{
            .worker_count = 1,
            .job_pool_capacity = 8,
            .deque_capacity = 8,
            .global_queue_capacity = 8,
        });
        return self;
    }

    pub fn deinit(self: *Reload) void {
        self.jobs.wait(&self.counter);
        self.replacement.retire();
        self.jobs.deinit();
        self.watch.deinit();
        self.removeWork();
    }

    pub fn initialCodes(self: *Reload) !pipelines.Codes {
        try self.startCompile();
        self.jobs.wait(&self.counter);
        if (!self.success) return error.InitialShaderCompileFailed;
        return self.codes;
    }

    pub fn poll(self: *Reload, format: rhi.Format, active: *pipelines.Handles) !bool {
        const changed = self.watch.poll() catch |err| changed: {
            if (!self.watch_failed) {
                core.log.write(.warn, .app, .{ .event = .shader_watch_failed, .reason = err });
                self.watch_failed = true;
            }
            break :changed false;
        };
        if (changed) {
            self.watch_failed = false;
            self.last_change = time.now();
            if (self.first_change == null) self.first_change = self.last_change;
        }
        switch (self.phase) {
            .idle => {
                if (self.first_change == null or time.ticksToNs(time.now() - self.last_change) < debounce_ns) return false;
                try self.startCompile();
                self.phase = .compiling;
            },
            .compiling => {
                if (!self.counter.isZero()) return false;
                if (self.last_change != self.compiling_change) {
                    self.finishAttempt();
                    return false;
                }
                if (!self.success) {
                    self.failures += 1;
                    self.finishAttempt();
                    return false;
                }
                self.replacement = pipelines.request(format, self.codes) catch |err| {
                    self.generationFailed(err);
                    return false;
                };
                self.phase = .building;
            },
            .building => {
                if (!(self.replacement.ready() catch |err| {
                    self.generationFailed(err);
                    return false;
                })) return false;
                // If another edit arrived during compilation, compile the newer snapshot first.
                if (self.last_change != self.compiling_change) {
                    self.replacement.retire();
                    self.replacement = .{};
                    self.finishAttempt();
                    return false;
                }
                const old = active.*;
                active.* = self.replacement;
                self.replacement = .{};
                old.retire();
                self.generation += 1;
                core.log.write(.info, .app, .{
                    .event = .shader_reload_applied,
                    .generation = self.generation,
                    .elapsed_ns = time.ticksToNs(time.now() - self.first_change.?),
                });
                self.finishAttempt();
                return true;
            },
        }
        return false;
    }

    fn startCompile(self: *Reload) !void {
        self.compiling_change = self.last_change;
        try self.jobs.runOne(core.jobs.JobDesc.fromPtr(compileJob, self), &self.counter);
    }

    fn finishAttempt(self: *Reload) void {
        if (self.last_change == self.compiling_change) self.first_change = null;
        self.phase = .idle;
    }

    fn generationFailed(self: *Reload, err: anyerror) void {
        core.log.write(.err, .app, .{ .event = .shader_pipeline_reload_failed, .reason = err });
        self.failures += 1;
        self.replacement.retire();
        self.replacement = .{};
        self.finishAttempt();
    }

    fn compileJob(data: *anyopaque) void {
        const self: *Reload = @ptrCast(@alignCast(data));
        self.success = false;
        for (manifest.permutations, 0..) |variant, index| {
            self.codes[index] = self.compile(variant, self.buffers[index]) catch |err| {
                core.log.write(.err, .app, .{ .event = .shader_compile_failed, .shader = variant.name, .reason = err });
                return;
            };
        }
        self.success = true;
    }

    fn compile(self: *const Reload, variant: manifest.Permutation, storage: []align(4) u8) ![]align(4) const u8 {
        var source_buf: [path_capacity]u8 = undefined;
        const source = try std.fmt.bufPrint(&source_buf, "{s}/{s}", .{ self.source, variant.shader.file });
        var binary_buf: [path_capacity]u8 = undefined;
        const binary = try std.fmt.bufPrint(&binary_buf, "{s}/shader.spv", .{self.work});
        var capture_buf: [path_capacity]u8 = undefined;
        const capture = try std.fmt.bufPrint(&capture_buf, "{s}/compiler.log", .{self.work});
        var argv: [64][]const u8 = undefined;
        var len: usize = 0;
        const args = [_][]const u8{
            options.slang, source,                         "-target", "spirv",              "-profile",           manifest.profile(variant.shader),
            "-stage",      @tagName(variant.shader.stage), "-entry",  variant.shader.entry, manifest.scalar_flag, "-I",
            self.work,     "-o",                           binary,
        };
        @memcpy(argv[0..args.len], &args);
        len += args.len;
        if (options.debug_info) {
            argv[len] = "-g";
            len += 1;
        }
        if (variant.defines.len > argv.len - len) return error.TooManySpecializationConstants;
        var defines: [argv.len][192]u8 = undefined;
        for (variant.defines) |constant| {
            argv[len] = try std.fmt.bufPrint(&defines[len], "-D{s}={s}", .{ constant.name, constant.value });
            len += 1;
        }
        try runCompiler(argv[0..len], capture, variant.name);
        const validate = [_][]const u8{options.validator} ++ manifest.validator_args;
        try runCompiler(&(validate ++ .{binary}), capture, variant.name);
        const input = try file.File.openRead(binary);
        defer input.close();
        const bytes = storage[0..(try input.readToEnd(storage)).len];
        try manifest.checkSpirv(bytes);
        return bytes;
    }

    fn runCompiler(args: []const []const u8, capture: []const u8, shader: []const u8) !void {
        var diagnostics: [768]u8 = undefined;
        const result = try platform.process.run(args, capture, &diagnostics, 10_000);
        if (result.exit_code != 0 or result.output.len != 0) {
            const fields = .{
                .event = .shader_compiler_output,
                .shader = shader,
                .exit_code = result.exit_code,
                .message = result.output,
            };
            if (result.exit_code != 0) core.log.write(.err, .app, fields) else core.log.write(.info, .app, fields);
        }
        if (result.exit_code != 0) return error.ShaderCompilerFailed;
    }

    fn writeDeclarations(self: *const Reload) !void {
        var path: [path_capacity]u8 = undefined;
        const generated = try std.fmt.bufPrint(&path, "{s}/gpu_types.slang", .{self.work});
        const output = try file.File.create(generated);
        defer output.close();
        try output.writeAll(gpu.declarations);
    }

    fn removeWork(self: *const Reload) void {
        for ([_][]const u8{ "gpu_types.slang", "shader.spv", "compiler.log" }) |name| {
            var path: [path_capacity]u8 = undefined;
            const target = std.fmt.bufPrint(&path, "{s}/{s}", .{ self.work, name }) catch unreachable;
            file.delete(target);
        }
        file.removeDirectory(self.work);
    }
};
