import json
import math
import os
import sys

import bmesh
import bpy
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import blender_export  # noqa: E402

PALETTE = {
    "DarkStone": (78, 80, 92),
    "PaleStone": (128, 126, 134),
    "Bronze": (176, 118, 58),
    "RuneGlow": (80, 220, 255),
    "Crystal": (150, 110, 240),
    "Leather": (112, 62, 36),
    "Steel": (182, 190, 204),
}


def material(name):
    existing = bpy.data.materials.get(name)
    if existing:
        return existing
    linear = [((c / 255 + 0.055) / 1.055) ** 2.4 for c in PALETTE[name]]
    mat = bpy.data.materials.new(name)
    mat.use_nodes = True
    shader = mat.node_tree.nodes.get("Principled BSDF")
    shader.inputs["Base Color"].default_value = (*linear, 1)
    mat.diffuse_color = (*linear, 1)
    return mat


def add(name, material_name, pieces, smooth=False):
    bm = bmesh.new()
    for verts, faces in pieces:
        made = [bm.verts.new(v) for v in verts]
        created = [bm.faces.new([made[i] for i in face]) for face in faces]
        bmesh.ops.recalc_face_normals(bm, faces=created)
        for face in created:
            face.smooth = smooth
    mesh = bpy.data.meshes.new(name)
    bm.to_mesh(mesh)
    bm.free()
    mesh.materials.append(material(material_name))
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.collection.objects.link(obj)
    return obj


def lathe(profile, sides, flute=0.0, phase=0.0):
    verts, faces = [], []
    for radius, height in profile:
        for i in range(sides):
            r = radius * (1 - flute if i % 2 else 1)
            a = math.tau * i / sides + phase
            verts.append((r * math.cos(a), r * math.sin(a), height))
    for ring in range(len(profile) - 1):
        for i in range(sides):
            a, b = ring * sides + i, ring * sides + (i + 1) % sides
            faces.append((a, b, b + sides, a + sides))
    faces.append(tuple(range(sides))[::-1])
    faces.append(tuple(range((len(profile) - 1) * sides, len(profile) * sides)))
    return verts, faces


def torus(radius, tube, height, around=40, across=10):
    verts, faces = [], []
    for i in range(around):
        a = math.tau * i / around
        for j in range(across):
            b = math.tau * j / across
            r = radius + tube * math.cos(b)
            verts.append((r * math.cos(a), r * math.sin(a), height + tube * math.sin(b)))
    for i in range(around):
        for j in range(across):
            p, q = i * across, (i + 1) % around * across
            faces.append((p + j, q + j, q + (j + 1) % across, p + (j + 1) % across))
    return verts, faces


def sweep(sections):
    verts, faces, starts = [], [], []
    for loop in sections:
        starts.append((len(verts), len(loop)))
        verts.extend(loop)
    for (a, n), (b, m) in zip(starts, starts[1:]):
        count = max(n, m)
        for i in range(count):
            j = (i + 1) % count
            if m == 1:
                faces.append((a + i, a + j, b))
            elif n == 1:
                faces.append((a, b + j, b + i))
            else:
                faces.append((a + i, a + j, b + j, b + i))
    if starts[0][1] > 1:
        faces.append(tuple(range(starts[0][1]))[::-1])
    if starts[-1][1] > 1:
        faces.append(tuple(range(starts[-1][0], starts[-1][0] + starts[-1][1])))
    return verts, faces


def box(center, size):
    x, y, z = (s / 2 for s in size)
    corners = [Vector((sx * x, sy * y, sz * z)) + Vector(center)
               for sx in (-1, 1) for sy in (-1, 1) for sz in (-1, 1)]
    faces = [(0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)]
    return corners, faces


def obelisk():
    square = math.pi / 4
    add("Plinth", "DarkStone", [
        lathe([(2.55, 0.0), (2.55, 0.45), (2.35, 0.6)], 4, phase=square),
        lathe([(1.9, 0.6), (1.9, 1.2), (1.65, 1.4)], 4, phase=square),
    ])
    add("Pillar", "PaleStone", [lathe([(1.05, 1.4), (0.95, 2.0), (0.62, 6.4), (0.7, 6.7)], 24, flute=0.14)])
    runes = []
    for turn in range(4):
        rotation = Matrix.Rotation(math.tau * turn / 4, 4, "Z")
        for height, width, tall in ((0.92, 0.18, 0.4), (1.08, 0.55, 0.09), (0.74, 0.4, 0.08)):
            verts, faces = box((0, -1.36, height), (width, 0.06, tall))
            runes.append(([rotation @ v for v in verts], faces))
    add("Runes", "RuneGlow", runes)
    add("Collar", "Bronze", [torus(0.82, 0.16, 6.75), lathe([(0.75, 6.75), (0.55, 7.15)], 16)])
    add("Core", "Crystal", [sweep([
        [(0.0, 0.0, 7.1)],
        [(0.5 * math.cos(math.tau * i / 6), 0.5 * math.sin(math.tau * i / 6), 7.75) for i in range(6)],
        [(0.56 * math.cos(math.tau * i / 6), 0.56 * math.sin(math.tau * i / 6), 8.45) for i in range(6)],
        [(0.0, 0.0, 9.55)],
    ])])
    prongs = []
    for turn in range(4):
        rotation = Matrix.Rotation(math.tau * turn / 4 + square, 4, "Z")
        loops = []
        for out, height, thick in ((0.6, 6.9, 0.16), (1.15, 7.5, 0.14), (1.3, 8.4, 0.11), (1.1, 9.3, 0.08)):
            loop = [(out - thick, -thick, height), (out + thick, -thick, height),
                    (out + thick, thick, height), (out - thick, thick, height)]
            loops.append([tuple(rotation @ Vector(p)) for p in loop])
        loops.append([tuple(rotation @ Vector((0.75, 0, 10.0)))])
        prongs.append(sweep(loops))
    add("Crown", "Bronze", prongs + [torus(1.3, 0.09, 8.4)])


def greatsword():
    grip = [(0.17 if i % 2 else 0.145, -0.7 + 1.4 * i / 14) for i in range(15)]
    add("Grip", "Leather", [lathe(grip, 12)], smooth=True)
    add("Pommel", "Bronze", [lathe([(0.1, -1.18), (0.27, -1.05), (0.31, -0.9), (0.24, -0.76), (0.18, -0.7)], 16)],
        smooth=True)
    guard = []
    for i in range(-8, 9):
        t = i / 8
        x, z = 1.25 * t, 0.84 + 0.42 * t * t
        half, depth = 0.15 - 0.07 * abs(t), 0.2 - 0.11 * abs(t)
        guard.append([(x, -depth, z - half), (x, depth, z - half), (x, depth, z + half), (x, -depth, z + half)])
    add("Guard", "Bronze", [sweep(guard)])
    add("Gem", "RuneGlow", [sweep([
        [(0.0, -0.3, 0.84)],
        [(0.13 * math.cos(math.tau * i / 8), -0.2, 0.84 + 0.13 * math.sin(math.tau * i / 8)) for i in range(8)],
        [(0.13 * math.cos(math.tau * i / 8), 0.2, 0.84 + 0.13 * math.sin(math.tau * i / 8)) for i in range(8)],
        [(0.0, 0.3, 0.84)],
    ])])

    def section(z, width, thick):
        return [(width, 0, z), (width * 0.45, thick, z), (width * 0.18, thick * 0.35, z),
                (-width * 0.18, thick * 0.35, z), (-width * 0.45, thick, z), (-width, 0, z),
                (-width * 0.45, -thick, z), (-width * 0.18, -thick * 0.35, z),
                (width * 0.18, -thick * 0.35, z), (width * 0.45, -thick, z)]

    add("Blade", "Steel", [sweep([section(0.98, 0.36, 0.09), section(1.5, 0.3, 0.085), section(4.1, 0.27, 0.075),
                                  section(4.8, 0.2, 0.055), [(0.0, 0.0, 5.6)]])])


def main():
    arguments = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    if len(arguments) != 1:
        raise SystemExit("usage: blender --background --factory-startup --python make_demo_blender_model.py -- OUT_DIR")
    folder = os.path.abspath(arguments[0])
    os.makedirs(folder, exist_ok=True)
    written = {}
    for name, build, formats in (("obelisk", obelisk, ("blend", "glb", "obj")),
                                 ("greatsword", greatsword, ("glb", "obj"))):
        bpy.ops.wm.read_factory_settings(use_empty=True)
        build()
        written[name] = []
        for extension in formats:
            path = os.path.join(folder, f"{name}.{extension}")
            if extension == "blend":
                bpy.ops.wm.save_as_mainfile(filepath=path, check_existing=False)
            else:
                blender_export.export(path)
            written[name].append(path.replace("\\", "/"))
    print("DEMO_MODELS " + json.dumps(written))


if __name__ == "__main__":
    main()
