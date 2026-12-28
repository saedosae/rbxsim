import argparse
import json
import os
import sys

import bpy
from mathutils import Matrix


def rest_bones():
    to_y_up = Matrix(((1, 0, 0, 0), (0, 0, 1, 0), (0, -1, 0, 0), (0, 0, 0, 1)))

    def bone_tree(bone, transform):
        world = transform @ bone.matrix_local
        return {"name": bone.name, "world": [list(row) for row in world],
                "children": [bone_tree(child, transform) for child in bone.children]}

    return [bone_tree(bone, to_y_up @ obj.matrix_world)
            for obj in bpy.context.scene.objects if obj.type == "ARMATURE"
            for bone in obj.data.bones if not bone.parent]


def export(output, rig=True, obj_paths="COPY"):
    meshes = [o for o in bpy.context.scene.objects if o.type == "MESH"]
    if not meshes:
        raise SystemExit("blender_export: the scene has no mesh objects")
    if bpy.context.object and bpy.context.object.mode != "OBJECT":
        bpy.ops.object.mode_set(mode="OBJECT")
    os.makedirs(os.path.dirname(os.path.abspath(output)), exist_ok=True)
    if output.lower().endswith(".glb"):
        bpy.ops.export_scene.gltf(filepath=output, export_format="GLB", export_yup=True, export_apply=True,
                                  export_texcoords=True, export_normals=True, export_materials="EXPORT",
                                  export_image_format="AUTO", export_skins=rig, export_rest_position_armature=True,
                                  export_def_bones=False, export_leaf_bone=False)
    elif output.lower().endswith(".obj"):
        bpy.ops.wm.obj_export(filepath=output, export_triangulated_mesh=True, forward_axis="NEGATIVE_Z",
                              up_axis="Y", apply_modifiers=True, export_materials=True, export_normals=True,
                              export_uv=True, export_pbr_extensions=True, path_mode=obj_paths)
    else:
        raise SystemExit("blender_export: the output must be .glb or .obj")


def apply_transforms():
    bpy.ops.object.select_all(action="DESELECT")
    meshes = [o for o in bpy.context.view_layer.objects if o.type == "MESH" and o.visible_get()]
    if not meshes:
        return
    for obj in meshes:
        obj.select_set(True)
    bpy.context.view_layer.objects.active = meshes[0]
    bpy.ops.object.make_single_user(object=True, obdata=True)
    try:
        bpy.ops.object.transform_apply(location=True, rotation=True, scale=True)
    except RuntimeError as error:
        print(f"blender_export: transforms kept on the objects: {error}")


def load(source):
    extension = os.path.splitext(source)[1].lower()
    if extension == ".blend":
        bpy.ops.wm.open_mainfile(filepath=source, load_ui=False)
    elif extension == ".fbx":
        bpy.ops.wm.read_factory_settings(use_empty=True)
        if hasattr(bpy.types, "WM_OT_fbx_import"):
            bpy.ops.wm.fbx_import(filepath=source)
        else:
            bpy.ops.import_scene.fbx(filepath=source)
    else:
        raise SystemExit("blender_export: the input must be .blend or .fbx")


def main():
    arguments = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    parser = argparse.ArgumentParser()
    parser.add_argument("source")
    parser.add_argument("output")
    parser.add_argument("--rig", action="store_true")
    args = parser.parse_args(arguments)
    load(os.path.abspath(args.source))
    if not any(o.type == "ARMATURE" for o in bpy.context.scene.objects):
        apply_transforms()
    export(os.path.abspath(args.output), rig=args.rig)
    if args.rig:
        print("RBXSIM_RIG " + json.dumps(rest_bones()))


if __name__ == "__main__":
    main()
