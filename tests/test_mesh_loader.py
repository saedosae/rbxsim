import base64
import contextlib
import io
import json
import os
import struct
import sys
import tempfile

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "renderer"))
sys.path.insert(0, os.path.join(HERE, "..", "tools"))

import import_mesh  # noqa: E402
import mesh_loader  # noqa: E402
from render import PART_COLUMNS, Renderer, ViewportRenderer  # noqa: E402

W, H = 320, 240
CUBE_VERTS = [(x, y, z) for x in (-0.5, 0.5) for y in (-0.5, 0.5) for z in (-0.5, 0.5)]
CUBE_QUADS = [(0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)]
CUBE_TRIANGLES = [t for a, b, c, d in CUBE_QUADS for t in ((a, b, c), (a, c, d))]


def write(folder, name, content):
    path = os.path.join(folder, name)
    with open(path, "wb") as handle:
        handle.write(content if isinstance(content, bytes) else content.encode("utf-8"))
    return path


def camera(pos=(4.0, 3.0, 6.0), target=(0.0, 0.0, 0.0), fov=40):
    pos, target = np.array(pos, dtype=float), np.array(target, dtype=float)
    look = (target - pos) / np.linalg.norm(target - pos)
    right = np.cross(look, (0, 1, 0))
    right /= np.linalg.norm(right)
    return {"pos": pos.tolist(), "look": look.tolist(), "right": right.tolist(),
            "up": np.cross(right, look).tolist(), "fov": fov}


def part(pos=(0, 0, 0), size=(2, 2, 2), color=(0.8, 0.5, 0.2), mesh=None, **extra):
    out = {"id": "p", "shape": "Block", "pos": list(pos), "size": list(size), "color": list(color), "transparency": 0,
           "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1], **extra}
    if mesh:
        out["mesh"] = mesh
    return out


def shot(parts, cam=None):
    snap = {"meta": {"viewport": [W, H]}, "camera": cam or camera(), "lighting": {"clockTime": 14.0}, "parts": parts}
    renderer = Renderer(snap, no_telemetry=True)
    return renderer, np.array(renderer.render().convert("RGB"), dtype=np.int16)


def cube_mesh():
    return {"kind": "Inline", "verts": CUBE_VERTS, "faces": CUBE_TRIANGLES}


def drawn(image, empty):
    return np.abs(image - empty).max(axis=2) > 8


def glb(document, blob):
    text = json.dumps(document).encode("utf-8")
    text += b" " * (-len(text) % 4)
    blob += b"\0" * (-len(blob) % 4)
    body = struct.pack("<II", len(text), 0x4E4F534A) + text + struct.pack("<II", len(blob), 0x004E4942) + blob
    return b"glTF" + struct.pack("<II", 2, 12 + len(body)) + body


def triangle_document(component, index_format):
    positions = struct.pack("<9f", 0, 0, 0, 1, 0, 0, 0, 1, 0)
    indices = struct.pack(f"<3{index_format}", 0, 1, 2)
    colors = bytes((255, 0, 0, 255)) * 3
    blob = positions + colors + indices
    document = {
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}],
        "nodes": [
            {"name": "root", "translation": [10, 0, 0], "children": [1, 2]},
            {"name": "scaled", "mesh": 0, "scale": [2, 3, 1]},
            {"name": "turned", "mesh": 1, "rotation": [0, 0, 0.7071067811865476, 0.7071067811865476]},
        ],
        "meshes": [
            {"primitives": [{"attributes": {"POSITION": 0}, "indices": 2, "material": 0}]},
            {"primitives": [{"attributes": {"POSITION": 0, "COLOR_0": 1}, "indices": 2}]},
        ],
        "materials": [{"name": "Red", "pbrMetallicRoughness": {"baseColorFactor": [1, 0.214041, 0, 1]}}],
        "buffers": [{"byteLength": len(blob)}],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": 36},
            {"buffer": 0, "byteOffset": 36, "byteLength": 12},
            {"buffer": 0, "byteOffset": 48, "byteLength": len(indices)},
        ],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
            {"bufferView": 1, "componentType": 5121, "normalized": True, "count": 3, "type": "VEC4"},
            {"bufferView": 2, "componentType": component, "count": 3, "type": "SCALAR"},
        ],
    }
    return document, blob


def test_obj_faces_groups_and_materials(folder):
    write(folder, "two.mtl", "newmtl red\nKd 1 0 0\nnewmtl grey\nKd 0.5 0.5 0.5\n")
    path = write(folder, "two.obj", "\n".join([
        "mtllib two.mtl", "o panel", "v 0 0 0", "v 2 0 0", "v 2 2 0", "v 1 3 0", "v 0 2 0", "vn 0 0 1", "vt 0 0",
        "usemtl red", "f 1//1 2//1 3//1 4//1 5//1", "o tip", "v 0 0 4", "v 1 0 4", "v 0 1 4",
        "usemtl grey", "f -3/1 -2/1 -1/1", "f 6 7 8", "f 6/1/1 7/1/1 8/1/1",
    ]) + "\n")
    groups = mesh_loader.load_groups(path)
    assert [g.key for g in groups] == ["panel/red", "tip/grey"]
    assert len(groups[0].corners) == 3, "a pentagon fans into three triangles"
    assert len(groups[1].corners) == 3
    assert groups[0].color == (1.0, 0.0, 0.0) and groups[1].color == (0.5, 0.5, 0.5)
    mesh = mesh_loader.load_mesh(path, "panel")
    assert mesh.min.tolist() == [0, 0, 0] and mesh.max.tolist() == [2, 3, 0]
    triangles, _ = mesh.normalized()
    assert triangles[:, :, :2].min() == -0.5 and triangles[:, :, :2].max() == 0.5 and not triangles[:, :, 2].any()
    assert mesh_loader.load_mesh(path).varied and not mesh.varied
    write(folder, "two.mtl", "# Blender 5.2.2 MTL File\nnewmtl grey\nKd 0.214041 0.214041 0.214041\n")
    assert abs(mesh_loader.load_mtl(os.path.join(folder, "two.mtl"))["grey"][0] - 0.5) < 1e-3, "Blender Kd is linear"


def test_glb_hierarchy_colours_and_index_types(folder):
    for component, index_format in ((5121, "B"), (5123, "H"), (5125, "I")):
        document, blob = triangle_document(component, index_format)
        path = write(folder, f"tri{component}.glb", glb(document, blob))
        groups = mesh_loader.load_groups(path)
        assert [g.key for g in groups] == ["scaled/Red", "turned/"]
        scaled, turned = (mesh_loader.load_mesh(path, name) for name in ("scaled", "turned"))
        assert np.allclose((scaled.min, scaled.max), ((10, 0, 0), (12, 3, 0)))
        assert np.allclose((turned.min, turned.max), ((9, 0, 0), (10, 1, 0)), atol=1e-6)
        assert np.allclose(groups[0].color, (1, 0.5, 0), atol=2e-3), "baseColorFactor is linear"
        assert np.allclose(groups[1].color, (1, 0, 0))


def test_gltf_buffers(folder):
    document, blob = triangle_document(5123, "H")
    embedded = dict(document, buffers=[{"byteLength": len(blob),
                                        "uri": "data:application/octet-stream;base64," + base64.b64encode(blob).decode()}])
    write(folder, "blob.bin", blob)
    external = dict(document, buffers=[{"byteLength": len(blob), "uri": "blob.bin"}])
    for name, value in (("embedded.gltf", embedded), ("external.gltf", external)):
        assert len(mesh_loader.load_groups(write(folder, name, json.dumps(value)))) == 2
    outside = dict(document, buffers=[{"byteLength": len(blob), "uri": "../blob.bin"}])
    try:
        mesh_loader.load_groups(write(folder, "outside.gltf", json.dumps(outside)))
    except mesh_loader.MeshError as error:
        assert "outside" in str(error)
    else:
        raise AssertionError("a buffer outside the model's folder was read")


def test_cube_mesh_draws_like_a_block(folder):
    for cam in (camera(), camera((-5, 4, 3)), camera((2, -3, -5))):
        _, block = shot([part()], cam)
        _, mesh = shot([part(mesh=cube_mesh())], cam)
        _, empty = shot([], cam)
        covered = drawn(block, empty)
        differs = np.abs(block - mesh).max(axis=2) > 3
        assert covered.sum() > 1500
        assert differs.sum() < covered.sum() * 0.06, f"{differs.sum()} of {covered.sum()} pixels differ"
        assert (covered ^ drawn(mesh, empty)).sum() < covered.sum() * 0.02


def test_many_triangles_do_not_share_face_ids(folder):
    steps = 24
    verts = [(i / steps - 0.5, j / steps - 0.5, 0) for j in range(steps + 1) for i in range(steps + 1)]
    faces, colors = [], []
    for j in range(steps):
        for i in range(steps):
            a = j * (steps + 1) + i
            faces += [(a, a + 1, a + steps + 2), (a, a + steps + 2, a + steps + 1)]
            colors += [(1, 0, 0) if (i + j) % 2 else (0, 0, 1)] * 2
    assert len(faces) > 1000
    grid = part((-1.5, 0, 0), (2.5, 2.5, 0.001), mesh={"kind": "Inline", "verts": verts, "faces": faces,
                                                       "faceColors": colors})
    green = part((1.5, 0, 0), color=(0, 1, 0))
    cam = camera((0, 0, 7), (0, 0, 0))
    renderer, both = shot([grid, green], cam)
    _, alone = shot([green], cam)
    assert np.array_equal(both[:, 200:], alone[:, 200:]), "the block after the mesh keeps its colours"
    used = np.unique(renderer.owner)
    assert len(used) > 1000
    patch = both[100:140, 70:110]
    assert (patch[:, :, 0] > patch[:, :, 2] + 40).any() and (patch[:, :, 2] > patch[:, :, 0] + 40).any()


def test_concave_shape_shows_the_sky_and_faces_shade_by_angle(folder):
    u_shape = []
    faces = []
    for x0, x1, y0, y1 in ((-0.5, -0.3, -0.5, 0.5), (0.3, 0.5, -0.5, 0.5), (-0.3, 0.3, -0.5, -0.3)):
        base = len(u_shape)
        u_shape += [(x0 if x < 0 else x1, y0 if y < 0 else y1, z) for x, y, z in CUBE_VERTS]
        faces += [tuple(base + i for i in t) for t in CUBE_TRIANGLES]
    cam = camera((0.037, 0.021, 8), (0.037, 0.021, 0))
    mesh = {"kind": "Inline", "verts": u_shape, "faces": faces}
    _, image = shot([part(size=(3, 3, 1), mesh=mesh)], cam)
    _, block = shot([part(size=(3, 3, 1))], cam)
    _, empty = shot([], cam)
    middle = (slice(H // 2 - 30, H // 2 - 5), slice(W // 2 - 10, W // 2 + 10))
    assert np.array_equal(image[middle], empty[middle]), "the notch of the U shows what is behind it"
    assert drawn(block, empty)[middle].all(), "a box would have covered it"
    renderer, _ = shot([part(mesh=cube_mesh())])
    assert len({renderer.face_colors[face] for face in np.unique(renderer.owner) if face}) >= 3


def test_file_normals_shade_smoothly(folder):
    around = 8
    lines = []
    for y in (-1, 1):
        for i in range(around):
            a = np.pi * 2 * i / around
            lines.append(f"v {np.cos(a)} {y} {np.sin(a)}")
    for i in range(around):
        a = np.pi * 2 * i / around
        lines.append(f"vn {np.cos(a)} 0 {np.sin(a)}")
    for i in range(around):
        j = (i + 1) % around
        lines.append(f"f {i + 1}//{i + 1} {i + around + 1}//{i + 1} {j + around + 1}//{j + 1} {j + 1}//{j + 1}")
    smooth = write(folder, "smooth.obj", "\n".join(lines) + "\n")
    flat = write(folder, "flat.obj", "\n".join(l if not l.startswith("f ") else
                                               "f " + " ".join(w.split("/")[0] for w in l.split()[1:])
                                               for l in lines) + "\n")
    cam = camera((0, 0, 6), (0, 0, 0))
    counts = []
    for path in (flat, smooth):
        _, image = shot([part(mesh={"kind": "FileMesh", "file": path})], cam)
        row = image[H // 2 + 7, W // 2 - 55:W // 2 + 55]
        counts.append(len({tuple(p) for p in row.tolist()}))
    assert counts[0] <= 8 and counts[1] >= 3 * counts[0], counts


def test_batch_rasterizer_matches_the_triangle_rasterizer(folder):
    rng = np.random.default_rng(3)
    screens = []
    for i in range(400):
        spread = (2, 8, 30, 200)[i % 4]
        points = rng.uniform((-10, -10), (330, 250)) + rng.uniform(-spread, spread, (3, 2))
        if i % 3 == 0:
            points = np.round(points) + 0.5
        depth = [0.25] * 3 if i % 5 == 0 else rng.uniform(0.01, 5, 3)
        screens.append(np.column_stack([points, depth]))
    screens = np.array(screens)
    ids = np.arange(400, 0, -1)
    buffers = []
    for batched in (False, True):
        renderer = Renderer({"camera": camera()}, W, H)
        renderer._reset_buffers(np.zeros((H, W, 4), dtype=np.uint8))
        both = np.concatenate([screens, screens])
        faces = np.concatenate([ids, ids + 1000])
        if batched:
            renderer._raster_batch(both, faces)
        else:
            for triangle, face in zip(both.tolist(), faces.tolist()):
                renderer._raster_tri_opaque(*triangle, face)
        buffers.append((renderer.zbuf.copy(), renderer.owner.copy()))
    assert np.array_equal(buffers[0][0], buffers[1][0]) and np.array_equal(buffers[0][1], buffers[1][1])


def test_shared_diagonal_keeps_its_center_pixel(folder):
    for size, x, y in ((9, 0.3, 0.8), (65, 0.4, 0.9)):
        a, b = (x, y, 1), (size - x, size - y, 1)
        triangles = np.array([[a, b, (x, b[1], 1)], [b, a, (b[0], y, 1)]])
        for batched in (False, True):
            renderer = Renderer({"camera": camera()}, size, size)
            renderer._reset_buffers(np.zeros((size, size, 4), dtype=np.uint8))
            if batched:
                renderer._raster_batch(triangles, np.array([2, 1]))
            else:
                for triangle, face in zip(triangles.tolist(), (2, 1)):
                    renderer._raster_tri_opaque(*triangle, face)
            assert renderer.owner[size // 2, size // 2] == 1


def test_only_visible_mesh_faces_are_shaded(folder):
    hidden = part(mesh=cube_mesh(), color=(1, 0, 0))
    front = part((0, 0, 3), mesh=cube_mesh(), color=(0, 1, 0))
    renderer, image = shot([hidden, front], camera((0, 0, 7)))
    assert np.array_equal(image, shot([front], camera((0, 0, 7)))[1])
    visible = set(renderer.used_faces) - {0}
    assert visible and visible == set(renderer.faces) == set(renderer.face_colors)
    for face in visible:
        base, n, material, world, nearby, depth = renderer.faces[face]
        assert base == (0, 1, 0)
        center = renderer._face_center(world)
        assert renderer.face_colors[face] == renderer._opaque_shade(base, n, material, center, nearby, depth)


def test_mesh_lighting_matches_scalar_shading(folder):
    rng = np.random.default_rng(42)
    lights = [{"kind": kind, "pos": rng.uniform(-2, 2, 3).tolist(), "range": 10, "color": rng.random(3).tolist(),
               "dir": None if kind == "PointLight" else [0, 0, -1]}
              for kind in ("PointLight", "SpotLight", "SurfaceLight") * 2]
    base = rng.random((32, 3))
    normals = rng.normal(size=(32, 3))
    normals /= np.linalg.norm(normals, axis=1, keepdims=True)
    points = rng.uniform(-3, 3, (32, 3))
    depths = rng.uniform(0.1, 55, 32)
    for clock in (0, 14):
        light = {"clockTime": clock, "colorShiftTop": [0.2, 0.4, 0.5], "exposureCompensation": 1, "fogEnd": 50}
        renderer = Renderer({"camera": camera(), "lights": lights, "lighting": light})
        for material in ("Wood", "Metal", "Neon"):
            for nearby in (None, np.arange(3), np.arange(6)):
                expected = [renderer._opaque_shade(tuple(c), tuple(n), material, tuple(p), nearby, d)
                            for c, n, p, d in zip(base, normals, points, depths)]
                actual = renderer._opaque_shade_batch(base, normals, material, points, nearby, depths)
                assert np.array_equal(actual, expected), (clock, material, nearby)


def test_packed_parts_draw_what_the_plain_list_draws(folder):
    parts = [part((-1, 0, 0), mesh=cube_mesh()), part((1, 0, 0), color=(0, 1, 0)),
             part((0, 1.2, 0), (1, 1, 1), mesh=cube_mesh(), transparency=0.5)]
    rows = np.zeros((len(parts), PART_COLUMNS))
    details = {}
    for i, p in enumerate(parts):
        rows[i] = [*p["pos"], *p["size"], *p["right"], *p["up"], *p["look"], *p["color"], p["transparency"], 0, 0, i]
        if "mesh" in p:
            details[str(i)] = {"mesh": p["mesh"]}
        p["id"] = str(i)
    _, plain = shot(parts)
    _, packed = shot({"rows": rows, "details": details, "materials": ["Plastic"], "count": len(parts)})
    assert np.array_equal(plain, packed)


def test_viewport_renderer_draws_the_mesh(folder):
    scene = {"camera": camera(), "parts": [part(mesh=cube_mesh())], "lightDirection": [-1, -2, -3]}
    image = np.array(ViewportRenderer(scene, 160, 120).image())
    assert image[60, 80, 3] == 255 and image[0, 0, 3] == 0
    assert len({tuple(p) for p in image[image[:, :, 3] == 255].tolist()}) >= 3


def test_missing_file_is_reported_and_drawn_as_a_box(folder):
    errors = io.StringIO()
    with contextlib.redirect_stderr(errors):
        _, image = shot([part(mesh={"kind": "FileMesh", "file": os.path.join(folder, "gone.obj")})])
    _, block = shot([part()])
    assert np.array_equal(image, block) and "gone.obj" in errors.getvalue()


def test_import_writes_model_files(folder):
    lines = [f"v {x * 2} {y * 4} {z}" for x, y, z in CUBE_VERTS]
    lines += ["f " + " ".join(str(i + 1) for i in quad) for quad in CUBE_QUADS]
    source = write(folder, "slab.obj", "o slab\n" + "\n".join(lines) + "\n")
    result = import_mesh.import_mesh(source, os.path.join(folder, "out", "slab.model.json"), scale=2, anchored=True)
    assert result["parts"] == 1 and result["triangles"] == 12 and result["bounds"]["size"] == [4, 8, 2]
    assert os.path.isfile(os.path.join(folder, "out", "slab.obj")), "the mesh travels with the model"
    with open(result["out"], encoding="utf-8") as handle:
        child = json.load(handle)["children"][0]
    assert child["properties"]["MeshId"] == "slab.obj" and child["properties"]["Size"] == [4, 8, 2]
    assert child["attributes"]["rbxsim_submesh"] == "slab/"
    result = import_mesh.import_mesh(source, os.path.join(folder, "slab.rbxmx"))
    with open(result["out"], encoding="utf-8") as handle:
        text = handle.read()
    assert result["format"] == "rbxmx" and "<url>slab.obj</url>" in text
    with contextlib.redirect_stdout(io.StringIO()):
        assert import_mesh.main([os.path.join(folder, "none.obj")]) == 1


def test_packed_missing_mesh_fallback_matches_json(folder):
    part = {
        "name": "MissingOffCenter",
        "pos": [5.5, 0.0, 0.0],
        "size": [4.0, 4.0, 4.0],
        "right": [1, 0, 0],
        "up": [0, 1, 0],
        "look": [0, 0, -1],
        "color": [0.8, 0.2, 0.2],
        "transparency": 0.0,
        "shape": "Block",
        "material": "Plastic",
        "visualSize": [0.1, 0.1, 0.1],
        "mesh": {"kind": "FileMesh", "file": os.path.join(folder, "nope.obj")},
    }
    cam = {"pos": [0, 0, 10], "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1], "fov": 30}
    plain_snap = {"camera": cam, "lighting": {"clockTime": 12}, "parts": [part], "gui": [], "lights": []}
    rows = np.array([[
        5.5, 0.0, 0.0, 4.0, 4.0, 4.0,
        1, 0, 0, 0, 1, 0, 0, 0, -1,
        0.8, 0.2, 0.2, 0.0, 0, 0, -1,
    ]], dtype=np.float32)
    packed_snap = {
        "camera": cam,
        "lighting": {"clockTime": 12},
        "parts": {
            "rows": rows,
            "materials": ["Plastic"],
            "details": {"0": {"visualSize": [0.1, 0.1, 0.1], "mesh": part["mesh"]}},
        },
        "gui": [],
        "lights": [],
    }
    with contextlib.redirect_stderr(io.StringIO()):
        r_plain = Renderer(plain_snap, 63, 35)
        img_plain = np.asarray(r_plain.render())
        r_packed = Renderer(packed_snap, 63, 35)
        img_packed = np.asarray(r_packed.render())
    assert int((r_plain.owner > 0).sum()) > 100
    assert np.array_equal(img_plain, img_packed)


def main():
    tests = [(name, fn) for name, fn in sorted(globals().items()) if name.startswith("test_") and callable(fn)]
    failed = 0
    for name, fn in tests:
        with tempfile.TemporaryDirectory() as folder:
            try:
                fn(folder)
                print("ok  ", name)
            except Exception as error:
                failed += 1
                print("FAIL", name, repr(error))
    print(f"{len(tests) - failed}/{len(tests)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
