const std = @import("std");
const model = @import("model.zig");

pub const TriggerKind = enum(u8) {
    pointer_enter,
    pointer_exit,
    pointer_down,
    pointer_up,
    timeline_end,
    custom_signal,
};

pub const EaseMode = enum(u8) {
    linear,
    cubic_bezier,
    spring,
};

pub const Transition = extern struct {
    from_state: u16,
    to_state: u16,
    trigger: TriggerKind,
    ease: EaseMode,
    _pad: [2]u8 = .{ 0, 0 },
    duration: f32 = 0.22,
    /// For `cubic_bezier`: (x1, y1, x2, y2). For `spring`: (stiffness, damping, mass, 0).
    params: [4]f32 = .{ 0.2, 0.0, 0.0, 1.0 },
};

pub const StateMachine = struct {
    current_state: u16 = 0,
    target_state: u16 = 0,
    elapsed: f32 = 0,
    active_transition: ?u16 = null,
    transitions: []const Transition = &.{},

    pub fn dispatch(self: *StateMachine, trigger: TriggerKind) bool {
        for (self.transitions, 0..) |tr, idx| {
            if (tr.from_state == self.current_state and tr.trigger == trigger) {
                self.target_state = tr.to_state;
                self.elapsed = 0;
                self.active_transition = @intCast(idx);
                return true;
            }
        }
        return false;
    }

    /// Advances the active transition and returns normalized progress (0..1, may overshoot on spring).
    pub fn step(self: *StateMachine, dt: f32) f32 {
        const idx = self.active_transition orelse return 1.0;
        const tr = self.transitions[idx];
        self.elapsed += dt;
        const t = if (tr.duration > 1e-5) @min(self.elapsed / tr.duration, 1.0) else 1.0;
        if (t >= 1.0) {
            self.current_state = self.target_state;
            self.active_transition = null;
            return 1.0;
        }
        return evaluateEase(tr.ease, tr.params, t);
    }
};

pub const PropertyTarget = enum(u8) {
    offset_x,
    offset_y,
    width,
    height,
    rotation,
    fill_rgba,
    border_rgba,
    radius,
    vibrancy,
    path_morph_weight,
};

pub const Keyframe = extern struct {
    time: f32,
    value: [4]f32,
    ease: EaseMode = .cubic_bezier,
    _pad: [3]u8 = .{ 0, 0, 0 },
    params: [4]f32 = .{ 0.25, 0.1, 0.25, 1.0 },
};

pub const Track = struct {
    node: model.NodeId,
    target: PropertyTarget,
    morph_from: model.PathId = .none,
    morph_to: model.PathId = .none,
    keyframes: []const Keyframe,
};

pub const SpringState = struct {
    value: f32 = 0,
    velocity: f32 = 0,

    /// Semi-implicit Euler spring damper for Apple-like responsive micro-interactions.
    pub fn step(self: *SpringState, target: f32, stiffness: f32, damping: f32, dt: f32) f32 {
        const force = (target - self.value) * stiffness - self.velocity * damping;
        self.velocity += force * dt;
        self.value += self.velocity * dt;
        return self.value;
    }
};

pub fn evaluateEase(mode: EaseMode, params: [4]f32, t_in: f32) f32 {
    const t = std.math.clamp(t_in, 0.0, 1.0);
    return switch (mode) {
        .linear => t,
        .cubic_bezier => cubicBezierY(params[0], params[1], params[2], params[3], t),
        .spring => blk: {
            // Analytic underdamped spring response normalized to t in [0, 1].
            const zeta = std.math.clamp(params[1] / (2.0 * @sqrt(@max(params[0], 1.0))), 0.15, 0.99);
            const omega = @sqrt(@max(params[0], 1.0)) * 0.45;
            const wd = omega * @sqrt(@max(1.0 - zeta * zeta, 1e-4));
            const env = @exp(-zeta * omega * t);
            break :blk 1.0 - env * (@cos(wd * t) + (zeta / @sqrt(1.0 - zeta * zeta)) * @sin(wd * t));
        },
    };
}

/// Evaluates all timeline tracks at `time_sec`, updating node styles, transforms,
/// and cubic Bezier morph targets without heap allocations.
pub fn evaluateTimeline(doc: *model.UiDocument, tracks: []const Track, time_sec: f32) void {
    for (tracks) |track| {
        if (track.keyframes.len == 0) continue;
        const val = sampleTrack(track.keyframes, time_sec);
        const node = doc.nodes.get(track.node) orelse continue;

        switch (track.target) {
            .offset_x => {
                const w = node.constraint.offset_max[0] - node.constraint.offset_min[0];
                node.constraint.offset_min[0] = val[0];
                node.constraint.offset_max[0] = val[0] + w;
            },
            .offset_y => {
                const h = node.constraint.offset_max[1] - node.constraint.offset_min[1];
                node.constraint.offset_min[1] = val[0];
                node.constraint.offset_max[1] = val[0] + h;
            },
            .width => node.constraint.offset_max[0] = node.constraint.offset_min[0] + val[0],
            .height => node.constraint.offset_max[1] = node.constraint.offset_min[1] + val[0],
            .rotation => node.constraint.rotation = val[0],
            .fill_rgba => node.style.fill_rgba = val,
            .border_rgba => node.style.border_rgba = val,
            .radius => node.style.radius = val,
            .vibrancy => node.style.vibrancy_amount = std.math.clamp(val[0], 0.0, 1.0),
            .path_morph_weight => {
                if (node.path.bits != 0 and track.morph_from.bits != 0 and track.morph_to.bits != 0) {
                    evaluatePathMorph(doc, node.path, track.morph_from, track.morph_to, val[0]);
                    node.flags.vector_dirty = true;
                }
            },
        }
    }
}

/// Interpolates cubic Bezier control points between two compatible VectorPaths.
pub fn evaluatePathMorph(
    doc: *model.UiDocument,
    dst: model.PathId,
    from_path: model.PathId,
    to_path: model.PathId,
    weight: f32,
) void {
    const a = doc.getCubicSegs(from_path);
    const b = doc.getCubicSegs(to_path);
    const d = doc.getCubicSegsMut(dst);
    const n = @min(a.len, @min(b.len, d.len));
    for (0..n) |i| {
        d[i].p0 = lerp2(a[i].p0, b[i].p0, weight);
        d[i].c1 = lerp2(a[i].c1, b[i].c1, weight);
        d[i].c2 = lerp2(a[i].c2, b[i].c2, weight);
        d[i].p3 = lerp2(a[i].p3, b[i].p3, weight);
    }
}

fn sampleTrack(keys: []const Keyframe, time_sec: f32) [4]f32 {
    if (time_sec <= keys[0].time) return keys[0].value;
    const last = keys[keys.len - 1];
    if (time_sec >= last.time) return last.value;

    for (0..keys.len - 1) |i| {
        const k0 = keys[i];
        const k1 = keys[i + 1];
        if (time_sec >= k0.time and time_sec <= k1.time) {
            const span = @max(k1.time - k0.time, 1e-6);
            const u = evaluateEase(k0.ease, k0.params, (time_sec - k0.time) / span);
            return .{
                k0.value[0] + (k1.value[0] - k0.value[0]) * u,
                k0.value[1] + (k1.value[1] - k0.value[1]) * u,
                k0.value[2] + (k1.value[2] - k0.value[2]) * u,
                k0.value[3] + (k1.value[3] - k0.value[3]) * u,
            };
        }
    }
    return last.value;
}

fn cubicBezierY(x1: f32, y1: f32, x2: f32, y2: f32, x: f32) f32 {
    // 4 Newton-Raphson iterations suffice for smooth UI easing curves.
    var u = x;
    for (0..4) |_| {
        const inv = 1.0 - u;
        const bx = 3.0 * inv * inv * u * x1 + 3.0 * inv * u * u * x2 + u * u * u;
        const dx = 3.0 * inv * inv * x1 + 6.0 * inv * u * (x2 - x1) + 3.0 * u * u * (1.0 - x2);
        if (@abs(dx) < 1e-5) break;
        u = std.math.clamp(u - (bx - x) / dx, 0.0, 1.0);
    }
    const inv = 1.0 - u;
    return 3.0 * inv * inv * u * y1 + 3.0 * inv * u * u * y2 + u * u * u;
}

fn lerp2(a: [2]f32, b: [2]f32, t: f32) [2]f32 {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
}
