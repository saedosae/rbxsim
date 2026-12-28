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
import bisect
import contextlib
import functools
import html
import io
import json
import math
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unicodedata
import warnings
from concurrent.futures import ThreadPoolExecutor

from PIL import Image, ImageDraw, ImageFilter, ImageFont

import numpy as np

import lighting_fx
import mesh_loader

NEAR = 0.1
SMALL_TRIANGLE = 200
SPAN_LIMIT = 4096
EDGE_EPSILON = 1e-9
TILE_WIDTH, TILE_HEIGHT = 256, 64
PACKED = b"rbxsim packed snapshots\n"
PART_COLUMNS = 22
FACES_PER_PART = 128
PACKED_SHAPES = ("Block", "Ball", "Cylinder", "Wedge", "CornerWedge")
BOX_CORNERS = np.array([(x, y, z) for x in (-1, 1) for y in (-1, 1) for z in (-1, 1)], dtype=np.float64)

# --------------------------------------------------------------------------
# Small math / colour helpers
# --------------------------------------------------------------------------


_RICH_TAG_RE = re.compile(r"<[^>]+>")
_warned_old_billboards = False  # once per run, not once per frame


def strip_richtext(text):
    return html.unescape(_RICH_TAG_RE.sub("", re.sub(r"(?i)<br\s*/?>", "\n", text)))


def graphemes(text):
    """User-perceived characters: combining marks, emoji modifiers/ZWJ sequences and flags stay whole."""
    out = []
    for ch in text:
        code = ord(ch)
        flag = 0x1F1E6 <= code <= 0x1F1FF
        if out and (unicodedata.category(ch) in ("Mn", "Mc", "Me")
                    or code == 0x200D or out[-1][-1] == "\u200d"
                    or 0x1F3FB <= code <= 0x1F3FF or 0xE0020 <= code <= 0xE007F
                    or (ch == "\n" and out[-1] == "\r")
                    or (flag and len(out[-1]) == 1 and 0x1F1E6 <= ord(out[-1]) <= 0x1F1FF)):
            out[-1] += ch
        else:
            out.append(ch)
    return out


def dilate(values, pixels):
    """Each pixel takes the largest value within `pixels` 4-neighbour steps."""
    for _ in range(pixels):
        grown = values.copy()
        np.maximum(grown[1:], values[:-1], out=grown[1:])
        np.maximum(grown[:-1], values[1:], out=grown[:-1])
        np.maximum(grown[:, 1:], values[:, :-1], out=grown[:, 1:])
        np.maximum(grown[:, :-1], values[:, 1:], out=grown[:, :-1])
        values = grown
    return values


def clamp(x, a=0.0, b=1.0):
    return a if x < a else (b if x > b else x)


def lerp(a, b, t):
    return a + (b - a) * t


def mix3(a, b, t):
    return a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t


def c255(c):
    """0..1 rgb triple -> 0..255 int triple."""
    return tuple([int(round(clamp(x, 0.0, 1.0) * 255.0)) for x in c[:3]])


def darker(col):
    return tuple([int(v * 0.35) for v in col])


def _mix3(a, b, c, wb, wc):
    # start at a, blend toward b by wb, then toward c by wc
    m = mix3(a, b, wb)
    return mix3(m, c, wc)


def _as_list(v):
    return v if isinstance(v, list) else []


def _is_emitter_proxy(particle):
    return "count" in particle or not any(key in particle for key in ("size", "shape", "alpha"))


def controller_glyph(image):
    match = re.search(r"(?:^|/)Controls/([^/]+)/([^/]+)\.png$", image or "", re.I)
    if not match:
        return None
    profile, key = match.groups()
    face = {"ButtonA": "A", "ButtonB": "B", "ButtonX": "X", "ButtonY": "Y"}
    shoulders = ("L1", "R1", "L2", "R2")
    if profile.lower() in ("ps4", "ps5"):
        face.update(ButtonA="X", ButtonB="O", ButtonX="SQ", ButtonY="TRI",
                    ButtonCross="X", ButtonCircle="O", ButtonSquare="SQ", ButtonTriangle="TRI")
    elif profile.lower() == "xbox":
        shoulders = ("LB", "RB", "LT", "RT")
    elif profile.lower() == "switch":
        shoulders = ("L", "R", "ZL", "ZR")
    face.update(zip(("ButtonL1", "ButtonR1", "ButtonL2", "ButtonR2"), shoulders))
    face.update(ButtonL3="L3", ButtonR3="R3", Thumbstick1="L", Thumbstick2="R",
                ButtonStart="Menu", ButtonSelect="View")
    return "D-Pad" if key.startswith("DPad") else face.get(key)


def gradient_patch(rect, bounds, radius, gradient, color, alpha):
    x, y, w, h = rect
    left, top, right, bottom = bounds
    angle = math.radians(gradient.get("rotation", 0))
    dx, dy = math.cos(angle), math.sin(angle)
    ox, oy = gradient.get("offset") or (0, 0)
    xs = np.arange(left, right, dtype=np.float32)[None, :] + 0.5
    ys = np.arange(top, bottom, dtype=np.float32)[:, None] + 0.5
    span = abs(dx) * w + abs(dy) * h
    t = np.clip(0.5 + (dx * (xs - x - w * (0.5 + ox))
                       + dy * (ys - y - h * (0.5 + oy))) / span, 0, 1)
    width, height = right - left, bottom - top
    rgba = np.empty((height, width, 4), dtype=np.uint8)
    colors = _as_list(gradient.get("color"))
    if colors:
        times, values = zip(*sorted(colors, key=lambda stop: stop[0]))
        for i in range(3):
            rgba[:, :, i] = np.rint(color[i] * np.clip(np.interp(t, times, [v[i] for v in values]), 0, 1))
    else:
        rgba[:, :, :3] = color
    stops = _as_list(gradient.get("transparency"))
    opacity = alpha
    if stops:
        times, values = zip(*sorted(stops, key=lambda stop: stop[0]))
        opacity = alpha * (1 - np.clip(np.interp(t, times, values), 0, 1))
    if radius > 0:
        mask = Image.new("L", (width, height))
        radius = min(radius, w / 2, h / 2)
        ImageDraw.Draw(mask).rounded_rectangle(
            (x - left, y - top, x + w - left, y + h - top), radius=radius, fill=1)
        opacity = opacity * np.asarray(mask)
    rgba[:, :, 3] = np.rint(opacity)
    return Image.fromarray(rgba, "RGBA")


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

LARGEST_FONT = 1500.0  # larger letters take seconds to draw
SYMBOL_FONT = r"C:\Windows\Fonts\seguisym.ttf"

_font_cache = threading.local()


def load_font(size):
    size = max(6, int(size))
    # Each worker owns the FreeType faces it uses to measure and draw text.
    cache = getattr(_font_cache, "fonts", None)
    if cache is None:
        cache = _font_cache.fonts = {}
    if size in cache:
        return cache[size]
    for p in FONT_CANDIDATES:
        if os.path.exists(p):
            try:
                f = ImageFont.truetype(p, size)
                cache[size] = f
                return f
            except Exception:
                pass
    f = ImageFont.load_default()
    cache[size] = f
    return f


def roblox_font_dir():
    """Fonts of an installed Roblox, or None: other fonts are then stretched to the same widths."""
    base = os.path.join(os.environ.get("LOCALAPPDATA", ""), "Roblox", "Versions")
    try:
        dirs = [os.path.join(base, name, "content", "fonts") for name in os.listdir(base)]
        return max((d for d in dirs if os.path.isdir(os.path.join(d, "families"))), key=os.path.getmtime, default=None)
    except OSError:
        return None


ROBLOX_FONTS = roblox_font_dir()


def load_layout_font(layout):
    """Font for a laid-out text, sized so that its widest line is as wide as in Roblox."""
    lines, widths = _as_list(layout["lines"]), _as_list(layout["widths"])
    at = max(range(len(widths)), key=widths.__getitem__)
    size = min(LARGEST_FONT, max(1.0, float(layout["em"])))
    # Roblox's fonts have no symbols or emoji; the system font has some of them.
    own = ROBLOX_FONTS and all(ord(ch) < 0x250 for line in lines for ch in line)
    path = os.path.join(ROBLOX_FONTS, layout["font"]) if own else None
    if not path or not os.path.exists(path):
        path = next((p for p in ([] if own else [SYMBOL_FONT]) + FONT_CANDIDATES if os.path.exists(p)), None)
    if not path:
        return load_font(size)
    cache = getattr(_font_cache, "layouts", None)
    if cache is None:
        cache = _font_cache.layouts = {}

    def face(px):
        px = round(px, 1)
        if (path, px) not in cache:
            cache[path, px] = ImageFont.truetype(path, px)
        return cache[path, px]

    font = face(size)
    for _ in range(4):  # letters are placed on whole pixels, so the width does not follow the size exactly
        drawn = text_width(font, lines[at])
        if drawn <= 0 or widths[at] <= 0 or abs(drawn - widths[at]) <= 1:
            break
        size = min(LARGEST_FONT, max(1.0, size * min(1.25, max(0.5, widths[at] / drawn))))
        font = face(size)
    return font


def text_width(font, text):
    text = str(text)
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
    if "\n" in text:
        return [line for row in text.split("\n") for line in wrap_text(row, font, max_width)]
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
    duskw = 1.0 if elev >= 0.0 else clamp(1.0 + elev / 0.18, 0.0, 1.0)
    z_night = (0.03, 0.04, 0.12)
    z_dusk = (0.16, 0.24, 0.48)
    z_day = (0.28, 0.50, 0.85)
    h_night = (0.06, 0.08, 0.16)
    h_dusk = (1.00, 0.55, 0.25)
    h_day = (0.62, 0.80, 0.94)
    z = _mix3(z_night, z_dusk, z_day, duskw, dayw)
    hz = _mix3(h_night, h_dusk, h_day, duskw, dayw)
    return z, hz


@functools.lru_cache(maxsize=8)
def _stars(h, w, count):
    rng = random.Random(1234)
    last = int(h * 0.62)
    stars = np.array([(rng.randrange(w), rng.randint(0, last), rng.random()) for _ in range(count)])
    return stars[:, 0].astype(np.intp), stars[:, 1].astype(np.intp), stars[:, 2]


def build_sky(t, h, w, stars=1.0, visible=None):
    z, hor = sky_palette(t)
    f = (np.linspace(0.0, 1.0, h, dtype=np.float32)[:visible] ** 1.6)[:, None]
    rows = np.asarray(z, np.float32) * (1.0 - f) + np.asarray(hor, np.float32) * f
    img = np.repeat(rows, w, axis=0).reshape(len(rows), w, 3)
    elev = math.sin((t % 24.0 - 6.0) / 12.0 * math.pi)
    nightw = clamp((-elev - 0.05) / 0.4, 0.0, 1.0)
    count = int(h * w * 0.004 * stars)
    if nightw > 0.01 and count > 0 and len(rows):
        x, y, brightness = _stars(h, w, count)
        if len(rows) < h:
            shown = y < len(rows)
            x, y, brightness = x[shown], y[shown], brightness[shown]
        np.add.at(img, (y, x), (brightness * nightw).astype(np.float32)[:, None])
        img[y, x] = np.minimum(img[y, x], 1)
    return img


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


def cylinder_faces(hx, hy, hz, elliptical=False):
    if not elliptical:
        hy = hz = min(hy, hz)
    n = 12
    verts = []
    for sx in (-1, 1):
        for i in range(n):
            a = 2.0 * math.pi * i / n
            verts.append((sx * hx, hy * math.cos(a), hz * math.sin(a)))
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
        (hx, -hy, hz),
        (hx, hy, hz),
        (-hx, hy, hz),
    ]
    return [
        [v[0], v[1], v[3], v[2]],
        [v[2], v[3], v[4], v[5]],
        [v[0], v[2], v[5]],
        [v[1], v[4], v[3]],
        [v[0], v[5], v[4], v[1]],
    ]


def cornerwedge_faces(hx, hy, hz):
    v = [
        (-hx, -hy, -hz),
        (hx, -hy, -hz),
        (hx, -hy, hz),
        (-hx, -hy, hz),
        (hx, hy, -hz),
    ]
    return [
        [v[0], v[1], v[2], v[3]],
        [v[0], v[4], v[1]],
        [v[1], v[4], v[2]],
        [v[2], v[4], v[3]],
        [v[3], v[4], v[0]],
    ]


def shape_local_faces(shape, size):
    hx, hy, hz = size[0] / 2.0, size[1] / 2.0, size[2] / 2.0
    s = (shape or "Block").lower()
    if s == "block":
        return block_faces(hx, hy, hz)
    if s == "cylinder":
        return cylinder_faces(hx, hy, hz)
    if s == "meshcylinder":
        return [[(y, x, z) for x, y, z in face] for face in cylinder_faces(hy, hx, hz, elliptical=True)]
    if s == "specialcylinder":
        return cylinder_faces(hx, hy, hz, elliptical=True)
    if s in ("meshsphere", "meshhead"):
        rings = [
            [(hx * math.cos(a) * math.cos(b), hy * math.sin(a), hz * math.cos(a) * math.sin(b))
             for b in (j * math.tau / 12 for j in range(12))]
            for a in ((i / 6 - 0.5) * math.pi for i in range(1, 6))
        ]
        faces = []
        for a, b in zip(rings, rings[1:]):
            faces.extend([a[j], a[(j + 1) % 12], b[(j + 1) % 12], b[j]] for j in range(12))
        for ring, y in ((rings[0], -hy), (rings[-1], hy)):
            faces.extend([(0, y, 0), ring[j], ring[(j + 1) % 12]] for j in range(12))
        return faces
    if s == "wedge":
        return wedge_faces(hx, hy, hz)
    if s in ("cornerwedge", "corner_wedge"):
        return cornerwedge_faces(hx, hy, hz)
    return None  # ball / sphere handled separately


@functools.lru_cache(maxsize=4096)
def shape_mesh(shape, size):
    ids = {}
    faces = [[ids.setdefault(point, len(ids)) for point in face] for face in shape_local_faces(shape, size) or ()]
    points = list(ids)
    return points, faces, tuple([sum(axis) / len(points) for axis in zip(*points)])


MESH_SHAPES = {"Sphere": "MeshSphere", "Head": "MeshHead", "Cylinder": "MeshCylinder",
               "SpecialCylinder": "SpecialCylinder", "Wedge": "Wedge", "Brick": "Block"}
MATTE_MATERIALS = {"Grass", "LeafyGrass", "Wood", "WoodPlanks", "Brick", "Slate", "Cobblestone"}
SHINY_MATERIALS = {"Metal", "DiamondPlate", "Glass", "Ice", "ForceField"}
TRIANGLE_MESH_KINDS = ("FileMesh", "EditableMesh", "Inline")
_warned_meshes = set()
DECAL_NORMALS = {"Right": (1, 0, 0), "Left": (-1, 0, 0), "Top": (0, 1, 0),
                 "Bottom": (0, -1, 0), "Front": (0, 0, -1), "Back": (0, 0, 1)}


@functools.lru_cache(maxsize=32)
def _read_texture(path, modified, size):
    with Image.open(path) as image:
        return np.asarray(image.convert("RGBA"))


def _mesh_texture(loaded, path):
    if path:
        try:
            if hasattr(mesh_loader, "load_texture"):
                image = mesh_loader.load_texture(path)
            else:
                stat = os.stat(path)
                image = _read_texture(path, stat.st_mtime_ns, stat.st_size)
            if image is not None:
                return image
        except (OSError, ValueError):
            pass
    return getattr(loaded, "texture", None)


def _mesh_uvs(loaded, mesh, visible):
    coords = getattr(loaded, "face_uvs", None)
    if coords is None:
        coords = mesh.get("face_uvs", mesh.get("faceUVs"))
    if coords is not None:
        coords = np.asarray(coords)
        if coords.shape == (len(loaded.triangles), 3, 2):
            return coords[visible]
    coords = getattr(loaded, "uvs", None)
    if coords is None:
        coords = mesh.get("uvs")
    if coords is None:
        return None
    coords = np.asarray(coords).reshape(-1, 2)
    indices = getattr(loaded, "indices", None)
    if indices is None:
        indices = getattr(loaded, "faces", None)
    if indices is None:
        indices = mesh.get("faces")
    if indices is not None:
        index = np.asarray(indices, dtype=np.intp).reshape(-1, 3)[visible]
        if index.min() >= 0 and index.max() < len(coords):
            return coords[index]
    if len(coords) == 3 * len(loaded.triangles):
        return coords.reshape(-1, 3, 2)[visible]
    return None


def _perspective_planes(seen, attributes):
    cofactors = np.cross(seen[:, [1, 2, 0]], seen[:, [2, 0, 1]])
    determinant = np.einsum("ij,ij->i", seen[:, 0], cofactors[:, 0])
    return (attributes.transpose(0, 2, 1) @ cofactors) / np.where(determinant != 0, determinant, 1)[:, None, None]


# --------------------------------------------------------------------------
# Renderer
# --------------------------------------------------------------------------


class Renderer:
    packed_shapes, mesh_shapes, shape_mesh = PACKED_SHAPES, MESH_SHAPES, staticmethod(shape_mesh)

    def __init__(self, snap, width=None, height=None, debug_ui=False, no_telemetry=False,
                 highlight_geom=False, geom_gap=None):
        self.snap = snap
        vp = (snap.get("meta") or {}).get("viewport", [1280, 720])
        self.width = int(width or vp[0])
        self.height = int(height or vp[1])
        self.debug_ui = debug_ui
        self.no_telemetry = no_telemetry
        self.highlight_geom = bool(highlight_geom)
        self.geom_gap = float(geom_gap) if geom_gap is not None else None
        self._is_viewport_renderer = False
        self._effective_geom_gap = 0.025
        self._track_trans_zfight = False
        self.part_id_buf = None
        self.nbuf = None
        self.zfight_mask = None
        self._trans_zbuf = None
        self._trans_part_id = None
        self._trans_nbuf = None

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
        self.brightness = float(light.get("brightness", 2.5))
        self.fog_color = tuple(float(x) for x in light.get("fogColor", [0.75, 0.82, 0.9]))
        self.fog_start = float(light.get("fogStart", 0.0))
        self.fog_end = float(light.get("fogEnd", 100000.0))

        self._lit = {}
        self._layer = None
        self.sun = sun_direction(self.clock)
        self.sun_color = sun_color(self.clock)
        self.sky_colors = sky_palette(self.clock)
        self.night = clamp(-self.sun[1] / 0.3)
        ambient = tuple(float(x) * self.brightness for x in light.get("ambient", [0.4, 0.4, 0.45]))
        luminance = sum(c * weight for c, weight in zip(ambient, (0.2126, 0.7152, 0.0722)))
        # An exposure of 0.28 maps to about 0.24 after tone mapping a white surface.
        lift = self.night * max(0.0, 0.28 - luminance)
        self.ambient = tuple(c + lift for c in ambient)
        self.lighting = lighting_fx.Lighting(light, self.clock, self.brightness, self.ambient, self.night, self.sun)
        self.sun = self.lighting.sun
        self.sun_visible = self.lighting.sun_strength
        if self.lighting.aerial:
            self.fog_color = self.lighting.fog_color
        fx = snap.get("fx") or {}
        self.lights = _as_list(snap.get("lights", fx.get("lights")))[:64]
        self.pixel_lights = bool(self.lights) and self.lighting.modern
        if self.lights:
            boost = np.array([
                self.night if light.get("kind", "PointLight") in ("PointLight", "SpotLight") else 0
                for light in self.lights
            ])
            self.light_pos = np.array([light["pos"] for light in self.lights])
            self.light_range = np.array([max(0.01, light.get("range", 8)) for light in self.lights]) * (1 + 0.15 * boost)
            self.light_rgb = np.array([light.get("color", [1, 1, 1]) for light in self.lights])
            self.light_power = np.array([light.get("brightness", 1) for light in self.lights]) * (1 + 0.2 * boost)
            self.light_dir = np.array([light.get("dir") or [0, 0, 0] for light in self.lights])
            self.light_cone = np.array([
                math.cos(math.radians(clamp(light.get("angle", 90), 1, 180) * 0.5))
                if light.get("dir") and not (self.pixel_lights and light.get("kind") == "PointLight") else -1
                for light in self.lights
            ])
            self.light_surface = np.array([light.get("kind") == "SurfaceLight" and bool(light.get("dir"))
                                           for light in self.lights])
            self._lamps = list(zip(self.light_pos.tolist(), self.light_range.tolist(), self.light_power.tolist(),
                                   self.light_rgb.tolist(), self.light_dir.tolist(), self.light_cone.tolist(),
                                   self.light_surface.tolist()))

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
        scale = depth * self.tanHalfV
        px = (cx / (scale * self.aspect) * 0.5 + 0.5) * self.width
        py = (0.5 - cy / scale * 0.5) * self.height
        LIM = 1e6
        if not (-LIM <= px <= LIM and -LIM <= py <= LIM):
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
        if self.lighting.aerial:
            return self.lighting.fog_factor(depth)
        if self.fog_end >= 2000 or self.fog_end <= self.fog_start:
            return 0.0
        return clamp((depth - self.fog_start) / (self.fog_end - self.fog_start), 0.0, 1.0)

    def nearby_lights(self, pos, radius):
        if not self.lights:
            return None
        delta = self.light_pos - pos
        ids = np.flatnonzero(np.sum(delta * delta, axis=1) < (self.light_range + radius) ** 2)
        return ids if ids.size else None

    def _few_lights(self, pos, n, nearby):
        red = green = blue = 0.0
        for i in nearby:
            p, reach, power, rgb, direction, cone, surface = self._lamps[i]
            x, y, z = p[0] - pos[0], p[1] - pos[1], p[2] - pos[2]
            distance = math.sqrt(x * x + y * y + z * z)
            if distance >= reach:
                continue
            length = max(distance, 1e-6)
            x, y, z = x / length, y / length, z / length
            spread = 1.0
            if cone >= 0:
                angle = -(x * direction[0] + y * direction[1] + z * direction[2])
                if surface:
                    width = math.degrees(math.acos(cone)) / 90.0
                    spread = clamp(angle) ** (0.3 / max(width, 0.05))
                else:
                    spread = clamp((angle - cone) / max(0.05, 0.25 * (1 - cone)))
            incidence = clamp(x * n[0] + y * n[1] + z * n[2], 0.12, 1)
            weight = (1 - distance / reach) ** 2 * (power * spread * incidence)
            red += weight * rgb[0]
            green += weight * rgb[1]
            blue += weight * rgb[2]
        return red, green, blue

    def _local_lights(self, positions, normals, nearby):
        delta = self.light_pos[nearby] - positions[:, None, :]
        dist = np.linalg.norm(delta, axis=2)
        unit = delta / np.maximum(dist[:, :, None], 1e-6)
        angle = -np.einsum("ijk,jk->ij", unit, self.light_dir[nearby])
        spread = lighting_fx.light_spread(angle, self.light_cone[nearby], self.light_surface[nearby])
        weight = np.maximum(0, 1 - dist / self.light_range[nearby]) ** 2
        incidence = np.einsum("ijk,ik->ij", unit, normals)
        weight *= self.light_power[nearby] * spread * np.clip(incidence, 0.12, 1)
        rgb = self.light_rgb[nearby]
        if len(nearby) <= 4:
            return weight @ rgb
        strongest = np.argsort(weight, axis=1)[:, -4:]
        return np.einsum("ij,ijk->ik", np.take_along_axis(weight, strongest, axis=1), rgb[strongest])

    def lit_color(self, base01, n, material, pos=None, nearby=None):
        if material in ("Neon", "Glow"):
            return self.lighting.expose(base01)
        key = (base01, n, material, self.sun_visible) if nearby is None and material not in SHINY_MATERIALS else None
        if key in self._lit:
            return self._lit[key]
        diffuse = max(0.0, n[0] * self.sun[0] + n[1] * self.sun[1] + n[2] * self.sun[2])
        if material in MATTE_MATERIALS:
            diffuse *= 0.88 + 0.24 * diffuse
        diffuse *= self.sun_visible
        ambient = self.lighting.ambient(self.ambient, n)
        exposure = self.lighting.exposure
        sun = tuple(c * diffuse * self.brightness for c in self.sun_color)
        ambient_base = base01
        if self.night:
            # Lift dark material values in ambient fill to keep detail visible between lamps.
            ambient_base = tuple(lerp(c, math.sqrt(clamp(c)), self.night) for c in base01)
        local = (0, 0, 0)
        if nearby is not None:
            if len(nearby) <= 4:
                local = self._few_lights(pos, n, nearby)
            else:
                local = self._local_lights(np.asarray([pos]), np.asarray([n]), nearby)[0]
        spec = 0.0
        if material in SHINY_MATERIALS and diffuse > 0 and pos is not None:
            view = tuple(a - b for a, b in zip(self.cpos, pos))
            view_len = max(1e-6, math.hypot(*view))
            half = tuple(self.sun[i] + view[i] / view_len for i in range(3))
            spec = 0.28 * max(0.0, sum(a * b for a, b in zip(n, half)) / max(1e-6, math.hypot(*half))) ** 18
        lit = tuple([1 - math.exp(-(ambient_base[i] * ambient[i]
                                   + base01[i] * (sun[i] + local[i]) + spec) * exposure) for i in (0, 1, 2)])
        if key:
            self._lit[key] = lit
        return lit

    def lit_color_batch(self, base01, normals, material, positions=None, nearby=None):
        fx = self.lighting
        if material in ("Neon", "Glow"):
            return base01 if fx.exposure == 1 else 1 - (1 - np.clip(base01, 0, 1)) ** fx.exposure
        diffuse = np.maximum(0, normals @ self.sun)
        if material in MATTE_MATERIALS:
            diffuse *= 0.88 + 0.24 * diffuse
        diffuse *= self.sun_visible
        ambient = self.ambient
        if fx.sky_ambient is not None:
            ambient = lerp(np.asarray(fx.ground_ambient), np.asarray(fx.sky_ambient), 0.5 + 0.5 * normals[:, 1:2])
        fill = lerp(base01, np.sqrt(np.clip(base01, 0, 1)), self.night) if self.night else base01
        direct = diffuse[:, None] * self.sun_color * self.brightness
        if nearby is not None:
            chunk = max(1, 262144 // max(1, len(nearby)))
            for start in range(0, len(normals), chunk):
                group = slice(start, start + chunk)
                direct[group] += self._local_lights(positions[group], normals[group], nearby)
        spec = 0.0
        if material in SHINY_MATERIALS and positions is not None and diffuse.any():
            view = self.cpos - positions
            half = self.sun + view / np.maximum(1e-6, np.linalg.norm(view, axis=1, keepdims=True))
            cosine = np.einsum("ij,ij->i", normals, half) / np.maximum(1e-6, np.linalg.norm(half, axis=1))
            spec = (0.28 * np.where(diffuse > 0, np.maximum(0, cosine), 0) ** 18)[:, None]
        return 1 - np.exp(-(fill * ambient + base01 * direct + spec) * fx.exposure)

    def _opaque_shade_batch(self, base01, normals, material, positions, nearby, depths):
        lit = self.lit_color_batch(base01, normals, material, positions, nearby)
        if not self.lighting.aerial and self.fog_start < self.fog_end < 2000:
            fog = np.clip((depths - self.fog_start) / (self.fog_end - self.fog_start), 0, 1)
            lit = lerp(lit, self.fog_color, fog[:, None])
        if np.isnan(lit).any():
            raise ValueError("cannot convert float NaN to integer")
        return np.rint(np.clip(lit, 0, 1) * 255).astype(np.uint8)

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

    def _compute_parts_span(self):
        parts = _as_list(self.snap.get("parts"))
        if not parts:
            return 6.0
        lo = [math.inf, math.inf, math.inf]
        hi = [-math.inf, -math.inf, -math.inf]
        for p in parts:
            pos = p.get("pos")
            if not pos:
                continue
            size = p.get("visualSize") or p.get("size") or [1, 1, 1]
            r = 0.5 * math.hypot(float(size[0]), float(size[1]), float(size[2]))
            for i in range(3):
                v = float(pos[i])
                if v - r < lo[i]:
                    lo[i] = v - r
                if v + r > hi[i]:
                    hi[i] = v + r
        if lo[0] == math.inf:
            return 6.0
        return math.hypot(hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2])

    def _geom_gap_at_depth(self, depth):
        base = np.float32(self._effective_geom_gap)
        if self._is_viewport_renderer:
            return base
        return np.clip(np.maximum(base, depth * np.float32(0.0004)), base, np.float32(0.08))

    def _reset_buffers(self, rgba):
        self.opaque_edges = []
        self.trans_faces = []
        self.billboards = []
        self.highlights = list(_as_list((self.snap.get("fx") or {}).get("highlights")))
        if self.highlight_geom:
            overlay = self.snap.get("geomOverlay") or {}
            if self.geom_gap is not None:
                self._effective_geom_gap = self.geom_gap
            elif overlay.get("gap") is not None:
                self._effective_geom_gap = float(overlay["gap"])
            elif self._is_viewport_renderer:
                self._effective_geom_gap = clamp(self._compute_parts_span() * 0.0035, 0.018, 0.06)
            else:
                self._effective_geom_gap = 0.025
            comp_parts = _as_list(overlay.get("componentClipParts"))
            if comp_parts:
                self.highlights.append({
                    "parts": list(comp_parts),
                    "fill": [1.0, 0.15, 0.18],
                    "fillTransparency": 0.72,
                    "outline": [1.0, 0.12, 0.18],
                    "outlineTransparency": 0.0,
                    "alwaysOnTop": True,
                })
            turn_parts = _as_list(overlay.get("turntableClipParts"))
            if turn_parts:
                self.highlights.append({
                    "parts": list(turn_parts),
                    "fill": [0.1, 0.9, 1.0],
                    "fillTransparency": 0.72,
                    "outline": [0.0, 0.95, 1.0],
                    "outlineTransparency": 0.0,
                    "alwaysOnTop": True,
                })
            self.part_id_buf = np.full((self.height, self.width), -1, dtype=np.int32)
            self.nbuf = np.zeros((self.height, self.width, 3), dtype=np.float32)
            self.zfight_mask = np.zeros((self.height, self.width), dtype=bool)
            self._track_trans_zfight = True
        else:
            self.part_id_buf = None
            self.nbuf = None
            self.zfight_mask = None
            self._track_trans_zfight = False
        self._trans_zbuf = None
        self._trans_part_id = None
        self._trans_nbuf = None
        self.highlight_of = {}
        for i, h in enumerate(self.highlights):
            for part in h["parts"]:
                self.highlight_of.setdefault(part, []).append(i)
        self.highlight_shapes = [[] for _ in self.highlights]
        self.rgba = rgba
        self.emissive = None
        self.zbuf = np.zeros((self.height, self.width), dtype=np.float32)
        self.owner = np.zeros((self.height, self.width), dtype=np.int32)
        self.part_index = 0
        self.faces, self.face_colors, self.glowing = {}, {}, set()
        self.gradients, self._meshes = {}, {}
        self.surfaces, self.normal_planes = {}, {}
        self.texels = None
        self._texture_batches = []
        self._pending_triangles = []
        self.lighting.balls.clear()
        self._mesh_batches = []
        self._face_extra = 0
        self._xs = np.arange(self.width, dtype=np.float64) + 0.5
        self._ys = np.arange(self.height, dtype=np.float64) + 0.5
        self._flat_z = memoryview(self.zbuf).cast("B").cast("f")
        self._flat_owner = memoryview(self.owner).cast("B").cast("i")

    def _draw_zfight_overlay(self):
        if not self.highlight_geom or self.zfight_mask is None or not self.zfight_mask.any():
            return
        ys, xs = np.nonzero(self.zfight_mask)
        checker = (((xs // 4) + (ys // 4)) & 1) == 0
        ym1, xm1 = ys[checker], xs[checker]
        ym2, xm2 = ys[~checker], xs[~checker]
        if ym1.size:
            self.rgba[ym1, xm1] = (255, 0, 220, 255)
        if ym2.size:
            self.rgba[ym2, xm2] = (40, 0, 55, 255)

    def _draw_translucent(self):
        for _, kind, payload in sorted(self.trans_faces, key=lambda t: -t[0]):
            if kind == "poly":
                self._raster_poly_alpha(*payload)
            elif kind == "poly_back":
                self._raster_poly_alpha(*payload, draw_color=False)
            elif kind == "ball":
                self._raster_ball(*payload, is_opaque=False)
            elif kind == "beam":
                self._raster_beam(*payload)
            elif kind == "particles":
                self._raster_particles(*payload)
            elif kind == "sprite":
                self._raster_sprite(*payload)
            elif kind == "surface":
                self._raster_surface(*payload)

    def render(self):
        self._reset_buffers(self.draw_sky())
        self.draw_parts()
        self._draw_opaque_edges()
        lighting_fx.finish_opaque(self)
        self.on_top = []
        self.draw_fx()
        self._draw_translucent()
        self._draw_highlights()
        self._draw_zfight_overlay()
        for _, payload in sorted(self.on_top, key=lambda t: -t[0]):
            self._raster_surface(*payload)
        if self.emissive is not None:
            glow_size = (max(1, self.width // 4), max(1, self.height // 4))
            emission = Image.fromarray(self.emissive, "RGB").resize(glow_size, Image.Resampling.BOX)
            glow = emission.filter(ImageFilter.GaussianBlur(2)).resize((self.width, self.height), Image.Resampling.BILINEAR)
            self.rgba[:, :, :3] = np.minimum(255, self.rgba[:, :, :3] + np.asarray(glow) * 0.48).astype(np.uint8)
        lighting_fx.post_process(self)
        canvas = self.draw_sorted(Image.fromarray(self.rgba, "RGBA"), self.billboards)
        canvas = self.draw_gui(canvas)
        if not self.no_telemetry:
            canvas = self.draw_telemetry(canvas)
        return canvas

    @staticmethod
    def draw_sorted(canvas, items):
        for _, fn in sorted(items, key=lambda t: t[0]):
            canvas = fn(canvas)
        return canvas

    # -- sky / ground ------------------------------------------------------

    def draw_sky(self):
        hor = self.horizon_row()
        visible = int(clamp(hor, 0, self.height))
        sky = build_sky(self.clock, self.height, self.width, self.lighting.stars, visible)
        rgba = lighting_fx.paint_sky(self, sky)
        if hor < self.height:
            self.fill_ground(rgba, hor)
        if self.lighting.exposure != 1:
            canvas = Image.fromarray(rgba)
            lighting_fx.expose_backdrop(self, canvas)
            rgba = np.array(canvas)
        return rgba

    def fill_ground(self, rgba, horizon_row):
        top = int(max(0, horizon_row))
        h = self.height
        if top >= h:
            return
        _, hor_col = sky_palette(self.clock)
        ground = np.array(mix3((0.32, 0.34, 0.37), hor_col, 0.75 * self.night))
        band = min(h - top, 26)
        colors = lerp(ground, hor_col, 1 - np.arange(band)[:, None] / 26)
        rgba[top:top + band, :, :3] = np.rint(colors * 255).astype(np.uint8)[:, None]
        rgba[top + band:].view(np.uint32).fill(np.array((*c255(ground), 255), np.uint8).view(np.uint32)[0])
        self._draw_grid(rgba)

    def _draw_grid(self, rgba):
        x = np.arange(-60, 61, 2)
        lines = np.zeros((len(x), 2, 3))
        lines[:, :, 0] = x[:, None]
        lines[:, :, 2] = (-60, 60)
        points = np.concatenate((lines, lines[:, :, ::-1])) - self.cpos
        axes = np.array([self.right, self.up, self.look])
        cam = (points[:, :, 0:1] * axes[:, 0] + points[:, :, 1:2] * axes[:, 1] + points[:, :, 2:3] * axes[:, 2])
        cam = cam[(cam[:, :, 2] >= NEAR).any(axis=1)]
        rows, ends = np.nonzero(cam[:, :, 2] < NEAR)
        a, b = cam[rows, 0], cam[rows, 1]
        t = (NEAR - a[:, 2]) / (b[:, 2] - a[:, 2])
        cam[rows, ends, :2] = lerp(a[:, :2], b[:, :2], t[:, None])
        cam[rows, ends, 2] = NEAR
        scale = cam[:, :, 2] * self.tanHalfV
        px = (cam[:, :, 0] / (scale * self.aspect) * 0.5 + 0.5) * self.width
        py = (0.5 - cam[:, :, 1] / scale * 0.5) * self.height
        xy = np.clip(np.stack([px, py], axis=2), -1e6, 1e6).astype(np.int64)
        keep = ((xy.max(axis=1) >= 0) & (xy.min(axis=1) < (self.width, self.height))).all(axis=1)
        for ((x0, y0), (x1, y1)), depth in zip(xy[keep].tolist(), cam[keep, :, 2].mean(axis=1)):
            if int((1 - self.fog_factor(depth)) * 140) <= 2:
                continue
            steep = abs(y1 - y0) > abs(x1 - x0)
            if steep:
                x0, y0, x1, y1 = y0, x0, y1, x1
            target = rgba.swapaxes(0, 1) if steep else rgba
            xs = np.arange(max(0, min(x0, x1)), min(target.shape[1], max(x0, x1) + 1))
            length = max(1, abs(x1 - x0))
            rise = (abs(xs - x0) * abs(y1 - y0) + length // 2) // length
            ys = y0 + rise if y1 >= y0 else y0 - rise
            valid = (ys >= 0) & (ys < target.shape[0])
            target[ys[valid], xs[valid], :3] = (102, 108, 112)

    # -- parts -------------------------------------------------------------

    def draw_parts(self):
        parts = self.snap.get("parts")
        if isinstance(parts, dict) and "rows" in parts:
            self._draw_packed_parts(parts)
            self._color_faces()
            return
        extra = 0
        for self.part_index, part in enumerate(_as_list(parts)):
            self._face_extra = extra
            self.add_part(part)
            extra += self._extra_faces(part.get("mesh"))
        self._color_faces()

    def _face_id(self, number):
        return self.part_index * FACES_PER_PART + self._face_extra + number + 1

    def _extra_faces(self, mesh):
        loaded = self._mesh_of(mesh)
        return max(0, len(loaded.triangles) - FACES_PER_PART) if loaded else 0

    def _mesh_of(self, mesh):
        if not mesh or mesh.get("kind") not in TRIANGLE_MESH_KINDS or (mesh["kind"] == "FileMesh" and not mesh.get("file")):
            return None
        key = id(mesh)
        if key not in self._meshes:
            try:
                if mesh["kind"] == "FileMesh":
                    loaded = mesh_loader.load_mesh(mesh["file"], mesh.get("submesh"))
                else:
                    loaded = mesh_loader.inline_mesh(mesh["verts"], mesh["faces"], mesh.get("faceColors"))
            except Exception as error:
                loaded = None
                message = f"rbxsim render: mesh {mesh.get('file') or mesh['kind']} drawn as a box: {error}"
                if message not in _warned_meshes:
                    _warned_meshes.add(message)
                    print(message, file=sys.stderr)
            self._meshes[key] = loaded
        return self._meshes[key]

    def caster_triangles(self, detail):
        mesh = detail.get("mesh") or {}
        loaded = self._mesh_of(mesh)
        if loaded is None:
            return None
        local, _ = loaded.normalized()
        size = detail.get("visualSize") or detail.get("size") or (1, 1, 1)
        signs = np.sign(np.array(mesh.get("scale") or (1, 1, 1), dtype=np.float64))
        signs[signs == 0] = 1
        extent = np.array([abs(float(v)) for v in size], dtype=np.float64) * signs
        tris = local * extent
        if signs.prod() < 0:
            tris = tris[:, [0, 2, 1]]
        a = tris[:, 0]
        e1 = tris[:, 1] - a
        e2 = tris[:, 2] - a
        normal = np.cross(e1, e2)
        return a, e1, e2, normal

    def _face_color(self, face):
        if face not in self.face_colors:
            color, n, material, world, nearby, depth = self.faces[face]
            if face in self.surfaces and material in SHINY_MATERIALS:
                material = ""
            center = self._face_center(world) if nearby is not None or material in SHINY_MATERIALS else None
            self.face_colors[face] = self._opaque_shade(color, n, material, center, nearby, depth)
        return self.face_colors[face]

    def _color_faces(self):
        self._flush_triangles()
        counts = np.bincount(self.owner.ravel())
        self.used_faces = used = np.flatnonzero(counts).tolist()
        for batch in self._mesh_batches:
            self._color_mesh(counts, *batch)
        self._mesh_batches.clear()
        colors = np.zeros((used[-1] + 1, 4), dtype=np.uint8)
        glows = np.zeros(len(colors), dtype=bool)
        for face in used:
            if face:
                colors[face] = (*self._face_color(face), 255)
                glows[face] = face in self.glowing
        np.copyto(self.rgba.view(np.uint32)[:, :, 0], colors.view(np.uint32)[self.owner, 0], where=self.owner > 0)
        if self.gradients:
            self._color_gradients(len(colors))
        for batch in self._texture_batches:
            self._color_texture(*batch)
        self._texture_batches.clear()
        if glows.any():
            self.emissive = np.where(glows[self.owner][:, :, None], self.rgba[:, :, :3], np.uint8(0))

    def _color_texture(self, first, count, visible, seen, coords, texture):
        if seen[:, :, 2].min() >= NEAR:
            projected = self._mesh_screen(seen)
            x0, y0 = np.maximum(0, np.floor(projected[:, :, :2].min(axis=(0, 1))).astype(int))
            x1, y1 = np.ceil(projected[:, :, :2].max(axis=(0, 1))).astype(int)
        else:
            x0, y0, x1, y1 = 0, 0, self.width, self.height
        owners = self.owner[y0:y1, x0:x1]
        rows, cols = np.nonzero((owners >= first) & (owners < first + count))
        slots = np.empty(count, dtype=np.int32)
        slots[visible] = np.arange(len(visible))
        indices = slots[owners[rows, cols] - first]
        rows += y0
        cols += x0
        pixels = rows * self.width + cols
        attributes = np.concatenate((coords, np.ones_like(coords[:, :, :1])), axis=2)
        planes = _perspective_planes(seen, attributes).transpose(1, 2, 0).copy()
        tex = np.ascontiguousarray(texture, dtype=np.uint8)
        h, w = tex.shape[:2]
        samples = tex.view(np.uint32).ravel()
        colors = self.rgba.view(np.uint32).ravel()
        if self.texels is None:
            self.texels = np.full(colors.size, 0xffffffff, np.uint32)
        for start in range(0, len(pixels), 32768):
            batch = slice(start, start + 32768)
            at, ids = pixels[batch], indices[batch]
            x = (self._xs.take(cols[batch]) - self.width * 0.5) / self.scale
            y = (self.height * 0.5 - self._ys.take(rows[batch])) / self.scale
            a, b, c = planes[2]
            inverse = a.take(ids) * x + b.take(ids) * y + c.take(ids)
            uv = []
            for (a, b, c), size in zip(planes, (w, h)):
                value = (a.take(ids) * x + b.take(ids) * y + c.take(ids)) * size / inverse
                uv.append(np.floor(value + 1e-9).astype(np.intp) % size)
            picked = samples.take(uv[1] * w + uv[0])
            self.texels[at] = picked
            out = colors.take(at).view(np.uint8).reshape(-1, 4)
            tint = picked.view(np.uint8).reshape(-1, 4)
            out[:, :3] = (out[:, :3].astype(np.uint16) * tint[:, :3] + 127) // 255
            colors[at] = out.view(np.uint32).ravel()

    def _color_gradients(self, count):
        ids = [face for face in self.gradients if face < count]
        if not ids:
            return
        slot_of = np.full(count, -1, dtype=np.int32)
        slot_of[ids] = np.arange(len(ids))
        slot = slot_of[self.owner]
        ys, xs = np.nonzero(slot >= 0)
        planes = np.array([self.gradients[face] for face in ids])[slot[ys, xs]]
        values = planes[:, :, 0] * (xs + 0.5)[:, None] + planes[:, :, 1] * (ys + 0.5)[:, None] + planes[:, :, 2]
        self.rgba[ys, xs, :3] = np.rint(np.clip(values, planes[:, :, 3], planes[:, :, 4])).astype(np.uint8)

    def _draw_packed_parts(self, parts):
        rows, details = parts["rows"], parts["details"]
        extras = sorted((int(i), self._extra_faces(d["mesh"])) for i, d in details.items() if d.get("mesh"))
        mesh_at = [i for i, _ in extras]
        extra_before = [0]
        for _, extra in extras:
            extra_before.append(extra_before[-1] + extra)
        half = rows[:, 3:6] * 0.5
        ball = rows[:, 19] == 1
        half[ball] = half[ball].max(axis=1, keepdims=True)
        for i, detail in details.items():
            idx = int(i)
            mesh = detail.get("mesh") or {}
            if self._mesh_of(mesh) is not None:
                if detail.get("visualSize"):
                    half[idx] = np.abs(np.array(detail["visualSize"], dtype=np.float64)) * 0.5
                ball[idx] = False
            elif mesh.get("kind") in MESH_SHAPES:
                if detail.get("visualSize"):
                    half[idx] = np.abs(np.array(detail["visualSize"], dtype=np.float64)) * 0.5
                else:
                    half[idx] = np.abs(half[idx] * np.array(mesh.get("scale", [1, 1, 1]), dtype=np.float64))
                ball[idx] = MESH_SHAPES[mesh["kind"]] == "Ball"
                if ball[idx]:
                    half[idx] = half[idx].max()
        camera = np.array([self.right, self.up, self.look]).T
        center = (rows[:, :3] - self.cpos) @ camera
        cx, cy, cz = center.T
        slack = 1e-6 * (1 + np.abs(center).sum(axis=1) + half.sum(axis=1))
        rad = np.sqrt((half ** 2).sum(axis=1)) + slack
        outside = ((cz + rad < NEAR)
                   | (np.abs(cx) > cz * self.tanHalfH + rad * self.secH)
                   | (np.abs(cy) > cz * self.tanHalfV + rad * self.secV))
        index = np.flatnonzero(~outside)
        if not index.size:
            return
        axes = rows[index, 6:15].reshape(-1, 3, 3)
        axes[ball[index]] = np.eye(3)
        reach = (axes @ camera) * half[index][:, :, None]
        corners = center[index][:, None, :] + BOX_CORNERS @ reach
        near = corners[:, :, 2].min(axis=1) - slack[index]
        depth = np.maximum(corners[:, :, 2], NEAR)
        x = (corners[:, :, 0] / (depth * self.tanHalfH) * 0.5 + 0.5) * self.width
        y = (0.5 - corners[:, :, 1] / (depth * self.tanHalfV) * 0.5) * self.height
        left, top = [np.clip(np.floor(v.min(axis=1)) - 2, 0, end) for v, end in ((x, self.width), (y, self.height))]
        right, bottom = [np.clip(np.ceil(v.max(axis=1)) + 2, 0, end) for v, end in ((x, self.width), (y, self.height))]
        testable = near > NEAR
        nearest = np.where(testable, 1 / np.maximum(near, NEAR), np.inf)
        bounds = np.stack([left, right, top, bottom], axis=1)
        bounds[~testable] = 0, 1, 0, 1
        order = np.argsort(near, kind="stable")
        done = []
        shape_owners = [[] for _ in self.highlights]
        for i, x0, x1, y0, y1, w, r in zip(index[order].tolist(), *bounds[order].astype(np.int64).T.tolist(),
                                           nearest[order].tolist(), rows[index[order]].tolist()):
            part_id = str(int(r[21])) if r[21] >= 0 else ""
            marks = self.highlight_of.get(part_id, ())
            if not marks and (x0 >= x1 or y0 >= y1 or self._covered(x0, x1, y0, y1, w)):
                continue
            self.part_index, self.opaque_edges, self.trans_faces = i, [], []
            self._face_extra = extra_before[bisect.bisect_left(mesh_at, i)]
            self.add_part({"pos": r[0:3], "size": r[3:6], "right": r[6:9], "up": r[9:12], "look": r[12:15],
                           "color": r[15:18], "transparency": r[18], "shape": PACKED_SHAPES[int(r[19])],
                           "material": parts["materials"][int(r[20])], "id": part_id, **details.get(str(i), {})})
            done.append((i, self.opaque_edges, self.trans_faces))
            for highlight in marks:
                owners = shape_owners[highlight]
                owners.extend([i] * (len(self.highlight_shapes[highlight]) - len(owners)))
        done.sort(key=lambda entry: entry[0])
        self.opaque_edges = [edge for entry in done for edge in entry[1]]
        self.trans_faces = [face for entry in done for face in entry[2]]
        for shapes, owners in zip(self.highlight_shapes, shape_owners):
            shapes[:] = [shape for _, shape in sorted(zip(owners, shapes), key=lambda pair: pair[0])]

    def add_part(self, part):
        shape = part.get("shape", "Block")
        raw_pos = part.get("pos")
        raw_size = part.get("size", [1, 1, 1])
        if raw_pos is None or any(v is None for v in raw_pos) or any(v is None for v in raw_size):
            return
        pos = tuple(map(float, raw_pos))
        size = tuple(map(float, raw_size))
        if not (all(math.isfinite(v) for v in pos) and all(math.isfinite(v) for v in size)):
            return
        mesh = part.get("mesh") or {}
        triangle_mesh = self._mesh_of(mesh)
        if triangle_mesh is not None:
            size = tuple(abs(float(v)) for v in part.get("visualSize") or size)
        elif mesh.get("kind") in MESH_SHAPES:
            shape = MESH_SHAPES[mesh["kind"]]
            size = part.get("visualSize") or [v * s for v, s in zip(size, mesh.get("scale", [1, 1, 1]))]
            size = tuple(abs(v) for v in size)
        cx, cy, cz = self.camspace(pos)
        rad = 0.5 * math.hypot(*size)
        if (cz + rad < NEAR
                or abs(cx) > cz * self.tanHalfH + rad * self.secH
                or abs(cy) > cz * self.tanHalfV + rad * self.secV):
            return
        raw_right = part.get("right", [1, 0, 0])
        raw_up = part.get("up", [0, 1, 0])
        raw_look = part.get("look", [0, 0, -1])
        if any(v is None for v in raw_right) or any(v is None for v in raw_up) or any(v is None for v in raw_look):
            return
        right = tuple(map(float, raw_right))
        up = tuple(map(float, raw_up))
        look = tuple(map(float, raw_look))
        if not (all(math.isfinite(v) for v in right) and all(math.isfinite(v) for v in up) and all(math.isfinite(v) for v in look)):
            return
        color = tuple(map(float, part.get("color", [0.8, 0.8, 0.8])))
        transparency = float(part.get("transparency", 0.0))
        alpha = int(round((1.0 - transparency) * 255.0))
        if alpha <= 0:
            return
        material = part.get("mat") or part.get("material") or ""
        emissive = material in ("Neon", "Glow")
        pbr = part.get("pbr") or {}
        if triangle_mesh is None and pbr.get("color") is not None:
            color = tuple(c * t for c, t in zip(color, pbr["color"]))
        nearby = None if alpha >= 255 and self.pixel_lights else self.nearby_lights(pos, rad)
        hl_indices = self.highlight_of.get(part.get("id"))
        silhouettes = [self.highlight_shapes[i] for i in hl_indices] if hl_indices else None

        if triangle_mesh is not None:
            self.add_mesh(triangle_mesh, mesh, pos, size, (right, up, look), color, alpha, material, nearby, silhouettes,
                          pbr)
            return

        surface = None
        if alpha >= 255 and not self._is_viewport_renderer:
            surface = lighting_fx.surface_properties(material, pbr, None, self.lighting.modern)
        local_faces = None
        if (shape or "").lower() not in ("ball", "sphere"):
            points, local_faces, inside = shape_mesh(shape, size)
        if not local_faces:
            if surface:
                self.surfaces.update(dict.fromkeys(range(self._face_id(0), self._face_id(3)), surface))
            self.add_ball(pos, size, color, alpha, material, nearby, silhouettes, part_id=self.part_index)
            return

        decals = _as_list(part.get("decals"))
        smooth = shape in ("MeshSphere", "MeshHead")
        corners = [self.local_to_world(pos, right, up, look, point) for point in points]
        inside = self.local_to_world(pos, right, up, look, inside)
        cam_corners = [self.camspace(point) for point in corners]
        in_front = all([c[2] >= NEAR for c in cam_corners])
        if in_front:
            screen = [(*self._project_cs(c)[:2], 1.0 / c[2]) for c in cam_corners]
        for number, lf in enumerate(local_faces):
            world = [corners[i] for i in lf]
            n = self._face_normal(world, inside)
            if n is None:
                continue
            vx = world[0][0] - self.cpos[0]
            vy = world[0][1] - self.cpos[1]
            vz = world[0][2] - self.cpos[2]
            backfacing = (n[0] * vx + n[1] * vy + n[2] * vz) >= 0
            if backfacing and not (alpha < 255 and self.highlight_geom):
                continue
            clipped = [cam_corners[i] for i in lf]
            if in_front:
                verts = [screen[i] for i in lf]
            else:
                clipped = self.clip_near(clipped)
                if len(clipped) < 3:
                    continue
                verts = [(*self._project_cs(c)[:2], 1.0 / c[2]) for c in clipped]
            # A pixel's screen footprint extends from its index to the next index.
            xs, ys = [v[0] for v in verts], [v[1] for v in verts]
            left, rightmost, top, bottom = min(xs), max(xs), min(ys), max(ys)
            if rightmost < 0 or left >= self.width or bottom < 0 or top >= self.height:
                continue
            if backfacing:
                depth = sum([c[2] for c in clipped]) / len(clipped)
                self.trans_faces.append((depth, "poly_back", (verts, (0, 0, 0), alpha, None, None, False, self.part_index, n)))
                continue
            for shapes in silhouettes or ():
                shapes.append(verts)
            if self._covered(int(left) - 1, int(rightmost) + 3, int(top) - 1, int(bottom) + 3, max([v[2] for v in verts])):
                continue
            depth = sum([c[2] for c in clipped]) / len(clipped)
            if alpha >= 255:
                face = self._face_id(number)
                self.faces[face] = color, n, material, world, nearby, depth
                if surface:
                    self.surfaces[face] = surface
                if emissive:
                    self.glowing.add(face)
                v0 = verts[0]
                if (self.lighting.modern and not self.highlight_geom
                        and (rightmost - left + 1) * (bottom - top + 1) <= SPAN_LIMIT):
                    for i in range(1, len(verts) - 1):
                        self._pending_triangles.append(((v0, verts[i], verts[i + 1]), face))
                    if len(self._pending_triangles) >= 512:
                        self._flush_triangles()
                else:
                    for i in range(1, len(verts) - 1):
                        self._raster_tri_opaque(v0, verts[i], verts[i + 1], face, n)
                if not smooth and not emissive:
                    slope = self._face_slope(verts)
                    for k in range(len(verts)):
                        self.opaque_edges.append((verts[k], verts[(k + 1) % len(verts)], face, slope))
            else:
                col = self._shade(color, n, material, self._face_center(world), nearby, depth)
                outline = None if smooth or emissive else darker(col)
                self.trans_faces.append((depth, "poly", (verts, col, alpha, outline, None, emissive, self.part_index, n)))
            if decals:
                center = self._face_center(world)
            for decal in decals:
                local_normal = DECAL_NORMALS.get(decal.get("face"))
                if local_normal is None:
                    continue
                normal = self.local_to_world((0, 0, 0), right, up, look, local_normal)
                if sum(a * b for a, b in zip(normal, n)) < 0.96:
                    continue
                patch = [tuple(lerp(center[i], p[i], 0.84) for i in range(3)) for p in world]
                self.add_fx_quad(patch, decal.get("color", [1, 1, 1]),
                                 0.38 * clamp(decal.get("alpha", 1)) * alpha / 255,
                                 bias=0.0002, sort_depth=depth - 1e-4)

    def _mesh_geometry(self, local, pos, extent, axes, mirrored):
        world = pos + (local * extent) @ axes
        if mirrored:
            world = world[:, [0, 2, 1]]
        normal = np.cross(world[:, 1] - world[:, 0], world[:, 2] - world[:, 0])
        length = np.linalg.norm(normal, axis=1)
        normal /= np.maximum(length, 1e-12)[:, None]
        back = np.einsum("ij,ij->i", normal, world[:, 0] - self.cpos) >= 0
        normal[back] *= -1
        seen = (world - self.cpos) @ np.array([self.right, self.up, self.look]).T
        return world, normal, length, back, seen

    def _mesh_screen(self, seen):
        scale = np.maximum(seen[:, :, 2], NEAR)
        x = np.clip((seen[:, :, 0] / (scale * self.tanHalfH) * 0.5 + 0.5) * self.width, -1e6, 1e6)
        y = np.clip((0.5 - seen[:, :, 1] / (scale * self.tanHalfV) * 0.5) * self.height, -1e6, 1e6)
        return np.stack([x, y, 1.0 / scale], axis=2)

    def add_mesh(self, loaded, mesh, pos, size, basis, color, alpha, material, nearby, silhouettes, pbr):
        local, _ = loaded.normalized()
        signs = np.sign(np.array(mesh.get("scale") or (1, 1, 1), dtype=np.float64))
        signs[signs == 0] = 1
        extent = np.array(size) * signs
        axes = np.array(basis)
        axes[2] *= -1
        transform = (np.array(pos), extent, axes, signs.prod() < 0)
        world, normal, length, back, seen = self._mesh_geometry(local, *transform)
        depth = seen[:, :, 2]
        keep = (length > 1e-12) & (depth.max(axis=1) >= NEAR)
        if not (loaded.double_sided or mesh.get("doubleSided")):
            keep &= ~back
        if not keep.any():
            return
        screen = self._mesh_screen(seen)
        x, y = screen[:, :, 0], screen[:, :, 1]
        whole = depth.min(axis=1) >= NEAR
        keep &= ~(whole & ((x.max(axis=1) < 0) | (x.min(axis=1) >= self.width)
                           | (y.max(axis=1) < 0) | (y.min(axis=1) >= self.height)))
        indices = np.flatnonzero(keep)
        if not len(indices):
            return
        triangles = screen[indices]
        if not whole[indices].all():
            crossing = np.flatnonzero(~whole[indices])
            polygons = [self.clip_near(seen[i].tolist()) for i in indices[crossing]]
            repeats = np.ones(len(indices), dtype=np.int64)
            repeats[crossing] = [len(poly) - 2 for poly in polygons]
            indices = np.repeat(indices, repeats)
            triangles = screen[indices]
            starts = np.cumsum(repeats) - repeats
            for start, poly in zip(starts[crossing], polygons):
                verts = [(*self._project_cs(c)[:2], 1.0 / c[2]) for c in poly]
                for i in range(len(verts) - 2):
                    triangles[start + i] = verts[0], verts[i + 1], verts[i + 2]
        for shapes in silhouettes or ():
            shapes.extend([tuple(v) for v in triangle] for triangle in triangles.tolist())
        if alpha >= 255:
            first = self._face_id(0)
            self._raster_batch(triangles, first + indices, normal[indices] if self.highlight_geom else None)
            self._mesh_batches.append((first, loaded, color, material, nearby, transform, mesh, pbr))
            return
        emissive = material in ("Neon", "Glow")
        for number, triangle in zip(indices, triangles.tolist()):
            n = tuple(normal[number].tolist())
            base = tuple(loaded.colors[number].tolist()) if loaded.varied else color
            average = max(NEAR, float(depth[number].mean()))
            center = tuple(world[number].mean(axis=0).tolist())
            col = self._shade(base, n, material, center, nearby, average)
            verts = [tuple(v) for v in triangle]
            self.trans_faces.append((average, "poly", (verts, col, alpha, None, None, emissive, self.part_index, n)))

    def _color_mesh(self, counts, first, loaded, color, material, nearby, transform, mesh, pbr):
        visible = np.flatnonzero(counts[first:first + len(loaded.triangles)])
        if not len(visible):
            return
        faces = (first + visible).tolist()
        base = loaded.colors[visible] if loaded.varied else np.broadcast_to(color, (len(faces), 3))
        if pbr.get("color") is not None:
            base = base * pbr["color"]
        factor = getattr(loaded, "base_color_factor", None)
        if not loaded.varied and factor is not None and not np.allclose(factor, 1):
            baked = (np.allclose(color, loaded.colors[0], atol=1 / 255)
                     and (np.allclose(color, factor, atol=1 / 255)
                          or np.allclose(color, mesh_loader.linear_to_srgb(factor), atol=1 / 255)))
            if not baked:
                base = base * factor
        surface = None
        if not self._is_viewport_renderer:
            surface = lighting_fx.surface_properties(material, pbr, loaded, self.lighting.modern)
            if surface:
                self.surfaces.update(dict.fromkeys(faces, surface))
        local, corner_normals = loaded.normalized()
        points, normals, _, back, seen = self._mesh_geometry(local[visible], *transform)
        coords = _mesh_uvs(loaded, mesh, visible)
        if coords is not None:
            texture = _mesh_texture(loaded, pbr.get("colorMap") or mesh.get("texture"))
            if texture is not None:
                if loaded.varied:
                    base = base * color
                if transform[3]:
                    coords = coords[:, [0, 2, 1]]
                self._texture_batches.append((first, len(loaded.triangles), visible, seen, coords, texture))
        depths = seen[:, :, 2]
        averages = np.maximum(NEAR, depths.mean(axis=1))
        for face, rgb, n, tri, avg in zip(faces, base.tolist(), normals.tolist(), points.tolist(), averages.tolist()):
            self.faces[face] = tuple(rgb), tuple(n), material, tri, nearby, avg

        smooth = np.zeros(len(faces), dtype=bool)
        if material in ("Neon", "Glow"):
            self.glowing.update(faces)
        elif corner_normals is not None:
            _, extent, axes, mirrored = transform
            safe = np.where(np.abs(extent) < 1e-6, 1e-6, extent)
            corners = (corner_normals[visible] / safe) @ axes
            if mirrored:
                corners = corners[:, [0, 2, 1]]
            corners[back] *= -1
            lengths = np.linalg.norm(corners, axis=2, keepdims=True)
            corners = np.where(lengths > 1e-9, corners / np.maximum(lengths, 1e-9), normals[:, None, :])
            verts = self._mesh_screen(seen)[:, :, :2]
            u, v = verts[:, 1] - verts[:, 0], verts[:, 2] - verts[:, 0]
            area = u[:, 0] * v[:, 1] - v[:, 0] * u[:, 1]
            flat = np.abs(corners - normals[:, None]).max(axis=(1, 2)) < 2e-3
            smooth = (depths.min(axis=1) >= NEAR) & (np.abs(area) >= 1) & ~flat
            if surface and smooth.any():
                planes = _perspective_planes(seen[smooth], corners[smooth]).astype(np.float32)
                self.normal_planes.update(zip((first + visible[smooth]).tolist(), planes))

        if surface and material in SHINY_MATERIALS:
            material = ""
        flat = ~smooth
        colors = np.empty((len(faces), 3), dtype=np.uint8)
        if flat.any():
            colors[flat] = self._opaque_shade_batch(base[flat], normals[flat], material, points[flat].mean(axis=1),
                                                    nearby, averages[flat])
        if smooth.any():
            rgb = self._opaque_shade_batch(np.repeat(base[smooth], 3, axis=0), corners[smooth].reshape(-1, 3),
                                           material, points[smooth].reshape(-1, 3), nearby, depths[smooth].ravel())
            rgb = rgb.reshape(-1, 3, 3).astype(np.float64)
            colors[smooth] = rgb[:, 0]
            delta1, delta2 = rgb[:, 1] - rgb[:, 0], rgb[:, 2] - rgb[:, 0]
            u, v, area = u[smooth], v[smooth], area[smooth, None]
            a = (delta1 * v[:, 1:2] - delta2 * u[:, 1:2]) / area
            b = (delta2 * u[:, 0:1] - delta1 * v[:, 0:1]) / area
            c = rgb[:, 0] - a * verts[smooth, 0, 0:1] - b * verts[smooth, 0, 1:2]
            planes = np.stack((a, b, c, rgb.min(axis=1), rgb.max(axis=1)), axis=2)
            self.gradients.update(zip((first + visible[smooth]).tolist(), planes))
        self.face_colors.update(zip(faces, map(tuple, colors.tolist())))

    def _flush_triangles(self):
        if self._pending_triangles:
            triangles, faces = zip(*self._pending_triangles)
            self._pending_triangles.clear()
            self._raster_batch(np.asarray(triangles), np.asarray(faces, np.int32))

    def _raster_spans(self, triangles, faces, area, minx, maxx, miny, maxy):
        x, y, w = triangles.transpose(2, 1, 0)
        tri, rows = lighting_fx._row_spans(miny, maxy + 1)
        low, high = minx.take(tri), maxx.take(tri)
        value = np.zeros(len(rows))
        slope = np.zeros(len(area))
        for k, i, j in ((0, 1, 2), (1, 2, 0), (2, 0, 1)):
            dx, dy = x[j] - x[i], y[j] - y[i]
            e = (rows + 0.5 - y[i].take(tri)) * dx.take(tri)
            step = dy.take(tri)
            origin = x[i].take(tri) - 0.5
            at = origin + (e + EDGE_EPSILON) / np.where(step == 0, 1, step)
            low = np.where(step < 0, np.maximum(low, at), np.where((step == 0) & (e < -EDGE_EPSILON), self.width, low))
            high = np.where(step > 0, np.minimum(high, at), high)
            value += (e + step * origin) * w[k].take(tri)
            slope -= dy * w[k]
        first = np.ceil(np.minimum(low, self.width)).astype(np.intp)
        end = np.floor(np.maximum(high, -1)).astype(np.intp) + 1
        shown = np.flatnonzero(end > first)
        if not shown.size:
            return
        first, counts, tri = first[shown], (end - first)[shown], tri[shown]
        dz = slope[tri] / area[tri]
        start = value[shown] / area[tri] + dz * first
        pixel, steps = lighting_fx._span_pixels(rows[shown] * self.width + first, counts)
        invz = (np.repeat(start, counts) + np.repeat(dz, counts) * steps).astype(np.float32)
        self._write_samples(pixel, invz, np.repeat(faces[tri], counts))

    def _write_samples(self, pixel, invz, faces):
        zbuf, owner = self.zbuf.ravel(), self.owner.ravel()
        owner[pixel[invz > zbuf[pixel]]] = np.iinfo(owner.dtype).max
        np.maximum.at(zbuf, pixel, invz)
        wins = invz == zbuf[pixel]
        np.minimum.at(owner, pixel[wins], faces[wins])

    def _raster_batch(self, triangles, faces, normals=None):
        if self.highlight_geom:
            normals = normals if normals is not None else [None] * len(faces)
            for (v0, v1, v2), face, normal in zip(triangles.tolist(), faces.tolist(), normals):
                self._raster_tri_opaque(v0, v1, v2, face, normal)
            return
        x, y, w = triangles[:, :, 0], triangles[:, :, 1], triangles[:, :, 2]
        area = (x[:, 1] - x[:, 0]) * (y[:, 2] - y[:, 0]) - (y[:, 1] - y[:, 0]) * (x[:, 2] - x[:, 0])
        triangles = np.where((area < 0)[:, None, None], triangles[:, [0, 2, 1]], triangles)
        area = np.abs(area)
        x, y, w = triangles[:, :, 0], triangles[:, :, 1], triangles[:, :, 2]
        minx = np.maximum(0, np.ceil(x.min(axis=1) - 0.5 - EDGE_EPSILON)).astype(np.int64)
        maxx = np.minimum(self.width - 1, np.floor(x.max(axis=1) - 0.5 + EDGE_EPSILON)).astype(np.int64)
        miny = np.maximum(0, np.ceil(y.min(axis=1) - 0.5 - EDGE_EPSILON)).astype(np.int64)
        maxy = np.minimum(self.height - 1, np.floor(y.max(axis=1) - 0.5 + EDGE_EPSILON)).astype(np.int64)
        shown = (area >= 1e-4) & (minx <= maxx) & (miny <= maxy)
        boxes = np.where(shown, (maxx - minx + 1) * (maxy - miny + 1), 0)
        limit = SPAN_LIMIT if self.lighting.modern else SMALL_TRIANGLE
        for i in np.flatnonzero(boxes > limit).tolist():
            self._raster_tri_opaque(*triangles[i].tolist(), int(faces[i]))
        small = np.flatnonzero((boxes > 0) & (boxes <= limit))
        if self.lighting.modern:
            for start in range(0, len(small), 256):
                group = small[start:start + 256]
                self._raster_spans(triangles[group], faces[group], area[group], minx[group], maxx[group],
                                   miny[group], maxy[group])
            return
        for start in range(0, len(small), 2048):
            group = small[start:start + 2048]
            counts = boxes[group]
            which = np.repeat(group, counts)
            step = np.arange(counts.sum()) - np.repeat(np.cumsum(counts) - counts, counts)
            width = (maxx - minx + 1)[which]
            col, row = minx[which] + step % width, miny[which] + step // width
            px, py = col + 0.5, row + 0.5
            (x0, x1, x2), (y0, y1, y2) = x[which].T, y[which].T
            e0 = (x2 - x1) * (py - y1) - (y2 - y1) * (px - x1)
            e1 = (x0 - x2) * (py - y2) - (y0 - y2) * (px - x2)
            e2 = (x1 - x0) * (py - y0) - (y1 - y0) * (px - x0)
            inside = np.flatnonzero((e0 >= -EDGE_EPSILON) & (e1 >= -EDGE_EPSILON) & (e2 >= -EDGE_EPSILON))
            which = which[inside]
            w0, w1, w2 = w[which].T
            invz = ((e0[inside] * w0 + e1[inside] * w1 + e2[inside] * w2) * (1.0 / area[which])).astype(np.float32)
            pixel = row[inside] * self.width + col[inside]
            self._write_samples(pixel, invz, faces[which])

    @staticmethod
    def _face_center(world):
        return tuple(sum(p[i] for p in world) / len(world) for i in range(3))

    def _shade(self, color, n, material, center, nearby, depth):
        return c255(mix3(self.lit_color(color, n, material, center, nearby), self.fog_color, self.fog_factor(depth)))

    def _opaque_shade(self, color, n, material, center, nearby, depth):
        if self.lighting.aerial:
            return c255(self.lit_color(color, n, material, center, nearby))
        return self._shade(color, n, material, center, nearby, depth)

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

    def _blend_emission(self, y0, y1, x0, x1, mask, col, alpha):
        if self.emissive is None:
            self.emissive = np.zeros((self.height, self.width, 3), dtype=np.uint8)
        self._blend_rgb(self.emissive[y0:y1, x0:x1], mask, col, alpha)

    def _raster_tri_opaque(self, v0, v1, v2, face, normal=None):
        x0, y0, w0 = v0
        x1, y1, w1 = v1
        x2, y2, w2 = v2
        area = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0)
        if area < 0.0:
            x1, y1, w1, x2, y2, w2 = x2, y2, w2, x1, y1, w1
            area = -area
        if area < 1e-4:
            return
        minx = max(0, math.ceil(min(x0, x1, x2) - 0.5 - EDGE_EPSILON))
        maxx = min(self.width - 1, math.floor(max(x0, x1, x2) - 0.5 + EDGE_EPSILON))
        miny = max(0, math.ceil(min(y0, y1, y2) - 0.5 - EDGE_EPSILON))
        maxy = min(self.height - 1, math.floor(max(y0, y1, y2) - 0.5 + EDGE_EPSILON))
        if minx > maxx or miny > maxy:
            return
        if not self.highlight_geom and (maxx - minx + 1) * (maxy - miny + 1) <= SMALL_TRIANGLE:
            self._raster_tri_small(x0, y0, w0, x1, y1, w1, x2, y2, w2, 1.0 / area,
                                   minx, maxx, miny, maxy, face)
            return
        nearest = max(w0, w1, w2)
        for left, right, top, bottom in self._tiles(x0, y0, x1, y1, x2, y2, minx, maxx, miny, maxy):
            if not self._covered(left, right + 1, top, bottom + 1, nearest):
                self._raster_tri_tile(x0, y0, w0, x1, y1, w1, x2, y2, w2, area, left, right, top, bottom, face, normal)

    @staticmethod
    def _tiles(x0, y0, x1, y1, x2, y2, minx, maxx, miny, maxy):
        if maxx - minx < TILE_WIDTH and maxy - miny < TILE_HEIGHT:
            yield minx, maxx, miny, maxy
            return
        edges = ((x2 - x1, y2 - y1, x1, y1), (x0 - x2, y0 - y2, x2, y2), (x1 - x0, y1 - y0, x0, y0))
        for top in range(miny, maxy + 1, TILE_HEIGHT):
            bottom = min(maxy, top + TILE_HEIGHT - 1)
            for left in range(minx, maxx + 1, TILE_WIDTH):
                right = min(maxx, left + TILE_WIDTH - 1)
                for dx, dy, ex, ey in edges:
                    if (max(dx * (top + 0.5 - ey), dx * (bottom + 0.5 - ey))
                            < min(dy * (left + 0.5 - ex), dy * (right + 0.5 - ex)) - EDGE_EPSILON):
                        break
                else:
                    yield left, right, top, bottom

    def _raster_tri_small(self, x0, y0, w0, x1, y1, w1, x2, y2, w2, scale, minx, maxx, miny, maxy, face):
        dx0, dy0, dx1, dy1, dx2, dy2 = x2 - x1, y2 - y1, x0 - x2, y0 - y2, x1 - x0, y1 - y0
        columns = [(dy0 * (x + 0.5 - x1), dy1 * (x + 0.5 - x2), dy2 * (x + 0.5 - x0))
                   for x in range(minx, maxx + 1)]
        zbuf, owner = self._flat_z, self._flat_owner
        for row in range(miny, maxy + 1):
            y = row + 0.5
            r0, r1, r2 = dx0 * (y - y1), dx1 * (y - y2), dx2 * (y - y0)
            i = row * self.width + minx - 1
            inside = False
            for c0, c1, c2 in columns:
                i += 1
                if r0 >= c0 - EDGE_EPSILON and r1 >= c1 - EDGE_EPSILON and r2 >= c2 - EDGE_EPSILON:
                    inside = True
                    invz = ((r0 - c0) * w0 + (r1 - c1) * w1 + (r2 - c2) * w2) * scale
                    before = zbuf[i]
                    if invz > before * 0.9999998:
                        zbuf[i] = invz
                        now = zbuf[i]
                        if now > before or now == before and owner[i] > face:
                            owner[i] = face
                        else:
                            zbuf[i] = before
                elif inside:
                    break

    def _raster_tri_tile(self, x0, y0, w0, x1, y1, w1, x2, y2, w2, area, minx, maxx, miny, maxy, face, normal=None):
        xs = self._xs[minx:maxx + 1][None, :]
        ys = self._ys[miny:maxy + 1][:, None]
        e0 = (x2 - x1) * (ys - y1) - (y2 - y1) * (xs - x1)
        e1 = (x0 - x2) * (ys - y2) - (y0 - y2) * (xs - x2)
        e2 = (x1 - x0) * (ys - y0) - (y1 - y0) * (xs - x0)
        mask = (e0 >= -EDGE_EPSILON) & (e1 >= -EDGE_EPSILON) & (e2 >= -EDGE_EPSILON)
        if not mask.any():
            return
        e0 *= w0
        e1 *= w1
        e2 *= w2
        e0 += e1
        e0 += e2
        e0 *= 1.0 / area
        invz = e0.astype(np.float32)
        subz = self.zbuf[miny:maxy + 1, minx:maxx + 1]
        owner = self.owner[miny:maxy + 1, minx:maxx + 1]
        vis = self._nearer(mask, invz, subz, owner, face)
        if self.highlight_geom:
            self._mark_zfight(mask, vis, invz, subz, minx, maxx, miny, maxy, normal)
        np.copyto(subz, invz, where=vis)
        np.copyto(owner, face, where=vis)

    def _mark_zfight(self, mask, win, invz, subz, minx, maxx, miny, maxy, normal):
        has_prev = mask & (subz > np.float32(0.0))
        fight = None
        if has_prev.any() and normal is not None:
            safe_invz = np.where(has_prev, np.maximum(invz, np.float32(1e-7)), np.float32(1.0))
            safe_subz = np.where(has_prev, subz, np.float32(1.0))
            z_new = np.float32(1.0) / safe_invz
            z_old = np.float32(1.0) / safe_subz
            cos_view = np.float32(max(0.15, abs(normal[0] * self.look[0] + normal[1] * self.look[1] + normal[2] * self.look[2])))
            gap_at_depth = self._geom_gap_at_depth(np.minimum(z_new, z_old))
            near_tie = has_prev & ((np.abs(z_new - z_old) * cos_view) < gap_at_depth)
            if near_tie.any():
                part_ids = self.part_id_buf[miny:maxy + 1, minx:maxx + 1]
                nbuf = self.nbuf[miny:maxy + 1, minx:maxx + 1]
                ndot = (
                    nbuf[:, :, 0] * np.float32(normal[0])
                    + nbuf[:, :, 1] * np.float32(normal[1])
                    + nbuf[:, :, 2] * np.float32(normal[2])
                )
                fight = near_tie & (part_ids != self.part_index) & (ndot > np.float32(0.999))
        zf = self.zfight_mask[miny:maxy + 1, minx:maxx + 1]
        self.part_id_buf[miny:maxy + 1, minx:maxx + 1][win] = self.part_index
        if normal is not None:
            self.nbuf[miny:maxy + 1, minx:maxx + 1][win] = normal
        zf[win if fight is None else (win & ~fight)] = False
        if fight is not None:
            zf[fight] = True

    def _covered(self, x0, x1, y0, y1, nearest):
        if self.highlight_geom:
            return False
        nearest = nearest * 1.001 + 1e-8
        x0, x1, y0, y1 = max(0, x0), min(self.width, x1), max(0, y0), min(self.height, y1)
        if self._flat_z[(y0 + y1 >> 1) * self.width + (x0 + x1 >> 1)] <= nearest:
            return False
        return np.minimum.reduce(self.zbuf[y0:y1, x0:x1], axis=None) > nearest

    @staticmethod
    def _nearer(mask, invz, subz, owner, face):
        vis = mask & (invz > subz)
        tie = mask & (invz == subz)
        if tie.any():
            vis |= tie & (owner > face)
        return vis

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
        """_edge_pixels_visible for every opaque edge at once (a big map has 100k+ edges)."""
        if not self.opaque_edges:
            return
        table = np.array([(*v0, *v1, *slope, face) for v0, v1, face, slope in self.opaque_edges], dtype=np.float64)
        x0, y0, w0, x1, y1, w1 = table[:, :6].T
        dx, dy = x1 - x0, y1 - y0
        t0, t1 = np.zeros(len(table)), np.ones(len(table))
        keep = np.ones(len(table), dtype=bool)
        # Same clip as _clip_line_2d.
        for p, q in ((-dx, x0), (dx, float(self.width - 1) - x0), (-dy, y0), (dy, float(self.height - 1) - y0)):
            flat = np.abs(p) < 1e-9
            keep &= ~(flat & (q < 0.0))
            ratio = q / np.where(flat, 1.0, p)
            t0 = np.where(~flat & (p < 0.0), np.maximum(t0, ratio), t0)
            t1 = np.where(~flat & (p > 0.0), np.minimum(t1, ratio), t1)
        keep &= t0 <= t1
        xa, ya, wa = x0 + t0 * dx, y0 + t0 * dy, w0 + t0 * (w1 - w0)
        xb, yb, wb = x0 + t1 * dx, y0 + t1 * dy, w0 + t1 * (w1 - w0)
        sx, sy, sw, ddx, ddy, ddw = (v[keep] for v in (xa, ya, wa, xb - xa, yb - ya, wb - wa))
        dw_dx, dw_dy, min_w, max_w = table[keep, 6:10].T.copy()
        faces = table[keep, 10].astype(np.int64)
        colors = np.zeros((int(table[:, 10].max()) + 1, 4), dtype=np.uint8)
        steps = np.maximum(1, np.ceil(np.maximum(np.abs(ddx), np.abs(ddy)) * 1.5)).astype(np.int64)
        delta = 1.0 / steps
        ends = np.cumsum(steps + 1)
        first = 0
        while first < len(steps):
            done = ends[first - 1] if first else 0
            last = max(first + 1, int(np.searchsorted(ends, done + 500_000, side="right")))
            n = steps[first:last]
            edge = np.repeat(np.arange(first, last), n + 1)
            k = np.arange(len(edge)) - np.repeat(ends[first:last] - (n + 1) - done, n + 1)
            t = k * delta[edge]
            t[ends[first:last] - done - 1] = 1.0
            ex, ey, ew = sx[edge] + ddx[edge] * t, sy[edge] + ddy[edge] * t, sw[edge] + ddw[edge] * t
            px = np.clip(ex.astype(np.int32), 0, self.width - 1)
            py = np.clip(ey.astype(np.int32), 0, self.height - 1)
            iw_c = np.minimum(max_w[edge], np.maximum(
                min_w[edge], ew + dw_dx[edge] * (px + 0.5 - ex) + dw_dy[edge] * (py + 0.5 - ey))).astype(np.float32)
            pixel = py * self.width + px
            vis = (iw_c * np.float32(1.00005) + np.float32(1e-9)) >= self.zbuf.ravel()[pixel]
            shown = faces[edge[vis]]
            for face in np.flatnonzero(np.bincount(shown)).tolist():
                colors[face] = (*darker(self._face_color(face)), 255)
            # Where edges share a pixel the last one wins, as when they were drawn one by one.
            self.rgba.view(np.uint32).reshape(-1)[pixel[vis]] = colors.view(np.uint32).ravel()[shown]
            first = last

    def _raster_poly_alpha(self, verts, col, alpha, outline, slope=None, emissive=False,
                           part_id=-1, normal=None, draw_color=True):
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
            for left, right, top, bottom in self._tiles(x0, y0, x1, y1, x2, y2, minx, maxx, miny, maxy):
                xs = self._xs[left:right + 1][None, :]
                ys = self._ys[top:bottom + 1][:, None]
                e0 = (x2 - x1) * (ys - y1) - (y2 - y1) * (xs - x1)
                e1 = (x0 - x2) * (ys - y2) - (y0 - y2) * (xs - x2)
                e2 = (x1 - x0) * (ys - y0) - (y1 - y0) * (xs - x0)
                tmask = (e0 >= 0.0) & (e1 >= 0.0) & (e2 >= 0.0)
                if tmask.any():
                    tinvz = ((e0 * w0 + e1 * w1 + e2 * w2) * (1.0 / area)).astype(np.float32)
                    tile = np.s_[top - miny:bottom - miny + 1, left - minx:right - minx + 1]
                    hit[tile] |= tmask
                    invz_map[tile][tmask] = tinvz[tmask]
        subz = self.zbuf[miny:maxy + 1, minx:maxx + 1]
        if self._track_trans_zfight and normal is not None and part_id >= 0 and hit.any():
            zf = self.zfight_mask[miny:maxy + 1, minx:maxx + 1]
            cos_view = np.float32(max(0.15, abs(normal[0] * self.look[0] + normal[1] * self.look[1] + normal[2] * self.look[2])))
            if draw_color:
                has_opaque = hit & (subz > np.float32(0.0))
                if has_opaque.any():
                    z_new = np.float32(1.0) / np.where(has_opaque, np.maximum(invz_map, np.float32(1e-7)), np.float32(1.0))
                    z_old = np.float32(1.0) / np.where(has_opaque, subz, np.float32(1.0))
                    gap = self._geom_gap_at_depth(np.minimum(z_new, z_old))
                    near_op = has_opaque & ((np.abs(z_new - z_old) * cos_view) < gap)
                    if near_op.any():
                        owner = self.part_id_buf[miny:maxy + 1, minx:maxx + 1]
                        nbuf = self.nbuf[miny:maxy + 1, minx:maxx + 1]
                        ndot = (
                            nbuf[:, :, 0] * np.float32(normal[0])
                            + nbuf[:, :, 1] * np.float32(normal[1])
                            + nbuf[:, :, 2] * np.float32(normal[2])
                        )
                        fight_op = near_op & (owner != part_id) & (ndot > np.float32(0.999))
                        if fight_op.any():
                            zf[fight_op] = True
            vis_front = hit & (invz_map >= subz)
            if vis_front.any():
                if self._trans_zbuf is None:
                    self._trans_zbuf = np.zeros((self.height, self.width), dtype=np.float32)
                    self._trans_part_id = np.full((self.height, self.width), -1, dtype=np.int32)
                    self._trans_nbuf = np.zeros((self.height, self.width, 3), dtype=np.float32)
                tz = self._trans_zbuf[miny:maxy + 1, minx:maxx + 1]
                has_t = vis_front & (tz > np.float32(0.0))
                if has_t.any():
                    z_new = np.float32(1.0) / np.where(has_t, np.maximum(invz_map, np.float32(1e-7)), np.float32(1.0))
                    z_old = np.float32(1.0) / np.where(has_t, tz, np.float32(1.0))
                    gap = self._geom_gap_at_depth(np.minimum(z_new, z_old))
                    near_t = has_t & ((np.abs(z_new - z_old) * cos_view) < gap)
                    if near_t.any():
                        t_owner = self._trans_part_id[miny:maxy + 1, minx:maxx + 1]
                        t_nbuf = self._trans_nbuf[miny:maxy + 1, minx:maxx + 1]
                        t_ndot = (
                            t_nbuf[:, :, 0] * np.float32(normal[0])
                            + t_nbuf[:, :, 1] * np.float32(normal[1])
                            + t_nbuf[:, :, 2] * np.float32(normal[2])
                        )
                        fight_t = near_t & (t_owner != part_id) & (np.abs(t_ndot) > np.float32(0.999))
                        if fight_t.any():
                            zf[fight_t] = True
                t_win = vis_front & (invz_map > tz)
                if t_win.any():
                    tz[t_win] = invz_map[t_win]
                    self._trans_part_id[miny:maxy + 1, minx:maxx + 1][t_win] = part_id
                    self._trans_nbuf[miny:maxy + 1, minx:maxx + 1][t_win] = (normal[0], normal[1], normal[2])
        if not draw_color:
            return
        vis = hit & (invz_map > subz)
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
        if emissive:
            self._blend_emission(miny, maxy + 1, minx, maxx + 1, vis, col, alpha)

    @staticmethod
    def _blend_rgb(rgb, mask, color, alpha):
        a = alpha / 255.0
        dst = rgb[mask].astype(np.float32)
        src = np.asarray(color, dtype=np.float32)
        rgb[mask] = np.clip(dst * (1.0 - a) + src * a + 0.5, 0, 255).astype(np.uint8)

    def _raster_ball(self, px, py, r, depth, radius, col, alpha, outline, spec, offx, offy,
                     emissive=False, is_opaque=False, part_id=-1):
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
        owner = self.owner[miny:maxy + 1, minx:maxx + 1]
        face = self._face_id(0)
        vis = self._nearer(inside, invz, subz, owner, face) if is_opaque else inside & (invz > subz)
        if not vis.any():
            return
        sr = r * 0.5
        smask = vis & (((dx - offx) ** 2 + (dy - offy) ** 2) <= (sr * sr))
        rmask = vis & (r2 >= max(0.0, r - 1.0) ** 2) if outline is not None and r >= 2.2 else None
        if is_opaque:
            if self.highlight_geom:
                self.zfight_mask[miny:maxy + 1, minx:maxx + 1][vis] = False
                self.part_id_buf[miny:maxy + 1, minx:maxx + 1][vis] = part_id
                self.nbuf[miny:maxy + 1, minx:maxx + 1][vis] = (0.0, 0.0, 0.0)
            subz[vis] = invz[vis]
            for number, (mask, tone) in enumerate(((vis, col), (smask, spec), (rmask, outline))):
                if mask is not None and mask.any():
                    owner[mask] = face + number
                    self.face_colors[face + number] = tone
                    if emissive:
                        self.glowing.add(face + number)
        else:
            sub_rgb = self.rgba[miny:maxy + 1, minx:maxx + 1, :3]
            src = np.empty((np.count_nonzero(vis), 3), dtype=np.uint8)
            src[:] = col
            src[smask[vis]] = spec
            if rmask is not None:
                src[rmask[vis]] = outline
            self._blend_rgb(sub_rgb, vis, src, alpha)
        if emissive and not is_opaque:
            self._blend_emission(miny, maxy + 1, minx, maxx + 1, vis, col, alpha)

    def add_ball(self, pos, size, color, alpha, material="", nearby=None, silhouettes=None, part_id=-1):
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
        if silhouettes is not None:
            for sh in silhouettes:
                sh.append((px, py, r, depth, radius))
        n_cam = (self.cpos[0] - pos[0], self.cpos[1] - pos[1], self.cpos[2] - pos[2])
        nl = math.sqrt(n_cam[0] ** 2 + n_cam[1] ** 2 + n_cam[2] ** 2)
        if nl > 0:
            n_cam = (n_cam[0] / nl, n_cam[1] / nl, n_cam[2] / nl)
        surface = self.surfaces.get(self._face_id(0))
        lit = self.lit_color(color, n_cam, "" if surface and material in SHINY_MATERIALS else material, pos, nearby)
        fogf = 0.0 if alpha >= 255 and self.lighting.aerial else self.fog_factor(depth)
        lit = mix3(lit, self.fog_color, fogf)
        col = c255(lit)
        if alpha >= 255:
            self.lighting.balls[self._face_id(0)] = (color, n_cam, material, pos, nearby, depth), radius, col
        outline = darker(col)
        # spec highlight offset toward sun (screen-space)
        sx = self.sun[0] * self.right[0] + self.sun[1] * self.right[1] + self.sun[2] * self.right[2]
        sy = self.sun[0] * self.up[0] + self.sun[1] * self.up[1] + self.sun[2] * self.up[2]
        sl = math.sqrt(sx * sx + sy * sy)
        offx = 0.0
        offy = 0.0
        if sl > 1e-6:
            offx = sx / sl * r * 0.35
            offy = -sy / sl * r * 0.35
        emissive = material in ("Neon", "Glow")
        spec = col if emissive or surface else c255(mix3(lit, (1, 1, 1), 0.55))
        if emissive:
            outline = None
        if alpha >= 255:
            self._raster_ball(px, py, r, depth, radius, col, alpha, outline, spec, offx, offy,
                              emissive=emissive, is_opaque=True, part_id=part_id)
        else:
            payload = (px, py, r, depth, radius, col, alpha, outline, spec, offx, offy, emissive)
            self.trans_faces.append((depth, "ball", payload))

    # -- Highlights --------------------------------------------------------

    @staticmethod
    def _shape_bounds(shape):
        if isinstance(shape, tuple):
            px, py, r = shape[:3]
            return px - r, py - r, px + r, py + r
        xs, ys = [v[0] for v in shape], [v[1] for v in shape]
        return min(xs), min(ys), max(xs), max(ys)

    def _cover_shape(self, cover, x0, y0, shape, bounds):
        """Writes a highlighted face's (or ball's) 1/depth into `cover`, whose origin is (x0, y0)."""
        left, top = max(x0, math.floor(bounds[0])), max(y0, math.floor(bounds[1]))
        right = min(x0 + cover.shape[1], math.ceil(bounds[2]) + 1)
        bottom = min(y0 + cover.shape[0], math.ceil(bounds[3]) + 1)
        if left >= right or top >= bottom:
            return
        cover = cover[top - y0:bottom - y0, left - x0:right - x0]
        xs = self._xs[left:right][None, :]
        ys = self._ys[top:bottom][:, None]
        if isinstance(shape, tuple):
            px, py, r, depth, radius = shape
            r2 = (xs - px) ** 2 + (ys - py) ** 2
            dz = np.sqrt(np.maximum(0.0, 1.0 - r2 / (r * r)))
            invz = np.where(r2 <= r * r, 1.0 / np.maximum(NEAR, depth - radius * dz), 0)
            np.maximum(cover, invz, out=cover, casting="unsafe")
            return
        ax, ay, aw = shape[0]
        for (bx, by, bw), (cx, cy, cw) in zip(shape[1:], shape[2:]):
            area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax)
            if abs(area) < 1e-4:
                continue
            # Barycentric weights; dividing by the signed area handles either winding.
            u = ((cx - bx) * (ys - by) - (cy - by) * (xs - bx)) / area
            v = ((ax - cx) * (ys - cy) - (ay - cy) * (xs - cx)) / area
            w = 1.0 - u - v
            inside = (u >= -1e-9) & (v >= -1e-9) & (w >= -1e-9)
            np.maximum(cover, np.where(inside, u * aw + v * bw + w * cw, 0), out=cover, casting="unsafe")

    def _draw_highlights(self):
        """Fill over the covered parts plus a 2px outline around their combined silhouette."""
        def nearness(entry):  # mean 1/depth, so the sort paints far Highlights first
            invz = [1.0 / s[3] if isinstance(s, tuple) else sum(v[2] for v in s) / len(s) for s in entry[1]]
            return sum(invz) / len(invz)

        drawn = [entry for entry in zip(self.highlights, self.highlight_shapes) if entry[1]]
        # AlwaysOnTop ones cover the Occluded ones, whatever their distance.
        for highlight, shapes in sorted(drawn, key=lambda e: (bool(e[0].get("alwaysOnTop", True)), nearness(e))):
            bounds = [self._shape_bounds(shape) for shape in shapes]
            left, top, right, bottom = zip(*bounds)
            x0, x1 = max(0, math.floor(min(left)) - 2), min(self.width, math.ceil(max(right)) + 3)
            y0, y1 = max(0, math.floor(min(top)) - 2), min(self.height, math.ceil(max(bottom)) + 3)
            if x0 >= x1 or y0 >= y1:
                continue
            cover = np.zeros((y1 - y0, x1 - x0), dtype=np.float32)
            for shape, box in zip(shapes, bounds):
                self._cover_shape(cover, x0, y0, shape, box)
            silhouette = cover > 0
            zbuf = self.zbuf[y0:y1, x0:x1]
            on_top = highlight.get("alwaysOnTop", True)
            shown = silhouette if on_top else silhouette & (cover * np.float32(1.001) >= zbuf)
            near = dilate(np.where(shown, cover, 0), 2)
            outline = (near > 0) & ~silhouette
            if not on_top:
                # Keep off geometry in front; the 3% slack keeps the outline where feet meet the floor.
                outline &= near * np.float32(1.03) >= zbuf
            rgb = self.rgba[y0:y1, x0:x1, :3]
            alpha_ch = self.rgba[y0:y1, x0:x1, 3]
            for mask, key, default in ((shown, "fill", 0.5), (outline, "outline", 0.0)):
                alpha = round(255 * clamp(1 - highlight.get(key + "Transparency", default)))
                if alpha > 0 and mask.any():
                    sa = alpha / 255.0
                    da = alpha_ch[mask].astype(np.float32) / 255.0
                    out_a = sa + da * (1.0 - sa)
                    src = np.asarray(c255(highlight.get(key, [1, 1, 1])), dtype=np.float32)
                    dst = rgb[mask].astype(np.float32)
                    out_rgb = (src * sa + dst * (da * (1.0 - sa))[:, None]) / np.maximum(out_a, 1e-6)[:, None]
                    rgb[mask] = np.clip(out_rgb + 0.5, 0, 255).astype(np.uint8)
                    alpha_ch[mask] = np.clip(out_a * 255.0 + 0.5, 0, 255).astype(np.uint8)

    # -- FX ----------------------------------------------------------------

    def draw_fx(self):
        fx = self.snap.get("fx") or {}
        for sg in _as_list(fx.get("surfaceGuis")):
            self.add_surface_gui(sg)
        for beam in _as_list(fx.get("beams")):
            self.add_beam(beam)
        legacy = _as_list(fx.get("particles"))
        if not (self.snap.get("particleStats") or {}).get("simulated"):
            emitters = _as_list(fx.get("emitters")) if "emitters" in fx else [p for p in legacy if _is_emitter_proxy(p)]
            for i, emitter in enumerate(emitters):
                self.add_particles(emitter, i)
        live = _as_list(self.snap.get("particles")) if "particles" in self.snap else [p for p in legacy if not _is_emitter_proxy(p)]
        for particle in live:
            self.add_live_particle(particle)
        for trail in _as_list(self.snap.get("trails", fx.get("trails"))):
            self.add_trail(trail)
        for blast in _as_list(self.snap.get("blasts", fx.get("blasts"))):
            pos = blast.get("pos")
            radius = float(blast.get("radius", 0))
            if pos is None or radius <= 0:
                continue
            color = blast.get("color", [1, 0.57, 0.21])
            opacity = clamp(blast.get("alpha", 1 - blast.get("transparency", 0.72)), 0, 0.75)
            self.add_ball(pos, [radius * 2] * 3, color, round(255 * opacity), "Glow")
        for bb in _as_list(fx.get("billboards")):
            self.add_billboard(bb)

    def add_fx_quad(self, points, color, alpha, bias=0, sort_depth=None):
        if alpha <= 0:
            return
        clipped = self.clip_near([self.camspace(point) for point in points])
        if len(clipped) < 3:
            return
        depth = sum(point[2] for point in clipped) / len(clipped)
        verts = [(*self._project_cs(point)[:2], (1 + bias) / point[2]) for point in clipped]
        rgb = c255(mix3(color, self.fog_color, self.fog_factor(depth)))
        self.trans_faces.append((depth if sort_depth is None else sort_depth,
                                 "poly", (verts, rgb, round(255 * alpha), None)))

    def add_trail(self, trail):
        segments = _as_list(trail.get("points", trail.get("segments"))) if isinstance(trail, dict) else _as_list(trail)
        for a, b in zip(segments, segments[1:]):
            if not all(key in segment for segment in (a, b) for key in ("p0", "p1")):
                continue
            color = mix3(a.get("color", [1, 1, 1]), b.get("color", [1, 1, 1]), 0.5)
            alpha = sum(s.get("alpha", 1 - s.get("transparency", 0)) for s in (a, b)) * 0.5
            self.add_fx_quad([a["p0"], a["p1"], b["p1"], b["p0"]], color, clamp(alpha))

    def add_live_particle(self, particle):
        if not particle.get("pos"):
            return
        projected = self.project(particle["pos"])
        if projected is None:
            return
        x, y, depth = projected
        alpha = clamp(particle.get("alpha", 1 - particle.get("transparency", 0)))
        size = float(particle.get("size", 0.25))
        radius = float(particle.get("radius", size / 2))
        if alpha <= 0 or radius <= 0:
            return
        radius = max(0.8, radius * self.scale / depth)
        color = particle.get("color", [1, 1, 1])
        rgb = c255(mix3(color, self.fog_color, self.fog_factor(depth)))
        shape = str(particle.get("shape", particle.get("kind", "circle"))).lower()
        angle = math.radians(particle.get("rot", particle.get("rotation", 0)))
        additive = shape == "spark" or bool(particle.get("additive")) or particle.get("lightEmission", 0) > 0.5
        self.trans_faces.append((depth, "sprite", (x, y, depth, radius, rgb, alpha, shape, angle, additive)))

    def _raster_sprite(self, x, y, depth, radius, color, alpha, shape, angle, additive):
        c, s = math.cos(angle), math.sin(angle)
        extent = radius * (abs(c) + abs(s)) if shape == "square" else radius
        x0, x1 = max(0, math.floor(x - extent)), min(self.width, math.ceil(x + extent))
        y0, y1 = max(0, math.floor(y - extent)), min(self.height, math.ceil(y + extent))
        if x0 >= x1 or y0 >= y1:
            return
        dx = (self._xs[x0:x1][None, :] - x) / radius
        dy = (self._ys[y0:y1][:, None] - y) / radius
        if shape in ("spark", "square"):
            u, v = np.abs(dx * c + dy * s), np.abs(dy * c - dx * s)
            dist = np.maximum(u, v) if shape == "square" else np.hypot(u, 3.5 * v)
        else:
            dist = np.hypot(dx, dy)
        opacity = np.clip((1 - dist) * (4 if shape == "square" else 1.8), 0, 1) * alpha
        mask = (opacity > 0) & (1 / depth > self.zbuf[y0:y1, x0:x1])
        if mask.any():
            if additive:
                rgb = self.rgba[y0:y1, x0:x1, :3]
                rgb[mask] = np.minimum(255, rgb[mask] + opacity[mask, None] * color)
            else:
                self._blend_rgb(self.rgba[y0:y1, x0:x1, :3], mask, color, opacity[mask, None] * 255)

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
        z_off = float(sg.get("zOffset", 0.0))
        avg_depth = sum(p[2] for p in pts) / 4.0
        payload = (pts, functools.partial(self._surface_texture, cw, ch, items), on_top)
        if on_top:
            self.on_top.append((avg_depth - z_off * 1e-3, payload))
        else:
            self.trans_faces.append((avg_depth - 1e-4 - z_off * 1e-3, "surface", payload))

    def _surface_texture(self, cw, ch, items):
        k = min(1.0, 1024.0 / max(cw, ch))
        tex = Image.new("RGBA", (max(1, int(round(cw * k))), max(1, int(round(ch * k)))), (0, 0, 0, 0))
        for item in items:
            g = dict(item)
            g["rect"] = [v * k for v in item["rect"]]
            for key in ("clip", "center"):
                if item.get(key):
                    g[key] = [v * k for v in item[key]]
            for key in ("cornerRadius", "strokeThickness", "textStrokeThickness", "textSize"):
                g[key] = float(item.get(key, 0)) * k
            tex = self.draw_gui_item(tex, g)
        return np.array(tex)

    def _raster_surface(self, pts, texture, on_top):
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
        tex = texture()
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
        if "canvasSize" not in bb:
            global _warned_old_billboards
            if not _warned_old_billboards:
                _warned_old_billboards = True
                print("warning: skipping BillboardGuis saved by an older rbxsim (snapshot version 1); "
                      "capture again to draw them", file=sys.stderr)
            return
        offset = bb.get("studsOffset") or (0, 0, 0)
        pos = tuple(bb["pos"][i] + self.right[i] * offset[0] + self.up[i] * offset[1]
                    - self.look[i] * offset[2] for i in range(3))
        max_distance = bb.get("maxDistance", 0)
        if max_distance and math.dist(pos, self.cpos) > max_distance:
            return
        pc = self.project(pos)
        if pc is None:
            return
        px, py, depth = pc
        canvas_w, canvas_h = bb["canvasSize"]
        # The canvas was laid out for the snapshot's viewport; keep its share of the screen at any render size.
        k = self.height / ((self.snap.get("meta") or {}).get("viewport") or [0, self.height])[1]
        bw, bh = max(1, round(canvas_w * k)), max(1, round(canvas_h * k))
        # SizeOffset is a fraction of the billboard's size, +Y up.
        sx, sy = bb.get("sizeOffset") or (0, 0)
        left, top = round(px + (sx - 0.5) * bw), round(py - (sy + 0.5) * bh)
        x0, y0 = max(0, left), max(0, top)
        x1, y1 = min(self.width, left + bw), min(self.height, top + bh)
        if x0 >= x1 or y0 >= y1:
            return
        on_top = bool(bb.get("alwaysOnTop"))

        def fn(canvas):
            layer = Image.new("RGBA", (canvas_w, canvas_h), (0, 0, 0, 0))
            for item in _as_list(bb.get("items")):
                layer = self.draw_gui_item(layer, item)
            if (bw, bh) != layer.size:
                layer = layer.resize((bw, bh), Image.Resampling.BILINEAR)
            tile = np.array(layer.crop((x0 - left, y0 - top, x1 - left, y1 - top)))
            if not on_top:
                tile[1.001 / depth < self.zbuf[y0:y1, x0:x1], 3] = 0
            canvas.alpha_composite(Image.fromarray(tile, "RGBA"), (x0, y0))
            return canvas

        self.billboards.append(((on_top, -depth), fn))  # AlwaysOnTop last; each group far to near

    # -- 2D GUI ------------------------------------------------------------

    def draw_gui(self, canvas):
        items = sorted(_as_list(self.snap.get("gui")),
                       key=lambda g: (g.get("displayOrder", 0), g.get("zIndex", 0)))
        for g in items:
            canvas = self.draw_gui_item(canvas, g)
            if self.debug_ui:
                canvas = self.draw_gui_debug(canvas, g)
        return canvas

    def _draw_rotated(self, canvas, g):
        """Draws the item upright on its own tile, then turns the tile about the object's centre."""
        w, h = float(g["rect"][2]), float(g["rect"][3])
        cx, cy = g["center"]
        half_w, half_h = w / 2, h / 2
        if g.get("text"):  # unwrapped text can stick out of the box
            text = str(g["text"])
            if g.get("richText"):
                text = strip_richtext(text)
            layout = g.get("textLayout")
            if layout:
                half_w = max(half_w, min(max(_as_list(layout["widths"])), canvas.width))
                half_h = max(half_h, float(layout["height"]))
            else:
                font = load_font(self._gui_font_size(float(g.get("textSize", 14)), bool(g.get("textScaled")), text, w, h))
                rows = text.split("\n")
                text_w = max(text_width(font, row) for row in rows)
                half_w = max(half_w, min(text_w, canvas.width))
                half_h = max(half_h, line_height(font) * len(rows) * (1 + (text_w / max(1.0, w) if g.get("textWrapped") or g.get("textScaled") else 0)))
        reach = math.ceil(math.hypot(half_w, half_h) + float(g.get("strokeThickness", 0))
                          + float(g.get("textStrokeThickness", 0))) + 4
        reach = min(reach, 2048)  # bounds the tile's memory for absurdly large objects
        ox, oy = math.floor(cx) - reach, math.floor(cy) - reach
        side = 2 * reach + 1
        if w <= 0 or h <= 0 or ox >= canvas.width or oy >= canvas.height or ox + side <= 0 or oy + side <= 0:
            return canvas
        upright = dict(g, rect=[cx - ox - w / 2, cy - oy - h / 2, w, h], clip=None, center=None)
        tile = self.draw_gui_item(Image.new("RGBA", (side, side), (0, 0, 0, 0)), upright)
        angle = float(g.get("rotation", 0)) % 360
        if angle:  # premultiplied so transparent pixels do not darken the edges
            tile = tile.convert("RGBa").rotate(-angle, Image.Resampling.BICUBIC, center=(cx - ox, cy - oy))
            tile = tile.convert("RGBA")
        layer = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
        layer.paste(tile, (ox, oy))
        if g.get("clip"):
            self._apply_clip(layer, g["clip"])
        return Image.alpha_composite(canvas, layer)

    def draw_gui_item(self, canvas, g):
        if g.get("center"):
            return self._draw_rotated(canvas, g)
        x0, y0, w, h = [float(v) for v in g["rect"]]
        x1, y1 = x0 + w, y0 + h
        if w <= 0 or h <= 0 or x1 < 0 or y1 < 0 or x0 >= canvas.width or y0 >= canvas.height:
            return canvas
        clip = g.get("clip")
        group_alpha = clamp(float(g.get("groupAlpha", 1)))
        if group_alpha <= 0:
            return canvas
        bg = c255(g.get("bgColor", [1, 1, 1]))
        bg_transparency = float(g.get("bgTransparency", 0.0))
        bg_a = round(255 * group_alpha * clamp(1 - bg_transparency))
        radius = float(g.get("cornerRadius", 0.0))
        stroke = c255(g.get("strokeColor", [0, 0, 0]))
        st_w = float(g.get("strokeThickness", 0.0))
        st_a = round(255 * group_alpha * clamp(1 - float(g.get("strokeTransparency", 0.0))))
        text = str(g.get("text", ""))
        if text and bool(g.get("richText", False)):
            text = strip_richtext(text)
        tcol = c255(g.get("textColor", [0, 0, 0]))
        t_a = round(255 * group_alpha * clamp(1 - float(g.get("textTransparency", 0.0))))
        tsize = float(g.get("textSize", 14.0))
        tscaled = bool(g.get("textScaled", False))
        twrap = bool(g.get("textWrapped", False)) or tscaled  # as in Roblox, TextScaled wraps
        txalign = g.get("textXAlign", "Center")
        tyalign = g.get("textYAlign", "Center")

        image = g.get("image")
        glyph = controller_glyph(image) if isinstance(image, str) else None
        image_alpha = group_alpha * clamp(1 - float(g.get("imageTransparency", 0)))
        hint = (image and not text and bg_transparency >= 0.95 and image_alpha > 0
                and (g.get("interactive") or g.get("active")) and w >= 8 and h >= 8)
        scene = g.get("viewport3d")
        if scene and group_alpha * (1 - float(scene.get("imageTransparency", 0))) <= 0:
            scene = None
        gradient = g.get("gradient")
        if bg_a > 0 and gradient:
            left, top = max(0, math.floor(x0)), max(0, math.floor(y0))
            right, bottom = min(canvas.width, math.ceil(x1)), min(canvas.height, math.ceil(y1))
            if clip:
                cx, cy, cw, ch = clip
                left, top = max(left, round(cx)), max(top, round(cy))
                right, bottom = min(right, round(cx + cw)), min(bottom, round(cy + ch))
            if left < right and top < bottom:
                patch = gradient_patch((x0, y0, w, h), (left, top, right, bottom), radius, gradient, bg, bg_a)
                canvas.alpha_composite(patch, (left, top))
            bg_a = 0
        if not (bg_a or (st_w > 0 and st_a > 0) or (text and t_a > 0) or (glyph and image_alpha > 0) or hint
                or scene):
            return canvas

        if self._layer is None or self._layer.size != canvas.size:
            self._layer = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
        layer = self._layer
        d = ImageDraw.Draw(layer)

        if bg_a > 0:
            self._rounded(d, [x0, y0, x1, y1], radius, fill=bg + (bg_a,))
        if scene:
            content = render_viewport(scene, w, h, group_alpha, highlight_geom=self.highlight_geom)
            if radius > 0:
                corners = Image.new("L", content.size, 0)
                self._rounded(ImageDraw.Draw(corners), [0, 0, content.width - 1, content.height - 1],
                              radius, fill=255)
                content = Image.composite(content, Image.new("RGBA", content.size, (0, 0, 0, 0)), corners)
            left, top = round(x0), round(y0)
            layer.alpha_composite(content, (max(0, left), max(0, top)), (max(0, -left), max(0, -top)))
        if st_w > 0 and st_a > 0:
            self._rounded(d, [x0, y0, x1, y1], radius,
                          outline=stroke + (st_a,), width=max(1, int(st_w)))

        if glyph and image_alpha > 0:
            ph = min(30, h)
            font = load_font(min(22, ph * 0.65, (w - 2) / max(0.65, 0.58 * len(glyph))))
            pw = min(w, max(ph, text_width(font, glyph) + 10))
            cx, cy = x0 + w / 2, y0 + h / 2
            self._rounded(d, [cx - pw / 2, cy - ph / 2, cx + pw / 2, cy + ph / 2], ph / 2,
                          fill=(19, 24, 35, round(225 * image_alpha)),
                          outline=(155, 175, 199, round(175 * image_alpha)), width=1)
            d.text((cx, cy), glyph, font=font,
                   fill=(245, 248, 255, round(255 * image_alpha)), anchor="mm")
        elif hint:
            self._rounded(d, [x0, y0, x1, y1], max(2, radius), outline=(170, 190, 215, round(36 * image_alpha)), width=1)

        if text and t_a > 0:
            layout, drop = g.get("textLayout"), 0
            if layout:
                text = layout["text"]
                font, lines, lh = load_layout_font(layout), _as_list(layout["lines"]), float(layout["step"])
                total_h = float(layout["height"])
                drop = (total_h - (len(lines) - 1) * lh - line_height(font)) / 2.0
                left, top, w, h = [float(v) for v in layout["area"]]
                x0, y0 = x0 + left, y0 + top
                x1, y1 = x0 + w, y0 + h
            else:
                font = load_font(self._gui_font_size(tsize, tscaled, text, w, h))
                lines = wrap_text(text, font, max(10.0, w - 4.0)) if twrap else text.split("\n")
                lh = line_height(font)
                total_h = lh * len(lines)
            limit, end = g.get("maxGraphemes"), 0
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
                ty += drop
                if limit is not None:
                    # Laid out from the full text above; only the glyphs past the limit are left out.
                    start = max(end, text.find(ln, end))  # wrapped lines are consecutive slices of the text
                    end = start + len(ln)
                    ln = "".join(graphemes(ln)[:max(0, limit - len(graphemes(text[:start])))])
                    if not ln:
                        continue
                ts_w = float(g.get("textStrokeThickness", 0.0))
                ts_a = round(255 * group_alpha * clamp(1 - float(g.get("textStrokeTransparency", 1.0))))
                if ts_w > 0 and ts_a > 0:
                    d.text((tx, ty), ln, font=font, fill=c255(g.get("textStrokeColor", [0, 0, 0])) + (ts_a,),
                           stroke_width=max(1, round(ts_w)))
                d.text((tx, ty), ln, font=font, fill=tcol + (t_a,))

        if clip:
            self._apply_clip(layer, clip)
        box = layer.getbbox(alpha_only=False)
        if box:
            canvas.alpha_composite(layer.crop(box), box[:2])
            layer.paste((0, 0, 0, 0), box)
        return canvas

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
        if (x0, y0, x1, y1) == (0, 0, width, height):
            return
        kept = layer.crop((x0, y0, x1, y1)) if x0 < x1 and y0 < y1 else None
        layer.paste((0, 0, 0, 0), (0, 0, width, height))
        if kept:
            layer.paste(kept, (x0, y0))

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
# ViewportFrame
# --------------------------------------------------------------------------


class ViewportRenderer(Renderer):
    def __init__(self, scene, width, height, highlight_geom=False, geom_gap=None):
        snap = {
            "camera": scene["camera"],
            "parts": scene["parts"],
            "geomOverlay": scene.get("geomOverlay"),
            "fx": scene.get("fx"),
        }
        super().__init__(snap, width, height, no_telemetry=True, highlight_geom=highlight_geom, geom_gap=geom_gap)
        self._is_viewport_renderer = True
        direction = [-float(v) for v in scene.get("lightDirection", [-1, -1, -1])]
        length = math.hypot(*direction) or 1.0
        self.sun = tuple(v / length for v in direction)
        self.ambient = scene.get("ambient", [0.78, 0.78, 0.78])
        self.light_color = scene.get("lightColor", [0.55, 0.55, 0.55])

    def lit_color(self, base01, n, material, pos=None, nearby=None):
        if material in ("Neon", "Glow"):
            return base01
        diffuse = max(0.0, sum(a * b for a, b in zip(n, self.sun)))
        return tuple(clamp(base01[i] * (self.ambient[i] + self.light_color[i] * diffuse)) for i in range(3))

    def lit_color_batch(self, base01, normals, material, positions=None, nearby=None):
        if material in ("Neon", "Glow"):
            return base01
        diffuse = np.maximum(0, normals @ self.sun)
        return np.clip(base01 * (self.ambient + diffuse[:, None] * self.light_color), 0, 1)

    def image(self):
        self._reset_buffers(np.zeros((self.height, self.width, 4), dtype=np.uint8))
        self.draw_parts()
        self._draw_opaque_edges()
        if self.trans_faces:
            opaque = self.rgba
            results = []
            for idx, backdrop in enumerate((0, 255)):
                self.rgba = opaque.copy()
                self.rgba[opaque[:, :, 3] == 0, :3] = backdrop
                self._track_trans_zfight = self.highlight_geom and idx == 0
                self._draw_translucent()
                results.append(self.rgba[:, :, :3].astype(np.float32))
            black, white = results
            alpha = np.clip(255 - (white - black).max(axis=2), 0, 255)
            rgb = np.clip(black * 255 / np.maximum(alpha, 1)[:, :, None], 0, 255)
            self.rgba = np.dstack([rgb, alpha]).astype(np.uint8)
        if self.highlight_geom:
            self._draw_highlights()
            self._draw_zfight_overlay()
        return Image.fromarray(self.rgba, "RGBA")


def render_viewport(scene, w, h, group_alpha, highlight_geom=False):
    width, height = max(1, round(w)), max(1, round(h))
    k = min(1.0, 512.0 / max(width, height))
    image = ViewportRenderer(
        scene, max(1, round(width * k)), max(1, round(height * k)),
        highlight_geom=highlight_geom,
    ).image()
    if image.size != (width, height):
        image = image.resize((width, height), Image.Resampling.BILINEAR)
    tint = list(scene.get("imageColor", [1, 1, 1])) + [group_alpha * clamp(1 - scene.get("imageTransparency", 0))]
    if tint != [1, 1, 1, 1]:
        image = Image.fromarray((np.asarray(image) * np.array(tint, dtype=np.float32)).astype(np.uint8), "RGBA")
    return image


def _rotate_part_y(part, cx, cz, c, s):
    out = dict(part)
    pos = part["pos"]
    dx, dz = float(pos[0]) - cx, float(pos[2]) - cz
    out["pos"] = [cx + dx * c + dz * s, float(pos[1]), cz - dx * s + dz * c]
    for key, default in (("right", [1, 0, 0]), ("up", [0, 1, 0]), ("look", [0, 0, -1])):
        v = part.get(key, default)
        vx, vy, vz = float(v[0]), float(v[1]), float(v[2])
        out[key] = [vx * c + vz * s, vy, -vx * s + vz * c]
    return out


def make_viewport_sheet(scenes, out, width=None, height=None, max_viewports=16, highlight_geom=False):
    if not scenes:
        return
    chosen = scenes[:max(1, max_viewports)]
    tile_w = int(width or 320)
    tile_h = int(height or 320)
    angles = (0, 90, 180, 270)
    cols = len(angles)
    rows = len(chosen)
    sheet = Image.new("RGB", (cols * tile_w, rows * tile_h), (18, 20, 26))

    def render_row(scene):
        pivot = scene.get("pivot") or [0.0, 0.0, 0.0]
        cx, cz = float(pivot[0]), float(pivot[2])
        stage_ids = set(scene.get("stagePartIds") or [])
        bg_c = c255(scene.get("bgColor", [0.09, 0.1, 0.13]))
        bg_a = clamp(1.0 - float(scene.get("bgTransparency", 0.0)))
        base_bg = tuple(int(round(22 * (1.0 - bg_a) + bg_c[i] * bg_a)) for i in range(3))
        name = str(scene.get("name") or scene.get("path") or "ViewportFrame")
        errs = int(scene.get("errors") or 0)
        warns = int(scene.get("warnings") or 0)
        no_cam = bool(scene.get("cameraUnavailable"))
        src_aspect = scene.get("aspect")
        rw, rh = tile_w, tile_h
        if isinstance(src_aspect, (int, float)) and math.isfinite(src_aspect) and 0.1 < src_aspect < 10.0:
            tile_aspect = tile_w / max(1.0, float(tile_h))
            if abs(src_aspect - tile_aspect) > 0.05:
                if src_aspect > tile_aspect:
                    rh = max(16, int(round(tile_w / src_aspect)))
                else:
                    rw = max(16, int(round(tile_h * src_aspect)))
        ox = (tile_w - rw) // 2
        oy = (tile_h - rh) // 2
        tiles = []
        for deg in angles:
            if deg == 0:
                rot_parts = scene.get("parts") or []
            else:
                rad = math.radians(deg)
                c, s = math.cos(rad), math.sin(rad)
                rot_parts = [
                    p if p.get("id") in stage_ids else _rotate_part_y(p, cx, cz, c, s)
                    for p in (scene.get("parts") or [])
                ]
            rot_scene = dict(scene, parts=rot_parts)
            vr = ViewportRenderer(rot_scene, rw, rh, highlight_geom=highlight_geom)
            fg = vr.image()
            tile = Image.new("RGBA", (tile_w, tile_h), (16, 18, 24, 255))
            inner = Image.new("RGBA", (rw, rh), base_bg + (255,))
            inner.alpha_composite(fg)
            tile.paste(inner, (ox, oy))
            tile_rgb = tile.convert("RGB")
            tags = [f"{name} {deg}deg"]
            if errs > 0:
                tags.append(f"err={errs}")
            elif warns > 0:
                tags.append(f"warn={warns}")
            if vr.zfight_mask is not None and vr.zfight_mask.any():
                tags.append("ZF")
            if no_cam:
                tags.append("no_cam")
            label = " | ".join(tags)
            font = load_font(11)
            tw, th = text_width(font, label), line_height(font)
            draw = ImageDraw.Draw(tile_rgb)
            draw.rounded_rectangle([2, 4, min(tile_w - 2, tw + 10), th + 9], radius=3, fill=(12, 14, 18))
            badge_col = (255, 110, 120) if errs > 0 else (255, 235, 110)
            draw.text((6, 6), label, fill=badge_col, font=font)
            tiles.append(tile_rgb)
        return tiles

    with ThreadPoolExecutor(max_workers=min(rows, 4)) as pool:
        for r_idx, tiles in enumerate(pool.map(render_row, chosen)):
            for c_idx, tile in enumerate(tiles):
                sheet.paste(tile, (c_idx * tile_w, r_idx * tile_h))
    if isinstance(out, (str, os.PathLike)):
        sheet.save(out)
    else:
        sheet.save(out, format="PNG")
    trunc_note = f", truncated from {len(scenes)}" if len(scenes) > rows else ""
    print(f"wrote {out} ({rows} viewport(s), {rows * cols} tiles{trunc_note})")
    return {"renderedViewports": rows, "totalViewports": len(scenes), "truncated": len(scenes) > rows}


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------


def load_packed(f):
    snaps = []
    while line := f.readline():
        snap = json.loads(line)
        parts = snap["parts"]
        if "count" in parts:
            rows = np.frombuffer(f.read(parts["count"] * PART_COLUMNS * 8), dtype="<f8")
            parts["rows"] = rows.reshape(-1, PART_COLUMNS) + 0.0
        snaps.append(snap)
    return snaps


def load_snapshots(path):
    with open(path, "rb") as f:
        if f.read(len(PACKED)) == PACKED:
            return load_packed(f)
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


def make_sheet(snaps, out, cols, max_frames, width, height, debug_ui, no_telemetry=False, highlight_geom=False):
    n = len(snaps)
    if n == 0:
        return
    k = max(1, min(max_frames, n))
    if k <= 1:
        idx = [0]
    else:
        idx = [round(i * (n - 1) / (k - 1)) for i in range(k)]
    rows = math.ceil(k / cols)
    cw, ch = _dims(snaps[0], width, height)
    sheet = Image.new("RGB", (cols * cw, rows * ch), (20, 22, 26))

    def render_panel(fi):
        snap = snaps[fi]
        img = Renderer(snap, cw, ch, debug_ui, no_telemetry=True, highlight_geom=highlight_geom).render().convert("RGB")
        raw_label = snap.get("label")
        if raw_label is None:
            raw_label = (snap.get("camera") or {}).get("label")
        label = str(raw_label) if raw_label not in (None, "") else ""
        if not label and not no_telemetry:
            meta = snap.get("meta") or {}
            label = (f"t={meta.get('simTime', 0.0):.2f}s · f={meta.get('frame', 0)} | "
                     f"errs={meta.get('errorCount', 0)}")
        if label:
            font = load_font(12)
            tw, th = text_width(font, label), line_height(font)
            draw = ImageDraw.Draw(img)
            draw.rounded_rectangle([2, 4, tw + 12, th + 9], radius=3, fill=(12, 14, 18))
            draw.text((6, 6), label, fill=(255, 235, 110), font=font)
        return img

    with ThreadPoolExecutor(max_workers=min(n, 4)) as pool:
        for i, img in enumerate(pool.map(render_panel, idx)):
            r, c = divmod(i, cols)
            sheet.paste(img, (c * cw, r * ch))
    sheet.save(out)
    print(f"wrote {out} ({k} frames)")


def make_mp4(snaps, out, fps, width, height, debug_ui, no_telemetry=False, highlight_geom=False):
    tmp = tempfile.mkdtemp(prefix="rbxsim_mp4_")
    try:
        cw, ch = None, None
        for i, s in enumerate(snaps):
            if cw is None:
                cw, ch = _dims(s, width, height)
            img = Renderer(s, cw, ch, debug_ui, no_telemetry, highlight_geom=highlight_geom).render().convert("RGB")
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


def flicker_diff_images(path_a, path_b, out_path=None, threshold=16, min_pixels=24):
    a = Image.open(path_a).convert("RGB")
    b = Image.open(path_b).convert("RGB")
    if a.size != b.size:
        b = b.resize(a.size, Image.Resampling.BILINEAR)
    arr_a = np.array(a, dtype=np.int16)
    arr_b = np.array(b, dtype=np.int16)
    diff_signed = arr_b - arr_a
    raw_max = np.max(np.abs(diff_signed), axis=2)
    raw_mask = raw_max > threshold
    h, w = arr_a.shape[:2]
    pad_a = np.pad(arr_a, ((1, 1), (1, 1), (0, 0)), mode="edge")
    pad_b = np.pad(arr_b, ((1, 1), (1, 1), (0, 0)), mode="edge")
    a_min = np.full((h, w, 3), 255, dtype=np.int16)
    a_max = np.zeros((h, w, 3), dtype=np.int16)
    b_min = np.full((h, w, 3), 255, dtype=np.int16)
    b_max = np.zeros((h, w, 3), dtype=np.int16)
    for dy in range(3):
        for dx in range(3):
            sl_a = pad_a[dy:dy + h, dx:dx + w]
            sl_b = pad_b[dy:dy + h, dx:dx + w]
            np.minimum(a_min, sl_a, out=a_min)
            np.maximum(a_max, sl_a, out=a_max)
            np.minimum(b_min, sl_b, out=b_min)
            np.maximum(b_max, sl_b, out=b_max)
    out_b = np.max(np.maximum(0, np.maximum(a_min - arr_b, arr_b - a_max)), axis=2)
    out_a = np.max(np.maximum(0, np.maximum(b_min - arr_a, arr_a - b_max)), axis=2)
    shift_tol_mask = raw_mask & (np.minimum(out_b, out_a) > threshold)
    stripe_mask = np.zeros((h, w), dtype=bool)
    df = diff_signed.astype(np.int32)
    thr2 = int(threshold) * int(threshold)
    if w >= 3:
        dot_l = np.sum(df[:, 1:-1] * df[:, :-2], axis=2)
        dot_r = np.sum(df[:, 1:-1] * df[:, 2:], axis=2)
        stripe_mask[:, 1:-1] |= raw_mask[:, 1:-1] & raw_mask[:, :-2] & raw_mask[:, 2:] & (dot_l < -thr2) & (dot_r < -thr2)
    if h >= 3:
        dot_u = np.sum(df[1:-1, :] * df[:-2, :], axis=2)
        dot_d = np.sum(df[1:-1, :] * df[2:, :], axis=2)
        stripe_mask[1:-1, :] |= raw_mask[1:-1, :] & raw_mask[:-2, :] & raw_mask[2:, :] & (dot_u < -thr2) & (dot_d < -thr2)
    flicker_mask = shift_tol_mask | stripe_mask
    flicker_pixels = int(flicker_mask.sum())
    shift_pixels = int(shift_tol_mask.sum())
    stripe_pixels = int(stripe_mask.sum())
    raw_pixels = int(raw_mask.sum())
    total_pixels = int(h * w)
    if out_path:
        vis = (arr_a // 2).astype(np.uint8)
        edge_shift = raw_mask & ~flicker_mask
        vis[edge_shift] = (140, 125, 45)
        vis[flicker_mask] = (255, 0, 220)
        Image.fromarray(vis, "RGB").save(out_path)
    return {
        "flickerDetected": flicker_pixels >= int(min_pixels),
        "flickerPixels": flicker_pixels,
        "shiftTolerantPixels": shift_pixels,
        "stripePixels": stripe_pixels,
        "rawChangedPixels": raw_pixels,
        "totalPixels": total_pixels,
        "flickerPercent": round(100.0 * flicker_pixels / max(1, total_pixels), 4),
        "rawChangedPercent": round(100.0 * raw_pixels / max(1, total_pixels), 4),
        "threshold": int(threshold),
        "minPixels": int(min_pixels),
        "out": out_path,
    }


def main(argv=None):
    p = argparse.ArgumentParser(description="rbxsim headless visual renderer")
    p.add_argument("--input", help="snapshot .json or .jsonl sequence")
    p.add_argument("--diff", nargs=2, metavar=("PNG_A", "PNG_B"), help="visual pixel-diff two PNGs (prints JSON)")
    p.add_argument("--flicker-diff", nargs=2, metavar=("PNG_A", "PNG_B"), help="GPU micro-nudge flicker diff two PNGs (prints JSON)")
    p.add_argument("--threshold", type=int, default=None, help="pixel diff threshold (0-255)")
    p.add_argument("--min-pixels", type=int, default=24, help="minimum flicker pixels to flag GPU Z-fighting")
    p.add_argument("--out", help="output PNG for --diff / --flicker-diff (alias for --png)")
    p.add_argument("--png", help="render a single frame to this PNG")
    p.add_argument("--sheet", help="render a contact-sheet grid of frames")
    p.add_argument("--viewport-sheet", help="render 4-angle turntable sheet of ViewportFrame scenes")
    p.add_argument("--mp4", help="render all frames to H.264 MP4 via ffmpeg")
    p.add_argument("--fps", type=int, default=15, help="MP4 frame rate")
    p.add_argument("--width", type=int, help="override viewport width")
    p.add_argument("--height", type=int, help="override viewport height")
    p.add_argument("--frame", type=int, default=0, help="frame index for --png")
    p.add_argument("--cols", type=int, default=3, help="contact-sheet columns")
    p.add_argument("--max-frames", type=int, default=None, help="contact-sheet max frames or viewports")
    p.add_argument("--debug-ui", action="store_true", help="draw UI debug overlays")
    p.add_argument("--highlight-geom", action="store_true", help="highlight coplanar Z-fights and geometry clips")
    p.add_argument("--no-telemetry", action="store_true", help="omit the t/frame/errors pill")
    args = p.parse_args(argv)

    if not args.diff and not args.flicker_diff and not args.input:
        p.error("either --input, --diff, or --flicker-diff is required")

    if args.diff:
        out_path = args.out or args.png
        thresh = 4 if args.threshold is None else args.threshold
        result = diff_images(args.diff[0], args.diff[1], out_path=out_path, threshold=thresh)
        print(json.dumps(result))
        return 0

    if args.flicker_diff:
        out_path = args.out or args.png
        thresh = 16 if args.threshold is None else args.threshold
        result = flicker_diff_images(args.flicker_diff[0], args.flicker_diff[1],
                                     out_path=out_path, threshold=thresh, min_pixels=args.min_pixels)
        print(json.dumps(result))
        return 0

    snaps = load_snapshots(args.input)
    if not snaps:
        print("No snapshots loaded from " + args.input, file=sys.stderr)
        return 2

    if args.viewport_sheet:
        max_vp = 16 if args.max_frames is None else args.max_frames
        make_viewport_sheet(snaps, args.viewport_sheet, args.width, args.height,
                            max_viewports=max_vp, highlight_geom=args.highlight_geom)

    if args.png:
        idx = min(args.frame, len(snaps) - 1)
        w, h = _dims(snaps[idx], args.width, args.height)
        img = Renderer(snaps[idx], w, h, args.debug_ui, args.no_telemetry,
                       highlight_geom=args.highlight_geom).render()
        img.convert("RGB").save(args.png)
        print(f"wrote {args.png} ({w}x{h}, frame {idx})")

    if args.sheet:
        max_f = 12 if args.max_frames is None else args.max_frames
        make_sheet(snaps, args.sheet, args.cols, max_f,
                   args.width, args.height, args.debug_ui, args.no_telemetry,
                   highlight_geom=args.highlight_geom)

    if args.mp4:
        make_mp4(snaps, args.mp4, args.fps, args.width, args.height, args.debug_ui,
                 args.no_telemetry, highlight_geom=args.highlight_geom)

    return 0


def serve():
    """One JSON list of arguments per line in, one JSON reply per line out, so a run's pictures share one start-up."""
    global _warned_old_billboards
    for line in sys.stdin.buffer:
        _warned_old_billboards = False
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), warnings.catch_warnings():
            try:
                ok = main(json.loads(line)) == 0
            except (Exception, SystemExit):
                ok = False
        print(json.dumps({"ok": ok, "stdout": out.getvalue(), "stderr": err.getvalue()}), flush=True)


if __name__ == "__main__":
    sys.exit(serve() if sys.argv[1:] == ["--serve"] else main())
