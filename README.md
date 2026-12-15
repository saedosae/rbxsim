# rbxsim

**Studio-free Roblox simulator, headless renderer and live inspector, built so many AI agents can develop the same game in parallel.**

`rbxsim` runs real Rojo projects (`default.project.json`, `.rbxm`/`.rbxmx`, `.rbxl`/`.rbxlx`) on [Lune](https://lune-org.github.io/docs) with one Server VM and N Client VMs, deterministic virtual time, 3D physics and raycasts, 2D GUI layout and hit-testing, and 34 Roblox services. It never opens Roblox Studio.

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

```sh
rbxsim selftest
rbxsim proto MyIdea --template arena                  # basic | arena | tycoon
rbxsim serve MyIdea --players 2                       # hot-reloading browser inspector
rbxsim gate MyIdea --analyze --capture-dir _preview   # pre-Studio quality gate
rbxsim inspect MyIdea --act "clickText:Buy; wait:0.5" --json
rbxsim diff MyIdea --overlay staged --capture-dir _preview
rbxsim fuzz MyIdea --exploit-remotes --seed 1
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

- **Simulation:** Server plus N Clients with replication and a remote traffic log; DataStore, MemoryStore, asset and marketplace services; `Humanoid`, `PivotTo`, welds and motors.
- **Deterministic time and physics:** virtual-clock scheduler, OBB and 3D DDA raycasts, SAT overlaps, collision groups, gravity.
- **GUI:** `UDim2`, `UIScale`, list and grid layouts, clipping, hit-testing, safe-area audit across desktop and phone viewports.
- **Input:** mouse and keyboard, touch and gamepad.
- **Rendering:** Z-buffered headless PNG, contact sheet and H.264 MP4, plus pixel diff.
- **Browser viewer:** Explorer, Properties, Network, UI Audit and live `Config` Tune tabs, free camera, viewport presets, Server/Client Luau console, `Snap` button.

## CLI reference

| Command | Purpose |
|---|---|
| `proto <dir> [--template basic\|arena\|tycoon] [--port N] [--force]` | Scaffold a playable Rojo project. Refuses to overwrite without `--force`. |
| `gate <project> [--overlay DIR]... [--analyze] [--scenario FILE] [--act STR]... [--capture-dir DIR] [--strict-ui] [--json]` | Analyzer, 2-player boot with profiler, UI audit, screenshots. |
| `inspect <project> [--seconds S] [--act STR]... [--filter TEXT] [--max-gui N] [--json]` | Dump GUI rects, workspace models and bounds, players and leaderstats, remote traffic, diagnostics. |
| `diff <project> --overlay DIR... [--seconds S] [--capture-dir DIR] [--json]` | Compare the project with and without a patch. Writes `baseline.png`, `patched.png`, `diff.png`. |
| `fuzz <project> [--seed N] [--steps N] [--exploit-remotes] [--no-churn] [--json]` | Seeded button clicks, player churn and hostile remote arguments. |
| `test <project> <scenario.luau> [--allow-errors]` | Run a deterministic scenario script. |
| `boot <project> [--players N] [--seconds S] [--profile] [--audit-resolutions WxH,...]` | Boot, advance time, fail on runtime errors. |
| `capture <project> [--png F] [--sheet F] [--mp4 F] [--view client:1] [--resolution WxH] [--overview] [--act STR]...` | Render what the game looks like. |
| `serve <project> [--port N] [--players N] [--no-watch]` | Live inspector with hot reload. |
| `eval <project> [--dm server\|client] (--code S \| --file F)` | Evaluate Luau in one VM. |
| `selftest` | Run the spec suite. |

`gate --analyze` checks only patched or git-touched files when `--overlay` is given; use `--analyze-scope all` for the whole `src/`.

**Exit codes.** `gate` exits 1 on analyze errors, a failed scenario or `--act` step, runtime errors, or UI issues under `--strict-ui`; performance budgets and hanging `WaitForChild` counts are reported only. `inspect` exits 1 when an `--act` step or assertion fails. `diff` exits 1 when the patch introduces errors or UI issues. `fuzz` exits 1 when a remote handler or button crashes. Unknown commands and options exit 2.

## `--act` DSL

`--act "<token>; <token>; ..."` works on `inspect`, `gate` and `capture`, and can be repeated. Tokens run in order.

| Token | Effect |
|---|---|
| `wait:S`, `step:N` | Advance S seconds or N frames |
| `clickGui:path`, `clickText:substring` | Click a GUI object by path or text |
| `click:x,y`, `tap:x,y` | Click or touch a screen point |
| `key:K`, `keyDown:K`, `keyUp:K` | Keyboard |
| `gamepad:K` | Gamepad button |
| `mode:desktop\|touch\|gamepad`, `viewport:WxH` | Change input mode or screen size |
| `addPlayer[:Name]`, `removePlayer:NameOrIndex` | Player churn |
| `eval:luau`, `evalServer:luau` | Run code on the client or server |
| `assert:expr`, `assertClient:expr` | Fail the run unless the server or client expression is truthy |
| `snap:png` | Save a screenshot |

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
rbxsim selftest                       # 88 specs, including the renderer z-buffer regression
RBXSIM_SPEC=agent_tools rbxsim selftest   # subset: core, engine, multiplayer, gui_and_visual, agent_tools
```

When a game needs a Roblox API that is missing, add it here (`src/core` or `src/engine/Services.luau`), never by patching the game.

## The Studio boundary

`rbxsim` is for logic, replication, remote contracts, fault handling, profiling, GUI layout and blockout or camera checks. It does **not** run Roblox's engine: `EditableMesh`, `SurfaceAppearance`, uploaded textures, Lighting and post-processing, VFX appearance and native ragdoll physics still need a final pass in Roblox Studio. A passing gate is not a live Studio verification.
