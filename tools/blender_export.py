import os
import sys

import bpy


def export(output):
    meshes = [o for o in bpy.context.scene.objects if o.type == "MESH"]
    if not meshes:
        raise SystemExit("blender_export: the scene has no mesh objects")
    if bpy.context.object and bpy.context.object.mode != "OBJECT":
        bpy.ops.object.mode_set(mode="OBJECT")
    os.makedirs(os.path.dirname(os.path.abspath(output)), exist_ok=True)
    if output.lower().endswith(".glb"):
        bpy.ops.export_scene.gltf(filepath=output, export_format="GLB", export_yup=True, export_apply=True)
    elif output.lower().endswith(".obj"):
        bpy.ops.wm.obj_export(filepath=output, export_triangulated_mesh=True, forward_axis="NEGATIVE_Z",
                              up_axis="Y", apply_modifiers=True, export_materials=True, export_normals=True)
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
    if len(arguments) != 2:
        raise SystemExit("usage: blender --background --factory-startup --python blender_export.py -- IN OUT")
    source, output = (os.path.abspath(a) for a in arguments)
    load(source)
    apply_transforms()
    export(output)


if __name__ == "__main__":
    main()
