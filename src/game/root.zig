//! Sample hot-reloadable Kestrel game/script DLL (`zig build game-dll`).
//! State lives exclusively in the engine's persistent Arena (`host.state_memory`),
//! so rebuilding and reloading `kestrel_game.dll` preserves live gameplay state
//! while driving real ECS GameObjects via the C-ABI `HostApi`.

const engine = @import("engine");
const script = engine.script;

pub const GameState = extern struct {
    fixed_ticks: u64,
    elapsed_sec: f32,
    hot_reload_count: u32,
    active_ui_state: u32,
};

fn getState(host: *const script.HostApi) *GameState {
    return @ptrCast(@alignCast(host.state_memory));
}

fn gameInit(host: *const script.HostApi) callconv(.c) void {
    getState(host).* = .{
        .fixed_ticks = 0,
        .elapsed_sec = 0,
        .hot_reload_count = 0,
        .active_ui_state = 0,
    };
}

fn gameOnReload(host: *const script.HostApi) callconv(.c) void {
    getState(host).hot_reload_count += 1;
}

fn gameFixedUpdate(host: *const script.HostApi, dt: f32) callconv(.c) void {
    const s = getState(host);
    s.fixed_ticks += 1;
    s.elapsed_sec += dt;

    // Drive the live "Game Manager" ECS GameObject along a smooth figure-8 orbit
    const target_name = "Game Manager";
    const go = host.find_game_object(host.host_ctx, target_name.ptr, target_name.len);
    if (go != 0) {
        var pos: script.Vec3C = .{
            .x = @sin(s.elapsed_sec * 0.9) * 2.0,
            .y = 1.0 + @cos(s.elapsed_sec * 1.8) * 0.25,
            .z = @cos(s.elapsed_sec * 0.9) * 2.0,
        };
        _ = host.set_position(host.host_ctx, go, &pos);
    }
}

fn gameUpdate(_: *const script.HostApi, _: f32) callconv(.c) void {}

fn gameOnSignal(host: *const script.HostApi, sig: *const script.Signal) callconv(.c) void {
    const s = getState(host);
    s.active_ui_state = sig.signal_id;

    const reply: script.Signal = .{
        .target_node = sig.target_node,
        .signal_id = sig.signal_id,
        .payload = .{ s.elapsed_sec, @floatFromInt(s.hot_reload_count), 0, 0 },
    };
    host.emit_signal(host.host_ctx, &reply);
}

fn gameShutdown(_: *const script.HostApi) callconv(.c) void {}

const vtable: script.ScriptVTable = .{
    .abi_version = script.abi_version,
    .state_bytes = @sizeOf(GameState),
    .init = gameInit,
    .on_reload = gameOnReload,
    .fixed_update = gameFixedUpdate,
    .update = gameUpdate,
    .on_signal = gameOnSignal,
    .shutdown = gameShutdown,
};

export fn kestrel_script_api() callconv(.c) *const script.ScriptVTable {
    return &vtable;
}
