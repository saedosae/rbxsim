# rbxsim

**Studio-free Roblox simulator, headless renderer and live inspector, built so many AI agents can develop the same game in parallel.**

`rbxsim` runs real Rojo projects (`default.project.json`, `.rbxm`/`.rbxmx`, `.rbxl`/`.rbxlx`) on [Lune](https://lune-org.github.io/docs) with one Server VM and N Client VMs, deterministic virtual time, 3D physics and raycasts, 2D GUI layout and hit-testing, and 39 Roblox services. It never opens Roblox Studio.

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
- Python 3 with `Pillow` and `numpy` for rendering; `ffmpeg` for MP4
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
| [`src/cli.luau`](src/cli.luau) | Command parsing, `gate`, rendering hand-off |
| [`src/core/`](src/core/) | Datatypes, deterministic scheduler, signals, Instance model, class defaults |
| [`src/engine/`](src/engine/) | Rojo/model loader with sandboxed overlays, services, physics, tweens, GUI layout, replication, `SimWorld`, prototype templates, agent tools |
| [`src/visual/`](src/visual/) | Frame snapshots and the HTTP server behind `serve` |
| [`renderer/render.py`](renderer/render.py) | Pillow + NumPy software renderer (PNG, contact sheet, MP4, pixel diff) |
| [`viewer/index.html`](viewer/index.html) | Zero-build browser inspector |
| [`scenarios/`](scenarios/) | Example end-to-end scripts for specific games |
| [`tests/`](tests/) | Spec suite and renderer z-buffer check |

## What it does

- The server and clients replicate state and log remote traffic. The simulator includes DataStore, MemoryStore, asset and marketplace services, `Humanoid`, `PivotTo`, welds, motors, and a built-in `PlayerModule` stub.
- Supported Roblox APIs include `Terrain:FillCylinder()`, `ReadVoxels()`, and `WriteVoxels()` along with `Lighting:GetSunDirection()` and `GetMoonDirection()`. The simulator provides `GuiService.ReducedMotionEnabled`, `GuiService:IsTenFootInterface()`, `UserInputService:GetStringForKeyCode()`, and `UserInputService:GetImageForKeyCode()`. It also supports `AvatarEditorService`, `MessagingService`, and `TeleportService:ReserveServer()`.
- **Deterministic time and physics:** virtual-clock scheduler, OBB and 3D DDA raycasts, SAT overlaps, collision groups, gravity.
- The GUI supports `UDim2`, `UIScale`, list and grid layouts, clipping, and hit-testing. `sim:setViewport(width, height)` and `sim:auditUI(clientIdx, { viewport = size })` update responsive layout listeners. Audits check safe areas, `small_touch_target`, `text_overflow`, `overlapping_text`, and `occluded_interactive`.
- Input includes mouse and keyboard, touch, gamepad, and `client:setTextBox(path, value)` with focus events.
- Headless rendering supports Z-buffered PNG, contact sheets, H.264 MP4, and pixel diff. `renderer/render.py` and `viewer/index.html` render `SurfaceGui` content in perspective on 3D part faces.
- **Browser viewer:** Explorer, Properties, Network, UI Audit and live `Config` Tune tabs, free camera, viewport presets, Server/Client Luau console, `Snap` button.

## CLI reference

| Command | Purpose |
|---|---|
| `proto <dir> [--template basic\|arena\|tycoon] [--port N] [--force]` | Scaffold a playable Rojo project. Refuses to overwrite without `--force`. |
| `gate <project> [--overlay DIR]... [--analyze] [--strict-analyze] [--luau-lsp PATH] [--mobile-touch] [--scenario FILE] [--act STR]... [--capture-dir DIR] [--strict-ui] [--strict-waits] [--strict-perf] [--strict] [--baseline none\|boot\|FILE] [--write-baseline FILE] [--fuzz-remotes] [--diff-overlay] [--probe-module PATH] [--isolate] [--chunk-warn-lines N] [--no-studio\|--prod] [--json]` | Analyzer, 2-player boot with profiler, responsive UI audits, captures, and the one-shot agent loop (baselines, remote fuzzing, overlay diff). |
| `inspect <project> [--seconds S] [--act STR]... [--diff-act] [--filter TEXT] [--max-gui N] [--audit] [--latency MS] [--fail-datastore PAT]... [--json]` | Dump GUI rects, workspace models and bounds, players and leaderstats, remote traffic, and diagnostics. `--diff-act` reports what the `--act` script changed. |
| `diff <project> --overlay DIR... \| --against-flag "<opt> [val]"... [--seconds S] [--act STR]... [--resolutions WxH,...] [--capture-dir DIR] [--json]` | Compare the project with and without a patch or a single flag. Writes `baseline.png`, `patched.png`, `diff.png`. |
| `fuzz <project> [--seed N] [--steps N] [--exploit-remotes] [--no-churn] [--act STR]... [--allow-remote PAT]... [--deny-remote PAT]... [--remote-types all\|event\|function] [--latency MS] [--no-studio\|--prod] [--json]` | Seeded button clicks, player churn and hostile remote arguments. `--act` reaches controls behind navigation first. |
| `test <project> <scenario.luau> [--allow-errors]` | Run a deterministic scenario script. |
| `boot <project> [--players N] [--seconds S] [--profile] [--audit-resolutions WxH,...]` | Boot, advance time, fail on runtime errors. |
| `capture <project> [--png F] [--sheet F] [--mp4 F] [--view client:1] [--resolution WxH] [--overview] [--act STR]...` | Render what the game looks like. |
| `serve <project> [--port N] [--players N] [--no-watch]` | Live inspector with hot reload. |
| `eval <project> [--dm server\|client] (--code S \| --file F)` | Evaluate Luau in one VM. |
| `selftest` | Run the spec suite. |
| `--version` | Print the CLI version and exit 0. `rbxsim gate --help` / `fuzz --help` print focused help. |

`gate --analyze` defaults to touched files with `--overlay` and all mapped Rojo `$path` roots otherwise. Set `--analyze-scope touched` without an overlay to use Git changes and untracked files. Non-project overlay scripts are counted in `skippedNonProject`. Warnings pass by default. Use `--strict-analyze` to fail on warnings and `--luau-lsp PATH` or `RBXSIM_LUAU_LSP` to pin the analyzer binary.

`gate --mobile-touch` uses touch input for audits below 900 pixels wide and for the mobile capture. Captures run in desktop, overview, and mobile order and allow responsive listeners to settle before the desktop and mobile shots.

### Baseline-aware gate

Record the issues you already know about once, then let `--strict-ui` / `--strict-waits` fail only on new ones:

```sh
rbxsim gate . --write-baseline .rbxsim/baseline.json   # records ui[] and waits[] (suppresses strict UI/wait failures only)
rbxsim gate . --strict --overlay ../staged             # fails only on new UI issues / waits
```

`.rbxsim/baseline.json` is picked up automatically when no `--baseline` is given; `--baseline none` disables tracking and `--baseline boot` audits the unpatched project in the same run (requires `--overlay`, otherwise exit 2). Baselines are `version: 1` JSON; fingerprints carry resolution, kind and instance path but no pixels, so a 1px layout drift stays "known". A bad version fails cleanly with exit 1.

### One-shot agent gate

One command runs the whole pre-Studio loop and exits 1 if anything fails:

```sh
rbxsim gate . --overlay ../staged --analyze --strict --baseline boot \
  --fuzz-remotes --seed 1 --diff-overlay --probe-module src/shared/Net.luau --json
```

| Flag | Effect |
|---|---|
| `--strict` | Shorthand for `--strict-ui --strict-waits` |
| `--strict-perf` | Fails on `--max-avg-step-ms` / `--max-frame-descendants` breaches (`PERF WARN` prints either way) |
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

## `--act` DSL

`--act "<token>; <token>; ..."` works on `inspect`, `gate`, `capture`, `diff`, and `fuzz`, and can be repeated. Tokens run in order. Escape a literal semicolon with `\;`, as in `--act "eval:local a=1\; return a"`. A pair of backslashes before a separator leaves one literal backslash and starts the next action.

| Token | Effect |
|---|---|
| `wait:S`, `step:N` | Advance S seconds or N frames |
| `clickGui:path`, `clickText:substring` | Click a GUI object by path or text |
| `hideGui:nameOrPath`, `showGui:nameOrPath` | Toggle a `ScreenGui` by name, path, or case-insensitive substring |
| `setText:path=value`, `prompt:nameOrPath` | Set a text box or trigger a proximity prompt |
| `click:x,y`, `tap:x,y` | Click or touch a screen point |
| `key:K`, `keyDown:K`, `keyUp:K` | Keyboard |
| `gamepad:K` | Gamepad button |
| `mode:desktop\|touch\|gamepad`, `viewport:WxH` | Change input mode or screen size |
| `addPlayer[:Name]`, `removePlayer:NameOrIndex` | Player churn |
| `eval:luau`, `evalServer:luau` | Run code on the client or server |
| `assert:expr`, `assertClient:expr` | Fail the run unless the server or client expression is truthy |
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
| `--fail-assets <pattern>` | Fail matching asset requests (simulated 403); listed under failed assets |
| `--fail-datastore <pattern>` | Make calls on matching DataStores error; unguarded code fails the run, `pcall` handles it |

## Testing

```sh
rbxsim selftest                       # Includes the renderer z-buffer regression
RBXSIM_SPEC=agent_tools rbxsim selftest   # subset: core, engine, multiplayer, gui_and_visual, agent_tools
```

When a game needs a Roblox API that is missing, add it here (`src/core` or `src/engine/Services.luau`), never by patching the game.

## The Studio boundary

`rbxsim` is for logic, replication, remote contracts, fault handling, profiling, GUI layout and blockout or camera checks. It does **not** run Roblox's engine: `EditableMesh`, `SurfaceAppearance`, uploaded textures, Lighting and post-processing, VFX appearance and native ragdoll physics still need a final pass in Roblox Studio. A passing gate is not a live Studio verification.
