# rbxsim

**Studio-free Roblox simulator, headless renderer and live inspector, built so many AI agents can develop the same game in parallel.**

`rbxsim` runs real Rojo projects (`default.project.json`, `.rbxm`/`.rbxmx`, `.rbxl`/`.rbxlx`) on [Lune](https://lune-org.github.io/docs) with one Server VM and N Client VMs, deterministic virtual time, 3D physics and raycasts, particles and animation, 2D GUI layout and hit-testing, and 39 Roblox services (version 0.9.0). It never opens Roblox Studio.

## Why it exists

Roblox Studio is a shared, slow, click-driven resource. Agents working in parallel end up queueing for a Studio slot, waiting for a `src/` write lock before they can test a diff, and spending 45–65 seconds per Play Solo boot. With `rbxsim` each agent boots its own world, tests staged patches with `--overlay` without touching `src/`, and reads the results as JSON.

Measured on the author's games (timings depend on hardware):

| Task | Result |
|---|---|
| 4 concurrent runs (selftest and three games) | 17.62s total, no locks |
| Boot a 172K-line game with a staged `--overlay` | 3.10s, `src/` unchanged |
| End-to-end run of that game (intro, menu, arena) | 9.62s |
| 2-player boot of a 5,127-part game | 7.13s |

## Requirements

- Lune 0.10.4
- Python 3 with `Pillow` 10 or later and `numpy` for rendering; `ffmpeg` for MP4
- `luau-lsp`, only for `gate --analyze`

## Quick start

`bin/rbxsim.cmd` runs the CLI from any directory (put it on `PATH`). Elsewhere: `lune run src/cli.luau -- <command>`.
Relative project and overlay paths resolve from your working directory, including `.` and `..`. From a game directory, run `rbxsim gate . --overlay ../staged --analyze`.

```sh
rbxsim selftest
rbxsim proto MyIdea --template arena                  # basic | arena | tycoon
rbxsim serve MyIdea --players 2                       # hot-reloading browser inspector
rbxsim gate MyIdea --analyze --capture-dir _preview   # pre-Studio quality gate
rbxsim inspect MyIdea --act "clickText:Buy; wait:0.5" --json
rbxsim diff MyIdea --overlay staged --capture-dir _preview
rbxsim fuzz MyIdea --exploit-remotes --seed 1
rbxsim gate MyIdea --write-baseline MyIdea/.rbxsim/baseline.json   # record known issues once
rbxsim gate MyIdea --overlay ../staged --analyze --strict --baseline boot --fuzz-remotes --diff-overlay --json
```

## Architecture

| Path | Contents |
|---|---|
| [`src/cli.luau`](src/cli.luau) | Entry: supervisor process, version, search for the rbxsim folder |
| [`src/cliMain.luau`](src/cliMain.luau) | Command parsing, `gate`, rendering hand-off; loaded only by the process that does the work |
| [`src/core/`](src/core/) | Datatypes, deterministic scheduler, signals, Instance model, class defaults |
| [`src/engine/`](src/engine/) | Rojo/model loader with sandboxed overlays, services, physics, tweens, GUI layout, replication, `SimWorld`, prototype templates, agent tools |
| [`src/visual/`](src/visual/) | Frame snapshots and the HTTP server behind `serve` |
| [`src/studio/`](src/studio/) | Read-only Studio Play Solo geometry visual overlay (`GeomOverlay.luau`) and `studioctl` fallback runner (`studio_geom_check.py`) |
| [`renderer/render.py`](renderer/render.py) | Pillow + NumPy software renderer (PNG, contact sheet, `--viewport-sheet`, `--highlight-geom`, MP4, pixel diff, `--flicker-diff`) |
| [`viewer/index.html`](viewer/index.html) | Zero-build browser inspector |
| [`scenarios/`](scenarios/) | Example end-to-end scripts for specific games |
| [`tests/`](tests/) | Spec suite, renderer z-buffer check and lighting check (`test_lighting_fx.py`) |

## What it does

- The server and clients replicate state and log remote traffic. The simulator includes DataStore, MemoryStore, asset and marketplace services, `Humanoid`, `PivotTo`, welds, motors, and a built-in `PlayerModule` stub.
- **Event order and replication follow recordings from Roblox Studio** (`tests/studio/`: the scripts that ran there and what they printed). What this means for game code:
  - The newest listener of an event runs first.
  - While an object's `ChildAdded`, `ChildRemoved`, `AncestryChanged` or `DescendantAdded` listeners run, that object cannot be moved or destroyed: Roblox warns and leaves it where it is. Use `task.defer`. Its parent can be moved.
  - `WaitForChild` returns after the code that parented (or renamed) the child has finished.
  - A new model reaches a client parent first: in `ChildAdded` and `CharacterAdded` it has no children yet and `PrimaryPart` is nil. Use `WaitForChild`. A `ScreenGui` arrives complete.
  - Several writes to one value in one step reach clients as one change. Changes and remotes arrive in the order they were made.
  - What a client destroyed does not come back. What the server puts away and brings back is the same object, with the server's values.
  - A respawn makes a new `Backpack` from `StarterPack` and `StarterGear`; on the server `CharacterAdded` fires before the character is in `workspace`. The first spawn does this too: tools put into the `Backpack` in `PlayerAdded` are lost.
  - `Humanoid.Died` fires in the next physics step, not inside the code that took the last health, and once per humanoid. It never fires when the model is healed, destroyed or taken out of `workspace` before that, or has no `HumanoidRootPart` or `Torso`. When the server destroys the model inside `Died`, clients do not hear `Died`.
  - Changes made to an object just before it is destroyed or taken away do not reach clients. Changes made during an `InvokeServer` call are there when it returns.
- **Tools:** `Humanoid:EquipTool()` and `UnequipTools()` from either side, equipping by parenting, `Equipped`, `Unequipped`, `Activated`, `Deactivated`, the `RightGrip` weld, `RequiresHandle`, and picking a tool up by touch. A tool with a handle needs a right arm to hold it, a disabled tool cannot be activated, and a client cannot equip or unequip for an NPC. A click or tap on the world uses the tool in hand. Not simulated: the backpack bar and its number keys, `Player:GetMouse()`.
- Supported Roblox APIs include `Terrain:FillCylinder()`, `ReadVoxels()`, and `WriteVoxels()` along with `Lighting:GetSunDirection()` and `GetMoonDirection()`. The simulator provides `GuiService.ReducedMotionEnabled`, `GuiService:IsTenFootInterface()`, `UserInputService:GetStringForKeyCode()`, and `UserInputService:GetImageForKeyCode()`. It also supports `AvatarEditorService`, `MessagingService`, and `TeleportService:ReserveServer()`.
- **Deterministic time and physics:** virtual-clock scheduler (`os.time()` and `DateTime.now()` follow it), OBB and 3D DDA raycasts, SAT overlaps, collision groups, gravity, restitution, angular velocity, legacy and constraint movers, `Motor6D` chains. `--signal-behavior deferred` queues signal listeners like `SignalBehavior.Deferred`.
- **Missing APIs are visible:** touching a real Roblox member the simulator lacks raises `[rbxsim-gap]` and is listed under `SIM GAPS` / `simGaps`; a typo raises the normal "not a valid member".
- **Animation and VFX:** `AnimationTrack` plays `KeyframeSequence`/`Pose` clips with priority and weight blending, markers and looping. A deterministic particle engine covers `ParticleEmitter`, `Trail`, `Fire`, `Smoke`, `Sparkles` and `Explosion`.
- **Scene audits:** `sim:auditAnimation(rig)` (`joint_snap`, `floor_clip`, `detached_limb`), `sim:auditMap()` (`floating_prop`, `z_fighting`, `blocked_spawn`, `loose_unanchored`), `sim:auditVfx()` (instance and particle budgets, `Highlight` warn above 31 per view, fail above 255), `sim:auditGeometry()` (exact SAT/polygon Z-fighting, clipping, duplicate, buried-dead, near-plane frustum, and 5-deg turntable checks across Server/Client Workspace and live `ViewportFrame`s in `PlayerGui` and `Workspace`, plus responsive `auditUI`/`auditDevice` viewport checks).
- The GUI supports `UDim2`, `UIScale`, list and grid layouts, clipping, and hit-testing. `sim:setViewport(width, height)` and `sim:auditUI(clientIdx, { viewport = size })` update responsive layout listeners. `PlayerGui:GetGuiObjectsAtPosition(x, y)` returns objects top-most first; `SizeConstraint`, `TextBounds`/`TextFits`, `UIGradient` and `CanvasGroup.GroupTransparency` are honoured. Audits check safe areas, `small_touch_target`, `text_overflow`, `overlapping_text`, and `occluded_interactive`.
- Input includes mouse and keyboard, touch, gamepad, and `client:setTextBox(path, value)` with focus events.
- Consoles: `client:setControllerProfile("xbox"|"ps5"|"ps4"|"switch"|"generic")` drives `GetStringForKeyCode` (PlayStation reports `ButtonCross`, `ButtonCircle`, ...) and `GetImageForKeyCode`; `setConsole(bool)` sets `IsTenFootInterface`. Gamepad1..8 are separate: `connectGamepad(n)`, `disconnectGamepad(n)`, `pressGamepad(btn, hold, n)`, `setGamepadStick("L"|"R", x, y, n)`, `setGamepadTrigger("L2"|"R2", z, n)`. Only Gamepad1 drives engine GUI navigation, which follows `NextSelection*`, `SelectionGroup` + `SelectionBehavior*=Stop`, and sinks `ButtonA` on a selected button. `HapticService` (`sim:getHapticLog()`) and `GamepadService` are stubbed.
- Mobile: touch gestures keep one `InputObject` per finger from Begin to End (`tapScreen`, `touchDrag`, `touchPinch`, `touchHold` advance simulated time). Touch mode adds a `PlayerGui.TouchGui` (thumbstick + jump) that follows `GuiService.TouchControlsEnabled`; `setTouchMoveVector(x, z)` feeds `PlayerModule:GetControls():GetMoveVector()` and walks the default avatar. `setSafeInsets(top, bottom, left, right)` and `setDevicePreset(desktop|phone_se|phone_notch|tablet|xbox_720|ps5_720|ps5_1080|switch_720)` apply `ScreenInsets` safe areas; `sim:auditDevice(1, preset)` adds the `notch_unsafe`, `thumbstick_overlap`, `tv_overscan` and `console_small_text` rules.
- Headless rendering supports Z-buffered PNG, contact sheets, H.264 MP4, and pixel diff. `renderer/render.py` and `viewer/index.html` render `SurfaceGui` content in perspective on 3D part faces.
- **Lighting in pictures:** `renderer/render.py` draws sun shadows (`GlobalShadows`, `ShadowSoftness`, `CastShadow`), `GeographicLatitude`, ambient and `ColorShift`, `ExposureCompensation`, `Atmosphere`, `Sky` sun, moon and stars, `BloomEffect`, `ColorCorrectionEffect`, `SunRaysEffect`, and Point, Spot and Surface lights. It approximates Roblox's look. Each part face gets one lamp value, so a lamp does not draw a pool of light on a large floor, and lamps cast no shadows. `Lighting.TimeOfDay` and `ClockTime` follow each other.
- **Browser viewer:** Explorer, Properties, Network, UI Audit and live `Config` Tune tabs, free camera, viewport presets, Server/Client Luau console, `Geom` (`Alt+G`) Z-fight/clip highlight mode (`?geom=1`), `Snap` button.

## CLI reference

| Command | Purpose |
|---|---|
| `proto <dir> [--template basic\|arena\|tycoon] [--port N] [--force]` | Scaffold a playable Rojo project. Refuses to overwrite without `--force`. |
| `gate <project> [--overlay DIR]... [--analyze] [--strict-analyze] [--luau-lsp PATH] [--mobile-touch] [--scenario FILE] [--act STR]... [--capture-dir DIR] [--strict-ui] [--strict-waits] [--strict-perf] [--strict] [--baseline none\|boot\|FILE] [--write-baseline FILE] [--fuzz-remotes] [--diff-overlay] [--probe-module PATH] [--isolate] [--chunk-warn-lines N] [--console] [--device-matrix] [--audit-map] [--strict-map] [--audit-vfx] [--audit-geometry] [--strict-geometry] [--geom-budget N] [--all-viewports] [--highlight-geom] [--signal-behavior immediate\|deferred] [--max-frame-instances N] [--no-smoke] [--no-studio\|--prod] [--json]` | Analyzer, 2-player boot with profiler, responsive UI and geometry audits, captures, and the one-shot agent loop (baselines, remote fuzzing, overlay diff). |
| `inspect <project> [--seconds S] [--act STR]... [--diff-act] [--filter TEXT] [--max-gui N] [--audit] [--latency MS] [--fail-datastore PAT]... [--json]` | Dump GUI rects, workspace models and bounds, players and leaderstats, remote traffic, and diagnostics. `--diff-act` reports what the `--act` script changed. |
| `diff <project> --overlay DIR... \| --against-flag "<opt> [val]"... [--seconds S] [--act STR]... [--resolutions WxH,...] [--capture-dir DIR] [--json]` | Compare the project with and without a patch or a single flag. Writes `baseline.png`, `patched.png`, `diff.png`. |
| `fuzz <project> [--seed N] [--steps N] [--exploit-remotes] [--no-churn] [--act STR]... [--allow-remote PAT]... [--deny-remote PAT]... [--remote-types all\|event\|function] [--latency MS] [--no-studio\|--prod] [--json]` | Seeded button clicks, player churn and hostile remote arguments. `--act` reaches controls behind navigation first. |
| `test <project> <scenario.luau>... [--allow-errors] [--jobs N]` | Run a deterministic scenario script, or several of them, N at a time (at most 4), with `--jobs N`. |
| `boot <project> [--players N] [--seconds S] [--profile] [--audit-resolutions WxH,...]` | Boot, advance time, fail on runtime errors. |
| `capture <project> [--png F] [--sheet F] [--mp4 F] [--view client:1] [--resolution WxH] [--overview] [--no-hud] [--highlight-geom] [--all-viewports] [--act STR]... [--map-sheet F \| --anim-sheet F \| --vfx-sheet F \| --viewport-sheet F] [--frames N] [--step S]` | Render what the game looks like. `--no-hud` hides screen GUI in client captures. `--highlight-geom` overlays coplanar Z-fights (magenta checkerboard) and `component_clip`/`turntable_clip` outlines (red/cyan). `--viewport-sheet` renders 4 turntable angles (`0/90/180/270 deg`) per populated `ViewportFrame`. `--map-sheet` defaults to `--view server` with tiles labeled `Overview`, `Top-Down`, `North`, `East`, `South`, `West`. |
| `serve <project> [--port N] [--players N] [--no-watch]` | Live inspector with hot reload. |
| `eval <project> [--dm server\|client] (--code S \| --file F)` | Evaluate Luau in one VM. |
| `selftest` | Run the spec suite. |
| `--version` | Print the CLI version and exit 0. `rbxsim gate --help` / `fuzz --help` print focused help. |

`gate --analyze` defaults to touched files with `--overlay` and all mapped Rojo `$path` roots otherwise. Set `--analyze-scope touched` without an overlay to use Git changes and untracked files. Non-project overlay scripts are counted in `skippedNonProject`. Warnings pass by default. Use `--strict-analyze` to fail on warnings and `--luau-lsp PATH` or `RBXSIM_LUAU_LSP` to pin the analyzer binary.

`gate --mobile-touch` uses touch input for audits below 900 pixels wide and for the mobile capture. `gate --console` adds Xbox 1280x720 and PS5 1920x1080 audits and captures; `gate --device-matrix` covers desktop, tablet, phone notch, phone SE and both consoles and reports them under `deviceMatrix` in `--json`. Device audits join the UI baseline like resolution audits. Captures run in desktop, overview, and mobile order and allow responsive listeners to settle before the desktop and mobile shots.

### Active-gameplay budgets

`gate` measures the window after boot, including `--scenario` and `--act`. `--max-frame-instances N` (default 500, for the busiest single VM) and `Highlight`s above 31 per view report as perf flags (fail with `--strict-perf`); above 255 the gate always fails. If `<project>/.rbxsim/smoke.luau` exists and neither `--scenario` nor `--act` is given, `gate` runs it as the gameplay scenario (`--no-smoke` skips it).

### Baseline-aware gate

Record the issues you already know about once, then let `--strict-ui` / `--strict-waits` / `--strict-geometry` fail only on new ones:

```sh
rbxsim gate . --audit-geometry --write-baseline .rbxsim/baseline.json   # records ui[], waits[], and optional geom[]
rbxsim gate . --strict --strict-geometry --overlay ../staged            # fails only on new UI/wait/geometry errors (and budget truncation)
```

`.rbxsim/baseline.json` is picked up automatically when no `--baseline` is given; `--baseline none` disables tracking and `--baseline boot` audits the unpatched project in the same run (requires `--overlay`, otherwise exit 2). Baselines are `version: 1` JSON; fingerprints carry resolution, kind and instance path (or target, kind, sorted pair and optional resolution for `geom`) with no pixels, so a 1px layout drift stays "known". Older baselines without `geom` stay compatible and treat geometry issues as new until re-written with `--audit-geometry`. A bad version fails cleanly with exit 1.

### One-shot agent gate

One command runs the whole pre-Studio loop and exits 1 if anything fails:

```sh
rbxsim gate . --overlay ../staged --analyze --strict --baseline boot \
  --fuzz-remotes --seed 1 --diff-overlay --probe-module src/shared/Net.luau --json
```

| Flag | Effect |
|---|---|
| `--strict` | Shorthand for `--strict-ui --strict-waits` |
| `--strict-perf` | Fails on `--max-avg-step-ms` / `--max-frame-descendants` (default 20 calls in one frame) breaches (`PERF WARN` prints either way) |
| `--fuzz-remotes [--fuzz-steps N] [--seed N]` | Exploit-fuzz remotes after boot; `--allow-remote` / `--deny-remote` / `--remote-types` narrow the set |
| `--diff-overlay` | Diff this boot against the unpatched baseline (needs `--overlay`) |
| `--probe-module PATH` | Require one module in a fresh VM (`{ ok, error, elapsedMs }`); exits alone, or runs as an additive pre-check when combined with other gate flags |
| `--isolate` | Re-run the gate in a child Lune process with a breadcrumb file so a native crash reports its phase |
| `--chunk-warn-lines N` / `--chunk-warn-kb N` | Report `chunkWarnings` for large scripts without failing |
| `--no-studio` / `--prod` | `RunService:IsStudio()` is false, so dev-only handlers are skipped |

`inspect --json` includes `screenGuis` with enabled state and visible counts, `surfaceGuis` with adornment and visible text, and `diagnostics.hangingWaits` with parent, child name, timing, and VM fields. Add `--audit` for `uiAudit.total` and `uiAudit.issues`, `--filter` to narrow GUI, remotes, errors and waits together, and `--diff-act` to report `changed.leaderstats`, `changed.remotesFired`, GUI text/added/removed and new errors after the `--act` script.

`diff --against-flag "<opt> [val]"` runs the baseline without that flag and the patched run with it, so one flag (e.g. `--fail-datastore ".*"`) can be diffed without an overlay. `--act` is symmetric: both runs execute it, so state changes alone are never reported as regressions. Plain mode prints the failing error text, not just a count.

`fuzz --act` reaches controls behind a navigation step. `--allow-remote` / `--deny-remote` take glob patterns and `--remote-types all|event|function` filters by class. Crashes are deduped by `(kind, target)` with every payload kept in `allCrashes`, delayed errors are drained after the last step (so `--latency` is honoured), plain output prints the remote path plus a `repro:` line, and a run that tested nothing prints a `WARN` and sets `didNothing`.

**Exit codes.** `gate` exits 1 on analyze errors, a failed scenario or `--act` step, runtime errors, new UI issues under `--strict-ui`, new hanging waits under `--strict-waits`, perf breaches under `--strict-perf`, diff regressions under `--diff-overlay`, fuzz crashes under `--fuzz-remotes`, or an `--isolate` crash; performance budgets and hanging `WaitForChild` counts only report without the matching `--strict-*` flag. `inspect` exits 1 when an `--act` step or assertion fails. `diff` exits 1 when the patch introduces errors or UI issues. `fuzz` exits 1 when a remote handler or button crashes. Unknown commands and options exit 2, and `gate --baseline boot` / `--diff-overlay` without `--overlay` exit 2; a missing `--overlay` directory, a missing baseline file, or a bad baseline version exits 1.

`gate` also exits 1 when nothing was really tested: no script ran, a mapped `.luau` file does not compile even if nobody requires it (`syntaxErrors`), an overlay maps no file into the project, a scenario is empty or never resumes, or the run takes longer than `--timeout S` (default 600 seconds of real time, 3600 for `capture`, `0` = never). A mistyped number, an extra argument and an option the command does not read exit 2.

## Custom meshes

`.obj` (+`.mtl`), `.glb` and `.gltf` files in a Rojo project load as `MeshPart`s, and a local `MeshId`, a `rbxsim_mesh` attribute or an `EditableMesh` draws as real triangles in pictures and ViewportFrames. Real Rojo ignores mesh files, and Roblox cannot load a local `MeshId`, so upload the mesh for the game itself.

```
rbxsim import-mesh sword.blend --out assets/sword.model.json --anchored
blender --background --factory-startup --python tools/make_demo_blender_model.py -- out/
```

Textures are not drawn: colour comes from the material or vertex colours. A mesh made with `EditableMesh` on the server shows as a box in client views, so build it in a client script to see it there. Tests: `python tests/test_mesh_loader.py`.

## `--act` DSL

`--act "<token>; <token>; ..."` works on `inspect`, `gate`, `capture`, `diff`, and `fuzz`, and can be repeated. Tokens run in order. `eval` and `assert` step the simulation until their code returns, at most 10 simulated seconds. The gate stops right after the last token, so end with `wait:1` to catch a delayed error. Escape a literal semicolon with `\;`, as in `--act "eval:local a=1\; return a"`. A pair of backslashes before a separator leaves one literal backslash and starts the next action.

| Token | Effect |
|---|---|
| `wait:S`, `step:N` | Advance S seconds or N frames |
| `clickGui:path`, `clickText:substring` | Click a GUI object by path or text |
| `hideGui:nameOrPath`, `showGui:nameOrPath` | Toggle a `ScreenGui` by name, path, or case-insensitive substring |
| `setText:path=value`, `prompt:nameOrPath` | Set a text box or trigger a proximity prompt |
| `click:x,y`, `tap:x,y` | Click or touch a screen point |
| `key:K`, `keyDown:K`, `keyUp:K` | Keyboard |
| `gamepad:K[:hold[:pad]]` | Gamepad button (`pad` 1-8) |
| `stick:L\|R:x,y[:pad]`, `trigger:L2\|R2:z[:pad]`, `padConnect[:N]`, `padDisconnect[:N]` | Analog sticks, triggers and pad hot-plug |
| `controller:xbox\|ps5\|ps4\|switch\|generic`, `device:<preset>`, `auditDevice[:preset]` | Controller glyphs, device preset, touch/console audit |
| `touchDrag:x1,y1,x2,y2[:dur]`, `touchPinch:cx,cy,s1,s2[:dur]`, `touchHold:x,y[:dur]`, `touchMove:x,z` | Touch gestures and thumbstick move vector |
| `mode:desktop\|touch\|gamepad`, `viewport:WxH` | Change input mode or screen size |
| `addPlayer[:Name]`, `removePlayer:NameOrIndex` | Player churn |
| `eval:luau`, `evalServer:luau` | Run code on the client or server |
| `assert:expr`, `assertClient:expr` | Fail the run unless the server or client expression is truthy |
| `auditMap`, `auditVfx`, `auditGeometry[:viewports]`, `auditAnim:rigPath[:frames]` | Run a scene audit and return its issues |
| `camera:px,py,pz:lx,ly,lz[:fov]`, `camera:overview`, `camera:clear` | Aim, frame the scene, or clear the camera override |
| `audit`, `audit:WxH` | Return issue count and details at the current or requested viewport |
| `fireRemote:nameOrPath[:jsonArgs]` | Fire a simulated remote event. A JSON array supplies positional arguments and any other JSON value is one argument |
| `snap:png` | Save a screenshot and create missing parent directories |

```sh
rbxsim inspect MyGame --act "clickText:Buy; wait:0.5; assert:workspace:GetAttribute('Bought') == true"
```

## Fault injection

| Flag | Effect |
|---|---|
| `--latency <ms>` | Delay replication and remotes between server and clients |
| `--epoch <seconds>` | Start `os.time()` at this Unix time. A failed run prints the one it used (`meta.epoch` in JSON): pass it back, with the same `--seed`, to repeat the run |
| `--fail-assets <pattern>` | Fail matching asset requests (simulated 403); listed under failed assets |
| `--fail-datastore <pattern>` | Make calls on matching DataStores error; unguarded code fails the run, `pcall` handles it |

## Testing

```sh
lune run tests/run_parallel.luau 6    # everything in 6 processes (about a minute on a free machine)
rbxsim selftest                       # the same tests one by one (several minutes)
RBXSIM_TIER=fast rbxsim selftest      # about 10s inner loop: skips CLI subprocess and renderer tests
RBXSIM_SPEC=agent_tools rbxsim selftest   # subset: core, engine, multiplayer, gui_and_visual, agent_tools
RBXSIM_TEST=Highlight rbxsim selftest     # tests whose name contains the text
```

A filter that matches no test fails, and each run ends with the eight slowest tests.

## Releasing to the global `rbxsim` command

The `rbxsim` on `PATH` runs a copy in `%USERPROFILE%\.local\rbxsim-stable`, so edits here do not affect other agents until you promote them:

```powershell
powershell -ExecutionPolicy Bypass -File sync-stable.ps1
```

It refuses uncommitted changes (`-AllowDirty` overrides), runs the full suite in parallel shards, copies the repo to `rbxsim-stable.new` and swaps it in with two folder renames, so an interrupted or second run never leaves a half-updated copy. The build it replaced stays in `rbxsim-stable.old` for a rollback. Then it checks the `rbxsim.cmd` shim and reports whether the installed skill matches `SKILL.md`. `-SkipTests` skips the suite.

When a game needs a Roblox API that is missing, add it here (`src/core` or `src/engine/Services.luau`), never by patching the game.

## The Studio boundary

`rbxsim` is for logic, replication, remote contracts, fault handling, profiling, GUI layout and blockout or camera checks. It does **not** run Roblox's engine: `EditableMesh`, `SurfaceAppearance`, uploaded textures, Lighting and post-processing, VFX appearance and native ragdoll physics still need a final pass in Roblox Studio. A passing gate is not a live Studio verification.
