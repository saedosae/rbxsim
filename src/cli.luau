--!nonstrict
-- rbxsim CLI. Run via bin/rbxsim.cmd (any working directory) or `lune run src/cli.luau -- <command> ...`.
--
-- SimWorld API used (src/engine/SimWorld.luau):
--   SimWorld.boot(projectPath, { players, overlays, failAssets, viewport, ... })  sim:step(dt)  sim:destroy()
--   sim:getProfile() / getErrors() / getLogs() / getAssetLog() / auditUI(idx, { viewport })
--   sim:evalServer(code) / sim.clients[i]:eval(code)   sim.scheduler   sim.projectName
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local Datatypes = require("./core/Datatypes")
local serde = require("@lune/serde")
local task = require("@lune/task")

local Vector2 = Datatypes.Vector2

---------------------------------------------------------------------------
-- Root discovery
---------------------------------------------------------------------------

local function normalize(path: string): string
	local p = string.gsub(path, "\\", "/")
	return p
end

local function toAbsolute(path: string): string
	path = normalize(path)
	if path:sub(1, 1) ~= "/" and not path:match("^%a:/") then
		path = normalize(process.cwd) .. "/" .. path
	end
	return require("./engine/ProjectLoader").normalize(path)
end

local function isRoot(dir: string?): boolean
	return dir ~= nil and dir ~= "" and fs.isFile(normalize(dir) .. "/src/cli.luau")
end

local function findRoot(): string
	local env = process.env.RBXSIM_ROOT
	if isRoot(env) then
		return normalize(env)
	end
	local source = normalize(debug.info(1, "s") or "")
	local dir = string.match(source, "^(.*)/[^/]*$")
	if dir then
		local candidate = string.match(dir, "^(.*)/[^/]*$") -- strip trailing /src
		if isRoot(candidate) then
			return candidate
		end
	end
	local cwd = normalize(process.cwd)
	for _, c in { cwd, cwd .. "/rbxsim", cwd .. "/.." } do
		local trimmed = string.gsub(c, "/$", "")
		if isRoot(trimmed) then
			return trimmed
		end
	end
	error("rbxsim: cannot locate rbxsim root (set RBXSIM_ROOT)")
end

local rbxsimRoot = findRoot()

---------------------------------------------------------------------------
-- Argument parsing
---------------------------------------------------------------------------

local REPEATABLE = { overlay = true, ["fail-assets"] = true, ["fail-datastore"] = true, act = true }
local BOOLEAN = {
	profile = true,
	json = true,
	["debug-ui"] = true,
	help = true,
	["allow-errors"] = true,
	analyze = true,
	audit = true,
	["strict-analyze"] = true,
	["mobile-touch"] = true,
	["strict-ui"] = true,
	watch = true,
	["no-watch"] = true,
	force = true,
	["no-telemetry"] = true,
	overview = true,
	["exploit-remotes"] = true,
	["no-churn"] = true,
}
local VALUE_OPTS = {
	players = true,
	fps = true,
	seconds = true,
	resolution = true,
	view = true,
	port = true,
	template = true,
	code = true,
	dm = true,
	file = true,
	out = true,
	png = true,
	sheet = true,
	cols = true,
	mp4 = true,
	script = true,
	scenario = true,
	resolutions = true,
	["capture-dir"] = true,
	["analyze-scope"] = true,
	["analyze-max"] = true,
	["luau-lsp"] = true,
	["max-frame-descendants"] = true,
	["max-avg-step-ms"] = true,
	["audit-resolutions"] = true,
	overlay = true,
	["fail-assets"] = true,
	["fail-datastore"] = true,
	act = true,
	latency = true,
	filter = true,
	steps = true,
	seed = true,
	["max-gui"] = true,
}
local SHORT = { h = "help", f = "file" }

local function parseArgs(argv: { string })
	local parsed = { positional = {}, opts = {}, lists = {} }
	local i = 1
	if argv[1] == "--" then
		i = 2
	end
	while i <= #argv do
		local arg = argv[i]
		local name = string.match(arg, "^%-%-([%w%-]+)$")
		if not name then
			local short = string.match(arg, "^%-(%a)$")
			if short then
				name = SHORT[short] or short
			end
		end
		if name then
			if BOOLEAN[name] then
				parsed.opts[name] = true
			elseif VALUE_OPTS[name] then
				i += 1
				local value = argv[i]
				if value == nil then
					error("option --" .. name .. " expects a value")
				end
				if REPEATABLE[name] then
					parsed.lists[name] = parsed.lists[name] or {}
					table.insert(parsed.lists[name], value)
				else
					parsed.opts[name] = value
				end
			else
				error("unknown option --" .. name)
			end
		else
			table.insert(parsed.positional, arg)
		end
		i += 1
	end
	return parsed
end

local USAGE = [[
rbxsim - headless Roblox simulation (Lune)

Usage:
  rbxsim selftest
  rbxsim proto   <dir> [--template basic|arena|tycoon] [--port N] [--force]
  rbxsim gate    <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]...
                           [--resolutions 1280x720,800x450,667x375] [--analyze] [--capture-dir DIR]
                           [--analyze-scope touched|all] [--analyze-max N] [--scenario file.luau] [--no-telemetry]
                           [--luau-lsp PATH] [--strict-analyze] [--mobile-touch]
                           [--max-frame-descendants N] [--max-avg-step-ms N] [--strict-ui] [--json]
  rbxsim boot    <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]...
                           [--profile] [--audit-resolutions 1280x720,844x390] [--json]
  rbxsim test    <project> <scenario.luau> [--players N] [--overlay DIR]... [--fail-assets PAT]...
                           [--profile] [--allow-errors] [--json]
  rbxsim capture <project> [--seconds S] [--fps N] [--players N] [--view client:1] [--resolution 1280x720]
                           [--overlay DIR]... [--script scenario.luau] [--png out.png | --out out.png]
                           [--sheet sheet.png] [--cols N] [--mp4 out.mp4] [--debug-ui] [--no-telemetry] [--overview]
  rbxsim inspect <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]...
                           [--fail-datastore PAT]... [--latency MS] [--scenario FILE] [--act STR]...
                           [--filter TEXT] [--max-gui N] [--audit] [--json]
  rbxsim diff    <project> --overlay DIR... [--players N] [--seconds S] [--fps N] [--latency MS]
                           [--scenario FILE] [--act STR]... [--resolutions WxH,WxH] [--capture-dir DIR] [--json]
  rbxsim fuzz    <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--seed N]
                           [--steps N] [--exploit-remotes] [--no-churn] [--json]
  rbxsim serve   <project> [--port N] [--players N] [--overlay DIR]... [--no-watch]
  rbxsim eval    <project> [--dm server|client] [--code "..." | -f file.luau] [--seconds S]
  rbxsim --help

gate --analyze defaults to "touched" with --overlay, otherwise "all". It checks Luau files under Rojo $path roots.
  "touched" checks overlay files or git-changed/untracked files and ignores untouched diagnostics.
  --strict-analyze fails on warnings. --luau-lsp PATH pins the binary (also configurable via RBXSIM_LUAU_LSP).
gate --mobile-touch uses touch input for audits below 900px wide and the mobile capture.
gate --scenario runs a scenario (same context as `test`) after boot, before the UI audit and captures.

Scenario scripts receive one argument, a table:
  { SimWorld, projectPath, rbxsimRoot, args, sim, boot(opts), capture(sim, outPng, opts), render(snapshotPath, opts) }

--act STR runs semicolon-separated simulator actions after boot; repeatable.
--latency MS injects per-step latency (ms). --fail-datastore PAT fails DataStore reads/writes matching PAT (repeatable).
inspect / diff / fuzz are the AI-agent power suite and require engine/AgentTools (created alongside the CLI).
]]

---------------------------------------------------------------------------
-- Shared helpers
---------------------------------------------------------------------------

local function field(obj: any, key: string): any
	if obj == nil then
		return nil
	end
	local ok, v = pcall(function()
		return obj[key]
	end)
	return if ok then v else nil
end

local function call(obj: any, name: string, ...): any
	local fn = field(obj, name)
	if type(fn) == "function" then
		return fn(obj, ...)
	end
	return nil
end

local function loadSimWorld(): any
	for _, rel in { "engine/SimWorld", "core/SimWorld", "SimWorld" } do
		if fs.isFile(rbxsimRoot .. "/src/" .. rel .. ".luau") then
			return require("./" .. rel)
		end
	end
	error("rbxsim: SimWorld.luau not found under src/ (Wave 2A not built yet?)")
end

local function toNumber(value: string?, default: number): number
	return tonumber(value) or default
end

local function parseResolution(text: string): (number, number)
	local w, h = string.match(text, "^(%d+)[xX](%d+)$")
	if not w then
		error("invalid resolution '" .. text .. "' (expected WxH)")
	end
	return tonumber(w), tonumber(h)
end

local function bootOptions(parsed, extra: any?): any
	local opts = {
		players = math.floor(toNumber(parsed.opts.players, 1)),
		overlays = parsed.lists.overlay or {},
		failAssets = parsed.lists["fail-assets"] or {},
		fps = toNumber(parsed.opts.fps, 30),
		profile = parsed.opts.profile == true,
	}
	if parsed.opts.resolution then
		local w, h = parseResolution(parsed.opts.resolution)
		opts.viewport = Vector2.new(w, h)
	end
	if parsed.opts.latency then
		opts.latencySeconds = toNumber(parsed.opts.latency, 0) / 1000
	end
	if parsed.lists["fail-datastore"] and #parsed.lists["fail-datastore"] > 0 then
		opts.failDataStore = table.clone(parsed.lists["fail-datastore"])
	end
	if extra then
		for k, v in extra do
			opts[k] = v
		end
	end
	return opts
end

local function bootWorld(SimWorld: any, projectPath: string, opts: any): any
	opts.projectPath = projectPath
	if type(SimWorld.boot) == "function" then
		return SimWorld.boot(projectPath, opts)
	end
	return SimWorld.new(opts)
end

local function stepFor(sim: any, seconds: number, fps: number, onFrame: ((number) -> ())?)
	local dt = 1 / fps
	local frames = math.max(1, math.floor(seconds * fps + 0.5))
	for i = 1, frames do
		sim:step(dt)
		if onFrame then
			onFrame(i)
		end
	end
	return frames
end

local function entryText(entry: any): string
	if type(entry) == "table" then
			return tostring(entry.message or entry.text or entry.error or "")
	end
	return tostring(entry)
end

local function listFrom(sim: any, method: string, key: string): { any }
	local v = call(sim, method)
	if type(v) ~= "table" then
		v = field(sim, key)
	end
	return if type(v) == "table" then v else {}
end

local function summarize(sim: any, parsed): any
	local errors = {}
	for _, e in listFrom(sim, "getErrors", "errors") do
		table.insert(errors, entryText(e))
	end
	local logs = {}
	for _, l in listFrom(sim, "getLogs", "logs") do
		table.insert(logs, {
			severity = if type(l) == "table" then tostring(l.severity or l.level or "print") else "print",
			text = entryText(l),
		})
	end
	local assets = listFrom(sim, "getAssetLog", "assetLog")
	local failedAssets = {}
	for _, a in assets do
		if type(a) == "table" and (a.ok == false or a.failed == true or (a.status and a.status ~= 200)) then
			table.insert(failedAssets, a)
		end
	end
	local raw = call(sim, "getProfile")
	local profile = {}
	if type(raw) == "table" then
		for k, v in raw do
			if type(v) ~= "table" then
				profile[k] = v
			end
		end
		-- per-step samples are summarised instead of dumped
		local samples = raw.stepSamplesMs
		if type(samples) == "table" and #samples > 0 then
			local sum, peak = 0, 0
			for _, ms in samples do
				sum += ms
				peak = math.max(peak, ms)
			end
			profile.steps = #samples
			profile.avgStepMs = sum / #samples
			profile.maxStepMs = peak
		end
	end
	return {
		errors = errors,
		logs = logs,
		profile = profile,
		assets = { total = #assets, failed = failedAssets },
	}
end

local function printSummary(summary: any, wantProfile: boolean, maxLogs: number?)
	local logs = summary.logs
	local limit = maxLogs or 40
	if #logs > 0 then
		print(string.format("-- logs (%d%s) --", #logs, if #logs > limit then ", showing last " .. limit else ""))
		for i = math.max(1, #logs - limit + 1), #logs do
			print(string.format("  [%s] %s", logs[i].severity, logs[i].text))
		end
	end
	print(string.format("errors: %d", #summary.errors))
	for _, e in summary.errors do
		print("  ERROR " .. e)
	end
	print(
		string.format(
			"assets: %d requests, %d failed",
			summary.assets.total,
			#summary.assets.failed
		)
	)
	for _, a in summary.assets.failed do
		print(string.format("  FAILED %s %s: %s", tostring(a.api or ""), tostring(a.assetId or a.id or a.url or ""), entryText(a)))
	end
	if wantProfile then
		print("-- profile --")
		local keys = {}
		for k in summary.profile do
			table.insert(keys, k)
		end
		table.sort(keys)
		for _, k in keys do
			print(string.format("  %-24s %s", k, tostring(summary.profile[k])))
		end
		if #keys == 0 then
			print("  (empty)")
		end
	end
end

local function emitJson(value: any)
	print(serde.encode("json", value, true))
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------

local function findPython(): string
	for _, exe in { "python", "py", "python3" } do
		local ok, res = pcall(process.exec, exe, { "--version" })
		if ok and res.ok then
			return exe
		end
	end
	error("rbxsim: python not found on PATH (needed for renderer/render.py)")
end

local function tempDir(): string
	local base = process.env.TEMP or process.env.TMP or "."
	return normalize(base)
end

-- Runs renderer/render.py on a snapshot json/jsonl file.
local function render(snapshotPath: string, opts: any): any
	opts = opts or {}
	local args = { rbxsimRoot .. "/renderer/render.py", "--input", snapshotPath }
	local function add(flag: string, value: any?)
		if value ~= nil then
			table.insert(args, flag)
			table.insert(args, tostring(value))
		end
	end
	add("--png", opts.png)
	add("--sheet", opts.sheet)
	add("--cols", opts.cols)
	add("--mp4", opts.mp4)
	add("--fps", opts.fps)
	add("--width", opts.width)
	add("--height", opts.height)
	add("--frame", opts.frame)
	if opts.debugUi then
		table.insert(args, "--debug-ui")
	end
	if opts.noTelemetry then
		table.insert(args, "--no-telemetry")
	end
	local result = process.exec(findPython(), args)
	return { ok = result.ok, code = result.code, stdout = result.stdout, stderr = result.stderr }
end

-- Captures one snapshot of `view` after the sim's current state and renders it to a PNG.
local function captureOne(sim: any, outPng: string, opts: any): any
	local Snapshot = require("./visual/Snapshot")
	opts = opts or {}
	local jsonPath = string.gsub(outPng, "%.png$", "") .. ".snapshot.json"
	local ok, r = pcall(function()
		fs.writeFile(jsonPath, serde.encode("json", Snapshot.capture(sim, opts.view)))
		return render(jsonPath, {
			png = outPng,
			width = opts.width,
			height = opts.height,
			debugUi = opts.debugUi,
			noTelemetry = opts.noTelemetry,
		})
	end)
	if not opts.keepSnapshot then
		pcall(fs.removeFile, jsonPath)
	end
	if not ok then
		return { ok = false, code = -1, stdout = "", stderr = tostring(r) }
	end
	return r
end

-- Loads the AI-agent tool suite (engine/AgentTools). Sibling Worker 1 creates it.
local function loadAgentTools(): any
	return require("./engine/AgentTools")
end

-- Runs --act action scripts against `sim` via AgentTools.runActions; nil when no --act given.
local function applyActions(sim: any, parsed, fps: number, opts: any?): any?
	if #(parsed.lists.act or {}) > 0 then
		opts = opts or {}
		return loadAgentTools().runActions(sim, parsed.lists.act, {
			fps = fps, capture = captureOne,
			noTelemetry = opts.noTelemetry or parsed.opts["no-telemetry"] == true, view = parsed.opts.view,
		})
	end
	return nil
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local commands = {}

function commands.selftest(): number
	_G.__RBXSIM_EMBEDDED = true
	local ok, result = pcall(function()
		return require("../tests/run_all")
	end)
	if not ok then
		print("selftest crashed: " .. tostring(result))
		return 1
	end
	return if result == true then 0 else 1
end

function commands.boot(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim boot <projectPath> [options]")
	end
	local SimWorld = loadSimWorld()
	local fps = toNumber(parsed.opts.fps, 30)
	local seconds = toNumber(parsed.opts.seconds, 2)
	local started = os.clock()
	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed))
	local frames = stepFor(sim, seconds, fps)
	local wall = os.clock() - started

	local audits = {}
	if parsed.opts["audit-resolutions"] then
		for res in string.gmatch(parsed.opts["audit-resolutions"], "[^,]+") do
			local w, h = parseResolution(res)
			local issues = {}
			if #(sim.clients or {}) > 0 then
				issues = call(sim, "auditUI", 1, { viewport = Vector2.new(w, h) }) or {}
			end
			table.insert(audits, { resolution = res, issues = issues })
		end
	end

	local summary = summarize(sim, parsed)
	local failed = #summary.errors > 0
	if parsed.opts.json then
		emitJson({
			ok = not failed,
			project = projectPath,
			frames = frames,
			seconds = seconds,
			wallSeconds = wall,
			errors = summary.errors,
			logs = summary.logs,
			profile = summary.profile,
			assets = summary.assets,
			audits = audits,
		})
	else
		print(string.format("[rbxsim] booted %s: %d frames (%.1fs sim) in %.2fs wall", projectPath, frames, seconds, wall))
		printSummary(summary, parsed.opts.profile == true)
		for _, audit in audits do
			print(string.format("-- UI audit @ %s: %d issue(s) --", audit.resolution, #audit.issues))
			for _, issue in audit.issues do
				print(string.format("  [%s] %s: %s (%s)", tostring(issue.severity), tostring(issue.kind), tostring(issue.message), tostring(issue.path)))
			end
		end
		print(if failed then "RESULT: FAIL" else "RESULT: OK")
	end
	return if failed then 1 else 0
end

local function scenarioContext(SimWorld: any, projectPath: string, parsed, sim: any): any
	return {
		SimWorld = SimWorld,
		projectPath = projectPath,
		rbxsimRoot = rbxsimRoot,
		args = parsed,
		sim = sim,
		boot = function(extra: any?)
			return bootWorld(SimWorld, projectPath, bootOptions(parsed, extra))
		end,
		capture = captureOne,
		render = render,
	}
end

local function runScenario(scenarioPath: string, ctx: any): (boolean, any)
	return pcall(function()
		local src = string.gsub(fs.readFile(scenarioPath), "^\239\187\191", "")
		local chunk = luau.load(src, {
			debugName = scenarioPath,
			environment = { require = require },
		})
		local res = chunk(ctx)
		if type(res) == "function" then
			return res(ctx)
		end
		return res
	end)
end

function commands.test(parsed): number
	local projectPath, scenarioPath = parsed.positional[2], parsed.positional[3]
	if not projectPath or not scenarioPath then
		error("usage: rbxsim test <projectPath> <scenarioScript.luau> [options]")
	end
	local SimWorld = loadSimWorld()
	local started = os.clock()
	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed))
	local ctx = scenarioContext(SimWorld, projectPath, parsed, sim)

	local ok, res = runScenario(scenarioPath, ctx)
	local scenarioOk = ok and res ~= false
	local wall = os.clock() - started
	local summary = summarize(sim, parsed)
	local failed = not scenarioOk or (#summary.errors > 0 and parsed.opts["allow-errors"] ~= true)

	if parsed.opts.json then
		emitJson({
			ok = not failed,
			scenarioError = if ok then nil else tostring(res),
			wallSeconds = wall,
			errors = summary.errors,
			logs = summary.logs,
			profile = summary.profile,
			assets = summary.assets,
		})
	else
		if not ok then
			print("SCENARIO ERROR: " .. tostring(res))
		elseif res == false then
			print("SCENARIO RETURNED FALSE")
		end
		printSummary(summary, parsed.opts.profile == true)
		print(string.format("%s in %.2fs", if failed then "RESULT: FAIL" else "RESULT: PASS", wall))
	end
	return if failed then 1 else 0
end

function commands.capture(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim capture <projectPath> [options]")
	end
	local SimWorld = loadSimWorld()
	local Snapshot = require("./visual/Snapshot")
	local fps = toNumber(parsed.opts.fps, 15)
	local seconds = toNumber(parsed.opts.seconds, 2)
	local view = parsed.opts.view
	local width, height
	if parsed.opts.resolution then
		width, height = parseResolution(parsed.opts.resolution)
	end

	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed, { fps = fps }))
	if parsed.opts.script then
		local okScript, errScript = runScenario(parsed.opts.script, scenarioContext(SimWorld, projectPath, parsed, sim))
		if not okScript then
			error(errScript, 0)
		end
	end
	local actRes = applyActions(sim, parsed, fps)
	if actRes and not actRes.ok then
		print("act: FAIL " .. tostring(actRes.error or "unknown error"))
		return 1
	end

	local framesPath = tempDir() .. string.format("/rbxsim_frames_%d.jsonl", os.time())
	local lines = {}
	if parsed.opts.overview == true then
		-- --overview frames use the computed overview camera.
		local eye, target = Snapshot.computeOverviewCamera(sim, view)
		sim:setCamera(eye, target)
	end
	local function snap()
		table.insert(lines, serde.encode("json", Snapshot.capture(sim, view)))
	end
	snap()
	stepFor(sim, seconds, fps, snap)
	fs.writeFile(framesPath, table.concat(lines, "\n") .. "\n")

	local png = parsed.opts.png or parsed.opts.out
	if not png and not parsed.opts.sheet and not parsed.opts.mp4 then
		png = "rbxsim_capture.png"
	end
	local r = render(framesPath, {
		png = png,
		frame = if png then #lines - 1 else nil,
		sheet = parsed.opts.sheet,
		cols = parsed.opts.cols,
		mp4 = parsed.opts.mp4,
		fps = fps,
		width = width,
		height = height,
		debugUi = parsed.opts["debug-ui"] == true,
		noTelemetry = parsed.opts["no-telemetry"] == true,
	})
	pcall(fs.removeFile, framesPath)
	if not r.ok then
		print("render failed (exit " .. tostring(r.code) .. "):\n" .. r.stdout .. r.stderr)
		return 1
	end
	for _, out in { png or "", parsed.opts.sheet or "", parsed.opts.mp4 or "" } do
		if out ~= "" then
			print("[rbxsim] wrote " .. out)
		end
	end
	local summary = summarize(sim, parsed)
	print(string.format("[rbxsim] %d frame(s), %d error(s)", #lines, #summary.errors))
	return 0
end

function commands.serve(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim serve <projectPath> [--port N] [options]")
	end
	local SimWorld = loadSimWorld()
	local Server = require("./visual/Server")
	local opts = bootOptions(parsed)
	local sim = bootWorld(SimWorld, projectPath, opts)
	local watchEnabled = parsed.opts["no-watch"] ~= true
	local watchPaths = nil
	local normProj = string.gsub(normalize(projectPath), "/+$", "")
	if watchEnabled then
		watchPaths = {}
		if fs.isFile(normProj) then
			table.insert(watchPaths, normProj)
		else
			table.insert(watchPaths, normProj .. "/default.project.json")
			table.insert(watchPaths, normProj .. "/src")
		end
		for _, ov in (parsed.lists.overlay or {}) do
			table.insert(watchPaths, normalize(ov))
		end
	end
	local handle = Server.start(sim, {
		port = math.floor(toNumber(parsed.opts.port, 0)),
		fps = opts.fps,
		watchPaths = watchPaths,
		reboot = function()
			return bootWorld(SimWorld, projectPath, bootOptions(parsed))
		end,
		-- Viewer "Snap" button: writes <project>/_preview/snap_<n>.png at the live viewport size.
		onCapture = function(liveSim, view)
			local base = normProj
			if fs.isFile(base) then
				base = string.match(base, "^(.*)/[^/]*$") or "."
			end
			local dir = base .. "/_preview"
			if not fs.isDir(dir) then
				fs.writeDir(dir)
			end
			local n = 1
			while fs.isFile(string.format("%s/snap_%d.png", dir, n)) do
				n += 1
			end
			local outPath = string.format("%s/snap_%d.png", dir, n)
			local res = captureOne(liveSim, outPath, { view = view })
			if not res.ok then
				error("snap render failed: " .. string.sub(tostring(res.stderr or ""), 1, 300))
			end
			return outPath
		end,
	})
	handle.play()
	if watchEnabled then
		print("[rbxsim] watching for file changes (hot-reload enabled; pass --no-watch to disable)")
	end
	print("[rbxsim] press Ctrl+C to stop")
	-- net.serve keeps the Lune process alive until interrupted.
	return -1
end

function commands.proto(parsed): number
	local targetDir = parsed.positional[2]
	if not targetDir then
		error("usage: rbxsim proto <dir> [--template basic|arena|tycoon] [--port N] [--force]")
	end
	local Templates = require("./engine/Templates")
	local res = Templates.scaffold(targetDir, {
		template = parsed.opts.template or "basic",
		port = toNumber(parsed.opts.port, 34876),
		force = parsed.opts.force == true,
	})
	print(string.format("[rbxsim] created '%s' prototype in %s (servePort=%d)", res.template, res.dir, res.port))
	for _, rel in res.files do
		print("  + " .. rel)
	end
	print("\nNext steps:")
	print(string.format('  rbxsim serve "%s"', res.dir))
	print(string.format('  rbxsim gate "%s" --analyze --capture-dir "%s/_preview"', res.dir, res.dir))
	return 0
end

local function latestMatch(dir: string, pat: string, sub: string?): string?
	local d = normalize(dir)
	if not fs.isDir(d) then
		return nil
	end
	local entries = fs.readDir(d)
	table.sort(entries)
	for i = #entries, 1, -1 do
		if string.match(entries[i], pat) then
			local candidate = d .. "/" .. entries[i] .. (sub or "")
			if fs.isFile(candidate) or fs.isDir(candidate) then
				return candidate
			end
		end
	end
	return nil
end

local function copyRecursive(srcDir: string, dstDir: string, excludedDir: string?)
	if not fs.isDir(dstDir) then
		fs.writeDir(dstDir)
	end
	for _, name in fs.readDir(srcDir) do
		local s = srcDir .. "/" .. name
		local d = dstDir .. "/" .. name
		if s == excludedDir or name == ".git" then continue end
		if fs.isDir(s) then
			copyRecursive(s, d, excludedDir)
		elseif fs.isFile(s) then
			fs.writeFile(d, fs.readFile(s))
		end
	end
end

local function removeRecursive(path: string)
	if not fs.isDir(path) then
		return
	end
	for _, name in fs.readDir(path) do
		local full = path .. "/" .. name
		if fs.isDir(full) then
			removeRecursive(full)
		elseif fs.isFile(full) then
			fs.removeFile(full)
		end
	end
	fs.removeDir(path)
end

local function applyOverlayToDir(overlayDir: string, targetRoot: string)
	local src = normalize(overlayDir)
	if not fs.isDir(src) then
		return
	end
	for _, name in fs.readDir(src) do
		local full = src .. "/" .. name
		if name == "server" or name == "client" or name == "shared" then
			if fs.isDir(full) then
				copyRecursive(full, targetRoot .. "/src/" .. name)
			end
		elseif fs.isDir(full) then
			copyRecursive(full, targetRoot .. "/" .. name)
		elseif fs.isFile(full) then
			fs.writeFile(targetRoot .. "/" .. name, fs.readFile(full))
		end
	end
end

local function trunc(text: string, n: number): string
	return if #text > n then string.sub(text, 1, n) .. "..." else text
end

local function isLuauFile(name: string): boolean
	return string.match(name, "%.luau?$") ~= nil
end

local function pathKey(path: string): string
	return if process.os == "windows" then string.lower(path) else path
end

local function collectProjectRoots(tree: any, projectDir: string): { string }
	local roots, seen = {}, {}
	local prefix = projectDir:gsub("/+$", "") .. "/"
	local function walk(node)
		local path = node["$path"]
		if type(path) == "table" then path = path.optional end
		if type(path) == "string" then
			local abs = toAbsolute(prefix .. path)
			local rel = if pathKey(abs) == pathKey(projectDir) then "." else abs:sub(#prefix + 1)
			assert(rel == "." or pathKey(abs:sub(1, #prefix)) == pathKey(prefix), "Mapped path escapes project: " .. path)
			if not seen[pathKey(rel)] then
				seen[pathKey(rel)] = true
				table.insert(roots, rel)
			end
		end
		for key, child in node do
			if key:sub(1, 1) ~= "$" and type(child) == "table" then walk(child) end
		end
	end
	walk(tree or {})
	table.sort(roots)
	return if #roots > 0 then roots else { "src" }
end

local function isProjectFile(file: string, roots: { string }): boolean
	if file:sub(1, 1) == "/" or file:match("^%a:/") then return false end
	local key = pathKey(file)
	for _, root in roots do
		local mapped = pathKey(root)
		if mapped == "." or key == mapped or key:sub(1, #mapped + 1) == mapped .. "/" then
			return true
		end
	end
	return false
end

-- Collects every script path inside an overlay dir, as the project-relative path applyOverlayToDir gives it.
local function overlayFiles(overlayDir: string): { string }
	local out = {}
	local root = normalize(overlayDir)
	local function walk(abs: string, rel: string)
		for _, name in fs.readDir(abs) do
			local a, r = abs .. "/" .. name, rel .. "/" .. name
			if fs.isDir(a) then
				walk(a, r)
			elseif isLuauFile(name) then
				table.insert(out, r)
			end
		end
	end
	if fs.isDir(root) then
		for _, name in fs.readDir(root) do
			local full = root .. "/" .. name
			if fs.isDir(full) then
				walk(full, if name == "server" or name == "client" or name == "shared" then "src/" .. name else name)
			elseif isLuauFile(name) then
				table.insert(out, name)
			end
		end
	end
	return out
end

-- Git-changed + untracked scripts relative to the project dir. nil when git is unavailable.
local function gitTouchedFiles(projDir: string): { string }?
	local out, seen = {}, {}
	for _, args in {
		{ "diff", "--name-only", "--relative", "-z", "HEAD", "--", "." },
		{ "ls-files", "--others", "--exclude-standard", "-z", "--", "." },
	} do
		local ok, r = pcall(process.exec, "git", args, { cwd = projDir })
		if not ok or not r.ok then
			return nil
		end
		for line in string.gmatch(r.stdout, "[^%z]+") do
			if isLuauFile(line) and not seen[line] and fs.isFile(projDir .. "/" .. line) then
				seen[line] = true
				table.insert(out, line)
			end
		end
	end
	return out
end

local function parseDiagnostics(text: string): { any }
	local diags = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		if not string.match(line, "^%[%u+%]") then
			local head, l, c, msg = string.match(line, "^(.+)%((%d+),(%d+)%):%s*(.+)$")
			if head then
				local file = string.gsub(head, "%s*%[game/[^%]]*%]%s*$", "")
				local isErr = string.match(msg, "^%w*Error:") ~= nil
				table.insert(diags, {
					file = normalize(file),
					line = tonumber(l),
					col = tonumber(c),
					severity = if isErr then "Error" else "Warning",
					msg = msg,
				})
			end
		end
	end
	return diags
end

-- Counts non-empty output lines that parseDiagnostics could not consume (blank
-- lines and "[Category]" headers are ignored). Used to detect lsp output we
-- cannot attribute to a file, so a non-zero exit can't read as a clean pass.
local function unparsedDiagnosticLines(text: string): number
	local n = 0
	for line in string.gmatch(text, "[^\r\n]+") do
		if line:match("^%[ERROR%]%s+%S") or line:match("^%[FATAL%]%s+%S") then
			n += 1
		elseif string.match(line, "%S") and not string.match(line, "^%[%u+%]") then
			if not string.match(line, "^(.+)%((%d+),(%d+)%):%s*(.+)$") then
				n += 1
			end
		end
	end
	return n
end

-- In touched scope, diagnostics on other mapped files are baseline.
local function runLuauAnalyze(projectPath: string, overlays: { string }, opts: any): any
	local normProj = toAbsolute(projectPath)
	local scope = opts.scope or (if #overlays > 0 then "touched" else "all")
	local function skipped(reason: string): any
		return { ran = false, ok = true, scope = scope, warnings = 0, errorCount = 0, warningCount = 0, baselineIgnored = 0, diagnostics = {}, output = reason }
	end
	local configuredLsp = process.env.RBXSIM_LUAU_LSP
	local pinned = opts.luauLsp or (if configuredLsp ~= "" then configuredLsp else nil)
	local userProfile = process.env.USERPROFILE or ""
	local appData = process.env.APPDATA or ""
	local lsp = if pinned then toAbsolute(pinned)
		else latestMatch(userProfile .. "/.vscode/extensions", "^johnnymorganz%.luau%-lsp%-", "/bin/server.exe")
	if pinned then
		assert(pinned ~= "" and fs.isFile(lsp), "luau-lsp binary not found: " .. lsp)
	end
	local normOverlays = {}
	local manifest = normProj .. "/default.project.json"
	for _, path in overlays do
		local overlay = toAbsolute(path)
		table.insert(normOverlays, overlay)
		if fs.isFile(overlay .. "/default.project.json") then
			manifest = overlay .. "/default.project.json"
		end
	end
	if not fs.isFile(manifest) then return skipped("skipped (no default.project.json)") end
	local defs = latestMatch(appData .. "/Code/User/globalStorage/johnnymorganz.luau-lsp", "^globalTypes.*%.d%.luau$")
	if not lsp or not defs then
		return skipped("skipped (luau-lsp or globalTypes not found)")
	end

	local tempStage = nil
	local tmp = toAbsolute(tempDir())
	local tmpMap = tmp .. string.format("/rbxsim_sourcemap_%d_%d.json", os.time(), math.random(1000, 9999))
	local okExec, res = pcall(function()
		local projectJson = fs.readFile(manifest)
		local roots = collectProjectRoots(serde.decode("json", projectJson).tree, normProj)
		local workDir = normProj
		local candidates
		if #normOverlays > 0 then
			tempStage = tmp .. string.format("/rbxsim_stage_%d_%d", os.time(), math.random(1000, 9999))
			fs.writeDir(tempStage)
			for _, root in roots do
				local src = if root == "." then normProj else normProj .. "/" .. root
				local dst = if root == "." then tempStage else tempStage .. "/" .. root
				if fs.isDir(src) then
					copyRecursive(src, dst, tempStage)
				elseif fs.isFile(src) then
					local parent = dst:match("^(.*)/[^/]+$")
					if not fs.isDir(parent) then fs.writeDir(parent) end
					fs.writeFile(dst, fs.readFile(src))
				end
			end
			candidates = {}
			for _, overlay in normOverlays do
				applyOverlayToDir(overlay, tempStage)
				for _, file in overlayFiles(overlay) do table.insert(candidates, file) end
			end
			fs.writeFile(tempStage .. "/default.project.json", projectJson)
			workDir = tempStage
		elseif scope == "touched" then
			candidates = gitTouchedFiles(normProj)
			if not candidates then scope = "all" end
		end

		local result = { ran = true, ok = true, scope = scope, warnings = 0, errorCount = 0, warningCount = 0, baselineIgnored = 0, diagnostics = {}, output = "" }
		local touched, touchedSet, seen = {}, {}, {}
		local skippedNonProject = 0
		for _, file in candidates or {} do
			local key = pathKey(file)
			if seen[key] then continue end
			seen[key] = true
			if not isProjectFile(file, roots) then
				skippedNonProject += 1
			elseif fs.isFile(workDir .. "/" .. file) then
				touchedSet[key] = true
				table.insert(touched, file)
			end
		end
		result.skippedNonProject = skippedNonProject
		result.touchedCount = if scope == "touched" then #touched else nil
		if scope == "touched" and #touched == 0 then
			result.ran = false
			result.output = "skipped (no touched project Luau files)"
			return result
		end
		local targets = {}
		if scope == "touched" and #touched <= 150 then
			targets = touched
		else
			for _, root in roots do
				if scope == "all" and root:match("^[Pp]ackages/?") then
					continue
				end
				local path = workDir .. "/" .. root
				if fs.isDir(path) or (isLuauFile(root) and fs.isFile(path)) then
					table.insert(targets, root)
				end
			end
		end
		if #targets == 0 then
			result.ran = false
			result.output = "skipped (no mapped project Luau files)"
			return result
		end
		local sm = process.exec("rojo", { "sourcemap", "default.project.json", "--include-non-scripts", "-o", tmpMap }, { cwd = workDir })
		if not sm.ok then
			result.ok = false
			result.output = "rojo sourcemap failed:\n" .. trunc(sm.stdout .. sm.stderr, 800)
			return result
		end
		local args = { "analyze", "--platform", "roblox", "--sourcemap", tmpMap, "--definitions", "@roblox=" .. defs }
		for _, t in targets do
			table.insert(args, t)
		end
		local an = process.exec(lsp, args, { cwd = workDir })
		local combined = an.stdout .. "\n" .. an.stderr
		local all = parseDiagnostics(combined)
		local prefix = pathKey(workDir:gsub("/+$", "")) .. "/"
		for _, d in all do
			d.file = d.file:gsub("^%./", "")
			if pathKey(d.file:sub(1, #prefix)) == prefix then
				d.file = string.sub(d.file, #prefix + 1) -- project-relative (also hides the temp stage dir)
			end
		end
		local mine, baseFiles = {}, {}
		for _, d in all do
			if (scope == "all" and (d.severity == "Error" or isProjectFile(d.file, roots))) or touchedSet[pathKey(d.file)] then
				table.insert(mine, d)
			else
				result.baselineIgnored += 1
				baseFiles[d.file] = true
			end
		end
		local nBase = 0
		for _ in baseFiles do
			nBase += 1
		end
		result.baselineFiles = nBase
		for _, d in mine do
			if d.severity == "Error" then
				result.errorCount += 1
			else
				result.warningCount += 1
			end
		end
		result.diagnostics = mine
		result.warnings = #mine
		local unparseable = not an.ok and (#all == 0 or unparsedDiagnosticLines(combined) > 0)
		result.ok = result.errorCount == 0
			and (opts.strictAnalyze ~= true or result.warningCount == 0)
			and not unparseable and (an.ok or #all > 0)
		if unparseable then
			result.output = "unparseable luau-lsp diagnostics:\n" .. trunc(combined, 800)
		end
		return result
	end)
	pcall(fs.removeFile, tmpMap)
	if tempStage then
		local okClean, cleanErr = pcall(removeRecursive, tempStage)
		if not okClean then
			print("rbxsim: warning: failed to clean up temp staging dir " .. tempStage .. ": " .. tostring(cleanErr))
		end
	end
	if not okExec then
		return { ran = true, ok = false, scope = scope, warnings = 0, errorCount = 0, warningCount = 0, baselineIgnored = 0, diagnostics = {}, output = trunc(tostring(res), 800) }
	end
	return res
end

-- Text/JSON-safe view of an analyze result: diagnostics capped to maxDiag, project-relative file names.
local function analyzeReport(an: any, maxDiag: number): any
	local shown = {}
	for i = 1, math.min(#an.diagnostics, maxDiag) do
		shown[i] = an.diagnostics[i]
	end
	return {
		ran = an.ran,
		scope = an.scope,
		ok = an.ok,
		errorCount = an.errorCount,
		warnings = an.warningCount,
		warningCount = an.warningCount,
		baselineIgnored = an.baselineIgnored,
		baselineFiles = an.baselineFiles,
		touchedCount = an.touchedCount,
		skippedNonProject = if (an.skippedNonProject or 0) > 0 then an.skippedNonProject else nil,
		truncated = #an.diagnostics > maxDiag,
		note = if an.output ~= "" then an.output else nil,
		diagnostics = shown,
	}
end

function commands.gate(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim gate <projectPath> [options]")
	end
	local SimWorld = loadSimWorld()
	local Snapshot = require("./visual/Snapshot")
	local players = math.floor(toNumber(parsed.opts.players, 2))
	local fps = toNumber(parsed.opts.fps, 30)
	local seconds = toNumber(parsed.opts.seconds, 2)
	local resSpec = parsed.opts.resolutions or "1280x720,800x450,667x375"
	local maxDesc = toNumber(parsed.opts["max-frame-descendants"], 0)
	local maxAvgStep = toNumber(parsed.opts["max-avg-step-ms"], 50)
	local strictUi = parsed.opts["strict-ui"] == true
	local mobileTouch = parsed.opts["mobile-touch"] == true

	local analyzeMax = math.max(0, math.floor(toNumber(parsed.opts["analyze-max"], 25)))
	local analyzeScope = parsed.opts["analyze-scope"]
	if analyzeScope ~= nil and analyzeScope ~= "touched" and analyzeScope ~= "all" then
		error("--analyze-scope must be 'touched' or 'all'")
	end
	local noTelemetry = parsed.opts["no-telemetry"] == true
	local analyzeResult = { ran = false, ok = true, scope = "all", warnings = 0, errorCount = 0, warningCount = 0, baselineIgnored = 0, diagnostics = {}, output = "" }
	if parsed.opts.analyze == true then
		analyzeResult = runLuauAnalyze(projectPath, parsed.lists.overlay or {}, {
			scope = analyzeScope, luauLsp = parsed.opts["luau-lsp"], strictAnalyze = parsed.opts["strict-analyze"],
		})
	end

	local started = os.clock()
	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed, { players = players, fps = fps, profile = true }))
	local frames = stepFor(sim, seconds, fps)
	local wall = os.clock() - started

	local scenarioResult = nil
	if parsed.opts.scenario then
		local scenarioPath = parsed.opts.scenario
		local okRun, res = runScenario(scenarioPath, scenarioContext(SimWorld, projectPath, parsed, sim))
		scenarioResult = { ok = okRun and res ~= false, error = if not okRun then tostring(res) elseif res == false then "scenario returned false" else nil }
	end
	local actResult = applyActions(sim, parsed, fps, { noTelemetry = noTelemetry })

	local audits = {}
	local totalUiIssues = 0
	for res in string.gmatch(resSpec, "[^,]+") do
		local w, h = parseResolution(res)
		local issues = {}
		if #(sim.clients or {}) > 0 then
			local modes = {}
			local ok, result = pcall(function()
				if mobileTouch and w < 900 then
					for _, client in sim.clients do
						modes[client] = client.inputMode or (client.ctx and client.ctx.inputMode) or "desktop"
						client:setInputMode("touch")
					end
					sim.scheduler:flushDeferred()
				end
				return sim:auditUI(1, { viewport = Vector2.new(w, h) })
			end)
			for client, mode in modes do client:setInputMode(mode) end
			if next(modes) then sim.scheduler:flushDeferred() end
			if not ok then error(result, 0) end
			issues = result
		end
		totalUiIssues += #issues
		table.insert(audits, { resolution = res, issues = issues })
	end

	local captures = {}
	local captureDir = parsed.opts["capture-dir"]
	if captureDir and #(sim.clients or {}) > 0 then
		local outDir = string.gsub(normalize(captureDir), "/+$", "")
		if not fs.isDir(outDir) then
			fs.writeDir(outDir)
		end
		sim:setViewport(1280, 720)
		sim:stepFrames(1, fps)
		local rDesk = captureOne(sim, outDir .. "/desktop_1280x720.png", { view = "client:1", noTelemetry = noTelemetry })
		table.insert(captures, { name = "desktop_1280x720.png", path = outDir .. "/desktop_1280x720.png", ok = rDesk.ok })

		local eye, target = Snapshot.computeOverviewCamera(sim, "client:1")
		sim:setCamera(eye, target)
		local rOver = captureOne(sim, outDir .. "/overview.png", { view = "client:1", noTelemetry = noTelemetry })
		sim:clearCameraOverride()
		table.insert(captures, { name = "overview.png", path = outDir .. "/overview.png", ok = rOver.ok })

		sim:setViewport(667, 375)
		if mobileTouch then
			for _, client in sim.clients do client:setInputMode("touch") end
		end
		sim:stepFrames(2, fps)
		local rMob = captureOne(sim, outDir .. "/mobile_667x375.png", { view = "client:1", noTelemetry = noTelemetry })
		table.insert(captures, { name = "mobile_667x375.png", path = outDir .. "/mobile_667x375.png", ok = rMob.ok })
	end

	local summary = summarize(sim, parsed)
	local waits = listFrom(sim, "getHangingWaits")
	pcall(function()
		sim:destroy()
	end)
	local prof = summary.profile
	local perfFlags = {}
	if (prof.maxFrameGetDescendants or 0) > maxDesc then
		table.insert(perfFlags, string.format("maxFrameGetDescendants=%d (budget=%d)", prof.maxFrameGetDescendants or 0, maxDesc))
	end
	if (prof.avgStepMs or 0) > maxAvgStep then
		table.insert(perfFlags, string.format("avgStepMs=%.2f (budget=%.2f)", prof.avgStepMs or 0, maxAvgStep))
	end

	local failed = (parsed.opts.analyze == true and not analyzeResult.ok)
		or (scenarioResult ~= nil and not scenarioResult.ok)
		or (actResult ~= nil and not actResult.ok)
		or #summary.errors > 0
		or (strictUi and totalUiIssues > 0)

	if parsed.opts.json then
		emitJson({
			ok = not failed,
			project = projectPath,
			wallSeconds = wall,
			frames = frames,
			players = players,
			analyze = analyzeReport(analyzeResult, analyzeMax),
			scenario = scenarioResult,
			act = actResult,
			errors = summary.errors,
			hangingWaits = #waits,
			profile = prof,
			perfFlags = perfFlags,
			assets = summary.assets,
			audits = audits,
			totalUiIssues = totalUiIssues,
			captures = captures,
		})
	else
		print(string.format("[rbxsim gate] %s | players=%d | %d frames in %.2fs", projectPath, players, frames, wall))
		if parsed.opts.analyze == true then
			local rep = analyzeReport(analyzeResult, analyzeMax)
			print(string.format(
				"  analyze[%s]: %s (errors=%d warnings=%d%s)",
				tostring(rep.scope),
				if rep.ok then "PASS" else "FAIL",
				rep.errorCount,
				rep.warningCount,
				if rep.touchedCount then ", touched=" .. rep.touchedCount else ""
			))
			if rep.note then
				print("    " .. rep.note)
			end
			if rep.skippedNonProject then
				print(string.format("    skipped %d non-project Luau file(s)", rep.skippedNonProject))
			end
			local perFile, order = {}, {}
			for _, d in analyzeResult.diagnostics do
				if not perFile[d.file] then
					perFile[d.file] = 0
					table.insert(order, d.file)
				end
				perFile[d.file] += 1
			end
			for _, d in rep.diagnostics do
				print(string.format("    %s(%d,%d) [%s] %s", d.file, d.line, d.col, d.severity, d.msg))
			end
			if rep.truncated then
				print(string.format("    ... %d more (raise --analyze-max)", #analyzeResult.diagnostics - #rep.diagnostics))
			end
			if #order > 1 then
				local parts = {}
				for _, f in order do
					table.insert(parts, string.format("%s=%d", string.match(f, "[^/]*$"), perFile[f]))
				end
				print("    per-file: " .. table.concat(parts, ", "))
			end
			if rep.baselineIgnored > 0 then
				print(string.format("    baseline: %d in %d untouched files (ignored)", rep.baselineIgnored, rep.baselineFiles or 0))
			end
		end
		if scenarioResult then
			print("  scenario: " .. if scenarioResult.ok then "PASS" else "FAIL: " .. tostring(scenarioResult.error))
		end
		if actResult then
			print("  act: " .. if actResult.ok then "PASS" else "FAIL: " .. tostring(actResult.error or "unknown error"))
		end
		print(string.format(
			"  runtime: errors=%d | hangingWaits=%d | assets=%d (%d failed)",
			#summary.errors,
			#waits,
			summary.assets.total,
			#summary.assets.failed
		))
		for _, e in summary.errors do
			print("    ERROR: " .. e)
		end
		print(string.format(
			"  profile: bootWallMs=%.1f | avgStepMs=%.2f | maxStepMs=%.2f | frameDesc=%d | raycasts=%d",
			prof.bootWallMs or 0,
			prof.avgStepMs or 0,
			prof.maxStepMs or 0,
			prof.maxFrameGetDescendants or 0,
			prof.raycasts or 0
		))
		if #perfFlags > 0 then
			print("  PERF WARN: " .. table.concat(perfFlags, ", "))
		end
		local uiParts = {}
		for _, a in audits do
			table.insert(uiParts, string.format("%s=%d", a.resolution, #a.issues))
		end
		print(string.format("  ui-audit: %s (total=%d)", table.concat(uiParts, " | "), totalUiIssues))
		for _, c in captures do
			print(string.format("  capture: %s (%s)", c.path, if c.ok then "OK" else "FAIL"))
		end
		print("GATE: " .. if failed then "FAIL" else "PASS")
	end
	return if failed then 1 else 0
end

function commands.eval(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim eval <projectPath> [--dm server|client] (--code '...' | -f file.luau)")
	end
	local code = parsed.opts.code
	if parsed.opts.file then
		code = fs.readFile(parsed.opts.file)
	end
	if not code then
		error("rbxsim eval needs --code \"...\" or -f file.luau")
	end
	local SimWorld = loadSimWorld()
	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed))
	stepFor(sim, toNumber(parsed.opts.seconds, 1), toNumber(parsed.opts.fps, 30))
	local dm = parsed.opts.dm or "server"
	code = if pcall(luau.compile, "return " .. code) then "return " .. code else code
	local errorsBefore = #listFrom(sim, "getErrors", "errors")
	local ok, res
	if dm == "client" then
		local client = (sim.clients or {})[1]
		if not client then
			error("no client available (use --players 1 or more)")
		end
		ok, res = pcall(function()
			return table.pack(client:eval(code))
		end)
	else
		ok, res = pcall(function()
			return table.pack(sim:evalServer(code))
		end)
	end
	local errors = listFrom(sim, "getErrors", "errors")
	local err
	if not ok then
		err = tostring(res)
	elseif #errors > errorsBefore then
		err = entryText(errors[#errors])
	end
	if err == nil then
		local parts = {}
		for i = 1, res.n do
			table.insert(parts, tostring(res[i]))
		end
		print(table.concat(parts, "\t"))
		return 0
	end
	print("error: " .. err)
	return 1
end

function commands.inspect(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim inspect <projectPath> [options]")
	end
	local SimWorld = loadSimWorld()
	local fps = toNumber(parsed.opts.fps, 30)
	local seconds = toNumber(parsed.opts.seconds, 2)
	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed, { fps = fps }))
	stepFor(sim, seconds, fps)

	local scenarioResult = nil
	if parsed.opts.scenario then
		local okRun, res = runScenario(parsed.opts.scenario, scenarioContext(SimWorld, projectPath, parsed, sim))
		scenarioResult = { ok = okRun and res ~= false, error = if not okRun then tostring(res) elseif res == false then "scenario returned false" else nil }
	end
	local actResult = applyActions(sim, parsed, fps)

	local data = loadAgentTools().inspect(sim, {
		filter = parsed.opts.filter,
		maxGui = toNumber(parsed.opts["max-gui"], 80),
		audit = parsed.opts.audit == true,
	}) or {}
	data.ok = (actResult == nil or actResult.ok) and (scenarioResult == nil or scenarioResult.ok)
	if actResult then
		data.act = actResult
	end
	if scenarioResult then
		data.scenario = scenarioResult
	end

	pcall(function()
		sim:destroy()
	end)

	if parsed.opts.json then
		emitJson(data)
	else
		print("[rbxsim inspect] " .. projectPath)
		print(serde.encode("json", data, false))
	end

	local failed = (actResult ~= nil and not actResult.ok) or (scenarioResult ~= nil and not scenarioResult.ok)
	return if failed then 1 else 0
end

function commands.diff(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim diff <projectPath> [options]")
	end
	if not parsed.lists.overlay or #parsed.lists.overlay == 0 then
		error("usage: rbxsim diff <projectPath> --overlay <dir>...")
	end
	local SimWorld = loadSimWorld()
	local fps = toNumber(parsed.opts.fps, 30)
	local seconds = toNumber(parsed.opts.seconds, 2)

	local baseParsed = {
		opts = parsed.opts,
		lists = {
			["fail-assets"] = parsed.lists["fail-assets"],
			["fail-datastore"] = parsed.lists["fail-datastore"],
		},
		positional = parsed.positional,
	}

	local function bootAndRun(p)
		local sim = bootWorld(SimWorld, projectPath, bootOptions(p, { fps = fps }))
		stepFor(sim, seconds, fps)
		local scenarioResult = nil
		if p.opts.scenario then
			local okRun, res = runScenario(p.opts.scenario, scenarioContext(SimWorld, projectPath, p, sim))
			scenarioResult = { ok = okRun and res ~= false, error = if not okRun then tostring(res) elseif res == false then "scenario returned false" else nil }
		end
		local actResult = applyActions(sim, p, fps)
		return sim, scenarioResult, actResult
	end

	local baseSim = bootAndRun(baseParsed)
	local patchSim, patchScenario, patchAct = bootAndRun(parsed)

	local d = loadAgentTools().diff(baseSim, patchSim, {
		resolutions = parsed.opts.resolutions,
	}) or {}
	d.regressions = d.regressions or {}
	if patchScenario and not patchScenario.ok then
		table.insert(d.regressions, "scenario: " .. tostring(patchScenario.error))
		d.ok = false
	end
	if patchAct and not patchAct.ok then
		table.insert(d.regressions, "act: " .. tostring(patchAct.error or "unknown error"))
		d.ok = false
	end

	local captureDir = parsed.opts["capture-dir"]
	if captureDir then
		local outDir = string.gsub(normalize(captureDir), "/+$", "")
		if not fs.isDir(outDir) then
			fs.writeDir(outDir)
		end
		local basePng = outDir .. "/baseline.png"
		local patchPng = outDir .. "/patched.png"
		local diffPng = outDir .. "/diff.png"
		local rBase = captureOne(baseSim, basePng, { view = "client:1" })
		local rPatch = captureOne(patchSim, patchPng, { view = "client:1" })
		if rBase.ok and rPatch.ok then
			local okExec, execRes = pcall(process.exec, findPython(), { rbxsimRoot .. "/renderer/render.py", "--diff", basePng, patchPng, "--out", diffPng })
			if okExec and execRes.ok then
				local okJson, visual = pcall(serde.decode, "json", execRes.stdout)
				if okJson and type(visual) == "table" then
					d.visualDiff = visual
				end
			end
		end
	end

	pcall(function()
		baseSim:destroy()
	end)
	pcall(function()
		patchSim:destroy()
	end)

	if parsed.opts.json then
		emitJson(d)
	else
		print(string.format("[rbxsim diff] %s", projectPath))
		print(string.format("  ok: %s", if d.ok then "true" else "false"))
		print(string.format("  regressions: %d", #d.regressions))
		for _, r in d.regressions do
			print("    - " .. tostring(r))
		end
		if d.visualDiff then
			print(string.format(
				"  visualDiff: changed=%s/%s (%s%%)",
				tostring(d.visualDiff.changedPixels),
				tostring(d.visualDiff.totalPixels),
				tostring(d.visualDiff.changedPercent)
			))
		end
	end
	return if d.ok then 0 else 1
end

function commands.fuzz(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim fuzz <projectPath> [options]")
	end
	local SimWorld = loadSimWorld()
	local fps = toNumber(parsed.opts.fps, 30)
	local seconds = toNumber(parsed.opts.seconds, 2)
	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed, { fps = fps }))
	stepFor(sim, seconds, fps)

	local res = loadAgentTools().fuzz(sim, {
		seed = toNumber(parsed.opts.seed, 1),
		steps = toNumber(parsed.opts.steps, 15),
		exploitRemotes = parsed.opts["exploit-remotes"] == true,
		churnPlayers = parsed.opts["no-churn"] ~= true,
	})

	pcall(function()
		sim:destroy()
	end)

	if parsed.opts.json then
		emitJson(res)
	else
		print(string.format("[rbxsim fuzz] %s", projectPath))
		print(string.format("  ok: %s", if res.ok then "true" else "false"))
		print(string.format(
			"  seed=%s | actionsRun=%s | buttonsClicked=%s | remotesFuzzed=%s",
			tostring(res.seed),
			tostring(res.actionsRun),
			tostring(res.buttonsClicked),
			tostring(res.remotesFuzzed)
		))
		if res.crashes and #res.crashes > 0 then
			for _, c in res.crashes do
				print("  CRASH: " .. tostring(c))
			end
		end
		if res.playerChurnErrors and res.playerChurnErrors > 0 then
			print(string.format("  playerChurnErrors: %s", tostring(res.playerChurnErrors)))
		end
	end
	return if res.ok then 0 else 1
end

---------------------------------------------------------------------------
-- Main
---------------------------------------------------------------------------

local function main(): number
	local ok, parsed = pcall(parseArgs, process.args)
	if not ok then
		print("rbxsim: " .. tostring(parsed))
		return 2
	end
	local name = parsed.positional[1]
	if parsed.opts.help or name == nil or name == "help" then
		print(USAGE)
		return 0
	end
	local command = commands[name]
	if not command then
		print("rbxsim: unknown command '" .. tostring(name) .. "'\n")
		print(USAGE)
		return 2
	end
	local success, code = pcall(command, parsed)
	if not success then
		print("rbxsim: " .. tostring(code))
		return 1
	end
	return code
end

local exitCode = main()
if exitCode >= 0 then
	process.exit(exitCode)
end
