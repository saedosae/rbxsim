import argparse
import base64
import glob
import json
import os
import shutil
import struct
import subprocess
import sys
from xml.sax.saxutils import escape

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "renderer"))

import mesh_loader  # noqa: E402

FORMATS = ("model.json", "rbxmx")
DEFAULT_COLOR = (163 / 255, 162 / 255, 165 / 255)
MATERIALS = {
    "SmoothPlastic": 272, "Neon": 288, "Wood": 512, "Slate": 800, "Fabric": 1312, "Metal": 1088,
    "Glass": 1568, "Brick": 848, "Grass": 1280, "Ice": 1536,
}
KEYWORDS = (
    ("Neon", ("neon", "glow", "emissive")), ("Glass", ("glass", "crystal")),
    ("Metal", ("metal", "steel", "iron", "bronze", "gold", "silver", "brass")),
    ("Slate", ("stone", "slate", "rock")), ("Wood", ("wood",)), ("Fabric", ("leather", "cloth", "fabric")),
    ("Brick", ("brick",)), ("Grass", ("grass",)), ("Ice", ("ice_", "frost")),
)


def find_blender():
    named = os.environ.get("RBXSIM_BLENDER") or shutil.which("blender")
    if named:
        return named
    root = os.path.join(os.environ.get("ProgramFiles", r"C:\Program Files"), "Blender Foundation")
    installed = sorted(glob.glob(os.path.join(root, "Blender *", "blender.exe")))
    preferred = os.path.join(root, "Blender 5.2", "blender.exe")
    if preferred in installed:
        return preferred
    if installed:
        return installed[-1]
    raise RuntimeError("Blender not found: set RBXSIM_BLENDER to blender.exe")


def run_blender(script, arguments, timeout=600):
    command = [find_blender(), "--background", "--factory-startup", "--python-exit-code", "1",
               "--python", script, "--", *arguments]
    result = subprocess.run(command, capture_output=True, text=True, encoding="utf-8", errors="replace",
                            timeout=timeout)
    if result.returncode != 0:
        raise RuntimeError(f"Blender failed ({result.returncode}):\n{(result.stdout + result.stderr)[-4000:]}")


def _referenced_files(path):
    extension = os.path.splitext(path)[1].lower()
    if extension == ".obj":
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            return [line.split(None, 1)[1].strip() for line in handle if line.startswith("mtllib ")]
    if extension == ".gltf":
        with open(path, "r", encoding="utf-8-sig") as handle:
            buffers = json.load(handle).get("buffers", [])
        return [b["uri"].replace("%20", " ") for b in buffers if not b.get("uri", "data:").startswith("data:")]
    return []


def _place_beside(mesh, folder):
    try:
        relative = os.path.relpath(mesh, folder)
    except ValueError:
        relative = None
    if relative and not relative.startswith(".."):
        return relative.replace("\\", "/")
    source = os.path.dirname(mesh)
    for name in [os.path.basename(mesh), *_referenced_files(mesh)]:
        original = os.path.realpath(os.path.join(source, name))
        if os.path.commonpath([os.path.realpath(source), original]) != os.path.realpath(source):
            raise mesh_loader.MeshError(f"{name!r} lies outside the model's folder")
        if os.path.isfile(original):
            target = os.path.join(folder, name)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copyfile(original, target)
    return os.path.basename(mesh)


def material_for(name):
    lowered = name.lower()
    for material, words in KEYWORDS:
        if any(word in lowered for word in words):
            return material
    return "SmoothPlastic"


def describe_parts(mesh_path, scale):
    groups = mesh_loader.load_groups(mesh_path)
    uses = {}
    for group in groups:
        uses[group.object] = uses.get(group.object, 0) + 1
    parts = []
    for group in groups:
        mesh = mesh_loader.combine([group])
        parts.append({
            "name": f"{group.object}_{group.material}" if uses[group.object] > 1 else group.object,
            "submesh": group.key,
            "size": [max(float(v) * scale, 0.001) for v in mesh.size],
            "position": [float(v) * scale for v in mesh.center],
            "color": [float(v) for v in (group.color or DEFAULT_COLOR)],
            "material": material_for(group.material),
            "triangles": len(group.corners),
            "min": [float(v) * scale for v in mesh.min],
            "max": [float(v) * scale for v in mesh.max],
        })
    return parts


def _rounded(values):
    return [round(v, 6) for v in values]


def model_json(parts, mesh_id, anchored):
    children = [{
        "name": part["name"],
        "className": "MeshPart",
        "properties": {
            "Size": _rounded(part["size"]),
            "MeshSize": _rounded(part["size"]),
            "CFrame": _rounded(part["position"]) + [1, 0, 0, 0, 1, 0, 0, 0, 1],
            "Color": _rounded(part["color"]),
            "Material": part["material"],
            "Anchored": anchored,
            "MeshId": mesh_id,
        },
        "attributes": {"rbxsim_submesh": part["submesh"]},
    } for part in parts]
    return json.dumps({
        "className": "Model",
        "properties": {"WorldPivot": [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1]},
        "children": children,
    }, indent=2) + "\n"


def _attributes_blob(values):
    out = struct.pack("<I", len(values))
    for key, value in values.items():
        for text, tag in ((key, b""), (value, b"\x02")):
            data = text.encode("utf-8")
            out += tag + struct.pack("<I", len(data)) + data
    return base64.b64encode(out).decode("ascii")


def _vector(name, values):
    x, y, z = _rounded(values)
    return f'<Vector3 name="{name}"><X>{x}</X><Y>{y}</Y><Z>{z}</Z></Vector3>'


def rbxmx(parts, mesh_id, anchored, name):
    items = []
    for number, part in enumerate(parts, 1):
        red, green, blue = (min(255, max(0, round(c * 255))) for c in part["color"])
        x, y, z = _rounded(part["position"])
        rotation = "".join(f"<R{r}{c}>{int(r == c)}</R{r}{c}>" for r in range(3) for c in range(3))
        items.append("\n".join([
            f'<Item class="MeshPart" referent="RBX{number}"><Properties>',
            f'<string name="Name">{escape(part["name"])}</string>',
            f'<bool name="Anchored">{"true" if anchored else "false"}</bool>',
            f'<CoordinateFrame name="CFrame"><X>{x}</X><Y>{y}</Y><Z>{z}</Z>{rotation}</CoordinateFrame>',
            f'<Color3uint8 name="Color3uint8">{0xFF000000 | red << 16 | green << 8 | blue}</Color3uint8>',
            f'<token name="Material">{MATERIALS[part["material"]]}</token>',
            _vector("size", part["size"]),
            _vector("InitialSize", part["size"]),
            f'<Content name="MeshId"><url>{escape(mesh_id)}</url></Content>',
            f'<BinaryString name="AttributesSerialize">{_attributes_blob({"rbxsim_submesh": part["submesh"]})}</BinaryString>',
            "</Properties></Item>",
        ]))
    return "\n".join([
        '<roblox version="4">',
        '<Item class="Model" referent="RBX0"><Properties>',
        f'<string name="Name">{escape(name)}</string>',
        "</Properties>",
        *items,
        "</Item>",
        "</roblox>",
        "",
    ])


def import_mesh(source, out=None, fmt=None, scale=1.0, anchored=False):
    source = os.path.abspath(source)
    if not os.path.isfile(source):
        raise FileNotFoundError(f"no such file: {source}")
    stem, extension = os.path.splitext(os.path.basename(source))
    extension = extension.lower()
    if extension not in mesh_loader.EXTENSIONS + (".blend", ".fbx"):
        raise ValueError(f"cannot import {extension or source}: use .obj, .glb, .gltf, .blend or .fbx")
    if scale <= 0:
        raise ValueError("scale must be above 0")
    if fmt is None:
        fmt = "rbxmx" if out and out.lower().endswith(".rbxmx") else "model.json"
    if fmt not in FORMATS:
        raise ValueError(f"format must be one of {', '.join(FORMATS)}")
    out = os.path.abspath(out or os.path.join(os.path.dirname(source), f"{stem}.{fmt}"))
    if not out.lower().endswith("." + fmt):
        out += "." + fmt
    folder = os.path.dirname(out)
    name = os.path.basename(out)[:-len(fmt) - 1]
    os.makedirs(folder, exist_ok=True)
    mesh_path = source
    if extension in (".blend", ".fbx"):
        mesh_path = os.path.join(folder, stem + ".glb")
        run_blender(os.path.join(HERE, "blender_export.py"), [source, mesh_path])
    mesh_id = _place_beside(mesh_path, folder)
    parts = describe_parts(os.path.join(folder, mesh_id), scale)
    text = model_json(parts, mesh_id, anchored) if fmt == "model.json" else rbxmx(parts, mesh_id, anchored, name)
    with open(out, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)
    low = [min(p["min"][i] for p in parts) for i in range(3)]
    high = [max(p["max"][i] for p in parts) for i in range(3)]
    return {
        "ok": True,
        "out": out.replace("\\", "/"),
        "mesh": os.path.join(folder, mesh_id).replace("\\", "/"),
        "format": fmt,
        "parts": len(parts),
        "triangles": sum(p["triangles"] for p in parts),
        "bounds": {"min": _rounded(low), "max": _rounded(high), "size": _rounded(h - l for l, h in zip(low, high))},
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description="Turn a mesh or Blender file into a Rojo model of MeshParts")
    parser.add_argument("input", help=".obj, .glb, .gltf, .blend or .fbx")
    parser.add_argument("--out", help="output file (default: beside the input); replaces files of the same names")
    parser.add_argument("--format", choices=FORMATS)
    parser.add_argument("--scale", type=float, default=1.0, help="studs per mesh unit")
    parser.add_argument("--anchored", action="store_true")
    args = parser.parse_args(argv)
    try:
        result = import_mesh(args.input, args.out, args.format, args.scale, args.anchored)
    except (OSError, ValueError, RuntimeError, KeyError, IndexError, subprocess.TimeoutExpired) as error:
        print(json.dumps({"ok": False, "error": str(error)}))
        return 1
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
