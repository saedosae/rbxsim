# rbxsim — Studio-Free Parallel Roblox Simulator, Visual Renderer & Live Inspector

`rbxsim` runs real Roblox Rojo projects (`default.project.json`, `.rbxm`/`.rbxmx`, `.rbxl`/`.rbxlx`) directly on **Lune 0.10.4** (`@lune/luau`, `@lune/roblox`, `@lune/net`) with **1 Server VM + N Client VMs**, deterministic virtual time, 3D OBB physics/raycasts, 2D GUI layout & hit-testing, 34 Roblox services, headless PNG/contact-sheet/MP4 capture (`Pillow` + `numpy` + `ffmpeg`), and an interactive browser inspector — with **zero Roblox Studio window locks**.

## Why `rbxsim` Exists (Before vs. After Observed Workflow Benchmarks)

| Workflow Bottleneck | Past Roblox Studio / `studioctl` Stall | Measured `rbxsim` Result |
|---|---|---|
| **Studio 1–2 slot lock queue** | Concurrent threads wait 60s+ on `slots.txt` (`studioctl` owner lease) | **4 concurrent runs** (`selftest`, `BoxLine` 2P, `RYADC`, `TAABS`) completed in **17.62s total** with zero locks |
| **Exclusive `src/` write-lock queue** | Threads poll 30+ min offline before testing diffs in-game | **`--overlay` virtual patch** booted live TAABS in **3.10s** (`3100.9 ms`) with `src/` SHA-256 unchanged |
| **Cold boot + pixel-click loop** | 45–65s Studio Play Solo warm-up + brittle coordinate clicks | **`TAABS` E2E** (172K lines, intro click, menu & arena, 575 asset requests) passed in **9.62s**; **`BoxLine`** (2P, 5,127 parts) in **7.13s**; **`RYADC`** in **0.30s** |
| **Startup / frame lag hunts** | Required 4 parallel scouts + manual instrumentation | **`--profile`** instrumented `TAABS` in **2.45s** (`bootWallMs=2449.28`, `avgStepMs=26.62`, `getDescendants=9`, `maxFrameGetDescendants=0`, `instancesCreated=12003`) |
| **Silent asset 403 permission failures** | Personal vs. Group `AssetDelivery403` hidden until Studio playtest | **Asset Audit + `--fail-assets`** logged 205 asset requests and simulated 403 failure + fallback check in **2.30s** |
| **Multi-res safe-rail & 3D angles** | Manual Studio viewport resizing + live camera scripting | **`--audit-resolutions` + `setCamera`** audited `1280x720` (3 issues) + `844x390` (11 issues) and rendered multi-angle frames in **0.47s** |

## Quick Start

`rbxsim` is installed globally on `PATH` at `C:\Users\pwen\.local\bin\rbxsim.cmd`:

```powershell
# Self-test all core/engine/multiplayer/GUI/visual specs
rbxsim selftest

# Scaffold a new playable idea in 1 second (basic | arena | tycoon)
rbxsim proto "C:\path\to\MyIdea" --template arena

# Run the full pre-Studio quality gate (analyzer + 2P sim + perf + mobile UI audit + PNGs)
rbxsim gate "C:\Users\pwen\Documents\development\roblox\BoxLine" --analyze --capture-dir _preview

# Same gate, plus a scenario run after boot; --no-telemetry drops the status pill from PNGs
rbxsim gate "C:\Users\pwen\Documents\development\roblox\BoxLine" --analyze --scenario my_check.luau --capture-dir _preview --no-telemetry

# Test a staged patch folder over read-only live game src/ (zero edits to src/)
# --analyze defaults to --analyze-scope touched with --overlay (only patched files can fail; baseline errors are ignored); use --analyze-scope all for the whole src/
rbxsim gate "C:\Users\pwen\Documents\development\roblox\Totally Accurate Battle Simulator ROBLOX" --overlay C:\path\to\staged_patch --analyze --analyze-max 25

# Launch interactive hot-reloading browser Inspector & live Luau console
rbxsim serve "C:\Users\pwen\Documents\development\roblox\BoxLine" --port 0 --players 2

# Run an end-to-end Lua/Luau scenario script
rbxsim test "C:\Users\pwen\Documents\development\roblox\Totally Accurate Battle Simulator ROBLOX" C:\Users\pwen\Documents\development\roblox\rbxsim\scenarios\taabs_e2e.luau

# Capture PNG, contact sheet, and H.264 MP4
rbxsim capture "C:\Users\pwen\Documents\development\roblox\BoxLine" --players 2 --seconds 1.5 --fps 6 --png out.png --sheet sheet.png --cols 2 --mp4 clip.mp4
```

## Architecture

- [`src/core/`](src/core/): `Types.luau`, `Signal.luau`, `Datatypes.luau` (pure-Luau `Vector3`/`Vector2` fixing Lune 0.10.4 scalar left-multiply + fixed `CFrame.lookAt` + `TweenInfo`/`RaycastParams`/`OverlapParams`/`Random`/`DateTime`), `Scheduler.luau` (deterministic virtual clock + wait tracking), `Instance.luau` (yielding `WaitForChild`, attributes, tags, `BulkMoveTo`, `Humanoid`, `Camera`, profiler hooks).
- [`src/engine/`](src/engine/): `ProjectLoader.luau` (Rojo `default.project.json`, `.rbxm`/`.rbxlx`, sandboxed `--overlay`), `Services.luau` (34 Roblox services + DataStore/Asset 403 fault injection + Asset Audit log), `Physics.luau` (OBB raycast, SAT overlaps, collision groups, joints, gravity), `TweenEngine.luau`, `GuiLayout.luau` (2D layout, `UIScale`, `UIListLayout`/`UIGridLayout`, `ClipsDescendants`, hit-test, safe-rail audit), `Replication.luau` (Server ↔ N Clients mirroring & Remote traffic log), `SimWorld.luau`.
- [`src/visual/`](src/visual/): `Snapshot.luau` (Contract B frame exporter), `Server.luau` (Contract C HTTP REST API + static viewer).
- [`renderer/render.py`](renderer/render.py): Pillow + NumPy headless 3D/2D software renderer (`--png`, `--sheet`, `--mp4`, `--debug-ui`, `--no-telemetry`). The `t= f= errs=` pill sits top-left.
- [`viewer/index.html`](viewer/index.html): Zero-build HTML5 Canvas interactive 3D+2D inspector, Explorer, Properties panel, Network tab, UI Audit tab, Tune tab (live `Config` number/boolean edits on Server + Clients; click **Copy as Luau** before editing/saving files, because a hot-reload resets live edits), Desktop/Compact/Phone/Mobile 844x390 viewport presets, Speed / Step 1 / Step 10 / Reset, ±Player, UI Debug, FreeCam Orbit (`WASD`/`Q`/`E`), a Gamepad bar, a View selector, and 3D click selection that is also forwarded to the game, live Server/Client Luau console, a **Snap** button (browser download + `<project>/_preview/snap_<n>.png`), and Alt hotkeys (`Alt+P` play/pause, `Alt+.` step, `Alt+O` Overview, `Alt+R` Reset Cam, `Alt+S` Snap) that are never forwarded to the game.

`rbxsim proto <dir>` refuses to scaffold over an existing project (any target file present or non-empty `src/`); pass `--force` to overwrite. It writes `default.project.json`, `sync.ps1`, `.gitignore`, and `src/{shared,server,client}`.

`rbxsim gate` fails (exit 1) on analyze errors, scenario failures, runtime errors, and `--strict-ui` issues. Perf budgets (`PERF WARN` / `perfFlags`) and `hangingWaits` counts are reported only and never fail the gate.

## Scope & Honesty Boundary

`rbxsim` replaces Roblox Studio for **logic, multiplayer replication, remote contracts, DataStore/Asset 403 fault injection, overlay patch checks, profiler sweeps, 2D GUI layout/safe-rail audits, and 3D blockout/camera verification** across unlimited parallel threads. It does **not** run Roblox's proprietary GPU shader/mesh engine, so final visual checks on `EditableMesh`, `SurfaceAppearance`, uploaded textures/lighting post-FX, and exact Roblox engine ragdoll physics still require a final Studio pass via `studioctl`.
