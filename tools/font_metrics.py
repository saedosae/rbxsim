"""Writes src/engine/FontWidths.luau from the font files of an installed Roblox.

pip install uharfbuzz, then: python tools/font_metrics.py [FONTS_DIR]
"""
import glob
import json
import os
import sys

import uharfbuzz as hb

fonts = sys.argv[1] if len(sys.argv) > 1 else max(
    glob.glob(os.environ["LOCALAPPDATA"] + "/Roblox/Versions/*/content/fonts"), key=os.path.getmtime)
OLD_NAMES = {"Montserrat": ["Montserrat", "GothamSSm"], "Arimo": ["Arimo", "Arial"], "LegacyArimo": ["LegacyArimo", "LegacyArial"]}
LETTERS = [chr(c) for c in range(32, 127)]


def measure(path):
    face = hb.Face(hb.Blob.from_file_path(path))
    font = hb.Font(face)

    def width(text, kern):
        buffer = hb.Buffer()
        buffer.add_str(text)
        buffer.guess_segment_properties()
        hb.shape(font, buffer, {"kern": kern, "liga": False})
        return sum(p.x_advance for p in buffer.glyph_positions) * 1000 / face.upem

    extents = font.get_font_extents("ltr")
    height = (extents.ascender - extents.descender + extents.line_gap) * 1000 / face.upem
    pairs = {}
    if "GPOS" in face.table_tags:  # Studio ignores the older kern table
        for a in LETTERS:
            for b in LETTERS:
                step = round((width(a + b, True) - width(a + b, False)) / 10) * 10
                if abs(step) >= 20:
                    pairs.setdefault(step, []).append(a + b)
    return " ".join(str(round(v)) for v in [height] + [width(c, False) for c in LETTERS]), pairs


def quote(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


files, families = {}, {}
for path in sorted(glob.glob(fonts + "/families/*.json")):
    family = os.path.basename(path)[:-5]
    if family.startswith("Noto"):
        continue
    faces = []
    for face in json.load(open(path, encoding="utf-8"))["faces"]:
        name = face["assetId"].split("/")[-1]
        if not os.path.exists(f"{fonts}/{name}"):
            continue
        if name not in files:
            files[name] = measure(f"{fonts}/{name}")
        faces.append((face["weight"], face["style"].lower() == "italic", name))
    for name in OLD_NAMES.get(family, [family]):
        families[name] = sorted(faces)

out = ["--!strict", "-- Written by tools/font_metrics.py, in 1/1000 em. files: line height, then the widths of the characters 32 to 126.",
       "-- kerning: what a pair of characters adds, then all pairs that add it.", "return {", "\tfiles = {"]
out += [f"\t\t[{quote(name)}] = {quote(widths)}," for name, (widths, _) in sorted(files.items())]
out += ["\t} :: { [string]: string },", "\tkerning = {"]
for name, (_, pairs) in sorted(files.items()):
    if pairs:
        rows = ", ".join(f"[{step}] = {quote(''.join(p))}" for step, p in sorted(pairs.items()))
        out.append(f"\t\t[{quote(name)}] = {{ {rows} }},")
out += ["\t} :: { [string]: { [number]: string } },", "\tfamilies = {"]
for name, faces in sorted(families.items()):
    rows = ", ".join(f"{{ weight = {w}, italic = {str(i).lower()}, file = {quote(f)} }}" for w, i, f in faces)
    out.append(f"\t\t{name} = {{ {rows} }},")
out += ["\t} :: { [string]: { { weight: number, italic: boolean, file: string } } },", "}", ""]
target = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src", "engine", "FontWidths.luau")
open(target, "w", encoding="utf-8", newline="\n").write("\n".join(out))
print(len(files), "files,", len(families), "families from", fonts)
