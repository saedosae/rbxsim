import json
import math
import os
import sys
from math import cos, pi, sin, tau
from pathlib import Path

import bmesh
import bpy
import numpy as np
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import blender_export
from make_demo_blender_model import box, lathe, sweep, torus


def linear(rgb):
    values = np.clip(np.asarray(rgb, dtype=np.float32) / 255, 0, 1)
    return np.where(values < 0.04045, values / 12.92, ((values + 0.055) / 1.055) ** 2.4)


def paint(kind, size=512):
    rng = np.random.default_rng(358)
    v, u = (np.indices((size, size), dtype=np.float32) + 0.5) / size
    grain = rng.normal(size=u.shape)

    def noise(scale):
        grid = rng.normal(size=(scale, scale))
        x, y = u * scale, v * scale
        i, j = x.astype(int), y.astype(int)
        a, b = x - i, y - j
        a, b = a * a * (3 - 2 * a), b * b * (3 - 2 * b)
        ii, jj = (i + 1) % scale, (j + 1) % scale
        return (1 - b) * ((1 - a) * grid[j, i] + a * grid[j, ii]) + b * ((1 - a) * grid[jj, i] + a * grid[jj, ii])

    def blend(rgb, target, amount):
        mask = np.clip(amount, 0, 1)[..., None]
        return rgb * (1 - mask) + np.asarray(target) * mask

    pits = noise(112)
    clouds = noise(6) * 0.48 + noise(14) * 0.28 + noise(33) * 0.2 + pits * 0.16
    if kind == "saddle_stitch":
        x, y = 5 * u, 8 * v
        warp = pits * 0.006
        a, b = (x + y + warp) % 1, (x - y - warp) % 1
        distance = np.minimum.reduce((a, 1 - a, b, 1 - b))
        quilt = 1 - np.exp(-13 * distance)
        light = 39 * quilt - 26 * np.exp(-75 * distance) + 12 * clouds + 7 * grain + 5 * pits
        rgb = (52, 18, 12) + light[..., None] * (1, 0.61, 0.42)
        seam = np.where(np.abs(a - 0.5) > np.abs(b - 0.5), 4 * (x - y), 4 * (x + y)) % 1
        thread = (distance < 0.019) & (seam > 0.2)
        return blend(rgb, (200, 136, 73), thread * (0.95 - distance * 10))
    if kind == "weathered_basalt":
        y = 4 * v + 0.037 * clouds + 0.012 * pits
        x = 9 * u + 0.5 * (np.floor(y) % 2) + 0.055 * clouds + 0.012 * pits
        dx, dy = x % 1, y % 1
        edge = np.minimum.reduce((dx, 1 - dx, dy, 1 - dy))
        block = np.sin(np.floor(x) * 37 + np.floor(y) * 14)
        pitted = 17 * clouds + 9 * grain + 10 * pits + 8 * block
        pitted += 20 * (np.exp(-22 * (1 - dy)) - np.exp(-15 * dy)) - 39 * np.exp(-43 * edge)
        rgb = (138, 139, 128) + pitted[..., None]
        moss = 0.85 * noise(10) + 0.36 * pits + 0.2 * grain + 1.1 * np.exp(-15 * edge)
        return blend(rgb, (66, 83, 49), (moss - 0.86) * 0.76)
    if kind == "warning_enamel":
        stripe = (18 * u + v * 0.61 + 0.012 * pits) % 1
        rgb = blend(np.array((27, 35, 40)), (247, 158, 30), (stripe < 0.5) * 1.0)
        edge = np.minimum(v, 1 - v)
        rgb = blend(rgb, (37, 45, 50), edge < 0.105)
        rgb = blend(rgb, (229, 210, 156), (edge > 0.046) & (edge < 0.063))
        wear = 0.16 * grain + 0.38 * pits + clouds * 0.42 + 0.7 * np.exp(-edge * 16)
        return blend(rgb, (121, 127, 123), (wear - 0.56) * 2.6) + (5 * grain + 12 * clouds)[..., None]
    if kind == "brushed_steel":
        edge = np.minimum(u, 1 - u)
        glint = 19 * np.cos(tau * (u * 2 - 0.23 * v)) + 35 * np.exp(-36 * edge)
        brush = 5 * rng.normal(size=(1, size)) + 3 * grain + 6 * clouds
        return (177, 193, 205) + (glint + brush)[..., None]
    if kind == "ceramic_armor":
        rgb = (194, 206, 206) + (clouds * 6 + grain * 2)[..., None]
        rim = np.minimum.reduce((u, v, 1 - u, 1 - v))
        wear = 0.26 * grain + 0.38 * pits + 0.2 * clouds + np.exp(-rim * 50)
        return blend(rgb, (67, 82, 91), (wear - 0.97) * 1.8)
    raise ValueError(kind)


def material(name, rgb, metallic, roughness, texture=None, glow=0, glass=0):
    mat = bpy.data.materials.new(name)
    nodes = mat.node_tree.nodes
    bsdf = nodes.get("Principled BSDF")
    mat.diffuse_color = (*linear(rgb), 1)
    bsdf.inputs["Base Color"].default_value = mat.diffuse_color
    bsdf.inputs["Metallic"].default_value = metallic
    bsdf.inputs["Roughness"].default_value = roughness
    if texture:
        pixels = paint(texture)
        height, width = pixels.shape[:2]
        image = bpy.data.images.new(texture, width, height, alpha=False)
        rgba = np.ones((height, width, 4), dtype=np.float32)
        rgba[:, :, :3] = np.clip(pixels / 255, 0, 1)
        image.pixels.foreach_set(rgba.ravel())
        image.filepath_raw = str(OUT / (texture + ".png"))
        image.file_format = "PNG"
        image.save()
        image.pack()
        node = nodes.new("ShaderNodeTexImage")
        node.image = image
        node.location = (-400, 270)
        mat.node_tree.links.new(node.outputs["Color"], bsdf.inputs["Base Color"])
        if texture in ("weathered_basalt", "saddle_stitch"):
            bump = nodes.new("ShaderNodeBump")
            bump.location = (-175, -100)
            bump.inputs["Strength"].default_value = 0.36
            bump.inputs["Distance"].default_value = 0.028 if texture == "weathered_basalt" else 0.007
            mat.node_tree.links.new(node.outputs["Color"], bump.inputs["Height"])
            mat.node_tree.links.new(bump.outputs["Normal"], bsdf.inputs["Normal"])
    if glow:
        bsdf.inputs["Emission Color"].default_value = mat.diffuse_color
        bsdf.inputs["Emission Strength"].default_value = glow
    if glass:
        bsdf.inputs["Transmission Weight"].default_value = glass
        bsdf.inputs["IOR"].default_value = 1.49
    return mat


def transform(piece, xyz=(0, 0, 0), angle=0, axis="Z"):
    matrix = Matrix.Translation(Vector(xyz)) @ Matrix.Rotation(angle, 4, axis)
    return [matrix @ Vector(p) for p in piece[0]], piece[1]


def radial(pieces, count, phase=0):
    return [transform(piece, angle=phase + tau * i / count) for i in range(count) for piece in pieces]


def disk(r, bottom, top, sides=32, phase=0):
    return lathe([(r, bottom), (r, top)], sides, phase=phase)


def wire(points, radius, sides=8):
    path = [Vector(p) for p in points]
    loops = []
    normal = Vector((0, 1, 0))
    for i, p in enumerate(path):
        tangent = (path[min(i + 1, len(path) - 1)] - path[max(i - 1, 0)]).normalized()
        across = tangent.cross(normal).normalized()
        normal = across.cross(tangent).normalized()
        loops.append([p + radius * (normal * cos(j * tau / sides) + across * sin(j * tau / sides))
                      for j in range(sides)])
    return sweep(loops)


def part(name, mat, pieces, bevel=0, wrap=False, smooth=True):
    mesh = bpy.data.meshes.new(name)
    bm = bmesh.new()
    uv = bm.loops.layers.uv.new("UVMap")
    for coords, polygons in pieces:
        vertices = [bm.verts.new(p) for p in coords]
        faces = [bm.faces.new([vertices[i] for i in indices]) for indices in polygons]
        bmesh.ops.recalc_face_normals(bm, faces=faces)
        bounds = np.asarray(coords, dtype=float)
        low = bounds.min(axis=0)
        span = np.maximum(bounds.max(axis=0) - low, 1e-8)
        for face in faces:
            face.normal_update()
            face.smooth = smooth
            axis = max(range(3), key=lambda k: abs(face.normal[k]))
            a, b = ((1, 2), (0, 2), (0, 1))[axis]
            rings = wrap and abs(face.normal.z) < 0.985
            if rings:
                angles = [(math.atan2(loop.vert.co.y, loop.vert.co.x) / tau + 1) % 1 for loop in face.loops]
                seam = max(angles) - min(angles) > 0.5
            for i, loop in enumerate(face.loops):
                p = loop.vert.co
                if rings:
                    u = angles[i] + int(seam and angles[i] < 0.5)
                    v = (p.z - low[2]) / span[2]
                else:
                    u, v = (p[a] - low[a]) / span[a], (p[b] - low[b]) / span[b]
                loop[uv].uv = (max(0, min(1, u)), max(0, min(1, v)))
    bm.normal_update()
    for edge in bm.edges:
        edge.smooth = smooth and edge.calc_face_angle(0) < math.radians(42)
    bm.to_mesh(mesh)
    bm.free()
    mesh.materials.append(mat)
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.collection.objects.link(obj)
    if bevel:
        fillet = obj.modifiers.new("Edge radii", "BEVEL")
        fillet.width = bevel
        fillet.segments = 2
        fillet.limit_method = "ANGLE"
        fillet.angle_limit = math.radians(28)
        fillet.harden_normals = True
        normals = obj.modifiers.new("Face weighted normals", "WEIGHTED_NORMAL")
        normals.keep_sharp = True
    return obj


def medieval_longsword():
    steel = material("Tempered steel", (186, 206, 217), 0.92, 0.22, "brushed_steel")
    brass = material("Engraved brass", (210, 151, 65), 0.88, 0.28)
    gilt = material("Gold filigree", (253, 204, 110), 0.94, 0.19)
    bronze = material("Aged bronze", (86, 47, 27), 0.78, 0.38)
    leather = material("Oxblood leather", (111, 58, 31), 0.02, 0.65, "saddle_stitch")
    ruby = material("Ruby glow", (239, 15, 47), 0.12, 0.14, glow=1.35, glass=0.25)

    def blade(z, width, depth, channel):
        top = [(1, 0), (0.76, 0.47), (0.37, 1), (0.25, 1), (0.16, channel),
               (-0.16, channel), (-0.25, 1), (-0.37, 1), (-0.76, 0.47), (-1, 0)]
        return [(x * width, y * depth, z) for x, y in top + [(x, -y) for x, y in top[-2:0:-1]]]

    part("Fullered blade", steel, [sweep([blade(0.01, 0.325, 0.1, 0.98), blade(0.51, 0.31, 0.1, 0.98),
         blade(0.73, 0.279, 0.088, 0.47), blade(3.88, 0.207, 0.07, 0.48),
         blade(4.79, 0.168, 0.056, 1.04), blade(5.15, 0.122, 0.044, 1.12), [(0, 0, 5.76)]])],
         bevel=0.008, smooth=False)
    sigil = [wire([(0, -0.104, 0.22), (-0.08, -0.104, 0.39), (0, -0.104, 0.5),
                   (0.08, -0.104, 0.39), (0, -0.104, 0.22)], 0.009)]
    part("Ricasso maker mark", gilt, radial(sigil, 2))
    profile, vine = [], []
    for t in np.linspace(-1, 1, 31):
        x = 1.33 * t
        z = 0.035 + 0.34 * t ** 2 - 0.13 * t ** 8
        h = 0.15 - 0.092 * abs(t) + 0.071 * t ** 8
        d = 0.18 - 0.094 * abs(t) + 0.039 * t ** 8
        profile.append([(x, d * cos(a * tau / 8 + pi / 8), z + h * sin(a * tau / 8 + pi / 8)) for a in range(8)])
        vine.append((x, -0.925 * d, z))
    part("Swept quillons", brass, [sweep(profile)], bevel=0.016)
    part("Quillon inlay", bronze, radial([wire(vine, 0.029)], 2))
    part("Quillon gold wire", gilt, radial([wire([(x, y - 0.027, z) for x, y, z in vine], 0.012)], 2))
    terminals = [transform(lathe([(0.063, -0.12), (0.144, -0.06), (0.162, 0.032), (0.094, 0.108),
                                  (0.023, 0.18)], 12, flute=0.18), (1.33, 0, 0.255), pi / 2, "Y")]
    part("Fluted guard tips", brass, radial(terminals, 2), 0.009)
    part("Grip", leather, [lathe([(0.166, -1.78), (0.151, -1.63), (0.132, -1.31), (0.139, -0.86),
                                   (0.169, -0.34), (0.172, -0.15)], 36)], wrap=True)
    part("Ferrules", brass, [lathe([(0.179, -1.86), (0.19, -1.8), (0.176, -1.68)], 32),
                              lathe([(0.179, -0.29), (0.182, -0.19), (0.245, -0.071)], 32)], bevel=0.012)
    part("Grip beading", gilt, [torus(r, 0.016, z, 32, 6) for r, z in
                                ((0.18, -1.8), (0.176, -1.7), (0.181, -0.27), (0.181, -0.2), (0.145, -0.98))])
    part("Pommel", brass, [lathe([(0.062, -2.42), (0.233, -2.32), (0.316, -2.15), (0.321, -2.04),
                                   (0.237, -1.89), (0.16, -1.81)], 24, flute=0.085)], bevel=0.013)
    for label, z, r, depth in (("Guard", 0.02, 0.26, 0.17), ("Pommel", -2.1, 0.21, 0.264)):
        def mount(piece):
            return transform(piece, (0, -depth, z), pi / 2, "X")

        rim = mount(lathe([(r, -0.07), (r, 0.025), (r * 0.8, 0.07)], 12, flute=0.19))
        part(label + " rosette", brass, radial([rim], 2), bevel=0.008)
        lip = mount(torus(r * 0.6, 0.02, 0.075, 24, 6))
        part(label + " bezel", gilt, radial([lip], 2))
        gem = mount(lathe([(r * 0.55, 0.065), (r * 0.55, 0.095), (r * 0.32, 0.152)], 8))
        part(label + " cabochon", ruby, radial([gem], 2), smooth=False)


def stone_lantern_shrine():
    stone = material("Weathered stone", (145, 147, 133), 0.02, 0.86, "weathered_basalt")
    slate = material("Carved slate", (65, 81, 80), 0.06, 0.65)
    iron = material("Wrought iron", (47, 53, 56), 0.85, 0.39)
    bronze = material("Patinated bronze", (154, 104, 49), 0.77, 0.38)
    amber = material("Amber crystal glow", (255, 133, 34), 0.02, 0.23, glow=3.1)
    flame = material("Lantern glow", (255, 217, 115), 0.03, 0.17, glow=5.0)
    phase = pi / 8
    part("Foundation", stone, [lathe([(1.31, 0), (1.34, 0.09), (1.34, 0.33), (1.18, 0.47),
                                     (1.1, 0.49), (1.1, 0.61), (0.82, 0.75)], 8, phase=phase)],
         bevel=0.034, wrap=True)
    part("Foot moulding", slate, [disk(1.2, 0.449, 0.51, 8, phase), disk(0.81, 0.74, 0.86, 16)], 0.022)
    part("Fluted column", stone, [lathe([(0.7, 0.82), (0.73, 0.94), (0.57, 1.16), (0.516, 1.62),
                                         (0.58, 1.99), (0.74, 2.14), (0.758, 2.24)], 40, flute=0.13)],
         bevel=0.015, wrap=True)
    part("Lotus pedestal", slate, [lathe([(0.64, 2.2), (0.82, 2.31), (1.04, 2.45), (1.06, 2.51)],
                                         32, flute=0.12), torus(0.659, 0.06, 1.042, 32, 8)], 0.014)
    part("Stone sill", stone, [lathe([(1.1, 2.48), (1.2, 2.56), (1.2, 2.77), (1.12, 2.84)], 8, phase=phase)],
         0.022, wrap=True)
    part("Octagonal lantern rims", iron, [disk(0.957, 2.84, 2.963, 8, phase), disk(0.957, 4.35, 4.46, 8, phase)],
         0.018)
    part("Moulded friezes", bronze, [disk(0.974, z, z + 0.026, 8, phase) for z in (2.895, 4.39)]
         + [torus(0.705, 0.028, 2.186, 36, 6)], 0.006)
    column = transform(lathe([(0.089, 2.96), (0.089, 3.08), (0.051, 3.18), (0.051, 4.13), (0.089, 4.24),
                              (0.089, 4.36)], 8), (0.834, 0, 0))
    part("Cage stanchions", iron, radial([column], 8, phase), 0.009)
    bars = []
    for sign in (-1, 1):
        x = sign * 0.292
        bars += [wire([(x, -0.767, 3.79), (x, -0.767, 4.06), (sign * 0.22, -0.767, 4.17),
                       (0, -0.767, 4.29)], 0.025, 6),
                 wire([(x, -0.767, 3.393), (x, -0.767, 3.23), (sign * 0.18, -0.767, 3.094),
                       (0, -0.767, 3.02)], 0.026, 6)]
    part("Gothic tracery", iron, radial(bars, 8))
    part("Brass lattice diamonds", bronze, radial([wire([(0, -0.772, 3.22), (0.302, -0.772, 3.655),
         (0, -0.772, 4.09), (-0.302, -0.772, 3.655), (0, -0.772, 3.22)], 0.017, 6)], 8))
    part("Lamp cups", bronze, [lathe([(0.39, 2.96), (0.29, 3.021), (0.19, 3.14), (0.29, 3.22)], 16, 0.12),
                                 lathe([(0.229, 4.035), (0.189, 4.22), (0.36, 4.35)], 16, 0.12)], 0.012)
    part("Sunstone", amber, [lathe([(0.126, 3.139), (0.4, 3.416), (0.43, 3.69), (0.361, 3.95),
                                     (0.12, 4.15)], 12, flute=0.1)], smooth=False)
    part("Incandescent facets", flame, [lathe([(0.375, 3.343), (0.45, 3.58), (0.396, 3.861)], 6)])

    def roof(r, z, lift):
        loop = []
        for side in range(8):
            rotation = Matrix.Rotation(side * pi / 4, 4, "Z")
            for step in range(6):
                t = step / 3 - 1
                loop.append(rotation @ Vector((r * cos(phase), r * t * sin(phase), z + lift * t * t)))
        return loop

    tile = [roof(1.063, 4.417, 0), roof(1.573, 4.5, 0.149), roof(1.619, 4.595, 0.148),
            roof(1.19, 4.71, 0.106), roof(0.845, 4.884, 0.075), roof(0.52, 5.131, 0.029), roof(0.36, 5.31, 0)]
    part("Curved pagoda roof", stone, [sweep(tile)], 0.016, wrap=True)
    part("Ridge tiles", slate, radial([wire([(r, 0, z) for r, z in
         ((0.365, 5.316), (0.523, 5.184), (0.851, 4.985), (1.198, 4.846), (1.59, 4.775), (1.672, 4.838))], 0.052)],
         8, phase))
    part("Roof finial", bronze, [lathe([(0.374, 5.293), (0.39, 5.368), (0.22, 5.469), (0.25, 5.587),
                                         (0.185, 5.759), (0.036, 5.989)], 20, flute=0.134),
                                  torus(0.249, 0.042, 5.473, 24, 8)], 0.012)
    bells = [transform(lathe([(0.096, 4.135), (0.069, 4.27), (0.043, 4.301), (0.016, 4.327),
                              (0.016, 4.657)], 12), (1.48, 0, 0))]
    part("Eave bells", bronze, radial(bells, 8, phase))


def mech_turret_drone():
    armor = material("Ceramic armor", (204, 211, 210), 0.46, 0.32, "ceramic_armor")
    dark = material("Blued steel", (47, 65, 78), 0.81, 0.34)
    steel = material("Honed steel", (114, 139, 151), 0.92, 0.23)
    black = material("Graphite", (16, 25, 35), 0.25, 0.58)
    orange = material("Rescue orange", (238, 83, 25), 0.37, 0.34)
    safety = material("Hazard enamel", (247, 158, 30), 0.37, 0.46, "warning_enamel")
    light = material("Reactor glow", (27, 216, 255), 0.16, 0.22, glow=2.8)
    lens = material("Sensor glass", (25, 133, 176), 0.28, 0.075, glow=0.35, glass=0.5)

    part("Base chassis", dark, [lathe([(1.48, 0.08), (1.61, 0.16), (1.61, 0.452), (1.398, 0.633),
                                        (1.255, 0.69)], 16, phase=pi / 16)], 0.026)
    part("Warning band", safety, [disk(1.621, 0.183, 0.439, 48)], 0.008, wrap=True)
    foot = [box((1.589, 0, 0.153), (0.759, 0.628, 0.306)), box((1.349, 0, 0.501), (0.741, 0.546, 0.509))]
    part("Landing armor", armor, radial(foot, 4, pi / 4), 0.081)
    part("Isolation pads", black, radial([box((1.716, 0, 0.058), (0.6, 0.665, 0.116)),
                                          box((1.724, 0, 0.49), (0.025, 0.357, 0.117))], 4, pi / 4), 0.024)
    part("Anchor bolts", steel, radial([transform(disk(0.07, 0.295, 0.35, 6), (1.826, y, 0))
                                       for y in (-0.144, 0.144)], 4, pi / 4), 0.006)
    part("Rivet circle", steel, radial([transform(disk(0.048, 0.611, 0.659, 8), (1.328, 0, 0))], 32), 0.009)
    part("Reactor cradle", black, [disk(1.074, 0.69, 1.119, 40)], 0.039)
    part("Reactor core", light, [disk(1.097, 0.82, 0.966, 40)], 0.018)
    part("Cooling vanes", dark, radial([box((1.124, 0, 0.907), (0.147, 0.14, 0.452))], 24), 0.018)
    base = set(bpy.context.scene.objects)
    part("Yaw ring", steel, [lathe([(1.084, 1.04), (1.286, 1.13), (1.286, 1.24), (1.125, 1.343)], 40)], 0.015)
    part("Yaw indexing teeth", dark, radial([box((1.277, 0, 1.196), (0.063, 0.075, 0.091))], 36), 0.009)
    part("Turret yoke", dark, [box((0, 0.14, 1.512), (2.16, 1.893, 0.432))], 0.124)
    part("Dorsal cowl", armor, [box((0, 0.375, 2.12), (1.504, 1.731, 1.417))], 0.212)
    part("Power pack", black, [box((0, 1.241, 2.118), (1.036, 0.247, 0.82))], 0.087)
    part("Radiator louvers", steel, [box((0, 1.365, 1.874 + i * 0.131), (0.864, 0.077, 0.048)) for i in range(5)],
         0.01)
    part("Sight stripe", orange, [box((0, 0.276, 2.822), (0.231, 1.241, 0.023))], 0.008)
    part("Side pods", armor, [box((x, 0.015, 1.984), (0.513, 1.525, 1.219)) for x in (-1.246, 1.246)], 0.125)
    part("Pod vents", dark, [box((x, 0.069 + i * 0.13, 2.593), (0.282, 0.063, 0.021))
                             for x in (-1.246, 1.246) for i in range(4)], 0.007)
    part("Trunnion mount", dark, radial([transform(disk(0.39, 1.476, 1.609, 16), (0, 0, 2.024), pi / 2, "Y")], 2),
         0.02)
    part("Trunnion caps", orange, radial([transform(disk(0.303, 1.607, 1.633, 12), (0, 0, 2.024), pi / 2, "Y")], 2),
         0.012)
    part("Hex locks", black, radial([transform(disk(0.173, 1.632, 1.694, 6), (0, 0, 2.024), pi / 2, "Y")], 2),
         0.015)

    def front(piece, x=0, z=2.024):
        return transform(piece, (x, 0, z), pi / 2, "X")

    part("Optic housing", black, [front(disk(0.393, 0.468, 0.748, 12), z=2.249)], 0.034)
    part("Optic ring", steel, [front(torus(0.289, 0.038, 0.772, 32, 8), z=2.249)])
    part("Sensor lens", lens, [front(lathe([(0.266, 0.747), (0.242, 0.804), (0.15, 0.852), (0.045, 0.869)], 32),
                                      z=2.249)])
    part("Sensor iris", light, [front(torus(0.163, 0.017, 0.85, 24, 6), z=2.249),
                                front(disk(0.053, 0.863, 0.879, 16), z=2.249)])
    part("Telemetry", light, [box((i * 0.142, -0.816, 1.527), (0.074, 0.028, 0.133)) for i in range(-2, 3)], 0.01)
    stationary = set(bpy.context.scene.objects)

    def twin(name, mat, pieces, bevel):
        return part(name, mat, [front(piece, x) for x in (-1.246, 1.246) for piece in pieces], bevel)

    twin("Barrel cradles", dark, [disk(0.33, 0.584, 1.343, 12)], 0.03)
    twin("Barrel shrouds", armor, [lathe([(0.359, 0.798), (0.368, 0.883), (0.344, 1.434),
                                          (0.295, 1.572)], 8, phase=pi / 8)], 0.024)
    twin("Elevation barrels", steel, [lathe([(0.24, 1.551), (0.209, 1.736), (0.195, 2.887)], 24)], 0.017)
    twin("Heat sinks", dark, [disk(0.243, z, z + 0.071, 16) for z in (1.771, 1.93, 2.089, 2.248)], 0.012)
    twin("Muzzle brakes", dark, [lathe([(0.19, 2.655), (0.283, 2.746), (0.283, 3.158),
                                         (0.242, 3.227)], 12)], 0.016)
    twin("Caution rings", orange, [disk(0.29, 2.811, 2.951, 12), disk(0.341, 1.433, 1.497, 8, pi / 8)], 0.009)
    twin("Muzzle lips", steel, [torus(0.198, 0.042, 3.227, 24, 8)], 0)
    twin("Bore lining", black, [disk(0.16, 3.222, 3.234, 24)], 0)
    twin("Bore coils", light, [torus(0.12, 0.012, 3.236, 24, 6)], 0)
    barrels = set(bpy.context.scene.objects) - stationary
    data = bpy.data.armatures.new("Servo axes")
    rig = bpy.data.objects.new("Gimbal", data)
    bpy.context.collection.objects.link(rig)
    bpy.context.view_layer.objects.active = rig
    bpy.ops.object.mode_set(mode="EDIT")
    parent = None
    for name, head, tail in (("BaseBone", (0, 0, 0), (0, 0, 1.14)), ("YawBone", (0, 0, 1.14), (0, 0, 2.024)),
                             ("PitchBone", (0, 0, 2.024), (1, 0, 2.024))):
        bone = data.edit_bones.new(name)
        bone.head, bone.tail, bone.parent = head, tail, parent
        parent = bone
    bpy.ops.object.mode_set(mode="OBJECT")
    for group, objects in (("BaseBone", base), ("YawBone", stationary - base), ("PitchBone", barrels)):
        for obj in objects:
            obj.parent = rig
            weights = obj.vertex_groups.new(name=group)
            weights.add(range(len(obj.data.vertices)), 1.0, "REPLACE")
            obj.modifiers.new("Gimbal rig", "ARMATURE").object = rig


def main(folder):
    global OUT
    OUT = Path(folder).resolve()
    OUT.mkdir(parents=True, exist_ok=True)
    written = {}
    for build in (medieval_longsword, stone_lantern_shrine, mech_turret_drone):
        bpy.ops.wm.read_factory_settings(use_empty=True)
        bpy.context.preferences.filepaths.save_version = 0
        build()
        bpy.context.view_layer.update()
        name = build.__name__
        paths = {ext: str(OUT / f"{name}.{ext}") for ext in ("blend", "glb", "obj", "mtl")}
        bpy.ops.wm.save_as_mainfile(filepath=paths["blend"], check_existing=False)
        blender_export.export(paths["glb"])
        blender_export.export(paths["obj"], obj_paths="STRIP")
        written[name] = paths
    print("DEMO_MODELS " + json.dumps(written))


if __name__ == "__main__":
    args = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    if len(args) != 1:
        raise SystemExit("usage: blender --background --factory-startup --python make_realistic_demo_models.py -- OUT_DIR")
    main(args[0])
