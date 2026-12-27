import os
import sys
import time
import traceback

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "renderer"))
import lighting_fx  # noqa: E402
from render import PACKED_SHAPES, Renderer, sun_direction as legacy_sun  # noqa: E402

W, H = 640, 360
GRAY = (0.6, 0.6, 0.6)


def part(pos, size, color=GRAY, **extra):
    return {"shape": "Block", "pos": list(pos), "size": list(size), "color": list(color), "transparency": 0,
            "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1], **extra}


def lighting(clock=14.0, **extra):
    return {"clockTime": clock, "brightness": 1.0, "ambient": [0.3] * 3, "outdoorAmbient": [0.3] * 3,
            "fogColor": [0.75] * 3, "fogStart": 0, "fogEnd": 100000, "exposureCompensation": 0,
            "colorShiftTop": [0, 0, 0], "colorShiftBottom": [0, 0, 0], "globalShadows": False,
            "shadowSoftness": 0.2, "geographicLatitude": 41.73, **extra}


def draw(parts, light, lights=(), pos=(0, 12, 12), pitch=-0.6, yaw=0.0, size=(W, H)):
    c, s, cy, sy = np.cos(pitch), np.sin(pitch), np.cos(yaw), np.sin(yaw)
    snap = {"meta": {"viewport": list(size)}, "lighting": light, "lights": list(lights), "parts": parts, "fx": {},
            "camera": {"pos": list(pos), "right": [cy, 0, sy], "up": [-s * sy, c, s * cy],
                       "look": [c * sy, s, -c * cy], "fov": 70}}
    r = Renderer(snap, no_telemetry=True)
    return r, np.array(r.render().convert("RGB")).astype(int)


def at(r, image, world, spread=1):
    x, y, _ = r.project(world)
    x, y = int(x), int(y)
    return image[y - spread:y + spread + 1, x - spread:x + spread + 1].reshape(-1, 3).mean(axis=0)


def world_floor():
    return part((0, -0.5, 0), (80, 1, 80))


def pillar(**extra):
    return part((0, 5, -4), (2, 4, 2), **extra)


def shadow_spot(light, height=5.0):
    sun = lighting_fx.sun_direction(light["clockTime"], light["geographicLatitude"])
    return -sun[0] / sun[1] * height, 0, -4 - sun[2] / sun[1] * height


def pair(parts, **extra):
    on, off = lighting(globalShadows=True, **extra), lighting(**extra)
    return (*draw(parts, on), draw(parts, off)[1], shadow_spot(on))


def test_sun_arc_follows_latitude():
    noon, rise = lighting_fx.sun_direction(12, 41.73), lighting_fx.sun_direction(6, 41.73)
    assert 0.9 < noon[1] < 0.97 and abs(rise[1]) < 1e-9 and lighting_fx.sun_direction(0, 41.73)[1] < -0.9
    assert lighting_fx.sun_direction(12, 80)[1] < noon[1]
    for clock in range(24):
        assert abs(sum(v * v for v in lighting_fx.sun_direction(clock, 30)) - 1) < 1e-9


def test_old_snapshots_keep_the_old_sun_and_no_shadow():
    r, _ = draw([world_floor(), pillar()], {"clockTime": 14.0})
    assert r.sun == legacy_sun(14.0) and not r.lighting.shadows and not r.lighting.celestial


def test_elevated_pillar_shadows_the_floor():
    r, on, off, spot = pair([world_floor(), pillar()])
    assert at(r, on, spot).mean() < at(r, off, spot).mean() - 25
    lit = (9, 0, -4)
    assert np.array_equal(at(r, on, lit), at(r, off, lit))


def test_lit_surfaces_have_no_acne():
    r, on, off, _ = pair([world_floor()])
    assert np.array_equal(on, off)
    turned = part((0, 2, -4), (4, 4, 4), right=[0.8, 0, 0.6], look=[0.6, 0, -0.8])
    r, on, off, _ = pair([turned])
    assert np.array_equal(on, off)


def test_shadow_casters_are_filtered():
    for extra in ({"castShadow": False}, {"transparency": 0.6}):
        r, on, off, spot = pair([world_floor(), pillar(**extra)])
        assert np.allclose(at(r, on, spot), at(r, off, spot)), extra
    for shape in ("Ball", "Cylinder", "Wedge", "CornerWedge"):
        r, on, off, spot = pair([world_floor(), pillar(shape=shape)])
        assert (off - on).max() > 25, shape
    r, on, off, spot = pair([world_floor(), pillar(mesh={"kind": "Sphere", "scale": [1, 1, 1]})])
    assert at(r, on, spot).mean() < at(r, off, spot).mean() - 25


def test_no_shadow_below_the_horizon():
    parts = [world_floor(), pillar()]
    assert np.array_equal(draw(parts, lighting(0, globalShadows=True))[1], draw(parts, lighting(0))[1])


def test_softness_widens_the_edge():
    def steps(softness):
        _, on, off, _ = pair([world_floor(), pillar()], shadowSoftness=softness)
        change = (off - on).max(axis=2)
        return np.count_nonzero((change > 3) & (change < change.max() - 8))
    assert steps(1.0) > steps(0.0) * 1.15


def crowd():
    rng = np.random.default_rng(3)
    return [world_floor()] + [
        part((x, h / 2, z), (0.3 + w, h, 0.3 + w), shape=("Block", "Cylinder", "Wedge")[i % 3])
        for i, (x, z, w, h) in enumerate(zip(rng.uniform(-12, 12, 60), rng.uniform(-25, 4, 60),
                                             rng.uniform(0, 2, 60), rng.uniform(0.5, 6, 60)))]


def test_refinement_matches_sampling_every_pixel():
    parts, light = crowd(), lighting(globalShadows=True)
    fast = draw(parts, light)[1]
    kept = lighting_fx.COARSE
    try:
        lighting_fx.COARSE = 1
        full = draw(parts, light)[1]
    finally:
        lighting_fx.COARSE = kept
    wrong = np.count_nonzero(np.abs(fast - full).max(axis=2) > 12)
    assert wrong < W * H * 0.001, wrong


def test_shadow_edges_hold_still_when_the_camera_moves():
    maps = []
    init = lighting_fx.ShadowMap.__init__

    def spy(self, prims, eye, *args):
        init(self, prims, eye, *args)
        maps.append(((self.u0 + eye[0]) / self.texel, (self.v0 + eye[1]) / self.texel))
    lighting_fx.ShadowMap.__init__ = spy
    try:
        for shift in (0, 0.137, 0.291):
            draw([world_floor(), pillar()], lighting(globalShadows=True), pos=(shift, 12 + shift, 12))
    finally:
        lighting_fx.ShadowMap.__init__ = init
    assert len(maps) >= 3 and np.allclose(maps, np.rint(maps), atol=1e-4)


def test_batched_shading_matches_the_face_shader():
    rng = np.random.default_rng(5)
    lamps = [{"kind": kind, "pos": [x, 5, -4], "dir": [0, -1, 0], "angle": 90, "color": [1, 0.5, x / 9 + 0.5],
              "range": 14, "brightness": 2} for x in (-4, 0, 4) for kind in ("PointLight", "SpotLight", "SurfaceLight")]
    parts = [world_floor()] + [
        part((x, 2, z), (2, 3, 2), tuple(rng.uniform(0, 1, 3)), shape=shape, material=material)
        for x, z, shape, material in zip(rng.uniform(-9, 9, 24), rng.uniform(-14, 2, 24),
                                         ("Block", "Ball", "Wedge", "Cylinder") * 6, ("Metal", "Grass", "Neon") * 8)]
    haze = {"density": 0.4, "offset": 0, "haze": 1, "glare": 0}
    for clock, extra in ((14, {}), (6.5, {"exposureCompensation": 1}), (15, {"atmosphere": haze}),
                         (15, {"fogEnd": 40, "fogColor": [0, 1, 0]})):
        r, _ = draw(parts, lighting(clock, globalShadows=True, **extra), lamps)
        entries = [entry for entry in [*r.faces.values(), *(ball[0] for ball in r.lighting.balls.values())]
                   if entry[2] != "Neon"]
        centers = [r._face_center(entry[3]) if isinstance(entry[3][0], (tuple, list)) else entry[3] for entry in entries]
        base, normals, _, _, nearby, depth = zip(*entries)
        batch = lighting_fx._sunless_colors(r, np.array(base), np.array(normals), np.array(centers), nearby, depth)
        r.sun_visible = 0.0
        single = [r._opaque_shade(*entry[:3], center, *entry[4:]) for entry, center in zip(entries, centers)]
        assert len(entries) > 40 and np.abs(batch - np.array(single)).max() <= 1, clock


def test_shadow_map_matches_a_per_texel_raster():
    rng = np.random.default_rng(2)
    prims = np.zeros((90, 10))
    prims[:, :3] = rng.uniform((-5, -5, 0), (45, 35, 20), (90, 3))
    prims[:, 3:9] = rng.uniform(-14, 14, (90, 6))
    prims[:, 9] = np.arange(90) % 3
    balls = prims[:, 9] == lighting_fx.BALL
    width = rng.uniform(1, 12, balls.sum())
    prims[balls, 3:9] = 0
    prims[balls, 3], prims[balls, 5], prims[balls, 7] = width, width, width
    prims[:3, 3:9] = np.array([[90, 0, 1, 0, 90, 2], [120, 0, 3, 0, 120, 1], [90, 0, 9, 0, 90, 0]])
    prims[:3, :2] = -8
    x, y = np.arange(40) + 0.5, np.arange(30)[:, None] + 0.5
    expected = np.full((30, 40), -np.inf)
    for u, v, h, au, av, ah, bu, bv, bh, kind in prims:
        det = au * bv - av * bu
        s, t = (bv * (x - u) - bu * (y - v)) / det, (au * (y - v) - av * (x - u)) / det
        inside, height = (s >= 0) & (t >= 0) & (s <= 1) & (t <= 1), h + s * ah + t * bh
        if kind == lighting_fx.TRIANGLE:
            inside &= s + t <= 1
        elif kind == lighting_fx.BALL:
            bulge = 1 - (2 * s - 1) ** 2 - (2 * t - 1) ** 2
            inside, height = bulge >= 0, h + np.sqrt(np.maximum(bulge, 0)) * ah
        expected = np.where(inside, np.maximum(expected, height), expected)
    for large in (lighting_fx.LARGE_PRIMITIVE, 100):
        kept, lighting_fx.LARGE_PRIMITIVE = lighting_fx.LARGE_PRIMITIVE, large
        try:
            depth = lighting_fx._raster_depth(prims, 40, 30)
        finally:
            lighting_fx.LARGE_PRIMITIVE = kept
        assert np.array_equal(np.isfinite(depth), np.isfinite(expected))
        assert np.allclose(depth[np.isfinite(depth)], expected[np.isfinite(depth)], atol=1e-3)


def test_effect_layers_stretch_like_pillow():
    rng = np.random.default_rng(4)
    for small, size in (((160, 90), (640, 360)), ((83, 54), (333, 217)), ((1, 1), (5, 6)), ((341, 192), (1366, 768))):
        image = Image.fromarray(rng.integers(0, 256, (small[1], small[0], 3), dtype=np.uint8))
        expected = np.asarray(image.resize(size, Image.Resampling.BILINEAR)).astype(int)
        layer, buffers = lighting_fx.Stretched(image, *size), np.empty((2, lighting_fx.STRIP, size[0]), np.float32)
        for y0, y1 in lighting_fx._strips(size[1]):
            rows = layer.rows(y0, y1, 1, *buffers[:, :y1 - y0])
            assert np.abs(rows - expected[y0:y1, :, 1]).max() <= 1, size


def test_effects_reach_every_pixel_of_an_odd_viewport():
    light = lighting(15, globalShadows=True, bloom={"intensity": 1, "size": 20, "threshold": 0.2},
                     sunRays={"intensity": 0.5, "spread": 0.7}, colorCorrection={"brightness": -1, "contrast": -1},
                     atmosphere={"density": 0.5, "offset": 0, "haze": 2, "glare": 2})
    for size in ((333, 217), (130, 70), (641, 361)):
        flat = draw(crowd(), light, size=size)[1]
        assert flat.shape == (size[1], size[0], 3) and np.ptp(flat) == 0, size


def packed(parts):
    rows = np.array([[*p["pos"], *p["size"], *p["right"], *p["up"], *p["look"], *p["color"], p["transparency"],
                      PACKED_SHAPES.index(p["shape"]), 0, i] for i, p in enumerate(parts)], dtype=np.float64)
    details = {str(i): {"castShadow": False} for i, p in enumerate(parts) if p.get("castShadow") is False}
    return {"count": len(parts), "materials": ["Plastic"], "details": details, "rows": rows}


def test_packed_parts_cast_the_same_shadows():
    parts = crowd() + [pillar(castShadow=False)]
    light = lighting(globalShadows=True)
    assert np.array_equal(draw(parts, light)[1], draw(packed(parts), light)[1])


def test_custom_mesh_without_resolver_does_not_shadow_itself():
    mesh = pillar(mesh={"kind": "FileMesh", "file": "missing.obj"})
    _, on, off, _ = pair([world_floor(), mesh])
    assert np.array_equal(on, off)


def test_custom_triangle_mesh_casts_and_receives_sun_shadow():
    verts = [[-1, -2, -1], [1, -2, -1], [1, -2, 1], [-1, -2, 1], [0, 2, 0]]
    faces = [[0, 2, 1], [0, 3, 2], [0, 1, 4], [1, 2, 4], [2, 3, 4], [3, 0, 4]]
    pyramid = pillar(mesh={"kind": "EditableMesh", "verts": verts, "faces": faces})
    r, on, off, spot = pair([world_floor(), pyramid])
    assert at(r, on, spot).mean() < at(r, off, spot).mean() - 25


def test_hemisphere_and_color_shift():
    block = [part((0, 5, -4), (6, 2, 6))]
    base = lighting(12, brightness=1, ambient=[0.1] * 3, outdoorAmbient=[0.4] * 3)
    r, plain = draw(block, base)
    _, shifted = draw(block, {**base, "colorShiftTop": [0.6, 0, 0]})
    top = (0, 6, -4)
    assert at(r, shifted, top)[0] > at(r, plain, top)[0] + 5
    assert abs(at(r, shifted, top)[2] - at(r, plain, top)[2]) <= 1
    under = {"pos": (0, 0, 8), "pitch": 0.4}
    r, plain = draw(block, base, **under)
    _, shifted = draw(block, {**base, "colorShiftBottom": [0, 0, 0.6]}, **under)
    bottom = (0, 4, -3)
    assert at(r, shifted, bottom)[2] > at(r, plain, bottom)[2] + 5
    shade = Renderer({"camera": {"pos": [0, 0, 0], "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1]},
                      "lighting": base}, W, H).lighting
    assert shade.sky_ambient[0] > shade.ground_ambient[0]


def test_exposure_scales_and_clamps():
    parts, spot = [world_floor()], (0, 0, -4)
    levels = []
    for value in (-9, -4, -1, 0, 1, 4, 9):
        r, image = draw(parts, lighting(exposureCompensation=value))
        levels.append(at(r, image, spot).mean())
    assert levels[0] == levels[1] < levels[2] < levels[3] < levels[4] < levels[5] == levels[6]


def test_day_sunset_night():
    seen = {}
    for name, clock in (("day", 13), ("sunset", 17.5), ("night", 0)):
        r, image = draw([world_floor()], lighting(clock), pitch=-0.2)
        seen[name] = at(r, image, (0, 0, -6)).mean(), image[:20].mean(axis=(0, 1)), image[int(r.horizon_row()) - 6].mean(axis=0)
    assert seen["day"][0] > seen["sunset"][0] > seen["night"][0]
    assert seen["day"][1].mean() > seen["night"][1].mean() + 40
    warmth = {name: colors[2][0] - colors[2][2] for name, colors in seen.items()}
    assert warmth["sunset"] > warmth["day"] + 20, warmth


def test_lamps_light_their_own_side():
    target = [part((0, 0.5, -4), (2, 1, 2))]
    night = lighting(0)
    r, dark = draw(target, night)
    top = (0, 1, -4)
    for lamp in ({"kind": "PointLight"}, {"kind": "SpotLight", "dir": [0, -1, 0], "angle": 60},
                 {"kind": "SurfaceLight", "dir": [0, -1, 0], "angle": 90}):
        lamp = {"pos": [0, 5, -4], "color": [1, 0.2, 0.2], "range": 16, "brightness": 4, **lamp}
        _, lit = draw(target, night, [lamp])
        assert at(r, lit, top)[0] > at(r, dark, top)[0] + 15, lamp["kind"]
        if lamp.get("dir"):
            _, away = draw(target, night, [{**lamp, "dir": [0, 1, 0]}])
            assert np.allclose(at(r, away, top), at(r, dark, top)), lamp["kind"]


def test_surface_light_is_wider_than_a_spot():
    cone = np.full(3, np.cos(np.radians(45)))
    facing = np.cos(np.radians([0, 50, 95]))
    spot = lighting_fx.light_spread(facing, cone, np.zeros(3, bool))
    area = lighting_fx.light_spread(facing, cone, np.ones(3, bool))
    assert spot[0] == area[0] == 1 and spot[1] == 0 < area[1] and area[2] == 0


def test_celestial_bodies():
    sun = lighting_fx.sun_direction(15, 41.73)
    yaw, pitch = np.arctan2(sun[0], -sun[2]), np.arcsin(sun[1])
    look = {"pos": (0, 5, 0), "yaw": yaw, "pitch": pitch}
    sky = {"celestialBodiesShown": True, "sunAngularSize": 21, "moonAngularSize": 11, "starCount": 0}
    _, shown = draw([], lighting(15, sky=sky), **look)
    _, hidden = draw([], lighting(15, sky={**sky, "celestialBodiesShown": False}), **look)
    middle = (slice(H // 2 - 3, H // 2 + 3), slice(W // 2 - 3, W // 2 + 3))
    assert shown[middle].min() > 235 and hidden[middle].mean() < 215
    night = {"pos": (0, 5, 0), "pitch": 1.0}
    moon = tuple(-v for v in lighting_fx.sun_direction(0, 41.73))
    r, dark = draw([], lighting(0, sky=sky), **night)
    point = tuple(c + 100 * m for c, m in zip((0, 5, 0), moon))
    assert at(r, dark, point).mean() > 120
    starry = draw([], lighting(0, sky={**sky, "starCount": 3000}), **night)[1]
    assert np.count_nonzero(starry.max(axis=2) > 90) > np.count_nonzero(dark.max(axis=2) > 90)


def test_atmosphere_fades_distance():
    haze = {"density": 0.8, "offset": 0, "color": [0.9, 0.2, 0.2], "decay": [0.9, 0.2, 0.2], "glare": 0, "haze": 0}
    parts = [part((-3, 5, -10), (3, 8, 1), (0.1, 0.1, 0.9)), part((60, 5, -600), (120, 120, 1), (0.1, 0.1, 0.9))]
    view = {"pos": (0, 5, 5), "pitch": 0.0}
    r, clear = draw(parts, lighting(), **view)
    _, hazy = draw(parts, lighting(atmosphere=haze), **view)
    near, far = (-3, 5, -9.5), (60, 30, -599.5)
    moved = [np.abs(at(r, hazy, p) - at(r, clear, p)).max() for p in (near, far)]
    assert moved[1] > 60 > 20 > moved[0], moved
    _, silhouette = draw(parts, lighting(atmosphere={**haze, "offset": 1}), **view)
    assert np.abs(at(r, silhouette, far) - at(r, clear, far)).max() < moved[1]
    both = draw(parts, lighting(atmosphere=haze, fogEnd=30, fogColor=[0, 1, 0]), **view)[1]
    assert np.array_equal(both, hazy)
    fogged = draw(parts, lighting(atmosphere={**haze, "density": 0}, fogEnd=30, fogColor=[0, 1, 0]), **view)[1]
    assert at(r, fogged, far)[1] > 240
    dusty = draw([], lighting(atmosphere={**haze, "haze": 5}), **view)[1]
    bare = draw([], lighting(), **view)[1]
    row = int(r.horizon_row()) - 4
    assert dusty[row, :, 0].mean() > bare[row, :, 0].mean() and dusty[row, :, 2].mean() < bare[row, :, 2].mean() - 40


def test_bloom_spreads_bright_areas():
    parts = [part((0, 3, -6), (3, 3, 1), (1, 1, 1), material="Neon"), part((0, 3, -9), (30, 20, 1), (0.05, 0.05, 0.05))]
    view = {"pos": (0, 3, 5), "pitch": 0.0}
    r, plain = draw(parts, lighting(0), **view)
    beside = (2.2, 3, -5.5)
    glow = [at(r, draw(parts, lighting(0, bloom={"intensity": i, "size": 24, "threshold": 0.9}), **view)[1], beside).mean()
            for i in (0, 0.5, 1)]
    assert glow[0] == at(r, plain, beside).mean() and glow[0] + 5 < glow[1] < glow[2], glow
    dim = draw(parts, lighting(0, bloom={"intensity": 1, "size": 24, "threshold": 3}), **view)[1]
    assert np.array_equal(dim, plain)


def test_color_correction_math():
    image = Image.new("RGB", (4, 4), (200, 100, 50))

    def out(**kw):
        return np.array(lighting_fx.color_correct(image, kw))[0, 0].astype(int)
    assert np.allclose(out(), (200, 100, 50), atol=1)
    assert np.allclose(out(tintColor=[1, 0.5, 0]), (200, 50, 0), atol=1)
    assert np.ptp(out(saturation=-1)) <= 1
    assert np.allclose(out(brightness=0.1), (225, 125, 75), atol=1)
    assert np.allclose(out(contrast=-1), 127, atol=1)
    assert np.ptp(out(saturation=0.5)) > 150 and out(contrast=0.5)[0] > 200 > 50 > out(contrast=0.5)[2]


def test_color_correction_reaches_the_frame():
    r, image = draw([world_floor()], lighting(colorCorrection={"tintColor": [1, 0, 0]}))
    assert image[:, :, 1:].max() == 0 and image[:, :, 0].max() > 100


def test_sun_rays_need_open_sky():
    sun = lighting_fx.sun_direction(16, 41.73)
    yaw, pitch = np.arctan2(sun[0], -sun[2]), np.arcsin(sun[1])
    look = {"pos": (0, 5, 0), "yaw": yaw, "pitch": pitch}
    rays = {"intensity": 0.5, "spread": 0.8}
    plain, lit = draw([], lighting(16), **look)[1], draw([], lighting(16, sunRays=rays), **look)[1]
    assert (lit - plain)[H // 2, W // 2 + 50].max() > 5
    wall = [part(tuple(20 * s + o for s, o in zip(sun, (0, 5, 0))), (80, 80, 80), (0.2, 0.2, 0.2), shape="Ball")]
    wall[0]["pos"] = [50 * s + o for s, o in zip(sun, (0, 5, 0))]
    blocked = draw(wall, lighting(16), **look)[1], draw(wall, lighting(16, sunRays=rays), **look)[1]
    assert np.array_equal(*blocked)
    behind = {"pos": (0, 5, 0), "yaw": yaw + np.pi, "pitch": -0.1}
    assert np.array_equal(draw([], lighting(16), **behind)[1], draw([], lighting(16, sunRays=rays), **behind)[1])


def test_distant_wall_beyond_shadow_cutoff_not_darkened_through_gap():
    light = lighting(12, globalShadows=True)
    near_left = part((-20.06, 5, -10), (40, 20, 1), (0.6, 0.6, 0.6))
    near_right = part((20.14, 5, -10), (40, 20, 1), (0.6, 0.6, 0.6))
    blocker = part((0, 18, -6), (80, 2, 40), (0.3, 0.3, 0.3))
    far_wall = part((0, 5, -700), (400, 200, 2), (0.8, 0.8, 0.8))
    parts = [near_left, near_right, blocker, far_wall]
    r_sh, img_sh = draw(parts, light, size=(120, 80), pos=(0, 5, 0), yaw=0, pitch=0)
    r_no, img_no = draw(parts, lighting(12, globalShadows=False), size=(120, 80), pos=(0, 5, 0), yaw=0, pitch=0)
    z = np.where(r_sh.zbuf > 0, 1.0 / np.maximum(r_sh.zbuf, 1e-12), np.inf)
    distant = (r_sh.owner > 0) & (z > 650) & np.isfinite(z)
    assert 0 < int(distant.sum()) < 200
    assert np.array_equal(img_sh[distant], img_no[distant])


def test_everything_together_and_timing():
    light = lighting(17, globalShadows=True, bloom={"intensity": 0.6, "size": 24, "threshold": 0.9},
                     sunRays={"intensity": 0.3, "spread": 0.7}, colorCorrection={"contrast": 0.1, "saturation": 0.1},
                     atmosphere={"density": 0.4, "offset": 0.1, "color": [0.8, 0.8, 0.8], "decay": [0.5, 0.4, 0.4],
                                 "glare": 1, "haze": 2})
    for name, chosen in (("plain", lighting(17)), ("shadows", lighting(17, globalShadows=True)), ("all effects", light)):
        best = 1e9
        for _ in range(3):
            started = time.perf_counter()
            _, image = draw(crowd(), chosen, size=(1280, 720))
            best = min(best, time.perf_counter() - started)
        print(f"     1280x720 {name}: {best * 1e3:.0f} ms")
        assert image.std() > 5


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
