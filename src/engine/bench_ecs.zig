//! `zig build bench-ecs -Doptimize=ReleaseFast`
//! LocalTransform -> WorldTransform update for 100k scene nodes in three
//! hierarchy levels, sequential and on the job system.

const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const engine = @import("engine");

const Arena = core.memory.Arena;
const CountingAllocator = core.memory.CountingAllocator;
const Scheduler = core.jobs.Scheduler;
const math = core.math;
const time = platform.time;
const thread = platform.thread;

const Scene = engine.scene.Scene(&.{});
const WorldTransform = engine.scene.WorldTransform;

const entity_count: usize = 100_000;
const roots: usize = 20_000;
const level1: usize = 30_000;
const warmup: usize = 10;
const iterations: usize = 100;

const Result = struct { min_ms: f64, median_ms: f64, avg_ms: f64 };

fn writeFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    platform.console.write(text);
}

fn measure(scene: *Scene, sched: ?*Scheduler) Result {
    var samples: [iterations]f64 = undefined;
    for (0..warmup) |_| scene.updateTransforms(sched);
    var total: f64 = 0;
    var min: f64 = std.math.inf(f64);
    for (&samples) |*sample| {
        const t0 = time.now();
        scene.updateTransforms(sched);
        const ms = time.ticksToSeconds(time.now() - t0) * 1000.0;
        sample.* = ms;
        total += ms;
        min = @min(min, ms);
    }
    std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
    return .{ .min_ms = min, .median_ms = samples[iterations / 2], .avg_ms = total / iterations };
}

fn checksum(scene: *Scene) f64 {
    var acc: f64 = 0;
    var q = scene.world.query(.{WorldTransform}, .{});
    while (q.next()) |chunk| {
        for (chunk.read(WorldTransform)) |w| {
            for (w.matrix.m) |v| acc += v;
        }
    }
    return acc;
}

pub fn main() !void {
    var arena = try Arena.init(1024 * 1024 * 1024);
    defer arena.deinit() catch unreachable;
    var counting = CountingAllocator.init(arena.allocator());

    var scene = try Scene.init(counting.allocator(), .{ .world = .{
        .max_entities = 131072,
        .max_chunks = 2048,
        .reserve_chunks = 1024,
    } });
    defer scene.deinit();

    var rng = math.Pcg32.init(2026, 11);
    const nodes = try arena.allocSlice(engine.ecs.Entity, entity_count);
    for (nodes, 0..) |*n, i| {
        const local = math.Transform.init(
            math.Vec3.init(rng.floatRange(-10, 10), rng.floatRange(-10, 10), rng.floatRange(-10, 10)),
            math.Quat.fromEuler(math.Vec3.init(rng.floatRange(-3, 3), rng.floatRange(-3, 3), rng.floatRange(-3, 3))),
            math.Vec3.splatValue(rng.floatRange(0.5, 2)),
        );
        const parent: ?engine.ecs.Entity = if (i < roots)
            null
        else if (i < roots + level1)
            nodes[rng.below(roots)]
        else
            nodes[roots + rng.below(level1)];
        n.* = try scene.spawnNode(local, parent, .{});
    }

    const topo = thread.queryCpuTopology();
    const phys_minus_one: u32 = if (topo.physical_cores > 1) topo.physical_cores - 1 else 1;
    const stats = scene.world.stats();
    writeFmt("Kestrel ECS transform benchmark: {d} entities (roots {d}, level 1 {d}, level 2 {d})\n", .{
        entity_count, roots, level1, entity_count - roots - level1,
    });
    writeFmt("archetypes={d} chunks={d} chunk_size={d} B\n", .{ stats.archetypes, stats.chunks_in_use, engine.ecs.chunk_size });
    writeFmt("CPU topology: physical_cores={d}, logical_cores={d}, hybrid={}, p_cores={d}\n\n", .{
        topo.physical_cores, topo.logical_cores, topo.is_hybrid, topo.p_core_count,
    });

    const allocs_before = counting.allocationCount();
    const seq = measure(&scene, null);
    const reference = checksum(&scene);

    writeFmt("| Config | Threads | Min (ms) | Median (ms) | Avg (ms) | Speedup | < 1 ms |\n", .{});
    writeFmt("|---|---:|---:|---:|---:|---:|:---:|\n", .{});
    writeFmt("| sequential | 1 | {d:.4} | {d:.4} | {d:.4} | 1.00x | {s} |\n", .{
        seq.min_ms, seq.median_ms, seq.avg_ms, if (seq.median_ms < 1.0) "yes" else "no",
    });

    var configs: [3]u32 = .{ 1, phys_minus_one, 8 };
    var seen: [3]u32 = undefined;
    var seen_len: usize = 0;
    std.mem.sort(u32, &configs, {}, std.sort.asc(u32));
    for (configs) |workers| {
        if (std.mem.indexOfScalar(u32, seen[0..seen_len], workers) != null) continue;
        seen[seen_len] = workers;
        seen_len += 1;
        if (workers + 1 > topo.logical_cores) continue;

        var sched_arena = try Arena.init(16 * 1024 * 1024);
        defer sched_arena.deinit() catch unreachable;
        const sched = try Scheduler.init(&sched_arena, .{ .worker_count = workers });
        defer sched.deinit();
        const res = measure(&scene, sched);
        if (checksum(&scene) != reference) {
            writeFmt("ERROR: parallel result differs from sequential\n", .{});
            return error.ChecksumMismatch;
        }
        const label = if (workers == phys_minus_one) "phys-1" else if (workers == 8) "8 workers" else "fixed";
        writeFmt("| {s} | {d} (+main) | {d:.4} | {d:.4} | {d:.4} | {d:.2}x | {s} |\n", .{
            label,
            workers,
            res.min_ms,
            res.median_ms,
            res.avg_ms,
            seq.median_ms / res.median_ms,
            if (res.median_ms < 1.0) "yes" else "no",
        });
    }

    const allocs = counting.allocationCount() - allocs_before;
    writeFmt("\nallocations during measured frames: {d}\n", .{allocs});
    if (allocs != 0) return error.UnexpectedAllocation;
}
