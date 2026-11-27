//! CPU reference BVH. Caller supplies an arena allocator; rebuild/refit/traversal
//! reuse fixed-capacity storage. No platform or job scheduler dependency.
const std = @import("std");
const math = @import("core").math;
pub const Vec3 = math.Vec3;
pub const Aabb = math.Aabb;
pub const Mat4 = math.Mat4;
pub const Ray = math.Ray;

pub const Triangle = extern struct {
    a: Vec3,
    b: Vec3,
    c: Vec3,

    pub fn bounds(self: Triangle) Aabb {
        return Aabb.empty.extend(self.a).extend(self.b).extend(self.c);
    }
};

// CWBVH layout: 12 B origin, 3 biased power-of-two exponents, internal
// mask, 2 base indices, 8 metadata bytes, six axis-major quantized arrays.
pub const Node = extern struct {
    origin: [3]f32,
    exponent: [3]u8,
    internal_mask: u8,
    child_base: u32,
    primitive_base: u32,
    meta: [8]u8,
    lower: [3][8]u8,
    upper: [3][8]u8,

    pub fn decode(self: *const Node, slot: usize) Aabb {
        var lo: [3]f32 = undefined;
        var hi: [3]f32 = undefined;
        for (0..3) |axis| {
            lo[axis] = decodeAxis(self.origin[axis], self.exponent[axis], self.lower[axis][slot]);
            hi[axis] = decodeAxis(self.origin[axis], self.exponent[axis], self.upper[axis][slot]);
        }
        return Aabb.init(vec(lo), vec(hi));
    }

    fn child(self: *const Node, slot: usize) u32 {
        const bit = @as(u8, 1) << @intCast(slot);
        return self.child_base + @popCount(self.internal_mask & (bit - 1));
    }
};

comptime {
    if (@sizeOf(Node) != 80 or @offsetOf(Node, "lower") != 32 or @offsetOf(Node, "upper") != 56)
        @compileError("CWBVH node ABI mismatch");
}

fn arr(v: Vec3) [3]f32 {
    return .{ v.x, v.y, v.z };
}
fn vec(a: [3]f32) Vec3 {
    return Vec3.init(a[0], a[1], a[2]);
}
fn step(exponent: u8) f32 {
    return @bitCast(@as(u32, exponent) << 23);
}
fn decodeAxis(origin: f32, exponent: u8, q: u8) f32 {
    return @mulAdd(f32, step(exponent), @as(f32, @floatFromInt(q)), origin);
}
fn validBounds(b: Aabb) bool {
    if (b.isEmpty()) return false;
    for (arr(b.min), arr(b.max)) |lo, hi| {
        if (!std.math.isFinite(lo) or !std.math.isFinite(hi)) return false;
    }
    return true;
}

fn encode(node: *Node, boxes: *const [8]Aabb, bounds: Aabb) void {
    node.origin = arr(bounds.min);
    const hi = arr(bounds.max);
    for (0..3) |axis| {
        const origin = node.origin[axis];
        const extent = @as(f64, hi[axis]) - @as(f64, origin);
        // Reserve one quantization step for floating-point rounding.
        const required = @max(extent / 254.0, @as(f64, step(1)));
        var exponent: u8 = @intFromFloat(@max(1.0, @min(254.0, @ceil(@log2(required)) + 127.0)));
        while (decodeAxis(origin, exponent, 255) < hi[axis] and exponent < 254) exponent += 1;
        node.exponent[axis] = exponent;
        for (0..8) |slot| {
            node.lower[axis][slot] = 0;
            node.upper[axis][slot] = 0;
            if (node.meta[slot] == 0) continue;
            const low = arr(boxes[slot].min)[axis];
            const high = arr(boxes[slot].max)[axis];
            const s: f64 = step(exponent);
            var qlo: u8 = @intFromFloat(@max(0.0, @min(255.0, @floor((@as(f64, low) - origin) / s))));
            var qhi: u8 = @intFromFloat(@max(0.0, @min(255.0, @ceil((@as(f64, high) - origin) / s))));
            while (qlo > 0 and decodeAxis(origin, exponent, qlo) > low) qlo -= 1;
            while (qhi < 255 and decodeAxis(origin, exponent, qhi) < high) qhi += 1;
            node.lower[axis][slot] = qlo;
            node.upper[axis][slot] = qhi;
        }
    }
}

pub const Width = enum(u8) { four = 4, eight = 8 };
const Item = struct { bounds: Aabb, center: [3]f32, id: u32 };
const Binary = struct { bounds: Aabb, first: u32, count: u32, left: u32 = 0, right: u32 = 0 };
const Bin = struct { bounds: Aabb = Aabb.empty, count: u32 = 0 };
const bin_count = 16;

fn area(box: Aabb) f64 {
    if (box.isEmpty()) return 0;
    const lo = arr(box.min);
    const hi = arr(box.max);
    const x = @as(f64, hi[0]) - lo[0];
    const y = @as(f64, hi[1]) - lo[1];
    const z = @as(f64, hi[2]) - lo[2];
    return x * y + x * z + y * z;
}
fn binIndex(value: f32, lo: f32, hi: f32) usize {
    return @intFromFloat(@min(@as(f64, bin_count - 1), @max(0.0, (@as(f64, value) - lo) / (@as(f64, hi) - lo) * bin_count)));
}

pub const Tree = struct {
    nodes: []Node,
    indices: []u32,
    items: []Item,
    binary: []Binary,
    wide_bounds: []Aabb,
    width: Width,
    node_count: u32 = 0,
    index_count: u32 = 0,
    binary_count: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, capacity: usize, width: Width) !Tree {
        if (capacity > @min(std.math.maxInt(u32) / 2, std.math.maxInt(usize) / 2)) return error.TooManyPrimitives;
        const n = @max(capacity, 1);
        const nodes = try allocator.alloc(Node, n);
        errdefer allocator.free(nodes);
        const indices = try allocator.alloc(u32, capacity);
        errdefer allocator.free(indices);
        const items = try allocator.alloc(Item, capacity);
        errdefer allocator.free(items);
        const binary = try allocator.alloc(Binary, n * 2 - 1);
        errdefer allocator.free(binary);
        const wide_bounds = try allocator.alloc(Aabb, n);
        return .{ .nodes = nodes, .indices = indices, .items = items, .binary = binary, .wide_bounds = wide_bounds, .width = width };
    }

    pub fn deinit(self: *Tree, allocator: std.mem.Allocator) void {
        allocator.free(self.wide_bounds);
        allocator.free(self.binary);
        allocator.free(self.items);
        allocator.free(self.indices);
        allocator.free(self.nodes);
        self.* = undefined;
    }

    pub fn packedNodes(self: *const Tree) []const Node {
        return self.nodes[0..self.node_count];
    }
    pub fn primitiveIndices(self: *const Tree) []const u32 {
        return self.indices[0..self.index_count];
    }
    pub fn bounds(self: *const Tree) Aabb {
        return if (self.node_count == 0) Aabb.empty else self.wide_bounds[0];
    }
    pub fn reservedBytes(self: *const Tree) usize {
        return self.nodes.len * @sizeOf(Node) + self.indices.len * @sizeOf(u32) +
            self.items.len * @sizeOf(Item) + self.binary.len * @sizeOf(Binary) + self.wide_bounds.len * @sizeOf(Aabb);
    }

    pub fn rebuild(self: *Tree, boxes: []const Aabb) !void {
        if (boxes.len > self.items.len) return error.CapacityExceeded;
        for (boxes) |box| if (!validBounds(box)) return error.InvalidBounds;
        self.node_count = 0;
        self.index_count = 0;
        self.binary_count = 0;
        if (boxes.len == 0) return;
        for (boxes, 0..) |box, i| {
            const lo = arr(box.min);
            const hi = arr(box.max);
            var center: [3]f32 = undefined;
            for (0..3) |axis| center[axis] = @floatCast((@as(f64, lo[axis]) + hi[axis]) * 0.5);
            self.items[i] = .{ .bounds = box, .center = center, .id = @intCast(i) };
        }
        const root = self.buildBinary(0, @intCast(boxes.len), 0);
        self.node_count = 1;
        self.collapse(root, 0);
    }

    fn buildBinary(self: *Tree, first: u32, count: u32, depth: u32) u32 {
        const index = self.binary_count;
        self.binary_count += 1;
        const items = self.items[first..][0..count];
        var bounds_box = Aabb.empty;
        var centers = Aabb.empty;
        for (items) |item| {
            bounds_box = bounds_box.merge(item.bounds);
            centers = centers.extend(vec(item.center));
        }
        self.binary[index] = .{ .bounds = bounds_box, .first = first, .count = count };
        if (count <= 3) return index;

        // Force balanced subdivisions deep in a pathological SAH tree.
        var split: u32 = count / 2;
        if (depth < 32) {
            const lo = arr(centers.min);
            const hi = arr(centers.max);
            var best_cost = std.math.inf(f64);
            var best_axis: usize = 0;
            var best_bin: usize = 0;
            for (0..3) |axis| {
                if (hi[axis] <= lo[axis]) continue;
                var bins: [bin_count]Bin = @splat(.{});
                for (items) |item| {
                    const bin = &bins[binIndex(item.center[axis], lo[axis], hi[axis])];
                    bin.bounds = bin.bounds.merge(item.bounds);
                    bin.count += 1;
                }
                var right_area: [bin_count]f64 = undefined;
                var right_count: [bin_count]u32 = undefined;
                var right = Bin{};
                var i: usize = bin_count;
                while (i > 0) {
                    i -= 1;
                    right.bounds = right.bounds.merge(bins[i].bounds);
                    right.count += bins[i].count;
                    right_area[i] = area(right.bounds);
                    right_count[i] = right.count;
                }
                var left = Bin{};
                for (0..bin_count - 1) |j| {
                    left.bounds = left.bounds.merge(bins[j].bounds);
                    left.count += bins[j].count;
                    if (left.count == 0 or right_count[j + 1] == 0) continue;
                    const cost = area(left.bounds) * @as(f64, @floatFromInt(left.count)) +
                        right_area[j + 1] * @as(f64, @floatFromInt(right_count[j + 1]));
                    if (cost < best_cost) {
                        best_cost = cost;
                        best_axis = axis;
                        best_bin = j;
                    }
                }
            }
            if (std.math.isFinite(best_cost)) {
                var left: usize = 0;
                var right: usize = items.len;
                while (left < right) {
                    if (binIndex(items[left].center[best_axis], lo[best_axis], hi[best_axis]) <= best_bin) {
                        left += 1;
                    } else {
                        right -= 1;
                        std.mem.swap(Item, &items[left], &items[right]);
                    }
                }
                if (left != 0 and left != count) split = @intCast(left);
            }
        }
        const l = self.buildBinary(first, split, depth + 1);
        const r = self.buildBinary(first + split, count - split, depth + 1);
        self.binary[index].left = l;
        self.binary[index].right = r;
        self.binary[index].count = 0;
        return index;
    }

    fn collapse(self: *Tree, binary_root: u32, node_index: u32) void {
        var frontier: [8]u32 = undefined;
        frontier[0] = binary_root;
        var n: usize = 1;
        while (n < @intFromEnum(self.width)) {
            var selected: ?usize = null;
            var best: f64 = -1;
            for (frontier[0..n], 0..) |index, slot| {
                const b = self.binary[index];
                if (b.count != 0) continue;
                const cost = area(b.bounds);
                if (cost > best) {
                    best = cost;
                    selected = slot;
                }
            }
            const slot = selected orelse break;
            const b = self.binary[frontier[slot]];
            frontier[slot] = b.left;
            frontier[n] = b.right;
            n += 1;
        }

        var node: Node = std.mem.zeroes(Node);
        node.child_base = self.node_count;
        node.primitive_base = self.index_count;
        var boxes: [8]Aabb = @splat(Aabb.empty);
        for (frontier[0..n], 0..) |index, slot| {
            const b = self.binary[index];
            boxes[slot] = b.bounds;
            if (b.count == 0) {
                node.internal_mask |= @as(u8, 1) << @intCast(slot);
                node.meta[slot] = @intCast(32 + 24 + slot);
                self.node_count += 1;
            } else {
                const offset = self.index_count - node.primitive_base;
                const mask = (@as(u32, 1) << @intCast(b.count)) - 1;
                node.meta[slot] = @intCast((mask << 5) | offset);
                for (self.items[b.first..][0..b.count]) |item| {
                    self.indices[self.index_count] = item.id;
                    self.index_count += 1;
                }
            }
        }
        const bounds_box = self.binary[binary_root].bounds;
        encode(&node, &boxes, bounds_box);
        self.nodes[node_index] = node;
        self.wide_bounds[node_index] = bounds_box;
        for (frontier[0..n], 0..) |index, slot| {
            if (self.binary[index].count == 0) self.collapse(index, node.child(slot));
        }
    }

    // Children are always stored after parents. Refit preserves all topology,
    // indices and metadata; only the quantization frame and bounds change.
    pub fn refit(self: *Tree, boxes: []const Aabb) !void {
        if (boxes.len != self.index_count) return error.PrimitiveCountChanged;
        for (boxes) |box| if (!validBounds(box)) return error.InvalidBounds;
        var i: usize = self.node_count;
        while (i > 0) {
            i -= 1;
            const node = &self.nodes[i];
            var child_boxes: [8]Aabb = @splat(Aabb.empty);
            var bounds_box = Aabb.empty;
            for (0..8) |slot| {
                const meta = node.meta[slot];
                if (meta == 0) continue;
                const bit = @as(u8, 1) << @intCast(slot);
                if (node.internal_mask & bit != 0) {
                    child_boxes[slot] = self.wide_bounds[node.child(slot)];
                } else {
                    const start = node.primitive_base + (meta & 31);
                    const count = @popCount(meta >> 5);
                    for (self.indices[start..][0..count]) |id| child_boxes[slot] = child_boxes[slot].merge(boxes[id]);
                }
                bounds_box = bounds_box.merge(child_boxes[slot]);
            }
            encode(node, &child_boxes, bounds_box);
            self.wide_bounds[i] = bounds_box;
        }
    }

    pub fn validateQuantization(self: *const Tree, boxes: []const Aabb) bool {
        if (boxes.len != self.index_count) return false;
        for (self.packedNodes()) |*node| {
            for (0..8) |slot| {
                const meta = node.meta[slot];
                if (meta == 0) continue;
                const decoded = node.decode(slot);
                if (node.internal_mask & (@as(u8, 1) << @intCast(slot)) != 0) {
                    const child_bounds = self.wide_bounds[node.child(slot)];
                    if (!decoded.containsPoint(child_bounds.min) or !decoded.containsPoint(child_bounds.max)) return false;
                } else {
                    const start = node.primitive_base + (meta & 31);
                    for (self.indices[start..][0..@popCount(meta >> 5)]) |id| {
                        if (!decoded.containsPoint(boxes[id].min) or !decoded.containsPoint(boxes[id].max)) return false;
                    }
                }
            }
        }
        return true;
    }

    const Entry = struct { index: u32, count: u8, t: f64 };
    pub const Visit = *const fn (*anyopaque, u32, *f32) bool;

    // Each pending sibling occupies one stack entry. Binary depth is <= 64
    // because deep subdivisions are balanced; seven siblings per wide level.
    pub fn walk(self: *const Tree, ray: Ray, t_min: f32, limit: *f32, context: *anyopaque, visit: Visit) bool {
        if (self.node_count == 0) return false;
        var stack: [512]Entry = undefined;
        stack[0] = .{ .index = 0, .count = 0, .t = t_min };
        var len: usize = 1;
        while (len != 0) {
            len -= 1;
            const entry = stack[len];
            if (entry.t > limit.*) continue;
            if (entry.count != 0) {
                for (self.indices[entry.index..][0..entry.count]) |id| if (visit(context, id, limit)) return true;
                continue;
            }
            const node = &self.nodes[entry.index];
            var candidates: [8]Entry = undefined;
            var count: usize = 0;
            for (0..8) |slot| {
                const meta = node.meta[slot];
                if (meta == 0) continue;
                const t = slab(ray, node.decode(slot), t_min, limit.*) orelse continue;
                const internal = node.internal_mask & (@as(u8, 1) << @intCast(slot)) != 0;
                const candidate: Entry = .{
                    .index = if (internal) node.child(slot) else node.primitive_base + (meta & 31),
                    .count = if (internal) 0 else @popCount(meta >> 5),
                    .t = t,
                };
                var j = count;
                while (j > 0 and candidates[j - 1].t < t) : (j -= 1) candidates[j] = candidates[j - 1];
                candidates[j] = candidate;
                count += 1;
            }
            @memcpy(stack[len..][0..count], candidates[0..count]);
            len += count;
        }
        return false;
    }
};

fn slab(ray: Ray, box: Aabb, t_min: f32, t_max: f32) ?f64 {
    var enter: f64 = t_min;
    var exit: f64 = t_max;
    for (arr(ray.origin), arr(ray.direction), arr(box.min), arr(box.max)) |o, d, lo, hi| {
        if (d == 0) {
            if (o < lo or o > hi) return null;
        } else {
            const a = (@as(f64, lo) - o) / d;
            const b = (@as(f64, hi) - o) / d;
            enter = @max(enter, @min(a, b));
            exit = @min(exit, @max(a, b));
            if (enter > exit) return null;
        }
    }
    return enter;
}

// Dominant-axis permutation, shear and edge functions (Woop et al. 2013).
// Use f64 throughout the CPU reference; shared edges use identical products.
pub fn intersectTriangle(ray: Ray, triangle: Triangle, t_min: f32, t_max: f32) ?f32 {
    const d = arr(ray.direction);
    const o = arr(ray.origin);
    var kz: usize = 0;
    for (1..3) |i| if (@abs(d[i]) > @abs(d[kz])) {
        kz = i;
    };
    if (d[kz] == 0 or !std.math.isFinite(d[kz])) return null;
    var kx = (kz + 1) % 3;
    var ky = (kx + 1) % 3;
    if (d[kz] < 0) std.mem.swap(usize, &kx, &ky);
    const sx = @as(f64, d[kx]) / d[kz];
    const sy = @as(f64, d[ky]) / d[kz];
    const vertices = [_]Vec3{ triangle.a, triangle.b, triangle.c };
    var x: [3]f64 = undefined;
    var y: [3]f64 = undefined;
    var z: [3]f64 = undefined;
    for (vertices, 0..) |v, i| {
        const p = arr(v);
        const pz = @as(f64, p[kz]) - o[kz];
        x[i] = (@as(f64, p[kx]) - o[kx]) - sx * pz;
        y[i] = (@as(f64, p[ky]) - o[ky]) - sy * pz;
        z[i] = pz / d[kz];
    }
    const u = x[2] * y[1] - y[2] * x[1];
    const v = x[0] * y[2] - y[0] * x[2];
    const w = x[1] * y[0] - y[1] * x[0];
    if ((u < 0 or v < 0 or w < 0) and (u > 0 or v > 0 or w > 0)) return null;
    const det = u + v + w;
    if (det == 0) return null;
    const t = (u * z[0] + v * z[1] + w * z[2]) / det;
    if (!std.math.isFinite(t) or t < t_min or t > t_max) return null;
    return @floatCast(t);
}

pub const Hit = extern struct {
    triangle: u32,
    instance: u32,
    t: f32,
};

const Trace = struct {
    triangles: []const Triangle,
    ray: Ray,
    t_min: f32,
    any: bool,
    hit: ?Hit = null,

    fn visit(context: *anyopaque, id: u32, limit: *f32) bool {
        const self: *Trace = @ptrCast(@alignCast(context));
        const t = intersectTriangle(self.ray, self.triangles[id], self.t_min, limit.*) orelse return false;
        if (self.hit) |old| {
            if (t > old.t or (t == old.t and id >= old.triangle)) return self.any;
        }
        self.hit = .{ .triangle = id, .instance = 0, .t = t };
        // Keep the next representable float to avoid excluding ties after
        // the reference intersection's f64-to-f32 rounding.
        limit.* = @min(limit.*, nextUp(t));
        return self.any;
    }
};

pub fn trace(tree: *const Tree, triangles: []const Triangle, ray: Ray, t_min: f32, t_max: f32, any: bool) ?Hit {
    var context: Trace = .{ .triangles = triangles, .ray = ray, .t_min = t_min, .any = any };
    var limit = t_max;
    _ = tree.walk(ray, t_min, &limit, &context, Trace.visit);
    return context.hit;
}

pub fn bruteForce(triangles: []const Triangle, ray: Ray, t_min: f32, t_max: f32) ?Hit {
    var context: Trace = .{ .triangles = triangles, .ray = ray, .t_min = t_min, .any = false };
    var limit = t_max;
    for (triangles, 0..) |_, i| _ = Trace.visit(&context, @intCast(i), &limit);
    return context.hit;
}

fn nextUp(value: f32) f32 {
    if (value == std.math.inf(f32)) return value;
    if (value == 0) return @bitCast(@as(u32, 1));
    const bits: u32 = @bitCast(value);
    return @bitCast(if (value > 0) bits + 1 else bits - 1);
}
fn nextDown(value: f32) f32 {
    return -nextUp(-value);
}

pub const ParallelFor = struct {
    context: *anyopaque,
    // Must return after every index has completed exactly once.
    run: *const fn (*anyopaque, usize, *anyopaque, *const fn (*anyopaque, usize) void) void,
};

pub fn triangleBounds(triangles: []const Triangle, output: []Aabb, parallel: ?ParallelFor) void {
    std.debug.assert(triangles.len == output.len);
    const Work = struct {
        triangles: []const Triangle,
        output: []Aabb,
        fn fill(context: *anyopaque, i: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.output[i] = self.triangles[i].bounds();
        }
    };
    var work: Work = .{ .triangles = triangles, .output = output };
    if (parallel) |p| p.run(p.context, triangles.len, &work, Work.fill) else {
        for (triangles, 0..) |_, i| Work.fill(&work, i);
    }
}

pub const Blas = struct {
    tree: *const Tree,
    triangles: []const Triangle,
};
pub const Instance = extern struct {
    world: Mat4,
    inverse: Mat4,
    blas: u32,

    pub fn init(world: Mat4, blas: u32) !Instance {
        return .{ .world = world, .inverse = world.inverseAffine() orelse return error.SingularTransform, .blas = blas };
    }
};

// Affine bounds computed as intervals in f64; round outward before TLAS quantization.
fn worldBounds(box: Aabb, matrix: Mat4) Aabb {
    if (box.isEmpty()) return box;
    const lo = arr(box.min);
    const hi = arr(box.max);
    var low: [3]f32 = undefined;
    var high: [3]f32 = undefined;
    for (0..3) |row| {
        var a: f64 = matrix.at(row, 3);
        var b = a;
        for (0..3) |col| {
            const v: f64 = matrix.at(row, col);
            const x = v * lo[col];
            const y = v * hi[col];
            a += @min(x, y);
            b += @max(x, y);
        }
        low[row] = nextDown(@floatCast(a));
        high[row] = nextUp(@floatCast(b));
    }
    return Aabb.init(vec(low), vec(high));
}

pub fn rebuildTlas(tree: *Tree, instances: []const Instance, blases: []const Blas, boxes: []Aabb) !void {
    if (instances.len != boxes.len) return error.InvalidBounds;
    for (instances, boxes) |instance, *box| {
        if (instance.blas >= blases.len) return error.InvalidBlas;
        box.* = worldBounds(blases[instance.blas].tree.bounds(), instance.world);
    }
    try tree.rebuild(boxes);
}

const SceneTrace = struct {
    instances: []const Instance,
    blases: []const Blas,
    ray: Ray,
    t_min: f32,
    any: bool,
    hit: ?Hit = null,

    fn visit(context: *anyopaque, id: u32, limit: *f32) bool {
        const self: *SceneTrace = @ptrCast(@alignCast(context));
        const instance = self.instances[id];
        const blas = self.blases[instance.blas];
        // Do not normalize the local direction: affine transforms preserve t.
        const local = Ray.init(instance.inverse.transformPoint(self.ray.origin), instance.inverse.transformDir(self.ray.direction));
        var hit = trace(blas.tree, blas.triangles, local, self.t_min, limit.*, self.any) orelse return false;
        hit.instance = id;
        if (self.hit) |old| {
            if (hit.t > old.t or (hit.t == old.t and id >= old.instance)) return self.any;
        }
        self.hit = hit;
        limit.* = @min(limit.*, nextUp(hit.t));
        return self.any;
    }
};

pub fn traceScene(tlas: *const Tree, instances: []const Instance, blases: []const Blas, ray: Ray, t_min: f32, t_max: f32, any: bool) ?Hit {
    var context: SceneTrace = .{ .instances = instances, .blases = blases, .ray = ray, .t_min = t_min, .any = any };
    var limit = t_max;
    _ = tlas.walk(ray, t_min, &limit, &context, SceneTrace.visit);
    return context.hit;
}

test {
    _ = @import("tests.zig");
}
