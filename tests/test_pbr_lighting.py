import io
import json
import math
import os
import sys
import tempfile
import time
import traceback
from unittest.mock import patch

import numpy as np
from PIL import Image

from test_lighting_fx import at, draw, lighting, packed, part
import mesh_loader
from render import Renderer, load_packed

TOP = dict(pos=(0, 22, 0), pitch=-math.pi / 2, size=(480, 320))
OBLIQUE = dict(pos=(0, 18, 18 / math.sqrt(3)), pitch=-math.pi / 3, size=(480, 320))
NIGHT = lighting(0, brightness=0.15, ambient=[0.1] * 3, outdoorAmbient=[0.1] * 3)
DAY = lighting(12, geographicLatitude=-6.5)
FLOOR = part((0, -0.5, 0), (60, 1, 60))


def lamp(kind, **extra):
    source = dict(kind=kind, pos=[0, 5, 0], brightness=4, range=16)
    if kind != "PointLight":
        source.update(dir=[0, -1, 0], angle=52)
    return {**source, **extra}


def test_point_light_pool_across_one_face():
    source = lamp("PointLight")
    r, image = draw([FLOOR], NIGHT, [source], **TOP)
    _, dark = draw([FLOOR], NIGHT, **TOP)
    assert len(set(r.owner.ravel()) - {0}) == 1
    center, halfway, corner = (at(r, image, p).mean() for p in ((0, 0, 0), (8, 0, 0), (19, 0, 10)))
    assert center > halfway + 50 and halfway > corner + 35
    assert np.array_equal(at(r, image, (19, 0, 10)), at(r, dark, (19, 0, 10)))
    _, below = draw([FLOOR], NIGHT, [dict(source, pos=[0, -5, 0])], **TOP)
    assert np.array_equal(below, dark)


def test_spot_cone_is_circular_and_stays_on_its_side():
    source = lamp("SpotLight")
    r, image = draw([FLOOR], NIGHT, [source], **TOP)
    _, dark = draw([FLOOR], NIGHT, **TOP)
    for dx, dz in ((1, 0), (0, -1), (-0.6, 0.8)):
        inside, outside = (1.5 * dx, 0, 1.5 * dz), (3 * dx, 0, 3 * dz)
        assert at(r, image, inside).mean() > at(r, dark, inside).mean() + 100
        assert np.array_equal(at(r, image, outside), at(r, dark, outside))
    assert np.array_equal(draw([FLOOR], NIGHT, [dict(source, dir=[0, 1, 0])], **TOP)[1], dark)


def test_surface_pool_is_wider_than_spot():
    r, area = draw([FLOOR], NIGHT, [lamp("SurfaceLight")], **TOP)
    _, cone = draw([FLOOR], NIGHT, [lamp("SpotLight")], **TOP)
    assert at(r, area, (4, 0, 0)).mean() > at(r, cone, (4, 0, 0)).mean() + 50
    assert np.array_equal(at(r, area, (19, 0, 0)), at(r, cone, (19, 0, 0)))


def test_legacy_face_light_is_preserved():
    r, image = draw([FLOOR], {"clockTime": 0}, [lamp("PointLight")], **TOP)
    assert np.array_equal(at(r, image, (0, 0, 0)), at(r, image, (19, 0, 0)))
    assert np.array_equal(at(r, image, (0, 0, 0)), r.face_colors[r.owner[160, 240]])


def caster(x, z):
    return part((x, 5, z - 5 / math.sqrt(3)), (3, 2, 2))


def test_sun_highlight_sky_reflection_and_shadow():
    metal = dict(FLOOR, material="Metal")
    parts = [metal, caster(0, 0)]
    r, lit = draw(parts, DAY, **OBLIQUE)
    _, shadow = draw(parts, dict(DAY, globalShadows=True), **OBLIQUE)
    _, stone = draw([dict(metal, material="Slate")], DAY, **OBLIQUE)
    _, rough = draw([dict(metal, pbr={"roughness": 0.95})], DAY, **OBLIQUE)
    peak = at(r, lit, (0, 0, 0))
    reflected = at(r, lit, (8, 0, 0))
    assert peak.mean() > reflected.mean() + 55
    assert reflected[2] > reflected[0] + 15
    assert np.ptp(at(r, stone, (8, 0, 0))) < 2
    assert peak.mean() > at(r, rough, (0, 0, 0)).mean() + 50
    assert peak.mean() > at(r, shadow, (0, 0, 0)).mean() + 80
    assert np.array_equal(reflected, at(r, shadow, (8, 0, 0)))


def test_lamp_highlight_responds_to_roughness():
    source = lamp("PointLight", brightness=1)
    metal = dict(FLOOR, pbr={"metallic": 0.95, "roughness": 0.2})
    r, glossy = draw([metal], NIGHT, [source], **TOP)
    _, rough = draw([dict(metal, pbr={"metallic": 0.95, "roughness": 0.95})], NIGHT, [source], **TOP)
    assert at(r, glossy, (0, 0, 0)).mean() > at(r, rough, (0, 0, 0)).mean() + 40


def grid(n):
    u, v = np.meshgrid(np.linspace(0, 1, n + 1), np.linspace(0, 1, n + 1))
    uv = np.stack((u.ravel(), v.ravel()), axis=1)
    verts = np.column_stack((uv[:, 0], np.zeros(len(uv)), uv[:, 1]))
    a = np.arange(len(uv)).reshape(u.shape)[:-1, :-1].ravel()
    b, c, d = a + 1, a + n + 1, a + n + 2
    faces = np.column_stack((a, c, b, b, c, d)).reshape(-1, 3)
    return dict(kind="Inline", verts=verts.tolist(), faces=faces.tolist(), faceUVs=uv[faces].tolist())


def checker():
    y, x = np.indices((4, 4))
    palette = np.array([[238, 195, 50, 255], [32, 110, 220, 255]], np.uint8)
    pixels = palette[(x + y) % 2]
    pixels[0, 0] = [60, 255, 50, 255]
    return pixels


def textured_quad(path, n=1):
    Image.fromarray(checker()).save(path)
    return part((0, 0, 0), (24, 0.1, 24), (1, 1, 1), material="Plastic", mesh=grid(n),
                pbr={"colorMap": path, "roughness": 0.8, "metallic": 0, "color": [1, 0.96, 1]})


def pack_parts(parts):
    data = packed(parts)
    data["details"].update({str(i): {"mesh": p["mesh"], "pbr": p["pbr"]}
                            for i, p in enumerate(parts) if "mesh" in p})
    rows = data.pop("rows")
    stream = (json.dumps({"parts": data}) + "\n").encode() + rows.astype("<f8").tobytes()
    return load_packed(io.BytesIO(stream))[0]["parts"]


def test_checker_uvs_receive_shadows_lamps_and_match_packed():
    with tempfile.TemporaryDirectory() as folder:
        quad = textured_quad(os.path.join(folder, "checker.png"))
        parts = [quad, caster(-3, -3)]
        source = lamp("PointLight", pos=[3, 3, 3], range=7, brightness=5)
        light = dict(DAY, globalShadows=True)
        r, clear = draw([quad], DAY, **OBLIQUE)
        _, shadow = draw(parts, light, **OBLIQUE)
        result, lit = draw(json.loads(json.dumps(parts)), light, [source], **OBLIQUE)
        _, packed_image = draw(pack_parts(parts), light, [source], **OBLIQUE)
        assert np.array_equal(lit, packed_image)
        for i, j in np.ndindex(4, 4):
            point = (-9 + 6 * j, 0, -9 + 6 * i)
            x, y, _ = r.project(point)
            sample = r.texels.view(np.uint8).reshape(r.height, r.width, 4)[int(y), int(x)]
            assert np.array_equal(sample, checker()[i, j]), (i, j, sample)
        yellow, blue = at(r, clear, (-3, 0, -3)), at(r, clear, (3, 0, -3))
        assert yellow[0] > yellow[2] * 4 and blue[2] > blue[0] * 5
        assert yellow.mean() > at(r, shadow, (-3, 0, -3)).mean() + 40
        assert at(r, lit, (3, 0, 3)).mean() > at(r, shadow, (3, 0, 3)).mean() + 25
        assert np.all(result.texels[result.owner.ravel() > 2] == 0xffffffff)
        assert np.count_nonzero(result.owner > 2) > 100


def test_mesh_attributes_mirror_repeat_and_emission():
    mesh = grid(1)
    data = mesh_loader.inline_mesh(mesh["verts"], mesh["faces"])
    data.face_uvs = np.asarray(mesh["faceUVs"], np.float32) * 2 - 1
    data.texture = checker()
    data.colors[:] = 1
    data.metallic, data.roughness = 0.75, 0.27
    data.base_color_factor = (0.25, 1, 1)
    data.emissive_factor = (0, 0, 1)
    quad = part((0, 0, 0), (24, 0.1, 24), (1, 1, 1), mesh=dict(kind="FileMesh", file="test.glb", scale=[-1, 1, 1]))
    with patch.object(mesh_loader, "load_mesh", return_value=data):
        r, image = draw([quad], dict(NIGHT, bloom={"threshold": 0.9}), **TOP)
    assert r.surfaces[1][:2] == (0.75, 0.27) and r.faces[1][0] == (0.25, 1, 1)
    assert np.array_equal(r.emissive[160, 240], [0, 0, 255])
    assert image[160, 240, 2] > 200
    for x in (-1.5, 10.5):
        col, row, _ = r.project((x, 0, -10.5))
        sample = r.texels.view(np.uint8).reshape(r.height, r.width, 4)[int(row), int(col)]
        assert np.array_equal(sample, checker()[0, 0])


def test_indexed_uvs_crossing_near_plane():
    with tempfile.TemporaryDirectory() as folder:
        quad = textured_quad(os.path.join(folder, "checker.png"))
        mesh = quad["mesh"]
        mesh.pop("faceUVs")
        mesh["uvs"] = [[0, 0], [1, 0], [0, 1], [1, 1]]
        mesh["texture"] = quad["pbr"].pop("colorMap")
        r, _ = draw([quad], DAY, pos=(0, 2, 0), pitch=-0.4, size=(355, 213))
    rows, cols = np.nonzero(r.owner)
    x = (cols + 0.5 - r.width * 0.5) / r.scale
    y = (r.height * 0.5 - rows - 0.5) / r.scale
    depth = -r.cpos[1] / (r.look[1] + r.up[1] * y)
    u = 0.5 + x * depth / 24
    v = 0.5 + (r.look[2] + r.up[2] * y) * depth / 24
    expected = checker()[(v * 4).astype(int) % 4, (u * 4).astype(int) % 4]
    samples = r.texels.view(np.uint8).reshape(r.height, r.width, 4)[rows, cols]
    assert len(samples) > 40000 and np.array_equal(samples, expected)


def test_hidden_texture_is_never_loaded():
    quad = part((0, 0, 0), (12, 0.1, 12), mesh=grid(1), pbr={"colorMap": "hidden.png"})
    cover = part((0, 3, 0), (16, 1, 16))
    with patch("render._mesh_texture", side_effect=AssertionError("occluded texture read")):
        r, _ = draw([quad, cover], DAY, **TOP)
    assert r.texels is None and np.count_nonzero(r.owner > 2) > 1000


def test_batched_span_depth_and_ties_match_original_raster():
    rng = np.random.default_rng(128)
    camera = dict(pos=[0, 0, 0], right=[1, 0, 0], up=[0, 1, 0], look=[0, 0, -1])
    triangles = rng.uniform(-12, 12, (250, 3, 3))
    triangles[:, :, :2] += rng.uniform([0, 0], [180, 130], (250, 1, 2))
    triangles[::2, :, :2] = np.round(triangles[::2, :, :2]) + 0.5
    triangles[:, :, 2] = rng.uniform(0.1, 0.8, (250, 3))
    triangles = np.concatenate([triangles, triangles[::5]])
    renders = []
    for light in ({}, DAY):
        r = Renderer(dict(camera=camera, lighting=light), 180, 130)
        r._reset_buffers(np.zeros((r.height, r.width, 4), np.uint8))
        r._raster_batch(triangles, np.arange(1, len(triangles) + 1))
        renders.append(r)
    assert np.array_equal(renders[0].owner, renders[1].owner)
    assert np.array_equal(renders[0].zbuf, renders[1].zbuf)


def test_1280x720_timing():
    fx = lighting(17, globalShadows=True, bloom={"intensity": 0.6, "size": 24, "threshold": 0.9},
                  sunRays={"intensity": 0.3, "spread": 0.7}, colorCorrection={"contrast": 0.1, "saturation": 0.1},
                  atmosphere={"density": 0.4, "offset": 0.1, "color": [0.8, 0.8, 0.8],
                              "decay": [0.5, 0.4, 0.4], "glare": 1, "haze": 2})
    camera = dict(pos=[0, 12, 12], right=[1, 0, 0], up=[0, 0.8, -0.6], look=[0, -0.6, -0.8])
    crowd = packed([part((0, -0.5, 0), (80, 1, 80))] + [
        part((1.6 * (i % 20 - 9.5), 1, 4 - i // 20 * 2), (1, 2, 1)) for i in range(400)])
    with tempfile.TemporaryDirectory() as folder:
        quad = textured_quad(os.path.join(folder, "checker.png"), 32)
        quad.update(size=[14, 0.1, 14], pos=[0, 0.05, -5])
        quad["pbr"].update(roughness=0.32, metallic=0.65)
        scene = pack_parts([quad, FLOOR, caster(-3, -3), caster(2, 0)])
        lights = [lamp("PointLight", pos=[-3, 3, -5], range=7), lamp("SpotLight", pos=[3, 4, -4], range=9)]
        for name, parts, light, lamps, target in (
                ("Crowd400 plain", crowd, lighting(17), [], 160),
                ("Crowd400 shadows", crowd, lighting(17, globalShadows=True), [], 160),
                ("Crowd400 all effects", crowd, fx, [], 160),
                ("2048 textured triangles, lamps and all effects", scene, fx, lights, 250)):
            snap = dict(parts=parts, lights=lamps, lighting=light, camera=camera)
            times = []
            for _ in range(3):
                start = time.perf_counter()
                r = Renderer(snap, 1280, 720, no_telemetry=True)
                image = r.render()
                times.append(1000 * (time.perf_counter() - start))
            best = min(times)
            print(f"     1280x720 {name} best of 3 {best:.1f} ms (target {target} ms)")
            assert image.size == (1280, 720) and len(r.used_faces) > 300
            assert 0 < best and math.isfinite(best)
            if lamps:
                assert r.texels is not None and np.count_nonzero(r.texels != 0xffffffff) > 30000
                assert best <= max(target, 3 * crowd_time)
            elif light is fx:
                crowd_time = best


if __name__ == "__main__":
    failures = 0
    for name, test in sorted(globals().items()):
        if name.startswith("test_") and callable(test):
            try:
                test()
                print("ok  ", name)
            except Exception:
                failures += 1
                print("FAIL", name)
                traceback.print_exc(file=sys.stdout)
    sys.exit(1 if failures else 0)
