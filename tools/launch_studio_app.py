import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from urllib.parse import urlsplit
import webbrowser


def app_browser():
    for vendor, product, exe in (
        ("Microsoft", "Edge", "msedge.exe"),
        ("Google", "Chrome", "chrome.exe"),
    ):
        for root in ("ProgramFiles(x86)", "ProgramFiles", "LOCALAPPDATA"):
            if os.environ.get(root):
                path = Path(os.environ[root], vendor, product, "Application", exe)
                if path.is_file():
                    return str(path)
        path = shutil.which(exe)
        if path:
            return path
    return None


def mesh_preview(path):
    import base64
    import numpy as np

    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "renderer"))
    import mesh_loader

    groups = []
    for group in mesh_loader.load_groups(path):
        mesh = mesh_loader.combine([group])
        entry = {
            "key": group.key,
            "object": group.object,
            "triangles": base64.b64encode(mesh.triangles.astype("<f4").tobytes()).decode("ascii"),
        }
        colors = mesh.colors if mesh.varied else None
        uv, texture = getattr(mesh, "face_uvs", None), getattr(mesh, "texture", None)
        if uv is not None and texture is not None:
            h, w = texture.shape[:2]
            x, y = ((uv.mean(axis=1) % 1) * (w, h)).astype(int).T
            colors = texture[y, x, :3] / 255
            entry["multiply"] = True
        if colors is not None:
            rgb = np.clip(colors * 255, 0, 255).astype("uint8")
            entry["colors"] = base64.b64encode(rgb.tobytes()).decode("ascii")
        groups.append(entry)
    return groups


def main():
    parser = argparse.ArgumentParser(description="Open a local rbxsim Studio window")
    parser.add_argument("url", nargs="?")
    parser.add_argument("--mesh-preview", metavar="PATH")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--no-app", action="store_true")
    args = parser.parse_args()
    if args.mesh_preview:
        print(json.dumps(mesh_preview(args.mesh_preview)))
        return
    if not args.url:
        parser.error("Expected a URL")
    try:
        url = urlsplit(args.url)
        valid = (url.scheme == "http" and url.hostname in ("127.0.0.1", "localhost", "::1")
                 and url.username is None and url.port and url.path in ("", "/")
                 and not url.query and not url.fragment)
    except ValueError:
        valid = False
    if not valid:
        parser.error("Expected an rbxsim loopback URL with a port")

    browser = None if args.no_app else app_browser()
    command = [browser, "--app=" + args.url, "--window-size=1440,900"] if browser else []
    if args.dry_run:
        print(json.dumps({"browser": browser or "default", "command": command, "url": args.url}))
        return
    if command:
        try:
            subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL)
            return
        except OSError:
            pass
    if not webbrowser.open(args.url):
        parser.error(f"Could not open a browser. Open {args.url} manually.")


if __name__ == "__main__":
    main()
