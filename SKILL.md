---
name: rbxsim
description: Studio-free parallel Roblox testing, rapid proto scaffolding, pre-Studio quality gate (gate), hot-reloading browser inspector (serve --watch), --overlay patch verification, profiling, multi-device input/UI audits, and headless PNG/MP4 capture, inspect JSON state, patch diff, and remote fuzzing.
---

# rbxsim Skill

Use `rbxsim` (`C:\Users\pwen\.local\bin\rbxsim.cmd`, or `lune run C:\Users\pwen\Documents\development\roblox\rbxsim\src\cli.luau -- ...`) whenever prototyping ideas or testing Roblox game features, multiplayer replication, staged patches, startup/per-frame profiling, asset 403 resilience, multi-device input/UI layouts, or headless visual previews **without** locking Roblox Studio (`studioctl`).

## Daily Fast Loop

1. **Prototype a fresh idea in 1 second (`rbxsim proto` + `rbxsim serve`):**
   - `rbxsim proto <dir> [--template basic|arena|tycoon] [--port 34876]` — creates a complete Rojo project (`default.project.json`, `sync.ps1`, `.gitignore`, `src/shared/{Config,Net}.luau`, server & client, passing `luau-lsp analyze` and 0 UI issues across desktop & phone).
   - `rbxsim proto` **refuses to overwrite**: if any target file exists or `<dir>/src` is non-empty it errors naming the paths; pass `--force` to overwrite.
   - `rbxsim serve <dir> --players 2` — boots a live hot-reloading browser Studio (`--watch` is on by default; saving any `.luau`/`.json`/`.rbxm` file auto-reboots & preserves viewport/input mode) with Desktop 1280x720 / Compact 800x450 / Phone 667x375 / Mobile 844x390 viewport presets, Mouse/Touch/Gamepad input switching, WASD avatar walking, **Overview** framing, Explorer/Properties, Network log, and live Luau Eval.
   - Viewer controls: **Speed**, play/pause, **Step 1** / **Step 10**, **Reset**, **+ Add Player** / **− Player**, **View** selector (server / each client), **Size** and **Input** selectors, **UI Debug** overlay, **FreeCam Orbit** (drag look, wheel dolly, `WASD`/`Q`/`E` move), **Overview**, **Reset Cam**, and a **Gamepad bar** (D-Pad, A, B) shown in Gamepad mode. Clicking a 3D part selects it (Explorer + Properties inspection) and the click is also forwarded to the game (ClickDetectors / touch taps).
   - **Tune warning:** edits are live-only and never saved to files. Click **Copy as Luau** in the `Tune` tab and paste the lines into `Config.luau` *before* editing/saving files, because the next hot-reload resets every Tune value.
   - Viewer extras: **Snap** button (downloads `rbxsim_<view>_f<frame>.png` and writes `<project>/_preview/snap_<n>.png` server-side); **Alt hotkeys** (never forwarded to the game): `Alt+P` play/pause, `Alt+.` step 1 frame, `Alt+O` Overview, `Alt+R` Reset Cam, `Alt+S` Snap; **Tune** tab: edit top-level number/boolean `ReplicatedStorage.Shared.Config` keys live on Server + all Clients (applies only to code that reads `Config.<Key>` at runtime; boot-cached values need a reload) and **Copy as Luau** the changed `Key = value,` lines; reload badge shows `Reloaded #N · file · ms` (auto-hides after 4s, green flash on the viewport) or the first line of a reload error in red while keeping the last frame.
2. **Pre-Studio Quality Gate (`rbxsim gate`):**
   - `rbxsim gate <project> [--overlay <staged_dir>] --analyze --capture-dir <dir>/_preview`
   - Runs VS Code `luau-lsp analyze` (including staged overlays without modifying live `src/`), boots 2 players with `--profile`, audits UI across `1280x720`, `800x450`, and `667x375` mobile safe rails, reports perf budgets (`maxFrameGetDescendants=0`, `avgStepMs`) and hanging `WaitForChild` counts, and captures `desktop_1280x720.png`, `mobile_667x375.png`, and `overview.png`.
   - **Scoped analyze:** `--analyze-scope touched|all`. Default is `touched` when `--overlay` is given (only the overlay's `.luau` files are analyzed and can fail the gate — fast even on 172K-line TAABS), else `all` (whole `src/`, same as `sync.ps1`). Without overlays `touched` means `git diff HEAD` + untracked files under `src/` (falls back to `all` if git is unavailable); an empty touched list is a PASS. Baseline diagnostics in other files are summarized as `baseline: X in Y untouched files (ignored)`. `--analyze-max N` (default 25) caps printed/`--json` diagnostics (`analyze = { ran, scope, ok, errorCount, warningCount, baselineIgnored, diagnostics }`).
   - **What fails `gate` (exit 1):** analyze errors (with `--analyze`), a failed scenario, runtime script errors, and UI issues under `--strict-ui`. **What only reports:** perf budgets (`PERF WARN` / `perfFlags` in `--json`) and `hangingWaits` counts never change the exit code; tighten them yourself by reading the JSON. `--fail-assets` faults appear in `assets.failed`.
   - `--scenario file.luau` runs a scenario (same `ctx` as `rbxsim test`) after boot, before the UI audit and captures; a thrown error or `return false` makes `GATE: FAIL` (`scenario = { ok, error }` in `--json`).
   - `--no-telemetry` omits the `t= f= errs=` pill from captured PNGs (it sits top-left; short form below 900px wide).

3. **Look, compare, attack (no screenshots needed):**
   - `rbxsim inspect <project> --act "clickText:Buy; wait:0.5" --json` — GUI rects, workspace models/bounds, players + leaderstats, remote traffic, errors. Exits 1 if an `--act` step or `assert:` fails.
   - `rbxsim diff <project> --overlay <staged> --capture-dir <dir>/_preview` — baseline vs patched: errors, UI issues, structure and pixels (`baseline.png`, `patched.png`, `diff.png`). Exits 1 on a regression.
   - `rbxsim fuzz <project> --exploit-remotes --seed 1` — hostile remote arguments, button clicks, player churn. Exits 1 on a crash; rerun with the same seed to reproduce.

## `--act` DSL and Fault Injection

- `--act "<token>; <token>"` (repeatable) on `inspect`, `gate`, `capture`. Tokens: `wait:S`, `step:N`, `clickGui:path`, `clickText:sub`, `click:x,y`, `tap:x,y`, `key:K`, `keyDown:K`, `keyUp:K`, `gamepad:K`, `mode:desktop|touch|gamepad`, `viewport:WxH`, `addPlayer[:Name]`, `removePlayer:NameOrIdx`, `eval:luau` (client), `evalServer:luau`, `assert:expr` (server), `assertClient:expr`, `snap:png`.
- `--latency <ms>` delays replication; `--fail-datastore <pattern>` makes matching DataStores error (unguarded code fails the run); `--fail-assets <pattern>` fails matching asset requests.

## All CLI Commands

- `rbxsim selftest` — Run all unit & integration specs (`tests/run_all.luau`). `RBXSIM_SPEC=gui_and_visual` (comma list allowed: `core,engine,multiplayer,gui_and_visual,agent_tools`) runs a subset; `tests/render_zbuffer.py` is the fast renderer z-buffer check and also runs from `gui_and_visual`.
- `rbxsim proto <dir> [--template basic|arena|tycoon] [--port N] [--force]` — Scaffold a playable Rojo prototype that already passes `rbxsim gate --analyze --strict-ui`.
- `rbxsim gate <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]... [--resolutions 1280x720,800x450,667x375] [--analyze] [--analyze-scope touched|all] [--analyze-max N] [--scenario FILE] [--capture-dir DIR] [--no-telemetry] [--max-frame-descendants N] [--max-avg-step-ms N] [--strict-ui] [--act STR]... [--latency MS] [--fail-datastore PAT] [--json]` — One-command pre-Studio quality gate.
- `rbxsim inspect <project> [--seconds S] [--act STR]... [--filter TEXT] [--max-gui N] [--json]` — Boot and dump GUI, workspace, players, remotes and diagnostics.
- `rbxsim diff <project> --overlay DIR... [--seconds S] [--capture-dir DIR] [--json]` — Baseline vs patched comparison.
- `rbxsim fuzz <project> [--seed N] [--steps N] [--exploit-remotes] [--no-churn] [--json]` — Seeded UI/remote/player-churn fuzzer.
- `rbxsim boot <project> [flags]` — Boot Server + N Clients (`--players N`), advance `--seconds S` at `--fps N`, and fail on runtime errors (`--json`, `--overlay`, `--profile`, `--fail-assets`, `--audit-resolutions 1280x720,844x390`). Unknown options exit 2 (`unknown option --x`); a bad `WxH` exits 1.
- `rbxsim test <project> <scenario.luau> [--players N] [--overlay DIR]... [--fail-assets PAT]... [--profile] [--allow-errors] [--json]` — Run a deterministic scenario script (`--allow-errors` keeps runtime script errors from failing the run). Scenarios receive `ctx = { SimWorld, projectPath, rbxsimRoot, args, sim, boot, capture, render }`.
- `rbxsim capture <project> [--seconds S] [--fps N] [--players N] [--view client:1] [--resolution WxH] [--overlay DIR]... [--script scenario.luau] [--overview] [--png out.png | --out out.png] [--sheet sheet.png] [--cols N] [--mp4 out.mp4] [--debug-ui] [--no-telemetry] [--act STR]...` — Render PNG, contact sheet, or H.264 MP4 via `renderer/render.py` + `ffmpeg`. `--view` picks `server` or `client:N`, `--resolution` sets the viewport, `--script` runs a scenario before capturing, `--overview` frames the whole 3D scene, `--debug-ui` draws GUI bounding boxes, `--no-telemetry` drops the status pill.
- `rbxsim serve <project> [--port 0] [--players N] [--overlay DIR]... [--no-watch]` — Launch live browser Inspector & Luau console with automatic file-change hot-reload.
- `rbxsim eval <project> [--dm server|client] (--code "..." | -f file.luau | --file file.luau) [--seconds S]` — Boot, advance `S` seconds, evaluate Luau inside the selected VM, and print the result.

## Scenario & Multi-Device Authoring Helpers

Inside `scenario.luau` (`local ctx = ...; local sim = ctx.sim`):
- `sim:advance(seconds, fps?)` / `sim:stepFrames(n, fps?)` / `sim:step(dt?)`
- `sim:addPlayer(name?, userId?)`, `sim:removePlayer(nameOrPlayer)`, `sim:getClient(1)`, `sim:getServer()`
- `client:clickGui(nameOrPath)`, `client:clickText(substring)`, `client:clickScreen(x, y)`
- `client:setInputMode("desktop"|"touch"|"gamepad")`, `client:tapScreen(x, y)`, `client:pressGamepad("DPadRight"|"ButtonA"|...)`
- `client:pressKey(keyCode, holdSec?)`, `client:keyDown("W")` + `sim:advance(...)` (drives avatar walking under `Custom` camera), `client:fireRemote(remote, ...)`, `client:eval(code)`, `sim:evalServer(code)`
- `sim:setCamera(pos, lookAt, fov?)` / `sim:clearCameraOverride()` — inspect any 3D angle cleanly across multi-angle contact sheets
- `sim:auditUI(clientIdx?, { viewport = Vector2.new(667, 375) })` — detect off-screen buttons, bottom safe-rail violations, degenerate sizes, and sibling overlaps
- `sim:setAssetFault(pattern, errMsg)`, `sim:getAssetLog()`, `sim:getProfile()`, `sim:getHangingWaits()`, `sim:assertNoErrors()`

## Extending `rbxsim` for New Roblox APIs

When a game calls a Roblox property, signal, or service method that `rbxsim` does not yet implement:
1. **Never hack the game's `src/`.** Add the missing API in `rbxsim` instead:
   - Missing class property/default -> `src/core/Types.luau`
   - Missing Instance signal -> `events` table in `src/core/Instance.luau`
   - Missing Instance method -> `Methods:<Name>` in `src/core/Instance.luau`
   - Missing Service method/property -> `src/engine/Services.luau`
2. Re-run `rbxsim selftest` and your game scenario after updating `rbxsim`.

## Case-by-Case: When to Use `rbxsim` vs Studio / Blender

| Situation | Use | Why |
|---|---|---|
| Queued threads waiting for a repo `src/` write lock | `rbxsim gate <proj> --overlay <staged> --analyze --strict-ui` | Tests staged `.luau` edits without modifying live `src/` or locking Studio (`--analyze-scope touched` ignores untouched baseline errors). |
| "What is on screen / in the world right now?" after some clicks | `rbxsim inspect <proj> --act "..." --json` | Text answer with rects, bounds, leaderstats and remote counts; cheaper than screenshots. |
| Checking a staged patch for regressions | `rbxsim diff <proj> --overlay <staged> --capture-dir _preview` | Compares against the untouched baseline, so only what the patch changed counts. |
| Remote exploit / crash hardening | `rbxsim fuzz <proj> --exploit-remotes` | Finds unguarded `OnServerEvent` handlers and button callbacks. |
| Slow network or DataStore outage handling | `--latency <ms>` / `--fail-datastore <pattern>` | Injects the fault deterministically; Studio cannot do this repeatably. |
| HUD / Store / Mobile layout & safe-rail QA | `rbxsim gate --strict-ui --capture-dir _preview` or `rbxsim serve` | Audits `Desktop 1280x720`, `Compact 800x450`, `Phone 667x375` (`Mobile 844x390` in viewer) in seconds without Play Solo boot. |
| Gameplay loops, economy, DataStore, remotes, 403 faults | `rbxsim test` / `gate --scenario` / `--fail-assets` | Deterministic Server + N Clients replication, `RemoteEvent`/`RemoteFunction`, `Humanoid`, `PivotTo`, `WeldConstraint`/`Motor6D`, raycasts, `desktop`/`touch`/`gamepad` input. |
| Rapid mechanic prototyping & live config balancing | `rbxsim proto <dir> --template arena\|basic\|tycoon` + `serve` | 1s Rojo scaffold + instant `--watch` reload (syntax errors keep last working frame) + live `Tune` tab (`Copy as Luau`). |
| Coarse 3D spawn, arena layout, camera framing | `rbxsim capture --overview` or `serve` FreeCam / 3D picking | Verifies world bounds, walls/spawns/camera rays, and per-pixel part properties without waiting on Studio. |
| Uploaded meshes, `SurfaceAppearance`, lighting, VFX look, ragdolls | **Roblox Studio (`studioctl`) / Blender** | `rbxsim` uses a software 3D preview and does not evaluate `EditableMesh`, textures, Studio Lighting shaders, or native ragdoll feel. |

## When Studio (`studioctl`) Is Still Needed

Use `rbxsim` first for fast parallel testing; reserve `studioctl` for final visual checks that depend on Roblox's native renderer (`EditableMesh`, `SurfaceAppearance`, uploaded asset appearance, Lighting post-processing, and native Roblox ragdoll physics).
