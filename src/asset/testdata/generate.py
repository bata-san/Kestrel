"""Generate the small glTF / image fixtures used by `zig build test`.

All data here is authored for Kestrel's tests (no third-party content).
Run from the repository root: python src/asset/testdata/generate.py
Requires Pillow (only for the PNG / JPEG fixtures).
"""

import base64
import io
import json
import math
import os
import struct

from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))

FLOAT, U8, U16, U32 = 5126, 5121, 5123, 5125


def write(name, data):
    mode = "w" if isinstance(data, str) else "wb"
    kwargs = {"newline": "\n"} if mode == "w" else {}
    with open(os.path.join(HERE, name), mode, **kwargs) as f:
        f.write(data)


def png_bytes(img):
    out = io.BytesIO()
    img.save(out, format="PNG")
    return out.getvalue()


def jpeg_bytes(img, progressive):
    out = io.BytesIO()
    img.save(out, format="JPEG", quality=95, subsampling=0, progressive=progressive)
    return out.getvalue()


class Builder:
    """Accumulates one binary buffer plus bufferViews and accessors."""

    def __init__(self):
        self.bin = bytearray()
        self.views = []
        self.accessors = []

    def view(self, data, stride=None):
        while len(self.bin) % 4:
            self.bin.append(0)
        view = {"buffer": 0, "byteOffset": len(self.bin), "byteLength": len(data)}
        if stride is not None:
            view["byteStride"] = stride
        self.bin += data
        self.views.append(view)
        return len(self.views) - 1

    def accessor(self, view, component, count, kind, **extra):
        acc = {"componentType": component, "count": count, "type": kind}
        if view is not None:
            acc["bufferView"] = view
        acc.update(extra)
        self.accessors.append(acc)
        return len(self.accessors) - 1

    def floats(self, values, kind, comps, with_bounds=False):
        data = struct.pack("<%df" % len(values), *values)
        extra = {}
        if with_bounds:
            extra["min"] = [min(values[i::comps]) for i in range(comps)]
            extra["max"] = [max(values[i::comps]) for i in range(comps)]
        return self.accessor(self.view(data), FLOAT, len(values) // comps, kind, **extra)

    def indices16(self, values):
        return self.accessor(self.view(struct.pack("<%dH" % len(values), *values)), U16, len(values), "SCALAR")

    def gltf(self, doc, uri=None):
        doc["asset"] = {"version": "2.0", "generator": "Kestrel test fixtures"}
        if self.views:
            doc["bufferViews"] = self.views
            doc["accessors"] = self.accessors
            if uri is None:
                uri = "data:application/octet-stream;base64," + base64.b64encode(bytes(self.bin)).decode()
            doc["buffers"] = [{"uri": uri, "byteLength": len(self.bin)}]
        return json.dumps(doc, indent=1) + "\n"

    def glb(self, doc):
        doc["asset"] = {"version": "2.0", "generator": "Kestrel test fixtures"}
        doc["bufferViews"] = self.views
        doc["accessors"] = self.accessors
        doc["buffers"] = [{"byteLength": len(self.bin)}]
        js = json.dumps(doc, separators=(",", ":")).encode()
        js += b" " * (-len(js) % 4)
        binary = bytes(self.bin) + b"\0" * (-len(self.bin) % 4)
        total = 12 + 8 + len(js) + 8 + len(binary)
        out = struct.pack("<III", 0x46546C67, 2, total)
        out += struct.pack("<II", len(js), 0x4E4F534A) + js
        out += struct.pack("<II", len(binary), 0x004E4942) + binary
        return out


def triangle_positions():
    return [0, 0, 0, 1, 0, 0, 0, 1, 0]


def make_images():
    rgba = Image.new("RGBA", (3, 2))
    rgba.putdata([(255, 0, 0, 255), (0, 255, 0, 128), (0, 0, 255, 0),
                  (10, 20, 30, 40), (200, 100, 50, 255), (1, 2, 3, 4)])
    write("rgba_3x2.png", png_bytes(rgba))
    rgb = Image.new("RGB", (2, 2))
    rgb.putdata([(1, 2, 3), (4, 5, 6), (7, 8, 9), (250, 251, 252)])
    write("rgb_2x2.png", png_bytes(rgb))
    quad = Image.new("RGB", (16, 16))
    colors = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 255)]
    for y in range(16):
        for x in range(16):
            quad.putpixel((x, y), colors[(y // 8) * 2 + (x // 8)])
    write("quad_16x16_baseline.jpg", jpeg_bytes(quad, False))
    write("quad_16x16_progressive.jpg", jpeg_bytes(quad, True))


def small_png(color):
    img = Image.new("RGBA", (4, 4), color)
    return png_bytes(img)


def data_uri(mime, data):
    return "data:%s;base64,%s" % (mime, base64.b64encode(data).decode())


def make_triangle():
    b = Builder()
    pos = b.floats(triangle_positions(), "VEC3", 3, with_bounds=True)
    nrm = b.floats([0, 0, 1] * 3, "VEC3", 3)
    idx = b.indices16([0, 1, 2])
    doc = {
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": pos, "NORMAL": nrm}, "indices": idx}]}],
    }
    write("triangle.gltf", b.gltf(doc))


def make_glb():
    b = Builder()
    pos = b.floats(triangle_positions(), "VEC3", 3, with_bounds=True)
    nrm = b.floats([0, 0, 1] * 3, "VEC3", 3)
    uv = b.floats([0, 1, 1, 1, 0, 0], "VEC2", 2)
    idx = b.indices16([0, 1, 2])
    color_view = b.view(small_png((255, 128, 0, 255)))
    normal_view = b.view(small_png((128, 128, 255, 255)))
    doc = {
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": pos, "NORMAL": nrm, "TEXCOORD_0": uv},
                                    "indices": idx, "material": 0}]}],
        "materials": [{
            "pbrMetallicRoughness": {"baseColorTexture": {"index": 0}, "metallicFactor": 0.25, "roughnessFactor": 0.75},
            "normalTexture": {"index": 1, "scale": 0.5},
            "emissiveTexture": {"index": 0},
            "alphaMode": "MASK", "alphaCutoff": 0.3, "doubleSided": True,
        }],
        "textures": [{"source": 0, "sampler": 0}, {"source": 1}],
        "samplers": [{"magFilter": 9728, "minFilter": 9985, "wrapS": 33071, "wrapT": 33648}],
        "images": [{"bufferView": color_view, "mimeType": "image/png"},
                   {"bufferView": normal_view, "mimeType": "image/png"}],
    }
    write("textured.glb", b.glb(doc))


def make_topologies():
    b = Builder()
    # Two separate triangles, no indices.
    tris = b.floats([0, 0, 0, 1, 0, 0, 0, 1, 0, 2, 0, 0, 3, 0, 0, 2, 1, 0], "VEC3", 3)
    # A strip and a fan over the same four vertices (a unit quad).
    quad = b.floats([0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0], "VEC3", 3)
    fan = b.floats([0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0], "VEC3", 3)
    nrm6 = b.floats([0, 0, 1] * 6, "VEC3", 3)
    nrm4 = b.floats([0, 0, 1] * 4, "VEC3", 3)
    doc = {
        "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": [
            {"attributes": {"POSITION": tris, "NORMAL": nrm6}},
            {"attributes": {"POSITION": quad, "NORMAL": nrm4}, "mode": 5},
            {"attributes": {"POSITION": fan, "NORMAL": nrm4}, "mode": 6},
            {"attributes": {"POSITION": tris}, "mode": 0},
        ]}],
    }
    write("no_indices.gltf", b.gltf(doc))


def make_sparse():
    b = Builder()
    base = b.view(struct.pack("<12f", 0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0))
    sparse_idx = b.view(struct.pack("<2B", 1, 3))
    sparse_val = b.view(struct.pack("<6f", 5, 0, 0, 5, 5, 0))
    uv_idx = b.view(struct.pack("<H", 2))
    uv_val = b.view(struct.pack("<2f", 0.5, 0.25))
    pos = b.accessor(base, FLOAT, 4, "VEC3", min=[0, 0, 0], max=[5, 5, 0], sparse={
        "count": 2,
        "indices": {"bufferView": sparse_idx, "componentType": U8},
        "values": {"bufferView": sparse_val},
    })
    uv = b.accessor(None, FLOAT, 4, "VEC2", sparse={
        "count": 1,
        "indices": {"bufferView": uv_idx, "componentType": U16},
        "values": {"bufferView": uv_val},
    })
    # Normalized unsigned byte colors with a byteStride of 4 (RGB + padding).
    colors = b.accessor(b.view(bytes([255, 0, 0, 9, 0, 255, 0, 9, 0, 0, 255, 9, 51, 102, 153, 9]), stride=4),
                        U8, 4, "VEC3", normalized=True)
    idx = b.indices16([0, 1, 2, 2, 1, 3])
    doc = {
        "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": pos, "TEXCOORD_0": uv, "COLOR_0": colors},
                                    "indices": idx}]}],
    }
    write("sparse.gltf", b.gltf(doc))


def make_hierarchy():
    b = Builder()
    pos = b.floats(triangle_positions(), "VEC3", 3, with_bounds=True)
    s = math.sqrt(0.5)
    doc = {
        "extensionsUsed": ["KHR_lights_punctual", "EXT_unknown_for_test"],
        "extensions": {"KHR_lights_punctual": {"lights": [
            {"type": "spot", "color": [1, 0.5, 0.25], "intensity": 10, "range": 20,
             "spot": {"innerConeAngle": 0.1, "outerConeAngle": 0.5}},
            {"type": "directional"},
        ]}},
        "scene": 0,
        "scenes": [{"nodes": [0, 3]}],
        "nodes": [
            {"translation": [1, 2, 3], "rotation": [0, s, 0, s], "scale": [2, 2, 2], "children": [1]},
            {"matrix": [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -5, 1], "children": [2], "camera": 0},
            {"translation": [1, 0, 0], "rotation": [math.sin(math.pi / 8), 0, 0, math.cos(math.pi / 8)],
             "mesh": 0, "extensions": {"KHR_lights_punctual": {"light": 0}}},
            {"scale": [-1, 1, 1], "mesh": 0, "extensions": {"KHR_lights_punctual": {"light": 1}}},
        ],
        "cameras": [{"type": "perspective", "perspective": {"yfov": 0.8, "znear": 0.1}}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": pos}}]}],
    }
    write("hierarchy.gltf", b.gltf(doc))


def make_tangents():
    b = Builder()
    quad = [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]
    pos = b.floats(quad, "VEC3", 3, with_bounds=True)
    nrm = b.floats([0, 0, 1] * 4, "VEC3", 3)
    # glTF UV origin is top-left: v grows downwards (-Y here).
    uv = b.floats([0, 1, 1, 1, 1, 0, 0, 0], "VEC2", 2)
    idx = b.indices16([0, 1, 2, 0, 2, 3])
    # A tilted, non-planar patch without normals (flat normals are generated).
    bumpy = b.floats([0, 0, 0, 1, 0, 0.2, 1, 1, 0, 0, 1, 0.5], "VEC3", 3)
    doc = {
        "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": [
            {"attributes": {"POSITION": pos, "NORMAL": nrm, "TEXCOORD_0": uv}, "indices": idx, "material": 0},
            {"attributes": {"POSITION": bumpy, "TEXCOORD_0": uv}, "indices": idx, "material": 0},
        ]}],
        "materials": [{"normalTexture": {"index": 0, "extensions": {"KHR_texture_transform": {
            "offset": [0.5, 0.25], "rotation": math.pi / 2, "scale": [2, 3]}}}}],
        "extensionsUsed": ["KHR_texture_transform"],
        "textures": [{"source": 0}],
        "images": [{"uri": data_uri("image/png", small_png((128, 128, 255, 255)))}],
    }
    write("tangents.gltf", b.gltf(doc))


def make_external():
    b = Builder()
    pos = b.floats(triangle_positions(), "VEC3", 3, with_bounds=True)
    doc = {
        "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": pos}, "material": 0}]}],
        "materials": [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0}}}],
        "textures": [{"source": 0}],
        "images": [{"uri": "external%20image.png"}],
    }
    write("external.gltf", b.gltf(doc, uri="external%20data.bin"))
    write("external data.bin", bytes(b.bin))
    write("external image.png", png_bytes(Image.new("RGBA", (5, 3), (10, 200, 30, 255))))


def make_broken():
    def tri_doc(builder, **prim_extra):
        pos = builder.floats(triangle_positions(), "VEC3", 3)
        prim = {"attributes": {"POSITION": pos}}
        prim.update(prim_extra)
        return {"nodes": [{"mesh": 0}], "meshes": [{"primitives": [prim]}]}

    b = Builder()
    doc = tri_doc(b)
    b.accessors[0]["byteOffset"] = 8  # Last element now ends past the view.
    write("broken_accessor.gltf", b.gltf(doc))

    b = Builder()
    doc = tri_doc(b)
    b.views[0]["byteLength"] = 64  # View extends past the 36-byte buffer.
    write("broken_view.gltf", b.gltf(doc))

    b = Builder()
    doc = tri_doc(b, indices=None)
    doc["meshes"][0]["primitives"][0]["indices"] = b.indices16([0, 1, 7])
    write("broken_index.gltf", b.gltf(doc))

    b = Builder()
    doc = tri_doc(b)
    doc["nodes"] = [{"children": [1]}, {"children": [0], "mesh": 0}]
    doc["scenes"] = [{"nodes": [0]}]
    write("broken_cycle.gltf", b.gltf(doc))

    b = Builder()
    doc = tri_doc(b)
    doc["extensionsUsed"] = ["KHR_draco_mesh_compression"]
    doc["extensionsRequired"] = ["KHR_draco_mesh_compression"]
    write("broken_extension.gltf", b.gltf(doc))


def make_texture_sources():
    """Sources for the texture cooking tests (BC compression, mips, cache, composition)."""
    grad = Image.new("RGBA", (64, 40))
    grad.putdata([(x * 4, y * 6, (x * y) % 256, 255 - x * 2) for y in range(40) for x in range(64)])
    write("gradient_64x40.png", png_bytes(grad))
    # Separate roughness (R) and metalness (R) maps, as in FBX material exports.
    rough = Image.new("L", (8, 4))
    rough.putdata([x * 32 for y in range(4) for x in range(8)])
    write("rough_8x4.png", png_bytes(rough))
    metal = Image.new("L", (8, 4))
    metal.putdata([y * 64 for y in range(4) for x in range(8)])
    write("metal_8x4.png", png_bytes(metal))


if __name__ == "__main__":
    make_images()
    make_triangle()
    make_glb()
    make_topologies()
    make_sparse()
    make_hierarchy()
    make_tangents()
    make_external()
    make_broken()
    make_texture_sources()
