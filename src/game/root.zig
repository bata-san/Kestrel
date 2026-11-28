//! Sample hot-reloadable Kestrel game/script DLL (`zig build game-dll`).
//! State lives exclusively in the engine's persistent Arena (`host.state_memory`),
//! so rebuilding and reloading `kestrel_game.dll` preserves live gameplay and UI state.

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
}

fn gameUpdate(_: *const script.HostApi, _: f32) callconv(.c) void {}

fn gameOnSignal(host: *const script.HostApi, sig: *const script.Signal) callconv(.c) void {
    const s = getState(host);
    s.active_ui_state = sig.signal_id;

    // Echo confirmation back to the UI StateMachine / Timeline node.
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
