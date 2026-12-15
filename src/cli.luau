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

local REPEATABLE = { overlay = true, ["fail-assets"] = true }
local BOOLEAN = { profile = true, json = true, ["debug-ui"] = true, help = true, ["allow-errors"] = true }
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
			else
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
  rbxsim boot    <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]...
                           [--profile] [--audit-resolutions 1280x720,844x390] [--json]
  rbxsim test    <project> <scenario.luau> [--players N] [--overlay DIR]... [--fail-assets PAT]...
                           [--profile] [--allow-errors] [--json]
  rbxsim capture <project> [--seconds S] [--fps N] [--players N] [--view client:1] [--resolution 1280x720]
                           [--overlay DIR]... [--script scenario.luau] [--png out.png | --out out.png]
                           [--sheet sheet.png] [--cols N] [--mp4 out.mp4] [--debug-ui]
  rbxsim serve   <project> [--port N] [--players N] [--overlay DIR]...
  rbxsim eval    <project> [--dm server|client] [--code "..." | -f file.luau] [--seconds S]
  rbxsim --help

Scenario scripts receive one argument, a table:
  { SimWorld, projectPath, rbxsimRoot, args, sim, boot(opts), capture(sim, outPng, opts), render(snapshotPath, opts) }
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
	local result = process.exec(findPython(), args)
	return { ok = result.ok, code = result.code, stdout = result.stdout, stderr = result.stderr }
end

-- Captures one snapshot of `view` after the sim's current state and renders it to a PNG.
local function captureOne(sim: any, outPng: string, opts: any): any
	local Snapshot = require("./visual/Snapshot")
	opts = opts or {}
	local jsonPath = string.gsub(outPng, "%.png$", "") .. ".snapshot.json"
	fs.writeFile(jsonPath, serde.encode("json", Snapshot.capture(sim, opts.view)))
	local r = render(jsonPath, { png = outPng, width = opts.width, height = opts.height, debugUi = opts.debugUi })
	if not opts.keepSnapshot then
		pcall(fs.removeFile, jsonPath)
	end
	return r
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

function commands.test(parsed): number
	local projectPath, scenarioPath = parsed.positional[2], parsed.positional[3]
	if not projectPath or not scenarioPath then
		error("usage: rbxsim test <projectPath> <scenarioScript.luau> [options]")
	end
	local SimWorld = loadSimWorld()
	local started = os.clock()
	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed))
	local ctx = scenarioContext(SimWorld, projectPath, parsed, sim)

	local chunk = luau.load(fs.readFile(scenarioPath), {
		debugName = scenarioPath,
		environment = { require = require },
	})
	local ok, res = pcall(chunk, ctx)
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
		local chunk = luau.load(fs.readFile(parsed.opts.script), {
			debugName = parsed.opts.script,
			environment = { require = require },
		})
		chunk(scenarioContext(SimWorld, projectPath, parsed, sim))
	end

	local framesPath = tempDir() .. string.format("/rbxsim_frames_%d.jsonl", os.time())
	local lines = {}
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
	local handle = Server.start(sim, {
		port = math.floor(toNumber(parsed.opts.port, 0)),
		fps = opts.fps,
		reboot = function()
			return bootWorld(SimWorld, projectPath, bootOptions(parsed))
		end,
	})
	handle.play()
	print("[rbxsim] press Ctrl+C to stop")
	-- net.serve keeps the Lune process alive until interrupted.
	return -1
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
