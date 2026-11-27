"""Generate the small FBX fixtures used by `zig build test` (src/asset/fbx/tests.zig).

All data here is authored for Kestrel's tests (no third-party content).
Run headless from the repository root with Blender 4.5:

    blender -b --factory-startup --python src/asset/testdata/fbx/generate.py

Outputs (next to this script):
    scene_cm_zup.fbx   centimeters, Z up: an offset cube, a rotated parent with two
                       instances of one mesh, and a cube with three face materials
    textures/          the texture files the materials refer to (by file name only)
"""

import math
import os
import struct
import zlib

import bpy

HERE = os.path.dirname(os.path.abspath(__file__))
TEXTURES = os.path.join(HERE, "textures")


def write_png(path, width, height, pixel):
    """Minimal RGBA8 PNG writer (no Pillow inside Blender's Python)."""
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            rows += bytes(pixel(x, y))

    def chunk(tag, data):
        body = tag + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(rows), 9))
    png += chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def make_textures():
    os.makedirs(TEXTURES, exist_ok=True)
    # Lowercase on disk; the FBX refers to them in other cases and other directories.
    write_png(os.path.join(TEXTURES, "crate_basecolor.png"), 8, 8, lambda x, y: (200, 120, 40, 255))
    write_png(os.path.join(TEXTURES, "crate_normal.png"), 8, 8, lambda x, y: (128, 128, 255, 255))
    # Found only through the `<name>_BaseColor.png` naming rule (material "stone_usd").
    write_png(os.path.join(TEXTURES, "stone_BaseColor.png"), 4, 4, lambda x, y: (90, 90, 100, 255))


def reset_scene():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.unit_settings.system = "METRIC"
    scene.unit_settings.scale_length = 0.01
    scene.unit_settings.length_unit = "CENTIMETERS"
    return scene


def cube_mesh(name, half):
    verts = [(x * half, y * half, z * half) for x in (-1, 1) for y in (-1, 1) for z in (-1, 1)]
    # Quads, outward winding (index = x * 4 + y * 2 + z).
    faces = [
        (0, 1, 3, 2),  # -X
        (4, 6, 7, 5),  # +X
        (0, 4, 5, 1),  # -Y
        (2, 3, 7, 6),  # +Y
        (0, 2, 6, 4),  # -Z
        (1, 5, 7, 3),  # +Z
    ]
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(verts, [], faces)
    mesh.uv_layers.new(name="UVMap")
    for poly in mesh.polygons:
        for k, loop in enumerate(poly.loop_indices):
            mesh.uv_layers[0].data[loop].uv = ((0, 0), (1, 0), (1, 1), (0, 1))[k]
    mesh.update()
    return mesh


def image_node(material, file_path, non_color):
    tree = material.node_tree
    img = bpy.data.images.new(os.path.basename(file_path), 4, 4)
    img.source = "FILE"
    img.filepath = file_path
    if non_color:
        img.colorspace_settings.name = "Non-Color"
    node = tree.nodes.new("ShaderNodeTexImage")
    node.image = img
    return node


def textured_material(name, base_color_path=None, normal_path=None):
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    tree = material.node_tree
    bsdf = tree.nodes["Principled BSDF"]
    if base_color_path:
        node = image_node(material, base_color_path, False)
        tree.links.new(node.outputs["Color"], bsdf.inputs["Base Color"])
    if normal_path:
        node = image_node(material, normal_path, True)
        normal_map = tree.nodes.new("ShaderNodeNormalMap")
        tree.links.new(node.outputs["Color"], normal_map.inputs["Color"])
        tree.links.new(normal_map.outputs["Normal"], bsdf.inputs["Normal"])
    return material


def link(obj):
    bpy.context.scene.collection.objects.link(obj)
    return obj


def build_scene():
    # 1. A 100 cm cube at Blender (300, 400, 200) cm -> Kestrel (3, 2, -4) m.
    plain = textured_material("plain")
    offset_mesh = cube_mesh("OffsetMesh", 50.0)
    offset_mesh.materials.append(plain)
    offset = link(bpy.data.objects.new("Offset", offset_mesh))
    offset.location = (300.0, 400.0, 200.0)

    # 2. A parent rotated 90 degrees about Z with two instances of one mesh.
    root = link(bpy.data.objects.new("Root", None))
    root.rotation_euler = (0.0, 0.0, math.pi / 2)
    shared = cube_mesh("SharedMesh", 10.0)
    shared.materials.append(plain)
    for name, location in (("InstA", (100.0, 0.0, 0.0)), ("InstB", (0.0, 100.0, 0.0))):
        child = link(bpy.data.objects.new(name, shared))
        child.parent = root
        child.location = location

    # 3. One cube, three materials on its faces (3 + 2 + 1 faces).
    crate = textured_material(
        "crate",
        base_color_path="C:/Authoring/Textures/CRATE_BaseColor.png",
        normal_path="D:\\elsewhere\\Crate_Normal.PNG",
    )
    stone = textured_material("stone_usd")
    ghost = textured_material("ghost", base_color_path="C:/Authoring/Textures/ghost_BaseColor.png")
    multi_mesh = cube_mesh("MultiMesh", 25.0)
    for m in (crate, stone, ghost):
        multi_mesh.materials.append(m)
    for i, poly in enumerate(multi_mesh.polygons):
        poly.material_index = 0 if i < 3 else (1 if i < 5 else 2)
    multi = link(bpy.data.objects.new("Multi", multi_mesh))
    multi.location = (-300.0, 0.0, 0.0)


def export(path):
    bpy.ops.export_scene.fbx(
        filepath=path,
        use_selection=False,
        apply_unit_scale=True,
        global_scale=1.0,
        apply_scale_options="FBX_SCALE_NONE",
        axis_forward="Y",
        axis_up="Z",
        object_types={"EMPTY", "MESH"},
        use_mesh_modifiers=False,
        mesh_smooth_type="FACE",
        use_tspace=False,
        add_leaf_bones=False,
        bake_anim=False,
        path_mode="ABSOLUTE",
        embed_textures=False,
    )


if __name__ == "__main__":
    make_textures()
    reset_scene()
    build_scene()
    export(os.path.join(HERE, "scene_cm_zup.fbx"))
