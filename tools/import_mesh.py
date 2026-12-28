import argparse
import base64
import glob
import json
import os
import shutil
import struct
import subprocess
import sys
from urllib.parse import unquote
from xml.sax.saxutils import escape

import numpy as np
from PIL import Image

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
    return result.stdout


def _referenced_files(path):
    extension = os.path.splitext(path)[1].lower()
    if extension == ".obj":
        root = os.path.dirname(path)
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            lines = (line.partition("#")[0].split(None, 1) for line in handle)
            files = [line[1].strip() for line in lines if len(line) == 2 and line[0] == "mtllib"]
        for name in list(files):
            library = mesh_loader.beside(root, name)
            if os.path.isfile(library):
                files.extend(os.path.relpath(m.texture_path, root)
                             for m in mesh_loader.mtl_materials(library, root).values() if m.texture_path)
        return files
    if extension in (".gltf", ".glb"):
        document, _ = mesh_loader.gltf_container(path)
        return [unquote(b["uri"]) for key in ("buffers", "images") for b in document.get(key, [])
                if not b.get("uri", "data:").startswith("data:")]
    return []


def _place_beside(mesh, folder):
    try:
        relative = os.path.relpath(mesh, folder)
    except ValueError:
        relative = None
    if relative and not relative.startswith(".."):
        return relative.replace("\\", "/")
    source = os.path.dirname(mesh)
    for name in dict.fromkeys([os.path.basename(mesh), *_referenced_files(mesh)]):
        original = mesh_loader.beside(source, name)
        if os.path.isfile(original):
            target = mesh_loader.beside(folder, os.path.relpath(original, source))
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copyfile(original, target)
    return os.path.basename(mesh)


def material_for(name):
    lowered = name.lower()
    for material, words in KEYWORDS:
        if any(word in lowered for word in words):
            return material
    return "SmoothPlastic"


def _bone_nodes(bones, scale, parent):
    nodes = []
    for bone in bones:
        world = np.array(bone["world"], dtype=np.float64)
        u, _, vt = np.linalg.svd(world[:3, :3])
        if np.linalg.det(u @ vt) < 0:
            u[:, -1] *= -1
        world[:3, :3] = u @ vt
        world[:3, 3] *= scale
        local = np.linalg.solve(parent, world)
        frame = _rounded([*local[:3, 3], *local[:3, :3].flat])
        node = {"name": bone["name"], "className": "Bone", "properties": {"CFrame": frame}}
        if bone["children"]:
            node["children"] = _bone_nodes(bone["children"], scale, world)
        nodes.append(node)
    return nodes


def describe_parts(mesh_path, scale, folder=None, rig=None):
    groups = mesh_loader.load_groups(mesh_path)
    folder = folder or os.path.dirname(os.path.abspath(mesh_path))
    rig_owner = next((g for g in groups if g.bones), groups[0])
    textures = {}
    uses = {}
    for group in groups:
        uses[group.object] = uses.get(group.object, 0) + 1
    parts = []
    for group in groups:
        mesh = mesh_loader.combine([group])
        part = {
            "name": f"{group.object}_{group.material}" if uses[group.object] > 1 else group.object,
            "submesh": group.key,
            "size": [max(float(v) * scale, 0.001) for v in mesh.size],
            "position": [float(v) * scale for v in mesh.center],
            "color": [float(v) for v in (group.color or DEFAULT_COLOR)],
            "material": material_for(group.material),
            "triangles": len(group.corners),
            "min": [float(v) * scale for v in mesh.min],
            "max": [float(v) * scale for v in mesh.max],
            "attributes": {"rbxsim_submesh": group.key},
        }
        surface = group.surface
        if surface.metallic is not None or surface.roughness is not None or surface.texture is not None:
            part["attributes"].update(rbxsim_metallic=mesh.metallic, rbxsim_roughness=mesh.roughness)
        if surface.texture is not None:
            texture = surface.texture_path
            if not texture:
                key = id(surface.texture)
                if key not in textures:
                    stem = os.path.splitext(mesh_path)[0]
                    textures[key] = f"{stem}.baseColor.{len(textures)}.png"
                    Image.fromarray(surface.texture).save(textures[key])
                texture = textures[key]
            part["texture"] = os.path.relpath(texture, folder).replace("\\", "/")
        if group is rig_owner:
            parent = np.eye(4)
            parent[:3, 3] = part["position"]
            part["bones"] = _bone_nodes(group.bones if rig is None else rig, scale, parent)
        parts.append(part)
    return parts


def _rounded(values):
    return [round(v, 6) for v in values]


def _part_node(part, mesh_id, anchored):
    node = {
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
        "attributes": part["attributes"],
    }
    if "texture" in part:
        node["properties"]["TextureID"] = part["texture"]
    if part.get("bones"):
        node["children"] = part["bones"]
    return node


def model_json(parts, mesh_id, anchored):
    return json.dumps({
        "className": "Model",
        "properties": {"WorldPivot": [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1]},
        "children": [_part_node(part, mesh_id, anchored) for part in parts],
    }, indent=2) + "\n"


def _attributes_blob(values):
    out = struct.pack("<I", len(values))
    for key, value in values.items():
        data = key.encode("utf-8")
        out += struct.pack("<I", len(data)) + data
        if isinstance(value, str):
            data = value.encode("utf-8")
            out += b"\x02" + struct.pack("<I", len(data)) + data
        else:
            out += b"\x06" + struct.pack("<d", value)
    return base64.b64encode(out).decode("ascii")


def _vector(name, values):
    x, y, z = _rounded(values)
    return f'<Vector3 name="{name}"><X>{x}</X><Y>{y}</Y><Z>{z}</Z></Vector3>'


def _frame_xml(values):
    x, y, z, *matrix = values
    rotation = "".join(f"<R{r}{c}>{matrix[3*r+c]}</R{r}{c}>" for r in range(3) for c in range(3))
    return f'<CoordinateFrame name="CFrame"><X>{x}</X><Y>{y}</Y><Z>{z}</Z>{rotation}</CoordinateFrame>'


def _bones_xml(nodes, prefix):
    items = []
    for i, node in enumerate(nodes):
        ref = f"{prefix}_{i}"
        items.extend([f'<Item class="Bone" referent="{ref}"><Properties>',
                      f'<string name="Name">{escape(node["name"])}</string>',
                      _frame_xml(node["properties"]["CFrame"]), "</Properties>",
                      _bones_xml(node.get("children", []), ref), "</Item>"])
    return "\n".join(items)


def rbxmx(parts, mesh_id, anchored, name):
    items = []
    for number, part in enumerate(parts, 1):
        red, green, blue = (min(255, max(0, round(c * 255))) for c in part["color"])
        node = _part_node(part, mesh_id, anchored)
        texture = part.get("texture")
        items.append("\n".join([
            f'<Item class="MeshPart" referent="RBX{number}"><Properties>',
            f'<string name="Name">{escape(part["name"])}</string>',
            f'<bool name="Anchored">{"true" if anchored else "false"}</bool>',
            _frame_xml(node["properties"]["CFrame"]),
            f'<Color3uint8 name="Color3uint8">{0xFF000000 | red << 16 | green << 8 | blue}</Color3uint8>',
            f'<token name="Material">{MATERIALS[part["material"]]}</token>',
            _vector("size", part["size"]),
            _vector("InitialSize", part["size"]),
            f'<Content name="MeshId"><url>{escape(mesh_id)}</url></Content>',
            f'<Content name="TextureID"><url>{escape(texture)}</url></Content>' if texture else "",
            f'<BinaryString name="AttributesSerialize">{_attributes_blob(node["attributes"])}</BinaryString>',
            "</Properties>", _bones_xml(node.get("children", []), f"RBX{number}"), "</Item>",
        ]))
    return "\n".join([
        '<roblox version="4">',
        '<Item class="Model" referent="RBX0"><Properties>',
        f'<string name="Name">{escape(name)}</string>',
        '<OptionalCoordinateFrame name="WorldPivotData"><CFrame><X>0</X><Y>0</Y><Z>0</Z>'
        '<R00>1</R00><R01>0</R01><R02>0</R02><R10>0</R10><R11>1</R11><R12>0</R12>'
        '<R20>0</R20><R21>0</R21><R22>1</R22></CFrame></OptionalCoordinateFrame>',
        "</Properties>",
        *items,
        "</Item>",
        "</roblox>",
        "",
    ])


def import_mesh(source, out=None, fmt=None, scale=1.0, anchored=False, rig=True):
    source = os.path.abspath(source)
    if out is not None:
        out = os.fspath(out)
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
    bones = None if rig else []
    if extension in (".blend", ".fbx"):
        mesh_path = os.path.join(folder, stem + ".glb")
        args = [source, mesh_path] + (["--rig"] if rig else [])
        output = run_blender(os.path.join(HERE, "blender_export.py"), args)
        for line in output.splitlines():
            if line.startswith("RBXSIM_RIG "):
                bones = json.loads(line.split(" ", 1)[1])
    mesh_id = _place_beside(mesh_path, folder)
    parts = describe_parts(os.path.join(folder, mesh_id), scale, folder, bones)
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
    parser.add_argument("--rig", action=argparse.BooleanOptionalAction, default=True,
                        help="include the bone hierarchy in rest pose (default: enabled)")
    args = parser.parse_args(argv)
    try:
        result = import_mesh(args.input, args.out, args.format, args.scale, args.anchored, args.rig)
    except (OSError, ValueError, RuntimeError, KeyError, IndexError, subprocess.TimeoutExpired) as error:
        print(json.dumps({"ok": False, "error": str(error)}))
        return 1
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
