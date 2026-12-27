import functools
import math

import numpy as np
from PIL import Image, ImageChops, ImageFilter

EARTH_TILT = 23.5
SHADOW_MAP_SIZE = 384
SHADOW_SPLITS = (0.0, 40.0, 150.0, 600.0)
LARGE_PRIMITIVE = 4096
COARSE, BLOCK = 4, 8
STAGGER = np.array([0, 2, 1, 3])
TEXEL_BATCH = 2_000_000
PARALLELOGRAM, TRIANGLE, BALL = 0, 1, 2
FIELD_SCALE = 4
LUMA = (0.2126, 0.7152, 0.0722)


def clamp(value, low=0.0, high=1.0):
    return low if value < low else high if value > high else value


def mix(a, b, t):
    return tuple(x + (y - x) * t for x, y in zip(a, b))


def color(values, default):
    return tuple(float(v) for v in (default if values is None else values))


def sun_direction(clock_time, latitude):
    hour = (clock_time % 24.0) / 12.0 * math.pi
    tilt = math.radians(latitude - EARTH_TILT)
    return math.sin(hour) * math.cos(tilt), -math.cos(hour) * math.cos(tilt), math.sin(tilt)


def upscale(values, size):
    pixels = np.clip(values * 255.0 + 0.5, 0, 255).astype(np.uint8)
    return Image.fromarray(pixels).resize(size, Image.Resampling.BILINEAR)


class Lighting:
    def __init__(self, light, clock, brightness, ambient, night, legacy_sun):
        latitude = light.get("geographicLatitude")
        self.sun = legacy_sun if latitude is None else sun_direction(clock, float(latitude))
        self.daylight = clamp((self.sun[1] + 0.1) / 0.3, 0.08, 1.0)
        self.sun_strength = 1.0 if latitude is None else clamp(self.sun[1] / 0.06)
        self.exposure = 2.0 ** clamp(float(light.get("exposureCompensation", 0.0)), -4.0, 4.0)
        self.shadows = bool(light.get("globalShadows", False))
        self.softness = clamp(float(light.get("shadowSoftness", 0.2)))

        self.sky_ambient = self.ground_ambient = None
        if "colorShiftTop" in light or "colorShiftBottom" in light:
            base = color(light.get("ambient"), (0.4, 0.4, 0.45))
            outdoor = color(light.get("outdoorAmbient"), base)
            top = color(light.get("colorShiftTop"), (0, 0, 0))
            bottom = color(light.get("colorShiftBottom"), (0, 0, 0))
            lift = tuple(a - b * brightness for a, b in zip(ambient, base))
            scale = min(brightness, 1.25)
            up = [max(a, o) * scale + 0.35 * c * self.daylight for a, o, c in zip(base, outdoor, top)]
            down = [0.8 * a * scale + 0.35 * c * self.daylight for a, c in zip(base, bottom)]
            self.sky_ambient = tuple(c + extra for c, extra in zip(up, lift))
            self.ground_ambient = tuple(c + extra for c, extra in zip(down, lift))

        self.atmosphere = None
        atmosphere = light.get("atmosphere")
        if atmosphere:
            self.haze_color = color(atmosphere.get("color"), (0.78, 0.67, 0.42))
            self.haze_decay = color(atmosphere.get("decay"), (0.36, 0.24, 0.05))
            self.density = clamp(float(atmosphere.get("density", 0.395)))
            self.offset = clamp(float(atmosphere.get("offset", 0.0)))
            self.haze = clamp(float(atmosphere.get("haze", 0.0)), 0.0, 10.0)
            self.glare = clamp(float(atmosphere.get("glare", 0.0)), 0.0, 10.0)
            if self.density > 0 or self.haze > 0:
                self.atmosphere = atmosphere
        self.aerial = self.atmosphere is not None and self.density > 0
        if self.aerial:
            self.extinction = 0.004 * self.density ** 1.5
            self.fog_limit = 1.0 - 0.5 * self.offset
            self.fog_color = tuple(c * self.daylight for c in mix(self.haze_decay, self.haze_color, 0.65))
        self.haze_image = None

        sky = light.get("sky")
        self.stars = clamp(float((sky or {}).get("starCount", 3000)) / 3000.0, 0.0, 2.0)
        self.celestial = bool(sky.get("celestialBodiesShown", True)) if sky else latitude is not None
        self.sun_size = float((sky or {}).get("sunAngularSize", 21.0))
        self.moon_size = float((sky or {}).get("moonAngularSize", 11.0))
        self.night = night
        self.bloom = light.get("bloom")
        self.correction = light.get("colorCorrection")
        self.rays = light.get("sunRays")
        self.balls = {}

    def ambient(self, default, normal):
        if self.sky_ambient is None:
            return default
        return mix(self.ground_ambient, self.sky_ambient, 0.5 + 0.5 * normal[1])

    def expose(self, rgb):
        if self.exposure == 1.0:
            return rgb
        return tuple(1.0 - (1.0 - clamp(c)) ** self.exposure for c in rgb)

    def fog_factor(self, depth):
        return self.fog_limit * (1.0 - math.exp(-self.extinction * max(0.0, depth)))


def light_spread(facing, cone, surface):
    spot = np.where(cone < 0, 1.0, np.clip((facing - cone) / np.maximum(0.05, 0.25 * (1 - cone)), 0, 1))
    if not surface.any():
        return spot
    width = np.degrees(np.arccos(np.clip(cone, -1, 1))) / 90.0
    lobe = np.clip(facing, 0, 1) ** (0.3 / np.maximum(width, 0.05))
    return np.where(surface, lobe, spot)


def _sun_screen(r, direction):
    x, y, depth = (sum(a * b for a, b in zip(direction, axis)) for axis in (r.right, r.up, r.look))
    if depth < 0.05:
        return None
    return r.width * 0.5 + x / depth * r.scale, r.height * 0.5 - y / depth * r.scale


def _draw_disc(r, rgb, direction, angular_size, tint, strength):
    at = _sun_screen(r, direction)
    if at is None or strength <= 0:
        return
    halo = max(3.0, r.scale * math.tan(math.radians(clamp(angular_size, 0.5, 60.0) * 0.5)))
    x0, x1 = max(0, int(at[0] - halo)), min(r.width, int(at[0] + halo) + 2)
    y0, y1 = max(0, int(at[1] - halo)), min(r.height, int(at[1] + halo) + 2)
    if x0 >= x1 or y0 >= y1:
        return
    xs = np.arange(x0, x1, dtype=np.float32) + 0.5 - at[0]
    ys = np.arange(y0, y1, dtype=np.float32)[:, None] + 0.5 - at[1]
    distance = np.sqrt(xs * xs + ys * ys)
    core = halo * 0.3
    disc = np.clip(core - distance + 0.5, 0, 1)
    glow = 0.45 * np.clip(1 - distance / halo, 0, 1) ** 2
    weight = (np.maximum(disc, glow) * strength)[:, :, None]
    patch = rgb[y0:y1, x0:x1]
    patch += (np.asarray(tint, dtype=np.float32) - patch) * weight


def _haze_fields(r):
    fx = r.lighting
    w, h = max(1, r.width // FIELD_SCALE), max(1, r.height // FIELD_SCALE)
    xs = ((np.arange(w, dtype=np.float32) + 0.5) / w * 2 - 1) * r.tanHalfH
    ys = ((1 - (np.arange(h, dtype=np.float32) + 0.5) / h * 2) * r.tanHalfV)[:, None]
    toward = [sum(a * b for a, b in zip(fx.sun, axis)) for axis in (r.right, r.up, r.look)]
    facing = (toward[0] * xs + toward[1] * ys + toward[2]) / np.sqrt(xs * xs + ys * ys + 1)
    near = (0.5 + 0.5 * facing)[:, :, None]
    tint = (np.asarray(fx.haze_decay, np.float32) * (1 - near)
            + np.asarray(fx.haze_color, np.float32) * near) * fx.daylight
    glare = fx.glare / 10 * min(1.0, fx.haze) * np.clip(facing, 0, 1) ** 8 * fx.sun_strength
    tint = tint + glare[:, :, None] * np.asarray(r.sun_color, np.float32)
    horizon = max(1.0, r.horizon_row() / FIELD_SCALE)
    height = np.clip((np.arange(h, dtype=np.float32) + 0.5) / horizon, 0, 1)[:, None]
    weight = height ** (3.0 / (1 + 0.5 * fx.haze)) * (1 - math.exp(-0.8 * fx.density - 0.35 * fx.haze))
    return tint, np.clip(weight + glare, 0, 1)


def paint_sky(r, sky):
    fx = r.lighting
    if fx.celestial:
        _draw_disc(r, sky, fx.sun, fx.sun_size, mix(r.sun_color, (1, 1, 1), 0.5), clamp(fx.sun[1] / 0.05 + 1))
        _draw_disc(r, sky, tuple(-c for c in fx.sun), fx.moon_size, (0.82, 0.86, 0.95), 0.85 * fx.night)
    image = Image.fromarray((np.clip(sky, 0, 1) * 255.0).astype(np.uint8), "RGB")
    if fx.atmosphere:
        tint, weight = _haze_fields(r)
        fx.haze_image = upscale(tint, (r.width, r.height))
        image = Image.composite(fx.haze_image, image, upscale(weight, (r.width, r.height)))
    return image


def expose_backdrop(r, canvas):
    fx = r.lighting
    if fx.exposure == 1.0:
        return
    curve = [round(255 * fx.expose((i / 255.0,))[0]) for i in range(256)]
    canvas.paste(canvas.convert("RGB").point(curve * 3), (0, 0))


def finish_opaque(r):
    fx = r.lighting
    if fx.shadows and fx.sun[1] > 0.05:
        cast_shadows(r)
    if fx.aerial:
        _aerial_perspective(r)


def _screen_rays(r):
    xs = ((r._xs / r.width * 2 - 1) * r.tanHalfH).astype(np.float32)
    ys = ((1 - r._ys / r.height * 2) * r.tanHalfV).astype(np.float32)[:, None]
    return xs, ys


def _aerial_perspective(r):
    fx = r.lighting
    solid = r.zbuf > 0
    depth = np.divide(1.0, r.zbuf, out=np.zeros_like(r.zbuf), where=solid)
    if r.cpos[1] > 0:
        xs, ys = _screen_rays(r)
        fall = -(r.look[1] + r.right[1] * xs + r.up[1] * ys)
        top = int(clamp(r.horizon_row(), 0, r.height))
        np.divide(r.cpos[1], np.maximum(fall[top:], 1e-6), out=depth[top:], where=~solid[top:])
    fog = fx.fog_limit * (1 - np.exp(-fx.extinction * depth))
    mask = Image.fromarray((fog * 255 + 0.5).astype(np.uint8), "L")
    r.rgba[:, :, :3] = np.asarray(Image.composite(fx.haze_image, _rgb_image(r), mask))
    if r.emissive is not None:
        glow = Image.fromarray(r.emissive, "RGB")
        r.emissive = np.array(Image.composite(Image.new("RGB", glow.size), glow, mask))


def _shadow_tones(r):
    fx, sun = r.lighting, r.sun
    used = r.used_faces
    ids = np.zeros(used[-1] + 1, dtype=np.int32)
    ratios, normals, ball = [(1.0, 1.0, 1.0)], [(0.0, 0.0, 1.0)], [0.0]
    basis = _light_basis(sun)
    tones = {}
    strength, r.sun_visible = r.sun_visible, 0.0
    try:
        for face in used:
            if not face:
                continue
            entry = r.faces.get(face)
            if entry:
                n, radius = entry[1], 0.0
            else:
                ball_face = next((face - k for k in range(3) if face - k in fx.balls), None)
                if ball_face is None:
                    continue
                shade, radius, lit = fx.balls[ball_face]
                n = shade[1]
            facing = sum(a * b for a, b in zip(n, sun))
            if facing <= 0:
                continue
            if radius:
                if ball_face not in tones:
                    tones[ball_face] = r._opaque_shade(*shade)
                dark = tones[ball_face]
            else:
                center = r._face_center(entry[3])
                dark, lit = r._opaque_shade(entry[0], n, entry[2], center, entry[4], entry[5]), r.face_colors[face]
            if dark == lit:
                continue
            ids[face] = len(ratios)
            ratios.append(tuple(min(1.0, (d + 0.5) / (c + 0.5)) for d, c in zip(dark, lit)))
            normals.append((0.0, 0.0, 1.0) if radius else tuple(float(v) for v in np.asarray(n) @ basis))
            ball.append(radius)
    finally:
        r.sun_visible = strength
    return ids, np.array(ratios, np.float32), np.array(normals, np.float32), np.array(ball, np.float32)


def _light_basis(sun):
    s = np.asarray(sun, dtype=np.float64)
    s = s / np.linalg.norm(s)
    helper = np.array([0.0, 0.0, 1.0]) if abs(s[2]) < 0.9 else np.array([1.0, 0.0, 0.0])
    u = np.cross(helper, s)
    u /= np.linalg.norm(u)
    return np.stack([u, np.cross(s, u), s], axis=1)


@functools.lru_cache(maxsize=4096)
def _local_triangles(mesh, shape, size):
    points, faces, middle = mesh(shape, size)
    if not faces:
        return None
    points = np.array(points, dtype=np.float64)
    corners = np.array([(f[0], f[i], f[i + 1]) for f in faces for i in range(1, len(f) - 1)])
    a, b, c = (points[corners[:, k]] for k in range(3))
    normal = np.cross(b - a, c - a)
    normal *= np.where(np.sum(normal * (a - np.asarray(middle)), axis=1) < 0, -1.0, 1.0)[:, None]
    return a, b - a, c - a, normal


def _part_table(r):
    parts = r.snap.get("parts")
    if isinstance(parts, dict) and "rows" in parts:
        rows = parts["rows"]
        details = {int(k): v for k, v in parts["details"].items()}
        shapes = [r.packed_shapes[int(code)] for code in rows[:, 19]]
        return rows[:, :3], rows[:, 3:6], rows[:, 6:15].reshape(-1, 3, 3), rows[:, 18], shapes, details
    listed = list(parts.values()) if isinstance(parts, dict) else list(parts or ())
    if not listed:
        return None
    return (np.array([p["pos"] for p in listed], dtype=np.float64),
            np.array([p.get("size", [1, 1, 1]) for p in listed], dtype=np.float64),
            np.array([[p.get("right", [1, 0, 0]), p.get("up", [0, 1, 0]), p.get("look", [0, 0, -1])]
                      for p in listed], dtype=np.float64),
            np.array([p.get("transparency", 0.0) for p in listed], dtype=np.float64),
            [p.get("shape", "Block") for p in listed],
            {i: p for i, p in enumerate(listed) if p.get("mesh") or p.get("castShadow") is False})


def _casters(r, basis):
    table = _part_table(r)
    if table is None:
        return None
    pos, size, axes, transparency, shapes, details = table
    boxes, prims = [], []
    pos, axes = pos @ basis, axes @ basis
    for i in np.flatnonzero(transparency < 0.5).tolist():
        detail = details.get(i)
        shape = shapes[i]
        extent = None
        if detail:
            if detail.get("castShadow") is False:
                continue
            mesh = detail.get("mesh") or {}
            kind = mesh.get("kind")
            if kind in r.mesh_shapes:
                shape = r.mesh_shapes[kind]
                extent = detail.get("visualSize") or [v * s for v, s in zip(size[i], mesh.get("scale", [1, 1, 1]))]
                extent = tuple(abs(float(v)) for v in extent)
            elif mesh.get("file") or mesh.get("verts"):
                resolve = getattr(r, "caster_triangles", None)
                local = resolve(dict(detail, size=size[i].tolist())) if resolve else None
                if local is not None:
                    prims.append(_triangle_prims(local, pos[i], axes[i], cull=False))
                continue
        name = (shape or "Block").lower()
        if name == "block" and extent is None:
            boxes.append(i)
        elif name in ("ball", "sphere"):
            radius = max(extent or size[i]) / 2
            prims.append(np.array([[*(pos[i] - (radius, radius, 0)), 2 * radius, 0, radius, 0, 2 * radius, 0, BALL]]))
        else:
            local = _local_triangles(r.shape_mesh, shape, extent or tuple(size[i].tolist()))
            if local is not None:
                prims.append(_triangle_prims(local, pos[i], axes[i]))
    if boxes:
        boxes = np.array(boxes)
        reach = axes[boxes] * size[boxes][:, :, None]
        for k in range(3):
            toward = np.where(axes[boxes, k, 2] < 0, -0.5, 0.5)[:, None]
            a, b = reach[:, (k + 1) % 3], reach[:, (k + 2) % 3]
            origin = pos[boxes] + reach[:, k] * toward - (a + b) * 0.5
            prims.append(np.concatenate([origin, a, b, np.full((len(boxes), 1), PARALLELOGRAM)], axis=1))
    return np.concatenate(prims) if prims else None


def _triangle_prims(local, pos, axes, cull=True):
    turn = axes * np.array([[1.0], [1.0], [-1.0]])
    a, e1, e2, normal = local
    if cull:
        keep = normal @ turn[:, 2] > 0
        a, e1, e2 = a[keep], e1[keep], e2[keep]
    return np.concatenate([a @ turn + pos, e1 @ turn, e2 @ turn, np.full((len(a), 1), TRIANGLE)], axis=1)


def _raster_depth(prims, columns, rows):
    depth = np.full((rows, columns), -np.inf, dtype=np.float32)
    ou, ov, oh, au, av, ah, bu, bv, bh, mode = prims.T
    det = au * bv - av * bu
    us, vs = np.stack([ou, ou + au, ou + bu]), np.stack([ov, ov + av, ov + bv])
    fourth = mode != TRIANGLE
    umin, umax = us.min(axis=0), us.max(axis=0)
    vmin, vmax = vs.min(axis=0), vs.max(axis=0)
    far_u, far_v = ou + au + bu, ov + av + bv
    umin, umax = np.where(fourth, np.minimum(umin, far_u), umin), np.where(fourth, np.maximum(umax, far_u), umax)
    vmin, vmax = np.where(fourth, np.minimum(vmin, far_v), vmin), np.where(fourth, np.maximum(vmax, far_v), vmax)
    x0 = np.clip(np.ceil(umin - 0.5), 0, columns).astype(np.int64)
    x1 = np.clip(np.floor(umax - 0.5) + 1, 0, columns).astype(np.int64)
    y0 = np.clip(np.ceil(vmin - 0.5), 0, rows).astype(np.int64)
    y1 = np.clip(np.floor(vmax - 0.5) + 1, 0, rows).astype(np.int64)
    area = np.maximum(0, x1 - x0) * np.maximum(0, y1 - y0)
    keep = (area > 0) & (np.abs(det) > 1e-7)
    inverse = 1.0 / np.where(np.abs(det) > 1e-7, det, 1.0)
    eps = 1e-5
    centers_x = np.arange(columns, dtype=np.float32) + 0.5
    centers_y = np.arange(rows, dtype=np.float32)[:, None] + 0.5

    def heights(s, t, h, a, b, kind):
        inside = (s >= -eps) & (t >= -eps) & (s <= 1 + eps) & (t <= 1 + eps)
        inside &= (kind != TRIANGLE) | (s + t <= 1 + eps)
        round_part = 1 - (2 * s - 1) ** 2 - (2 * t - 1) ** 2
        inside &= (kind != BALL) | (round_part >= 0)
        bulge = np.sqrt(np.maximum(round_part, 0)) * a
        return np.where(inside, np.where(kind == BALL, h + bulge, h + s * a + t * b), -np.inf)

    for i in np.flatnonzero(keep & (area > LARGE_PRIMITIVE)).tolist():
        o_u, o_v, h, a_u, a_v, a_h, b_u, b_v, b_h, kind = prims[i].tolist()
        inv = float(inverse[i])
        dx, dy = centers_x[x0[i]:x1[i]] - o_u, centers_y[y0[i]:y1[i]] - o_v
        s, t = (b_v * inv) * dx - (b_u * inv) * dy, (a_u * inv) * dy - (a_v * inv) * dx
        window = depth[y0[i]:y1[i], x0[i]:x1[i]]
        if kind == BALL:
            np.maximum(window, heights(s, t, h, a_h, b_h, kind), out=window, casting="unsafe")
            continue
        inside = (np.minimum(s, t) >= -eps) & ((s + t if kind == TRIANGLE else np.maximum(s, t)) <= 1 + eps)
        np.maximum(window, h + s * a_h + t * b_h, out=window, where=inside)

    small = np.flatnonzero(keep & (area <= LARGE_PRIMITIVE))
    ends = np.cumsum(area[small])
    first = 0
    flat = depth.ravel()
    while first < len(small):
        done = ends[first - 1] if first else 0
        last = max(first + 1, int(np.searchsorted(ends, done + TEXEL_BATCH, side="right")))
        chosen = small[first:last]
        counts = area[chosen]
        owner = np.repeat(chosen, counts)
        offset = np.arange(len(owner)) - np.repeat(np.cumsum(counts) - counts, counts)
        width = np.repeat(x1[chosen] - x0[chosen], counts)
        row, column = np.divmod(offset, width)
        column += x0[owner]
        row += y0[owner]
        dx, dy = column + 0.5 - ou[owner], row + 0.5 - ov[owner]
        inv = inverse[owner]
        s = (bv[owner] * dx - bu[owner] * dy) * inv
        t = (au[owner] * dy - av[owner] * dx) * inv
        value = heights(s, t, oh[owner], ah[owner], bh[owner], mode[owner])
        hit = np.isfinite(value)
        np.maximum.at(flat, row[hit] * columns + column[hit], value[hit].astype(np.float32))
        first = last
    return depth


def cast_shadows(r):
    if not r.owner.any():
        return
    ids, ratios, normals, balls = _shadow_tones(r)
    if len(ratios) == 1:
        return
    basis = _light_basis(r.sun)
    prims = _casters(r, basis)
    if prims is None:
        return
    eye = np.asarray(r.cpos) @ basis
    prims[:, :3] -= eye
    rays = (np.stack([r.right, r.up, r.look]) @ basis).astype(np.float32)
    xs, ys = _screen_rays(r)
    slope = -normals[:, :2] / np.maximum(normals[:, 2:], 0.05)
    softness = r.lighting.softness

    def place(z, x, y):
        return [((rays[0, k] * x + rays[2, k]) + rays[1, k] * y) * z for k in range(3)]

    grid = np.arange(-(-r.height // COARSE))[:, None], np.arange(-(-r.width // COARSE))[None, :]
    rows = np.minimum(grid[0] * COARSE + STAGGER[grid[1] % COARSE], r.height - 1)
    columns = np.minimum(grid[1] * COARSE + STAGGER[grid[0] % COARSE], r.width - 1)
    shade = ids[r.owner[rows, columns]]
    rows, columns, shade = rows[shade > 0], columns[shade > 0], shade[shade > 0]
    if not rows.size:
        return
    z = 1.0 / r.zbuf[rows, columns]
    where = place(z, xs[columns], ys[rows, 0])
    maps, lit = [], np.ones(len(z), dtype=bool)
    for near, far in zip(SHADOW_SPLITS, SHADOW_SPLITS[1:]):
        chosen = np.flatnonzero((z >= near) & (z < far))
        shadow_map = ShadowMap(prims, eye, *(values[chosen] for values in where)) if chosen.size else None
        maps.append(shadow_map)
        if shadow_map and shadow_map.depth is not None:
            lit[chosen] = shadow_map.nearest(*(values[chosen] for values in where), shade[chosen], slope, balls)
    if lit.all():
        return

    down, across = -(-r.height // BLOCK), -(-r.width // BLOCK)
    cell = (rows // BLOCK) * across + columns // BLOCK
    receivers = np.bincount(cell, minlength=down * across).reshape(down, across)
    bright = np.bincount(cell[lit], minlength=down * across).reshape(down, across)
    dark = (receivers > 0) & (bright == 0)
    mixed = ((bright > 0) & (bright < receivers)) | (receivers == 0)
    around = np.pad(np.stack([bright > 0, bright < receivers]), ((0, 0), (1, 1), (1, 1)))
    around = np.logical_or.reduce([around[:, 1 + dy:1 + dy + down, 1 + dx:1 + dx + across]
                                   for dy in (-1, 0, 1) for dx in (-1, 0, 1)])
    mixed |= around[0] & around[1]
    dark &= ~mixed
    block_rows, block_columns = np.nonzero(mixed | dark)
    inner = np.arange(BLOCK * BLOCK)
    rows = (block_rows[:, None] * BLOCK + inner // BLOCK).ravel()
    columns = (block_columns[:, None] * BLOCK + inner % BLOCK).ravel()
    inside = (rows < r.height) & (columns < r.width)
    rows, columns = rows[inside], columns[inside]
    shade = ids[r.owner[rows, columns]]
    rows, columns, shade = rows[shade > 0], columns[shade > 0], shade[shade > 0]
    pixels = rows * r.width + columns
    edge = mixed[rows // BLOCK, columns // BLOCK]
    visible = np.zeros(len(pixels), dtype=np.float32)
    z = 1.0 / r.zbuf.ravel()[pixels]
    visible[z >= SHADOW_SPLITS[-1]] = 1.0
    for near, far, shadow_map in zip(SHADOW_SPLITS, SHADOW_SPLITS[1:], maps):
        chosen = np.flatnonzero(edge & (z >= near) & (z < far))
        if not chosen.size:
            continue
        if shadow_map is None or shadow_map.depth is None:
            visible[chosen] = 1.0
            continue
        where = place(z[chosen], xs[columns[chosen]], ys[rows[chosen], 0])
        visible[chosen] = shadow_map.soft(*where, shade[chosen], slope, balls, softness)
    shown = visible < 0.999
    pixels, shade, visible = pixels[shown], shade[shown], visible[shown]
    factor = 1 - (1 - visible[:, None]) * (1 - ratios[shade])
    flat = r.rgba.reshape(-1, 4)
    flat[pixels, :3] = (flat[pixels, :3] * factor + 0.5).astype(np.uint8)


class ShadowMap:
    def __init__(self, prims, eye, u, v, h):
        u0, u1, v0, v1 = float(u.min()), float(u.max()), float(v.min()), float(v.max())
        texel = max(u1 - u0, v1 - v0, 1.0) / (SHADOW_MAP_SIZE - 8)
        self.texel = texel = 2.0 ** (math.ceil(math.log2(texel) * 2) / 2)
        self.first_u, self.first_v = math.floor((u0 + eye[0]) / texel) - 3, math.floor((v0 + eye[1]) / texel) - 3
        self.u0, self.v0 = self.first_u * texel - eye[0], self.first_v * texel - eye[1]
        self.columns, self.rows = int((u1 - self.u0) / texel) + 5, int((v1 - self.v0) / texel) + 5
        self.depth = None
        origin, a, b = prims[:, :3], prims[:, 3:6], prims[:, 6:9]
        low = origin + np.minimum(a, 0) + np.minimum(b, 0)
        high = origin + np.maximum(a, 0) + np.maximum(b, 0)
        near = ((high[:, 0] >= self.u0) & (low[:, 0] <= u1 + 3 * texel)
                & (high[:, 1] >= self.v0) & (low[:, 1] <= v1 + 3 * texel) & (high[:, 2] >= float(h.min())))
        if near.any():
            local = prims[near]
            local[:, 0] -= self.u0
            local[:, 1] -= self.v0
            local[:, [0, 1, 3, 4, 6, 7]] /= texel
            self.depth = _raster_depth(local, self.columns, self.rows).ravel()

    def _prepare(self, u, v, h, shade, slope, balls):
        scale = np.float32(1 / self.texel)
        fu, fv = (u - np.float32(self.u0)) * scale - 0.5, (v - np.float32(self.v0)) * scale - 0.5
        bias = (0.03 + 0.25 * self.texel + np.where(balls > 0, 2 * self.texel + 0.1 * balls, 0)).astype(np.float32)
        turn = (slope * self.texel).astype(np.float32)[shade]
        gu, gv = turn[:, 0], turn[:, 1]
        return fu, fv, gu, gv, h + bias[shade] - gu * fu - gv * fv

    def nearest(self, *args):
        fu, fv, gu, gv, limit = self._prepare(*args)
        tu = np.clip(np.rint(fu), 0, self.columns - 1).astype(np.int32)
        tv = np.clip(np.rint(fv), 0, self.rows - 1).astype(np.int32)
        return self.depth[tv * self.columns + tu] <= limit + gu * tu + gv * tv

    def soft(self, u, v, h, shade, slope, balls, softness):
        fu, fv, gu, gv, limit = self._prepare(u, v, h, shade, slope, balls)
        spacing = np.float32(1 + 2 * softness)
        lattice_u = (fu + np.float32(self.first_u)) / spacing
        lattice_v = (fv + np.float32(self.first_v)) / spacing
        base_u, base_v = np.floor(lattice_u), np.floor(lattice_v)
        wu, wv = lattice_u - base_u, lattice_v - base_v
        taps_u = [np.clip(np.rint((base_u + i) * spacing) - self.first_u, 0, self.columns - 1).astype(np.int32) for i in (0, 1)]
        taps_v = [np.clip(np.rint((base_v + i) * spacing) - self.first_v, 0, self.rows - 1).astype(np.int32) for i in (0, 1)]
        visible = np.zeros(len(u), dtype=np.float32)
        for tu, weight_u in zip(taps_u, (1 - wu, wu)):
            for tv, weight_v in zip(taps_v, (1 - wv, wv)):
                visible += weight_u * weight_v * (self.depth[tv * self.columns + tu] <= limit + gu * tu + gv * tv)
        return visible


def _rgb_image(r):
    return Image.fromarray(np.ascontiguousarray(r.rgba[:, :, :3]), "RGB")


def post_process(r):
    fx = r.lighting
    if r.highlight_geom or not (fx.bloom or fx.rays or fx.correction):
        return
    image = _rgb_image(r)
    if fx.bloom:
        image = _bloom(r, image, fx.bloom)
    if fx.rays:
        image = _sun_rays(r, image, fx.rays)
    if fx.correction:
        image = color_correct(image, fx.correction)
    r.rgba[:, :, :3] = np.asarray(image)


def _bloom(r, image, bloom):
    intensity = max(0.0, float(bloom.get("intensity", 0.4)))
    threshold = max(0.0, float(bloom.get("threshold", 0.95)))
    size = clamp(float(bloom.get("size", 24.0)), 0.0, 56.0)
    if intensity == 0:
        return image
    level = np.maximum(np.maximum(r.rgba[:, :, 0], r.rgba[:, :, 1]), r.rgba[:, :, 2]).astype(np.uint16)
    if r.emissive is not None:
        level += r.emissive.max(axis=2)
    gain = np.clip((np.arange(511) / 255.0 - threshold) / 0.05, 0, 1) * 255
    gain = Image.fromarray(gain.astype(np.uint8)[level], "L")
    if gain.getbbox() is None:
        return image
    bright = ImageChops.multiply(image, Image.merge("RGB", (gain, gain, gain)))
    small = bright.resize((max(1, r.width // 4), max(1, r.height // 4)), Image.Resampling.BOX)
    glow = small.filter(ImageFilter.GaussianBlur(max(0.5, size * r.height / 720 / 4)))
    glow = glow.point([min(255, round(i * intensity)) for i in range(256)] * 3)
    return ImageChops.add(image, glow.resize(image.size, Image.Resampling.BILINEAR))


def _sun_rays(r, image, rays):
    intensity, spread = clamp(float(rays.get("intensity", 0.25))), clamp(float(rays.get("spread", 1.0)))
    fx = r.lighting
    at = _sun_screen(r, fx.sun)
    strength = intensity * clamp(fx.sun[1] / 0.05)
    if at is None or strength <= 0:
        return image
    margin = r.height * 0.5
    if not (-margin < at[0] < r.width + margin and -margin < at[1] < r.height + margin):
        return image
    open_sky = r.zbuf == 0
    open_sky[int(clamp(r.horizon_row(), 0, r.height)):] = False
    w, h = max(1, r.width // 4), max(1, r.height // 4)
    mask = Image.fromarray(open_sky.astype(np.uint8) * 255, "L").resize((w, h), Image.Resampling.BOX)
    mask = np.asarray(mask, dtype=np.float32) / 255
    sx, sy = at[0] * w / r.width, at[1] * h / r.height
    xs, ys = np.arange(w, dtype=np.float32) + 0.5, np.arange(h, dtype=np.float32)[:, None] + 0.5
    reach = h * (0.12 + 0.55 * spread)
    falloff = np.exp(-((xs - sx) ** 2 + (ys - sy) ** 2) / (reach * reach))
    source = np.exp(-((xs - sx) ** 2 + (ys - sy) ** 2) / (0.2 * reach) ** 2) * mask
    light = np.zeros((h, w), dtype=np.float32)
    steps = 16
    for i in range(steps):
        t = i / steps
        px = np.floor(xs + (sx - xs) * t).astype(np.int32)
        py = np.floor(ys + (sy - ys) * t).astype(np.int32)
        inside = (px >= 0) & (px < w) & (py >= 0) & (py < h)
        light += np.where(inside, source[np.clip(py, 0, h - 1), np.clip(px, 0, w - 1)], 0)
    light *= falloff * (1.6 * strength / steps)
    streaks = np.clip(light, 0, 1)[:, :, None] * np.asarray(r.sun_color, np.float32)
    streaks = Image.fromarray((streaks * 255).astype(np.uint8), "RGB").filter(ImageFilter.GaussianBlur(1))
    return ImageChops.add(image, streaks.resize(image.size, Image.Resampling.BILINEAR))


def color_correct(image, correction):
    brightness = clamp(float(correction.get("brightness", 0.0)), -1.0, 1.0)
    contrast = 1 + clamp(float(correction.get("contrast", 0.0)), -1.0, 1.0)
    saturation = 1 + clamp(float(correction.get("saturation", 0.0)), -1.0, 1.0)
    tint = color(correction.get("tintColor"), (1, 1, 1))
    offset = ((brightness - 0.5) * contrast + 0.5) * 255
    matrix = []
    for channel in range(3):
        for source in range(3):
            weight = LUMA[source] * (1 - saturation) + (saturation if source == channel else 0)
            matrix.append(weight * contrast * tint[channel])
        matrix.append(offset * tint[channel])
    return image.convert("RGB", tuple(matrix))
