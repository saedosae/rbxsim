"""Deterministic z-buffer regression checks for renderer/render.py.

Plain asserts, exit 0 on pass / non-zero on failure, no pytest needed:
    python tests/render_zbuffer.py

Camera sits at (0, 2, 0) looking down -Z, so "depth d" below means world z = -d.
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "renderer"))
from render import Renderer  # noqa: E402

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
