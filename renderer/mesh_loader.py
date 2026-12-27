from __future__ import annotations

import base64
import functools
import json
import os
import struct

import numpy as np

EXTENSIONS = (".obj", ".glb", ".gltf")
_COMPONENTS = {5120: "i1", 5121: "u1", 5122: "<i2", 5123: "<u2", 5125: "<u4", 5126: "<f4"}
_WIDTHS = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}


class MeshError(ValueError):
    pass


class Group:

    def __init__(self, obj, material, color):
        self.object, self.material, self.color = obj, material, color
        self.key = f"{obj}/{material}"
        self.corners, self.normals, self.colors = [], [], []
        self.double_sided = False

    def finish(self):
        normals = None
        if any(n is not None for n in self.normals):
            normals = np.concatenate([n if n is not None else np.zeros_like(c)
                                      for n, c in zip(self.normals, self.corners)]).reshape(-1, 3, 3)
        self.normals = normals
        self.corners = np.concatenate(self.corners).reshape(-1, 3, 3)
        self.colors = np.concatenate(self.colors).reshape(-1, 3)


class Mesh:

    def __init__(self, triangles, normals, colors, varied, bounds_min=None, bounds_max=None, double_sided=False):
        self.triangles, self.normals, self.colors = triangles, normals, colors
        self.varied = varied
        self.double_sided = double_sided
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
        self._normalized = triangles, normals
        return self._normalized


def linear_to_srgb(color):
    c = np.clip(np.asarray(color, dtype=np.float64), 0.0, 1.0)
    return np.where(c <= 0.0031308, c * 12.92, 1.055 * np.power(c, 1 / 2.4) - 0.055)


def _beside(base_dir, reference):
    path = os.path.realpath(os.path.join(base_dir, reference.replace("\\", "/")))
    root = os.path.realpath(base_dir)
    if os.path.commonpath([root, path]) != root:
        raise MeshError(f"{reference!r} lies outside the model's folder")
    return path




def load_mtl(path):
    colors, name, linear = {}, None, False
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            words = line.split()
            if not words:
                continue
            if words[0].startswith("#"):
                linear = linear or "Blender" in line
            elif words[0] == "newmtl":
                name = line.split(None, 1)[1].strip()
            elif words[0] == "Kd" and name is not None and len(words) >= 4:
                value = [float(v) for v in words[1:4]]
                colors[name] = tuple(linear_to_srgb(value)) if linear else tuple(value)
    return colors


def load_obj(path):
    positions, normals, vertex_colors = [], [], []
    materials, groups, order = {}, {}, []
    obj, material = os.path.splitext(os.path.basename(path))[0], ""
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            words = line.split()
            if not words:
                continue
            tag = words[0]
            if tag == "v":
                positions.append([float(words[1]), float(words[2]), float(words[3])])
                vertex_colors.append([float(v) for v in words[4:7]] if len(words) >= 7 else None)
            elif tag == "vn":
                normals.append([float(words[1]), float(words[2]), float(words[3])])
            elif tag == "f":
                corners = []
                for word in words[1:]:
                    refs = word.split("/")
                    v = int(refs[0])
                    n = int(refs[2]) if len(refs) > 2 and refs[2] else 0
                    v = v - 1 if v > 0 else len(positions) + v
                    n = n - 1 if n > 0 else (len(normals) + n if n < 0 else None)
                    if not 0 <= v < len(positions):
                        raise MeshError(f"{path}: face refers to vertex {word} which does not exist")
                    corners.append((v, n))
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
                library = _beside(os.path.dirname(path), line.split(None, 1)[1].strip())
                if os.path.isfile(library):
                    materials.update(load_mtl(library))
    points = np.array(positions, dtype=np.float64).reshape(-1, 3)
    normal_table = np.array(normals, dtype=np.float64).reshape(-1, 3)
    out = []
    for key in order:
        faces = groups[key]
        if not faces:
            continue
        group = Group(key[0], key[1], materials.get(key[1]))
        index = np.array([[corner[0] for corner in face] for face in faces])
        group.corners = [points[index]]
        if all(corner[1] is not None and 0 <= corner[1] < len(normals) for face in faces for corner in face):
            group.normals = [normal_table[np.array([[corner[1] for corner in face] for face in faces])]]
        else:
            group.normals = [None]
        base = group.color or (0.64, 0.64, 0.64)
        shades = np.tile(np.array(base, dtype=np.float64), (len(faces), 1))
        if all(vertex_colors[i] is not None for i in np.unique(index)):
            shades = np.array([np.mean([vertex_colors[i] for i in face], axis=0) for face in index])
            group.color = tuple(shades.mean(axis=0))
        group.colors = [shades]
        group.finish()
        out.append(group)
    return out




def _read_gltf(path):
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
    buffers = []
    for entry in document.get("buffers", []):
        uri = entry.get("uri")
        if uri is None:
            buffers.append(binary or b"")
        elif uri.startswith("data:"):
            buffers.append(base64.b64decode(uri.split(",", 1)[1]))
        else:
            with open(_beside(os.path.dirname(path), uri.replace("%20", " ")), "rb") as handle:
                buffers.append(handle.read())
    return document, buffers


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

    def visit(number, parent, depth):
        if depth > 64:
            raise MeshError(f"{path}: glTF node tree is too deep or has a cycle")
        node = nodes[number]
        matrix = parent @ _node_matrix(node)
        if "mesh" in node:
            add_mesh(node, number, matrix)
        for child in node.get("children", []):
            visit(child, matrix, depth + 1)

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
            material = {}
            if "material" in primitive:
                material = document["materials"][primitive["material"]]
            label = material.get("name") or (f"material{primitive['material']}" if material else "")
            factor = material.get("pbrMetallicRoughness", {}).get("baseColorFactor")
            color = tuple(linear_to_srgb(factor[:3])) if factor else None
            if material and color is None:
                color = (1.0, 1.0, 1.0)
            key = (name, label)
            if key not in groups:
                groups[key] = Group(name, label, color)
                order.append(key)
            group = groups[key]
            group.double_sided = group.double_sided or bool(material.get("doubleSided"))
            corners = points[faces]
            group.corners.append(corners)
            normals = None
            if "NORMAL" in attributes:
                values = _accessor(document, buffers, attributes["NORMAL"]).astype(np.float64) @ normal_matrix.T
                values /= np.maximum(np.linalg.norm(values, axis=1, keepdims=True), 1e-12)
                normals = values[faces]
            group.normals.append(normals)
            shades = np.tile(np.array(color or (0.64, 0.64, 0.64), dtype=np.float64), (len(faces), 1))
            if "COLOR_0" in attributes:
                values = _accessor(document, buffers, attributes["COLOR_0"]).astype(np.float64)[:, :3]
                tint = np.array(factor[:3] if factor else (1, 1, 1), dtype=np.float64)
                shades = linear_to_srgb(values[faces].mean(axis=1) * tint)
                group.color = tuple(shades.mean(axis=0))
            group.colors.append(shades)

    for root in roots:
        visit(root, np.eye(4), 0)
    out = [groups[key] for key in order]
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
    return Mesh(triangles, normals, colors, varied, double_sided=any(g.double_sided for g in groups))


@functools.lru_cache(maxsize=256)
def _load_mesh(path, mtime, size, submesh):
    return combine(select(_load_groups(path, mtime, size), submesh))


def load_mesh(path, submesh=None):
    path = os.path.abspath(path)
    stat = os.stat(path)
    return _load_mesh(path, stat.st_mtime_ns, stat.st_size, submesh or None)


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
