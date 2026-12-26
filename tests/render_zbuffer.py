"""Deterministic z-buffer regression checks for renderer/render.py.

Plain asserts, exit 0 on pass / non-zero on failure, no pytest needed:
    python tests/render_zbuffer.py

Camera sits at (0, 2, 0) looking down -Z, so "depth d" below means world z = -d.
"""
import io
import json
import os
import subprocess
import sys
import tempfile
from unittest.mock import patch

import numpy as np
from PIL import Image, ImageDraw

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "renderer"))
from render import (PACKED, PACKED_SHAPES, Renderer, ViewportRenderer, flicker_diff_images, load_snapshots,  # noqa: E402
                    main, make_sheet, make_viewport_sheet, shape_local_faces)

W, H = 640, 480
FLOOR_C, WALL_C, DUMMY_C, PANE_C, BEAM_C = (0.2, 0.8, 0.2), (0.8, 0.2, 0.2), (0.2, 0.2, 0.9), (0.9, 0.9, 0.1), (1.0, 1.0, 1.0)


def part(pos, size, color, transparency=0.0):
    return {
        "shape": "Block", "pos": list(pos), "size": list(size), "color": list(color),
        "transparency": transparency,
        "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1],
    }


def floor():
    return part((0, -0.5, 0), (200, 1, 200), FLOOR_C)  # top surface at y = 0


def wall(depth=20.0):
    return part((0, 3, -depth), (6, 6, 1), WALL_C)  # front face at depth - 0.5


def render(parts, beams=None, cam_y=2.0):
    snap = {
        "meta": {"viewport": [W, H]},
        "camera": {"pos": [0, cam_y, 0], "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1], "fov": 70},
        "lighting": {"clockTime": 14.0},
        "parts": parts,
        "fx": {"beams": beams or []},
    }
    r = Renderer(snap, no_telemetry=True)
    img = r.render()
    return r, np.array(img.convert("RGBA"))


def px(r, world):
    p = r.project(world)
    assert p is not None, f"{world} is behind the camera"
    return int(p[1]), int(p[0])  # (row, col)


def rgb(r, world, arr=None):
    row, col = px(r, world)
    return tuple(int(v) for v in (r.rgba if arr is None else arr)[row, col, :3])


def z(r, world):
    row, col = px(r, world)
    return float(r.zbuf[row, col])


def near(a, b, tol):
    return all(abs(x - y) <= tol for x, y in zip(a, b))


def test_floor_vs_wall_order_independent():
    rf, _ = render([floor()])
    rw, _ = render([wall()])
    rn, _ = render([])
    floor_pt, wall_pt, occluded_pt = (0, 0, -5), (0, 3, -19.5), (0, 0, -30)
    floor_only, wall_only = rgb(rf, floor_pt), rgb(rw, wall_pt)
    assert floor_only != rgb(rn, floor_pt), "floor must differ from sky/ground fill"
    assert floor_only != wall_only
    results = []
    for order in ([floor(), wall()], [wall(), floor()]):
        r, _ = render(order)
        assert rgb(r, wall_pt) == wall_only, f"wall interior wrong: {rgb(r, wall_pt)}"
        assert rgb(r, floor_pt) == floor_only, f"unoccluded floor wrong: {rgb(r, floor_pt)}"
        assert rgb(r, occluded_pt) == wall_only, f"floor behind wall must be hidden: {rgb(r, occluded_pt)}"
        assert abs(z(r, floor_pt) - 1 / 5) < 0.01, f"floor zbuf {z(r, floor_pt)} != 1/5"
        results.append(r.rgba.copy())
    assert np.array_equal(results[0], results[1]), "draw order changed the image"


def test_floor_vs_sunken_dummy():
    # Dummy below the floor top (y=-0.4 top) must be hidden; one standing on it (top y=1) must show.
    sunk = part((0, -0.9, -5), (2, 1, 2), DUMMY_C)
    raised = part((0, 0.5, -5), (2, 1, 2), DUMMY_C)
    rd, _ = render([raised])
    dummy_color = rgb(rd, (0, 1, -5))
    rf, _ = render([floor()])
    floor_color = rgb(rf, (0, -0.4, -5))
    assert floor_color != dummy_color
    for order in (lambda d: [floor(), d], lambda d: [d, floor()]):
        r, _ = render(order(sunk))
        assert rgb(r, (0, -0.4, -5)) == floor_color, "sunken dummy bled through floor"
        r, _ = render(order(raised))
        assert rgb(r, (0, 1, -5)) == dummy_color, "raised dummy hidden by floor"


def test_transparent_over_opaque():
    pane = lambda t: part((0, 2, -5), (4, 4, 0.2), PANE_C, t)  # noqa: E731
    sample = (0, 2, -4.9)
    rb, _ = render([wall()])
    ra, _ = render([pane(0.0)])
    a_col, b_col = rgb(ra, sample), rgb(rb, sample)
    expect = tuple(b * 0.5 + a * 0.5 for a, b in zip(a_col, b_col))
    for order in ([wall(), pane(0.5)], [pane(0.5), wall()]):
        r, _ = render(order)
        got = rgb(r, sample)
        assert near(got, expect, 3), f"blend {got} != expected {expect}"
        assert np.array_equal(r.zbuf, rb.zbuf), "transparent pane wrote to zbuf"


def test_transparent_behind_opaque():
    rw, _ = render([wall()])
    pane = part((0, 3, -30), (4, 4, 0.2), PANE_C, 0.5)  # fully hidden behind the wall
    for order in ([pane, wall()], [wall(), pane]):
        r, _ = render(order)
        assert np.array_equal(r.rgba, rw.rgba), "pane behind wall changed the image"
        assert np.array_equal(r.zbuf, rw.zbuf)


def test_beam_behind_opaque_wall():
    # Ray through the wall centre continues to (0, 3.5, -30): beam there is behind the wall.
    beam = {"from": [-15, 3.5, -30], "to": [15, 3.5, -30], "width": 2, "color": list(BEAM_C), "transparency": 0}
    rw, wall_img = render([wall()])
    _, beam_img = render([wall()], beams=[beam])
    row, col = px(rw, (0, 3, -19.5))
    assert tuple(beam_img[row, col]) == tuple(wall_img[row, col]), "beam drew over opaque wall"
    # Sanity: beam is visible where nothing hides it (beyond the wall's edge).
    orow, ocol = px(rw, (10, 3.5, -30))
    assert tuple(beam_img[orow, ocol]) != tuple(wall_img[orow, ocol]), "beam never drew at all"


def test_distant_hidden_edge_rejected():
    big_wall = part((0, 0, -2005), (400, 400, 1), WALL_C)  # front face at depth 2004.5
    block = part((0, 0, -2010), (100, 100, 10), DUMMY_C)  # front face at depth 2005
    rw, _ = render([big_wall], cam_y=0)
    for order in ([big_wall, block], [block, big_wall]):
        r, _ = render(order, cam_y=0)
        diff = np.argwhere(np.any(r.rgba != rw.rgba, axis=2))
        assert len(diff) == 0, f"hidden block outline bled through wall at {diff[:3].tolist()} (+{len(diff)})"


def test_surface_gui_occluded_by_closer_wall():
    board = part((0, 2, -10), (6, 4, 1), DUMMY_C)
    board["look"], board["right"] = [0, 0, 1], [-1, 0, 0]  # Front face turned to the camera
    blocker = part((-2.5, 2, -6), (5, 8, 0.5), WALL_C)  # covers the left half
    z_face = -9.5
    corners = [[-3, 4, z_face], [3, 4, z_face], [3, 0, z_face], [-3, 0, z_face]]  # tl tr br bl
    item = lambda rect, bg, text="": {  # noqa: E731
        "rect": rect, "clip": [0, 0, 600, 400], "bgColor": bg, "bgTransparency": 0 if not text else 1,
        "text": text, "textColor": [0, 0, 0], "textSize": 80,
    }
    sg = {
        "corners": corners, "canvasSize": [600, 400],
        "items": [item([0, 0, 600, 400], [1, 0, 1]), item([350, 40, 200, 100], [1, 0, 1], "HI")],
    }

    def shot(surface):
        snap = {
            "meta": {"viewport": [W, H]},
            "camera": {"pos": [0, 2, 0], "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1], "fov": 70},
            "parts": [board, blocker],
            "fx": {"surfaceGuis": [surface]},
        }
        r = Renderer(snap, no_telemetry=True)
        r.render()
        return r

    r = shot(sg)
    wall_only, _ = render([blocker])
    assert rgb(r, (1.5, 1, z_face)) == (255, 0, 255), f"visible half: {rgb(r, (1.5, 1, z_face))}"
    hidden = (-1.5, 1, z_face)
    assert rgb(r, hidden) == rgb(wall_only, hidden), f"occluded half: {rgb(r, hidden)}"
    # Text is on the canvas's right side, so it must land right of centre (not mirrored).
    (top, left), (bottom, right) = px(r, (0.5, 3.6, z_face)), px(r, (2.5, 2.6, z_face))
    assert (r.rgba[top:bottom, left:right, :3].sum(axis=2) < 100).any(), "SurfaceGui text missing"
    # Reversed winding faces away and is culled.
    back = shot(dict(sg, corners=[corners[1], corners[0], corners[3], corners[2]]))
    assert rgb(back, (1.5, 1, z_face)) != (255, 0, 255), "backface drawn"


def test_translucent_surface_gui_blends_over_glass_behind():
    glass = part((0, 2, -12), (10, 8, 0.2), (1.0, 0.0, 0.0))
    glass["transparency"] = 0.5
    z_face = -8.0
    corners = [[-2, 4, z_face], [2, 4, z_face], [2, 0, z_face], [-2, 0, z_face]]
    sg = {
        "corners": corners, "canvasSize": [400, 400], "zOffset": 0,
        "items": [{
            "rect": [0, 0, 400, 400], "clip": [0, 0, 400, 400],
            "bgColor": [0, 0, 1], "bgTransparency": 0.5, "text": "",
        }],
    }
    snap = {
        "meta": {"viewport": [W, H]},
        "camera": {"pos": [0, 2, 0], "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1], "fov": 70},
        "parts": [glass],
        "fx": {"surfaceGuis": [sg]},
    }
    r = Renderer(snap, no_telemetry=True)
    r.render()
    c = rgb(r, (0, 2, z_face))
    # Glass behind (red) draws first, then semi-transparent blue SurfaceGui draws on top -> blue > red.
    assert c[2] > c[0], f"expected blue SurfaceGui over red glass behind, got {c}"


def test_richtext_tags_stripped_in_gui_render():
    snap = {
        "meta": {"viewport": [W, H]},
        "camera": {"pos": [0, 2, 0], "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1], "fov": 70},
        "parts": [],
        "gui": [{
            "rect": [20, 20, 120, 40], "clip": [0, 0, W, H], "zIndex": 1, "displayOrder": 0,
            "bgColor": [1, 1, 1], "bgTransparency": 0,
            "text": '<font size="40">.</font>', "richText": True,
            "textColor": [0, 0, 0], "textTransparency": 0, "textSize": 18,
            "textXAlign": "Center", "textYAlign": "Center",
        }],
    }
    r = Renderer(snap, no_telemetry=True)
    canvas = r.render()
    arr = np.array(canvas)
    # Left quarter of the label box should stay pure white (no literal "<font" characters rendered there).
    left_strip = arr[25:55, 22:45, :3]
    assert np.all(left_strip == 255), "literal RichText XML tag leaked into rendered GUI"


def test_laid_out_text_is_drawn_as_wide_as_in_roblox():
    def ink(font, width, em):
        snap = {
            "meta": {"viewport": [W, H]}, "camera": BASE_CAMERA, "parts": [],
            "gui": [{"rect": [0, 0, W, H], "clip": [0, 0, W, H], "zIndex": 1, "displayOrder": 0, "bgColor": [1, 1, 1],
                     "bgTransparency": 0, "text": "OWNED", "textColor": [0, 0, 0], "textTransparency": 0, "textSize": 26,
                     "textXAlign": "Left", "textYAlign": "Top",
                     "textLayout": {"text": "OWNED", "lines": ["OWNED"], "widths": [width], "em": em, "step": 26, "height": 26,
                                    "font": font, "area": [10, 5, 100, 30]}}],
        }
        dark = np.nonzero(np.array(Renderer(snap, no_telemetry=True).render())[:, :, 0] < 128)
        return dark[1].min(), dark[1].max(), dark[0].min(), dark[0].max()

    for font, width, em in (("Montserrat-Bold.ttf", 94.6, 22.1), ("no such font.ttf", 94.6, 22.1)):
        left, right, top, bottom = ink(font, width, em)
        assert 9 <= left <= 14 and 99 <= right <= 106, (font, left, right)
        assert 5 <= top and bottom <= 31, (font, top, bottom)


BASE_CAMERA = {"pos": [0, 2, 0], "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1], "fov": 70}
TOP_CAMERA = {"pos": [0, 10, 0], "right": [1, 0, 0], "up": [0, 0, -1], "look": [0, -1, 0], "fov": 70}


def shot(parts=(), camera=BASE_CAMERA, **extra):
    snap = {"meta": {"viewport": [W, H]}, "camera": camera, "lighting": {"clockTime": 14.0},
            "parts": list(parts), **extra}
    r = Renderer(snap, no_telemetry=True)
    return r, np.array(r.render().convert("RGB")).astype(int)


def gui_item(rect, **extra):
    return {"rect": rect, "clip": [0, 0, W, H], "zIndex": 1, "displayOrder": 0,
            "bgColor": [0, 0, 0], "bgTransparency": 0, "text": "", **extra}


def test_uigradient_transparent_centre_reveals_3d_world():
    _, world = shot([wall()])
    gradient = {"rotation": 0, "offset": [0, 0], "transparency": [[0, 0], [0.4, 1], [0.6, 1], [1, 0]],
                "color": [[0, [1, 1, 1]], [1, [1, 1, 1]]]}
    _, veiled = shot([wall()], gui=[gui_item([0, 0, W, H], gradient=gradient)])
    mid = (H // 2, W // 2)
    assert np.array_equal(veiled[mid], world[mid]), "transparent gradient centre hid the 3D world"
    assert veiled[H // 2, 1].sum() < 20 < world[H // 2, 1].sum(), "opaque gradient edge missing"


def test_uigradient_color_tints_background():
    gradient = {"color": [[0, [1, 0.5, 0]], [1, [1, 0.5, 0]]]}
    pill = gui_item([100, 100, 100, 40], bgColor=[0.2, 0.4, 0.6], gradient=gradient,
                    text="Play", textColor=[1, 1, 1])
    _, image = shot(gui=[pill])
    assert tuple(image[110, 110]) == (51, 51, 0)
    assert (image[100:140, 100:200].min(axis=2) > 220).any(), "no light text pixels"


def test_canvasgroup_group_alpha_blends():
    _, world = shot()
    _, faded = shot(gui=[gui_item([100, 100, 100, 100], bgColor=[1, 1, 1], groupAlpha=0.5)])
    expect = (world[150, 150] + 255) / 2
    assert np.abs(faded[150, 150] - expect).max() <= 2, f"{faded[150, 150]} != {expect}"


def test_ps5_button_glyphs_render_ascii():
    buttons = {"ButtonCross": "X", "ButtonSquare": "SQ", "ButtonTriangle": "TRI", "ButtonCircle": "O",
               "ButtonA": "X", "ButtonX": "SQ", "ButtonY": "TRI", "ButtonB": "O"}
    gui = [gui_item([32 + 70 * i, 100, 64, 64], bgTransparency=1,
                    image=f"rbxasset://textures/ui/Controls/ps5/{key}.png")
           for i, key in enumerate(buttons)]
    with patch.object(ImageDraw.ImageDraw, "text", autospec=True, side_effect=ImageDraw.ImageDraw.text) as draw:
        _, image = shot(gui=gui)
    assert [call.args[2] for call in draw.call_args_list] == list(buttons.values())
    for (x, y, w, h), key in zip((g["rect"] for g in gui), buttons):
        assert (image[y:y + h, x:x + w].min(axis=2) > 220).any(), f"no light glyph pixels for {key}"


def test_sheet_draws_one_label_per_panel_in_input_order():
    snaps = [
        {"camera": BASE_CAMERA, "meta": {"simTime": 2.07, "frame": 126, "errorCount": 0}},
        {"camera": dict(BASE_CAMERA, label="North")},
        {"camera": BASE_CAMERA, "label": "Overview"},
    ]
    for i, snap in enumerate(snaps):
        snap["lighting"] = {"clockTime": 8 + 6 * i}
    out = io.BytesIO()
    out.name = "sheet.png"
    with patch.object(ImageDraw.ImageDraw, "text", autospec=True, side_effect=ImageDraw.ImageDraw.text) as draw:
        make_sheet(snaps, out, 3, 3, 240, 100, debug_ui=False)
    assert sorted(call.args[2] for call in draw.call_args_list) == ["North", "Overview", "t=2.07s · f=126 | errs=0"]
    with Image.open(out) as sheet:
        for i, snap in enumerate(snaps):
            tile = sheet.crop((240 * i, 35, 240 * (i + 1), 100))
            frame = Renderer(snap, 240, 100, no_telemetry=True).render().convert("RGB")
            assert tile.tobytes() == frame.crop((0, 35, 240, 100)).tobytes(), f"tile {i} is out of order"


def test_night_ambient_and_point_light_keep_geometry_visible():
    lighting = {"clockTime": 21, "brightness": 0.5, "ambient": [0.01, 0.01, 0.01],
                "outdoorAmbient": [0.01, 0.01, 0.01]}
    facade = part((0, 2, -10), (6, 6, 1), (1, 1, 1))
    light = {"kind": "PointLight", "pos": [0, 2, -2], "range": 7, "brightness": 12, "color": [1, 0, 0]}
    r, unlit = shot([facade], lighting=lighting)
    _, lit = shot([facade], lighting=lighting, lights=[light])
    _, dark = shot([dict(facade, color=[0.16, 0.16, 0.16])], lighting=lighting)
    row, col = px(r, (0, 2, -9.5))
    assert 58 <= unlit[row, col].min() <= unlit[row, col].max() <= 66, unlit[row, col]
    assert 24 <= dark[row, col].min() <= dark[row, col].max() < unlit[row, col].min(), dark[row, col]
    assert lit[row, col, 0] > unlit[row, col, 0] + 8, "point light has no effect beyond its authored range"
    assert np.array_equal(lit[row, col, 1:], unlit[row, col, 1:])
    assert np.array_equal(lit[0, 0], unlit[0, 0]) and unlit[0, 0].max() < 40, "night sky is too bright"


def test_live_particles_and_trails_are_depth_tested():
    particle = {"pos": [0, 3, -10], "size": 1.5, "color": [1, 0, 1], "alpha": 1, "rot": 0, "shape": "circle"}
    trail = {"points": [{"p0": [x, 3.6, -10], "p1": [x, 2.4, -10], "color": [0, 1, 1], "alpha": 1}
                        for x in (-1.5, 1.5)]}
    near_wall, far_wall = wall(5), wall(20)
    for name, extra in (("particles", {"particles": [particle]}), ("trails", {"trails": [trail]})):
        _, clear = shot([far_wall])
        _, live = shot([far_wall], **extra)
        assert not np.array_equal(live, clear), f"{name} never drew"
        _, blocked = shot([near_wall])
        r, hidden = shot([near_wall], **extra)
        row, col = px(r, (0, 3, -10))
        assert np.array_equal(hidden[row, col], blocked[row, col]), f"{name} drew through a wall"


def test_neon_glows_and_is_occluded():
    lamp = dict(part((0, 3, -10), (1, 1, 1), (0.1, 1.0, 0.1)), material="Neon")
    plain = dict(lamp, material="Plastic")
    r, glow = shot([lamp])
    _, flat = shot([plain])
    row, col = px(r, (0.8, 3, -10))  # just outside the part's silhouette
    assert glow[row, col, 1] > flat[row, col, 1], "no Neon bloom beside the part"
    _, blocked = shot([wall(5)])
    _, hidden = shot([wall(5), lamp])
    assert np.array_equal(blocked, hidden), "hidden Neon bled through the wall"


def test_specialmesh_sphere_and_cylinder_silhouettes():
    block = part((0, 0, 0), (4, 4, 4), DUMMY_C)
    r, sky = shot(camera=TOP_CAMERA)
    corner, mid = px(r, (1.85, 2, 1.85)), px(r, (0, 2, 0))
    _, boxed = shot([block], camera=TOP_CAMERA)
    assert not np.array_equal(boxed[corner], sky[corner])
    for kind in ("Sphere", "Cylinder"):
        _, img = shot([dict(block, mesh={"kind": kind, "scale": [1, 1, 1]})], camera=TOP_CAMERA)
        assert not np.array_equal(img[mid], sky[mid]), f"{kind} mesh did not draw"
        assert np.array_equal(img[corner], sky[corner]), f"{kind} mesh drew a box corner"


def test_no_solid_has_a_hole():
    rng = np.random.default_rng(3)
    camera = np.array(BASE_CAMERA["pos"])
    for i in range(80):
        shape, size = PACKED_SHAPES[i % 5], rng.uniform(1, 4, 3)
        if shape == "Ball":
            continue
        spin = np.linalg.qr(rng.normal(size=(3, 3)))[0]
        spin[2] = np.cross(spin[0], spin[1])
        middle = camera + np.array(BASE_CAMERA["look"]) * 9 + rng.uniform(-1, 1, 3)
        r, _ = render([dict(part(middle, size, WALL_C), shape=shape, right=spin[0], up=spin[1], look=-spin[2])])
        corners = np.array([corner for face in shape_local_faces(shape, size) for corner in face])
        inner = 0.2 * corners.mean(axis=0) + 0.8 * rng.dirichlet(np.ones(len(corners)), 30) @ corners
        for point in middle + inner @ spin:
            assert z(r, point) * ((point - camera) @ BASE_CAMERA["look"]) > 1, f"a {shape} is open"


def test_a_corner_wedge_has_its_tip_over_one_corner_of_a_full_base():
    corners = {corner for face in shape_local_faces("CornerWedge", (2, 4, 6)) for corner in face}
    assert corners == {(-1, -2, -3), (1, -2, -3), (1, -2, 3), (-1, -2, 3), (1, 2, -3)}


def test_batched_edges_match_one_by_one():
    def one_by_one(self):
        for v0, v1, face, slope in self.opaque_edges:
            pts = self._edge_pixels_visible(v0, v1, slope)
            if pts is not None:
                self.rgba[pts[1], pts[0]] = (*[int(v * 0.35) for v in self._face_color(face)], 255)

    rng = np.random.default_rng(7)
    parts = [floor(), wall()] + [
        part(rng.uniform((-30, -2, -60), (30, 12, 4)), rng.uniform(0.05, 8, 3), rng.uniform(0, 1, 3)) for _ in range(400)
    ]
    _, batched = render(parts)
    with patch.object(Renderer, "_draw_opaque_edges", one_by_one):
        _, reference = render(parts)
    with patch.object(Renderer, "_draw_opaque_edges", lambda self: None):
        _, bare = render(parts)
    assert (batched != bare).any(), "the scene must have visible edges"
    assert (batched == reference).all()


def test_rotated_gui_turns_about_its_centre():
    _, plain = shot()
    bar = gui_item([270, 230, 100, 20], rotation=90, center=[320, 240])
    _, turned = shot(gui=[bar])
    assert turned[200, 320].sum() == 0, "rotated bar is upright"
    assert np.array_equal(turned[240, 280], plain[240, 280]), "the unrotated box must be empty"


def test_line_breaks_in_unwrapped_text():
    def rows(text, **more):
        label = gui_item([100, 100, 130, 90], bgTransparency=1, text=text, textColor=[0, 0, 0], textSize=20,
                         textXAlign="Center", textYAlign="Center", **more)
        return shot(gui=[label])[1]

    broken, blank = rows("abc\nabc"), shot()[1]
    ys, xs = np.where((broken != blank).any(axis=2))
    assert ys.max() - ys.min() > 20 and xs.min() >= 130 and xs.max() <= 200, "two centred lines"
    assert abs((xs.min() + xs.max()) / 2 - 165) < 4
    assert np.array_equal(rows("abc<br />abc", richText=True), broken)
    ys, xs = np.where((rows("one two three four five six seven", textScaled=True) != blank).any(axis=2))
    assert xs.min() >= 100 and xs.max() < 230 and ys.min() >= 100 and ys.max() < 190, "TextScaled wraps to fit"


def test_max_visible_graphemes_hides_glyphs_without_moving_them():
    def draw(limit):
        label = gui_item([100, 100, 130, 90], bgTransparency=1, text="ab cd ef", textColor=[0, 0, 0],
                         textSize=30, textWrapped=True, textXAlign="Left", textYAlign="Top")
        if limit is not None:
            label["maxGraphemes"] = limit
        return shot(gui=[label])[1]

    full, some, none, blank = draw(None), draw(4), draw(0), shot()[1]
    assert np.array_equal(none, blank)
    shown = (some != blank).any(axis=2)
    assert shown.any() and np.array_equal(some[shown], full[shown]), "visible glyphs moved"
    assert (some != full).any()
    assert np.array_equal(draw(99), full)

    # A later line that also occurs in an earlier one must not restart the count.
    def lines(text, limit):
        label = gui_item([100, 100, 62, 200], bgTransparency=1, text=text, textColor=[0, 0, 0], textSize=30,
                         textWrapped=True, textXAlign="Left", textYAlign="Top", maxGraphemes=limit)
        return (shot(gui=[label])[1] != blank).any(axis=2)

    for text, limit in (("abc abc", 3), ("foo foo foo", 2)):
        rows = np.where(lines(text, limit))[0]
        assert rows.size and rows.max() < 145, f"{text!r} drew past its first line"

    # RichText markup must not shrink or grow a rotated TextScaled label.
    seen = []
    real = Renderer._gui_font_size
    rich = gui_item([200, 200, 100, 40], text='<font color="#ff0000">Hi</font>', richText=True, textScaled=True,
                    rotation=20, center=[250, 220])
    with patch.object(Renderer, "_gui_font_size", lambda self, *a: seen.append(a[2]) or real(self, *a)):
        shot(gui=[rich])
    assert set(seen) == {"Hi"}, seen


def test_billboard_draws_every_item_and_honours_size_offset():
    items = [gui_item([0, 0, 40, 40], bgColor=[1, 0, 0]), gui_item([40, 0, 40, 40], bgColor=[0, 0, 1])]
    board = {"pos": [0, 2, -10], "canvasSize": [80, 40], "items": items}
    _, centred = shot(fx={"billboards": [board]})
    assert tuple(centred[240, 300]) == (255, 0, 0) and tuple(centred[240, 340]) == (0, 0, 255)
    _, shifted = shot(fx={"billboards": [dict(board, sizeOffset=[0.5, 0.5])]})
    assert tuple(shifted[220, 340]) == (255, 0, 0), "SizeOffset (0.5, 0.5) anchors the bottom-left"
    _, hidden = shot([wall(5.0)], fx={"billboards": [board]})
    assert tuple(hidden[240, 300]) != (255, 0, 0), "a wall occludes the billboard"

    near = dict(board, pos=[0, 2, -5], alwaysOnTop=True, items=[items[0] | {"rect": [0, 0, 80, 40]}])
    far = dict(board, pos=[0, 2, -30], alwaysOnTop=True, items=[items[1] | {"rect": [0, 0, 80, 40]}])
    for order in ([near, far], [far, near]):
        _, stacked = shot(fx={"billboards": order})
        assert tuple(stacked[240, 320]) == (255, 0, 0), "the nearer on-top billboard covers the farther one"
    _, mixed = shot(fx={"billboards": [far, dict(near, alwaysOnTop=False)]})
    assert tuple(mixed[240, 320]) == (0, 0, 255), "AlwaysOnTop covers occluded ones"

    # Rendered at half the snapshot's viewport, a billboard keeps its share of the screen.
    snap = {"meta": {"viewport": [W, H]}, "camera": BASE_CAMERA, "parts": [], "fx": {"billboards": [board]}}
    half = np.array(Renderer(snap, W // 2, H // 2, no_telemetry=True).render().convert("RGB")).astype(int)
    red = (half == (255, 0, 0)).all(axis=2)
    assert 18 * 18 < red.sum() <= 20 * 20, red.sum()  # 4x that without scaling

    # Snapshots saved by the previous build have no canvas: skipped with one warning, not a crash.
    old = {"pos": [0, 2, -10], "text": "hi", "sizePx": [80, 40]}
    with patch("sys.stderr", io.StringIO()) as errors:
        shot(fx={"billboards": [old, old]})
        shot(fx={"billboards": [old]})
    assert errors.getvalue().count("older rbxsim") == 1, errors.getvalue()


def test_highlight_outline_fill_and_depth_mode():
    box = dict(part((0, 2, -20), (4, 4, 1), (0.2, 0.2, 0.9)), id="7")
    mark = {"parts": ["7"], "fill": [1, 0, 0], "fillTransparency": 0, "outline": [0, 1, 0],
            "outlineTransparency": 0, "alwaysOnTop": False}
    r, lit = shot([box], fx={"highlights": [mark]})
    row, right = px(r, (2, 2, -19.5))
    assert tuple(lit[240, 320]) == (255, 0, 0), "fill"
    assert tuple(lit[240, right + 1]) == (0, 255, 0), "outline just outside the silhouette"
    assert tuple(lit[240, right + 5]) != (0, 255, 0), "outline is about 2px"
    _, occluded = shot([box, wall(10.0)], fx={"highlights": [mark]})
    assert tuple(occluded[240, 320]) != (255, 0, 0), "Occluded hides behind a wall"
    _, on_top = shot([box, wall(10.0)], fx={"highlights": [dict(mark, alwaysOnTop=True)]})
    assert tuple(on_top[240, 320]) == (255, 0, 0)

    # An AlwaysOnTop Highlight covers a nearer Occluded one.
    near = dict(part((0, 2, -10), (4, 4, 1), (0.2, 0.2, 0.2)), id="near")
    _, both = shot([box, near], fx={"highlights": [dict(mark, alwaysOnTop=True), dict(mark, parts=["near"], fill=[0, 0, 1])]})
    assert tuple(both[240, 320]) == (255, 0, 0)

    # A nearer Highlight's outline survives a farther one, whichever comes first in the list.
    front = dict(part((0, 2, -10), (3, 3, 1), (0.2, 0.2, 0.2)), id="n")
    back = dict(part((2.5, 2, -20), (6, 6, 1), (0.2, 0.2, 0.2)), id="f")
    yellow = dict(mark, parts=["n"], fillTransparency=1, outline=[1, 1, 0])
    behind = dict(mark, parts=["f"], fillTransparency=0.5, outline=[0, 1, 1])
    _, alone = shot([front, back], fx={"highlights": [yellow]})
    ring = (alone == (255, 255, 0)).all(axis=2)
    for order in ([yellow, behind], [behind, yellow]):
        _, pair = shot([front, back], fx={"highlights": order})
        assert np.array_equal(pair[ring], alone[ring]), "farther Highlight painted over the nearer outline"
    # An Occluded outline stays off geometry in front of its object.
    base, bare = shot([front, back])
    _, far_only = shot([front, back], fx={"highlights": [behind]})
    assert np.array_equal(far_only[base.zbuf > 0.08], bare[base.zbuf > 0.08])


def test_viewport_frame_draws_its_parts_inside_the_frame():
    scene = {"camera": BASE_CAMERA, "parts": [part((0, 2, -6), (3, 3, 1), (1, 0, 0))],
             "ambient": [1, 1, 1], "lightColor": [0, 0, 0], "imageTransparency": 0}
    frame = gui_item([100, 100, 200, 200], className="ViewportFrame", bgColor=[0, 0, 1])
    _, empty = shot(gui=[frame])
    _, drawn = shot(gui=[dict(frame, viewport3d=scene)])
    assert tuple(drawn[200, 200]) == (255, 0, 0), "part drawn by the frame camera"
    assert tuple(drawn[105, 105]) == (0, 0, 255), "background stays around it"
    assert np.array_equal(drawn[:, 320:], empty[:, 320:])
    glass = dict(scene, parts=[part((0, 2, -6), (3, 3, 1), (1, 0, 0), 0.5)])
    _, through = shot(gui=[dict(frame, viewport3d=glass)])
    assert 90 < through[200, 200][0] < 170 and 90 < through[200, 200][2] < 170, "glass blends with the frame"


def test_opaque_triangles_match_plain_numpy():
    rng = np.random.default_rng(7)
    r = Renderer({"camera": BASE_CAMERA}, 700, 300)
    r._reset_buffers(np.zeros((300, 700, 4), dtype=np.uint8))
    rgba, zbuf, glow = r.rgba.copy(), r.zbuf.copy(), np.zeros((300, 700, 3), dtype=np.uint8)
    xs, ys = np.arange(700)[None, :] + 0.5, np.arange(300)[:, None] + 0.5
    for i in range(300):
        r.part_index = i
        spread = (3, 12, 60, 900)[i % 4]
        points = rng.uniform((-20, -20), (720, 320)) + rng.uniform(-spread, spread, (3, 2))
        if i % 3 == 0:
            points = np.round(points) + 0.5
        depth = [0.25] * 3 if i % 5 == 0 else rng.uniform(0.01, 5, 3)
        verts = [(float(x), float(y), float(w)) for (x, y), w in zip(points, depth)]
        for twice in range(2):  # the second time every pixel ties with itself
            color, emissive = tuple(int(c) for c in rng.integers(0, 256, 3)), i % 7 == 0
            face = r._face_id(twice)
            r._raster_tri_opaque(*verts, face)
            r.face_colors[face] = color
            if emissive:
                r.glowing.add(face)
            (x0, y0, w0), (x1, y1, w1), (x2, y2, w2) = verts
            area = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0)
            if area < 0:
                x1, y1, w1, x2, y2, w2, area = x2, y2, w2, x1, y1, w1, -area
            if area < 1e-4:
                continue
            e0 = (x2 - x1) * (ys - y1) - (y2 - y1) * (xs - x1)
            e1 = (x0 - x2) * (ys - y2) - (y0 - y2) * (xs - x2)
            e2 = (x1 - x0) * (ys - y0) - (y1 - y0) * (xs - x0)
            invz = ((e0 * w0 + e1 * w1 + e2 * w2) * (1.0 / area)).astype(np.float32)
            shown = (e0 >= 0) & (e1 >= 0) & (e2 >= 0) & (invz > zbuf)
            zbuf[shown], rgba[shown], glow[shown] = invz[shown], (*color, 255), color if emissive else 0
    r._color_faces()
    assert np.array_equal(r.zbuf, zbuf), "depth differs"
    assert np.array_equal(r.rgba, rgba), "colour differs"
    assert np.array_equal(r.emissive, glow), "glow differs"


def packed_file(path, snaps):
    with open(path, "wb") as f:
        f.write(PACKED)
        for snap in snaps:
            parts, materials = snap["parts"], sorted({p.get("material", "Plastic") for p in snap["parts"]})
            details = {str(i): {k: p[k] for k in ("mesh", "visualSize", "decals") if k in p} for i, p in enumerate(parts)}
            rows = [[*p["pos"], *p["size"], *p["right"], *p["up"], *p["look"], *p["color"], p["transparency"], PACKED_SHAPES.index(p["shape"]),
                     materials.index(p.get("material", "Plastic")), int(p.get("id", -1))] for p in parts]
            head = {"count": len(parts), "materials": materials, "details": {k: v for k, v in details.items() if v}}
            f.write(json.dumps({**snap, "parts": head}).encode() + b"\n" + np.array(rows, dtype="<f8").tobytes())


def test_packed_parts_draw_what_the_plain_list_draws():
    rng = np.random.default_rng(11)
    parts = [floor(), wall(6.0)]
    for i in range(260):
        spin = rng.permutation(np.eye(3)) * rng.choice([-1, 1], 3)[:, None] if i % 4 else np.linalg.qr(rng.normal(size=(3, 3)))[0]
        size = rng.integers(1, 4, 3) * (4.0 if i % 9 == 0 else 1.0)
        p = part(rng.integers((-16, 0, -50), (17, 14, 3)) * 0.5, size, rng.random(3), 0.4 if i % 10 == 0 else 0.0)
        p.update(right=spin[0].tolist(), up=spin[1].tolist(), look=spin[2].tolist(), material=("Plastic", "Metal", "Neon", "Wood")[i % 4],
                 shape=PACKED_SHAPES[i % 5 if i % 3 == 0 else 0])
        if p["shape"] == "Ball" and i % 2:
            p.update({axis: [0.2 * v for v in p[axis]] for axis in ("right", "up", "look")})
        if i % 20 == 5 or i % 45 == 6:
            p.update(mesh={"kind": "Sphere", "scale": [3, 2, 3]}, visualSize=(size * (3, 2, 3)).tolist())
        if i % 20 == 7:
            p["decals"] = [{"face": "Front", "color": [1, 0, 0], "alpha": 1}]
        parts += [p] if i % 3 else [p, dict(p, color=rng.random(3).tolist())]
    parts = [dict(p, id=str(i), size=[float(v) for v in p["size"]], pos=[float(v) for v in p["pos"]]) for i, p in enumerate(parts)]
    marks = [{"parts": [str(i) for i in rng.integers(2, len(parts), 12)], "alwaysOnTop": on_top} for on_top in (True, False)]
    snaps = [{"meta": {"viewport": [320, 240]}, "camera": camera, "lighting": {"clockTime": clock}, "parts": parts, "fx": {"highlights": marks}}
             for camera in (BASE_CAMERA, TOP_CAMERA) for clock in (14.0, 0.0)]
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "packed")
        packed_file(path, snaps)
        for plain, packed in zip(snaps, load_snapshots(path), strict=True):
            in_order, quick = Renderer(plain), Renderer(packed)
            with patch.object(quick, "add_part", side_effect=quick.add_part) as drawn:
                assert np.array_equal(np.array(in_order.render()), np.array(quick.render())), "the picture differs"
            assert np.array_equal(in_order.zbuf, quick.zbuf), "depth differs"
            assert drawn.call_count < 0.7 * len(parts), f"drew {drawn.call_count} of {len(parts)} parts"


def test_gui_items_leave_nothing_for_the_next_item():
    items = [gui_item([10 + 30 * i, 20, 200, 60], bgColor=[1, 0.2, 0.1], bgTransparency=0.5 * (i % 3), text="Faint text",
                      textColor=[1, 1, 1], textSize=30, textTransparency=0.99 if i % 2 else 0.3, strokeThickness=i % 2)
             for i in range(6)]
    # So faint that it leaves a colour but no alpha, which older Pillow versions would blend into the next text.
    items.append(gui_item([20, 200, 300, 80], bgTransparency=1, text=".", textColor=[1, 1, 1], textSize=8, textTransparency=0.996))
    snap = {"meta": {"viewport": [W, H]}, "camera": BASE_CAMERA}
    shared, one = Renderer(snap), Image.new("RGBA", (W, H), (0, 0, 0, 255))
    many = one.copy()
    for item in items:
        many = shared.draw_gui_item(many, item)
        one = Renderer(snap).draw_gui_item(one, item)
    assert many.tobytes() == one.tobytes()
    assert not np.array(shared._layer).any()


def test_one_process_draws_several_pictures_like_single_runs():
    script = os.path.join(sys.path[0], "render.py")
    with tempfile.TemporaryDirectory() as tmp:
        def path(name):
            return os.path.join(tmp, name)
        for name, color in (("a", FLOOR_C), ("b", WALL_C)):
            with open(path(name + ".json"), "w") as f:
                json.dump({"meta": {"viewport": [160, 120]}, "camera": BASE_CAMERA, "parts": [part((0, 2, -9), (3, 3, 1), color)],
                           "fx": {"billboards": [{"pos": [0, 2, -5], "text": "old", "size": [20, 9]}]}}, f)
        server = subprocess.Popen([sys.executable, script, "--serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        replies = []
        for args in (["--input", path("a.json"), "--png", path("a1.png")], ["--input", path("none.json"), "--png", path("c.png")], ["--bad"],
                     ["--input", path("b.json"), "--png", path("b1.png")], ["--input", path("a.json"), "--png", path("a2.png")]):
            server.stdin.write(json.dumps(args).encode() + b"\n")
            server.stdin.flush()
            replies.append(json.loads(server.stdout.readline()))
        server.stdin.close()
        assert server.wait(20) == 0
        assert [r["ok"] for r in replies] == [True, False, False, True, True], replies
        assert "older rbxsim" in replies[0]["stderr"] == replies[4]["stderr"], "each picture gets its own warnings"
        pictures = {}
        for name in ("a", "b"):
            assert main(["--input", path(name + ".json"), "--png", path(name + ".png")]) == 0
        for name in ("a", "b", "a1", "a2", "b1"):
            with open(path(name + ".png"), "rb") as f:
                pictures[name] = f.read()
        assert pictures["a1"] == pictures["a2"] == pictures["a"] != pictures["b"] == pictures["b1"]


def test_highlight_geom_zfight_and_occlusion_clearing():
    a = dict(part((0, 2, -10), (4, 4, 1), (0.8, 0.2, 0.2)), id="a")
    b = dict(part((0.5, 2, -10.008), (4, 4, 1), (0.2, 0.2, 0.8)), id="b")
    snap = {"meta": {"viewport": [W, H]}, "camera": BASE_CAMERA, "lighting": {"clockTime": 14.0}, "parts": [a, b]}
    clean_r = Renderer(snap, no_telemetry=True, highlight_geom=False)
    clean_arr = np.array(clean_r.render().convert("RGB"))
    assert clean_r.zfight_mask is None

    for order in ([a, b], [b, a]):
        s = dict(snap, parts=order)
        r = Renderer(s, no_telemetry=True, highlight_geom=True)
        arr = np.array(r.render().convert("RGB"))
        assert r.zfight_mask is not None and r.zfight_mask.sum() > 200, "coplanar pair must flag zfight_mask"
        magenta = ((arr[:, :, 0] == 255) & (arr[:, :, 1] == 0) & (arr[:, :, 2] == 220))
        assert magenta.sum() > 50, "magenta checkerboard must composite onto fighting pixels"
        assert not np.array_equal(arr, clean_arr)

    blocker = dict(part((0, 2, -5), (10, 10, 0.5), (0.2, 0.8, 0.2)), id="wall")
    for order in ([a, b, blocker], [blocker, a, b]):
        s = dict(snap, parts=order)
        r = Renderer(s, no_telemetry=True, highlight_geom=True)
        r.render()
        assert int(r.zfight_mask.sum()) == 0, f"closer wall must clear occluded zfight_mask (got {r.zfight_mask.sum()})"

    ball_blocker = dict(part((0, 2, -5), (8, 8, 8), (0.2, 0.8, 0.2)), id="ball", shape="Ball")
    r_ball = Renderer(dict(snap, parts=[a, b, ball_blocker]), no_telemetry=True, highlight_geom=True)
    r_ball.render()
    row, col = px(r_ball, (0, 2, -1))
    assert not r_ball.zfight_mask[row, col], "closer opaque ball must clear occluded zfight_mask behind it"

    perp_a = dict(part((0, 0, -10), (10, 0.5, 10), (0.5, 0.5, 0.5)), id="pa")
    perp_b = dict(part((0, 2, -10), (0.5, 6, 8), (0.2, 0.6, 0.8)), id="pb")
    r_perp = Renderer(dict(snap, parts=[perp_a, perp_b]), no_telemetry=True, highlight_geom=True)
    r_perp.render()
    assert int(r_perp.zfight_mask.sum()) == 0, "perpendicular intersecting parts must not trigger zfight_mask"


def test_highlight_geom_clip_outlines_and_viewport_renderer():
    clip_a = dict(part((-1.2, 2, -12), (3, 3, 1), (0.3, 0.3, 0.3)), id="ca")
    clip_b = dict(part((1.2, 2, -12), (3, 3, 1), (0.3, 0.3, 0.3)), id="cb")
    overlay = {"gap": 0.025, "componentClipParts": ["ca"], "turntableClipParts": ["cb"]}
    snap = {"meta": {"viewport": [W, H]}, "camera": BASE_CAMERA, "lighting": {"clockTime": 14.0},
            "parts": [clip_a, clip_b], "geomOverlay": overlay}
    r = Renderer(snap, no_telemetry=True, highlight_geom=True)
    arr = np.array(r.render().convert("RGB"))
    red_outline = (arr[:, :, 0] > 230) & (arr[:, :, 1] < 50) & (arr[:, :, 2] < 60)
    cyan_outline = (arr[:, :, 0] < 30) & (arr[:, :, 1] > 220) & (arr[:, :, 2] > 230)
    assert red_outline.sum() > 50, "component_clip red outline missing"
    assert cyan_outline.sum() > 50, "turntable_clip cyan outline missing"

    vp_a = dict(part((0, 2, -8), (3, 3, 1), (0.9, 0.1, 0.1)), id="va")
    vp_b = dict(part((0.4, 2, -8.005), (3, 3, 1), (0.1, 0.1, 0.9)), id="vb")
    vp_stage = dict(part((0, -0.2, -8), (5, 0.4, 5), (0.2, 0.2, 0.2)), id="vs")
    scene = {
        "name": "EggCard",
        "path": "PlayerGui.Shop.EggCard",
        "camera": BASE_CAMERA,
        "pivot": [0, 2, -8],
        "stagePartIds": ["vs"],
        "parts": [vp_a, vp_b, vp_stage],
        "geomOverlay": {"gap": 0.025, "componentClipParts": ["va"], "turntableClipParts": ["vs"]},
        "errors": 2,
        "warnings": 0,
    }
    vr = ViewportRenderer(scene, 200, 200, highlight_geom=True)
    vp_img = np.array(vr.image())
    assert vr.zfight_mask is not None and vr.zfight_mask.sum() > 50
    mag_vp = (vp_img[:, :, 0] == 255) & (vp_img[:, :, 1] == 0) & (vp_img[:, :, 2] == 220) & (vp_img[:, :, 3] == 255)
    assert mag_vp.sum() > 20, "ViewportRenderer must composite opaque magenta z-fight pixels"
    cyan_vp = (vp_img[:, :, 0] < 30) & (vp_img[:, :, 1] > 220) & (vp_img[:, :, 2] > 230) & (vp_img[:, :, 3] == 255)
    assert cyan_vp.sum() > 10, "ViewportRenderer must render opaque cyan turntable_clip outline"

    buf = io.BytesIO()
    make_viewport_sheet([scene], buf, width=160, height=160, highlight_geom=True)
    sheet = Image.open(io.BytesIO(buf.getvalue()))
    assert sheet.size == (640, 160), f"expected 4-angle sheet 640x160, got {sheet.size}"
    tiles = [sheet.crop((i * 160, 0, (i + 1) * 160, 160)).tobytes() for i in range(4)]
    assert len(set(tiles)) == 4, "4 turntable angles must produce 4 distinct tiles"


def test_flicker_diff_tolerates_1px_shift_and_flags_gpu_zfight():
    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        pa = os.path.join(tmp, "a.png")
        pb_shift = os.path.join(tmp, "b_shift.png")
        pb_flicker = os.path.join(tmp, "b_flicker.png")
        p_out = os.path.join(tmp, "diff.png")
        base = np.full((120, 160, 3), 40, dtype=np.uint8)
        base[30:90, 40:120] = (200, 60, 60)
        shifted = np.full((120, 160, 3), 40, dtype=np.uint8)
        shifted[30:90, 41:121] = (200, 60, 60)
        flick = base.copy()
        flick[42:78, 55:105] = (40, 80, 230)
        Image.fromarray(base).save(pa)
        Image.fromarray(shifted).save(pb_shift)
        Image.fromarray(flick).save(pb_flicker)

        clean = flicker_diff_images(pa, pb_shift, threshold=16, min_pixels=24)
        assert not clean["flickerDetected"] and clean["flickerPixels"] == 0, f"1px shift false-flagged: {clean}"
        assert clean["rawChangedPixels"] > 50

        dirty = flicker_diff_images(pa, pb_flicker, out_path=p_out, threshold=16, min_pixels=24)
        assert dirty["flickerDetected"] and dirty["flickerPixels"] > 1000, f"GPU flicker missed: {dirty}"
        assert os.path.isfile(p_out)

        p_la = os.path.join(tmp, "line_a.png")
        p_lb = os.path.join(tmp, "line_b.png")
        la = np.zeros((32, 32, 3), dtype=np.uint8)
        lb = np.zeros((32, 32, 3), dtype=np.uint8)
        la[:, 10] = 255
        lb[:, 11] = 255
        Image.fromarray(la).save(p_la)
        Image.fromarray(lb).save(p_lb)
        line_res = flicker_diff_images(p_la, p_lb, threshold=16, min_pixels=1)
        assert not line_res["flickerDetected"] and line_res["flickerPixels"] == 0, f"1px line shift false-flagged: {line_res}"

        p_za = os.path.join(tmp, "zebra_a.png")
        p_zb = os.path.join(tmp, "zebra_b.png")
        za = np.zeros((32, 32, 3), dtype=np.uint8)
        zb = np.zeros((32, 32, 3), dtype=np.uint8)
        za[:, ::2] = (255, 0, 0)
        za[:, 1::2] = (0, 255, 0)
        zb[:, ::2] = (0, 255, 0)
        zb[:, 1::2] = (255, 0, 0)
        Image.fromarray(za).save(p_za)
        Image.fromarray(zb).save(p_zb)
        zebra_res = flicker_diff_images(p_za, p_zb, threshold=16, min_pixels=24)
        assert zebra_res["flickerDetected"] and zebra_res["stripePixels"] > 500, f"R/G zebra missed: {zebra_res}"


def test_review_renderer_regressions_wedge_grazing_glass_ball_order_and_alpha():
    import math
    ang = math.radians(2.0)
    ca, sa = math.cos(ang), math.sin(ang)
    wedge = dict(
        part((0, 0, -10), (2, 2, 2), (0.8, 0.5, 0.2)),
        shape="Wedge", right=[ca, 0, -sa], up=[0, 1, 0], look=[sa, 0, ca],
    )
    r_w = Renderer({"camera": BASE_CAMERA, "parts": [wedge]}, 160, 120, no_telemetry=True, highlight_geom=True)
    r_w.render()
    mid = px(r_w, (0, 0, -10))
    assert r_w.nbuf[mid][1] > 0.5, f"wedge slope normal inverted under 2deg yaw: {r_w.nbuf[mid]}"

    ang75 = math.radians(75.0)
    c75, s75 = math.cos(ang75), math.sin(ang75)
    nx, nz = s75, c75
    g1 = dict(
        part((0, 1, -8), (6, 4, 0.4), (0.9, 0.1, 0.1)),
        id="g1", right=[c75, 0, -s75], up=[0, 1, 0], look=[-nx, 0, -nz],
    )
    g2 = dict(
        part((nx * 0.01, 1, -8 + nz * 0.01), (6, 4, 0.4), (0.1, 0.2, 0.9)),
        id="g2", right=[c75, 0, -s75], up=[0, 1, 0], look=[-nx, 0, -nz],
    )
    rg = Renderer({"camera": BASE_CAMERA, "parts": [g1, g2]}, 200, 160, no_telemetry=True, highlight_geom=True)
    rg.render()
    assert rg.zfight_mask.sum() > 20, "grazing 75deg coplanar pair must trigger zfight_mask via normal projection"

    glass_a = dict(part((0, 1, -8), (4, 4, 2), (0.9, 0.1, 0.1)), id="gla", transparency=0.5)
    glass_b = dict(part((0, 1, -6), (4, 4, 2), (0.1, 0.4, 0.9)), id="glb", transparency=0.5)
    r_gl = Renderer({"camera": BASE_CAMERA, "parts": [glass_a, glass_b]}, 160, 120, no_telemetry=True, highlight_geom=True)
    r_gl.render()
    assert r_gl.zfight_mask.sum() > 20, "flush opposing transparent panels must flag zfight_mask"

    pa = dict(part((0, 1, -10), (6, 6, 1), (0.9, 0.1, 0.1)), id="oa")
    pb = dict(part((0, 1, -10), (6, 6, 1), (0.1, 0.1, 0.9)), id="ob")
    ball = dict(part((0, 1, -9.49), (1.0, 1.0, 1.0), (0.2, 0.9, 0.2)), shape="Ball", id="occ_ball")
    r_after = Renderer({"camera": BASE_CAMERA, "parts": [pa, pb, ball]}, 160, 120, no_telemetry=True, highlight_geom=True)
    r_after.render()
    r_before = Renderer({"camera": BASE_CAMERA, "parts": [ball, pa, pb]}, 160, 120, no_telemetry=True, highlight_geom=True)
    r_before.render()
    b_mid = px(r_after, (0, 1, -9.0))
    assert not r_after.zfight_mask[b_mid] and not r_before.zfight_mask[b_mid], "closer opaque ball must clear zfight_mask in either draw order"

    blue_glass = dict(part((0, 1, -8), (4, 4, 1), (0.1, 0.2, 0.9)), id="bg", transparency=0.5)
    vp_scene = {
        "name": "AlphaCheck",
        "path": "PlayerGui.AlphaCheck",
        "camera": BASE_CAMERA,
        "parts": [blue_glass],
        "geomOverlay": {"gap": 0.025, "componentClipParts": ["bg"], "turntableClipParts": []},
    }
    vr = ViewportRenderer(vp_scene, 120, 120, highlight_geom=True)
    arr = np.array(vr.image())
    center_alpha = int(arr[60, 60, 3])
    assert 150 <= center_alpha <= 180, f"expected source-over highlight alpha ~163, got {center_alpha}"

    cyl_x = part((0, 0, 0), (4, 1.5, 1.5), DUMMY_C)
    _, sky = shot(camera=TOP_CAMERA)
    r_sc, sc_img = shot([dict(cyl_x, mesh={"kind": "SpecialCylinder", "scale": [1, 1, 1]})], camera=TOP_CAMERA)
    assert not np.array_equal(sc_img[px(r_sc, (1.6, 0, 0))], sky[px(r_sc, (1.6, 0, 0))]), "SpecialCylinder must extend along X"
    assert np.array_equal(sc_img[px(r_sc, (0, 0, 1.6))], sky[px(r_sc, (0, 0, 1.6))]), "SpecialCylinder must stay narrow along Z"


if __name__ == "__main__":
    tests = [(n, f) for n, f in sorted(globals().items()) if n.startswith("test_") and callable(f)]
    failed = 0
    for name, fn in tests:
        try:
            fn()
            print(f"ok   {name}")
        except AssertionError as e:
            failed += 1
            print(f"FAIL {name}: {e}")
    sys.exit(1 if failed else 0)
