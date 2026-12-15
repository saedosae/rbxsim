---
name: rbxsim
description: Studio-free parallel Roblox testing, --overlay patch verification, profiling, UI safe-rail audits, headless PNG/MP4 capture, and live web inspection.
---

# rbxsim Skill

Use `rbxsim` (`C:\Users\pwen\.local\bin\rbxsim.cmd`, or `lune run C:\Users\pwen\Documents\development\roblox\rbxsim\src\cli.luau -- ...`) whenever testing Roblox game features, multiplayer flows, staged patches, startup/per-frame profiling, asset 403 resilience, or UI layouts in parallel **without** locking Roblox Studio (`studioctl`).

## CLI Commands

- `rbxsim selftest` — Run all 67 unit & integration checks (`tests/run_all.luau`).
- `rbxsim boot <project> [flags]` — Boot Server + N Clients (`--players N`), advance `--seconds S` at `--fps N`, and fail on runtime errors (`--json` for machine-readable output).
  - `--overlay <dir>` *(repeatable)*: virtually override or add files (e.g. `client/MyFeature.luau`, `src/shared/Config.luau`) **in memory** over a read-only game folder. Original files on disk are untouched, so multiple threads test diffs concurrently with zero `src/` lock contention.
  - `--profile`: print `bootWallMs`, `avgStepMs`, `maxStepMs`, `instancesCreated`, `getDescendants`, `maxFrameGetDescendants`, `raycasts`, `assetCalls`, and `startConnections` vs `endConnections`.
  - `--fail-assets <pattern>` *(repeatable)*: simulate `AssetDelivery403InvalidPermission` for matching `rbxassetid://` loads and print failed asset audit counts.
  - `--audit-resolutions 1280x720,844x390`: run 2D GUI layout & bottom safe-rail checks across desktop & mobile resolutions.
- `rbxsim test <project> <scenario.luau> [flags]` — Run a deterministic scenario script. Scenarios receive `ctx = { SimWorld, projectPath, rbxsimRoot, args, sim, boot, capture, render }`.
- `rbxsim capture <project> [flags]` — Render PNG (`--png` / `--out`), multi-frame contact sheet (`--sheet`, `--cols`), or H.264 MP4 (`--mp4`, `--fps`) via `renderer/render.py` + `ffmpeg`. Add `--debug-ui` to draw bounding boxes over GUI controls.
- `rbxsim serve <project> [--port 0] [--players N]` — Launch the live zero-build browser inspector & interactive Luau console (`viewer/index.html`) on an ephemeral port.
- `rbxsim eval <project> [--dm server|client] (--code "..." | -f file.luau) [--seconds S]` — Boot, advance `S` seconds, evaluate Luau inside the selected VM, and print the result.

## Scenario Authoring Helpers

Inside `scenario.luau` (`local ctx = ...; local sim = ctx.sim`):
- `sim:advance(seconds, fps?)` / `sim:stepFrames(n, fps?)` / `sim:step(dt?)`
- `sim:addPlayer(name?, userId?)`, `sim:removePlayer(nameOrPlayer)`, `sim:getClient(1)`, `sim:getServer()`
- `client:clickGui(nameOrPath)`, `client:clickText(substring)`, `client:clickScreen(x, y)`, `client:pressKey(keyCode, holdSec?)`, `client:fireRemote(remote, ...)`, `client:eval(code)`, `sim:evalServer(code)`
- `sim:setCamera(pos, lookAt, fov?)` / `sim:clearCameraOverride()` — inspect any 3D angle cleanly across multi-angle contact sheets
- `sim:auditUI(clientIdx?, { viewport = Vector2.new(844, 390) })` — detect off-screen buttons, degenerate sizes, and sibling overlaps
- `sim:setAssetFault(pattern, errMsg)`, `sim:getAssetLog()`, `sim:getProfile()`, `sim:getHangingWaits()`, `sim:assertNoErrors()`

## Extending `rbxsim` for New Roblox APIs

When a game calls a Roblox property, signal, or service method that `rbxsim` does not yet implement:
1. **Never hack the game's `src/`.** Add the missing API in `rbxsim` instead:
   - Missing class property/default -> `src/core/Types.luau`
   - Missing Instance signal -> `events` table in `src/core/Instance.luau`
   - Missing Instance method -> `Methods:<Name>` in `src/core/Instance.luau`
   - Missing Service method/property -> `src/engine/Services.luau`
2. Re-run `rbxsim selftest` and your game scenario after updating `rbxsim`.

## When Studio (`studioctl`) Is Still Needed

Use `rbxsim` first for fast parallel testing; reserve `studioctl` for final visual checks that depend on Roblox's native renderer (`EditableMesh`, `SurfaceAppearance`, uploaded asset appearance, Lighting post-processing, and native Roblox ragdoll physics).
