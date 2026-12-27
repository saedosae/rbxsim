import argparse
import ctypes
import json
import os
import pstats
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RENDERER = ROOT / "renderer" / "render.py"
SCENARIO = ROOT / "scenarios" / "perf_bench.luau"
MANIFEST = '{"name":"PerfBench","tree":{"$className":"DataModel"}}'
PACKED_FRAME_ARGS = ["--cols", "3", "--max-frames", "5", "--width", "1280", "--height", "720"]


class FileTime(ctypes.Structure):
    _fields_ = [("low", ctypes.c_ulong), ("high", ctypes.c_ulong)]


class CpuSampler:
    def __init__(self, pid):
        self.pid = pid
        self.value = 0.0
        self.stopped = False
        self.thread = threading.Thread(target=self.loop, daemon=True)

    def start(self):
        if os.name != "nt":
            return
        first = self.read()
        if first is None:
            return
        self.value = first
        self.thread.start()

    def read(self):
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.OpenProcess.restype = ctypes.c_void_p
        kernel32.OpenProcess.argtypes = (ctypes.c_ulong, ctypes.c_int, ctypes.c_ulong)
        kernel32.GetProcessTimes.argtypes = (ctypes.c_void_p, ctypes.POINTER(FileTime), ctypes.POINTER(FileTime),
                                             ctypes.POINTER(FileTime), ctypes.POINTER(FileTime))
        kernel32.CloseHandle.argtypes = (ctypes.c_void_p,)
        handle = kernel32.OpenProcess(0x0400 | 0x1000, 0, self.pid)
        if not handle:
            return None
        created, exited, kernel, user = FileTime(), FileTime(), FileTime(), FileTime()
        ok = kernel32.GetProcessTimes(handle, ctypes.byref(created), ctypes.byref(exited),
                                      ctypes.byref(kernel), ctypes.byref(user))
        kernel32.CloseHandle(handle)
        if not ok:
            return None
        total = ((kernel.high << 32) | kernel.low) + ((user.high << 32) | user.low)
        return total / 1e7

    def loop(self):
        while not self.stopped:
            value = self.read()
            if value is not None:
                self.value = max(self.value, value)
            time.sleep(0.02)

    def stop(self):
        self.stopped = True
        if self.thread.is_alive():
            self.thread.join(timeout=1.0)
        return self.value


def find_pc_py():
    candidates = []
    configured = os.environ.get("SPEED_HUNT_PC")
    if configured:
        candidates.append(Path(configured))
    home = Path.home()
    candidates.extend([
        home / ".gemini" / "config" / "skills" / "speed-hunt" / "pc.py",
        home / ".claude" / "skills" / "speed-hunt" / "pc.py",
        home / ".agents" / "skills" / "speed-hunt" / "scripts" / "pc.py",
        home / ".agents" / "skills" / "speed-hunt" / "pc.py",
    ])
    for path in candidates:
        if path.is_file():
            return path
    return None


def fast_lane():
    pc = find_pc_py()
    if pc is None:
        return {"ok": None, "text": "pc.py not found, fast lane not verified"}
    try:
        finished = subprocess.run([sys.executable, str(pc), "cores"], capture_output=True, text=True,
                                  timeout=180, creationflags=0x08000000 if os.name == "nt" else 0)
    except Exception as error:
        return {"ok": None, "text": "pc.py cores failed: %s" % error}
    text = (finished.stdout + finished.stderr).strip()
    slow = re.search(r"(\d+)% of it on the (\d+) slow cores", text)
    if "SLOW LANE" in text:
        return {"ok": False, "text": text}
    if slow and int(slow.group(1)) > 20:
        return {"ok": False, "text": text}
    return {"ok": True, "text": text or "pc.py cores printed nothing"}


def find_lune():
    found = shutil.which("lune")
    if found:
        return found
    fallback = Path.home() / ".local" / "bin" / "lune.exe"
    if fallback.is_file():
        return str(fallback)
    return None


def perf_project():
    base = Path(os.environ.get("TEMP") or tempfile.gettempdir()) / "opencode" / "rbxsim-perf-project"
    base.mkdir(parents=True, exist_ok=True)
    manifest = base / "default.project.json"
    if not manifest.is_file() or manifest.read_text(encoding="utf-8") != MANIFEST:
        manifest.write_text(MANIFEST, encoding="utf-8")
    return base


def parse_result(stdout):
    for line in reversed(stdout.splitlines()):
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            return json.loads(line)
        except json.JSONDecodeError:
            continue
    return None


def spawn_measured(command):
    started = time.perf_counter()
    process = subprocess.Popen(command, cwd=str(ROOT), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               text=True, encoding="utf-8", errors="replace")
    sampler = CpuSampler(process.pid)
    sampler.start()
    stdout, stderr = process.communicate()
    wall = time.perf_counter() - started
    cpu = sampler.stop()
    return {
        "returncode": process.returncode,
        "stdout": stdout,
        "stderr": stderr,
        "wallMs": wall * 1000,
        "cpuMs": (cpu * 1000) if cpu else None,
        "cpuRatio": (cpu / wall) if (cpu and wall) else None,
    }


def run_scenario(lune, project, out, frames):
    command = [lune, "run", str(SCENARIO), "--", "--project", str(project), "--out", str(out),
               "--frames", str(frames)]
    measured = spawn_measured(command)
    if measured["returncode"] != 0:
        raise SystemExit("perf_bench failed (exit %s)\n%s\n%s" % (measured["returncode"], measured["stdout"], measured["stderr"]))
    result = parse_result(measured["stdout"])
    if result is None:
        raise SystemExit("perf_bench printed no JSON\n%s\n%s" % (measured["stdout"], measured["stderr"]))
    return {
        "wallMs": measured["wallMs"],
        "cpuMs": measured["cpuMs"],
        "cpuRatio": measured["cpuRatio"],
        "stdoutTail": [line for line in measured["stdout"].splitlines() if line.strip()][-5:],
        "stderr": measured["stderr"].strip(),
        "result": result,
    }


def render_args(frames_path, png, sheet):
    return ["--input", str(frames_path), "--png", str(png), "--sheet", str(sheet)] + PACKED_FRAME_ARGS


def single_frame_args(frames_path, png):
    return ["--input", str(frames_path), "--png", str(png), "--width", "1280", "--height", "720"]


def plain_render(frames_path, png, sheet):
    measured = spawn_measured([sys.executable, str(RENDERER)] + render_args(frames_path, png, sheet))
    if measured["returncode"] != 0:
        raise SystemExit("render.py failed (exit %s)\n%s\n%s" % (measured["returncode"], measured["stdout"], measured["stderr"]))
    return {"wallMs": measured["wallMs"], "cpuMs": measured["cpuMs"], "stdout": measured["stdout"].strip()}


def profiled_render(frames_path, png, profile_path):
    runner = (
        "import cProfile, runpy, sys\n"
        "render = sys.argv[1]\n"
        "prof_path = sys.argv[2]\n"
        "sys.argv = [render] + sys.argv[3:]\n"
        "profile = cProfile.Profile()\n"
        "profile.enable()\n"
        "try:\n"
        "    runpy.run_path(render, run_name='__main__')\n"
        "except SystemExit:\n"
        "    pass\n"
        "profile.disable()\n"
        "profile.dump_stats(prof_path)\n"
    )
    measured = spawn_measured([sys.executable, "-c", runner, str(RENDERER), str(profile_path)] +
                              single_frame_args(frames_path, png))
    if measured["returncode"] != 0 or not profile_path.is_file():
        raise SystemExit("profiled render.py failed (exit %s)\n%s\n%s" % (measured["returncode"], measured["stdout"], measured["stderr"]))
    return measured


def profile_rows(profile_path, only_render, limit):
    stats = pstats.Stats(str(profile_path))
    rows = []
    for (filename, line, function), (primary_calls, total_calls, self_time, cum_time, _) in stats.stats.items():
        is_render = Path(filename).name == "render.py"
        if only_render and not is_render:
            continue
        rows.append({
            "function": function,
            "file": filename,
            "line": line,
            "calls": total_calls,
            "cumMs": cum_time * 1000,
            "selfMs": self_time * 1000,
        })
    rows.sort(key=lambda row: row["cumMs"], reverse=True)
    cumulative = rows[:limit]
    by_self = sorted(rows, key=lambda row: row["selfMs"], reverse=True)[:limit]
    return cumulative, by_self


def markdown(summary):
    luau = summary["luau"]["result"]
    phases = luau["phasesMs"]
    phase_total = sum(phases.values()) or 1
    lines = []
    lines.append("# rbxsim perf bench")
    lines.append("")
    lines.append("Generated %s on `%s`." % (summary["generatedAt"], summary["head"]))
    lines.append("")
    lines.append("Fast lane: %s" % ("yes" if summary["fastLane"]["ok"] else ("NO" if summary["fastLane"]["ok"] is False else "unknown")))
    lines.append("")
    lines.append("## Process")
    lines.append("")
    lines.append("| Metric | Value |")
    lines.append("|---|---|")
    lines.append("| Scenario wall | %.0f ms |" % summary["luau"]["wallMs"])
    if summary["luau"]["cpuMs"] is not None:
        lines.append("| Scenario CPU | %.0f ms |" % summary["luau"]["cpuMs"])
        lines.append("| CPU / wall | %.2f |" % summary["luau"]["cpuRatio"])
    lines.append("| Boot wall | %.2f ms |" % luau["bootWallMs"])
    lines.append("| Scene build | %.2f ms |" % luau["sceneBuildMs"])
    lines.append("| Step avg | %.3f ms/frame |" % luau["step"]["sampleAvgMs"])
    lines.append("| Step p95 | %.3f ms/frame |" % luau["step"]["sampleP95Ms"])
    if summary["luau"].get("runs"):
        lines.append("")
        lines.append("Runs (chosen by median CPU time):")
        lines.append("")
        lines.append("| Run | Wall ms | CPU ms | Step avg ms |")
        lines.append("|---|---|---|---|")
        for index, run in enumerate(summary["luau"]["runs"], 1):
            lines.append("| %d | %.0f | %s | %.3f |" % (index, run["wallMs"],
                         ("%.0f" % run["cpuMs"]) if run["cpuMs"] is not None else "?", run["stepAvgMs"]))
    lines.append("")
    lines.append("## Scene")
    lines.append("")
    scene = luau["scene"]
    lines.append("| Item | Count |")
    lines.append("|---|---|")
    lines.append("| Static parts | %d |" % scene["staticParts"])
    lines.append("| Rigs (R6 / R15) | %d (%d / %d) |" % (scene["rigs"], scene["rigsR6"], scene["rigsR15"]))
    lines.append("| Lights | %d |" % scene["lights"])
    lines.append("| Particle emitters | %d |" % scene["particles"])
    lines.append("| HUD elements | %d |" % scene["hudElements"])
    lines.append("| Clients | %d |" % scene["clients"])
    lines.append("| Instances created | %d |" % scene["instances"])
    lines.append("")
    lines.append("## Simulation phases per frame")
    lines.append("")
    lines.append("| Phase | ms/frame | share |")
    lines.append("|---|---|---|")
    for key in ["clientMs", "schedulerMs", "physicsMs", "replicationMs"]:
        value = phases[key]
        lines.append("| %s | %.3f | %.1f%% |" % (key, value, value / phase_total * 100))
    lines.append("| total | %.3f | 100.0%% |" % phase_total)
    lines.append("")
    lines.append("## Luau costs")
    lines.append("")
    lines.append("| Item | ms/frame or ms |")
    lines.append("|---|---|")
    lines.append("| Joint Transform writes | %.3f ms/frame |" % luau["animation"]["jointWriteMsPerFrame"])
    lines.append("| Foot raycasts + Spherecast | %.3f ms/frame |" % luau["animation"]["raycastAndSpherecastMsPerFrame"])
    lines.append("| auditAnimation terrain | %.2f ms |" % luau["auditAnimation"]["ms"])
    lines.append("| Snapshot capturePacked | %.2f ms |" % luau["snapshot"]["packedAvgMs"])
    lines.append("| Snapshot captureJson | %.2f ms |" % luau["snapshot"]["jsonAvgMs"])
    micro = luau.get("micro") or {}
    if micro:
        lines.append("")
        lines.append("### Physics micro probes")
        lines.append("")
        lines.append("| Probe | ms |")
        lines.append("|---|---|")
        lines.append("| Moving parts walked per query | %d |" % micro["movingParts"])
        lines.append("| _index (cached) | %.4f |" % micro["indexMs"])
        lines.append("| _filterNear over moving parts | %.4f |" % micro["movingScanMs"])
        lines.append("| Raycast excluding one rig | %.4f |" % micro["raycastExcludeRigMs"])
        lines.append("| Raycast without filter | %.4f |" % micro["raycastNoFilterMs"])
        lines.append("| Spherecast excluding one rig | %.4f |" % micro["spherecastExcludeRigMs"])
        lines.append("| One joint Transform write plus solve | %.4f |" % micro["jointWriteSolveMs"])
        lines.append("| stepAnimations on server | %.4f |" % micro["stepAnimationsServerMs"])
        lines.append("| stepAnimations on one client | %.4f |" % micro["stepAnimationsClientMs"])
    lines.append("")
    lines.append("## Renderer")
    lines.append("")
    lines.append("| Metric | Value |")
    lines.append("|---|---|")
    if summary["renderer"].get("plainWallMs") is not None:
        lines.append("| Plain render (1 frame + 5 sheet tiles) | %.0f ms |" % summary["renderer"]["plainWallMs"])
    if summary["renderer"].get("plainCpuMs") is not None:
        lines.append("| Plain render CPU | %.0f ms |" % summary["renderer"]["plainCpuMs"])
    if summary["renderer"].get("profileWallMs") is not None:
        lines.append("| Profiled single frame | %.0f ms |" % summary["renderer"]["profileWallMs"])
    lines.append("")
    if summary["renderer"].get("topCumulative"):
        lines.append("### Top cumulative time inside renderer/render.py")
        lines.append("")
        lines.append("Recursive functions report call counts as `total/primitive`; their cumulative time can exceed the process total, so compare self time for those.")
        lines.append("")
        lines.append("| Function | Line | Cum ms | Self ms | Calls |")
        lines.append("|---|---|---|---|---|")
        for row in summary["renderer"]["topCumulative"]:
            lines.append("| %s | %d | %.1f | %.1f | %d |" % (row["function"], row["line"], row["cumMs"], row["selfMs"], row["calls"]))
        lines.append("")
        lines.append("### Top self time inside renderer/render.py")
        lines.append("")
        lines.append("| Function | Line | Self ms | Cum ms | Calls |")
        lines.append("|---|---|---|---|---|")
        for row in summary["renderer"]["topSelf"]:
            lines.append("| %s | %d | %.1f | %.1f | %d |" % (row["function"], row["line"], row["selfMs"], row["cumMs"], row["calls"]))
        lines.append("")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description="Deterministic rbxsim performance bench and profiler")
    parser.add_argument("--frames", type=int, default=120, help="measured simulation frames")
    parser.add_argument("--repeat", type=int, default=1, help="scenario runs, the median CPU run is reported")
    parser.add_argument("--out", help="output folder, default TEMP/opencode/rbxsim-perf-out")
    parser.add_argument("--profile", action="store_true", help="also profile renderer/render.py with cProfile")
    parser.add_argument("--skip-render", action="store_true", help="skip renderer timing and profiling")
    args = parser.parse_args()

    lune = find_lune()
    if not lune:
        raise SystemExit("lune not found on PATH or in ~/.local/bin")

    out = Path(args.out) if args.out else (Path(os.environ.get("TEMP") or tempfile.gettempdir()) / "opencode" / "rbxsim-perf-out")
    out.mkdir(parents=True, exist_ok=True)

    lane = fast_lane()
    if lane["ok"] is False:
        print("WARN fast lane: " + lane["text"])
    else:
        print("fast lane: " + lane["text"].splitlines()[0])

    project = perf_project()
    print("scenario: %d frames in %s" % (args.frames, project))
    runs = []
    for index in range(max(1, args.repeat)):
        print("run %d of %d" % (index + 1, max(1, args.repeat)))
        runs.append(run_scenario(lune, project, out, args.frames))
    def score(run):
        return run["cpuMs"] if run["cpuMs"] is not None else run["wallMs"]
    runs.sort(key=score)
    luau = runs[len(runs) // 2]
    luau["runs"] = [{"wallMs": run["wallMs"], "cpuMs": run["cpuMs"],
                     "stepAvgMs": run["result"]["step"]["sampleAvgMs"],
                     "phasesMs": run["result"]["phasesMs"]} for run in runs]
    frames_path = Path(luau["result"]["framesPath"])

    renderer = {"plainWallMs": None, "plainCpuMs": None, "profileWallMs": None,
                "topCumulative": [], "topSelf": [], "topOverallSelf": []}
    if not args.skip_render:
        png = out / "frame.png"
        sheet = out / "sheet.png"
        plain = plain_render(frames_path, png, sheet)
        renderer["plainWallMs"] = plain["wallMs"]
        renderer["plainCpuMs"] = plain["cpuMs"]
        renderer["png"] = str(png)
        renderer["sheet"] = str(sheet)
        if args.profile:
            profile_path = out / "render.prof"
            profiled = profiled_render(frames_path, png, profile_path)
            renderer["profileWallMs"] = profiled["wallMs"]
            renderer["profileCpuMs"] = profiled["cpuMs"]
            cumulative, by_self = profile_rows(profile_path, True, 20)
            renderer["topCumulative"] = cumulative
            renderer["topSelf"] = by_self
            _, overall = profile_rows(profile_path, False, 10)
            renderer["topOverallSelf"] = overall

    head = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"], capture_output=True, text=True)
    summary = {
        "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "head": head.stdout.strip() or "unknown",
        "fastLane": lane,
        "luau": luau,
        "renderer": renderer,
        "outputDir": str(out),
    }
    json_path = out / "bench.json"
    md_path = out / "bench.md"
    json_path.write_text(json.dumps(summary, indent=2), encoding="utf-8")
    md = markdown(summary)
    md_path.write_text(md, encoding="utf-8")
    print(md)
    print("json: " + str(json_path))
    print("markdown: " + str(md_path))


if __name__ == "__main__":
    main()
