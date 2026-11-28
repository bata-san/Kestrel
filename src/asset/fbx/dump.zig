//! Debug listing of what ufbx sees in an FBX file (used by `asset-info --dump-fbx`).

const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const parse = @import("parse.zig");

const c = parse.c;
const Arena = core.memory.Arena;

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    platform.console.write(text);
}

const map_names = [_]struct { name: []const u8, index: c_int }{
    .{ .name = "base_factor", .index = c.UFBX_MATERIAL_PBR_BASE_FACTOR },
    .{ .name = "base_color", .index = c.UFBX_MATERIAL_PBR_BASE_COLOR },
    .{ .name = "roughness", .index = c.UFBX_MATERIAL_PBR_ROUGHNESS },
    .{ .name = "metalness", .index = c.UFBX_MATERIAL_PBR_METALNESS },
    .{ .name = "normal_map", .index = c.UFBX_MATERIAL_PBR_NORMAL_MAP },
    .{ .name = "emission_factor", .index = c.UFBX_MATERIAL_PBR_EMISSION_FACTOR },
    .{ .name = "emission_color", .index = c.UFBX_MATERIAL_PBR_EMISSION_COLOR },
    .{ .name = "opacity", .index = c.UFBX_MATERIAL_PBR_OPACITY },
    .{ .name = "ambient_occlusion", .index = c.UFBX_MATERIAL_PBR_AMBIENT_OCCLUSION },
    .{ .name = "glossiness", .index = c.UFBX_MATERIAL_PBR_GLOSSINESS },
};

pub fn dump(path: []const u8, bytes: []const u8) !void {
    var result = try Arena.init(16 << 30);
    defer result.deinit() catch {};
    var temp = try Arena.init(16 << 30);
    defer temp.deinit() catch {};
    const scene = parse.parse(&result, &temp, bytes, path) catch |err| {
        print("parse failed: {s}: {s}\n", .{ @errorName(err), parse.lastError() });
        return err;
    };
    const s = scene.*;
    const lists = s.unnamed_0.unnamed_0;
    const meta = s.metadata;
    print("creator {s}, version {d}, original axes r{d} u{d} f{d}, unit {d} m\n", .{
        parse.string(meta.creator), meta.version, s.settings.axes.right, s.settings.axes.up, s.settings.axes.front, s.settings.unit_meters,
    });
    print("nodes {d} meshes {d} materials {d} textures {d} lights {d} cameras {d}\n", .{
        lists.nodes.count, lists.meshes.count, lists.materials.count, lists.textures.count, lists.lights.count, lists.cameras.count,
    });
    for (parse.slice(lists.materials), 0..) |m, material_index| {
        print("material {d} '{s}' shader_type {d} model '{s}' prefix '{s}'\n", .{
            material_index, parse.string(m.*.unnamed_0.element.name), m.*.shader_type, parse.string(m.*.shading_model_name), parse.string(m.*.shader_prop_prefix),
        });
        for (map_names) |entry| {
            const index: usize = @intCast(entry.index);
            const maps: [*]const c.ufbx_material_map = @ptrCast(&m.*.pbr);
            const map = maps[index];
            if (!map.has_value and map.texture == null) continue;
            const v = map.unnamed_0.value_vec4.unnamed_0.v;
            const tex: []const u8 = if (map.texture) |t| parse.string(t.*.filename) else "-";
            print("    {s:<18} ({d:.3}, {d:.3}, {d:.3}, {d:.3}) n{d} enabled {} tex {s}\n", .{ entry.name, v[0], v[1], v[2], v[3], map.value_components, map.texture_enabled, tex });
        }
        for (parse.slice(m.*.textures)) |t| {
            print("    prop '{s}' shader '{s}' -> {s}\n", .{ parse.string(t.material_prop), parse.string(t.shader_prop), parse.string(t.texture.*.filename) });
        }
        for (parse.slice(m.*.unnamed_0.element.props.props)) |p| {
            const v = p.unnamed_0.value_real_arr;
            print("      {s} = ({d:.3}, {d:.3}, {d:.3}, {d:.3}) int {d} str '{s}'\n", .{ parse.string(p.name), v[0], v[1], v[2], v[3], p.value_int, parse.string(p.value_str) });
        }
    }
    for (parse.slice(lists.textures)) |t| {
        print("texture '{s}' type {d} file '{s}' rel '{s}' uvset '{s}' uvxform {}\n", .{
            parse.string(t.*.unnamed_0.element.name), t.*.type, parse.string(t.*.filename), parse.string(t.*.relative_filename), parse.string(t.*.uv_set), t.*.has_uv_transform,
        });
    }
    var instanced: usize = 0;
    var shown: usize = 0;
    for (parse.slice(lists.meshes)) |m| {
        const instances = m.*.unnamed_0.unnamed_0.instances.count;
        if (instances > 1) instanced += 1;
        if (shown == 20) continue;
        shown += 1;
        print("mesh '{s}' faces {d} tris {d} instances {d} parts {d} uvsets {d} colors {d} materials {d} gen_normals {}\n", .{
            parse.string(m.*.unnamed_0.element.name), m.*.num_faces,        m.*.num_triangles,   instances,             m.*.material_parts.count,
            m.*.uv_sets.count,                        m.*.color_sets.count, m.*.materials.count, m.*.generated_normals,
        });
    }
    print("meshes with more than one instance: {d}\n", .{instanced});
    for (parse.slice(lists.lights)) |l| {
        print("light '{s}' type {d} intensity {d:.3}\n", .{ parse.string(l.*.unnamed_0.element.name), l.*.type, l.*.intensity });
    }
    for (parse.slice(s.metadata.warnings)) |w| {
        print("warning {d}: {s} (x{d})\n", .{ w.type, parse.string(w.description), w.count });
    }
    print("result arena {d:.1} MiB, temp arena {d:.1} MiB\n", .{
        @as(f64, @floatFromInt(result.stats().used)) / 1048576.0, @as(f64, @floatFromInt(temp.stats().used)) / 1048576.0,
    });
}
