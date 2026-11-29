const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const ecs = @import("ecs/root.zig");
const scene_mod = @import("scene/root.zig");
const runtime_mod = @import("runtime.zig");
const Arena = core.memory.Arena;

pub const abi_version: u32 = 2;
pub const max_signals: usize = 64;

/// C-ABI event message bridging UI StateMachine/Timeline custom signals and Zig scripts.
pub const Signal = extern struct {
    target_node: u32,
    signal_id: u32,
    payload: [4]f32 = .{ 0, 0, 0, 0 },
};

/// C-ABI 3D vector for script <-> ECS Transform interop.
pub const Vec3C = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
};

/// Engine-owned C-ABI callback table passed into Zig game/script DLLs.
/// Persistent script state lives in `state_memory` (owned by Kestrel's Arena),
/// so live DLL hot-reloads preserve all runtime gameplay and UI state cleanly.
pub const HostApi = extern struct {
    abi_version: u32 = abi_version,
    _pad: u32 = 0,
    host_ctx: *anyopaque,
    state_memory: [*]u8,
    state_size: usize,

    emit_signal: *const fn (ctx: *anyopaque, signal: *const Signal) callconv(.c) void,
    log_message: *const fn (ctx: *anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void,
    /// Returns opaque entity handle (`u64`, `0` if not found) by GameObject name.
    find_game_object: *const fn (ctx: *anyopaque, name_ptr: [*]const u8, name_len: usize) callconv(.c) u64,
    get_position: *const fn (ctx: *anyopaque, entity_raw: u64, out_pos: *Vec3C) callconv(.c) u32,
    set_position: *const fn (ctx: *anyopaque, entity_raw: u64, pos: *const Vec3C) callconv(.c) u32,
};

/// Function table exported by every Zig game/script DLL (`export fn kestrel_script_api()`).
pub const ScriptVTable = extern struct {
    abi_version: u32 = abi_version,
    _pad: u32 = 0,
    state_bytes: usize = 0,

    init: *const fn (host: *const HostApi) callconv(.c) void,
    on_reload: *const fn (host: *const HostApi) callconv(.c) void,
    fixed_update: *const fn (host: *const HostApi, dt: f32) callconv(.c) void,
    update: *const fn (host: *const HostApi, dt: f32) callconv(.c) void,
    on_signal: *const fn (host: *const HostApi, signal: *const Signal) callconv(.c) void,
    shutdown: *const fn (host: *const HostApi) callconv(.c) void,
};

pub const ExportFn = *const fn () callconv(.c) *const ScriptVTable;
pub const export_symbol_name: [*:0]const u8 = "kestrel_script_api";

/// Zero-allocation fixed-capacity ring buffer for UI <-> Script signals.
pub const SignalQueue = struct {
    items: [max_signals]Signal = undefined,
    head: usize = 0,
    count: usize = 0,

    pub fn push(self: *SignalQueue, sig: Signal) bool {
        if (self.count >= max_signals) return false;
        const slot = (self.head + self.count) % max_signals;
        self.items[slot] = sig;
        self.count += 1;
        return true;
    }

    pub fn pop(self: *SignalQueue) ?Signal {
        if (self.count == 0) return null;
        const sig = self.items[self.head];
        self.head = (self.head + 1) % max_signals;
        self.count -= 1;
        return sig;
    }
};

/// Manages a Zig-compiled game/script module with zero-alloc frame stepping,
/// engine-owned state persistence, ECS GameObject bindings, and Windows shadow-copy DLL hot-reloading.
pub const ScriptHost = struct {
    state_buf: []u8,
    vtable: ?*const ScriptVTable = null,
    dll: ?platform.library.Library = null,
    generation: u32 = 0,
    reload_count: u32 = 0,

    dll_source_path: [256]u8 = undefined,
    dll_source_len: usize = 0,
    shadow_dir: [256]u8 = undefined,
    shadow_dir_len: usize = 0,

    outgoing_signals: SignalQueue = .{},
    last_log_len: usize = 0,
    runtime: ?*runtime_mod.EngineRuntime = null,

    pub fn init(persistent: *Arena, state_capacity: usize) !ScriptHost {
        const buf = try persistent.allocSlice(u8, state_capacity);
        @memset(buf, 0);
        return .{ .state_buf = buf };
    }

    pub fn attachRuntime(self: *ScriptHost, rt: *runtime_mod.EngineRuntime) void {
        self.runtime = rt;
    }

    /// Binds a statically linked Zig script (used for Shipping builds and unit tests).
    pub fn bindStatic(self: *ScriptHost, vtable: *const ScriptVTable) !void {
        if (vtable.abi_version != abi_version) return error.IncompatibleScriptAbi;
        if (vtable.state_bytes > self.state_buf.len) return error.ScriptStateTooLarge;
        const first_bind = (self.vtable == null);
        self.vtable = vtable;
        const api = self.makeHostApi();
        if (first_bind) {
            vtable.init(&api);
        } else {
            self.reload_count += 1;
            vtable.on_reload(&api);
        }
    }

    /// Loads (or hot-reloads) a Zig-compiled game DLL from `dll_path` using a shadow copy
    /// in `shadow_dir` so `zig build game-dll` never hits Windows DLL/PDB file locks.
    pub fn loadDll(self: *ScriptHost, dll_path: []const u8, shadow_dir: []const u8) !void {
        if (dll_path.len >= self.dll_source_path.len or shadow_dir.len >= self.shadow_dir.len) {
            return error.PathTooLong;
        }
        @memcpy(self.dll_source_path[0..dll_path.len], dll_path);
        self.dll_source_len = dll_path.len;
        @memcpy(self.shadow_dir[0..shadow_dir.len], shadow_dir);
        self.shadow_dir_len = shadow_dir.len;

        try self.reloadDll();
    }

    pub fn reloadDll(self: *ScriptHost) !void {
        if (self.dll_source_len == 0) return error.NoDllConfigured;
        const src = self.dll_source_path[0..self.dll_source_len];
        const dir = self.shadow_dir[0..self.shadow_dir_len];

        self.generation +%= 1;
        var shadow_buf: [512]u8 = undefined;
        const shadow_path = std.fmt.bufPrint(&shadow_buf, "{s}/kestrel_game_gen_{d:0>4}.dll", .{ dir, self.generation }) catch return error.PathTooLong;

        try platform.library.Library.copyFileForHotReload(src, shadow_path);
        const new_lib = try platform.library.Library.openPath(shadow_path);
        errdefer new_lib.close();

        const raw_sym = new_lib.symbol(export_symbol_name) orelse return error.MissingScriptExport;
        const get_api: ExportFn = @ptrCast(@alignCast(raw_sym));
        const new_vtable = get_api();

        if (new_vtable.abi_version != abi_version) return error.IncompatibleScriptAbi;
        if (new_vtable.state_bytes > self.state_buf.len) return error.ScriptStateTooLarge;

        const was_loaded = (self.vtable != null);
        const old_dll = self.dll;

        self.dll = new_lib;
        self.vtable = new_vtable;
        if (old_dll) |lib| lib.close();

        const api = self.makeHostApi();
        if (was_loaded) {
            self.reload_count += 1;
            new_vtable.on_reload(&api);
        } else {
            new_vtable.init(&api);
        }
    }

    pub fn fixedUpdate(self: *ScriptHost, dt: f32) void {
        const vt = self.vtable orelse return;
        const api = self.makeHostApi();
        vt.fixed_update(&api, dt);
    }

    pub fn update(self: *ScriptHost, dt: f32) void {
        const vt = self.vtable orelse return;
        const api = self.makeHostApi();
        vt.update(&api, dt);
    }

    pub fn dispatchSignal(self: *ScriptHost, sig: Signal) void {
        const vt = self.vtable orelse return;
        const api = self.makeHostApi();
        vt.on_signal(&api, &sig);
    }

    pub fn popOutgoingSignal(self: *ScriptHost) ?Signal {
        return self.outgoing_signals.pop();
    }

    pub fn shutdown(self: *ScriptHost) void {
        if (self.vtable) |vt| {
            const api = self.makeHostApi();
            vt.shutdown(&api);
            self.vtable = null;
        }
        if (self.dll) |lib| {
            lib.close();
            self.dll = null;
        }
    }

    fn makeHostApi(self: *ScriptHost) HostApi {
        return .{
            .host_ctx = @ptrCast(self),
            .state_memory = self.state_buf.ptr,
            .state_size = self.state_buf.len,
            .emit_signal = hostEmitSignal,
            .log_message = hostLogMessage,
            .find_game_object = hostFindGameObject,
            .get_position = hostGetPosition,
            .set_position = hostSetPosition,
        };
    }

    fn hostEmitSignal(ctx: *anyopaque, sig: *const Signal) callconv(.c) void {
        const self: *ScriptHost = @ptrCast(@alignCast(ctx));
        _ = self.outgoing_signals.push(sig.*);
    }

    fn hostLogMessage(ctx: *anyopaque, _: [*]const u8, len: usize) callconv(.c) void {
        const self: *ScriptHost = @ptrCast(@alignCast(ctx));
        self.last_log_len = len;
    }

    fn hostFindGameObject(ctx: *anyopaque, name_ptr: [*]const u8, name_len: usize) callconv(.c) u64 {
        const self: *ScriptHost = @ptrCast(@alignCast(ctx));
        const rt = self.runtime orelse return 0;
        const e = rt.scene.findByName(name_ptr[0..name_len]) orelse return 0;
        return @as(u64, e.bits);
    }

    fn hostGetPosition(ctx: *anyopaque, entity_raw: u64, out_pos: *Vec3C) callconv(.c) u32 {
        const self: *ScriptHost = @ptrCast(@alignCast(ctx));
        const rt = self.runtime orelse return 0;
        if (entity_raw == 0) return 0;
        const e: ecs.Entity = .{ .bits = @truncate(entity_raw) };
        const lt = rt.scene.world.get(e, scene_mod.LocalTransform) orelse return 0;
        out_pos.* = .{ .x = lt.value.translation.x, .y = lt.value.translation.y, .z = lt.value.translation.z };
        return 1;
    }

    fn hostSetPosition(ctx: *anyopaque, entity_raw: u64, pos: *const Vec3C) callconv(.c) u32 {
        const self: *ScriptHost = @ptrCast(@alignCast(ctx));
        const rt = self.runtime orelse return 0;
        if (entity_raw == 0) return 0;
        const e: ecs.Entity = .{ .bits = @truncate(entity_raw) };
        const lt = rt.scene.world.getMut(e, scene_mod.LocalTransform) orelse return 0;
        lt.value.translation = core.math.Vec3.init(pos.x, pos.y, pos.z);
        return 1;
    }
};

test "ScriptHost preserves arena-owned state across hot-reload and routes UI signals" {
    const DemoState = extern struct {
        ticks: u32,
        accum_dt: f32,
        reloads: u32,
    };

    const DemoScript = struct {
        fn statePtr(host: *const HostApi) *DemoState {
            return @ptrCast(@alignCast(host.state_memory));
        }
        fn init(host: *const HostApi) callconv(.c) void {
            statePtr(host).* = .{ .ticks = 0, .accum_dt = 0, .reloads = 0 };
        }
        fn onReload(host: *const HostApi) callconv(.c) void {
            statePtr(host).reloads += 1;
        }
        fn fixedUpdate(host: *const HostApi, dt: f32) callconv(.c) void {
            const s = statePtr(host);
            s.ticks += 1;
            s.accum_dt += dt;
        }
        fn update(_: *const HostApi, _: f32) callconv(.c) void {}
        fn onSignal(host: *const HostApi, sig: *const Signal) callconv(.c) void {
            const reply: Signal = .{
                .target_node = sig.target_node,
                .signal_id = sig.signal_id + 100,
                .payload = .{ @floatFromInt(statePtr(host).ticks), 0, 0, 0 },
            };
            host.emit_signal(host.host_ctx, &reply);
        }
        fn shutdown(_: *const HostApi) callconv(.c) void {}

        const vtable: ScriptVTable = .{
            .state_bytes = @sizeOf(DemoState),
            .init = init,
            .on_reload = onReload,
            .fixed_update = fixedUpdate,
            .update = update,
            .on_signal = onSignal,
            .shutdown = shutdown,
        };
    };

    var arena = try Arena.init(1024 * 1024);
    defer arena.deinit() catch {};

    var host = try ScriptHost.init(&arena, 4096);
    defer host.shutdown();

    try host.bindStatic(&DemoScript.vtable);
    host.fixedUpdate(1.0 / 120.0);
    host.fixedUpdate(1.0 / 120.0);

    try host.bindStatic(&DemoScript.vtable);
    try std.testing.expectEqual(@as(u32, 1), host.reload_count);

    host.dispatchSignal(.{ .target_node = 7, .signal_id = 5 });
    const out = host.popOutgoingSignal().?;
    try std.testing.expectEqual(@as(u32, 7), out.target_node);
    try std.testing.expectEqual(@as(u32, 105), out.signal_id);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), out.payload[0], 1e-4);
}
