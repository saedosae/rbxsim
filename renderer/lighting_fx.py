import functools
import itertools
import math

import numpy as np
from PIL import Image, ImageFilter

EARTH_TILT = 23.5
SHADOW_MAP_SIZE = 384
SHADOW_SPLITS = (0.0, 40.0, 150.0, 600.0)
LARGE_PRIMITIVE = 4096
COARSE, BLOCK = 4, 8
STAGGER = np.array([0, 2, 1, 3])
TEXEL_BATCH = 2_000_000
PARALLELOGRAM, TRIANGLE, BALL = 0, 1, 2
FIELD_SCALE = 4
STRIP = 16
PIXEL_BATCH = 8192
LUMA = (0.2126, 0.7152, 0.0722)
MATERIALS = {
    "Metal": (0.85, 0.28), "DiamondPlate": (0.85, 0.28), "Foil": (0.9, 0.22),
    "Glass": (0.05, 0.15), "Ice": (0.05, 0.15), "SmoothPlastic": (0.0, 0.4),
    "Cobblestone": (0.0, 0.85), "Slate": (0.0, 0.85), "Concrete": (0.0, 0.85),
    "Wood": (0.0, 0.75), "WoodPlanks": (0.0, 0.75), "Plastic": (0.0, 0.55),
}
LIGHTING_FIELDS = frozenset(("geographicLatitude", "globalShadows", "shadowSoftness", "exposureCompensation",
                             "colorShiftTop", "colorShiftBottom", "atmosphere", "bloom", "colorCorrection",
                             "sunRays", "sky", "environmentSpecularScale", "environmentDiffuseScale"))


def clamp(value, low=0.0, high=1.0):
    return low if value < low else high if value > high else value


def mix(a, b, t):
    return tuple(x + (y - x) * t for x, y in zip(a, b))


def color(values, default):
    return tuple(float(v) for v in (default if values is None else values))


def surface_properties(material, pbr, mesh, modern):
    metallic, roughness = MATERIALS.get(material, MATERIALS["Plastic"])
    emission = (0.0, 0.0, 0.0)
    if mesh is not None:
        factors = getattr(mesh, "metallic", 0.0), getattr(mesh, "roughness", 0.7)
        if factors != (0.0, 0.7) or material not in MATERIALS or material == "Plastic":
            metallic, roughness = factors
        emission = getattr(mesh, "emissive_factor", emission)
        modern = modern or factors != (0.0, 0.7) or np.any(emission)
    if not (modern or pbr) or material in ("Neon", "Glow"):
        return None
    metallic = clamp(float(pbr.get("metallic", metallic)))
    roughness = clamp(float(pbr.get("roughness", roughness)), 0.04, 1)
    emission = pbr.get("emissiveFactor", emission)
    if np.isscalar(emission):
        emission = (emission,) * 3
    return metallic, roughness, tuple(max(0.0, float(v)) for v in emission)


def sun_direction(clock_time, latitude):
    hour = (clock_time % 24.0) / 12.0 * math.pi
    tilt = math.radians(latitude - EARTH_TILT)
    return math.sin(hour) * math.cos(tilt), -math.cos(hour) * math.cos(tilt), math.sin(tilt)


def _strips(height):
    return ((y, min(y + STRIP, height)) for y in range(0, height, STRIP))


class Stretched:
    def __init__(self, small, width, height):
        count = small.height
        self.wide = np.asarray(small.resize((width, count), Image.Resampling.BILINEAR)).reshape(count, width, -1)
        at = np.clip((np.arange(height) + 0.5) * count / height - 0.5, 0, count - 1)
        self.low = np.minimum(at.astype(np.intp), max(0, count - 2))
        self.high = np.minimum(self.low + 1, count - 1)
        self.weight = (at - self.low).astype(np.float32)[:, None]
        filled = self.wide.any(axis=(1, 2))
        self.filled = filled[self.low] | filled[self.high]
        self.source = np.empty((2, STRIP + 2, width), dtype=np.float32)

    def rows(self, y0, y1, channel, out, spare):
        first, last = self.low[y0], self.high[y1 - 1] + 1
        low = self.low[y0:y1] - first
        source, step = self.source[:, :last - first]
        np.copyto(source, self.wide[first:last, :, channel])
        np.subtract(source[1:], source[:-1], out=step[:-1])
        step[-1] = 0
        source.take(low, axis=0, out=out, mode="clip")
        step.take(low, axis=0, out=spare, mode="clip")
        spare *= self.weight[y0:y1]
        out += spare
        out += 0.5
        return np.floor(out, out=out)


def _bytes_image(values):
    return Image.fromarray(np.clip(values * 255.0 + 0.5, 0, 255).astype(np.uint8))


class Lighting:
    def __init__(self, light, clock, brightness, ambient, night, legacy_sun):
        self.modern = not LIGHTING_FIELDS.isdisjoint(light)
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
    y0, y1 = max(0, int(at[1] - halo)), min(len(rgb), int(at[1] + halo) + 2)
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
    glare = np.maximum(facing, 0)
    for _ in range(3):
        glare *= glare
    glare *= fx.glare / 10 * min(1.0, fx.haze) * fx.sun_strength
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
    haze = weight = None
    if fx.atmosphere:
        haze, weight = _haze_fields(r)
        fx.haze_image = _bytes_image(haze)
        if len(sky):
            haze, weight = Stretched(fx.haze_image, r.width, r.height), Stretched(_bytes_image(weight), r.width, r.height)
    pixels = np.full((r.height, r.width, 4), 255, dtype=np.uint8)
    plane, tint, mask, spare = np.empty((4, STRIP, r.width), dtype=np.float32)
    for y0, y1 in _strips(len(sky)):
        color_rows, tint_rows, mask_rows, spare_rows = (b[:y1 - y0] for b in (plane, tint, mask, spare))
        hazy = haze is not None and weight.filled[y0:y1].any()
        if hazy:
            weight.rows(y0, y1, 0, mask_rows, spare_rows)
            mask_rows *= 1 / 255
        for channel in range(3):
            np.multiply(sky[y0:y1, :, channel], 255, out=color_rows)
            np.maximum(color_rows, 0, out=color_rows)
            np.minimum(color_rows, 255, out=color_rows)
            if hazy:
                np.floor(color_rows, out=color_rows)
                haze.rows(y0, y1, channel, tint_rows, spare_rows)
                tint_rows -= color_rows
                tint_rows *= mask_rows
                color_rows += tint_rows
                color_rows += 0.5
            np.copyto(pixels[y0:y1, :, channel], color_rows, casting="unsafe")
    return pixels


def expose_backdrop(r, canvas):
    fx = r.lighting
    if fx.exposure == 1.0:
        return
    curve = [round(255 * fx.expose((i / 255.0,))[0]) for i in range(256)]
    canvas.paste(canvas.convert("RGB").point(curve * 3), (0, 0))


def finish_opaque(r):
    fx = r.lighting
    shiny = any(metal or rough < 0.55 or any(emission) for metal, rough, emission in r.surfaces.values())
    sunlight = None
    if fx.shadows and fx.sun[1] > 0.05:
        if shiny:
            sunlight = np.ones(r.zbuf.size, dtype=np.float32)
        cast_shadows(r, sunlight)
    if r.used_faces[-1] and (shiny or r.pixel_lights):
        surfaces = SurfaceLighting(r)
        if shiny:
            surfaces.sunlight(sunlight)
        if r.pixel_lights:
            for lamp in r._lamps:
                surfaces.lamp(*lamp)
    if fx.aerial:
        _aerial_perspective(r)


def _screen_rays(r):
    xs = ((r._xs / r.width * 2 - 1) * r.tanHalfH).astype(np.float32)
    ys = ((1 - r._ys / r.height * 2) * r.tanHalfV).astype(np.float32)[:, None]
    return xs, ys


def _sphere_bounds(r, pos, radius):
    cx, cy, depth = r.camspace(pos)
    if (depth + radius <= 0 or abs(cx) > depth * r.tanHalfH + radius * r.secH
            or abs(cy) > depth * r.tanHalfV + radius * r.secV):
        return None

    def bounds(center, limit):
        if depth <= radius:
            lo = max(0, center - radius) / (depth + radius) if center > radius else -limit / r.scale
            hi = min(0, center + radius) / (depth + radius) if center < -radius else limit / r.scale
        else:
            d = depth * depth - radius * radius
            spread = radius * math.sqrt(center * center + d)
            lo, hi = (center * depth - spread) / d, (center * depth + spread) / d
        return max(0, math.floor(limit / 2 + r.scale * lo)), min(limit, math.ceil(limit / 2 + r.scale * hi))

    x0, x1 = bounds(cx, r.width)
    y0, y1 = bounds(-cy, r.height)
    if x0 < x1 and y0 < y1:
        return x0, x1, y0, y1, (cx, cy, depth)


def _dot(a, b):
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def _unit(vector):
    scale = 1 / np.sqrt(np.maximum(_dot(vector, vector), 1e-12))
    return [component * scale for component in vector]


class SurfaceLighting:
    def __init__(self, r):
        self.r = r
        self.owners = r.owner.ravel()
        self.colors = r.rgba.view(np.uint32).ravel()
        self.x, self.y = (v.ravel() for v in _screen_rays(r))
        self.slots = np.zeros(r.used_faces[-1] + 1, np.int32)
        entries = [(face, entry, radius) for face, entry, _, radius in _face_entries(r) if face in r.surfaces]
        self.slots[[face for face, _, _ in entries]] = np.arange(1, len(entries) + 1)
        self.base = np.array([(0, 0, 0)] + [entry[0] for _, entry, _ in entries], np.float32)
        self.normals = np.array([(0, 0, 0)] + [entry[1] for _, entry, _ in entries], np.float32).T.copy()
        props = [(0, 1, (0, 0, 0))] + [r.surfaces[face] for face, _, _ in entries]
        self.metal = np.array([m for m, _, _ in props], np.float32)
        rough = np.array([v for _, v, _ in props], np.float32)
        self.emission = np.array([e for _, _, e in props], np.float32)
        self.gloss = (1 - rough) ** 2
        self.exponent = np.clip(2 / rough ** 4 - 2, 2, 512)
        self.shiny = (self.metal > 0) | (rough < 0.55) | self.emission.any(axis=1)
        self.planes = self.centers = None
        if r.normal_planes:
            self.planes = np.zeros((len(props), 3, 3), np.float32)
            for i, (face, _, _) in enumerate(entries, 1):
                if face in r.normal_planes:
                    self.planes[i] = r.normal_planes[face]
            self.smooth = self.planes.any(axis=(1, 2))
        if r.lighting.balls:
            self.centers = np.zeros((len(props), 4), np.float32)
            for i, (_, entry, radius) in enumerate(entries, 1):
                if radius:
                    self.centers[i, :3] = np.asarray(entry[3]) - r.cpos
                    self.centers[i, 3] = radius

    def rays(self, x, y):
        r = self.r
        return [r.look[k] + r.right[k] * x + r.up[k] * y for k in range(3)]

    def normal(self, ids, pixels, x, y, rays):
        n = [axis.take(ids) for axis in self.normals]
        if self.planes is not None:
            varied = np.flatnonzero(self.smooth.take(ids))
            if varied.size:
                a, b, c = self.planes[ids[varied]].transpose(2, 1, 0)
                interpolated = _unit(a * x[varied] + b * y[varied] + c)
                for values, axis in zip(n, interpolated):
                    values[varied] = axis
        if self.centers is not None:
            round_pixels = np.flatnonzero(self.centers[ids, 3])
            if round_pixels.size:
                center = self.centers[ids[round_pixels], :3].T
                depth = 1 / self.r.zbuf.take(pixels[round_pixels])
                direction = _unit([axis[round_pixels] * depth - c for axis, c in zip(rays, center)])
                for values, axis in zip(n, direction):
                    values[round_pixels] = axis
        return n

    def albedo(self, ids, pixels):
        base = self.base.take(ids, axis=0)
        if self.r.texels is not None:
            base *= self.r.texels.take(pixels).view(np.uint8).reshape(-1, 4)[:, :3]
            base *= 1 / 255
        return base

    def specular(self, ids, n, rays, light, incidence, base):
        view = _unit([-axis for axis in rays])
        facing = np.maximum(0, _dot(n, view))
        half = (incidence + facing) / np.sqrt(np.maximum(2 + 2 * _dot(light, view), 1e-8))
        peak = np.minimum(half, 1) ** self.exponent.take(ids)
        metal = self.metal.take(ids)[:, None]
        reflectance = 0.04 + (base - 0.04) * metal
        return reflectance * (3 * self.gloss.take(ids) * peak)[:, None], reflectance, facing, view[1]

    def illuminate(self, pixels, radiance, diffuse=1):
        r = self.r
        out = self.colors.take(pixels).view(np.uint8).reshape(-1, 4)
        gain = 1 - np.exp(-radiance * r.lighting.exposure)
        limit = 255
        rgb = out[:, :3].astype(np.float32) * diffuse
        if not r.lighting.aerial and r.fog_start < r.fog_end < 2000:
            fog = np.clip((1 / r.zbuf.take(pixels) - r.fog_start) / (r.fog_end - r.fog_start), 0, 1)
            haze = 255 * fog[:, None] * np.asarray(r.fog_color, np.float32)
            rgb += haze * (1 - diffuse)
            limit = 255 * (1 - fog[:, None]) + haze
        rgb += (limit - rgb) * gain
        out[:, :3] = np.clip(rgb + 0.5, 0, 255)
        self.colors[pixels] = out.view(np.uint32).ravel()

    def sunlight(self, visibility):
        r = self.r
        pixels = np.flatnonzero(self.shiny[self.slots][self.owners])
        zenith, horizon = np.asarray(r.sky_colors, np.float32)
        sun = np.asarray(r.sun_color, np.float32) * (r.brightness * r.sun_visible)
        emits = self.emission.any()
        if emits and r.emissive is None:
            r.emissive = np.zeros((r.height, r.width, 3), np.uint8)
        for start in range(0, len(pixels), 32768):
            at = pixels[start:start + 32768]
            ids = self.slots.take(self.owners.take(at))
            y, x = np.divmod(at, r.width)
            x, y = self.x.take(x), self.y.take(y)
            rays = self.rays(x, y)
            n = self.normal(ids, at, x, y, rays)
            cosine = np.maximum(0, _dot(n, r.sun))
            base = self.albedo(ids, at)
            spec, reflection, facing, view_y = self.specular(ids, n, rays, r.sun, cosine, base)
            if visibility is not None:
                cosine *= visibility.take(at)
            height = np.clip(2 * n[1] * facing - view_y, -1, 1)[:, None]
            sky = horizon + (zenith - horizon) * np.maximum(height, 0)
            sky *= 1 + 0.85 * np.minimum(height, 0)
            radiance = reflection * sky * self.gloss.take(ids)[:, None]
            radiance += spec * cosine[:, None] * sun
            if emits:
                emission = self.emission.take(ids, axis=0)
                radiance += emission
                r.emissive.reshape(-1, 3)[at] = np.minimum(255, emission * 255 + 0.5)
            self.illuminate(at, radiance, 1 - 0.55 * self.metal.take(ids)[:, None])

    def lamp(self, pos, reach, power, rgb, direction, cone, surface):
        r = self.r
        bounds = _sphere_bounds(r, pos, reach)
        if not bounds or power <= 0 or not any(rgb):
            return
        x0, x1, y0, y1, (cx, cy, depth) = bounds
        relative = [p - c for p, c in zip(pos, r.cpos)]
        tint = np.asarray(rgb, np.float32) * power
        if cone >= 0:
            length = math.hypot(*direction)
            if not length:
                return
            direction = [v / length for v in direction]
        strip = max(1, 65536 // (x1 - x0))
        for top in range(y0, y1, strip):
            bottom = min(y1, top + strip)
            zbuf = r.zbuf[top:bottom, x0:x1]
            if not zbuf.any():
                continue
            distance2 = (cx * zbuf - self.x[x0:x1]) ** 2 + (cy * zbuf - self.y[top:bottom, None]) ** 2
            distance2 += (depth * zbuf - 1) ** 2
            rows, cols = np.nonzero(distance2 < (reach * zbuf) ** 2)
            if not rows.size:
                continue
            distance = np.sqrt(distance2[rows, cols]) / zbuf[rows, cols]
            rows += top
            cols += x0
            pixels = rows * r.width + cols
            z = 1 / r.zbuf.take(pixels)
            x, y = self.x.take(cols), self.y.take(rows)
            rays = self.rays(x, y)
            length = np.maximum(distance, 1e-6)
            light = [(p - axis * z) / length for p, axis in zip(relative, rays)]
            ids = self.slots.take(self.owners.take(pixels))
            weight = (1 - distance / reach) ** 2
            if cone >= 0:
                facing = -_dot(light, direction)
                if surface:
                    width = math.acos(cone) * 2 / math.pi
                    weight *= np.clip(facing, 0, 1) ** (0.3 / max(width, 0.05))
                else:
                    fade = np.clip((facing - cone) / (0.25 * (1 - cone)), 0, 1)
                    weight *= fade * fade * (3 - 2 * fade)
            keep = np.flatnonzero((weight > 0) & (ids != 0))
            if not keep.size:
                continue
            if len(keep) != len(ids):
                pixels, ids, x, y, weight = (v.take(keep) for v in (pixels, ids, x, y, weight))
                rays = [v.take(keep) for v in rays]
                light = [v.take(keep) for v in light]
            n = self.normal(ids, pixels, x, y, rays)
            incidence = np.clip(_dot(n, light), 0, 1)
            weight *= incidence
            if not weight.any():
                continue
            base = self.albedo(ids, pixels)
            spec, _, _, _ = self.specular(ids, n, rays, light, incidence, base)
            base *= 1 - 0.55 * self.metal.take(ids)[:, None]
            self.illuminate(pixels, (base + spec) * weight[:, None] * tint)


def _aerial_perspective(r):
    fx = r.lighting
    top, ground = r.height, None
    if r.cpos[1] > 0:
        xs, ys = _screen_rays(r)
        top = int(clamp(r.horizon_row(), 0, r.height))
        ground = (r.look[1] + r.right[1] * xs) / -r.cpos[1], ys * np.float32(r.up[1] / -r.cpos[1])
    haze = Stretched(fx.haze_image, r.width, r.height)
    nearness, fog, plane, tint, spare = np.empty((5, STRIP, r.width), dtype=np.float32)
    for y0, y1 in _strips(r.height):
        solid = r.zbuf[y0:y1]
        rows = y1 - y0
        if y1 <= top and not solid.any():
            continue
        inverse, mask, color_rows, tint_rows, spare_rows = (b[:rows] for b in (nearness, fog, plane, tint, spare))
        np.copyto(inverse, solid)
        empty = solid == 0
        if empty.any():
            inverse[empty] = np.inf
            first = max(top, y0)
            if ground and first < y1:
                floor = np.maximum(ground[0] + ground[1][first:y1], 1e-6 / r.cpos[1])
                np.copyto(inverse[first - y0:], floor, where=empty[first - y0:])
        np.divide(-fx.extinction, inverse, out=mask)
        np.exp(mask, out=mask)
        np.subtract(1, mask, out=mask)
        mask *= fx.fog_limit * 255
        mask += 0.5
        np.floor(mask, out=mask)
        mask *= 1 / 255
        for channel in range(3):
            target = r.rgba[y0:y1, :, channel]
            np.copyto(color_rows, target)
            haze.rows(y0, y1, channel, tint_rows, spare_rows)
            tint_rows -= color_rows
            tint_rows *= mask
            color_rows += tint_rows
            color_rows += 0.5
            np.copyto(target, color_rows, casting="unsafe")
        if r.emissive is not None and r.emissive[y0:y1].any():
            np.subtract(1, mask, out=mask)
            for channel in range(3):
                target = r.emissive[y0:y1, :, channel]
                np.multiply(target, mask, out=color_rows)
                color_rows += 0.5
                np.copyto(target, color_rows, casting="unsafe")


def _sunless_colors(r, base, normals, centers, nearby, depth):
    fx = r.lighting
    ambient = np.asarray(r.ambient)
    if fx.sky_ambient is not None:
        up = 0.5 + 0.5 * normals[:, 1:2]
        ambient = np.asarray(fx.ground_ambient) * (1 - up) + np.asarray(fx.sky_ambient) * up
    fill = base + (np.sqrt(np.clip(base, 0, 1)) - base) * r.night if r.night else base
    light = fill * ambient
    groups = {}
    group = np.array([groups.setdefault(id(ids), (len(groups), ids))[0] for ids in nearby])
    reached = np.zeros((len(groups), len(r.lights)), dtype=bool)
    for number, ids in groups.values():
        if ids is not None:
            reached[number, ids] = True
    lamps = np.flatnonzero(reached.any(axis=0))
    if lamps.size:
        faces = np.flatnonzero(reached.any(axis=1)[group])
        delta = r.light_pos[lamps] - centers[faces, None, :]
        distance = np.sqrt(np.einsum("ijk,ijk->ij", delta, delta))
        delta /= np.maximum(distance, 1e-6)[:, :, None]
        spread = light_spread(-np.einsum("ijk,jk->ij", delta, r.light_dir[lamps]), r.light_cone[lamps], r.light_surface[lamps])
        weight = np.maximum(0, 1 - distance / r.light_range[lamps]) ** 2 * r.light_power[lamps] * spread
        weight *= np.clip(np.einsum("ijk,ik->ij", delta, normals[faces]), 0.12, 1) * reached[group[faces]][:, lamps]
        if lamps.size > 4:
            np.put_along_axis(weight, np.argpartition(weight, -4, axis=1)[:, :-4], 0, axis=1)
        light[faces] += base[faces] * (weight @ r.light_rgb[lamps])
    shown = 1 - np.exp(-light * fx.exposure)
    if not fx.aerial:
        fog = np.array([r.fog_factor(d) for d in depth])[:, None]
        shown += (np.asarray(r.fog_color) - shown) * fog
    return np.rint(np.clip(shown, 0, 1) * 255)


def _face_entries(r):
    balls = r.lighting.balls
    for face in filter(None, r.used_faces):
        entry = r.faces.get(face)
        if entry:
            if entry[2] not in ("Neon", "Glow"):
                yield face, entry, r.face_colors[face], 0.0
            continue
        first = next((face - k for k in range(3) if face - k in balls), None)
        if first is not None:
            entry, radius, tone = balls[first]
            if entry[2] not in ("Neon", "Glow"):
                yield face, entry, tone, radius


def _shadow_tones(r, include_gloss=False):
    ids = np.zeros(r.used_faces[-1] + 1, dtype=np.int32)
    found = list(_face_entries(r))
    normals = _table([entry[1] for _, entry, _, _ in found])
    sunny = np.flatnonzero(normals @ np.asarray(r.sun, dtype=np.float64) > 0)
    if not sunny.size:
        return ids, np.ones((1, 3), np.float32), None, None
    faces, entries, lit, radii = zip(*[found[i] for i in sunny.tolist()])
    base, _, _, worlds, nearby, depth = zip(*entries)
    normals, faces, lit, radii = normals[sunny], np.array(faces), _table(lit), np.array(radii)
    centers = np.zeros((len(entries), 3))
    lamplit = [i for i, lamps in enumerate(nearby) if lamps is not None]
    if lamplit:
        worlds = [[worlds[i]] if radii[i] else worlds[i] for i in lamplit]
        counts = np.array([len(world) for world in worlds])
        points = _table(itertools.chain.from_iterable(worlds))
        centers[lamplit] = np.add.reduceat(points, np.cumsum(counts) - counts, axis=0) / counts[:, None]
    dark = _sunless_colors(r, _table(base), normals, centers, nearby, depth)
    changed = np.arange(len(faces)) if include_gloss else np.flatnonzero((dark != lit).any(axis=1))
    ids[faces[changed]] = np.arange(1, len(changed) + 1)
    turned = np.where(radii[changed, None] > 0, (0.0, 0.0, 1.0), normals[changed] @ _light_basis(r.sun))
    ratios = np.minimum(1.0, (dark[changed] + 0.5) / (lit[changed] + 0.5))
    return (ids, np.concatenate([np.ones((1, 3)), ratios]).astype(np.float32),
            np.concatenate([[(0.0, 0.0, 1.0)], turned]).astype(np.float32),
            np.concatenate([[0.0], radii[changed]]).astype(np.float32))


def _table(rows):
    return np.fromiter(itertools.chain.from_iterable(rows), dtype=np.float64).reshape(-1, 3)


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


def _reachable(pos, extent, regions):
    radius = 0.5 * np.sqrt(np.einsum("ij,ij->i", extent, extent))
    reachable = np.zeros(len(pos), dtype=bool)
    for u0, u1, v0, v1, lowest in regions:
        margin = radius + 0.02 * max(u1 - u0, v1 - v0, 1.0)
        reachable |= ((pos[:, 0] + margin >= u0) & (pos[:, 0] - margin <= u1) & (pos[:, 1] + margin >= v0)
                      & (pos[:, 1] - margin <= v1) & (pos[:, 2] + margin >= lowest))
    return reachable


def _casters(r, basis, eye, regions):
    table = _part_table(r)
    if table is None:
        return None
    pos, size, axes, transparency, shapes, details = table
    boxes, prims, local, owners = [], [], [], []
    pos, axes = pos @ basis - eye, axes @ basis
    extents = {}
    for i, detail in details.items():
        mesh = detail.get("mesh") or {}
        if mesh:
            scale = mesh.get("scale", [1, 1, 1]) if mesh.get("kind") in r.mesh_shapes else [1, 1, 1]
            extent = detail.get("visualSize") or [v * s for v, s in zip(size[i].tolist(), scale)]
            extents[i] = tuple(abs(float(v)) for v in extent)
    reach = np.array(size, dtype=np.float64)
    round_parts = [i for i, shape in enumerate(shapes) if (shape or "Block").lower() in ("ball", "sphere")]
    if extents:
        reach[list(extents)] = list(extents.values())
    reach[round_parts] = reach[round_parts].max(axis=1, keepdims=True)
    for i in np.flatnonzero((transparency < 0.5) & _reachable(pos, reach, regions)).tolist():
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
                extent = extents[i]
            elif mesh.get("file") or mesh.get("verts"):
                resolve = getattr(r, "caster_triangles", None)
                triangles = resolve(dict(detail, size=size[i].tolist())) if resolve else None
                if triangles is not None:
                    prims.append(_triangle_prims(triangles[:3], pos[i], _handed(axes[i])))
                continue
        name = (shape or "Block").lower()
        if name == "block" and extent is None:
            boxes.append(i)
        elif name in ("ball", "sphere"):
            radius = max(extent or size[i]) / 2
            prims.append(np.array([[*(pos[i] - (radius, radius, 0)), 2 * radius, 0, radius, 0, 2 * radius, 0, BALL]]))
        else:
            triangles = _local_triangles(r.shape_mesh, shape, extent or tuple(size[i].tolist()))
            if triangles is not None:
                local.append(triangles)
                owners.append(i)
    if local:
        turn = np.repeat(_handed(axes[owners]), [len(t[0]) for t in local], axis=0)
        middle = np.repeat(pos[owners], [len(t[0]) for t in local], axis=0)
        *corners, normal = (np.concatenate(values) for values in zip(*local))
        keep = np.einsum("ij,ij->i", normal, turn[:, :, 2]) > 0
        prims.append(_triangle_prims([c[keep] for c in corners], middle[keep], turn[keep]))
    if boxes:
        boxes = np.array(boxes)
        reach = axes[boxes] * size[boxes][:, :, None]
        for k in range(3):
            toward = np.where(axes[boxes, k, 2] < 0, -0.5, 0.5)[:, None]
            a, b = reach[:, (k + 1) % 3], reach[:, (k + 2) % 3]
            origin = pos[boxes] + reach[:, k] * toward - (a + b) * 0.5
            prims.append(np.concatenate([origin, a, b, np.full((len(boxes), 1), PARALLELOGRAM)], axis=1))
    return np.concatenate(prims) if prims else None


def _handed(axes):
    return axes * np.array([[1.0], [1.0], [-1.0]])


def _triangle_prims(corners, pos, turn):
    if turn.ndim == 2:
        a, e1, e2 = (c @ turn for c in corners)
    else:
        a, e1, e2 = (np.einsum("ij,ijk->ik", c, turn) for c in corners)
    return np.concatenate([a + pos, e1, e2, np.full((len(a), 1), TRIANGLE)], axis=1)


def _row_spans(y0, y1):
    counts = y1 - y0
    owner = np.repeat(np.arange(len(y0)), counts)
    return owner, np.arange(len(owner)) + np.repeat(y0 - np.cumsum(counts) + counts, counts)


def _span_pixels(first, counts):
    starts = np.cumsum(counts) - counts
    steps = np.arange(starts[-1] + counts[-1])
    return steps + np.repeat(first - starts, counts), steps - np.repeat(starts, counts)


def _raster_flat(flat, columns, prims, inverse, x0, x1, y0, y1):
    ou, ov, oh, au, av, ah, bu, bv, bh, mode = prims.T
    owner, row = _row_spans(y0, y1)
    sx, tx = bv * inverse, -av * inverse
    dy = row + 0.5 - ov[owner]
    slope_s, slope_t = sx[owner], tx[owner]
    s = (-bu * inverse)[owner] * dy
    t = (au * inverse)[owner] * dy
    eps = 1e-5
    pointed = mode[owner] == TRIANGLE
    low, high = np.full(len(row), -np.inf), np.full(len(row), np.inf)
    for slope, start in ((slope_s, s + eps), (slope_t, t + eps),
                         (np.where(pointed, -slope_s - slope_t, -slope_s), 1 + eps - np.where(pointed, s + t, s)),
                         (np.where(pointed, 0, -slope_t), np.where(pointed, 0, 1 + eps - t))):
        at = -start / np.where(slope == 0, 1, slope)
        low = np.where(slope > 0, np.maximum(low, at), np.where((slope == 0) & (start < 0), np.inf, low))
        high = np.where(slope < 0, np.minimum(high, at), high)
    left = ou[owner] - 0.5
    first = np.ceil(np.clip(low + left, -1, columns + 1)).astype(np.int64)
    last = np.floor(np.clip(high + left, -1, columns + 1)).astype(np.int64)
    first, last = np.maximum(first, x0[owner]), np.minimum(last + 1, x1[owner])
    shown = np.flatnonzero(last > first)
    if not shown.size:
        return
    first, counts, owner = first[shown], (last - first)[shown], owner[shown]
    dx = first - left[shown]
    rise = (sx * ah + tx * bh)[owner]
    start = oh[owner] + s[shown] * ah[owner] + t[shown] * bh[owner] + rise * dx
    ends = np.cumsum(counts)
    begin = 0
    while begin < len(counts):
        done = ends[begin - 1] if begin else 0
        end = max(begin + 1, int(np.searchsorted(ends, done + TEXEL_BATCH, side="right")))
        part = slice(begin, end)
        pixels, steps = _span_pixels(row[shown[part]] * columns + first[part], counts[part])
        value = np.repeat(rise[part].astype(np.float32), counts[part])
        value *= steps
        value += np.repeat(start[part].astype(np.float32), counts[part])
        np.maximum.at(flat, pixels, value)
        begin = end


def _raster_balls(depth, prims, x0, x1, y0, y1):
    for (u, v, h, width, _, bulge, _, _, _, _), left, right, low, high in zip(
            prims.tolist(), x0.tolist(), x1.tolist(), y0.tolist(), y1.tolist()):
        across = (np.arange(left, right, dtype=np.float32) + 0.5 - u) * (2 / width) - 1
        down = (np.arange(low, high, dtype=np.float32) + 0.5 - v) * (2 / width) - 1
        inside = 1 - across * across - (down * down)[:, None]
        window = depth[low:high, left:right]
        np.maximum(window, h + np.sqrt(np.maximum(inside, 0)) * bulge, out=window, where=inside >= 0)


def _raster_depth(prims, columns, rows):
    depth = np.full((rows, columns), -np.inf, dtype=np.float32)
    ou, ov, oh, au, av, ah, bu, bv, bh, mode = prims.T
    det = au * bv - av * bu
    square = mode != TRIANGLE
    limits = []
    for o, a, b, end in ((ou, au, bu, columns), (ov, av, bv, rows)):
        low = o + np.where(square, np.minimum(a, 0) + np.minimum(b, 0), np.minimum(np.minimum(a, b), 0))
        high = o + np.where(square, np.maximum(a, 0) + np.maximum(b, 0), np.maximum(np.maximum(a, b), 0))
        limits.append(np.clip(np.ceil(low - 0.5), 0, end).astype(np.int64))
        limits.append(np.clip(np.floor(high - 0.5) + 1, 0, end).astype(np.int64))
    limits = np.stack(limits)
    x0, x1, y0, y1 = limits
    area = np.maximum(0, x1 - x0) * np.maximum(0, y1 - y0)
    keep = (area > 0) & (np.abs(det) > 1e-7)
    inverse = 1.0 / np.where(np.abs(det) > 1e-7, det, 1.0)
    eps = 1e-5
    centers_x = np.arange(columns, dtype=np.float32) + 0.5
    centers_y = np.arange(rows, dtype=np.float32)[:, None] + 0.5
    for i in np.flatnonzero(keep & (area > LARGE_PRIMITIVE) & (mode != BALL)).tolist():
        o_u, o_v, h, a_u, a_v, a_h, b_u, b_v, b_h, kind = prims[i].tolist()
        inv = float(inverse[i])
        dx, dy = centers_x[x0[i]:x1[i]] - o_u, centers_y[y0[i]:y1[i]] - o_v
        s, t = (b_v * inv) * dx - (b_u * inv) * dy, (a_u * inv) * dy - (a_v * inv) * dx
        window = depth[y0[i]:y1[i], x0[i]:x1[i]]
        inside = (np.minimum(s, t) >= -eps) & ((s + t if kind == TRIANGLE else np.maximum(s, t)) <= 1 + eps)
        np.maximum(window, h + s * a_h + t * b_h, out=window, where=inside)
    small = keep & (area <= LARGE_PRIMITIVE) & (mode != BALL)
    if small.any():
        _raster_flat(depth.reshape(-1), columns, prims[small], inverse[small], *limits[:, small])
    balls = keep & (mode == BALL)
    if balls.any():
        _raster_balls(depth, prims[balls], *limits[:, balls])
    return depth


@functools.lru_cache(maxsize=8)
def _coarse_grid(height, width, coarse, block):
    down, across = np.arange(-(-height // coarse))[:, None], np.arange(-(-width // coarse))[None, :]
    rows = np.minimum(down * coarse + STAGGER[across % coarse], height - 1)
    columns = np.minimum(across * coarse + STAGGER[down % coarse], width - 1)
    rows, columns = (v.ravel() for v in np.broadcast_arrays(rows, columns))
    return rows, columns, rows * width + columns, (rows // block) * -(-width // block) + columns // block


def _block_pixels(chosen, height, width):
    every_row, every_column = np.nonzero(chosen)
    inner = np.arange(BLOCK * BLOCK)
    batch = PIXEL_BATCH // (BLOCK * BLOCK)
    for start in range(0, len(every_row), batch):
        rows, columns = every_row[start:start + batch], every_column[start:start + batch]
        pixels = ((rows * width + columns)[:, None] * BLOCK + (inner // BLOCK * width + inner % BLOCK)).ravel()
        if height % BLOCK or width % BLOCK:
            inside = (rows[:, None] * BLOCK + inner // BLOCK < height) & (columns[:, None] * BLOCK + inner % BLOCK < width)
            pixels = pixels[inside.ravel()]
        yield pixels


def _darken(colors, pixels, factor):
    factor *= colors.take(pixels).view(np.uint8).reshape(-1, 4)
    factor += 0.5
    colors[pixels] = factor.astype(np.uint8).view(np.uint32)[:, 0]


def cast_shadows(r, sunlight=None):
    if not r.used_faces[-1]:
        return
    ids, ratios, normals, balls = _shadow_tones(r, sunlight is not None)
    if len(ratios) == 1:
        return
    basis = _light_basis(r.sun)
    eye = np.asarray(r.cpos) @ basis
    rays = (np.stack([r.right, r.up, r.look]) @ basis).astype(np.float32)
    xs, ys = _screen_rays(r)
    ys = ys[:, 0]
    slope = -normals[:, :2] / np.maximum(normals[:, 2:], 0.05)
    softness = r.lighting.softness
    owner, inverse_depth = r.owner.reshape(-1), r.zbuf.reshape(-1)

    def place(z, x, y):
        return [((rays[0, k] * x + rays[2, k]) + rays[1, k] * y) * z for k in range(3)]

    rows, columns, pixels, cell = _coarse_grid(r.height, r.width, COARSE, BLOCK)
    shade = ids.take(owner.take(pixels))
    facing = np.flatnonzero(shade)
    if not facing.size:
        return
    rows, columns, pixels, cell, shade = (v.take(facing) for v in (rows, columns, pixels, cell, shade))
    z = 1.0 / inverse_depth.take(pixels)
    where = place(z, xs.take(columns), ys.take(rows))
    ranges = []
    for near, far in zip(SHADOW_SPLITS, SHADOW_SPLITS[1:]):
        chosen = np.flatnonzero((z >= near) & (z < far))
        if chosen.size:
            ranges.append((near, far, chosen, [values.take(chosen) for values in where]))
    if not ranges:
        return
    prims = _casters(r, basis, eye, [(float(u.min()), float(u.max()), float(v.min()), float(v.max()), float(h.min()))
                                     for _, _, _, (u, v, h) in ranges])
    if prims is None:
        return
    maps, lit = [], np.ones(len(z), dtype=bool)
    for near, far, chosen, spots in ranges:
        shadow_map = ShadowMap(prims, eye, *spots)
        if shadow_map.depth is not None:
            maps.append((near, far, shadow_map))
            lit[chosen] = shadow_map.nearest(*spots, shade[chosen], slope, balls)
    if lit.all():
        return

    down, across = -(-r.height // BLOCK), -(-r.width // BLOCK)
    receivers = np.bincount(cell, minlength=down * across).reshape(down, across)
    bright = np.bincount(cell[lit], minlength=down * across).reshape(down, across)
    around = np.pad(np.stack([bright > 0, bright < receivers]), ((0, 0), (1, 1), (1, 1)))
    around = around[:, :-2] | around[:, 1:-1] | around[:, 2:]
    near_bright, near_dark = around[:, :, :-2] | around[:, :, 1:-1] | around[:, :, 2:]
    mixed = (near_dark & near_bright) | ((receivers == 0) & (near_dark | near_bright))
    dark = near_dark & ~mixed
    colors = r.rgba.view(np.uint32).reshape(-1)
    ratios = np.concatenate([ratios, np.ones((len(ratios), 1), np.float32)], axis=1)
    split_inv = [(1.0 / far, (1.0 / near) if near > 0 else np.inf) for near, far, _ in maps]
    for pixels in _block_pixels(dark, r.height, r.width):
        inv_z = inverse_depth.take(pixels)
        keep = np.zeros(len(pixels), dtype=bool)
        for lo_inv, hi_inv in split_inv:
            keep |= (inv_z > lo_inv) & (inv_z <= hi_inv)
        if not keep.all():
            pixels = pixels.take(np.flatnonzero(keep))
            if not pixels.size:
                continue
        shade = ids.take(owner.take(pixels))
        if sunlight is not None:
            sunlight[pixels[shade != 0]] = 0
        _darken(colors, pixels, ratios.take(shade, axis=0))
    for pixels in _block_pixels(mixed, r.height, r.width):
        shade = ids.take(owner.take(pixels))
        facing = np.flatnonzero(shade)
        if not facing.size:
            continue
        if facing.size < len(pixels):
            pixels, shade = pixels.take(facing), shade.take(facing)
        z = 1.0 / inverse_depth.take(pixels)
        rows = pixels // r.width
        where = place(z, xs.take(pixels - rows * r.width), ys.take(rows))
        visible = np.ones(len(pixels), dtype=np.float32)
        for near, far, shadow_map in maps:
            chosen = np.flatnonzero((z >= near) & (z < far))
            if chosen.size == len(z):
                visible = shadow_map.soft(*where, shade, slope, balls, softness)
            elif chosen.size:
                visible[chosen] = shadow_map.soft(*(values.take(chosen) for values in where), shade.take(chosen),
                                                  slope, balls, softness)
        if sunlight is not None:
            sunlight[pixels] = visible
        hidden = np.flatnonzero(visible == 0)
        if hidden.size:
            _darken(colors, pixels.take(hidden), ratios.take(shade.take(hidden), axis=0))
        shown = np.flatnonzero((visible > 0) & (visible < 0.999))
        if shown.size:
            factor = ratios.take(shade.take(shown), axis=0)
            factor -= 1
            factor *= 1 - visible.take(shown)[:, None]
            factor += 1
            _darken(colors, pixels.take(shown), factor)


class ShadowMap:
    def __init__(self, prims, eye, u, v, h):
        u0, u1, v0, v1 = float(u.min()), float(u.max()), float(v.min()), float(v.max())
        texel = max(u1 - u0, v1 - v0, 1.0) / (SHADOW_MAP_SIZE - 8)
        self.texel = texel = 2.0 ** (math.ceil(math.log2(texel) * 2) / 2)
        self.first_u, self.first_v = math.floor((u0 + eye[0]) / texel) - 3, math.floor((v0 + eye[1]) / texel) - 3
        self.u0, self.v0 = self.first_u * texel - eye[0], self.first_v * texel - eye[1]
        self.columns, self.rows = int((u1 - self.u0) / texel) + 5, int((v1 - self.v0) / texel) + 5
        self.depth = self.tilt = None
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
        if self.tilt is None:
            self.tilt = (slope * self.texel).astype(np.float32).T.copy()
            self.bias = (0.03 + 0.25 * self.texel + np.where(balls > 0, 2 * self.texel + 0.1 * balls, 0)).astype(np.float32)
        scale = np.float32(1 / self.texel)
        fu, fv = (u - np.float32(self.u0)) * scale, (v - np.float32(self.v0)) * scale
        fu -= 0.5
        fv -= 0.5
        gu, gv = self.tilt[0].take(shade), self.tilt[1].take(shade)
        limit = self.bias.take(shade)
        limit += h
        limit -= gu * fu
        limit -= gv * fv
        return fu, fv, gu, gv, limit

    def _covered(self, tu, tv, limit):
        return self.depth.take((tv * np.float32(self.columns) + tu).astype(np.intp)) <= limit

    def nearest(self, *args):
        fu, fv, gu, gv, limit = self._prepare(*args)
        tu, tv = _snapped(fu, 0, self.columns), _snapped(fv, 0, self.rows)
        return self._covered(tu, tv, limit + gu * tu + gv * tv)

    def soft(self, u, v, h, shade, slope, balls, softness):
        fu, fv, gu, gv, limit = self._prepare(u, v, h, shade, slope, balls)
        spacing = np.float32(1 + 2 * softness)
        taps = []
        for at, tilt, first, count in ((fu, gu, self.first_u, self.columns), (fv, gv, self.first_v, self.rows)):
            at += np.float32(first)
            at /= spacing
            base = np.floor(at)
            at -= base
            pair = []
            for i in (0, 1):
                tap = _snapped((base + np.float32(i)) * spacing, first, count)
                pair.append((tap, tilt * tap, at if i else 1 - at))
            taps.append(pair)
        visible = np.zeros(len(u), dtype=np.float32)
        for tv, lift_v, weight_v in taps[1]:
            lifted = limit + lift_v
            row = np.zeros(len(u), dtype=np.float32)
            for tu, lift_u, weight_u in taps[0]:
                row += weight_u * self._covered(tu, tv, lifted + lift_u)
            row *= weight_v
            visible += row
        return visible


def _snapped(at, first, count):
    at = np.rint(at)
    if first:
        at -= np.float32(first)
    np.maximum(at, 0, out=at)
    return np.minimum(at, np.float32(count - 1), out=at)


def post_process(r):
    fx = r.lighting
    if r.highlight_geom or not (fx.bloom or fx.rays or fx.correction):
        return
    layers = [_bloom(r, fx.bloom) if fx.bloom else None, _sun_rays(r, fx.rays) if fx.rays else None]
    layers = [Stretched(layer, r.width, r.height) for layer in layers if layer is not None]
    if not layers and not fx.correction:
        return
    buffers = np.empty((5, STRIP, r.width), dtype=np.float32)
    for y0, y1 in _strips(r.height):
        lights = [layer for layer in layers if layer.filled[y0:y1].any()]
        if not lights and not fx.correction:
            continue
        *planes, glow, spare = buffers[:, :y1 - y0]
        for channel, plane in enumerate(planes):
            np.copyto(plane, r.rgba[y0:y1, :, channel])
            for layer in lights:
                plane += layer.rows(y0, y1, channel, glow, spare)
                np.minimum(plane, 255, out=plane)
        if fx.correction:
            _correct(planes, fx.correction, glow, spare)
        for channel, plane in enumerate(planes):
            np.copyto(r.rgba[y0:y1, :, channel], plane, casting="unsafe")


def _bloom(r, bloom):
    intensity = max(0.0, float(bloom.get("intensity", 0.4)))
    threshold = max(0.0, float(bloom.get("threshold", 0.95)))
    size = clamp(float(bloom.get("size", 24.0)), 0.0, 56.0)
    if intensity == 0:
        return None
    gains = np.floor(np.clip((np.arange(511) / 255.0 - threshold) / 0.05, 0, 1) * 255).astype(np.float32)
    if not gains.any():
        return None
    cut = int(np.flatnonzero(gains)[0])
    w, h = max(1, r.width // 4), max(1, r.height // 4)
    even = r.width % 4 == 0 and r.height % 4 == 0
    bright = np.zeros((h, w, 3) if even else (r.height, r.width, 3), dtype=np.uint8)
    found = False
    for y0, y1 in _strips(r.height):
        level = _brightest(r.rgba[y0:y1])
        if r.emissive is not None and r.emissive[y0:y1].any():
            level = level.astype(np.uint16) + _brightest(r.emissive[y0:y1])
        hot = np.flatnonzero(level.max(axis=0) >= cut)
        if not hot.size:
            continue
        found = True
        x0, x1 = int(hot[0]) & ~3, min(r.width, (int(hot[-1]) | 3) + 1)
        gain = gains.take(level[:, x0:x1])
        gain *= 1 / 255
        for channel in range(3):
            plane = r.rgba[y0:y1, x0:x1, channel] * gain
            plane += 0.5
            np.floor(plane, out=plane)
            if even:
                plane = np.floor((plane[:, ::4] + plane[:, 1::4] + plane[:, 2::4] + plane[:, 3::4]) * 0.25 + 0.5)
                plane = (plane[::4] + plane[1::4] + plane[2::4] + plane[3::4]) * 0.25 + 0.5
                bright[y0 // 4:y1 // 4, x0 // 4:x1 // 4, channel] = plane
            else:
                bright[y0:y1, x0:x1, channel] = plane
    if not found:
        return None
    small = Image.fromarray(bright, "RGB")
    if not even:
        small = small.resize((w, h), Image.Resampling.BOX)
    glow = small.filter(ImageFilter.GaussianBlur(max(0.5, size * r.height / 720 / 4)))
    return glow.point([min(255, round(i * intensity)) for i in range(256)] * 3)


def _brightest(pixels):
    channels = pixels.shape[2]
    flat = pixels.reshape(-1)
    level = np.maximum(flat[:-2], flat[1:-1])
    np.maximum(level, flat[2:], out=level)
    return level[::channels].reshape(pixels.shape[:2])


def _sun_rays(r, rays):
    intensity, spread = clamp(float(rays.get("intensity", 0.25))), clamp(float(rays.get("spread", 1.0)))
    fx = r.lighting
    at = _sun_screen(r, fx.sun)
    strength = intensity * clamp(fx.sun[1] / 0.05)
    if at is None or strength <= 0:
        return None
    margin = r.height * 0.5
    if not (-margin < at[0] < r.width + margin and -margin < at[1] < r.height + margin):
        return None
    open_sky = r.zbuf == 0
    open_sky[int(clamp(r.horizon_row(), 0, r.height)):] = False
    w, h = max(1, r.width // 4), max(1, r.height // 4)
    mask = Image.fromarray(open_sky.view(np.uint8) * np.uint8(255), "L").resize((w, h), Image.Resampling.BOX)
    sx, sy = at[0] * w / r.width, at[1] * h / r.height
    xs, ys = np.arange(w, dtype=np.float32) + 0.5, np.arange(h, dtype=np.float32) + 0.5
    reach = h * (0.12 + 0.55 * spread)

    def around(radius):
        return np.exp(-((ys - sy) / radius) ** 2)[:, None] * np.exp(-((xs - sx) / radius) ** 2)

    source = np.zeros((h + 1, w + 1), dtype=np.float32)
    np.multiply(around(0.2 * reach), np.asarray(mask, dtype=np.float32) / 255, out=source[:h, :w])
    light = np.zeros((h, w), dtype=np.float32)
    steps = 16
    for i in range(steps):
        t = i / steps
        px, py = np.floor(xs + (sx - xs) * t).astype(np.intp), np.floor(ys + (sy - ys) * t).astype(np.intp)
        px[(px < 0) | (px >= w)] = w
        py[(py < 0) | (py >= h)] = h
        light += source.take(py, axis=0).take(px, axis=1)
    light *= around(reach) * (1.6 * strength / steps)
    streaks = np.clip(light, 0, 1)[:, :, None] * np.asarray(r.sun_color, np.float32)
    return Image.fromarray((streaks * 255).astype(np.uint8), "RGB").filter(ImageFilter.GaussianBlur(1))


def _correct(planes, correction, luma, spare):
    brightness = clamp(float(correction.get("brightness", 0.0)), -1.0, 1.0)
    contrast = 1 + clamp(float(correction.get("contrast", 0.0)), -1.0, 1.0)
    saturation = 1 + clamp(float(correction.get("saturation", 0.0)), -1.0, 1.0)
    tint = color(correction.get("tintColor"), (1, 1, 1))
    offset = ((brightness - 0.5) * contrast + 0.5) * 255
    if saturation != 1:
        np.multiply(planes[0], LUMA[0] * (1 - saturation), out=luma)
        for plane, weight in zip(planes[1:], LUMA[1:]):
            np.multiply(plane, weight * (1 - saturation), out=spare)
            luma += spare
    for plane, strength in zip(planes, tint):
        plane *= saturation
        if saturation != 1:
            plane += luma
        plane *= contrast * strength
        plane += offset * strength + 0.5
        np.maximum(plane, 0, out=plane)
        np.minimum(plane, 255, out=plane)


def color_correct(image, correction):
    planes = np.ascontiguousarray(np.moveaxis(np.asarray(image.convert("RGB")), 2, 0), dtype=np.float32)
    _correct(planes, correction, *np.empty((2, *planes.shape[1:]), dtype=np.float32))
    return Image.fromarray(np.moveaxis(planes, 0, 2).astype(np.uint8), "RGB")
