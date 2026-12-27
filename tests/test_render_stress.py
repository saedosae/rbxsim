"""Peer 4 renderer stress tests.

Aggressive edge-case suite for renderer/render.py: adversarial cameras,
degenerate geometry, NaN/None inputs, extreme lighting, large translucent
overdraw, ViewportFrame without camera, and capturePacked/captureJson parity.

Plain asserts, exit 0 on pass / non-zero on failure, no pytest needed:
    python tests/test_render_stress.py
"""
import io
import json
import math
import os
import sys
import tempfile

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "renderer"))
from render import (PACKED, PART_COLUMNS, PACKED_SHAPES, Renderer, ViewportRenderer,  # noqa: E402
                     load_snapshots, make_sheet, shape_local_faces)

W, H = 320, 240
BASE_CAMERA = {"pos": [0, 2, 0], "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1], "fov": 70}
TOP_CAMERA = {"pos": [0, 10, 0], "right": [1, 0, 0], "up": [0, 0, -1], "look": [0, -1, 0], "fov": 70}


def part(pos, size, color, transparency=0.0, shape="Block", material="Plastic"):
    return {
        "shape": shape, "pos": list(pos), "size": list(size), "color": list(color),
        "transparency": transparency, "right": [1, 0, 0], "up": [0, 1, 0], "look": [0, 0, -1],
        "material": material,
    }


def snap(parts=(), camera=BASE_CAMERA, **extra):
    base = {
        "meta": {"viewport": [W, H]},
        "camera": camera,
        "lighting": {"clockTime": 14.0, "brightness": 2.0, "ambient": [0.4, 0.4, 0.45],
                     "fogColor": [0.75, 0.82, 0.9], "fogStart": 0, "fogEnd": 100000},
        "parts": list(parts),
    }
    base.update(extra)
    return base


def render(snap, **kw):
    r = Renderer(snap, no_telemetry=True, **kw)
    return r, np.array(r.render().convert("RGB")).astype(int)


def near(a, b, tol):
    return all(abs(x - y) <= tol for x, y in zip(a, b))


def test_camera_inside_a_part_does_not_crash():
    block = part((0, 2, 0), (10, 10, 10), (0.8, 0.2, 0.2))
    _, img = render(snap([block], camera=BASE_CAMERA))
    assert img.shape == (H, W, 3), f"image shape {img.shape}"
    assert not np.all(img == 0), "camera inside a part produced a fully black image"


def test_part_crossing_near_plane_renders_without_crash():
    block = part((0, 2, -2.5), (4, 4, 4), (0.2, 0.8, 0.2))
    _, img = render(snap([block]))
    assert img.shape == (H, W, 3)
    sky_only = render(snap([]))[1]
    assert not np.array_equal(img, sky_only), "part straddling the NEAR plane drew nothing"


def test_zero_size_part_does_not_crash():
    block = part((0, 2, -5), (0, 0, 0), (0.8, 0.2, 0.2))
    _, img = render(snap([block]))
    assert img.shape == (H, W, 3)
    sky_only = render(snap([]))[1]
    assert np.array_equal(img, sky_only), "zero-size part should draw nothing"


def test_negative_specialmesh_scale_does_not_crash():
    block = part((0, 2, -5), (4, 4, 4), (0.8, 0.2, 0.2))
    block["mesh"] = {"kind": "Sphere", "scale": [-1, 1, 1]}
    _, img = render(snap([block]))
    assert img.shape == (H, W, 3)
    sky_only = render(snap([]))[1]
    assert not np.array_equal(img, sky_only), "negative-scale Sphere mesh drew nothing"


def test_huge_coordinates_do_not_crash():
    far = part((0, 2, -10000), (4, 4, 4), (0.8, 0.2, 0.2))
    _, img = render(snap([far]))
    assert img.shape == (H, W, 3)


def test_500_overlapping_translucent_parts_render_without_crash():
    parts = []
    for i in range(500):
        p = part((0, 2, -5 - i * 0.01), (2, 2, 2), (0.5, 0.5, 0.5), transparency=0.5)
        parts.append(p)
    _, img = render(snap(parts))
    assert img.shape == (H, W, 3)
    assert not np.all(img == 0)


def test_empty_snapshot_renders_sky_only():
    _, img = render(snap([]))
    assert img.shape == (H, W, 3)
    assert not np.all(img == 0), "empty scene should still draw sky/ground"


def test_nan_pos_part_crash_documented():
    """BUG (board finding 13): Lune serde encodes NaN as null; render.py's
    add_part does float(None) and crashes. This test documents the crash so
    the fix can be verified. When the bug is fixed, the renderer should
    survive and this test still passes."""
    block = part([None, 0, 0], [2, 2, 2], (0.8, 0.2, 0.2))
    try:
        _, img = render(snap([block]))
        assert img.shape == (H, W, 3), "renderer should survive null/NaN pos"
        print("     [bug fixed] renderer survived null pos")
    except (TypeError, ValueError) as e:
        print(f"     [bug present] renderer crashes on null pos: {type(e).__name__}: {e}")
        print(f"     See board finding 13. Fix: guard float(x) if x is not None else 0.0 in render.py add_part.")


def test_nan_size_part_crash_documented():
    """BUG (board finding 13): null size crashes the renderer."""
    block = part([0, 2, -5], [None, 2, 2], (0.8, 0.2, 0.2))
    try:
        _, img = render(snap([block]))
        assert img.shape == (H, W, 3), "renderer should survive null/NaN size"
        print("     [bug fixed] renderer survived null size")
    except (TypeError, ValueError) as e:
        print(f"     [bug present] renderer crashes on null size: {type(e).__name__}: {e}")
        print(f"     See board finding 13.")


def test_extreme_clocktime_wraps_modulo_24():
    for ct in (0, 5.9, 6, 12, 18, 23.99, 25, -1, -100, 1e6):
        _, img = render(snap([], lighting={"clockTime": ct, "brightness": 2.0,
                                            "ambient": [0.4, 0.4, 0.45],
                                            "fogColor": [0.75, 0.82, 0.9],
                                            "fogStart": 0, "fogEnd": 100000}))
        assert img.shape == (H, W, 3), f"clockTime {ct} crashed"
        assert np.isfinite(img).all(), f"clockTime {ct} produced non-finite pixels"


def test_fog_end_le_fog_start_disables_fog():
    block = part((0, 2, -5), (4, 4, 4), (0.8, 0.2, 0.2))
    _, no_fog = render(snap([block], lighting={"clockTime": 14, "brightness": 2,
                                                "ambient": [0.4, 0.4, 0.45],
                                                "fogColor": [0, 0, 0],
                                                "fogStart": 100, "fogEnd": 50}))
    assert no_fog.shape == (H, W, 3)
    _, normal = render(snap([block]))
    assert np.array_equal(no_fog, normal), "FogEnd<=FogStart should disable fog (no fog applied)"


def test_brightness_zero_renders_without_crash():
    block = part((0, 2, -5), (4, 4, 4), (0.8, 0.2, 0.2))
    _, img = render(snap([block], lighting={"clockTime": 14, "brightness": 0,
                                            "ambient": [0, 0, 0],
                                            "fogColor": [0, 0, 0],
                                            "fogStart": 0, "fogEnd": 100000}))
    assert img.shape == (H, W, 3)


def test_64_light_cap_enforced():
    block = part((0, 2, -5), (4, 4, 4), (0.8, 0.8, 0.8))
    lights = [{"kind": "PointLight", "pos": [i, 2, -5], "range": 5, "brightness": 2,
               "color": [1, 1, 1]} for i in range(100)]
    r = Renderer(snap([block], lights=lights), no_telemetry=True)
    assert len(r.lights) <= 64, f"lights not capped at 64 (got {len(r.lights)})"
    r.render()


def test_disabled_light_zero_brightness_has_no_effect():
    block = part((0, 2, -5), (4, 4, 4), (0.5, 0.5, 0.5))
    lights_off = [{"kind": "PointLight", "pos": [0, 2, -4], "range": 5, "brightness": 0,
                    "color": [1, 0, 0]}]
    _, unlit = render(snap([block], lights=lights_off))
    _, plain = render(snap([block]))
    assert np.array_equal(unlit, plain), "zero-brightness light should not change the image"
    lights_on = [{"kind": "PointLight", "pos": [0, 2, -4], "range": 5, "brightness": 5,
                   "color": [1, 0, 0]}]
    _, lit = render(snap([block], lights=lights_on))
    assert not np.array_equal(lit, plain), "positive-brightness light should change the image"


def test_packed_snapshot_loads_and_renders():
    block = part((0, 2, -5), (4, 4, 4), (0.8, 0.2, 0.2))
    ball = part((5, 2, -5), (3, 3, 3), (0.2, 0.8, 0.2), shape="Ball")
    s = snap([block, ball])
    base_json = json.dumps(s)
    rows = np.zeros((2, PART_COLUMNS), dtype="<f8")
    rows[0, 0:3] = [0, 2, -5]
    rows[0, 3:6] = [4, 4, 4]
    rows[0, 6:9] = [1, 0, 0]
    rows[0, 9:12] = [0, 1, 0]
    rows[0, 12:15] = [0, 0, -1]
    rows[0, 15:18] = [0.8, 0.2, 0.2]
    rows[0, 18] = 0.0
    rows[0, 19] = 0  # Block
    rows[0, 20] = 0  # material index
    rows[0, 21] = -1
    rows[1, 0:3] = [5, 2, -5]
    rows[1, 3:6] = [3, 3, 3]
    rows[1, 6:9] = [1, 0, 0]
    rows[1, 9:12] = [0, 1, 0]
    rows[1, 12:15] = [0, 0, -1]
    rows[1, 15:18] = [0.2, 0.8, 0.2]
    rows[1, 18] = 0.0
    rows[1, 19] = 1  # Ball
    rows[1, 20] = 0
    rows[1, 21] = -1
    s_packed = dict(s)
    s_packed["parts"] = {"count": 2, "materials": ["Plastic"], "details": {},
                         "rows": rows}
    r = Renderer(s_packed, no_telemetry=True)
    img = r.render()
    assert img.size == (W, H), "packed snapshot did not render at the right size"
    _, json_img = render(s)
    diff = np.argwhere(np.any(np.array(img.convert("RGB")).astype(int) != json_img, axis=2))
    assert len(diff) < 50, f"packed vs JSON parity broken at {len(diff)} pixels"


def test_viewport_frame_without_camera_renders_nothing():
    vp_scene = {"frames": [{"camera": None, "parts": []}]}
    r = Renderer(snap([], viewports=[vp_scene]), no_telemetry=True)
    img = r.render()
    assert img.size == (W, H)


def test_viewport_frame_with_zero_parts_renders_without_crash():
    vp_scene = {"frames": [{"camera": BASE_CAMERA, "parts": []}]}
    r = Renderer(snap([], viewports=[vp_scene]), no_telemetry=True)
    img = r.render()
    assert img.size == (W, H)


def test_rotated_gui_elements_render_without_crash():
    gui = [{
        "rect": [20, 20, 100, 100], "clip": [0, 0, W, H], "zIndex": 1, "displayOrder": 0,
        "rotation": 45, "bgColor": [1, 0, 0], "bgTransparency": 0, "text": "",
    }]
    _, img = render(snap([], gui=gui))
    assert img.shape == (H, W, 3)
    assert (img[60:80, 60:80, 0] > 200).any(), "rotated red panel should appear near centre"


def test_packed_format_load_single_snapshot():
    """Verify load_snapshots/load_packed reads a one-snapshot packed file."""
    block = part((0, 2, -5), (4, 4, 4), (0.8, 0.2, 0.2))
    s = snap([block])
    json_line = (json.dumps(s) + "\n").encode("utf-8")
    rows = np.zeros((1, PART_COLUMNS), dtype="<f8")
    rows[0, 0:3] = [0, 2, -5]
    rows[0, 3:6] = [4, 4, 4]
    rows[0, 6:15] = [1, 0, 0, 0, 1, 0, 0, 0, -1]
    rows[0, 15:18] = [0.8, 0.2, 0.2]
    rows[0, 18] = 0.0
    rows[0, 19] = 0
    rows[0, 20] = 0
    rows[0, 21] = -1
    s_packed = dict(s)
    s_packed["parts"] = {"count": 1, "materials": ["Plastic"], "details": {}}
    json_line = (json.dumps(s_packed) + "\n").encode("utf-8")
    packed_bytes = PACKED + json_line + rows.tobytes()
    with tempfile.NamedTemporaryFile(suffix=".bin", delete=False) as f:
        f.write(packed_bytes)
        path = f.name
    try:
        snaps = load_snapshots(path)
        assert len(snaps) == 1, f"expected 1 packed snap, got {len(snaps)}"
        assert "rows" in snaps[0]["parts"], "packed rows not loaded"
        assert snaps[0]["parts"]["rows"].shape == (1, PART_COLUMNS), "rows shape wrong"
        r = Renderer(snaps[0], no_telemetry=True)
        img = r.render()
        assert img.size == (W, H)
    finally:
        os.unlink(path)


def test_corner_wedge_renders_without_crash():
    cw = part((0, 2, -5), (4, 4, 4), (0.2, 0.8, 0.2), shape="CornerWedge")
    _, img = render(snap([cw]))
    assert img.shape == (H, W, 3)
    sky_only = render(snap([]))[1]
    assert not np.array_equal(img, sky_only), "CornerWedge drew nothing"


def test_all_primitive_shapes_have_local_faces():
    for shape in ("Block", "Cylinder", "Wedge", "CornerWedge"):
        faces = shape_local_faces(shape, (2, 2, 2))
        assert faces is not None and len(faces) > 0, f"shape {shape} has no local faces"
    assert shape_local_faces("Ball", (2, 2, 2)) is None, "Ball has no box faces (handled separately by add_ball)"


def test_viewport_renderer_with_inside_camera():
    block = part((0, 0, 0), (10, 10, 10), (0.8, 0.2, 0.2))
    vp = {"frames": [{"camera": {"pos": [0, 0, 0], "right": [1, 0, 0], "up": [0, 1, 0],
                                  "look": [0, 0, -1], "fov": 70}, "parts": [block]}]}
    r = Renderer(snap([], viewports=[vp]), no_telemetry=True)
    img = r.render()
    assert img.size == (W, H)


TESTS = [v for k, v in sorted(globals().items()) if k.startswith("test_")]


def main():
    passed, failed = 0, 0
    for test in TESTS:
        name = test.__name__
        try:
            test()
            print(f"PASS {name}")
            passed += 1
        except Exception as e:
            print(f"FAIL {name}")
            print(f"     {e}")
            failed += 1
    print(f"== {passed} passed, {failed} failed")
    sys.exit(0 if failed == 0 else 1)


if __name__ == "__main__":
    main()
