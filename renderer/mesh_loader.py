from __future__ import annotations

import base64
import copy
import functools
import io
import json
import math
import os
import struct
from dataclasses import dataclass
from urllib.parse import unquote, unquote_to_bytes

import numpy as np
from PIL import Image

EXTENSIONS = (".obj", ".glb", ".gltf")
_COMPONENTS = {5120: "i1", 5121: "u1", 5122: "<i2", 5123: "<u2", 5125: "<u4", 5126: "<f4"}
_WIDTHS = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}


class MeshError(ValueError):
    pass


@dataclass(eq=False)
class Material:
    color: tuple | None = None
    base_color_factor: tuple = (1.0, 1.0, 1.0)
    emissive_factor: tuple = (0.0, 0.0, 0.0)
    metallic: float | None = None
    roughness: float | None = None
    texture: np.ndarray | None = None
    texture_path: str | None = None


class Group:

    def __init__(self, obj, material, color):
        surface = color if isinstance(color, Material) else Material(color=color)
        self.object, self.material, self.surface = obj, material, surface
        self.color = surface.color
        self.key = f"{obj}/{material}"
        self.corners, self.normals, self.colors = [], [], []
        self.uvs, self.face_uvs = [], []
        self.bones = []
        self.double_sided = False

    def finish(self):
        normals = None
        if any(n is not None for n in self.normals):
            normals = np.concatenate([n if n is not None else np.zeros_like(c)
                                      for n, c in zip(self.normals, self.corners)]).reshape(-1, 3, 3)
        self.normals = normals
        if self.uvs:
            self.uvs = self.uvs[0] if len(self.uvs) == 1 else np.concatenate(self.uvs)
            self.face_uvs = np.concatenate([uv if uv is not None else np.zeros((*c.shape[:2], 2), np.float32)
                                            for uv, c in zip(self.face_uvs, self.corners)])
        else:
            self.uvs = self.face_uvs = None
        self.corners = np.concatenate(self.corners).reshape(-1, 3, 3)
        self.colors = np.concatenate(self.colors).reshape(-1, 3)


class _NormalizedMesh(tuple):

    def __new__(cls, mesh, triangles, normals):
        result = super().__new__(cls, (triangles, normals))
        result.triangles, result.normals = triangles, normals
        result.uvs, result.face_uvs, result.texture = mesh.uvs, mesh.face_uvs, mesh.texture
        result.metallic, result.roughness = mesh.metallic, mesh.roughness
        result.base_color_factor, result.emissive_factor = mesh.base_color_factor, mesh.emissive_factor
        return result


class Mesh:

    def __init__(self, triangles, normals, colors, varied, bounds_min=None, bounds_max=None, double_sided=False,
                 *, uvs=None, face_uvs=None, texture=None, metallic=0.0, roughness=0.7,
                 base_color_factor=(1.0, 1.0, 1.0), emissive_factor=(0.0, 0.0, 0.0)):
        self.triangles, self.normals, self.colors = triangles, normals, colors
        self.varied = varied
        self.double_sided = double_sided
        self.uvs, self.face_uvs, self.texture = uvs, face_uvs, texture
        self.metallic, self.roughness = _unit(metallic), _unit(roughness)
        self.base_color_factor, self.emissive_factor = _rgb(base_color_factor), _rgb(emissive_factor)
        points = triangles.reshape(-1, 3)
        self.min = np.asarray(points.min(axis=0) if bounds_min is None else bounds_min, dtype=np.float64)
        self.max = np.asarray(points.max(axis=0) if bounds_max is None else bounds_max, dtype=np.float64)
        self.size = self.max - self.min
        self.center = (self.max + self.min) * 0.5
        self._normalized = None

    def normalized(self):
        if self._normalized is not None:
            return self._normalized
        flat = self.size <= 1e-9
        scale = np.where(flat, 1.0, self.size)
        triangles = (self.triangles - self.center) / scale
        triangles[:, :, flat] = 0.0
        normals = None
        if self.normals is not None:
            normals = self.normals * scale
            normals.flags.writeable = False
        triangles.flags.writeable = False
        self._normalized = _NormalizedMesh(self, triangles, normals)
        return self._normalized


MeshData = Mesh


def _decode_texture(source):
    try:
        with Image.open(source) as image:
            return np.asarray(image.convert("RGBA"), dtype=np.uint8)
    except (OSError, ValueError, SyntaxError, EOFError, struct.error, Image.DecompressionBombError):
        return None


@functools.lru_cache(maxsize=64)
def _load_texture(path, mtime, size):
    return _decode_texture(path)


def load_texture(path):
    if not path:
        return None
    try:
        path = os.path.abspath(path)
        stat = os.stat(path)
    except (OSError, ValueError, TypeError):
        return None
    return _load_texture(path, stat.st_mtime_ns, stat.st_size)


def _unit(value):
    return min(1.0, max(0.0, float(value)))


def _rgb(values):
    return tuple(_unit(v) for v in values[:3])


def linear_to_srgb(color):
    c = np.clip(np.asarray(color, dtype=np.float64), 0.0, 1.0)
    return np.where(c <= 0.0031308, c * 12.92, 1.055 * np.power(c, 1 / 2.4) - 0.055)


def beside(base_dir, reference, root=None):
    path = os.path.realpath(os.path.join(base_dir, reference.replace("\\", "/")))
    root = os.path.realpath(root or base_dir)
    try:
        inside = os.path.commonpath([root, path]) == root
    except ValueError:
        inside = False
    if not inside:
        raise MeshError(f"{reference!r} lies outside the model's folder")
    return path


def _map_filename(value):
    while value.startswith("-"):
        option, value = value.split(None, 1)
        if option in ("-o", "-s", "-t"):
            for _ in range(3):
                try:
                    number, rest = value.split(None, 1)
                    float(number)
                except ValueError:
                    break
                value = rest
        else:
            value = value.split(None, 2 if option == "-mm" else 1)[-1]
    return value.strip('"')


def mtl_materials(path, root=None):
    surfaces, current, linear = {}, None, False
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            if line.lstrip().startswith("#"):
                linear = linear or "Blender" in line
                continue
            line = line.partition("#")[0].strip()
            words = line.split()
            if len(words) < 2:
                continue
            tag = words[0]
            if tag == "newmtl":
                current = surfaces[line.split(None, 1)[1]] = Material()
            elif current is None:
                continue
            elif tag == "Kd" and len(words) >= 4:
                value = current.base_color_factor = _rgb(words[1:4])
                current.color = tuple(linear_to_srgb(value)) if linear else value
            elif tag == "Ke" and len(words) >= 4:
                current.emissive_factor = _rgb(words[1:4])
            elif tag == "Pm":
                current.metallic = _unit(words[1])
            elif tag == "Pr":
                current.roughness = _unit(words[1])
            elif tag == "Ns" and current.roughness is None:
                current.roughness = math.sqrt(2 / (max(0.0, float(words[1])) + 2))
            elif tag == "map_Kd":
                name = _map_filename(line.split(None, 1)[1])
                current.texture_path = beside(os.path.dirname(path), name, root)
    return surfaces


def load_mtl(path):
    return {name: m.color for name, m in mtl_materials(path).items() if m.color is not None}


def load_obj(path):
    positions, normals, texcoords, vertex_colors = [], [], [], []
    materials, groups, order = {}, {}, []
    obj, material = os.path.splitext(os.path.basename(path))[0], ""
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.partition("#")[0]
            words = line.split()
            if not words:
                continue
            tag = words[0]
            if tag == "v":
                positions.append([float(words[1]), float(words[2]), float(words[3])])
                vertex_colors.append([float(v) for v in words[4:7]] if len(words) >= 7 else None)
            elif tag == "vn":
                normals.append([float(words[1]), float(words[2]), float(words[3])])
            elif tag == "vt":
                texcoords.append((float(words[1]), 1.0 - float(words[2]) if len(words) > 2 else 1.0))
            elif tag == "f":
                corners = []
                for word in words[1:]:
                    refs = word.split("/")
                    v = int(refs[0])
                    t = int(refs[1]) if len(refs) > 1 and refs[1] else 0
                    n = int(refs[2]) if len(refs) > 2 and refs[2] else 0
                    v = v - 1 if v > 0 else len(positions) + v
                    t = t - 1 if t > 0 else (len(texcoords) + t if t < 0 else -1)
                    n = n - 1 if n > 0 else (len(normals) + n if n < 0 else -1)
                    if not 0 <= v < len(positions):
                        raise MeshError(f"{path}: face refers to vertex {word} which does not exist")
                    corners.append((v, t, n))
                key = (obj, material)
                if key not in groups:
                    groups[key] = []
                    order.append(key)
                for i in range(1, len(corners) - 1):
                    groups[key].append((corners[0], corners[i], corners[i + 1]))
            elif tag in ("o", "g") and len(words) > 1:
                obj = line.split(None, 1)[1].strip()
            elif tag == "usemtl" and len(words) > 1:
                material = line.split(None, 1)[1].strip()
            elif tag == "mtllib" and len(words) > 1:
                library = beside(os.path.dirname(path), line.split(None, 1)[1].strip())
                if os.path.isfile(library):
                    materials.update(mtl_materials(library, os.path.dirname(path)))
    points = np.array(positions, dtype=np.float64).reshape(-1, 3)
    normal_table = np.array(normals, dtype=np.float64).reshape(-1, 3)
    uv_table = np.asarray(texcoords, dtype=np.float32).reshape(-1, 2)
    out = []
    for key in order:
        faces = groups[key]
        if not faces:
            continue
        surface = materials.get(key[1], Material())
        if surface.texture_path and surface.texture is None:
            surface.texture = load_texture(surface.texture_path)
            if surface.texture is not None and surface.color is None:
                surface.color = surface.base_color_factor
        group = Group(key[0], key[1], surface)
        index, tex, normal = np.moveaxis(np.asarray(faces), -1, 0)
        group.corners = [points[index]]
        group.normals = [normal_table[normal] if normal.min() >= 0 and normal.max() < len(normals) else None]
        valid = (tex >= 0) & (tex < len(texcoords))
        if valid.any():
            group.uvs.append(uv_table)
            face_uvs = np.zeros((*tex.shape, 2), np.float32)
            face_uvs[valid] = uv_table[tex[valid]]
            group.face_uvs.append(face_uvs)
        base = group.color or (0.64, 0.64, 0.64)
        shades = np.tile(np.array(base, dtype=np.float64), (len(faces), 1))
        if all(vertex_colors[i] is not None for i in np.unique(index)):
            shades = np.array([np.mean([vertex_colors[i] for i in face], axis=0) for face in index])
            group.color = tuple(shades.mean(axis=0))
        group.colors = [shades]
        group.finish()
        out.append(group)
    return out


def _data_uri(uri):
    header, data = uri.split(",", 1)
    return base64.b64decode(data) if header.endswith(";base64") else unquote_to_bytes(data)


def gltf_container(path):
    with open(path, "rb") as handle:
        data = handle.read()
    binary = None
    if data[:4] == b"glTF":
        version, length = struct.unpack_from("<II", data, 4)
        if version != 2:
            raise MeshError(f"{path}: glTF version {version} is not supported")
        at, document = 12, None
        while at + 8 <= min(length, len(data)):
            size, kind = struct.unpack_from("<II", data, at)
            chunk = data[at + 8:at + 8 + size]
            if kind == 0x4E4F534A:
                document = json.loads(chunk.decode("utf-8"))
            elif kind == 0x004E4942 and binary is None:
                binary = chunk
            at += 8 + size
        if document is None:
            raise MeshError(f"{path}: GLB without a JSON chunk")
    else:
        document = json.loads(data.decode("utf-8-sig"))
    return document, binary


def _read_gltf(path):
    document, binary = gltf_container(path)
    buffers = []
    for entry in document.get("buffers", []):
        uri = entry.get("uri")
        if uri is None:
            buffers.append(binary or b"")
        elif uri.startswith("data:"):
            buffers.append(_data_uri(uri))
        else:
            with open(beside(os.path.dirname(path), unquote(uri)), "rb") as handle:
                buffers.append(handle.read())
    return document, buffers


def _gltf_image(path, document, buffers, source):
    image = document["images"][source]
    uri = image.get("uri")
    if uri and not uri.startswith("data:"):
        filename = beside(os.path.dirname(path), unquote(uri))
        return load_texture(filename), filename
    if uri:
        try:
            data = _data_uri(uri)
        except ValueError:
            return None, None
    elif "bufferView" in image:
        view = document["bufferViews"][image["bufferView"]]
        start = view.get("byteOffset", 0)
        data = buffers[view["buffer"]][start:start + view["byteLength"]]
    else:
        return None, None
    return _decode_texture(io.BytesIO(data)), None


def _accessor(document, buffers, number):
    accessor = document["accessors"][number]
    if "sparse" in accessor:
        raise MeshError("sparse glTF accessors are not supported")
    dtype = np.dtype(_COMPONENTS[accessor["componentType"]])
    width, count = _WIDTHS[accessor["type"]], accessor["count"]
    if "bufferView" not in accessor:
        return np.zeros((count, width))
    view = document["bufferViews"][accessor["bufferView"]]
    data = buffers[view["buffer"]]
    start = view.get("byteOffset", 0) + accessor.get("byteOffset", 0)
    element = dtype.itemsize * width
    stride = view.get("byteStride") or element
    if count and start + (count - 1) * stride + element > len(data):
        raise MeshError("glTF accessor reads past the end of its buffer")
    if stride == element:
        values = np.frombuffer(data, dtype, count * width, start).reshape(count, width)
    else:
        raw = np.frombuffer(data, np.uint8, (count - 1) * stride + element, start)
        rows = raw[np.arange(count)[:, None] * stride + np.arange(element)[None, :]]
        values = np.frombuffer(rows.tobytes(), dtype).reshape(count, width)
    if accessor.get("normalized") and dtype.kind in "iu":
        return np.maximum(values / np.iinfo(dtype).max, -1.0)
    return values


def _node_matrix(node):
    if "matrix" in node:
        return np.array(node["matrix"], dtype=np.float64).reshape(4, 4).T
    x, y, z, w = node.get("rotation", (0, 0, 0, 1))
    rotation = np.array([
        [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
        [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
        [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
    ])
    matrix = np.eye(4)
    matrix[:3, :3] = rotation * np.array(node.get("scale", (1, 1, 1)), dtype=np.float64)
    matrix[:3, 3] = node.get("translation", (0, 0, 0))
    return matrix


def load_gltf(path):
    document, buffers = _read_gltf(path)
    nodes = document.get("nodes", [])
    scenes = document.get("scenes")
    if scenes:
        roots = scenes[document.get("scene", 0)].get("nodes", [])
    else:
        children = {c for node in nodes for c in node.get("children", [])}
        roots = [i for i in range(len(nodes)) if i not in children]
    groups, order = {}, []
    images, surfaces = {}, {}
    joints = {joint for skin in document.get("skins", []) for joint in skin.get("joints", [])}
    bones, skinned = [], []

    def surface_for(index):
        if index not in surfaces:
            material = document["materials"][index] if index is not None else {}
            pbr = material.get("pbrMetallicRoughness", {})
            surface = Material()
            if index is not None:
                surface.base_color_factor = _rgb(pbr.get("baseColorFactor", (1, 1, 1)))
                surface.color = tuple(linear_to_srgb(surface.base_color_factor))
            if "metallicFactor" in pbr:
                surface.metallic = _unit(pbr["metallicFactor"])
            if "roughnessFactor" in pbr:
                surface.roughness = _unit(pbr["roughnessFactor"])
            if "emissiveFactor" in material:
                surface.emissive_factor = _rgb(material["emissiveFactor"])
            if "baseColorTexture" in pbr:
                texture = document["textures"][pbr["baseColorTexture"]["index"]]
                source = texture.get("source")
                if source is not None:
                    if source not in images:
                        images[source] = _gltf_image(path, document, buffers, source)
                    surface.texture, surface.texture_path = images[source]
            surfaces[index] = surface
        return surfaces[index]

    def visit(number, parent, depth, branch):
        if depth > 64:
            raise MeshError(f"{path}: glTF node tree is too deep or has a cycle")
        node = nodes[number]
        matrix = parent @ _node_matrix(node)
        if number in joints:
            bone = {"name": node.get("name", f"Bone{number}"), "world": matrix, "children": []}
            branch.append(bone)
            branch = bone["children"]
        if "mesh" in node:
            add_mesh(node, number, matrix)
        for child in node.get("children", []):
            visit(child, matrix, depth + 1, branch)

    def add_mesh(node, number, matrix):
        mesh = document["meshes"][node["mesh"]]
        name = node.get("name") or mesh.get("name") or f"node{number}"
        linear = matrix[:3, :3]
        determinant = np.linalg.det(linear)
        normal_matrix = np.linalg.pinv(linear).T
        for primitive in mesh.get("primitives", []):
            mode = primitive.get("mode", 4)
            attributes = primitive.get("attributes", {})
            if mode not in (4, 5, 6) or "POSITION" not in attributes:
                continue
            if "KHR_draco_mesh_compression" in primitive.get("extensions", {}):
                raise MeshError(f"{path}: Draco compressed meshes are not supported")
            points = _accessor(document, buffers, attributes["POSITION"]).astype(np.float64)
            points = points @ linear.T + matrix[:3, 3]
            if "indices" in primitive:
                index = _accessor(document, buffers, primitive["indices"]).astype(np.int64).ravel()
            else:
                index = np.arange(len(points))
            if mode == 4:
                faces = index[:len(index) // 3 * 3].reshape(-1, 3)
            elif mode == 5:
                faces = np.array([(index[i], index[i + 1 + i % 2], index[i + 2 - i % 2])
                                  for i in range(len(index) - 2)]).reshape(-1, 3)
            else:
                faces = np.array([(index[i + 1], index[i + 2], index[0])
                                  for i in range(len(index) - 2)]).reshape(-1, 3)
            if not len(faces):
                continue
            if faces.min() < 0 or faces.max() >= len(points):
                raise MeshError(f"{path}: face index out of range")
            if determinant < 0:
                faces = faces[:, ::-1]
            mid = primitive.get("material")
            material = document["materials"][mid] if mid is not None else {}
            label = material.get("name") or (f"material{mid}" if mid is not None else "")
            surface = surface_for(mid)
            key = (name, label)
            if key not in groups:
                groups[key] = Group(name, label, surface)
                order.append(key)
            group = groups[key]
            if "skin" in node and not skinned:
                skinned.append(group)
            group.double_sided = group.double_sided or bool(material.get("doubleSided"))
            corners = points[faces]
            group.corners.append(corners)
            normals = None
            if "NORMAL" in attributes:
                values = _accessor(document, buffers, attributes["NORMAL"]).astype(np.float64) @ normal_matrix.T
                values /= np.maximum(np.linalg.norm(values, axis=1, keepdims=True), 1e-12)
                normals = values[faces]
            group.normals.append(normals)
            face_uvs = None
            if "TEXCOORD_0" in attributes:
                uv = _accessor(document, buffers, attributes["TEXCOORD_0"]).astype(np.float32, copy=False)
                if uv.shape != (len(points), 2):
                    raise MeshError(f"{path}: TEXCOORD_0 must have one UV pair per vertex")
                group.uvs.append(uv)
                face_uvs = uv[faces]
            group.face_uvs.append(face_uvs)
            shades = np.tile(np.array(surface.color or (0.64, 0.64, 0.64), dtype=np.float64), (len(faces), 1))
            if "COLOR_0" in attributes:
                values = _accessor(document, buffers, attributes["COLOR_0"]).astype(np.float64)[:, :3]
                shades = linear_to_srgb(values[faces].mean(axis=1) * surface.base_color_factor)
                group.color = tuple(shades.mean(axis=0))
            group.colors.append(shades)

    for root in roots:
        visit(root, np.eye(4), 0, bones)
    out = [groups[key] for key in order]
    if out and bones:
        (skinned or out)[0].bones = bones
    for group in out:
        group.finish()
    return out


@functools.lru_cache(maxsize=32)
def _load_groups(path, mtime, size):
    extension = os.path.splitext(path)[1].lower()
    if extension == ".obj":
        groups = load_obj(path)
    elif extension in (".glb", ".gltf"):
        groups = load_gltf(path)
    else:
        raise MeshError(f"{path}: not a mesh file ({', '.join(EXTENSIONS)})")
    if not groups:
        raise MeshError(f"{path}: no triangles")
    return groups


def load_groups(path):
    path = os.path.abspath(path)
    stat = os.stat(path)
    return _load_groups(path, stat.st_mtime_ns, stat.st_size)


def select(groups, submesh):
    if not submesh:
        return groups
    chosen = [g for g in groups if g.key == submesh]
    chosen = chosen or [g for g in groups if g.object == submesh]
    if not chosen:
        raise MeshError(f"no submesh {submesh!r}; the file has {', '.join(g.key for g in groups)}")
    return chosen


def combine(groups):
    triangles = np.concatenate([g.corners for g in groups])
    normals = None
    if any(g.normals is not None for g in groups):
        normals = np.concatenate([g.normals if g.normals is not None else np.zeros_like(g.corners)
                                  for g in groups])
    colors = np.concatenate([g.colors for g in groups])
    varied = bool(np.ptp(colors, axis=0).max() > 1 / 255)
    surface = groups[0].surface
    uvs, face_uvs = groups[0].uvs, groups[0].face_uvs
    if len(groups) > 1:
        tables = {id(g.uvs): g.uvs for g in groups if g.uvs is not None}
        if tables:
            uvs = np.concatenate(list(tables.values()))
            face_uvs = np.concatenate([g.face_uvs if g.face_uvs is not None else
                                       np.zeros((len(g.corners), 3, 2), np.float32) for g in groups])
        if any(g.surface is not surface for g in groups):
            surface = Material()
            if face_uvs is not None:
                surface.texture, face_uvs = _atlas(groups, face_uvs)
                if surface.texture is not None:
                    uvs = face_uvs.reshape(-1, 2)
    return Mesh(triangles, normals, colors, varied, double_sided=any(g.double_sided for g in groups),
                uvs=uvs, face_uvs=face_uvs, texture=surface.texture,
                metallic=surface.metallic if surface.metallic is not None else 0.0,
                roughness=surface.roughness if surface.roughness is not None else 0.7,
                base_color_factor=surface.base_color_factor, emissive_factor=surface.emissive_factor)


def _atlas(groups, face_uvs):
    images = {id(g.surface.texture): g.surface.texture for g in groups if g.surface.texture is not None}
    if not images:
        return None, face_uvs
    if len(images) == 1 and all(g.surface.texture is not None for g in groups):
        return next(iter(images.values())), face_uvs
    width = max(image.shape[1] for image in images.values()) + 2
    height = sum(image.shape[0] + 2 for image in images.values()) + 3
    if width * height > 16777216:
        return None, face_uvs
    atlas = np.full((height, width, 4), 255, np.uint8)
    offsets, y = {}, 1
    for key, image in images.items():
        h, w = image.shape[:2]
        atlas[y - 1:y + h + 1, :w + 2] = np.pad(image, ((1, 1), (1, 1), (0, 0)), mode="edge")
        offsets[key] = y
        y += h + 2
    start = 0
    for g in groups:
        image = g.surface.texture
        coords = face_uvs[start:start + len(g.corners)]
        if image is None or g.face_uvs is None:
            coords[:] = (1, height - 2)
        else:
            h, w = image.shape[:2]
            np.clip(coords, 0, 1, out=coords)
            coords *= (w - 1, h - 1)
            coords += (1, offsets[id(image)])
        start += len(g.corners)
    face_uvs /= (width - 1, height - 1)
    return atlas, face_uvs


@functools.lru_cache(maxsize=256)
def _load_mesh(path, mtime, size, submesh):
    return combine(select(_load_groups(path, mtime, size), submesh))


def load_mesh(path, submesh=None, texture_override=None):
    path = os.path.abspath(path)
    stat = os.stat(path)
    mesh = _load_mesh(path, stat.st_mtime_ns, stat.st_size, submesh or None)
    if texture_override:
        texture = load_texture(texture_override)
        if texture is not None:
            mesh = copy.copy(mesh)
            mesh.texture = texture
            mesh._normalized = None
    return mesh


load = load_mesh


def inline_mesh(verts, faces, face_colors=None, bounds=None):
    points = np.array(verts, dtype=np.float64).reshape(-1, 3)
    index = np.array(faces, dtype=np.int64).reshape(-1, 3)
    if not len(index):
        raise MeshError("mesh has no faces")
    if index.min() < 0 or index.max() >= len(points):
        raise MeshError("face index out of range")
    if face_colors:
        colors = np.array(face_colors, dtype=np.float64).reshape(-1, 3)
        if len(colors) != len(index):
            raise MeshError("faceColors needs one colour per face")
    else:
        colors = np.full((len(index), 3), 0.64)
    varied = bool(face_colors) and bool(np.ptp(colors, axis=0).max() > 1 / 255)
    lo, hi = bounds if bounds else (None, None)
    return Mesh(points[index], None, colors, varied, lo, hi)
