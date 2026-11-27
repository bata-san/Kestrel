const std = @import("std");
const platform = @import("platform");
const core = @import("core");

const Arena = core.memory.Arena;
const Scheduler = core.jobs.Scheduler;
const time = platform.time;
const thread = platform.thread;

const Vec4 = @Vector(4, f32);

const Mat4 = extern struct {
    c0: [4]f32,
    c1: [4]f32,
    c2: [4]f32,
    c3: [4]f32,
};

const TransformCtx = struct {
    matrices: []const Mat4,
    inputs: []const [4]f32,
    outputs: [][4]f32,
};

fn transformChunk(ctx: TransformCtx, start: usize, end: usize) void {
    for (start..end) |i| {
        const m = ctx.matrices[i];
        const v = ctx.inputs[i];
        const c0: Vec4 = m.c0;
        const c1: Vec4 = m.c1;
        const c2: Vec4 = m.c2;
        const c3: Vec4 = m.c3;
        const vx: Vec4 = @splat(v[0]);
        const vy: Vec4 = @splat(v[1]);
        const vz: Vec4 = @splat(v[2]);
        const vw: Vec4 = @splat(v[3]);
        const res = c0 * vx + c1 * vy + c2 * vz + c3 * vw;
        ctx.outputs[i] = res;
    }
}

fn checksum(outputs: []const [4]f32) f64 {
    var acc: f64 = 0.0;
    for (outputs) |v| {
        acc += @as(f64, v[0]) + @as(f64, v[1]) + @as(f64, v[2]) + @as(f64, v[3]);
    }
    return acc;
}

const BenchResult = struct {
    min_ms: f64,
    median_ms: f64,
    avg_ms: f64,
    sum: f64,
};

fn measure(sched: ?*Scheduler, ctx: TransformCtx, warmup: usize, iterations: usize) BenchResult {
    var samples: [128]f64 = undefined;
    const iters = @min(iterations, samples.len);

    for (0..warmup) |_| {
        if (sched) |s| {
            s.parallelFor(ctx.inputs.len, null, ctx, transformChunk);
        } else {
            transformChunk(ctx, 0, ctx.inputs.len);
        }
    }

    var total_ms: f64 = 0.0;
    var min_ms: f64 = std.math.inf(f64);
    for (0..iters) |i| {
        const t0 = time.now();
        if (sched) |s| {
            s.parallelFor(ctx.inputs.len, null, ctx, transformChunk);
        } else {
            transformChunk(ctx, 0, ctx.inputs.len);
        }
        const dt_ms = time.ticksToSeconds(time.now() - t0) * 1000.0;
        samples[i] = dt_ms;
        total_ms += dt_ms;
        if (dt_ms < min_ms) min_ms = dt_ms;
    }

    std.mem.sort(f64, samples[0..iters], {}, std.sort.asc(f64));
    const median_ms = samples[iters / 2];

    return .{
        .min_ms = min_ms,
        .median_ms = median_ms,
        .avg_ms = total_ms / @as(f64, @floatFromInt(iters)),
        .sum = checksum(ctx.outputs),
    };
}

fn writeFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    platform.console.write(text);
}

pub fn main() !void {
    const count: usize = 100_000;
    const warmup: usize = 5;
    const iterations: usize = 50;

    var data_arena = try Arena.init(64 * 1024 * 1024);
    defer data_arena.deinit() catch unreachable;

    const matrices = try data_arena.allocSlice(Mat4, count);
    const inputs = try data_arena.allocSlice([4]f32, count);
    const outputs = try data_arena.allocSlice([4]f32, count);

    for (0..count) |i| {
        const f: f32 = @floatFromInt(i % 1024);
        const s = 0.001 * f;
        matrices[i] = .{
            .c0 = .{ 1.0 + s, 0.1, 0.0, 0.0 },
            .c1 = .{ -0.1, 1.0 - s, 0.2, 0.0 },
            .c2 = .{ 0.0, -0.2, 1.0 + s, 0.0 },
            .c3 = .{ f * 0.01, f * 0.02, f * 0.03, 1.0 },
        };
        inputs[i] = .{ 1.0 + s, 2.0 - s, 3.0 + s, 1.0 };
        outputs[i] = .{ 0.0, 0.0, 0.0, 0.0 };
    }

    const ctx = TransformCtx{
        .matrices = matrices,
        .inputs = inputs,
        .outputs = outputs,
    };

    const topo = thread.queryCpuTopology();
    const default_workers: u32 = if (topo.physical_cores > 1) topo.physical_cores - 1 else 1;

    writeFmt(
        "Kestrel jobs benchmark: {d} elements (Mat4 x Vec4 array approximation)\n",
        .{count},
    );
    writeFmt(
        "CPU topology: physical_cores={d}, logical_cores={d}, hybrid={}, p_cores={d}, default_workers={d}\n\n",
        .{ topo.physical_cores, topo.logical_cores, topo.is_hybrid, topo.p_core_count, default_workers },
    );

    const seq = measure(null, ctx, warmup, iterations);

    const Row = struct {
        label: []const u8,
        workers: u32,
        res: BenchResult,
    };

    var configs_buf: [6]u32 = undefined;
    var configs_len: usize = 0;
    const candidates = [_]u32{ 1, 2, 4, default_workers, 8 };
    for (candidates) |w| {
        if (w == 0) continue;
        var dup = false;
        for (configs_buf[0..configs_len]) |existing| {
            if (existing == w) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            configs_buf[configs_len] = w;
            configs_len += 1;
        }
    }
    std.mem.sort(u32, configs_buf[0..configs_len], {}, std.sort.asc(u32));

    var rows: [6]Row = undefined;
    var rows_len: usize = 0;

    for (configs_buf[0..configs_len]) |workers| {
        var sched_arena = try Arena.init(16 * 1024 * 1024);
        defer sched_arena.deinit() catch unreachable;

        const sched = try Scheduler.init(&sched_arena, .{ .worker_count = workers });
        defer sched.deinit();

        const used_before = sched_arena.stats().used;
        const res = measure(sched, ctx, warmup, iterations);
        const used_after = sched_arena.stats().used;

        if (used_before != used_after) {
            writeFmt("ERROR: unexpected arena allocation during benchmark!\n", .{});
            return error.UnexpectedAllocation;
        }
        if (@abs(res.sum - seq.sum) > 1e-2) {
            writeFmt("ERROR: checksum mismatch! seq={d:.4} par={d:.4}\n", .{ seq.sum, res.sum });
            return error.ChecksumMismatch;
        }

        rows[rows_len] = .{
            .label = if (workers == default_workers) "phys-1" else "fixed",
            .workers = workers,
            .res = res,
        };
        rows_len += 1;
    }

    writeFmt("\n| Config | Workers (+Main) | Min (ms) | Median (ms) | Avg (ms) | Speedup (vs Seq) |\n", .{});
    writeFmt("|---|---:|---:|---:|---:|---:|\n", .{});
    writeFmt("| sequential | 0 (1T) | {d:.4} | {d:.4} | {d:.4} | 1.00x |\n", .{
        seq.min_ms,
        seq.median_ms,
        seq.avg_ms,
    });
    for (rows[0..rows_len]) |row| {
        const speedup = seq.median_ms / row.res.median_ms;
        writeFmt("| {s} | {d} ({d}T) | {d:.4} | {d:.4} | {d:.4} | {d:.2}x |\n", .{
            row.label,
            row.workers,
            row.workers + 1,
            row.res.min_ms,
            row.res.median_ms,
            row.res.avg_ms,
            speedup,
        });
    }
}
