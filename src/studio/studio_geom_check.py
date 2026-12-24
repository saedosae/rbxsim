import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[2]
RENDER_PY = ROOT / "renderer" / "render.py"
GEOM_AUDIT_LUAU = ROOT / "src" / "engine" / "GeomAudit.luau"
GEOM_OVERLAY_LUAU = ROOT / "src" / "studio" / "GeomOverlay.luau"

sys.path.insert(0, str(ROOT / "renderer"))
from render import flicker_diff_images  # noqa: E402


def build_bundle_luau(action="run", opts_lua="{}"):
    if action == "clear":
        overlay_src = GEOM_OVERLAY_LUAU.read_text(encoding="utf-8")
        return "\n".join([
            "--!nonstrict",
            "local ov = _G.__GeomOverlayModule",
            "if not ov then",
            "ov = (function()",
            overlay_src,
            "end)()",
            "end",
            "local n = ov.clearMarkers()",
            "local msg = '__GEOM_STUDIO_CLEAR__' .. tostring(n)",
            "print(msg)",
            "return msg",
        ]) + "\n"
    audit_src = GEOM_AUDIT_LUAU.read_text(encoding="utf-8")
    overlay_src = GEOM_OVERLAY_LUAU.read_text(encoding="utf-8")
    parts = [
        "--!nonstrict",
        "local HttpService = game:GetService('HttpService')",
        "local GeomAudit = (function()",
        audit_src,
        "end)()",
        "_G.__GeomAuditModule = GeomAudit",
        "local GeomOverlay = (function()",
        overlay_src,
        "end)()",
        "_G.__GeomOverlayModule = GeomOverlay",
    ]
    if action == "run":
        parts.append(f"local res = GeomOverlay.runPlaySoloAudit({opts_lua})")
        parts.append("local encoded = '__GEOM_STUDIO_JSON__' .. HttpService:JSONEncode(res)")
        parts.append("print(encoded)")
        parts.append("return encoded")
    return "\n".join(parts) + "\n"


def build_camera_step_luau(pos, look_at, nudge=0.0, fov=50):
    return (
        "local ov = _G.__GeomOverlayModule\n"
        "assert(ov, 'GeomOverlay not loaded in client DM')\n"
        f"ov.cameraNudgeFrame({{{pos[0]}, {pos[1]}, {pos[2]}}}, {{{look_at[0]}, {look_at[1]}, {look_at[2]}}}, {nudge}, {fov})\n"
        "return true\n"
    )


def build_turntable_step_luau(stage_name, pivot, deg):
    safe_name = stage_name.replace("\\", "\\\\").replace('"', '\\"')
    return (
        "local ov = _G.__GeomOverlayModule\n"
        "assert(ov, 'GeomOverlay not loaded in client DM')\n"
        "local folder = workspace:FindFirstChild(ov.OVERLAY_NAME)\n"
        f'local stage = folder and folder:FindFirstChild("{safe_name}")\n'
        "assert(stage, 'Diagnostic stage not found')\n"
        f"ov.rotateStageDeg(stage, {{{pivot[0]}, {pivot[1]}, {pivot[2]}}}, {deg})\n"
        "return true\n"
    )


def run_cmd(args, check=True):
    proc = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if check and proc.returncode != 0:
        raise RuntimeError(f"Command failed ({proc.returncode}): {' '.join(args)}\n{proc.stderr or proc.stdout}")
    return proc


def studioctl_json(args):
    proc = run_cmd(["studioctl", "--json", *args])
    text = proc.stdout.strip()
    return json.loads(text) if text else {}


def parse_marker_json(text, marker="__GEOM_STUDIO_JSON__"):
    for line in reversed(text.splitlines()):
        idx = line.find(marker)
        if idx >= 0:
            return json.loads(line[idx + len(marker):].strip())
    return None


def stitch_strip(paths, labels, out_path):
    imgs = [Image.open(p).convert("RGB") for p in paths]
    if not imgs:
        return None
    w, h = imgs[0].size
    strip = Image.new("RGB", (w * len(imgs), h), (18, 20, 26))
    for i, img in enumerate(imgs):
        if img.size != (w, h):
            img = img.resize((w, h), Image.Resampling.BILINEAR)
        draw = ImageDraw.Draw(img)
        draw.rectangle([4, 4, min(w - 4, 160), 26], fill=(12, 14, 18))
        draw.text((8, 8), labels[i], fill=(255, 235, 110))
        strip.paste(img, (i * w, 0))
    strip.save(out_path)
    return str(out_path)


def execute_luau_file(hwnd, studio_id, dm, script_text, tmp_dir, name, wait_dm=30):
    luau_path = Path(tmp_dir) / name
    luau_path.write_text(script_text, encoding="utf-8")
    cmd = ["studioctl", "luau", "--studio", str(hwnd), "--studio-id", str(studio_id), "--dm", dm, "-f", str(luau_path)]
    if dm in ("client", "server"):
        cmd.extend(["--wait-dm", str(wait_dm)])
    proc = run_cmd(cmd)
    return proc.stdout + "\n" + proc.stderr


def extract_viewport_region(panels_data):
    panel_list = panels_data.get("panels") if isinstance(panels_data, dict) else None
    if isinstance(panel_list, list):
        for p in panel_list:
            if isinstance(p, dict) and str(p.get("name", "")).lower() == "viewport":
                rect = p.get("rect")
                if isinstance(rect, list) and len(rect) == 4 and rect[2] > 0 and rect[3] > 0:
                    return ["--region", f"{rect[0]},{rect[1]},{rect[2]},{rect[3]}"]
    vp_rect = panels_data.get("viewport") or panels_data.get("Viewport") if isinstance(panels_data, dict) else None
    if isinstance(vp_rect, dict) and all(k in vp_rect for k in ("x", "y", "w", "h")):
        return ["--region", f"{vp_rect['x']},{vp_rect['y']},{vp_rect['w']},{vp_rect['h']}"]
    return ["--panel", "viewport"]


def run_studio_check(args):
    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    if args.emit_bundle:
        bundle_path = Path(args.emit_bundle).resolve()
        bundle_path.parent.mkdir(parents=True, exist_ok=True)
        opts_lua = "{ allViewports = " + ("true" if args.all_viewports else "false") + ", stageAllViewports = " + ("true" if args.stage_all_viewports else "false") + " }"
        bundle_path.write_text(build_bundle_luau("run", opts_lua), encoding="utf-8")
        print(json.dumps({"ok": True, "bundle": str(bundle_path)}))
        return 0

    tmp_dir = tempfile.mkdtemp(prefix="rbxsim_studio_geom_")
    hwnd = None
    studio_id = None
    play_started = False
    scratch_stem = None
    try:
        place_path = args.place
        if args.project and not place_path:
            proj = Path(args.project).resolve()
            stamp = f"{os.getpid()}-{int(time.time())}"
            built = Path(tmp_dir) / f"studioctl-scratch-{proj.name}-{stamp}.rbxlx"
            manifest = proj if proj.is_file() else proj / "default.project.json"
            run_cmd(["rojo", "build", str(manifest), "-o", str(built)])
            place_path = str(built)

        launch_cmd = ["app", "launch", "--wait-connector", "--wait-lease", str(args.wait_lease)]
        if place_path:
            if "studioctl-scratch-" not in Path(place_path).name:
                raise RuntimeError("Safety refusal: studio_geom_check only launches studioctl-scratch-* places")
            scratch_stem = Path(place_path).stem.lower()
            launch_cmd.extend(["--place", place_path])
        else:
            launch_cmd.append("--scratch")

        launched = studioctl_json(launch_cmd)
        hwnd = launched.get("hwnd") or launched.get("studio")
        studio_id = launched.get("studio_id")
        if not hwnd or not studio_id:
            raise RuntimeError(f"Failed to acquire scratch Studio HWND and studio_id: {launched}")

        run_cmd(["studioctl", "mcp", "call", "--studio", str(hwnd), "--studio-id", str(studio_id),
                 "start_stop_play", "is_start=true"])
        play_started = True
        time.sleep(args.boot_wait)

        panels = studioctl_json(["panels", "--studio", str(hwnd)])
        region_args = extract_viewport_region(panels)

        opts_lua = "{ allViewports = " + ("true" if args.all_viewports else "false") + ", stageAllViewports = " + ("true" if args.stage_all_viewports else "false") + " }"
        out_text = execute_luau_file(hwnd, studio_id, "client", build_bundle_luau("run", opts_lua), tmp_dir, "run_audit.luau")
        audit_data = parse_marker_json(out_text)
        if audit_data is None:
            console = run_cmd(["studioctl", "mcp", "call", "--studio", str(hwnd), "--studio-id", str(studio_id),
                               "get_console_output"], check=False)
            audit_data = parse_marker_json(console.stdout)
        if audit_data is None:
            raise RuntimeError(f"No __GEOM_STUDIO_JSON__ output returned from Play Solo client DM:\n{out_text[:800]}")

        world_shots = []
        world_findings = (audit_data.get("world") or {}).get("findings") or []
        if world_findings:
            first_at = next((f.get("at") for f in world_findings if f.get("at")), None)
            if first_at:
                cam_pos = [first_at[0] + 8.0, first_at[1] + 3.5, first_at[2] + 10.0]
                execute_luau_file(
                    hwnd, studio_id, "client",
                    build_camera_step_luau(cam_pos, first_at, 0.0, 50),
                    tmp_dir, "world_focus.luau",
                )
                time.sleep(0.3)
                world_png = out_dir / "world_markers.png"
                run_cmd(["studioctl", "shot", "--studio", str(hwnd), *region_args, "-o", str(world_png)])
                world_shots.append(str(world_png))

        stage_strips = []
        for idx, stage in enumerate(audit_data.get("stages") or []):
            shot_paths = []
            shot_labels = []
            for cam in stage.get("cameras") or []:
                deg = cam["angle"]
                execute_luau_file(
                    hwnd, studio_id, "client",
                    build_camera_step_luau(cam["pos"], cam["lookAt"], 0.0, cam.get("fov", 50)),
                    tmp_dir, f"stage_{idx}_{deg}.luau",
                )
                time.sleep(0.25)
                shot_file = out_dir / f"stage_{idx}_{deg}deg.png"
                run_cmd(["studioctl", "shot", "--studio", str(hwnd), *region_args, "-o", str(shot_file)])
                shot_paths.append(shot_file)
                shot_labels.append(f"{stage['name']} {deg}deg")
            if shot_paths:
                strip_file = out_dir / f"stage_{idx}_4angle.png"
                stitch_strip(shot_paths, shot_labels, strip_file)
                stage_strips.append({"stage": stage["name"], "viewport": stage.get("viewport"), "strip": str(strip_file)})

        flicker_results = []
        if args.flicker_check:
            execute_luau_file(
                hwnd, studio_id, "client",
                "local ov = _G.__GeomOverlayModule\nif ov and ov.setWorldMarkersVisible then ov.setWorldMarkersVisible(false) end\nreturn true\n",
                tmp_dir, "hide_world_markers.luau",
            )
            targets = []
            for target in (audit_data.get("unsupportedTargets") or [])[:args.max_flicker_targets]:
                targets.append({
                    "kind": "camera",
                    "name": target["name"],
                    "pos": target["cameraPos"],
                    "lookAt": target["center"],
                    "fov": 50,
                })
            for stage in (audit_data.get("stages") or [])[:args.max_flicker_targets]:
                cams = stage.get("cameras") or []
                if cams:
                    targets.append({
                        "kind": args.flicker_mode,
                        "name": stage["name"],
                        "stage": stage["name"],
                        "pivot": stage.get("pivot") or stage["center"],
                        "pos": cams[0]["pos"],
                        "lookAt": cams[0]["lookAt"],
                        "fov": cams[0].get("fov", 50),
                    })
            for f_idx, t in enumerate(targets):
                execute_luau_file(
                    hwnd, studio_id, "client",
                    build_camera_step_luau(t["pos"], t["lookAt"], 0.0, t["fov"]),
                    tmp_dir, f"flicker_{f_idx}_a.luau",
                )
                time.sleep(0.25)
                png_a = out_dir / f"flicker_{f_idx}_a.png"
                run_cmd(["studioctl", "shot", "--studio", str(hwnd), *region_args, "-o", str(png_a)])
                if t["kind"] == "turntable" and t.get("stage"):
                    execute_luau_file(
                        hwnd, studio_id, "client",
                        build_turntable_step_luau(t["stage"], t["pivot"], args.turntable_step_deg),
                        tmp_dir, f"flicker_{f_idx}_b.luau",
                    )
                else:
                    execute_luau_file(
                        hwnd, studio_id, "client",
                        build_camera_step_luau(t["pos"], t["lookAt"], args.nudge_studs, t["fov"]),
                        tmp_dir, f"flicker_{f_idx}_b.luau",
                    )
                time.sleep(0.25)
                png_b = out_dir / f"flicker_{f_idx}_b.png"
                run_cmd(["studioctl", "shot", "--studio", str(hwnd), *region_args, "-o", str(png_b)])
                if t["kind"] == "turntable" and t.get("stage"):
                    execute_luau_file(
                        hwnd, studio_id, "client",
                        build_turntable_step_luau(t["stage"], t["pivot"], -args.turntable_step_deg),
                        tmp_dir, f"flicker_{f_idx}_restore.luau",
                    )
                diff_png = out_dir / f"flicker_{f_idx}_diff.png"
                diff = flicker_diff_images(str(png_a), str(png_b), out_path=str(diff_png),
                                           threshold=args.flicker_threshold, min_pixels=args.flicker_min_pixels)
                diff["target"] = t["name"]
                diff["mode"] = t["kind"]
                flicker_results.append(diff)

        clear_out = execute_luau_file(hwnd, studio_id, "client", build_bundle_luau("clear"), tmp_dir, "clear_markers.luau")

        report = {
            "ok": bool(audit_data.get("ok")) and not any(r.get("flickerDetected") for r in flicker_results),
            "audit": audit_data,
            "worldShots": world_shots,
            "stageStrips": stage_strips,
            "flickerChecks": flicker_results,
            "clearedOutput": clear_out.strip(),
        }
        report_path = out_dir / "studio_geom_report.json"
        report_path.write_text(json.dumps(report, indent=2), encoding="utf-8")
        print(json.dumps({"ok": report["ok"], "report": str(report_path),
                          "worldShots": len(world_shots),
                          "stageStrips": len(stage_strips), "flickerChecks": len(flicker_results)}))
        return 0 if report["ok"] else 1
    finally:
        if play_started and hwnd and studio_id:
            try:
                run_cmd(["studioctl", "mcp", "call", "--studio", str(hwnd), "--studio-id", str(studio_id),
                         "start_stop_play", "is_start=false"], check=False)
            except Exception:
                pass
        if not hwnd and scratch_stem:
            try:
                listed = studioctl_json(["app", "list"])
                for w in listed.get("windows") or []:
                    title = str(w.get("title") or "").lower()
                    if scratch_stem in title and w.get("hwnd"):
                        hwnd = w["hwnd"]
                        break
            except Exception:
                pass
        if hwnd:
            try:
                run_cmd(["studioctl", "app", "close", "--studio", str(hwnd), "--kill"], check=False)
            except Exception:
                pass
        shutil.rmtree(tmp_dir, ignore_errors=True)


def main(argv=None):
    p = argparse.ArgumentParser(description="Read-only Roblox Studio Play Solo geometry visual-check fallback")
    p.add_argument("--project", help="Rojo project directory or project.json (built into scratch place)")
    p.add_argument("--place", help="Existing studioctl-scratch-*.rbxlx place path")
    p.add_argument("--out-dir", default="_preview/studio_geom", help="Output directory for strips, diffs and JSON report")
    p.add_argument("--emit-bundle", help="Write standalone read-only Play Solo Luau bundle without launching Studio")
    p.add_argument("--all-viewports", action="store_true", help="Include hidden ViewportFrames")
    p.add_argument("--stage-all-viewports", action="store_true", help="Clone all populated ViewportFrames to Workspace stage")
    p.add_argument("--boot-wait", type=float, default=6.0, help="Seconds to wait after Play Solo start")
    p.add_argument("--wait-lease", type=int, default=600, help="studioctl lease wait seconds")
    p.add_argument("--flicker-check", action="store_true", help="Run last-mile GPU flicker micro-nudge diff")
    p.add_argument("--flicker-mode", choices=("camera", "turntable"), default="camera")
    p.add_argument("--nudge-studs", type=float, default=0.005, help="Camera micro-nudge in studs")
    p.add_argument("--turntable-step-deg", type=float, default=0.5, help="Turntable step in degrees")
    p.add_argument("--flicker-threshold", type=int, default=16, help="RGB threshold for GPU flicker")
    p.add_argument("--flicker-min-pixels", type=int, default=24, help="Minimum flicker pixels to flag")
    p.add_argument("--max-flicker-targets", type=int, default=4, help="Max targets to micro-nudge per run")
    args = p.parse_args(argv)
    return run_studio_check(args)


if __name__ == "__main__":
    sys.exit(main())
