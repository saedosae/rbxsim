import base64
import io
import json
import math
import struct
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "renderer"), str(ROOT / "tools")]

import import_mesh
import mesh_loader


PIXELS = np.array([[[255, 0, 0, 255], [0, 255, 0, 180]], [[0, 0, 255, 96], [255, 255, 255, 0]]], np.uint8)


def picture(fmt="PNG"):
    data = io.BytesIO()
    image = Image.fromarray(PIXELS)
    if fmt == "JPEG":
        image = image.convert("RGB")
    image.save(data, format=fmt)
    return data.getvalue()


def gltf_data(image):
    blob = struct.pack("<9f", 0, 0, 0, 2, 0, 0, 0, 2, 0) + bytes([0, 255, 0, 0, 255, 255, 0, 0, 0, 0, 0, 0])
    document = {
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0, 1]}],
        "nodes": [{"mesh": 0, "name": "Panel", "skin": 0},
                  {"translation": [1, 0, 0], "children": [2]},
                  {"name": "BaseBone", "rotation": [0, 0, math.sqrt(0.5), math.sqrt(0.5)], "children": [3]},
                  {"name": "YawBone", "translation": [0, 1, 0], "children": [4]},
                  {"name": "PitchBone", "translation": [0, 0, 0.5]}],
        "skins": [{"joints": [2, 3, 4], "skeleton": 2}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "TEXCOORD_0": 1}, "material": 0}]}],
        "materials": [{"name": "Steel", "pbrMetallicRoughness": {
            "baseColorFactor": [0.7, 0.4, 0.25, 1], "baseColorTexture": {"index": 0},
            "metallicFactor": 0.92, "roughnessFactor": 0.22}, "emissiveFactor": [0.3, 0.05, 0]}],
        "textures": [{"source": 0}], "images": [{"bufferView": 2, "mimeType": "image/png"}],
        "buffers": [{"byteLength": len(blob) + len(image)}],
        "bufferViews": [{"buffer": 0, "byteLength": 36},
                        {"buffer": 0, "byteOffset": 36, "byteLength": 12, "byteStride": 4},
                        {"buffer": 0, "byteOffset": len(blob), "byteLength": len(image)}],
        "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
                      {"bufferView": 1, "componentType": 5121, "normalized": True, "count": 3, "type": "VEC2"}],
    }
    return document, blob + image


def binary_gltf(document, binary):
    data = json.dumps(document).encode()
    data += b" " * (-len(data) % 4)
    binary += b"\0" * (-len(binary) % 4)
    chunks = struct.pack("<I4s", len(data), b"JSON") + data + struct.pack("<I4s", len(binary), b"BIN\0") + binary
    return struct.pack("<4sII", b"glTF", 2, 12 + len(chunks)) + chunks


class MeshTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def obj(self):
        mats = self.root / "mats"
        mats.mkdir()
        (mats / "red tile.png").write_bytes(picture())
        (mats / "tile.mtl").write_text("newmtl Brass\nKd .5 .3 .2\nPm .88\nPr .28\nNs 6\nKe .2 0 0\n"
                                       "map_Kd -clamp on red tile.png\nnewmtl Plain\nNs 30\n")
        path = self.root / "tile.obj"
        path.write_text("mtllib mats/tile.mtl\no Tile\nv 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\n"
                        "vt 0 0\nvt 1 0\nvt 1 1\nvt 0 1\nvn 0 0 1\nusemtl Brass\n"
                        "f 1/-4/1 2/-3/1 3/-2/1 4/-1/1\nf 1/2/1 3/3/1 4/4/1\nusemtl Plain\nf 1 2 3\n")
        return path

    def test_obj_corner_uvs_seam_and_materials(self):
        path = self.obj()
        mesh = mesh_loader.load_mesh(path, "Tile/Brass")
        self.assertEqual(mesh.uvs.shape, (4, 2))
        self.assertEqual(mesh.face_uvs.dtype, np.float32)
        np.testing.assert_array_equal(mesh.face_uvs, [[[0, 1], [1, 1], [1, 0]], [[0, 1], [1, 0], [0, 0]],
                                                      [[1, 1], [1, 0], [0, 0]]])
        np.testing.assert_array_equal(mesh.texture, PIXELS)
        self.assertEqual((mesh.metallic, mesh.roughness), (0.88, 0.28))
        self.assertEqual(mesh.base_color_factor, (0.5, 0.3, 0.2))
        self.assertEqual(mesh.emissive_factor, (0.2, 0, 0))
        plain = mesh_loader.load_mesh(path, "Tile/Plain")
        self.assertIsNone(plain.face_uvs)
        self.assertIsNone(plain.texture)
        self.assertEqual(plain.roughness, 0.25)
        combined = mesh_loader.load_mesh(path)
        self.assertEqual(combined.face_uvs.shape, (4, 3, 2))
        pixels = np.rint(combined.face_uvs * (np.array(combined.texture.shape[1::-1]) - 1)).astype(int)
        samples = combined.texture[pixels[:, :, 1], pixels[:, :, 0]]
        np.testing.assert_array_equal(samples[0, 0], PIXELS[1, 0])
        self.assertTrue((samples[-1] == 255).all())

    def test_glb_buffer_view_and_normalization(self):
        path = self.root / "panel.glb"
        path.write_bytes(binary_gltf(*gltf_data(picture())))
        mesh = mesh_loader.load_mesh(path)
        self.assertIsInstance(mesh, mesh_loader.MeshData)
        self.assertEqual(mesh.uvs.dtype, np.float32)
        np.testing.assert_array_equal(mesh.face_uvs, [[[0, 1], [1, 1], [0, 0]]])
        np.testing.assert_array_equal(mesh.texture, PIXELS)
        self.assertIs(mesh_loader.load_mesh(path, "Panel").texture, mesh.texture)
        self.assertEqual((mesh.metallic, mesh.roughness), (0.92, 0.22))
        self.assertEqual(mesh.base_color_factor, (0.7, 0.4, 0.25))
        self.assertEqual(mesh.emissive_factor, (0.3, 0.05, 0))
        normalized = mesh.normalized()
        triangles, normals = normalized
        self.assertIsNone(normals)
        self.assertEqual(triangles.min(), -0.5)
        for field in ("uvs", "face_uvs", "texture", "metallic", "roughness", "base_color_factor", "emissive_factor"):
            self.assertIs(getattr(mesh, field), getattr(normalized, field))

    def test_gltf_data_uri_external_uri_and_mirrored_uvs(self):
        for kind in ("data", "external"):
            document, blob = gltf_data(b"")
            document["bufferViews"].pop()
            document["nodes"][0]["scale"] = [-1, 1, 1]
            document["buffers"][0]["uri"] = "mesh.bin"
            (self.root / "mesh.bin").write_bytes(blob)
            image = picture("JPEG")
            uri = "data:image/jpeg;base64," + base64.b64encode(image).decode()
            if kind == "external":
                (self.root / "base image.jpg").write_bytes(image)
                uri = "base%20image.jpg"
            document["images"] = [{"uri": uri}]
            path = self.root / f"{kind}.gltf"
            path.write_text(json.dumps(document))
            result = import_mesh.import_mesh(path, str(self.root / kind / "copy.model.json"))
            mesh = mesh_loader.load_mesh(result["mesh"])
            np.testing.assert_array_equal(mesh.face_uvs, [[[0, 0], [1, 1], [0, 1]]])
            self.assertEqual(mesh.texture.shape, (2, 2, 4))
            self.assertTrue((mesh.texture[:, :, 3] == 255).all())

    def test_cache_missing_corrupt_replaced_and_override(self):
        file = self.root / "texture.png"
        self.assertIsNone(mesh_loader.load_texture(file))
        file.write_bytes(b"invalid image")
        self.assertIsNone(mesh_loader.load_texture(file))
        file.write_bytes(picture())
        rgba = mesh_loader.load_texture(file)
        self.assertIs(rgba, mesh_loader.load_texture(str(file)))
        self.assertEqual(rgba.dtype, np.uint8)
        np.testing.assert_array_equal(rgba, PIXELS)
        Image.new("RGB", (4, 5), (1, 2, 3)).save(file)
        replaced = mesh_loader.load_texture(file)
        self.assertEqual(replaced.shape, (5, 4, 4))
        path = self.obj()
        original = mesh_loader.load_mesh(path, "Tile/Brass")
        original.normalized()
        override = mesh_loader.load_mesh(path, "Tile/Brass", texture_override=file)
        self.assertIs(override.normalized().texture, replaced)
        np.testing.assert_array_equal(original.normalized().texture, PIXELS)

    def test_glb_copies_relative_images(self):
        document, binary = gltf_data(b"")
        document["images"] = [{"uri": "base%20map.png"}]
        document["bufferViews"].pop()
        (self.root / "base map.png").write_bytes(picture())
        source = self.root / "external.glb"
        source.write_bytes(binary_gltf(document, binary))
        result = import_mesh.import_mesh(source, self.root / "out" / "panel.model.json")
        np.testing.assert_array_equal(mesh_loader.load_mesh(result["mesh"]).texture, PIXELS)

    def test_import_materials_and_scaled_bone_rest_frames(self):
        source = self.root / "panel.glb"
        source.write_bytes(binary_gltf(*gltf_data(picture())))
        out = self.root / "out" / "panel.model.json"
        import_mesh.import_mesh(source, str(out), scale=2)
        model = json.loads(out.read_text())
        self.assertEqual(model["properties"]["WorldPivot"], [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1])
        part = model["children"][0]
        self.assertEqual(part["attributes"], {"rbxsim_submesh": "Panel/Steel", "rbxsim_metallic": 0.92,
                                              "rbxsim_roughness": 0.22})
        np.testing.assert_array_equal(mesh_loader.load_texture(out.parent / part["properties"]["TextureID"]), PIXELS)
        base = part["children"][0]
        yaw = base["children"][0]
        pitch = yaw["children"][0]
        self.assertEqual([b["name"] for b in (base, yaw, pitch)], ["BaseBone", "YawBone", "PitchBone"])
        self.assertTrue(all(b["className"] == "Bone" for b in (base, yaw, pitch)))
        self.assertEqual(base["properties"]["CFrame"], [0, -2, 0, 0, -1, 0, 1, 0, 0, 0, 0, 1])
        self.assertEqual(yaw["properties"]["CFrame"][:3], [0, 2, 0])
        self.assertEqual(pitch["properties"]["CFrame"][:3], [0, 0, 1])
        xml = self.root / "panel.rbxmx"
        import_mesh.import_mesh(source, str(xml))
        self.assertEqual(len(ET.parse(xml).findall('.//Item[@class="Bone"]')), 3)
        import_mesh.import_mesh(source, str(out), rig=False)
        self.assertNotIn("children", json.loads(out.read_text())["children"][0])

    def test_import_obj_copies_nested_texture(self):
        out = self.root / "nested" / "tile.model.json"
        import_mesh.import_mesh(self.obj(), str(out))
        part = json.loads(out.read_text())["children"][0]
        self.assertEqual(part["properties"]["TextureID"], "mats/red tile.png")
        np.testing.assert_array_equal(mesh_loader.load_mesh(out.parent / "tile.obj", "Tile/Brass").texture, PIXELS)

    def test_legacy_defaults_and_image_containment(self):
        mesh = mesh_loader.inline_mesh([[0, 0, 0], [1, 0, 0], [0, 1, 0]], [[0, 1, 2]])
        self.assertIsNone(mesh.uvs)
        self.assertIsNone(mesh.face_uvs)
        self.assertIsNone(mesh.texture)
        self.assertEqual((mesh.metallic, mesh.roughness), (0, 0.7))
        self.assertEqual(mesh.base_color_factor, (1, 1, 1))
        self.assertEqual(mesh.emissive_factor, (0, 0, 0))
        document, binary = gltf_data(b"")
        document["images"] = [{"uri": "%2e%2e/outside.png"}]
        path = self.root / "outside.glb"
        path.write_bytes(binary_gltf(document, binary))
        with self.assertRaisesRegex(mesh_loader.MeshError, "outside"):
            mesh_loader.load_mesh(path)


if __name__ == "__main__":
    unittest.main(verbosity=2)
