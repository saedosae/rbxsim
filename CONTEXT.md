# Context

rbxsim: Studio-free headless Roblox/Luau simulator on Lune 0.10.4, so many agents can test the same game in parallel without taking a Studio slot. It loads real Rojo projects (`default.project.json`, `.rbxm(x)`, `.rbxl(x)`) with one Server VM and N Client VMs, deterministic virtual time, 3D physics/raycasts, GUI layout and hit-testing, particles, animation, scene audits and 39 services. Docs: `README.md` (commands, flags, APIs), `SKILL.md` (agent skill). Do not copy them here.

## How it works

- Entry: `bin/rbxsim.cmd` -> `lune run src/cli.luau -- <command>`; runs from any directory, relative project/overlay paths resolve from cwd.
- `src/core/`: Datatypes, Types, Instance model, Scheduler, Signal, Json. `src/engine/`: ProjectLoader (sandboxed `--overlay`), Services, Physics, TweenEngine, GuiLayout, ParticleEngine, GeomAudit, SceneAudits, Replication, SimWorld, Templates (proto: `basic|arena|tycoon`), AgentTools, Fingerprint. `src/visual/`: Snapshot, Server (HTTP behind `serve`). `src/studio/`: GeomOverlay + `studio_geom_check.py` (read-only Studio Play Solo visual-check fallback + micro-nudge GPU flicker diff).
- Replication (`src/engine/Replication.luau`): the server's changes go into one ordered list per step (`open`), values are read when it is sent (`_send`), and each client applies its entries in order. New trees are built parent first.
- `renderer/render.py`: Pillow + NumPy software renderer (PNG, contact sheet, 4-angle `--viewport-sheet`, `--highlight-geom`, MP4 via ffmpeg, pixel diff, `--flicker-diff`). `viewer/index.html`: zero-build browser inspector with live `Geom` (`Alt+G`) Z-fight/clip highlight mode (`?geom=1`).
- `scenarios/`: per-game end-to-end scripts (boxline, ryadc, taabs arena/e2e/devices, workflow benchmarks). `tests/`: `run_all.luau` plus `core`, `engine`, `agent_tools`, `gui_and_visual`, `multiplayer`, `studio` specs (`tests/studio/`: scripts that ran in Roblox Studio and what they printed there; the simulator must print the same) and `render_zbuffer.py`.
- Text: `src/engine/TextMetrics.luau` lays text out by rules measured in Studio (`tests/studio/text.json`) from `FontWidths.luau`, which `tools/font_metrics.py` writes from the fonts of an installed Roblox. TextBounds, TextFits, AutomaticSize, audits, TextService and the pictures all use it.
- Commands: `proto`, `serve`, `gate` (`--overlay`, `--analyze` needs `luau-lsp`, `--audit-geometry`, `--strict-geometry` baseline-aware new-error + truncation gate, `--baseline` tracks `ui`/`waits`/`geom`, `--strict`, `--fuzz-remotes`), `capture` (`--highlight-geom`, `--viewport-sheet`), `inspect` (`--act`), `diff`, `fuzz`, `selftest`.
- Needs Python 3 with Pillow 10+ and numpy; ffmpeg for MP4. Test: `rbxsim selftest` and `lune run tests/run_all.luau`.

## Current state (2026-12-25)

- Version 0.9.0.
- Every CLI run except `serve`, `proto` and `selftest` goes through a supervisor process in `src/cli.luau` (`test --jobs` and `gate --isolate` supervise their own children): it enforces `--timeout` and turns a run that ends without a verdict (a silent yield, a native crash, a scenario that calls `process.exit`) into exit 1. `src/reaper.luau` ends the child if the supervisor itself is killed. A run keeps its temporary files in `TEMP/rbxsim-runs/<run>`, which the run itself or the reaper removes; folders older than a day go when the next run needs one.
- `gate --analyze` runs `luau-lsp` beside the simulation, except when step times matter (`--strict-perf`, `--max-avg-step-ms`, `--diff-overlay`). `test --jobs N` runs each scenario as a child process of its own.
- The pictures of one run share one renderer process (`render.py --serve`). A picture it cannot draw is drawn again by a process of its own, which reports the error. It gets the parts as packed numbers (`Snapshot.capturePacked`); a kept `.snapshot.json` is plain JSON and draws the same picture. Parts are drawn nearest first and hidden ones are skipped; at equal depth the part that comes first in the snapshot stays on top.
- Tests: `lune run tests/run_parallel.luau [N]` is the full suite in N processes (about a minute); `tests/run_all.luau` runs it in one process (several minutes); `RBXSIM_TIER=fast` is the ~10s loop.
- The global `rbxsim` runs `%USERPROFILE%\.local\rbxsim-stable`; `sync-stable.ps1` promotes a clean checkout there after the suite passes and stamps `BUILD.json`.
