#!/usr/bin/env python3
"""
rbxsim headless visual renderer.

Renders Contract B snapshot JSON (single file) or a JSONL sequence of frame
snapshots to PNG stills, contact sheets, or H.264 MP4 (via ffmpeg).

Only Pillow + numpy are required.  No moderngl / playwright.

Usage:
    python render.py --input snap.json         --png out.png
    python render.py --input frames.jsonl      --sheet sheet.png --cols 3 --max-frames 12
    python render.py --input frames.jsonl      --mp4 out.mp4 --fps 15
    python render.py --input snap.json --frame 5 --png f5.png --debug-ui
"""

from __future__ import annotations

import argparse
import html
import json
import math
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile

from PIL import Image, ImageDraw, ImageFont

import numpy as np

NEAR = 0.1

# --------------------------------------------------------------------------
# Small math / colour helpers
# --------------------------------------------------------------------------


_RICH_TAG_RE = re.compile(r"<[^>]+>")


def strip_richtext(text):
    return html.unescape(_RICH_TAG_RE.sub("", text))


def clamp(x, a=0.0, b=1.0):
    return a if x < a else (b if x > b else x)


def lerp(a, b, t):
    return a + (b - a) * t


def mix3(a, b, t):
    return tuple(lerp(a[i], b[i], t) for i in range(3))


def c255(c):
    """0..1 rgb triple -> 0..255 int triple."""
    return tuple(int(round(clamp(x, 0.0, 1.0) * 255.0)) for x in c[:3])


def _mix3(a, b, c, wb, wc):
    # start at a, blend toward b by wb, then toward c by wc
    m = mix3(a, b, wb)
    return mix3(m, c, wc)


def _as_list(v):
    return v if isinstance(v, list) else []


# --------------------------------------------------------------------------
# Fonts
# --------------------------------------------------------------------------

FONT_CANDIDATES = [
    r"C:\Windows\Fonts\segoeui.ttf",
    r"C:\Windows\Fonts\segoeuib.ttf",
    r"C:\Windows\Fonts\seguisb.ttf",
    r"C:\Windows\Fonts\arial.ttf",
    r"C:\Windows\Fonts\arialbd.ttf",
    r"C:\Windows\Fonts\verdana.ttf",
    r"C:\Windows\Fonts\tahoma.ttf",
    r"C:\Windows\Fonts\consola.ttf",
]

_font_cache = {}


def load_font(size):
    size = max(6, int(size))
    if size in _font_cache:
        return _font_cache[size]
    for p in FONT_CANDIDATES:
        if os.path.exists(p):
            try:
                f = ImageFont.truetype(p, size)
                _font_cache[size] = f
                return f
            except Exception:
                pass
    f = ImageFont.load_default()
    _font_cache[size] = f
    return f


def text_width(font, text):
    try:
        return font.getlength(text)
    except Exception:
        try:
            return font.getsize(text)[0]
        except Exception:
            return len(text) * font.size * 0.6


def line_height(font):
    try:
        a, d = font.getmetrics()
        return a + d
    except Exception:
        return int(font.size * 1.25)


def wrap_text(text, font, max_width):
    words = text.split(" ")
    lines = []
    cur = ""
    for w in words:
        trial = w if not cur else cur + " " + w
        if text_width(font, trial) <= max_width or not cur:
            cur = trial
        else:
            lines.append(cur)
            cur = w
    if cur:
        lines.append(cur)
    return lines or [""]


# --------------------------------------------------------------------------
# Sun / sky
# --------------------------------------------------------------------------


def sun_direction(clock_time):
    t = clock_time % 24.0
    e = math.sin((t - 6.0) / 12.0 * math.pi)  # -1..1
    elev_angle = e * (math.pi / 2.0)
    az = -0.6
    ce = math.cos(elev_angle)
    return (math.cos(az) * ce, math.sin(elev_angle), math.sin(az) * ce)


def sun_color(clock_time):
    t = clock_time % 24.0
    e = math.sin((t - 6.0) / 12.0 * math.pi)
    warm = clamp(1.0 - abs(e) / 0.3, 0.0, 1.0)
    return (1.0, lerp(1.0, 0.75, warm), lerp(1.0, 0.55, warm))


def sky_palette(t):
    elev = math.sin((t % 24.0 - 6.0) / 12.0 * math.pi)
    dayw = clamp((elev - 0.15) / 0.25, 0.0, 1.0)
    duskw = clamp(1.0 - abs(elev) / 0.18, 0.0, 1.0)
    z_night = (0.03, 0.04, 0.12)
    z_dusk = (0.16, 0.24, 0.48)
    z_day = (0.28, 0.50, 0.85)
    h_night = (0.06, 0.08, 0.16)
    h_dusk = (1.00, 0.55, 0.25)
    h_day = (0.62, 0.80, 0.94)
    z = _mix3(z_night, z_dusk, z_day, duskw, dayw)
    hz = _mix3(h_night, h_dusk, h_day, duskw, dayw)
    return z, hz


def build_sky(t, h, w):
    z, hor = sky_palette(t)
    yy = np.linspace(0.0, 1.0, h, dtype=np.float32)
    f = (yy ** 1.6).reshape(h, 1)
    img = np.zeros((h, w, 3), dtype=np.float32)
    for i in range(3):
        img[:, :, i] = z[i] * (1.0 - f) + hor[i] * f
    elev = math.sin((t % 24.0 - 6.0) / 12.0 * math.pi)
    nightw = clamp((-elev - 0.05) / 0.4, 0.0, 1.0)
    if nightw > 0.01:
        rng = random.Random(1234)
        ns = int(h * w * 0.004)
        for _ in range(ns):
            x = rng.randint(0, w - 1)
            y = rng.randint(0, int(h * 0.62))
            b = rng.random() * nightw
            img[y, x, :] += b
    return np.clip(img, 0.0, 1.0)


# --------------------------------------------------------------------------
# Part geometry (local-space faces, consistent-ish winding)
# --------------------------------------------------------------------------


def block_faces(hx, hy, hz):
    def c(sx, sy, sz):
        return (sx * hx, sy * hy, sz * hz)

    return [
        [c(1, 1, 1), c(1, 1, -1), c(1, -1, -1), c(1, -1, 1)],       # +X
        [c(-1, 1, 1), c(-1, -1, 1), c(-1, -1, -1), c(-1, 1, -1)],   # -X
        [c(1, 1, 1), c(-1, 1, 1), c(-1, 1, -1), c(1, 1, -1)],       # +Y
        [c(1, -1, 1), c(1, -1, -1), c(-1, -1, -1), c(-1, -1, 1)],   # -Y
        [c(1, 1, 1), c(1, -1, 1), c(-1, -1, 1), c(-1, 1, 1)],       # +Z (local)
        [c(1, 1, -1), c(-1, 1, -1), c(-1, -1, -1), c(1, -1, -1)],   # -Z
    ]


def cylinder_faces(hx, hy, hz):
    r = min(hy, hz)
    n = 12
    verts = []
    for sx in (-1, 1):
        for i in range(n):
            a = 2.0 * math.pi * i / n
            verts.append((sx * hx, r * math.cos(a), r * math.sin(a)))
    faces = []
    faces.append([verts[i] for i in range(n)])                 # cap -X
    faces.append([verts[n + i] for i in reversed(range(n))])   # cap +X
    for i in range(n):
        j = (i + 1) % n
        faces.append([verts[i], verts[j], verts[n + j], verts[n + i]])
    return faces


def wedge_faces(hx, hy, hz):
    v = [
        (-hx, -hy, -hz),
        (hx, -hy, -hz),
        (-hx, -hy, hz),
        (-hx, hy, -hz),
        (hx, hy, -hz),
        (-hx, hy, hz),
    ]
    return [
        [v[0], v[1], v[2]],  # bottom (y-)
        [v[3], v[5], v[4]],  # top (y+)
        [v[0], v[3], v[4], v[1]],  # back (z-)
        [v[0], v[2], v[5], v[3]],  # left (x-)
        [v[1], v[4], v[5], v[2]],  # slope
    ]


def cornerwedge_faces(hx, hy, hz):
    v = [
        (-hx, -hy, -hz),
        (hx, -hy, -hz),
        (-hx, hy, -hz),
        (-hx, -hy, hz),
    ]
    return [
        [v[0], v[1], v[2]],  # back (z-)
        [v[0], v[3], v[1]],  # bottom (y-)
        [v[0], v[2], v[3]],  # left (x-)
        [v[1], v[3], v[2]],  # slope
    ]


def shape_local_faces(shape, size):
    hx, hy, hz = size[0] / 2.0, size[1] / 2.0, size[2] / 2.0
    s = (shape or "Block").lower()
    if s == "block":
        return block_faces(hx, hy, hz)
    if s == "cylinder":
        return cylinder_faces(hx, hy, hz)
    if s == "wedge":
        return wedge_faces(hx, hy, hz)
    if s in ("cornerwedge", "corner_wedge"):
        return cornerwedge_faces(hx, hy, hz)
    return None  # ball / sphere handled separately


HIGHLIGHT_COLORS = {
    "red": (1.0, 0.2, 0.2),
    "green": (0.2, 1.0, 0.2),
    "blue": (0.3, 0.6, 1.0),
    "yellow": (1.0, 0.9, 0.2),
    "orange": (1.0, 0.6, 0.1),
    "cyan": (0.2, 0.9, 0.9),
    "white": (1.0, 1.0, 1.0),
    "magenta": (1.0, 0.3, 1.0),
}


def highlight_rgb(h):
    if h is None:
        return None
    if isinstance(h, (list, tuple)) and len(h) >= 3:
        return (float(h[0]), float(h[1]), float(h[2]))
    if isinstance(h, str):
        return HIGHLIGHT_COLORS.get(h.lower(), (1.0, 0.9, 0.2))
    return (1.0, 0.9, 0.2)


# --------------------------------------------------------------------------
# Renderer
# --------------------------------------------------------------------------


class Renderer:
    def __init__(self, snap, width=None, height=None, debug_ui=False, no_telemetry=False):
        self.snap = snap
        vp = (snap.get("meta") or {}).get("viewport", [1280, 720])
        self.width = int(width or vp[0])
        self.height = int(height or vp[1])
        self.debug_ui = debug_ui
        self.no_telemetry = no_telemetry

        cam = snap["camera"]
        self.cpos = tuple(float(x) for x in cam["pos"])
        self.right = tuple(float(x) for x in cam["right"])
        self.up = tuple(float(x) for x in cam["up"])
        self.look = tuple(float(x) for x in cam["look"])
        self.fov = float(cam.get("fov", 70.0))

        self.aspect = self.width / max(1, self.height)
        self.tanHalfV = math.tan(math.radians(self.fov) / 2.0)
        self.tanHalfH = self.tanHalfV * self.aspect
        self.secH = math.hypot(1.0, self.tanHalfH)
        self.secV = math.hypot(1.0, self.tanHalfV)
        self.scale = self.height / (2.0 * self.tanHalfV)

        light = snap.get("lighting") or {}
        self.clock = float(light.get("clockTime", 14.0))
        self.ambient = tuple(float(x) for x in light.get("ambient", [0.4, 0.4, 0.45]))
        self.brightness = float(light.get("brightness", 2.5))
        self.fog_color = tuple(float(x) for x in light.get("fogColor", [0.75, 0.82, 0.9]))
        self.fog_start = float(light.get("fogStart", 0.0))
        self.fog_end = float(light.get("fogEnd", 100000.0))

        self.sun = sun_direction(self.clock)
        self.sun_color = sun_color(self.clock)

    # -- projection --------------------------------------------------------

    def camspace(self, p):
        dx = p[0] - self.cpos[0]
        dy = p[1] - self.cpos[1]
        dz = p[2] - self.cpos[2]
        cx = dx * self.right[0] + dy * self.right[1] + dz * self.right[2]
        cy = dx * self.up[0] + dy * self.up[1] + dz * self.up[2]
        depth = dx * self.look[0] + dy * self.look[1] + dz * self.look[2]
        return (cx, cy, depth)

    def project(self, p):
        cx, cy, depth = self.camspace(p)
        if depth < NEAR:
            return None
        return self._project_cs((cx, cy, depth))

    def project_raw(self, p):
        cx, cy, depth = self.camspace(p)
        if depth < NEAR:
            return None
        nx = cx / (depth * self.tanHalfV * self.aspect)
        ny = cy / (depth * self.tanHalfV)
        return ((nx * 0.5 + 0.5) * self.width, (0.5 - ny * 0.5) * self.height, depth)

    def _project_cs(self, cs):
        cx, cy, depth = cs
        nx = cx / (depth * self.tanHalfV * self.aspect)
        ny = cy / (depth * self.tanHalfV)
        px = (nx * 0.5 + 0.5) * self.width
        py = (0.5 - ny * 0.5) * self.height
        LIM = 1e6
        px = max(-LIM, min(LIM, px))
        py = max(-LIM, min(LIM, py))
        return (px, py, depth)

    def clip_near(self, poly):
        out = []
        n = len(poly)
        for i in range(n):
            a = poly[i]
            b = poly[(i + 1) % n]
            a_in = a[2] >= NEAR
            b_in = b[2] >= NEAR
            if a_in:
                out.append(a)
            if a_in != b_in:
                t = (NEAR - a[2]) / (b[2] - a[2])
                out.append((
                    a[0] + t * (b[0] - a[0]),
                    a[1] + t * (b[1] - a[1]),
                    NEAR,
                ))
        return out

    def clip_segment(self, a, b):
        ca = self.camspace(a)
        cb = self.camspace(b)
        da, db = ca[2], cb[2]
        if da < NEAR and db < NEAR:
            return None
        if da < NEAR or db < NEAR:
            t = (NEAR - da) / (db - da)
            c = (ca[0] + t * (cb[0] - ca[0]), ca[1] + t * (cb[1] - ca[1]), NEAR)
            if da < NEAR:
                ca = c
            else:
                cb = c
        return ca, cb

    def local_to_world(self, pos, right, up, look, lp):
        return (
            pos[0] + right[0] * lp[0] + up[0] * lp[1] - look[0] * lp[2],
            pos[1] + right[1] * lp[0] + up[1] * lp[1] - look[1] * lp[2],
            pos[2] + right[2] * lp[0] + up[2] * lp[1] - look[2] * lp[2],
        )

    def fog_factor(self, depth):
        if self.fog_end <= self.fog_start:
            return 0.0
        return clamp((depth - self.fog_start) / (self.fog_end - self.fog_start), 0.0, 1.0)

    def lit_color(self, base01, n, material):
        amb = self.ambient
        diffuse = max(0.0, n[0] * self.sun[0] + n[1] * self.sun[1] + n[2] * self.sun[2])
        if "Neon" in material or "Glow" in material:
            light = (1.0, 1.0, 1.0)
        else:
            light = (
                amb[0] + self.sun_color[0] * diffuse,
                amb[1] + self.sun_color[1] * diffuse,
                amb[2] + self.sun_color[2] * diffuse,
            )
        b = self.brightness
        out = []
        for i in range(3):
            x = base01[i] * light[i] * b
            out.append(1.0 - math.exp(-x))  # soft tonemap
        return tuple(out)

    def horizon_row(self):
        hx, hz = self.look[0], self.look[2]
        hmag = math.hypot(hx, hz)
        if hmag < 1e-6:
            return float(self.height * 2.0) if self.look[1] > 0 else float(-self.height)
        hx /= hmag
        hz /= hmag
        cy = hx * self.up[0] + hz * self.up[2]
        depth = max(hx * self.look[0] + hz * self.look[2], 1e-5)
        ny = cy / (depth * self.tanHalfV)
        return (0.5 - ny * 0.5) * self.height

    # -- top level ---------------------------------------------------------

    def render(self):
        self.opaque_edges = []
        self.trans_faces = []
        self.billboards = []
        canvas = Image.new("RGBA", (self.width, self.height), (0, 0, 0, 255))
        self.draw_sky(canvas)
        self.rgba = np.array(canvas, dtype=np.uint8)
        self.rgba[:, :, 3] = 255
        self.zbuf = np.zeros((self.height, self.width), dtype=np.float32)
        self._xs = np.arange(self.width, dtype=np.float64) + 0.5
        self._ys = np.arange(self.height, dtype=np.float64) + 0.5
        self.draw_parts()
        self._draw_opaque_edges()
        self.on_top = []
        self.draw_fx()
        for _, kind, payload in sorted(self.trans_faces, key=lambda t: -t[0]):
            if kind == "poly":
                self._raster_poly_alpha(*payload)
            elif kind == "ball":
                self._raster_ball(*payload, is_opaque=False)
            elif kind == "beam":
                self._raster_beam(*payload)
            elif kind == "particles":
                self._raster_particles(*payload)
            elif kind == "surface":
                self._raster_surface(*payload)
        for _, payload in sorted(self.on_top, key=lambda t: -t[0]):
            self._raster_surface(*payload)
        canvas = self.draw_sorted(Image.fromarray(self.rgba, "RGBA"), self.billboards)
        canvas = self.draw_gui(canvas)
        if not self.no_telemetry:
            canvas = self.draw_telemetry(canvas)
        return canvas

    @staticmethod
    def draw_sorted(canvas, items):
        for _, fn in sorted(items, key=lambda t: -t[0]):
            canvas = fn(canvas)
        return canvas

    # -- sky / ground ------------------------------------------------------

    def draw_sky(self, canvas):
        sky = build_sky(self.clock, self.height, self.width)
        img = Image.fromarray((sky * 255.0).astype(np.uint8), "RGB").convert("RGBA")
        canvas.paste(img, (0, 0))
        hor = self.horizon_row()
        if hor < self.height:
            self.fill_ground(canvas, hor)

    def fill_ground(self, canvas, horizon_row):
        top = int(max(0, horizon_row))
        h = self.height
        if top >= h:
            return
        _, hor_col = sky_palette(self.clock)
        ground = (0.32, 0.34, 0.37)
        d = ImageDraw.Draw(canvas)
        d.rectangle([0, top, self.width, h], fill=c255(ground))
        band = 26
        for i in range(band):
            y = top + i
            if y >= h:
                break
            f = 1.0 - i / band
            d.line([(0, y), (self.width, y)], fill=c255(mix3(ground, hor_col, f)), width=1)
        # ground grid on y=0 plane
        extent = 60
        step = 2
        for x in range(-extent, extent + 1, step):
            self._grid_line(d, (x, 0.0, -extent), (x, 0.0, extent))
        for z in range(-extent, extent + 1, step):
            self._grid_line(d, (-extent, 0.0, z), (extent, 0.0, z))

    def _grid_line(self, d, a, b):
        seg = self.clip_segment(a, b)
        if seg is None:
            return
        ca, cb = seg
        pa = self._project_cs(ca)
        pb = self._project_cs(cb)
        depth = (ca[2] + cb[2]) / 2.0
        fogf = self.fog_factor(depth)
        alpha = int((1.0 - fogf) * 140.0)
        if alpha <= 2:
            return
        col = (102, 108, 112, alpha)
        d.line([(pa[0], pa[1]), (pb[0], pb[1])], fill=col, width=1)

    # -- parts -------------------------------------------------------------

    def draw_parts(self):
        for part in _as_list(self.snap.get("parts")):
            self.add_part(part)

    def add_part(self, part):
        shape = part.get("shape", "Block")
        pos = tuple(float(x) for x in part["pos"])
        size = tuple(float(x) for x in part.get("size", [1, 1, 1]))
        cx, cy, cz = self.camspace(pos)
        rad = 0.5 * math.hypot(*size)
        if (cz + rad < NEAR
                or abs(cx) > cz * self.tanHalfH + rad * self.secH
                or abs(cy) > cz * self.tanHalfV + rad * self.secV):
            return
        right = tuple(float(x) for x in part.get("right", [1, 0, 0]))
        up = tuple(float(x) for x in part.get("up", [0, 1, 0]))
        look = tuple(float(x) for x in part.get("look", [0, 0, -1]))
        color = tuple(float(x) for x in part.get("color", [0.8, 0.8, 0.8]))
        transparency = float(part.get("transparency", 0.0))
        alpha = int(round((1.0 - transparency) * 255.0))
        if alpha <= 0:
            return
        material = part.get("material", "") or ""
        hl = highlight_rgb(part.get("highlight"))

        if (shape or "").lower() in ("ball", "sphere"):
            self.add_ball(pos, size, color, alpha, hl)
            return

        local_faces = shape_local_faces(shape, size)
        if not local_faces:
            self.add_ball(pos, size, color, alpha, hl)
            return

        for lf in local_faces:
            world = [self.local_to_world(pos, right, up, look, lp) for lp in lf]
            n = self._face_normal(world, pos)
            if n is None:
                continue
            # backface cull (n is outward normal; front faces have n·v < 0)
            vx = world[0][0] - self.cpos[0]
            vy = world[0][1] - self.cpos[1]
            vz = world[0][2] - self.cpos[2]
            if n[0] * vx + n[1] * vy + n[2] * vz >= 0:
                continue
            cspoly = [self.camspace(wp) for wp in world]
            clipped = self.clip_near(cspoly)
            if len(clipped) < 3:
                continue
            verts = []
            for c in clipped:
                p = self._project_cs(c)
                verts.append((p[0], p[1], 1.0 / c[2]))
            # A pixel's screen footprint extends from its index to the next index.
            if (max(v[0] for v in verts) < 0 or min(v[0] for v in verts) >= self.width
                    or max(v[1] for v in verts) < 0 or min(v[1] for v in verts) >= self.height):
                continue
            base_lit = self.lit_color(color, n, material)
            if hl is not None:
                base_lit = mix3(base_lit, hl, 0.45)
            depth = sum(c[2] for c in clipped) / len(clipped)
            fogf = self.fog_factor(depth)
            tlit = mix3(base_lit, self.fog_color, fogf)
            col = c255(tlit)
            outline = c255(hl) if hl is not None else (int(col[0] * 0.35), int(col[1] * 0.35), int(col[2] * 0.35))

            if alpha >= 255:
                slope = self._face_slope(verts)
                v0 = verts[0]
                for i in range(1, len(verts) - 1):
                    self._raster_tri_opaque(v0, verts[i], verts[i + 1], col)
                m = len(verts)
                for k in range(m):
                    self.opaque_edges.append((verts[k], verts[(k + 1) % m], outline, slope))
            else:
                self.trans_faces.append((depth, "poly", (verts, col, alpha, outline, self._face_slope(verts))))

    @staticmethod
    def _face_slope(verts):
        v0 = verts[0]
        min_w = v0[2]
        max_w = v0[2]
        best_area = 0.0
        best_tri = None
        for i in range(1, len(verts)):
            w = verts[i][2]
            if w < min_w:
                min_w = w
            elif w > max_w:
                max_w = w
        for i in range(1, len(verts) - 1):
            v1, v2 = verts[i], verts[i + 1]
            area = (v1[0] - v0[0]) * (v2[1] - v0[1]) - (v1[1] - v0[1]) * (v2[0] - v0[0])
            if abs(area) > abs(best_area):
                best_area = area
                best_tri = (v0, v1, v2)
        if best_tri is None or abs(best_area) < 1e-4:
            return (0.0, 0.0, min_w, max_w)
        a, b, c = best_tri
        dx1, dy1, dw1 = b[0] - a[0], b[1] - a[1], b[2] - a[2]
        dx2, dy2, dw2 = c[0] - a[0], c[1] - a[1], c[2] - a[2]
        dw_dx = (dw1 * dy2 - dy1 * dw2) / best_area
        dw_dy = (dx1 * dw2 - dw1 * dx2) / best_area
        return (dw_dx, dw_dy, min_w, max_w)

    def _face_normal(self, world, center):
        a, b, c = world[0], world[1], world[2]
        u = (b[0] - a[0], b[1] - a[1], b[2] - a[2])
        v = (c[0] - a[0], c[1] - a[1], c[2] - a[2])
        n = (u[1] * v[2] - u[2] * v[1],
             u[2] * v[0] - u[0] * v[2],
             u[0] * v[1] - u[1] * v[0])
        nl = math.sqrt(n[0] ** 2 + n[1] ** 2 + n[2] ** 2)
        if nl < 1e-9:
            return None
        n = (n[0] / nl, n[1] / nl, n[2] / nl)
        if (n[0] * (a[0] - center[0]) + n[1] * (a[1] - center[1]) + n[2] * (a[2] - center[2])) < 0:
            n = (-n[0], -n[1], -n[2])
        return n

    def _clip_line_2d(self, x0, y0, w0, x1, y1, w1):
        dx = x1 - x0
        dy = y1 - y0
        t0, t1 = 0.0, 1.0
        xmax = float(self.width - 1)
        ymax = float(self.height - 1)
        for p, q in ((-dx, x0), (dx, xmax - x0), (-dy, y0), (dy, ymax - y0)):
            if abs(p) < 1e-9:
                if q < 0.0:
                    return None
            else:
                r = q / p
                if p < 0.0:
                    if r > t1:
                        return None
                    if r > t0:
                        t0 = r
                else:
                    if r < t0:
                        return None
                    if r < t1:
                        t1 = r
        return (
            x0 + t0 * dx, y0 + t0 * dy, w0 + t0 * (w1 - w0),
            x0 + t1 * dx, y0 + t1 * dy, w0 + t1 * (w1 - w0),
        )

    def _raster_tri_opaque(self, v0, v1, v2, col):
        x0, y0, w0 = v0
        x1, y1, w1 = v1
        x2, y2, w2 = v2
        area = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0)
        if area < 0.0:
            x1, y1, w1, x2, y2, w2 = x2, y2, w2, x1, y1, w1
            area = -area
        if area < 1e-4:
            return
        minx = max(0, int(math.floor(min(x0, x1, x2))))
        maxx = min(self.width - 1, int(math.ceil(max(x0, x1, x2))))
        miny = max(0, int(math.floor(min(y0, y1, y2))))
        maxy = min(self.height - 1, int(math.ceil(max(y0, y1, y2))))
        if minx > maxx or miny > maxy:
            return
        xs = self._xs[minx:maxx + 1][None, :]
        ys = self._ys[miny:maxy + 1][:, None]
        e0 = (x2 - x1) * (ys - y1) - (y2 - y1) * (xs - x1)
        e1 = (x0 - x2) * (ys - y2) - (y0 - y2) * (xs - x2)
        e2 = (x1 - x0) * (ys - y0) - (y1 - y0) * (xs - x0)
        mask = (e0 >= 0.0) & (e1 >= 0.0) & (e2 >= 0.0)
        if not mask.any():
            return
        invz = ((e0 * w0 + e1 * w1 + e2 * w2) * (1.0 / area)).astype(np.float32)
        subz = self.zbuf[miny:maxy + 1, minx:maxx + 1]
        vis = mask & (invz > subz)
        if vis.any():
            subz[vis] = invz[vis]
            self.rgba[miny:maxy + 1, minx:maxx + 1][vis] = (col[0], col[1], col[2], 255)

    def _edge_pixels_visible(self, va, vb, slope):
        seg = self._clip_line_2d(va[0], va[1], va[2], vb[0], vb[1], vb[2])
        if seg is None:
            return None
        xa, ya, wa, xb, yb, wb = seg
        steps = max(1, int(math.ceil(max(abs(xb - xa), abs(yb - ya)) * 1.5)))
        t = np.linspace(0.0, 1.0, steps + 1, dtype=np.float64)
        ex = xa + (xb - xa) * t
        ey = ya + (yb - ya) * t
        ew = wa + (wb - wa) * t
        px = np.clip(ex.astype(np.int32), 0, self.width - 1)
        py = np.clip(ey.astype(np.int32), 0, self.height - 1)
        dw_dx, dw_dy, min_w, max_w = slope
        cx = px.astype(np.float64) + 0.5
        cy = py.astype(np.float64) + 0.5
        iw_c = np.minimum(max_w, np.maximum(min_w, ew + dw_dx * (cx - ex) + dw_dy * (cy - ey))).astype(np.float32)
        evis = (iw_c * np.float32(1.00005) + np.float32(1e-9)) >= self.zbuf[py, px]
        if not evis.any():
            return None
        return px[evis], py[evis]

    def _draw_opaque_edges(self):
        rgba = self.rgba
        for v0, v1, outline, slope in self.opaque_edges:
            pts = self._edge_pixels_visible(v0, v1, slope)
            if pts is not None:
                pxv, pyv = pts
                rgba[pyv, pxv] = (outline[0], outline[1], outline[2], 255)

    def _raster_poly_alpha(self, verts, col, alpha, outline, slope=None):
        if len(verts) < 3 or alpha <= 0:
            return
        if slope is None:
            slope = self._face_slope(verts)
        minx = max(0, int(math.floor(min(v[0] for v in verts))))
        maxx = min(self.width - 1, int(math.ceil(max(v[0] for v in verts))))
        miny = max(0, int(math.floor(min(v[1] for v in verts))))
        maxy = min(self.height - 1, int(math.ceil(max(v[1] for v in verts))))
        if minx > maxx or miny > maxy:
            return
        bw = maxx - minx + 1
        bh = maxy - miny + 1
        hit = np.zeros((bh, bw), dtype=bool)
        invz_map = np.zeros((bh, bw), dtype=np.float32)
        xs = self._xs[minx:maxx + 1][None, :]
        ys = self._ys[miny:maxy + 1][:, None]
        v0 = verts[0]
        for i in range(1, len(verts) - 1):
            x0, y0, w0 = v0
            x1, y1, w1 = verts[i]
            x2, y2, w2 = verts[i + 1]
            area = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0)
            if area < 0.0:
                x1, y1, w1, x2, y2, w2 = x2, y2, w2, x1, y1, w1
                area = -area
            if area < 1e-4:
                continue
            e0 = (x2 - x1) * (ys - y1) - (y2 - y1) * (xs - x1)
            e1 = (x0 - x2) * (ys - y2) - (y0 - y2) * (xs - x2)
            e2 = (x1 - x0) * (ys - y0) - (y1 - y0) * (xs - x0)
            tmask = (e0 >= 0.0) & (e1 >= 0.0) & (e2 >= 0.0)
            if tmask.any():
                tinvz = ((e0 * w0 + e1 * w1 + e2 * w2) * (1.0 / area)).astype(np.float32)
                hit |= tmask
                invz_map[tmask] = tinvz[tmask]
        vis = hit & (invz_map > self.zbuf[miny:maxy + 1, minx:maxx + 1])
        sub_rgb = self.rgba[miny:maxy + 1, minx:maxx + 1, :3]
        if outline is not None:
            rim = np.zeros_like(vis)
            m = len(verts)
            for k in range(m):
                pts = self._edge_pixels_visible(verts[k], verts[(k + 1) % m], slope)
                if pts is not None:
                    pxv, pyv = pts
                    rim[pyv - miny, pxv - minx] = True
            vis &= ~rim
            self._blend_rgb(sub_rgb, rim, outline, alpha)
        self._blend_rgb(sub_rgb, vis, col, alpha)

    @staticmethod
    def _blend_rgb(rgb, mask, color, alpha):
        a = alpha / 255.0
        dst = rgb[mask].astype(np.float32)
        src = np.asarray(color, dtype=np.float32)
        rgb[mask] = np.clip(dst * (1.0 - a) + src * a + 0.5, 0, 255).astype(np.uint8)

    def _raster_ball(self, px, py, r, depth, radius, col, alpha, outline, spec, offx, offy, is_opaque):
        minx = max(0, int(math.floor(px - r - 1.0)))
        maxx = min(self.width - 1, int(math.ceil(px + r + 1.0)))
        miny = max(0, int(math.floor(py - r - 1.0)))
        maxy = min(self.height - 1, int(math.ceil(py + r + 1.0)))
        if minx > maxx or miny > maxy:
            return
        dx = self._xs[minx:maxx + 1][None, :] - px
        dy = self._ys[miny:maxy + 1][:, None] - py
        r2 = dx * dx + dy * dy
        inside = r2 <= (r * r)
        if not inside.any():
            return
        dz_norm = np.sqrt(np.maximum(0.0, 1.0 - r2 / max(r * r, 1e-6)))
        invz = (1.0 / np.maximum(NEAR, depth - radius * dz_norm)).astype(np.float32)
        subz = self.zbuf[miny:maxy + 1, minx:maxx + 1]
        vis = inside & (invz > subz)
        if not vis.any():
            return
        sr = r * 0.5
        smask = vis & (((dx - offx) ** 2 + (dy - offy) ** 2) <= (sr * sr))
        rmask = vis & (r2 >= max(0.0, r - 1.0) ** 2) if r >= 2.2 else None
        if is_opaque:
            subz[vis] = invz[vis]
            sub = self.rgba[miny:maxy + 1, minx:maxx + 1]
            sub[vis] = (col[0], col[1], col[2], 255)
            if smask.any():
                sub[smask] = (spec[0], spec[1], spec[2], 255)
            if rmask is not None and rmask.any():
                sub[rmask] = (outline[0], outline[1], outline[2], 255)
        else:
            sub_rgb = self.rgba[miny:maxy + 1, minx:maxx + 1, :3]
            src = np.empty((np.count_nonzero(vis), 3), dtype=np.uint8)
            src[:] = col
            src[smask[vis]] = spec
            if rmask is not None:
                src[rmask[vis]] = outline
            self._blend_rgb(sub_rgb, vis, src, alpha)

    def add_ball(self, pos, size, color, alpha, hl):
        if alpha <= 0:
            return
        radius = max(size) / 2.0
        pc = self.project(pos)
        if pc is None:
            return
        px, py, depth = pc
        r = radius * self.scale / depth
        if r < 0.6:
            return
        n_cam = (self.cpos[0] - pos[0], self.cpos[1] - pos[1], self.cpos[2] - pos[2])
        nl = math.sqrt(n_cam[0] ** 2 + n_cam[1] ** 2 + n_cam[2] ** 2)
        if nl > 0:
            n_cam = (n_cam[0] / nl, n_cam[1] / nl, n_cam[2] / nl)
        lit = self.lit_color(color, n_cam, "")
        if hl is not None:
            lit = mix3(lit, hl, 0.45)
        fogf = self.fog_factor(depth)
        lit = mix3(lit, self.fog_color, fogf)
        col = c255(lit)
        outline = (int(col[0] * 0.35), int(col[1] * 0.35), int(col[2] * 0.35))
        if hl is not None:
            outline = c255(hl)
        # spec highlight offset toward sun (screen-space)
        sx = self.sun[0] * self.right[0] + self.sun[1] * self.right[1] + self.sun[2] * self.right[2]
        sy = self.sun[0] * self.up[0] + self.sun[1] * self.up[1] + self.sun[2] * self.up[2]
        sl = math.sqrt(sx * sx + sy * sy)
        offx = 0.0
        offy = 0.0
        if sl > 1e-6:
            offx = sx / sl * r * 0.35
            offy = -sy / sl * r * 0.35
        spec = c255(mix3((col[0] / 255.0, col[1] / 255.0, col[2] / 255.0), (1, 1, 1), 0.55))
        if alpha >= 255:
            self._raster_ball(px, py, r, depth, radius, col, alpha, outline, spec, offx, offy, True)
        else:
            self.trans_faces.append((depth, "ball", (px, py, r, depth, radius, col, alpha, outline, spec, offx, offy)))

    # -- FX ----------------------------------------------------------------

    def draw_fx(self):
        fx = self.snap.get("fx") or {}
        for sg in _as_list(fx.get("surfaceGuis")):
            self.add_surface_gui(sg)
        for beam in _as_list(fx.get("beams")):
            self.add_beam(beam)
        for i, p in enumerate(_as_list(fx.get("particles"))):
            self.add_particles(p, i)
        for bb in _as_list(fx.get("billboards")):
            self.add_billboard(bb)

    def add_surface_gui(self, sg):
        """Textured world quad. Depth-sorted with transparent geometry unless alwaysOnTop."""
        corners = [np.array(c, dtype=np.float64) for c in sg["corners"]]
        tl, tr, _, bl = corners
        on_top = bool(sg.get("alwaysOnTop"))
        normal = np.cross(bl - tl, tr - tl)
        if not on_top and float(np.dot(normal, tl - np.array(self.cpos))) >= 0:
            return
        pts = [self.project_raw(tuple(c)) for c in corners]
        if any(p is None for p in pts):
            return  # shortcut: a quad crossing the near plane is skipped, not clipped
        cw, ch = [float(v) for v in sg.get("canvasSize", [800, 600])]
        items = _as_list(sg.get("items"))
        if cw <= 0 or ch <= 0 or not items:
            return
        k = min(1.0, 1024.0 / max(cw, ch))
        tex = Image.new("RGBA", (max(1, int(round(cw * k))), max(1, int(round(ch * k)))), (0, 0, 0, 0))
        for item in items:
            g = dict(item)
            g["rect"] = [v * k for v in item["rect"]]
            if item.get("clip"):
                g["clip"] = [v * k for v in item["clip"]]
            for key in ("cornerRadius", "strokeThickness", "textSize"):
                g[key] = float(item.get(key, 0)) * k
            tex = self.draw_gui_item(tex, g)
        z_off = float(sg.get("zOffset", 0.0))
        avg_depth = sum(p[2] for p in pts) / 4.0
        payload = (pts, np.array(tex), on_top)
        if on_top:
            self.on_top.append((avg_depth - z_off * 1e-3, payload))
        else:
            self.trans_faces.append((avg_depth - 1e-4 - z_off * 1e-3, "surface", payload))

    def _raster_surface(self, pts, tex, on_top):
        minx = max(0, int(math.floor(min(p[0] for p in pts))))
        maxx = min(self.width - 1, int(math.ceil(max(p[0] for p in pts))))
        miny = max(0, int(math.floor(min(p[1] for p in pts))))
        maxy = min(self.height - 1, int(math.ceil(max(p[1] for p in pts))))
        if minx > maxx or miny > maxy:
            return
        # Homography screen -> (u, v), with tl as origin so the denominator is 1 there.
        ox, oy = pts[0][0], pts[0][1]
        rows, rhs = [], []
        for (sx, sy, _), (u, v) in zip(pts, ((0, 0), (1, 0), (1, 1), (0, 1))):
            x, y = sx - ox, sy - oy
            rows.append([x, y, 1, 0, 0, 0, -u * x, -u * y])
            rows.append([0, 0, 0, x, y, 1, -v * x, -v * y])
            rhs.extend([u, v])
        try:
            h = np.linalg.solve(np.array(rows, dtype=np.float64), np.array(rhs, dtype=np.float64))
        except np.linalg.LinAlgError:
            return  # edge-on
        # 1/z is affine in screen space across a planar quad.
        plane = np.linalg.lstsq(
            np.array([[p[0] - ox, p[1] - oy, 1.0] for p in pts]),
            np.array([1.0 / p[2] for p in pts]),
            rcond=None,
        )[0]
        xs = self._xs[minx:maxx + 1][None, :] - ox
        ys = self._ys[miny:maxy + 1][:, None] - oy
        den = h[6] * xs + h[7] * ys + 1.0
        safe = np.where(den > 1e-9, den, 1.0)
        u = (h[0] * xs + h[1] * ys + h[2]) / safe
        v = (h[3] * xs + h[4] * ys + h[5]) / safe
        mask = (den > 1e-9) & (u >= 0) & (u <= 1) & (v >= 0) & (v <= 1)
        invz = (plane[0] * xs + plane[1] * ys + plane[2]).astype(np.float32)
        subz = self.zbuf[miny:maxy + 1, minx:maxx + 1]
        if not on_top:
            mask &= invz * np.float32(1.001) >= subz
        if not mask.any():
            return
        th, tw = tex.shape[:2]
        texels = tex[
            np.clip((v[mask] * th).astype(np.int64), 0, th - 1),
            np.clip((u[mask] * tw).astype(np.int64), 0, tw - 1),
        ]
        a = texels[:, 3:4].astype(np.float32) / 255.0
        rgb = self.rgba[miny:maxy + 1, minx:maxx + 1, :3]
        rgb[mask] = (rgb[mask] * (1.0 - a) + texels[:, :3] * a + 0.5).astype(np.uint8)
        if not on_top:
            # Opaque texels occupy depth so a transparent adornee face does not tint them.
            solid = np.zeros_like(mask)
            solid[mask] = texels[:, 3] == 255
            subz[solid] = invz[solid] * np.float32(1.001)

    def add_beam(self, beam):
        a = tuple(float(x) for x in beam["from"])
        b = tuple(float(x) for x in beam["to"])
        width = float(beam.get("width", 1.0))
        color = tuple(float(x) for x in beam.get("color", [1, 1, 1]))
        alpha = int(round(clamp(1.0 - float(beam.get("transparency", 0.0))) * 255.0))
        if alpha <= 0:
            return
        seg = self.clip_segment(a, b)
        if seg is None:
            return
        ca, cb = seg
        pa = self._project_cs(ca)
        pb = self._project_cs(cb)
        depth = min(ca[2], cb[2])
        wpx = max(1.0, width * self.scale / depth)
        fogf = self.fog_factor(depth)
        col = c255(mix3(color, self.fog_color, fogf))
        core = c255(mix3((col[0] / 255.0, col[1] / 255.0, col[2] / 255.0), (1, 1, 1), 0.5))
        self.trans_faces.append(((ca[2] + cb[2]) / 2, "beam", (pa, pb, wpx, col, core, alpha)))

    def _raster_beam(self, pa, pb, width, col, core, alpha):
        ax, ay, az = pa
        bx, by, bz = pb
        radius = width / 2
        x0 = max(0, math.floor(min(ax, bx) - radius))
        x1 = min(self.width, math.ceil(max(ax, bx) + radius))
        y0 = max(0, math.floor(min(ay, by) - radius))
        y1 = min(self.height, math.ceil(max(ay, by) + radius))
        if x0 >= x1 or y0 >= y1:
            return
        dx, dy = bx - ax, by - ay
        xs = self._xs[x0:x1][None, :] - ax
        ys = self._ys[y0:y1][:, None] - ay
        length_sq = dx * dx + dy * dy
        t = np.clip((xs * dx + ys * dy) / length_sq, 0.0, 1.0) if length_sq else float(bz < az)
        dist_sq = (xs - t * dx) ** 2 + (ys - t * dy) ** 2
        invz = np.float32((1 - t) / az + t / bz)
        visible = (dist_sq <= radius * radius) & (invz > self.zbuf[y0:y1, x0:x1])
        center = dist_sq <= max(0.5, width / 4) ** 2
        rgb = self.rgba[y0:y1, x0:x1, :3]
        self._blend_rgb(rgb, visible & ~center, col, alpha)
        self._blend_rgb(rgb, visible & center, core, alpha)

    def add_particles(self, p, idx):
        pos = tuple(float(x) for x in p["pos"])
        radius = float(p.get("radius", 1.5))
        color = tuple(float(x) for x in p.get("color", [1, 1, 1]))
        alpha = int(round(clamp(1.0 - float(p.get("transparency", 0.0))) * 255.0))
        count = int(p.get("count", 12))
        if alpha <= 0 or count <= 0:
            return
        pc = self.project(pos)
        if pc is None:
            return
        px, py, depth = pc
        r = max(1.0, radius * self.scale / depth)
        fogf = self.fog_factor(depth)
        col = c255(mix3(color, self.fog_color, fogf))
        rng = random.Random(f"p{idx}:{pos[0]:.4f},{pos[1]:.4f},{pos[2]:.4f}")
        dots = []
        for _ in range(count):
            ang = rng.random() * 2.0 * math.pi
            rad = math.sqrt(rng.random()) * r
            x = px + math.cos(ang) * rad
            y = py + math.sin(ang) * rad
            dots.append((x, y, max(1.0, r * 0.16 * (0.5 + rng.random()))))
        self.trans_faces.append((depth, "particles", (dots, np.float32(1 / depth), col, alpha)))

    def _raster_particles(self, dots, invz, col, alpha):
        x0 = max(0, math.floor(min(x - r for x, _, r in dots)))
        x1 = min(self.width, math.ceil(max(x + r for x, _, r in dots)))
        y0 = max(0, math.floor(min(y - r for _, y, r in dots)))
        y1 = min(self.height, math.ceil(max(y + r for _, y, r in dots)))
        if x0 >= x1 or y0 >= y1:
            return
        hit = np.zeros((y1 - y0, x1 - x0), dtype=bool)
        for x, y, r in dots:
            left = max(x0, math.floor(x - r))
            right = min(x1, math.ceil(x + r))
            top = max(y0, math.floor(y - r))
            bottom = min(y1, math.ceil(y + r))
            if left >= right or top >= bottom:
                continue
            dx = self._xs[left:right][None, :] - x
            dy = self._ys[top:bottom][:, None] - y
            hit[top - y0:bottom - y0, left - x0:right - x0] |= dx * dx + dy * dy <= r * r
        visible = hit & (invz > self.zbuf[y0:y1, x0:x1])
        self._blend_rgb(self.rgba[y0:y1, x0:x1, :3], visible, col, alpha)

    def add_billboard(self, bb):
        pos = tuple(float(x) for x in bb["pos"])
        text = str(bb.get("text", ""))
        color = tuple(float(x) for x in bb.get("color", [1, 1, 1]))
        bg = tuple(float(x) for x in bb.get("bgColor", [0.1, 0.1, 0.12]))
        bg_alpha = int(round((1.0 - float(bb.get("bgTransparency", 0.35))) * 255.0))
        pc = self.project(pos)
        if pc is None:
            return
        px, py, depth = pc
        fs = int(max(10, min(42, 620.0 / max(1.0, depth))))
        font = load_font(fs)
        tw = text_width(font, text)
        th = line_height(font)
        pad = int(fs * 0.5)
        box = [px - tw / 2 - pad, py - th / 2 - pad, px + tw / 2 + pad, py + th / 2 + pad]
        col = c255(color)
        bgc = c255(bg)
        W, H = self.width, self.height

        def fn(canvas):
            layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
            d = ImageDraw.Draw(layer)
            d.rounded_rectangle(box, radius=4, fill=bgc + (bg_alpha,))
            d.text((px - tw / 2, py - th / 2 - 1), text, font=font, fill=col + (255,))
            return Image.alpha_composite(canvas, layer)

        self.billboards.append((depth, fn))

    # -- 2D GUI ------------------------------------------------------------

    def draw_gui(self, canvas):
        items = sorted(_as_list(self.snap.get("gui")),
                       key=lambda g: (g.get("displayOrder", 0), g.get("zIndex", 0)))
        for g in items:
            canvas = self.draw_gui_item(canvas, g)
            if self.debug_ui:
                canvas = self.draw_gui_debug(canvas, g)
        return canvas

    def draw_gui_item(self, canvas, g):
        x0, y0, w, h = [float(v) for v in g["rect"]]
        x1, y1 = x0 + w, y0 + h
        clip = g.get("clip")
        bg = c255(g.get("bgColor", [1, 1, 1]))
        bg_a = int(round((1.0 - float(g.get("bgTransparency", 0.0))) * 255.0))
        radius = float(g.get("cornerRadius", 0.0))
        stroke = c255(g.get("strokeColor", [0, 0, 0]))
        st_w = float(g.get("strokeThickness", 0.0))
        st_a = int(round((1.0 - float(g.get("strokeTransparency", 0.0))) * 255.0))
        text = str(g.get("text", ""))
        if text and bool(g.get("richText", False)):
            text = strip_richtext(text)
        tcol = c255(g.get("textColor", [0, 0, 0]))
        t_a = int(round((1.0 - float(g.get("textTransparency", 0.0))) * 255.0))
        tsize = float(g.get("textSize", 14.0))
        tscaled = bool(g.get("textScaled", False))
        twrap = bool(g.get("textWrapped", False))
        txalign = g.get("textXAlign", "Center")
        tyalign = g.get("textYAlign", "Center")

        layer = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
        d = ImageDraw.Draw(layer)

        if bg_a > 0:
            self._rounded(d, [x0, y0, x1, y1], radius, fill=bg + (bg_a,))
        if st_w > 0 and st_a > 0:
            self._rounded(d, [x0, y0, x1, y1], radius,
                          outline=stroke + (st_a,), width=max(1, int(st_w)))

        if text and t_a > 0:
            fs = self._gui_font_size(tsize, tscaled, text, w, h)
            font = load_font(fs)
            max_w = max(10.0, w - 4.0)
            lines = wrap_text(text, font, max_w) if twrap else [text]
            lh = line_height(font)
            total_h = lh * len(lines)
            for i, ln in enumerate(lines):
                tw = text_width(font, ln)
                if txalign == "Center":
                    tx = x0 + (w - tw) / 2.0
                elif txalign == "Right":
                    tx = x1 - tw
                else:
                    tx = x0
                if tyalign == "Top":
                    ty = y0 + i * lh
                elif tyalign == "Bottom":
                    ty = y1 - total_h + i * lh
                else:
                    ty = y0 + (h - total_h) / 2.0 + i * lh
                d.text((tx, ty), ln, font=font, fill=tcol + (t_a,))

        if clip:
            self._apply_clip(layer, clip)
        return Image.alpha_composite(canvas, layer)

    def _rounded(self, d, box, radius, **kw):
        try:
            d.rounded_rectangle(box, radius=radius, **kw)
        except Exception:
            d.rectangle(box, **kw)

    def _apply_clip(self, layer, clip):
        cx0, cy0, cw, ch = [float(v) for v in clip]
        x0 = max(0, int(round(cx0)))
        y0 = max(0, int(round(cy0)))
        width, height = layer.size
        x1 = min(width, int(round(cx0 + cw)))
        y1 = min(height, int(round(cy0 + ch)))
        if x1 <= x0 or y1 <= y0:
            arr = np.array(layer)
            arr[:] = 0
            layer.paste(Image.fromarray(arr))
            return
        arr = np.array(layer)
        mask = np.zeros((height, width), dtype=bool)
        mask[y0:y1, x0:x1] = True
        arr[~mask] = 0
        layer.paste(Image.fromarray(arr))

    def _gui_font_size(self, tsize, tscaled, text, w, h):
        fs = int(tsize)
        if not tscaled or not text:
            return max(6, fs)
        target_w = max(10.0, w - 6.0)
        target_h = max(10.0, h - 6.0)
        fs = max(fs, min(int(max(8.0, h * 0.72)), 96))
        font = load_font(fs)
        while fs > 8:
            font = load_font(fs)
            lines = wrap_text(text, font, target_w)
            tw = max((text_width(font, ln) for ln in lines), default=0)
            th = line_height(font) * len(lines)
            if tw <= target_w and th <= target_h:
                break
            fs -= 1
        return max(6, fs)

    def draw_gui_debug(self, canvas, g):
        x0, y0, w, h = [float(v) for v in g["rect"]]
        x1, y1 = x0 + w, y0 + h
        interactive = bool(g.get("interactive", False))
        offscreen = x0 < 0 or y0 < 0 or x1 > self.width or y1 > self.height
        col = (255, 130, 40, 255) if offscreen else (0, 255, 180, 255)
        d = ImageDraw.Draw(canvas)
        self._dashed_rect(d, [x0, y0, x1, y1], col)
        label = f"{g.get('className', '')} {g.get('name', '')}"
        if interactive:
            label += " [i]"
        d.text((x0, y0 - 12), label, fill=(255, 255, 0, 255), font=load_font(10))
        return canvas

    def _dashed_rect(self, d, box, color, dash=4):
        x0, y0, x1, y1 = box
        pts = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]
        for i in range(4):
            self._dashed_line(d, pts[i], pts[(i + 1) % 4], color, dash)

    def _dashed_line(self, d, a, b, color, dash=4):
        dx, dy = b[0] - a[0], b[1] - a[1]
        L = math.hypot(dx, dy)
        if L <= 0:
            return
        ux, uy = dx / L * dash, dy / L * dash
        n = int(L / dash)
        for i in range(0, n, 2):
            x1, y1 = a[0] + ux * i, a[1] + uy * i
            j = min(i + 1, n)
            x2, y2 = a[0] + ux * j, a[1] + uy * j
            d.line([(x1, y1), (x2, y2)], fill=color, width=1)

    def draw_telemetry(self, canvas):
        meta = self.snap.get("meta") or {}
        if self.width < 900:  # short form for phone-sized frames
            txt = (f"t={meta.get('simTime', 0.0):.2f}s | f={meta.get('frame', 0)} | "
                   f"errs={meta.get('errorCount', 0)}")
        else:
            txt = (f"{meta.get('project', '?')} | {meta.get('view', '?')} | "
                   f"t={meta.get('simTime', 0.0):.2f}s | f={meta.get('frame', 0)} | "
                   f"players={meta.get('playerCount', 0)} | errs={meta.get('errorCount', 0)}")
        font = load_font(12)
        tw = text_width(font, txt)
        th = line_height(font)
        x, y = 6, 6  # top-left: bottom edge holds mobile action buttons
        layer = Image.new("RGBA", (self.width, self.height), (0, 0, 0, 0))
        d = ImageDraw.Draw(layer)
        d.rounded_rectangle([x - 4, y - 4, x + tw + 8, y + th + 5], radius=4,
                            fill=(10, 12, 16, 175))
        d.text((x, y + 1), txt, font=font, fill=(220, 230, 240, 255))
        return Image.alpha_composite(canvas, layer)


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------


def load_snapshots(path):
    with open(path, "r", encoding="utf-8") as f:
        content = f.read()
    try:
        data = json.loads(content)
        if isinstance(data, dict):
            return [data]
        if isinstance(data, list):
            return data
    except Exception:
        pass
    snaps = []
    for line in content.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            snaps.append(json.loads(line))
        except Exception:
            pass
    return snaps


def find_ffmpeg():
    w = shutil.which("ffmpeg")
    if w:
        return w
    p = r"C:\ytdlp\ffmpeg.exe"
    if os.path.exists(p):
        return p
    raise RuntimeError("ffmpeg not found")


def _dims(snap, width, height):
    vp = (snap.get("meta") or {}).get("viewport", [1280, 720])
    return (width or vp[0], height or vp[1])


def make_sheet(snaps, out, cols, max_frames, width, height, debug_ui, no_telemetry=False):
    n = len(snaps)
    if n == 0:
        return
    k = min(max_frames, n)
    if k <= 1:
        idx = [0]
    else:
        idx = [round(i * (n - 1) / (k - 1)) for i in range(k)]
    rows = math.ceil(k / cols)
    cw, ch = _dims(snaps[0], width, height)
    sheet = Image.new("RGB", (cols * cw, rows * ch), (20, 22, 26))
    d = ImageDraw.Draw(sheet)
    for i, fi in enumerate(idx):
        img = Renderer(snaps[fi], cw, ch, debug_ui, no_telemetry).render().convert("RGB")
        r, c = divmod(i, cols)
        sheet.paste(img, (c * cw, r * ch))
        m = snaps[fi].get("meta") or {}
        label = f"t={m.get('simTime', 0.0):.2f} f={m.get('frame', 0)}"
        font = load_font(12)
        tw = text_width(font, label)
        th = line_height(font)
        lx, ly = c * cw + 6, r * ch + 6
        d.rounded_rectangle([lx - 4, ly - 2, lx + tw + 6, ly + th + 3], radius=3, fill=(12, 14, 18))
        d.text((lx, ly), label, fill=(255, 235, 110), font=font)
    sheet.save(out)
    print(f"wrote {out} ({k} frames)")


def make_mp4(snaps, out, fps, width, height, debug_ui, no_telemetry=False):
    tmp = tempfile.mkdtemp(prefix="rbxsim_mp4_")
    try:
        cw, ch = None, None
        for i, s in enumerate(snaps):
            if cw is None:
                cw, ch = _dims(s, width, height)
            img = Renderer(s, cw, ch, debug_ui, no_telemetry).render().convert("RGB")
            img.save(os.path.join(tmp, f"frame_{i:05d}.png"))
        ff = find_ffmpeg()
        cmd = [
            ff, "-y", "-framerate", str(fps),
            "-i", os.path.join(tmp, "frame_%05d.png"),
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
            out,
        ]
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if r.returncode != 0:
            raise RuntimeError("ffmpeg failed: " + r.stderr.decode("utf-8", "replace")[-2000:])
        print(f"wrote {out} ({len(snaps)} frames @ {fps}fps)")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def diff_images(path_a, path_b, out_path=None, threshold=4):
    """Pixel-diff two PNGs. Returns a JSON-safe summary dict."""
    a = Image.open(path_a).convert("RGBA")
    b = Image.open(path_b).convert("RGBA")
    if a.size != b.size:
        b = b.resize(a.size, Image.Resampling.BILINEAR)
    arr_a = np.array(a)
    arr_b = np.array(b)
    diff_mask = np.max(np.abs(arr_a.astype(np.int16) - arr_b.astype(np.int16)), axis=2) > threshold
    changed_pixels = int(diff_mask.sum())
    total_pixels = int(arr_a.shape[0] * arr_a.shape[1])
    changed_percent = round(100.0 * changed_pixels / max(1, total_pixels), 4)
    if out_path:
        dark = (arr_a // 2).astype(np.uint8)
        dark[:, :, 3] = 255
        dark[diff_mask] = (255, 40, 200, 255)
        Image.fromarray(dark, "RGBA").save(out_path)
    return {
        "changedPixels": changed_pixels,
        "totalPixels": total_pixels,
        "changedPercent": changed_percent,
        "out": out_path,
    }


def main(argv=None):
    p = argparse.ArgumentParser(description="rbxsim headless visual renderer")
    p.add_argument("--input", help="snapshot .json or .jsonl sequence")
    p.add_argument("--diff", nargs=2, metavar=("PNG_A", "PNG_B"), help="visual pixel-diff two PNGs (prints JSON)")
    p.add_argument("--threshold", type=int, default=4, help="pixel diff threshold (0-255)")
    p.add_argument("--out", help="output PNG for --diff (alias for --png)")
    p.add_argument("--png", help="render a single frame to this PNG")
    p.add_argument("--sheet", help="render a contact-sheet grid of frames")
    p.add_argument("--mp4", help="render all frames to H.264 MP4 via ffmpeg")
    p.add_argument("--fps", type=int, default=15, help="MP4 frame rate")
    p.add_argument("--width", type=int, help="override viewport width")
    p.add_argument("--height", type=int, help="override viewport height")
    p.add_argument("--frame", type=int, default=0, help="frame index for --png")
    p.add_argument("--cols", type=int, default=3, help="contact-sheet columns")
    p.add_argument("--max-frames", type=int, default=12, help="contact-sheet max frames")
    p.add_argument("--debug-ui", action="store_true", help="draw UI debug overlays")
    p.add_argument("--no-telemetry", action="store_true", help="omit the t/frame/errors pill")
    args = p.parse_args(argv)

    if not args.diff and not args.input:
        p.error("either --input or --diff is required")

    if args.diff:
        out_path = args.out or args.png
        result = diff_images(args.diff[0], args.diff[1], out_path=out_path, threshold=args.threshold)
        print(json.dumps(result))
        return 0

    snaps = load_snapshots(args.input)
    if not snaps:
        print("No snapshots loaded from " + args.input, file=sys.stderr)
        return 2

    if args.png:
        idx = min(args.frame, len(snaps) - 1)
        w, h = _dims(snaps[idx], args.width, args.height)
        img = Renderer(snaps[idx], w, h, args.debug_ui, args.no_telemetry).render()
        img.convert("RGB").save(args.png)
        print(f"wrote {args.png} ({w}x{h}, frame {idx})")

    if args.sheet:
        make_sheet(snaps, args.sheet, args.cols, args.max_frames,
                   args.width, args.height, args.debug_ui, args.no_telemetry)

    if args.mp4:
        make_mp4(snaps, args.mp4, args.fps, args.width, args.height, args.debug_ui, args.no_telemetry)

    return 0


if __name__ == "__main__":
    sys.exit(main())
