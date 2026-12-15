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
import json
import math
import os
import random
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
    def __init__(self, snap, width=None, height=None, debug_ui=False):
        self.snap = snap
        vp = (snap.get("meta") or {}).get("viewport", [1280, 720])
        self.width = int(width or vp[0])
        self.height = int(height or vp[1])
        self.debug_ui = debug_ui

        cam = snap["camera"]
        self.cpos = tuple(float(x) for x in cam["pos"])
        self.right = tuple(float(x) for x in cam["right"])
        self.up = tuple(float(x) for x in cam["up"])
        self.look = tuple(float(x) for x in cam["look"])
        self.fov = float(cam.get("fov", 70.0))

        self.aspect = self.width / max(1, self.height)
        self.tanHalfV = math.tan(math.radians(self.fov) / 2.0)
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
        self.opaque = []
        self.trans = []
        canvas = Image.new("RGBA", (self.width, self.height), (0, 0, 0, 255))
        self.draw_sky(canvas)
        self.draw_parts()
        self.draw_fx()
        # combined painter's sort (far -> near) so transparent faces blend
        # correctly against opaque geometry regardless of depth.
        canvas = self.draw_sorted(canvas, self.opaque + self.trans)
        canvas = self.draw_gui(canvas)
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
        right = tuple(float(x) for x in part.get("right", [1, 0, 0]))
        up = tuple(float(x) for x in part.get("up", [0, 1, 0]))
        look = tuple(float(x) for x in part.get("look", [0, 0, -1]))
        size = tuple(float(x) for x in part.get("size", [1, 1, 1]))
        color = tuple(float(x) for x in part.get("color", [0.8, 0.8, 0.8]))
        transparency = float(part.get("transparency", 0.0))
        alpha = int(round((1.0 - transparency) * 255.0))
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
            lit = self.lit_color(color, n, material)
            if hl is not None:
                lit = mix3(lit, hl, 0.45)
            cspoly = [self.camspace(wp) for wp in world]
            clipped = self.clip_near(cspoly)
            if len(clipped) < 3:
                continue
            screen = [self._project_cs(c) for c in clipped]
            depth = sum(c[2] for c in clipped) / len(clipped)
            fogf = self.fog_factor(depth)
            lit = mix3(lit, self.fog_color, fogf)
            col = c255(lit)
            outline = (int(col[0] * 0.35), int(col[1] * 0.35), int(col[2] * 0.35))
            if hl is not None:
                outline = c255(hl)
            poly = [(p[0], p[1]) for p in screen]
            fn = self._face_drawer(poly, col, alpha, outline)
            if alpha >= 255:
                self.opaque.append((depth, fn))
            else:
                self.trans.append((depth, fn))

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

    def _face_drawer(self, poly, col, alpha, outline):
        w, h = self.width, self.height
        if alpha >= 255:
            def fn(canvas):
                d = ImageDraw.Draw(canvas)
                d.polygon(poly, fill=col)
                if outline is not None:
                    d.line(poly + [poly[0]], fill=outline, width=1)
                return canvas
        else:
            def fn(canvas):
                layer = Image.new("RGBA", (w, h), (0, 0, 0, 0))
                d = ImageDraw.Draw(layer)
                d.polygon(poly, fill=col + (alpha,))
                if outline is not None:
                    d.line(poly + [poly[0]], fill=outline + (alpha,), width=1)
                return Image.alpha_composite(canvas, layer)
        return fn

    def add_ball(self, pos, size, color, alpha, hl):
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
        w, h = self.width, self.height

        def fn(canvas):
            layer = Image.new("RGBA", (w, h), (0, 0, 0, 0))
            d = ImageDraw.Draw(layer)
            d.ellipse([px - r, py - r, px + r, py + r], fill=col + (alpha,), outline=outline + (alpha,))
            sr = r * 0.5
            d.ellipse([px + offx - sr, py + offy - sr, px + offx + sr, py + offy + sr],
                      fill=spec + (alpha,))
            return Image.alpha_composite(canvas, layer)

        if alpha >= 255:
            self.opaque.append((depth, fn))
        else:
            self.trans.append((depth, fn))

    # -- FX ----------------------------------------------------------------

    def draw_fx(self):
        fx = self.snap.get("fx") or {}
        for i, beam in enumerate(_as_list(fx.get("beams"))):
            self.add_beam(beam, i)
        for i, p in enumerate(_as_list(fx.get("particles"))):
            self.add_particles(p, i)
        for i, bb in enumerate(_as_list(fx.get("billboards"))):
            self.add_billboard(bb, i)

    def add_beam(self, beam, idx):
        a = tuple(float(x) for x in beam["from"])
        b = tuple(float(x) for x in beam["to"])
        width = float(beam.get("width", 1.0))
        color = tuple(float(x) for x in beam.get("color", [1, 1, 1]))
        alpha = int(round((1.0 - float(beam.get("transparency", 0.0))) * 255.0))
        seg = self.clip_segment(a, b)
        if seg is None:
            return
        ca, cb = seg
        pa = self._project_cs(ca)
        pb = self._project_cs(cb)
        depth = min(ca[2], cb[2])
        wpx = max(1, int(width * self.scale / depth))
        fogf = self.fog_factor(depth)
        col = c255(mix3(color, self.fog_color, fogf))
        core = c255(mix3((col[0] / 255.0, col[1] / 255.0, col[2] / 255.0), (1, 1, 1), 0.5))
        W, H = self.width, self.height
        p1 = (pa[0], pa[1])
        p2 = (pb[0], pb[1])

        def fn(canvas):
            layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
            d = ImageDraw.Draw(layer)
            d.line([p1, p2], fill=col + (alpha,), width=wpx)
            cw = max(1, wpx // 2)
            d.line([p1, p2], fill=core + (alpha,), width=cw)
            rr = wpx / 2.0
            d.ellipse([p1[0] - rr, p1[1] - rr, p1[0] + rr, p1[1] + rr], fill=col + (alpha,))
            d.ellipse([p2[0] - rr, p2[1] - rr, p2[0] + rr, p2[1] + rr], fill=col + (alpha,))
            return Image.alpha_composite(canvas, layer)

        if alpha >= 255:
            self.opaque.append((depth, fn))
        else:
            self.trans.append((depth, fn))

    def add_particles(self, p, idx):
        pos = tuple(float(x) for x in p["pos"])
        radius = float(p.get("radius", 1.5))
        color = tuple(float(x) for x in p.get("color", [1, 1, 1]))
        alpha = int(round((1.0 - float(p.get("transparency", 0.0))) * 255.0))
        count = int(p.get("count", 12))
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
        W, H = self.width, self.height

        def fn(canvas):
            layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
            d = ImageDraw.Draw(layer)
            for x, y, rr in dots:
                d.ellipse([x - rr, y - rr, x + rr, y + rr], fill=col + (alpha,))
            return Image.alpha_composite(canvas, layer)

        if alpha >= 255:
            self.opaque.append((depth, fn))
        else:
            self.trans.append((depth, fn))

    def add_billboard(self, bb, idx):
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

        if bg_alpha >= 255:
            self.opaque.append((depth, fn))
        else:
            self.trans.append((depth, fn))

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
        tcol = c255(g.get("textColor", [0, 0, 0]))
        t_a = int(round((1.0 - float(g.get("textTransparency", 0.0))) * 255.0))
        tsize = float(g.get("textSize", 14.0))
        tscaled = bool(g.get("textScaled", False))
        twrap = bool(g.get("textWrapped", False))
        txalign = g.get("textXAlign", "Center")
        tyalign = g.get("textYAlign", "Center")

        layer = Image.new("RGBA", (self.width, self.height), (0, 0, 0, 0))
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
        x1 = min(self.width, int(round(cx0 + cw)))
        y1 = min(self.height, int(round(cy0 + ch)))
        if x1 <= x0 or y1 <= y0:
            arr = np.array(layer)
            arr[:] = 0
            layer.paste(Image.fromarray(arr))
            return
        arr = np.array(layer)
        mask = np.zeros((self.height, self.width), dtype=bool)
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
        txt = (f"{meta.get('project', '?')} | {meta.get('view', '?')} | "
               f"t={meta.get('simTime', 0.0):.2f}s | f={meta.get('frame', 0)} | "
               f"players={meta.get('playerCount', 0)} | errs={meta.get('errorCount', 0)}")
        font = load_font(12)
        tw = text_width(font, txt)
        th = line_height(font)
        x, y = 6, self.height - th - 14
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


def make_sheet(snaps, out, cols, max_frames, width, height, debug_ui):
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
        img = Renderer(snaps[fi], cw, ch, debug_ui).render().convert("RGB")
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


def make_mp4(snaps, out, fps, width, height, debug_ui):
    tmp = tempfile.mkdtemp(prefix="rbxsim_mp4_")
    try:
        cw, ch = None, None
        for i, s in enumerate(snaps):
            if cw is None:
                cw, ch = _dims(s, width, height)
            img = Renderer(s, cw, ch, debug_ui).render().convert("RGB")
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


def main(argv=None):
    p = argparse.ArgumentParser(description="rbxsim headless visual renderer")
    p.add_argument("--input", required=True, help="snapshot .json or .jsonl sequence")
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
    args = p.parse_args(argv)

    snaps = load_snapshots(args.input)
    if not snaps:
        print("No snapshots loaded from " + args.input, file=sys.stderr)
        return 2

    if args.png:
        idx = min(args.frame, len(snaps) - 1)
        w, h = _dims(snaps[idx], args.width, args.height)
        img = Renderer(snaps[idx], w, h, args.debug_ui).render()
        img.convert("RGB").save(args.png)
        print(f"wrote {args.png} ({w}x{h}, frame {idx})")

    if args.sheet:
        make_sheet(snaps, args.sheet, args.cols, args.max_frames,
                   args.width, args.height, args.debug_ui)

    if args.mp4:
        make_mp4(snaps, args.mp4, args.fps, args.width, args.height, args.debug_ui)

    return 0


if __name__ == "__main__":
    sys.exit(main())
