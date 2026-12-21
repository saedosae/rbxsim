---
name: rbxsim
description: Studio-free parallel Roblox testing, rapid proto scaffolding, pre-Studio quality gate (gate), hot-reloading browser inspector (serve --watch), --overlay patch verification, profiling, multi-device input/UI audits, and headless PNG/MP4 capture, inspect JSON state, patch diff, and remote fuzzing.
---

# rbxsim Skill

Use `rbxsim` (`C:\Users\pwen\.local\bin\rbxsim.cmd`, or `lune run C:\Users\pwen\Documents\development\roblox\rbxsim\src\cli.luau -- ...`) whenever prototyping ideas or testing Roblox game features, multiplayer replication, staged patches, startup/per-frame profiling, asset 403 resilience, multi-device input/UI layouts, or headless visual previews **without** locking Roblox Studio (`studioctl`).

Project and overlay paths resolve from your working directory, including `.` and `..`. From a game directory, run `rbxsim gate . --overlay ../staged --analyze`.

## Daily Fast Loop

1. **Prototype a fresh idea in 1 second (`rbxsim proto` + `rbxsim serve`):**
   - `rbxsim proto <dir> [--template basic|arena|tycoon] [--port 34876]` — creates a complete Rojo project (`default.project.json`, `sync.ps1`, `.gitignore`, `src/shared/{Config,Net}.luau`, server & client, passing `luau-lsp analyze` and 0 UI issues across desktop & phone).
   - `rbxsim proto` **refuses to overwrite**: if any target file exists or `<dir>/src` is non-empty it errors naming the paths; pass `--force` to overwrite.
   - `rbxsim serve <dir> --players 2` — boots a live hot-reloading browser Studio (`--watch` is on by default; saving any `.luau`/`.json`/`.rbxm` file auto-reboots & preserves viewport/input mode) with viewport presets Desktop 1280x720 / Compact 800x450 / Phone 667x375 / Mobile 844x390, device presets `phone_se`, `phone_notch`, `tablet`, `xbox_720`, `ps5_1080`, `switch_720`, Mouse/Touch/Gamepad input switching, a controller selector (Xbox / PS5 / PS4 / Switch / Generic), WASD avatar walking, **Overview** framing, Explorer/Properties, Network log, and live Luau Eval.
   - Viewer controls: **Speed**, play/pause, **Step 1** / **Step 10**, **Reset**, **+ Add Player** / **− Player**, **View** selector (server / each client), **Size**, **Input** and controller selectors, **UI Debug** overlay, **FreeCam Orbit** (drag look, wheel dolly, `WASD`/`Q`/`E` move), **Overview**, **Reset Cam**, and a **Gamepad bar** (D-Pad, A/B/X/Y, LB/RB, LT/RT triggers, L3/R3, left-stick nudges, pad **Unplug**/plug) shown in Gamepad mode. Clicking a 3D part selects it (Explorer + Properties inspection) and the click is also forwarded to the game (ClickDetectors / touch taps).
   - **Tune warning:** edits are live-only and never saved to files. Click **Copy as Luau** in the `Tune` tab and paste the lines into `Config.luau` *before* editing/saving files, because the next hot-reload resets every Tune value.
   - Viewer extras: **Snap** button (downloads `rbxsim_<view>_f<frame>.png` and writes `<project>/_preview/snap_<n>.png` server-side); **Alt hotkeys** (never forwarded to the game): `Alt+P` play/pause, `Alt+.` step 1 frame, `Alt+O` Overview, `Alt+R` Reset Cam, `Alt+S` Snap; **Tune** tab: edit top-level number/boolean `ReplicatedStorage.Shared.Config` keys live on Server + all Clients (applies only to code that reads `Config.<Key>` at runtime; boot-cached values need a reload) and **Copy as Luau** the changed `Key = value,` lines; reload badge shows `Reloaded #N · file · ms` (auto-hides after 4s, green flash on the viewport) or the first line of a reload error in red while keeping the last frame.
2. **Pre-Studio Quality Gate (`rbxsim gate`):**
   - `rbxsim gate <project> [--overlay <staged_dir>] --analyze --capture-dir <dir>/_preview`
   - Runs `luau-lsp analyze` on live or staged project files, boots two players with profiling, and audits `1280x720`, `800x450`, and `667x375` by default. It reports performance budgets and hanging `WaitForChild` counts. It captures `desktop_1280x720.png` first, then `overview.png` and `mobile_667x375.png`. `--mobile-touch` uses touch input for audits below 900 pixels wide and for the mobile capture. `--console` adds Xbox 1280x720 + PS5 1920x1080 audits/captures (`tv_overscan`, `console_small_text`); `--device-matrix` audits and captures desktop, tablet, phone notch (safe insets, `notch_unsafe`, `thumbstick_overlap`), phone SE and both consoles, with `deviceMatrix` in `--json`.
   - **Scene audits:** `--audit-map` (`--strict-map` to fail) reports `floating_prop`, `z_fighting`, `blocked_spawn`, `loose_unanchored`; `--audit-vfx` checks instance/particle budgets and `Highlight`s. `--signal-behavior deferred` matches `SignalBehavior.Deferred`.
   - **Gameplay budgets:** `--scenario`/`--act` are measured. `--max-frame-instances N` (default 500) and more than 31 `Highlight`s per view are perf flags (fail with `--strict-perf`); more than 255 always fails. `<project>/.rbxsim/smoke.luau` runs automatically when neither `--scenario` nor `--act` is given (`--no-smoke` skips).
   - **`SIM GAPS` / `simGaps`:** the game used a real Roblox member rbxsim lacks. Coverage is incomplete; add it to rbxsim, do not change the game.
   - `--analyze-scope touched|all` defaults to `touched` with overlays and `all` otherwise. It checks Luau files under mapped Rojo `$path` roots and reports skipped non-project overlay scripts as `skippedNonProject`. Without overlays, touched scope uses `git diff HEAD` and untracked files, falling back to all mapped roots if Git is unavailable. An empty touched list passes. Untouched diagnostics are reported under `baselineIgnored`, and `--analyze-max N` caps displayed diagnostics at 25 by default.
   - Warnings pass unless you add `--strict-analyze`. Use `--luau-lsp PATH` or `RBXSIM_LUAU_LSP` to pin the analyzer binary.
   - **What fails `gate` (exit 1):** analyze errors (with `--analyze`), a failed scenario, runtime script errors, new UI issues under `--strict-ui`, new hanging waits under `--strict-waits`, perf breaches under `--strict-perf`, diff regressions under `--diff-overlay`, fuzz crashes under `--fuzz-remotes`, and an `--isolate` crash. **What only reports:** perf budgets (`PERF WARN` / `perfFlags` in `--json`) and `hangingWaits` counts never change the exit code without the matching `--strict-*` flag. `--fail-assets` faults appear in `assets.failed`.
   - **Baselines (`--baseline none|boot|FILE`, `--write-baseline FILE`):** record the issues a project already has once (`rbxsim gate . --write-baseline .rbxsim/baseline.json`, suppresses strict UI/wait failures only), then `--strict` fails only on new ones. `.rbxsim/baseline.json` is auto-discovered; `--baseline none` disables it; `--baseline boot` audits the unpatched project in the same run and needs `--overlay` (else exit 2). Files are `version: 1` JSON with `ui[]`/`waits[]` fingerprints (resolution + kind + path, no pixels), so a 1px drift is not "new".
   - **One-shot agent gate:** `rbxsim gate . --overlay ../staged --analyze --strict --baseline boot --fuzz-remotes --seed 1 --diff-overlay --probe-module src/shared/Net.luau --json` runs the whole loop in one boot-pair and exits 1 on any failure. `--probe-module PATH` requires a single module in a fresh VM (`{ ok, error, elapsedMs }`) — alone it exits immediately; combined with other gate flags it runs as an additive pre-check and adds `probe` to the report; `--isolate` re-runs the gate in a child Lune process with a breadcrumb file so a native crash reports its phase; `--chunk-warn-lines N` / `--chunk-warn-kb N` report `chunkWarnings` without failing; `--no-studio` / `--prod` make `RunService:IsStudio()` false so dev-only handlers are skipped.
   - `--scenario file.luau` runs a scenario (same `ctx` as `rbxsim test`) after boot, before the UI audit and captures; a thrown error or `return false` makes `GATE: FAIL` (`scenario = { ok, error }` in `--json`).
   - `--no-telemetry` omits the `t= f= errs=` pill from captured PNGs (it sits top-left; short form below 900px wide).

3. **Look, compare, attack (no screenshots needed):**
   - `rbxsim inspect <project> --act "clickText:Buy; wait:0.5" --audit --json` reports GUI rects, `screenGuis` with visible counts, `surfaceGuis` with visible text, workspace bounds, players, leaderstats, and remote traffic. `diagnostics.hangingWaits` includes parent, child name, timing, and VM fields. `--audit` adds `uiAudit.total`/`uiAudit.issues` and `uiAudit.resolution`. `--filter TEXT` narrows GUI, remotes, errors and waits together; `--diff-act` adds `changed.leaderstats`, `changed.remotesFired`, GUI text/added/removed and new errors. Plain mode prints `runtime:`/`players:`/`gui:`/`workspace:` summary lines. A failed action or assertion exits 1.
   - `rbxsim diff <project> --overlay <staged> --capture-dir <dir>/_preview` — baseline vs patched: errors, UI issues, structure and pixels (`baseline.png`, `patched.png`, `diff.png`). Exits 1 on a regression and prints the failing error text. `--against-flag "<opt> [val]"` diffs a single flag without an overlay; `--act` runs on both sides, so state changes alone are never regressions; UI fingerprints ignore pixels.
   - `rbxsim fuzz <project> --exploit-remotes --seed 1` — hostile remote arguments, button clicks, player churn. `--act "..."` reaches controls behind navigation; `--allow-remote`/`--deny-remote` (globs) and `--remote-types all|event|function` filter the remote set; `--no-studio`/`--prod` skip `IsStudio()` handlers. Crashes are deduped by `(kind, target)` (all payloads kept in `allCrashes`), delayed errors are drained so `--latency` is honoured, plain output shows the remote path plus a `repro:` line, and a run that tested nothing warns with `didNothing`. Exits 1 on a crash; rerun with the same seed to reproduce.

## `--act` DSL and Fault Injection

- `--act "<token>; <token>"` (repeatable) on `inspect`, `gate`, `capture`, `diff`, `fuzz`. Tokens: `wait:S`, `step:N`, `clickGui:path`, `clickText:sub`, `click:x,y`, `tap:x,y`, `key:K`, `keyDown:K`, `keyUp:K`, `gamepad:K[:hold[:pad]]`, `stick:L|R:x,y[:pad]`, `trigger:L2|R2:z[:pad]`, `padConnect[:N]`, `padDisconnect[:N]`, `controller:xbox|ps5|ps4|switch|generic`, `device:<preset>`, `auditDevice[:preset]`, `touchDrag:x1,y1,x2,y2[:dur]`, `touchPinch:cx,cy,s1,s2[:dur]`, `touchHold:x,y[:dur]`, `touchMove:x,z`, `mode:desktop|touch|gamepad`, `viewport:WxH`, `addPlayer[:Name]`, `removePlayer:NameOrIdx`, `eval:luau` (client), `evalServer:luau`, `assert:expr` (server), `assertClient:expr`, `snap:png`, `auditMap`, `auditVfx`, `auditAnim:rigPath[:frames]`.
- Use `hideGui:nameOrPath` and `showGui:nameOrPath` to toggle a screen, `setText:path=value` to fill a text box, and `prompt:nameOrPath` to trigger a proximity prompt. `camera:px,py,pz:lx,ly,lz[:fov]`, `camera:overview`, and `camera:clear` control camera framing. `audit` and `audit:WxH` return counts and issues.
- `fireRemote:nameOrPath[:jsonArgs]` fires a simulated remote event. A JSON array supplies positional arguments and any other JSON value is one argument. `snap:png` creates missing parent directories. Escape a literal semicolon with `\;`, as in `--act "eval:local a=1\; return a"`.
- `--latency <ms>` delays replication; `--fail-datastore <pattern>` makes matching DataStores error (unguarded code fails the run); `--fail-assets <pattern>` fails matching asset requests.

## All CLI Commands

- `rbxsim selftest` — Run all unit & integration specs (`tests/run_all.luau`). `RBXSIM_SPEC=gui_and_visual` (comma list allowed: `core,engine,multiplayer,gui_and_visual,agent_tools`) runs a subset; `tests/render_zbuffer.py` is the fast renderer z-buffer check and also runs from `gui_and_visual`. `RBXSIM_TIER=fast` is the ~10s inner loop (skips CLI and renderer tests); `RBXSIM_TEST=<substring>` filters by name, and a filter matching nothing fails.
- `powershell -ExecutionPolicy Bypass -File C:\Users\pwen\Documents\development\roblox\rbxsim\sync-stable.ps1` — promote the checkout to the stable copy the global `rbxsim` runs (tests first).
- `rbxsim proto <dir> [--template basic|arena|tycoon] [--port N] [--force]` — Scaffold a playable Rojo prototype that already passes `rbxsim gate --analyze --strict-ui`.
- `rbxsim gate <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]... [--resolutions 1280x720,800x450,667x375] [--analyze] [--analyze-scope touched|all] [--analyze-max N] [--strict-analyze] [--luau-lsp PATH] [--mobile-touch] [--scenario FILE] [--capture-dir DIR] [--no-telemetry] [--max-frame-descendants N] [--max-avg-step-ms N] [--strict-ui] [--strict-waits] [--strict-perf] [--strict] [--baseline none|boot|FILE] [--write-baseline FILE] [--fuzz-remotes] [--fuzz-steps N] [--seed N] [--diff-overlay] [--probe-module PATH] [--isolate] [--chunk-warn-lines N] [--chunk-warn-kb N] [--console] [--device-matrix] [--audit-map] [--strict-map] [--audit-vfx] [--signal-behavior immediate|deferred] [--max-frame-instances N] [--no-smoke] [--act STR]... [--latency MS] [--fail-datastore PAT]... [--no-studio|--prod] [--json]` — One-command pre-Studio quality gate and one-shot agent loop.
- `rbxsim inspect <project> [--seconds S] [--act STR]... [--diff-act] [--filter TEXT] [--max-gui N] [--audit] [--latency MS] [--fail-datastore PAT]... [--json]` — Boot and dump GUI, workspace, players, remotes and diagnostics.
- `rbxsim diff <project> --overlay DIR... | --against-flag "<opt> [val]"... [--seconds S] [--act STR]... [--resolutions WxH,...] [--capture-dir DIR] [--json]` — Baseline vs patched (or single-flag) comparison.
- `rbxsim fuzz <project> [--seed N] [--steps N] [--exploit-remotes] [--no-churn] [--act STR]... [--allow-remote PAT]... [--deny-remote PAT]... [--remote-types all|event|function] [--latency MS] [--no-studio|--prod] [--json]` — Seeded UI/remote/player-churn fuzzer.
- `rbxsim boot <project> [flags]` — Boot Server + N Clients (`--players N`), advance `--seconds S` at `--fps N`, and fail on runtime errors (`--json`, `--overlay`, `--profile`, `--fail-assets`, `--audit-resolutions 1280x720,844x390`). Unknown options exit 2 (`unknown option --x`); a bad `WxH` exits 1.
- `rbxsim test <project> <scenario.luau> [--players N] [--overlay DIR]... [--fail-assets PAT]... [--profile] [--allow-errors] [--json]` — Run a deterministic scenario script (`--allow-errors` keeps runtime script errors from failing the run). Scenarios receive `ctx = { SimWorld, projectPath, rbxsimRoot, args, sim, boot, capture, render }`.
- `rbxsim capture <project> [--seconds S] [--fps N] [--players N] [--view client:1] [--resolution WxH] [--overlay DIR]... [--script scenario.luau] [--overview] [--png out.png | --out out.png] [--sheet sheet.png] [--cols N] [--mp4 out.mp4] [--debug-ui] [--no-telemetry] [--no-hud] [--act STR]... [--map-sheet out.png|--anim-sheet out.png|--vfx-sheet out.png] [--frames N] [--step S]` — Render PNG, contact sheet, or H.264 MP4 via `renderer/render.py` + `ffmpeg`. `--view` picks `server` or `client:N`, `--resolution` sets the viewport, `--script` runs a scenario before capturing, `--overview` frames the whole 3D scene, `--debug-ui` draws GUI bounding boxes, `--no-telemetry` drops the status pill, `--no-hud` hides screen GUI in client captures. `--map-sheet` defaults to `--view server` (pure 3D map views) and labels its tiles `Overview`, `Top-Down`, `North`, `East`, `South`, `West`.
- `rbxsim serve <project> [--port 0] [--players N] [--overlay DIR]... [--no-watch]` — Launch live browser Inspector & Luau console with automatic file-change hot-reload.
- `rbxsim eval <project> [--dm server|client] (--code "..." | -f file.luau | --file file.luau) [--seconds S]` — Boot, advance `S` seconds, evaluate Luau inside the selected VM, and print the result.
- `rbxsim --version` prints the CLI version and exits 0. `rbxsim gate --help`, `inspect --help`, `diff --help` and `fuzz --help` print focused per-command usage (exit 0).

## Scenario & Multi-Device Authoring Helpers

Inside `scenario.luau` (`local ctx = ...; local sim = ctx.sim`):
- `sim:advance(seconds, fps?)` / `sim:stepFrames(n, fps?)` / `sim:step(dt?)`
- `sim:addPlayer(name?, userId?)`, `sim:removePlayer(nameOrPlayer)`, `sim:getClient(1)`, `sim:getServer()`
- `client:clickGui(nameOrPath)`, `client:clickText(substring)`, `client:clickScreen(x, y)`
- `client:setTextBox(path, value)` sets the text and emits focus events.
- `client:setInputMode("desktop"|"touch"|"gamepad")`, `client:tapScreen(x, y)`, `client:pressGamepad("DPadRight"|"ButtonA"|..., hold?, padNum?)`
- Consoles: `client:setControllerProfile(p)`, `setConsole(bool?)`, `connectGamepad(n)`/`disconnectGamepad(n)`, `setGamepadStick("L"|"R", x, y, n?)`, `setGamepadTrigger("L2"|"R2", z, n?)`, `getHaptics()`; `sim:getHapticLog()`.
- Mobile: `client:touchDrag(x1,y1,x2,y2,dur?,steps?)`, `touchPinch(cx,cy,s1,s2,dur?,steps?)`, `touchHold(x,y,dur)` (one persistent InputObject per finger), `setTouchMoveVector(x,z)`, `setSafeInsets(t,b,l,r)`, `setDevicePreset(name)`; `sim:auditDevice(i, preset?)`.
- `client:pressKey(keyCode, holdSec?)`, `client:keyDown("W")` + `sim:advance(...)` (drives avatar walking under `Custom` camera), `client:fireRemote(remote, ...)`, `client:eval(code)`, `sim:evalServer(code)`
- `sim:setCamera(pos, lookAt, fov?)` / `sim:clearCameraOverride()` — inspect any 3D angle cleanly across multi-angle contact sheets
- `sim:setViewport(width, height)` and `sim:auditUI(clientIdx?, { viewport = Vector2.new(667, 375) })` update responsive layout listeners. Audits check safe areas, `small_touch_target`, `text_overflow`, `overlapping_text`, and `occluded_interactive`.
- `sim:auditAnimation(rigModel, { frames = 30 })`, `sim:auditMap()`, `sim:auditVfx()`, `sim:getParticleStats()`, `sim:getSimGaps()`
- `client.playerGui:GetGuiObjectsAtPosition(x, y)` (top-most first, AbsolutePosition space)
- `sim:setAssetFault(pattern, errMsg)`, `sim:getAssetLog()`, `sim:getProfile()`, `sim:getHangingWaits()`, `sim:assertNoErrors()`

## Extending `rbxsim` for New Roblox APIs

The simulator supplies a built-in `PlayerModule` stub. It supports `Terrain:FillCylinder()`, `ReadVoxels()`, and `WriteVoxels()` along with `Lighting:GetSunDirection()` and `GetMoonDirection()`. GUI and input APIs include `GuiService.ReducedMotionEnabled`, `GuiService:IsTenFootInterface()`, `UserInputService:GetStringForKeyCode()`, and `UserInputService:GetImageForKeyCode()`. The simulator also supports `AvatarEditorService`, `MessagingService`, and `TeleportService:ReserveServer()`. The headless renderer (`renderer/render.py`) and browser viewer (`viewer/index.html`) draw `SurfaceGui` content in perspective on part faces.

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
| "Is this staged patch safe to merge?" in one command | `rbxsim gate <proj> --overlay <staged> --analyze --strict --baseline boot --fuzz-remotes --diff-overlay --json` | Analyzer, new-only UI/waits, overlay diff and remote exploit fuzz in one boot-pair with a single exit code. |
| Remote exploit / crash hardening | `rbxsim fuzz <proj> --exploit-remotes` | Finds unguarded `OnServerEvent` handlers and button callbacks. |
| Slow network or DataStore outage handling | `--latency <ms>` / `--fail-datastore <pattern>` | Injects the fault deterministically; Studio cannot do this repeatably. |
| HUD / Store / Mobile layout & safe-rail QA | `rbxsim gate --strict-ui --capture-dir _preview` or `rbxsim serve` | Audits `Desktop 1280x720`, `Compact 800x450`, `Phone 667x375` (`Mobile 844x390` in viewer) in seconds without Play Solo boot. |
| Gameplay loops, economy, DataStore, remotes, 403 faults | `rbxsim test` / `gate --scenario` / `--fail-assets` | Deterministic Server + N Clients replication, `RemoteEvent`/`RemoteFunction`, `Humanoid`, `PivotTo`, `WeldConstraint`/`Motor6D`, raycasts, `desktop`/`touch`/`gamepad` input. |
| Rapid mechanic prototyping & live config balancing | `rbxsim proto <dir> --template arena\|basic\|tycoon` + `serve` | 1s Rojo scaffold + instant `--watch` reload (syntax errors keep last working frame) + live `Tune` tab (`Copy as Luau`). |
| Coarse 3D spawn, arena layout, camera framing | `rbxsim capture --overview` or `serve` FreeCam / 3D picking | Verifies world bounds, walls/spawns/camera rays, and per-pixel part properties without waiting on Studio. |
| Uploaded meshes, `SurfaceAppearance`, lighting, VFX look, ragdolls | **Roblox Studio (`studioctl`) / Blender** | `rbxsim` uses a software 3D preview and does not evaluate `EditableMesh`, textures, Studio Lighting shaders, or native ragdoll feel. |

## When Studio (`studioctl`) Is Still Needed

Use `rbxsim` first for fast parallel testing; reserve `studioctl` for final visual checks that depend on Roblox's native renderer (`EditableMesh`, `SurfaceAppearance`, uploaded asset appearance, Lighting post-processing, and native Roblox ragdoll physics).
