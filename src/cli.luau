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
local stdio = require("@lune/stdio")
local task = require("@lune/task")

---------------------------------------------------------------------------
-- Watchdog
---------------------------------------------------------------------------

-- A game script with `while true do end` never gives control back, and a scenario that yields
-- forever makes Lune exit 0 with no output. Neither can be seen from inside the process, so
-- simulation commands run in a child that must finish through `process.exit(code + DONE)` after writing its done file.
-- The file is what tells our own exit from a scenario that calls `process.exit(64)` itself.
local DONE = 64
local DEFAULT_TIMEOUT = 600
local CAPTURE_TIMEOUT = 3600 -- rendering a long MP4 is slow, not stuck
local SUPERVISED = { gate = true, diff = true, fuzz = true, inspect = true, boot = true, test = true, capture = true, eval = true }

-- If this supervisor is killed (by an agent's own time limit, say), nobody is left to stop a child
-- stuck in a loop. src/reaper.luau waits on a pipe that closes when we die, then ends that child.
local function doneFile(tag: string): string
	return (process.env.TEMP or process.env.TMP or (if process.os == "windows" then "." else "/tmp")) .. "/rbxsim-runs/" .. tag .. ".done"
end
-- Fixed before a scenario can change TEMP.
local ownRun = table.find(process.args, "--_run")
local ownDoneFile = if ownRun and table.find(process.args, "--_supervised") then doneFile(process.args[ownRun + 1]) else nil

local REAPER_DELAY = 2 -- most runs are over by then and never pay for it
local function startReaper(program: string, tag: string): any
	local source = string.gsub(string.gsub(debug.info(1, "s"), "\\", "/"), "[^/]*$", "")
	local reaper = process.create(program, { "run", source .. "reaper.luau" })
	reaper.stdin:write(tag .. "\n")
	return reaper
end

-- Runs a CLI child process, killing it after `seconds` (0 = never). Launch failures raise.
-- Unless `finished` says the child reached its verdict, the reaper ends what it had started and removes its files.
local function runLimited(program: string, args: { string }, extraEnv: any, seconds: number, finished: (number, string) -> boolean, onChunk: ((string, boolean) -> ())?): any
	local tag = string.format("rbxsim-run-%d-%d-%d", os.time(), math.random(1, 1e9), math.floor(os.clock() * 1e6) % 1e9)
	args = table.clone(args)
	table.insert(args, "--_run")
	table.insert(args, tag)
	pcall(function()
		fs.writeDir((string.gsub(doneFile(tag), "/[^/]*$", "")))
		fs.writeFile(doneFile(tag), "")
	end)
	local child = process.create(program, args, { env = extraEnv })
	local reaper = nil
	local reaperTimer = task.delay(REAPER_DELAY, function()
		local ok, started = pcall(startReaper, program, tag)
		reaper = if ok then started else nil
	end)
	local out = { stdout = {}, stderr = {} }
	local open, timedOut, reaping = 2, false, false
	for name, parts in out do
		task.spawn(function()
			while true do
				local ok, chunk = pcall(function() return child[name]:read() end)
				if not ok or chunk == nil or chunk == "" then break end
				if onChunk then pcall(onChunk, chunk, name == "stderr") end
				table.insert(parts, chunk)
			end
			open -= 1
		end)
	end
	local timer = if seconds > 0 then task.delay(seconds, function()
		timedOut = true
		pcall(function() child:kill() end)
	end) else nil
	local status = child:status()
	if timer then pcall(task.cancel, timer) end
	pcall(task.cancel, reaperTimer)
	local done = not timedOut and finished(status.code, tag)
	pcall(fs.removeFile, doneFile(tag))
	if done then
		if reaper then pcall(function() reaper:kill() end) end
	else
		if not reaper then
			local ok, started = pcall(startReaper, program, tag)
			reaper = if ok then started else nil
		end
		if reaper then
			reaping = true
			task.spawn(function()
				pcall(function()
					reaper.stdin:close()
					reaper:status()
				end)
				reaping = false
			end)
		end
	end
	-- A grandchild (python, ffmpeg) can hold the pipe after a kill, so do not wait on it for long.
	local deadline = os.clock() + (if timedOut then 1 else 30)
	while open > 0 and os.clock() < deadline do task.wait(0.01) end
	deadline = os.clock() + 15
	while reaping and os.clock() < deadline do task.wait(0.01) end
	return { code = status.code, done = done, timedOut = timedOut, stdout = table.concat(out.stdout), stderr = table.concat(out.stderr) }
end

local function timeoutSeconds(): number
	local at = table.find(process.args, "--timeout")
	local default = if process.args[if process.args[1] == "--" then 2 else 1] == "capture" then CAPTURE_TIMEOUT else DEFAULT_TIMEOUT
	local seconds = tonumber(if at then process.args[at + 1] else default)
	-- Bad values are reported by parseArgs in the child.
	return if seconds and seconds >= 0 and seconds < 1e9 then seconds else default
end

local function hasVerdict(code: number, tag: string): boolean
	if code < DONE or code >= DONE + 8 then return false end
	local ok, text = pcall(fs.readFile, doneFile(tag))
	return not ok or text ~= "" -- no file: TEMP cannot be written, so only the exit code is left
end

local function launchChild(args: { string }, seconds: number, onChunk: ((string, boolean) -> ())?): (boolean, any)
	local ok, res = pcall(runLimited, process.env.RBXSIM_LUNE or "lune", args, {}, seconds, hasVerdict, onChunk)
	if ok then return ok, res end
	return pcall(runLimited, (process.env.USERPROFILE or "") .. "/.local/bin/lune.exe", args, {}, seconds, hasVerdict, onChunk)
end

local function verdictOf(res: any, seconds: number): (number?, string?)
	if res.done then return res.code - DONE, nil end
	return nil, if res.timedOut
		then string.format("timed out after %gs: a script loops without yielding, or a scenario never finishes (raise --timeout S; `gate --isolate` names the script)", seconds)
		elseif res.code == 0 then "run ended without a result: the scenario or an action yielded and was never resumed"
		elseif res.code >= DONE and res.code < DONE + 8 then string.format("a script ended the run itself with process.exit(%d)", res.code)
		else string.format("run crashed (exit %d)", res.code)
end

local function supervise()
	local function has(flag) return table.find(process.args, flag) ~= nil end
	local first = if process.args[1] == "--" then 2 else 1
	if not SUPERVISED[process.args[first] or ""] or has("--_supervised") or has("--_isolated-worker")
		or has("--isolate") or has("--help") or has("-h") or has("--jobs") then
		return
	end
	local source = string.gsub(debug.info(1, "s"), "%.luau$", "") .. ".luau"
	local args = table.move(process.args, first, #process.args, 4, { "run", source, "--" })
	table.insert(args, "--_supervised")
	local json, seconds = has("--json"), timeoutSeconds()
	local ok, res = launchChild(args, seconds, function(chunk, isErr)
		if isErr then stdio.ewrite(chunk) elseif not json then stdio.write(chunk) end
	end)
	if not ok then return end -- no Lune to launch: run unsupervised in this process
	local code, message = verdictOf(res, seconds)
	if code then
		if json then pcall(stdio.write, res.stdout) end
		process.exit(code)
	end
	if json then
		pcall(print, require("@lune/serde").encode("json", { ok = false, error = message, timedOut = res.timedOut,
			stderr = if res.stderr ~= "" then string.sub(res.stderr, 1, 800) else nil }, true))
	else
		pcall(print, "rbxsim: " .. message)
	end
	process.exit(1)
end
supervise()

local Datatypes = require("./core/Datatypes")
local serde = require("@lune/serde")
local Json = require("./core/Json")
local Bytecode = require("./core/Bytecode")
local Fingerprint = require("./engine/Fingerprint")
local ProjectLoader = require("./engine/ProjectLoader")

local VERSION = "0.9.0"
local runEpoch = os.time()
local bootedWorld = false
local scenarioExercised = false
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
local cachedBuild
local function buildInfo()
	if not cachedBuild then
		local function git(args)
			local ok, result = pcall(process.exec, "git", args, { cwd = rbxsimRoot })
			return if ok and result.ok then result.stdout:match("^%s*(.-)%s*$") else nil
		end
		-- A stable mirror may itself sit inside an unrelated Git checkout.
		local sha, dirty
		if fs.isDir(rbxsimRoot .. "/.git") or fs.isFile(rbxsimRoot .. "/.git") then
			sha = git({ "rev-parse", "--short", "HEAD" })
			local status = sha and sha ~= "" and git({ "status", "--porcelain" })
			if status then dirty = status ~= "" end
		end
		if dirty == nil then
			local ok, build = pcall(function()
				return serde.decode("json", fs.readFile(rbxsimRoot .. "/BUILD.json"))
			end)
			if ok and type(build) == "table" and type(build.sha) == "string" and build.sha:match("^%x+$")
				and type(build.dirty) == "boolean" then
				sha, dirty = build.sha, build.dirty
			else
				sha = "unknown"
			end
		end
		cachedBuild = { version = VERSION, sha = sha, dirty = dirty }
	end
	return cachedBuild
end

---------------------------------------------------------------------------
-- Argument parsing
---------------------------------------------------------------------------

local REPEATABLE = {
	overlay = true,
	["fail-assets"] = true,
	["fail-datastore"] = true,
	act = true,
	["allow-remote"] = true,
	["deny-remote"] = true,
	["against-flag"] = true,
}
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
	["no-hud"] = true,
	overview = true,
	["exploit-remotes"] = true,
	["no-churn"] = true,
	version = true,
	["strict-waits"] = true,
	["strict-perf"] = true,
	strict = true,
	["fuzz-remotes"] = true,
	["diff-overlay"] = true,
	["diff-act"] = true,
	["no-studio"] = true,
	prod = true,
	isolate = true,
	["trace-loads"] = true,
	["allow-missing-analyzer"] = true,
	["_isolated-worker"] = true,
	_supervised = true,
	console = true,
	["device-matrix"] = true,
	["audit-map"] = true,
	["strict-map"] = true,
	["audit-vfx"] = true,
	["audit-geometry"] = true,
	["strict-geometry"] = true,
	["highlight-geom"] = true,
	["all-viewports"] = true,
	["no-smoke"] = true,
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
	["map-sheet"] = true,
	["anim-sheet"] = true,
	["vfx-sheet"] = true,
	["viewport-sheet"] = true,
	["geom-budget"] = true,
	frames = true,
	step = true,
	["signal-behavior"] = true,
	["max-frame-instances"] = true,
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
	epoch = true,
	["max-gui"] = true,
	baseline = true,
	["write-baseline"] = true,
	["fuzz-steps"] = true,
	["remote-types"] = true,
	["probe-module"] = true,
	["chunk-warn-lines"] = true,
	["chunk-warn-kb"] = true,
	["_diag-dir"] = true,
	_run = true,
	timeout = true,
	["against-flag"] = true,
	["allow-remote"] = true,
	["deny-remote"] = true,
	jobs = true,
}
local SHORT = { h = "help", f = "file" }

local FREE_VALUE_OPTS = {
	["against-flag"] = true,
	code = true,
	act = true,
	filter = true,
	["fail-assets"] = true,
	["fail-datastore"] = true,
	["allow-remote"] = true,
	["deny-remote"] = true,
}

-- name -> { minimum, integer?, exclusive? }. A typo such as `--seconds 6s` must not fall back to the default.
local NUMERIC = {
	players = { 0, true }, fps = { 0, false, true }, seconds = { 0 }, port = { 0, true }, frames = { 1, true },
	step = { 0, false, true }, cols = { 1, true }, latency = { 0 }, steps = { 0, true }, ["fuzz-steps"] = { 0, true },
	seed = { -math.huge, true }, epoch = { 0, true }, ["max-gui"] = { 0, true }, ["analyze-max"] = { 0, true }, timeout = { 0 },
	["max-frame-instances"] = { 0, true }, ["max-frame-descendants"] = { 0 }, ["max-avg-step-ms"] = { 0 },
	["chunk-warn-lines"] = { 0, true }, ["chunk-warn-kb"] = { 0 }, ["geom-budget"] = { 0, true }, jobs = { 1, true },
}

local function checkNumber(name: string, value: string)
	local rule = NUMERIC[name]
	if not rule then return end
	local n = tonumber(value)
	if n and n == n and math.abs(n) < math.huge and n >= rule[1] and not (rule[3] and n <= rule[1]) and not (rule[2] and n % 1 ~= 0) then
		return
	end
	local kind = (if rule[2] then "an integer" else "a number")
		.. (if rule[1] == -math.huge then "" else string.format(" %s %d", if rule[3] then ">" else ">=", rule[1]))
	error(string.format("option --%s expects %s, got '%s'", name, kind, value), 0)
end

local function optionSet(...: string): { [string]: boolean }
	local out = {}
	for _, names in { ... } do
		for name in string.gmatch(names, "%S+") do out[name] = true end
	end
	return out
end

local COMMON = "players seconds fps overlay fail-assets fail-datastore latency no-studio prod seed epoch signal-behavior "
	.. "trace-loads chunk-warn-lines chunk-warn-kb profile resolution json help version timeout _supervised _run"
-- Options each command reads. Any other known option is an error: `gate --exploit-remotes` used to
-- pass without fuzzing anything. `test` is absent because scenarios may read any option from ctx.args.
local COMMAND_OPTIONS = {
	gate = optionSet(COMMON, "resolutions analyze analyze-scope analyze-max strict-analyze luau-lsp allow-missing-analyzer",
		"mobile-touch scenario capture-dir no-telemetry view max-frame-descendants max-avg-step-ms max-frame-instances",
		"audit-map strict-map audit-vfx audit-geometry strict-geometry highlight-geom geom-budget all-viewports no-smoke",
		"strict-ui strict-waits strict-perf strict act baseline write-baseline",
		"diff-overlay fuzz-remotes fuzz-steps steps allow-remote deny-remote remote-types probe-module isolate",
		"console device-matrix _isolated-worker _diag-dir"),
	inspect = optionSet(COMMON, "scenario act diff-act filter max-gui audit no-telemetry view"),
	diff = optionSet(COMMON, "against-flag scenario act resolutions capture-dir no-telemetry view"),
	fuzz = optionSet(COMMON, "steps fuzz-steps exploit-remotes no-churn allow-remote deny-remote remote-types act no-telemetry view"),
	boot = optionSet(COMMON, "audit-resolutions"),
	capture = optionSet(COMMON, "view script overview png out sheet cols mp4 debug-ui no-telemetry no-hud act map-sheet",
		"anim-sheet vfx-sheet viewport-sheet highlight-geom all-viewports frames step"),
	eval = optionSet(COMMON, "dm code file"),
	serve = optionSet(COMMON, "port watch no-watch view"),
	proto = optionSet("template port force help version"),
	selftest = optionSet("help version"),
}
-- Options that only shape how --probe-module loads the module; anything else asks for a real gate run.
local PROBE_ONLY = optionSet("probe-module json overlay no-studio prod seed epoch signal-behavior trace-loads chunk-warn-lines",
	"chunk-warn-kb profile isolate timeout _supervised _run _isolated-worker _diag-dir")
local MAX_POSITIONAL = { gate = 2, inspect = 2, diff = 2, fuzz = 2, boot = 2, test = 3, capture = 2, eval = 2, serve = 2, proto = 2, selftest = 1 }

local function checkCommandArgs(name: string, parsed: any)
	local allowed = COMMAND_OPTIONS[name]
	for option in parsed.given do
		if allowed and not allowed[option] then
			local hint = if name == "capture" and option == "scenario" then " (use --script FILE)"
				elseif name == "gate" and option == "exploit-remotes" then " (use --fuzz-remotes)" else ""
			error(string.format("option --%s has no effect on '%s'%s", option, name, hint), 0)
		end
	end
	local extra = parsed.positional[(MAX_POSITIONAL[name] or math.huge) + 1]
	if extra and not (name == "test" and parsed.given.jobs) then
		error(string.format("unexpected argument '%s' (quote paths that contain spaces%s)", extra,
			if name == "test" then "; add --jobs N to run several scenarios" else ""), 0)
	end
end

local function parseArgs(argv: { string })
	local parsed = { positional = {}, opts = {}, lists = {}, given = {}, optionArgs = {} }
	local i = 1
	if argv[1] == "--" then
		i = 2
	end
	while i <= #argv do
		local arg = argv[i]
		local name = string.match(arg, "^%-%-([%w%-_]+)$")
		if not name then
			if string.sub(arg, 1, 2) == "--" and arg ~= "--" then
				error("unsupported option syntax '" .. arg .. "' (use --flag value)")
			end
			local short = string.match(arg, "^%-(%a)$")
			if short then
				name = SHORT[short] or short
			end
		end
		if name then
			parsed.given[name] = true
			if BOOLEAN[name] then
				parsed.opts[name] = true
			elseif VALUE_OPTS[name] then
				i += 1
				local value = argv[i]
				local candFlag = if value then string.match(value, "^%-%-([%w%-_]+)$") else nil
				local isKnownFlag = candFlag ~= nil and (BOOLEAN[candFlag] == true or VALUE_OPTS[candFlag] == true)
				if value == nil or (name ~= "against-flag" and isKnownFlag) or (not FREE_VALUE_OPTS[name] and string.sub(value, 1, 2) == "--") then
					error("option --" .. name .. " expects a value")
				end
				checkNumber(name, value)
				if REPEATABLE[name] then
					parsed.lists[name] = parsed.lists[name] or {}
					table.insert(parsed.lists[name], value)
				else
					parsed.opts[name] = value
				end
			else
				error("unknown option --" .. name)
			end
			if name ~= "jobs" then
				table.insert(parsed.optionArgs, arg)
				if VALUE_OPTS[name] then table.insert(parsed.optionArgs, argv[i]) end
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
                           [--luau-lsp PATH] [--strict-analyze] [--mobile-touch] [--act STR]...
                           [--audit-map] [--strict-map] [--audit-vfx] [--audit-geometry] [--strict-geometry]
                           [--geom-budget N] [--all-viewports] [--highlight-geom] [--signal-behavior immediate|deferred]
                           [--max-frame-instances N] [--no-smoke]
                           [--max-frame-descendants N] [--max-avg-step-ms N] [--strict-ui] [--strict-waits]
                           [--strict-perf] [--strict] [--baseline none|boot|FILE] [--write-baseline FILE]
                           [--fuzz-remotes] [--fuzz-steps N] [--seed N] [--diff-overlay] [--probe-module PATH]
                           [--isolate] [--chunk-warn-lines N] [--chunk-warn-kb N] [--console] [--device-matrix]
                           [--no-studio|--prod] [--json]
  rbxsim boot    <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]...
                           [--profile] [--audit-resolutions 1280x720,844x390] [--no-studio|--prod] [--json]
  rbxsim test    <project> <scenario.luau> [--players N] [--overlay DIR]... [--fail-assets PAT]...
                           [--profile] [--allow-errors] [--json]
  rbxsim test    <project> <a.luau> <b.luau>... --jobs N   (N scenarios at a time, at most 4, a process each)
  rbxsim capture <project> [--seconds S] [--fps N] [--players N] [--view client:1] [--resolution 1280x720]
                           [--overlay DIR]... [--script scenario.luau] [--png out.png | --out out.png]
                           [--map-sheet out.png | --anim-sheet out.png | --vfx-sheet out.png | --viewport-sheet out.png]
                           [--frames N] [--step S] [--sheet sheet.png] [--cols N] [--mp4 out.mp4]
                           [--debug-ui] [--highlight-geom] [--all-viewports] [--no-telemetry] [--no-hud] [--overview]
                           --map-sheet defaults to --view server. --no-hud hides screen GUI in client captures.
  rbxsim inspect <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]...
                           [--fail-datastore PAT]... [--latency MS] [--scenario FILE] [--act STR]... [--diff-act]
                           [--filter TEXT] [--max-gui N] [--audit] [--no-studio|--prod] [--json]
  rbxsim diff    <project> (--overlay DIR... | --against-flag "<opt> [val]"...) [--players N] [--seconds S]
                           [--fps N] [--latency MS] [--scenario FILE] [--act STR]... [--resolutions WxH,WxH]
                           [--capture-dir DIR] [--no-studio|--prod] [--json]
  rbxsim fuzz    <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--seed N]
                           [--steps N] [--fuzz-steps N] [--act STR]... [--exploit-remotes] [--no-churn]
                           [--allow-remote PAT]... [--deny-remote PAT]... [--remote-types all|event|function]
                           [--latency MS] [--no-studio|--prod] [--json]
  rbxsim serve   <project> [--port N] [--players N] [--overlay DIR]... [--no-watch]
  rbxsim eval    <project> [--dm server|client] [--code "..." | -f file.luau] [--seconds S]
  rbxsim --version
  rbxsim --help | rbxsim <command> --help

--epoch N starts the simulated clock (os.time, DateTime.now, GetServerTimeNow) at that unix time instead of now, so a
run can be repeated exactly. A failed run prints the value it used; --json results carry it as meta.epoch.

gate, diff, fuzz, inspect, boot, test, capture and eval stop after --timeout S (default 600, capture 3600, 0 = never) and exit 1.

gate --analyze defaults to "touched" with --overlay, otherwise "all". It checks Luau files under Rojo $path roots.
  "touched" checks overlay files or git-changed/untracked files and ignores untouched diagnostics.
  --strict-analyze fails on warnings. --luau-lsp PATH pins the binary (also configurable via RBXSIM_LUAU_LSP).
gate --mobile-touch uses touch input for audits below 900px wide and the mobile capture.
gate --scenario runs a scenario (same context as `test`) after boot, before the UI audit and captures.
gate --console adds Xbox 1280x720 + PS5 1920x1080 console audits (tv_overscan, console_small_text) and captures.
gate --device-matrix audits and captures desktop_1280x720, tablet_1024x768, phone_notch_844x390, phone_se_667x375,
  console_xbox_1280x720 and console_ps5_1920x1080 with touch (notch_unsafe, thumbstick_overlap) and console rules;
  --json adds a deviceMatrix array. Device audits join the UI baseline and --strict-ui like resolution audits.

Scenario scripts receive one argument, a table:
  { SimWorld, projectPath, rbxsimRoot, args, sim, boot(opts), capture(sim, outPng, opts),
    captureLater(sim, outPng, opts), render(snapshotPath, opts) }

--act STR runs semicolon-separated simulator actions after boot; repeatable on inspect, gate, capture, diff, and fuzz.
--latency MS injects per-step latency (ms). --fail-datastore PAT fails DataStore reads/writes matching PAT (repeatable).
]]

-- Focused per-command usage printed by `rbxsim <command> --help`.
local COMMAND_HELP = {
	gate = [[
rbxsim gate - pre-Studio quality gate

Usage:
  rbxsim gate <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]...
          [--resolutions 1280x720,800x450,667x375] [--analyze] [--analyze-scope touched|all] [--analyze-max N]
          [--strict-analyze] [--luau-lsp PATH] [--allow-missing-analyzer] [--mobile-touch] [--scenario FILE]
          [--capture-dir DIR] [--no-telemetry] [--max-frame-descendants N] [--max-avg-step-ms N]
          [--audit-map] [--strict-map] [--audit-vfx] [--audit-geometry] [--strict-geometry]
          [--geom-budget N] [--all-viewports] [--highlight-geom] [--signal-behavior immediate|deferred]
          [--max-frame-instances N] [--no-smoke]
          [--strict-ui] [--strict-waits] [--strict-perf] [--strict] [--act STR]... [--latency MS]
          [--fail-datastore PAT]... [--baseline none|boot|FILE] [--write-baseline FILE]
          [--diff-overlay] [--fuzz-remotes] [--fuzz-steps N] [--allow-remote PAT]... [--deny-remote PAT]...
          [--remote-types all|event|function] [--probe-module PATH] [--isolate] [--seed N]
          [--chunk-warn-lines N] [--chunk-warn-kb N] [--console] [--device-matrix] [--no-studio] [--prod] [--json]

--console audits + captures console_xbox_1280x720 and console_ps5_1920x1080 (10ft rules: tv_overscan,
console_small_text). --device-matrix audits + captures desktop_1280x720, tablet_1024x768,
phone_notch_844x390, phone_se_667x375 and both consoles; touch presets add notch_unsafe and
thumbstick_overlap. --json reports them under deviceMatrix.

Fails on: analyze errors (--analyze), a failed scenario/act, runtime errors, new UI issues (--strict-ui),
new hanging waits (--strict-waits), perf budget breaches (--strict-perf), diff regressions (--diff-overlay),
or fuzz crashes (--fuzz-remotes). --strict includes UI and waits. Only --strict-map fails on map issues.
--audit-vfx fails on errors. --strict-geometry fails on new geometry errors (severity == "error" only).
The 255 Highlight hard cap applies even without --strict-perf.
Always fails on: a syntax error in any mapped script (also one nobody requires), an --overlay that maps no file
into the project, no script running at all, and --timeout S (default 600; add --isolate to get the script's name).
]],
	inspect = [[
rbxsim inspect - boot and dump GUI, workspace, players, remotes and diagnostics

Usage:
  rbxsim inspect <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--fail-assets PAT]...
          [--fail-datastore PAT]... [--latency MS] [--scenario FILE] [--act STR]... [--diff-act]
          [--filter TEXT] [--max-gui N] [--audit] [--seed N] [--no-studio] [--prod] [--json]
]],
	diff = [[
rbxsim diff - baseline vs patched comparison

Usage:
  rbxsim diff <project> --overlay DIR... [--players N] [--seconds S] [--fps N] [--latency MS]
          [--scenario FILE] [--act STR]... [--resolutions WxH,WxH] [--capture-dir DIR]
          [--against-flag "<opt> [val]"]... [--seed N] [--no-studio] [--prod] [--json]

Either --overlay or --against-flag is required. --against-flag runs the baseline with those flags stripped
and the patched run with them applied, so you can diff the effect of a single flag without an overlay.
]],
	fuzz = [[
rbxsim fuzz - seeded UI / remote / player-churn fuzzer

Usage:
  rbxsim fuzz <project> [--players N] [--seconds S] [--fps N] [--overlay DIR]... [--seed N] [--steps N]
          [--fuzz-steps N] [--exploit-remotes] [--no-churn] [--allow-remote PAT]... [--deny-remote PAT]...
          [--remote-types all|event|function] [--act STR]... [--fail-datastore PAT]... [--fail-assets PAT]...
          [--latency MS] [--no-studio] [--prod] [--json]

Exits 1 on a crash. --act runs before fuzzing; a failed action exits 1 before any fuzzing happens.
]],
}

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
	w, h = tonumber(w), tonumber(h)
	if w < 1 or h < 1 or w > 16384 or h > 16384 then
		error("invalid resolution '" .. text .. "' (expected 1 to 16384 pixels a side)")
	end
	return w, h
end

local function parseResolutionList(spec: string): { { label: string, w: number, h: number } }
	local out = {}
	for res in string.gmatch(spec or "", "[^,]+") do
		local trimmed = string.match(res, "^%s*(.-)%s*$")
		if trimmed ~= "" then
			local w, h = parseResolution(trimmed)
			table.insert(out, { label = trimmed, w = w, h = h })
		end
	end
	if #out == 0 then
		error("invalid --resolutions '" .. tostring(spec) .. "' (expected comma-separated WxH)")
	end
	return out
end

local function bootOptions(parsed, extra: any?): any
	local behavior = (parsed.opts["signal-behavior"] or "immediate"):lower()
	assert(behavior == "immediate" or behavior == "deferred", "Expected --signal-behavior immediate|deferred")
	bootedWorld = true
	local opts = {
		epoch = toNumber(parsed.opts.epoch, runEpoch),
		signalBehavior = if behavior == "deferred" then "Deferred" else "Immediate",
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
	-- Global SimWorld wiring. --no-studio / --prod disable the Studio stub so `isStudio` is false.
	if parsed.opts["no-studio"] == true or parsed.opts.prod == true then
		opts.isStudio = false
	else
		opts.isStudio = true
	end
	if parsed.opts.seed then
		opts.seed = toNumber(parsed.opts.seed, 1)
	end
	if parsed.opts["trace-loads"] == true then
		opts.traceLoads = true
	end
	if parsed.opts["chunk-warn-lines"] then
		opts.chunkLineThreshold = math.floor(toNumber(parsed.opts["chunk-warn-lines"], 10000))
	end
	if parsed.opts["chunk-warn-kb"] then
		opts.chunkByteThreshold = math.floor(toNumber(parsed.opts["chunk-warn-kb"], 512)) * 1024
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

-- Fails (exit 1) before boot when an --overlay path is missing or patches nothing: `src/servr/x.luau` maps to
-- no Rojo $path, so the run would test the untouched project and report the patch as fine.
local function validateOverlays(parsed)
	local overlays = parsed.lists.overlay or {}
	for _, path in overlays do
		local abs = toAbsolute(path)
		if not (fs.isDir(abs) or fs.isFile(abs)) then
			error("overlay path does not exist: " .. path, 0)
		end
	end
	if #overlays == 0 then return end
	local ok, resolution = pcall(ProjectLoader.resolveOverlays, parsed.positional[2], overlays)
	if not ok then return end -- a broken project is reported by the boot
	local applied, skipped = 0, Json.array()
	for _, entry in resolution.files do
		if entry.inProject then
			applied += 1
		elseif string.match(entry.logicalPath, "%.luau?$") or string.match(entry.logicalPath, "%.rbxmx?$") then
			table.insert(skipped, entry.logicalPath)
		end
	end
	if applied == 0 then
		error("overlay changes nothing: no file maps into the project"
			.. (if #skipped > 0 then " (outside every $path: " .. table.concat(skipped, ", ", 1, math.min(5, #skipped)) .. ")" else ""), 0)
	end
	parsed.overlayReport = { applied = applied, skipped = skipped }
end

local function printOverlay(parsed)
	local report = parsed.overlayReport
	if report and #report.skipped > 0 then
		print(string.format("  overlay: %d file(s) applied, %d IGNORED (outside every project $path): %s",
			report.applied, #report.skipped, table.concat(report.skipped, ", ", 1, math.min(5, #report.skipped))))
	end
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

local function summarizeMeasuredWindow(rawMeasured: any): any?
	if type(rawMeasured) ~= "table" then
		return nil
	end
	local m = {
		maxFrameGetDescendants = rawMeasured.maxFrameGetDescendants or 0,
		avgStepMs = rawMeasured.avgStepMs or 0,
		p95StepMs = rawMeasured.p95StepMs or 0,
		maxStepMs = rawMeasured.maxStepMs or 0,
		steps = 0,
	}
	for _, key in { "maxFrameInstances", "totalInstancesCreated", "instancesByClass", "betweenFrameInstances",
		"peakResidentHighlights", "peakEnabledHighlights", "peakHighlightsPerView", "bulkMoveCalls", "bulkMoveParts", "peakParticles" } do
		m[key] = rawMeasured[key]
	end
	local samples = rawMeasured.stepSamplesMs
	if type(samples) == "table" and #samples > 0 then
		local sorted = table.clone(samples)
		table.sort(sorted)
		local sum = 0
		for _, ms in sorted do sum += ms end
		m.steps = #sorted
		m.avgStepMs = sum / #sorted
		m.p95StepMs = sorted[math.ceil(#sorted * 0.95)] or 0
		m.maxStepMs = sorted[#sorted] or 0
	end
	return m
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
		if type(raw.measured) == "table" then
			profile.measured = summarizeMeasuredWindow(raw.measured)
		end
	end
	return {
		simGaps = Json.array(sim:getSimGaps()),
		errors = Json.array(errors),
		logs = Json.array(logs),
		profile = profile,
		assets = { total = #assets, failed = Json.array(failedAssets) },
	}
end

local function printGaps(gaps)
	if not gaps or #gaps == 0 then return end
	print(string.format("SIM GAPS: %d missing APIs, coverage incomplete", #gaps))
	for _, gap in gaps do
		print(string.format("  %s (%d calls)", gap.message or (gap.className .. "." .. gap.member), gap.count))
	end
end

local function printSummary(summary: any, wantProfile: boolean, maxLogs: number?)
	printGaps(summary.simGaps)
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
	value.meta = table.clone(buildInfo())
	value.meta.scenarioExercised = scenarioExercised
	value.meta.epoch = runEpoch
	print(Json.encode(value, true))
end

local function reportError(message)
	message = string.gsub(tostring(message), "^[^\n]-[/\\]src[/\\]cli:%d+: ", "")
	if table.find(process.args, "--json") then
		emitJson({ ok = false, error = tostring(message) })
	else
		print("rbxsim: " .. tostring(message))
	end
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------

local pythonExe: string? = nil
local function findPython(): string
	if pythonExe then return pythonExe end
	for _, exe in { "python", "py", "python3" } do
		local ok, res = pcall(process.exec, exe, { "--version" })
		if ok and res.ok then
			pythonExe = exe
			return exe
		end
	end
	error("rbxsim: python not found on PATH (needed for renderer/render.py)", 0)
end

local function tempDir(): string
	return normalize(process.env.TEMP or process.env.TMP or (if process.os == "windows" then "." else "/tmp"))
end

local runFolder: string? = nil
local function runTemp(): string
	if not runFolder or not fs.isDir(runFolder) then
		local runs = toAbsolute(tempDir()) .. "/rbxsim-runs"
		fs.writeDir(runs)
		for _, name in fs.readDir(runs) do
			local started = tonumber(string.match(name, "^rbxsim%-run%-(%d+)%-"))
			if started and os.time() - started > 86400 then
				pcall(if fs.isFile(runs .. "/" .. name) then fs.removeFile else fs.removeDir, runs .. "/" .. name)
			end
		end
		local at = table.find(process.args, "--_run")
		local folder = runs .. "/" .. (if at then process.args[at + 1] else string.format("rbxsim-run-%d-%d", os.time(), math.random(1, 1e9)))
		fs.writeDir(folder)
		runFolder = folder
	end
	return runFolder :: string
end

-- Renderer processes waiting for this run's next picture. They end when their input closes, which it does when we exit.
local idleRenderers = {}
local function startRenderer(): any
	return process.create(findPython(), { rbxsimRoot .. "/renderer/render.py", "--serve" })
end

-- Lets Python start while the snapshot is written.
local function warmRenderer()
	if #idleRenderers > 0 then return end
	local ok, child = pcall(startRenderer)
	if ok then table.insert(idleRenderers, child) end
end

-- nil means no picture: the caller then starts a renderer of its own, which reports what is wrong.
local function askRenderer(args: { string }): any?
	local child = nil
	local ok, reply = pcall(function()
		child = table.remove(idleRenderers) or startRenderer()
		child.stdin:write(serde.encode("json", args) .. "\n")
		local text = ""
		repeat
			local chunk = child.stdout:read()
			assert(chunk and chunk ~= "", "the renderer ended")
			text ..= chunk
		until string.find(text, "\n", 1, true)
		return serde.decode("json", text)
	end)
	if ok then
		table.insert(idleRenderers, child)
	elseif child then
		pcall(function() child:kill() end)
	end
	return if ok and reply.ok then { ok = true, code = 0, stdout = reply.stdout, stderr = reply.stderr } else nil
end

-- Runs renderer/render.py on a snapshot json/jsonl file.
local function render(snapshotPath: string, opts: any): any
	opts = opts or {}
	local args = { "--input", snapshotPath }
	local function add(flag: string, value: any?)
		if value ~= nil then
			table.insert(args, flag)
			table.insert(args, tostring(value))
		end
	end
	add("--png", opts.png)
	add("--sheet", opts.sheet)
	add("--viewport-sheet", opts.viewportSheet)
	add("--cols", opts.cols)
	add("--max-frames", opts.maxFrames)
	add("--mp4", opts.mp4)
	add("--fps", opts.fps)
	add("--width", opts.width)
	add("--height", opts.height)
	add("--frame", opts.frame)
	if opts.debugUi then
		table.insert(args, "--debug-ui")
	end
	if opts.highlightGeom then
		table.insert(args, "--highlight-geom")
	end
	if opts.noTelemetry then
		table.insert(args, "--no-telemetry")
	end
	local picture = if opts.png and not opts.sheet and not opts.mp4 then askRenderer(args) else nil
	if picture then return picture end
	table.insert(args, 1, rbxsimRoot .. "/renderer/render.py")
	local result = process.exec(findPython(), args, { env = { TMPDIR = runTemp() } })
	return { ok = result.ok, code = result.code, stdout = result.stdout, stderr = result.stderr }
end

local snapshotCount = 0
local function writeSnapshot(sim: any, outPng: string, view: any, keep: boolean?, extraOpts: any?): string
	snapshotCount += 1
	local jsonPath = (if keep then string.gsub(outPng, "%.png$", "") else runTemp() .. "/" .. snapshotCount) .. ".snapshot.json"
	local Snapshot = require("./visual/Snapshot")
	local geom = extraOpts and extraOpts.highlightGeom
	local frame = if keep or geom then Snapshot.capture(sim, view) else nil
	if geom then Snapshot.attachGeomOverlay(frame, sim, view, extraOpts.geomReport) end
	fs.writeFile(jsonPath, if frame then serde.encode("json", frame) else Snapshot.PACKED .. Snapshot.capturePacked(sim, view))
	return jsonPath
end

local function ensureParent(path: string?)
	local parent = if path then string.match(normalize(path), "^(.+)/[^/]+$") else nil
	if parent and not fs.isDir(parent) then fs.writeDir(parent) end
end

local function captureOne(sim: any, outPng: string, opts: any): any
	opts = opts or {}
	local jsonPath = opts.snapshot
	local ok, r = pcall(function()
		ensureParent(outPng)
		if not jsonPath then warmRenderer() end
		jsonPath = jsonPath or writeSnapshot(sim, outPng, opts.view, opts.keepSnapshot, opts)
		return render(jsonPath, {
			png = outPng,
			width = opts.width,
			height = opts.height,
			debugUi = opts.debugUi,
			highlightGeom = opts.highlightGeom,
			noTelemetry = opts.noTelemetry,
		})
	end)
	if jsonPath and not opts.keepSnapshot then pcall(fs.removeFile, jsonPath) end
	if not ok then
		return { ok = false, code = -1, stdout = "", stderr = tostring(r) }
	end
	if r.ok and not fs.isFile(outPng) then
		r.ok, r.stderr = false, "Renderer produced no PNG: " .. outPng
	end
	return r
end

local pendingCaptures, runningCaptures = {}, 0
local function waitForCapture(outPng: string)
	local target = string.lower(toAbsolute(outPng))
	for _, entry in pendingCaptures do
		while entry.target == target and not entry.done do task.wait(0.01) end
	end
end

local function captureLater(sim: any, outPng: string, opts: any)
	opts = table.clone(opts or {})
	findPython()
	waitForCapture(outPng)
	ensureParent(outPng)
	if runningCaptures < 4 then warmRenderer() end
	opts.snapshot = writeSnapshot(sim, outPng, opts.view, opts.keepSnapshot, opts)
	while runningCaptures >= 4 do task.wait(0.01) end
	runningCaptures += 1
	local entry = { path = outPng, target = string.lower(toAbsolute(outPng)), done = false, result = nil }
	table.insert(pendingCaptures, entry)
	task.spawn(function()
		entry.result = captureOne(nil, outPng, opts)
		entry.done = true
		runningCaptures -= 1
	end)
	task.wait(0.02)
end

local function finishCaptures(): string?
	local failure = nil
	for _, entry in pendingCaptures do
		while not entry.done do task.wait(0.01) end
		if not entry.result.ok then
			failure = failure or string.format("captureLater %s failed: %s", entry.path, tostring(entry.result.stderr))
		end
	end
	table.clear(pendingCaptures)
	return failure
end

-- Loads the AI-agent tool suite (engine/AgentTools). Sibling Worker 1 creates it.
local function loadAgentTools(): any
	return require("./engine/AgentTools")
end

-- Runs --act action scripts against `sim` via AgentTools.runActions; nil when no --act given.
local function applyActions(sim: any, parsed, fps: number, opts: any?): any?
	if #(parsed.lists.act or {}) > 0 then
		opts = opts or {}
		scenarioExercised = true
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
	validateOverlays(parsed)
	local SimWorld = loadSimWorld()
	local fps = toNumber(parsed.opts.fps, 30)
	local seconds = toNumber(parsed.opts.seconds, 2)
	local started = os.clock()
	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed))
	local frames = stepFor(sim, seconds, fps)
	local wall = os.clock() - started

	local audits = {}
	if parsed.opts["audit-resolutions"] then
		for _, r in parseResolutionList(parsed.opts["audit-resolutions"]) do
			local issues = {}
			if #(sim.clients or {}) > 0 then
				issues = call(sim, "auditUI", 1, { viewport = Vector2.new(r.w, r.h) }) or {}
			end
			table.insert(audits, { resolution = r.label, issues = issues })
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
			simGaps = summary.simGaps,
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
		capture = function(world, outPng, opts)
			waitForCapture(outPng)
			return captureOne(world, outPng, opts)
		end,
		captureLater = captureLater,
		render = render,
	}
end

local function runScenario(scenarioPath: string, ctx: any): (boolean, any)
	scenarioExercised = true
	local ok, result = pcall(function()
		local src = string.gsub(fs.readFile(scenarioPath), "^\239\187\191", "")
		local bare = string.gsub(string.gsub(src, "%-%-%[(=*)%[.-%]%1%]", ""), "%-%-[^\n]*", "")
		assert(string.match(bare, "%S"), "scenario file is empty: " .. scenarioPath)
		local chunk = luau.load(src, {
			debugName = scenarioPath,
			environment = {
				require = require,
				-- stdout holds exactly one JSON document under --json.
				print = if table.find(process.args, "--json") then function(...)
					local words = {}
					for i = 1, select("#", ...) do words[i] = tostring((select(i, ...))) end
					stdio.ewrite(table.concat(words, "\t") .. "\n")
				end else print,
			},
		})
		local res = chunk(ctx)
		if type(res) == "function" then
			return res(ctx)
		end
		return res
	end)
	local failure = finishCaptures()
	if ok and failure then return false, failure end
	return ok, result
end

local function testMany(parsed): number
	local started = os.clock()
	local scenarios = table.move(parsed.positional, 3, #parsed.positional, 1, {})
	local jobs = math.min(tonumber(parsed.opts.jobs) :: number, 4, #scenarios)
	local json, seconds = parsed.opts.json == true, timeoutSeconds()
	local source = string.gsub(debug.info(1, "s"), "%.luau$", "") .. ".luau"
	local results, nextScenario, busy = {}, 1, 0
	for _ = 1, jobs do
		busy += 1
		task.spawn(function()
			while nextScenario <= #scenarios do
				local index = nextScenario
				nextScenario += 1
				local args = { "run", source, "--", "test", parsed.positional[2], scenarios[index] }
				table.move(parsed.optionArgs, 1, #parsed.optionArgs, #args + 1, args)
				table.insert(args, "--_supervised")
				local before = os.clock()
				local ok, res = launchChild(args, seconds)
				local code, message
				if ok then code, message = verdictOf(res, seconds) else code, message = nil, tostring(res) end
				local result = { code = code, message = message, seconds = os.clock() - before, stdout = if ok then res.stdout else "" }
				results[index] = result
				pcall(function()
					if not json then
						print(string.format("== %s", scenarios[index]))
						stdio.write(result.stdout)
					end
					if ok then stdio.ewrite(res.stderr) end
					if message and not json then print("rbxsim: " .. message) end
				end)
			end
			busy -= 1
		end)
	end
	while busy > 0 do task.wait(0.01) end

	local passed, rows = 0, {}
	for index, scenario in scenarios do
		local result = results[index]
		local ok = result ~= nil and result.code == 0
		if ok then passed += 1 end
		if json then
			local readable = result.code ~= nil and pcall(serde.decode, "json", result.stdout)
			if result.code and not readable then result.message = "the report is not valid JSON: the scenario wrote to stdout itself" end
			table.insert(rows, string.format('{"scenario":%s,"ok":%s,"exitCode":%d,"seconds":%.2f,"error":%s,"report":%s}',
				serde.encode("json", scenario), tostring(ok), result.code or 1, result.seconds,
				if result.message then serde.encode("json", result.message) else "null", if readable then result.stdout else "null"))
		else
			table.insert(rows, string.format("%s %7.1fs  %s", if ok then "PASS" else "FAIL", result.seconds, scenario))
		end
	end
	local allOk = passed == #scenarios
	if json then
		print(string.format('{"ok":%s,"passed":%d,"wallSeconds":%.2f,"scenarios":[%s]}', tostring(allOk), passed, os.clock() - started, table.concat(rows, ",")))
	else
		print(string.format("== %d of %d scenarios passed, %d at a time", passed, #scenarios, jobs))
		print(table.concat(rows, "\n"))
		print(string.format("%s in %.2fs", if allOk then "RESULT: PASS" else "RESULT: FAIL", os.clock() - started))
	end
	return if allOk then 0 else 1
end

function commands.test(parsed): number
	local projectPath, scenarioPath = parsed.positional[2], parsed.positional[3]
	if not projectPath or not scenarioPath then
		error("usage: rbxsim test <projectPath> <scenarioScript.luau> [options]")
	end
	if parsed.given.jobs then return testMany(parsed) end
	validateOverlays(parsed)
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
			simGaps = summary.simGaps,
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
	validateOverlays(parsed)
	local SimWorld = loadSimWorld()
	local Snapshot = require("./visual/Snapshot")
	local fps = toNumber(parsed.opts.fps, 15)
	local seconds = toNumber(parsed.opts.seconds, 2)
	local view = parsed.opts.view or (if parsed.opts["map-sheet"] then "server" else nil)
	local width, height
	if parsed.opts.resolution then
		width, height = parseResolution(parsed.opts.resolution)
	end

	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed, { fps = fps }))
	if parsed.opts["viewport-sheet"] and seconds > 0 then
		stepFor(sim, seconds, fps)
	end
	if parsed.opts.script then
		local okScript, errScript = runScenario(parsed.opts.script, scenarioContext(SimWorld, projectPath, parsed, sim))
		if not okScript or errScript == false then
			error(if okScript then "capture script returned false" else errScript, 0)
		end
	end
	local actRes = applyActions(sim, parsed, fps)
	if actRes and not actRes.ok then
		reportError("act: FAIL " .. tostring(actRes.error or "unknown error"))
		return 1
	end

	local framesPath = runTemp() .. "/frames.jsonl"
	local lines = {}
	if parsed.opts.overview == true then
		-- --overview frames use the computed overview camera.
		local eye, target = Snapshot.computeOverviewCamera(sim, view)
		sim:setCamera(eye, target)
	end
	local highlightGeom = parsed.opts["highlight-geom"] == true
	local function snap(label)
		local function change(frame)
			if type(label) == "string" and label ~= "" then frame.label = label end
			if parsed.opts["no-hud"] then frame.gui = {} end
		end
		if highlightGeom then
			local frame = Snapshot.attachGeomOverlay(Snapshot.capture(sim, view), sim, view)
			change(frame)
			table.insert(lines, serde.encode("json", frame))
		else
			table.insert(lines, Snapshot.capturePacked(sim, view, change))
		end
	end
	local mapSheet, animSheet, vfxSheet = parsed.opts["map-sheet"], parsed.opts["anim-sheet"], parsed.opts["vfx-sheet"]
	local viewportSheet = parsed.opts["viewport-sheet"]
	local sheet = mapSheet or animSheet or vfxSheet or parsed.opts.sheet
	local sheetCount = 0
	for _, key in { "map-sheet", "anim-sheet", "vfx-sheet", "viewport-sheet", "sheet" } do
		if parsed.opts[key] then sheetCount += 1 end
	end
	assert(sheetCount <= 1, "Choose one contact sheet per capture")
	if viewportSheet then
		local resolvedView = view or Snapshot.defaultView(sim)
		local _, viewKind, clientIdx = Snapshot.resolveVM(sim, resolvedView)
		if viewKind == "server" then
			local msg = "--viewport-sheet requires a client view (got --view server)"
			local summary = summarize(sim, parsed)
			if parsed.opts.json then
				emitJson({ ok = false, viewports = 0, totalViewports = 0, truncated = false, frames = 0, view = resolvedView, viewportSheet = viewportSheet, errors = summary.errors, simGaps = summary.simGaps, error = msg })
			else
				print("rbxsim capture: " .. msg)
			end
			return 1
		end
		local scenes = Snapshot.captureViewportScenes(sim, {
			allViewports = parsed.opts["all-viewports"] == true,
			client = clientIdx or 1,
		})
		if #scenes == 0 then
			local msg = "no populated ViewportFrames found (pass --act to open preview UI or --all-viewports)"
			local summary = summarize(sim, parsed)
			if parsed.opts.json then
				emitJson({ ok = false, viewports = 0, totalViewports = 0, truncated = false, frames = 0, view = resolvedView, viewportSheet = viewportSheet, errors = summary.errors, simGaps = summary.simGaps, error = msg })
			else
				print("rbxsim capture: " .. msg)
			end
			return 1
		end
		local maxVp = tonumber(parsed.opts.frames) or 16
		local renderedVp = math.min(#scenes, math.max(1, maxVp))
		local truncatedVp = #scenes > renderedVp
		for _, scene in scenes do
			table.insert(lines, serde.encode("json", scene))
		end
		fs.writeFile(framesPath, table.concat(lines, "\n") .. "\n")
		ensureParent(viewportSheet)
		local r = render(framesPath, {
			viewportSheet = viewportSheet,
			maxFrames = parsed.opts.frames,
			width = width,
			height = height,
			highlightGeom = highlightGeom,
		})
		pcall(fs.removeFile, framesPath)
		local summary = summarize(sim, parsed)
		if parsed.opts.json then
			emitJson({
				ok = r.ok,
				viewports = renderedVp,
				totalViewports = #scenes,
				truncated = truncatedVp,
				frames = renderedVp * 4,
				view = resolvedView,
				viewportSheet = viewportSheet,
				highlightGeom = highlightGeom,
				errors = summary.errors,
				simGaps = summary.simGaps,
				error = if r.ok then nil else r.stderr,
			})
			return if r.ok then 0 else 1
		end
		printGaps(summary.simGaps)
		if not r.ok then
			print("render failed (exit " .. tostring(r.code) .. "):\n" .. r.stdout .. r.stderr)
			return 1
		end
		print("[rbxsim] wrote " .. viewportSheet)
		local truncNote = if truncatedVp then string.format(" (truncated from %d)", #scenes) else ""
		print(string.format("[rbxsim] %d viewport(s) (%d turntable tiles)%s, %d error(s)", renderedVp, renderedVp * 4, truncNote, #summary.errors))
		return 0
	end
	if mapSheet then
		local vm = Snapshot.resolveVM(sim, view)
		local cameras = Snapshot.computeMapCameras(vm.workspace)
		for _, label in { "Overview", "Top-Down", "North", "East", "South", "West" } do
			local camera = cameras[label:lower():gsub("-", "")]
			sim:setCamera(camera.pos, camera.lookAt, camera.fov)
			snap(camera.label or camera.name or label)
		end
	elseif animSheet or vfxSheet then
		local count, interval = tonumber(parsed.opts.frames or "6"), tonumber(parsed.opts.step or "0.1")
		assert(count and count >= 1 and count % 1 == 0, "Expected --frames positive integer")
		assert(interval and interval > 0 and interval < math.huge, "Expected --step positive seconds")
		for i = 1, count do
			if i > 1 then sim:advance(interval, fps) end
			snap()
		end
	else
		snap()
		stepFor(sim, seconds, fps, snap)
	end
	fs.writeFile(framesPath, if highlightGeom then table.concat(lines, "\n") .. "\n" else Snapshot.PACKED .. table.concat(lines))

	local png = parsed.opts.png or parsed.opts.out
	for _, out in { png or "", sheet or "", parsed.opts.mp4 or "" } do ensureParent(out) end
	if not png and not sheet and not parsed.opts.mp4 then
		png = "rbxsim_capture.png"
	end
	local r = render(framesPath, {
		png = png,
		frame = if png then #lines - 1 else nil,
		sheet = sheet,
		cols = if mapSheet then 3 else parsed.opts.cols,
		maxFrames = if animSheet or vfxSheet then #lines else nil,
		mp4 = parsed.opts.mp4,
		fps = fps,
		width = width,
		height = height,
		debugUi = parsed.opts["debug-ui"] == true,
		highlightGeom = highlightGeom,
		noTelemetry = parsed.opts["no-telemetry"] == true,
	})
	pcall(fs.removeFile, framesPath)
	local summary = summarize(sim, parsed)
	if parsed.opts.json then
		emitJson({ ok = r.ok, frames = #lines, view = view or Snapshot.defaultView(sim), png = png, sheet = sheet, mp4 = parsed.opts.mp4, errors = summary.errors,
			simGaps = summary.simGaps, error = if r.ok then nil else r.stderr })
		return if r.ok then 0 else 1
	end
	printGaps(summary.simGaps)
	if not r.ok then
		print("render failed (exit " .. tostring(r.code) .. "):\n" .. r.stdout .. r.stderr)
		return 1
	end
	for _, out in { png or "", sheet or "", parsed.opts.mp4 or "" } do
		if out ~= "" then
			print("[rbxsim] wrote " .. out)
		end
	end
	print(string.format("[rbxsim] %d frame(s), %d error(s)", #lines, #summary.errors))
	return 0
end

function commands.serve(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim serve <projectPath> [--port N] [options]")
	end
	validateOverlays(parsed)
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
		onCapture = function(liveSim, view, captureOpts)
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
			local capOpts: any = { view = view }
			if type(captureOpts) == "table" and captureOpts.highlightGeom == true then
				capOpts.highlightGeom = true
				if type(captureOpts.snapshot) == "table" then
					local snapPath = string.gsub(outPath, "%.png$", "") .. string.format(".%08x.snapshot.json", math.random(0, 0x7ffffffe))
					fs.writeFile(snapPath, serde.encode("json", captureOpts.snapshot))
					capOpts.snapshot = snapPath
				end
			end
			local res = captureOne(liveSim, outPath, capOpts)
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
	local function version(name)
		local major, minor, patch = name:match("(%d+)%.(%d+)%.(%d+)")
		return tonumber(major) or -1, tonumber(minor) or -1, tonumber(patch) or -1
	end
	table.sort(entries, function(a, b)
		local a1, a2, a3 = version(a)
		local b1, b2, b3 = version(b)
		if a1 ~= b1 then return a1 < b1 end
		if a2 ~= b2 then return a2 < b2 end
		if a3 ~= b3 then return a3 < b3 end
		return a < b
	end)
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
			path = normalize(path)
			local abs = toAbsolute(if path:match("^%a:/") or path:sub(1,1) == "/" then path else prefix .. path)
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
		{ "diff", "--name-only", "--diff-filter=d", "--relative", "-z", "HEAD", "--", "." },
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

-- luau-lsp emits preamble/log lines on stderr that are not diagnostics. Matching one of these
-- means the line must never be misreported as "unparseable luau-lsp diagnostics".
local function isAnalyzerNoise(line: string): boolean
	if string.match(line, "^%[%u+%]") then return true end -- [INFO] [WARN] [ERROR] [FATAL]
	if string.match(line, "^%s*$") then return true end
	if string.match(line, "^Loading definitions") then return true end
	if string.match(line, "^%s*client does not allow didChangeWatchedFiles") then return true end
	if string.match(line, "^Registering") then return true end
	if string.match(line, "^ConfigurationService") then return true end
	if string.match(line, "^LuauLSP") then return true end
	if string.match(line, "^%s*Content%-Length:") then return true end
	if string.match(line, '^%s*{"jsonrpc"') then return true end
	if string.match(line, "^%s*[%{%}%[%]]") then return true end -- bare JSON braces/brackets
	if string.match(line, "^%s*[%w_-]+: .+[%{%}]") then return true end -- JSON-RPC header lines
	return false
end

local function parseDiagnostics(text: string): { any }
	local diags = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		local head, l, c, msg = string.match(line, "^(.+)%((%d+),(%d+)%):%s*(.+)$")
		if head then
			local file = string.gsub(head, "%s*%[game/[^%]]*%]%s*$", "")
			local isErr = string.match(msg, "^%w*Error:") ~= nil
			local code = string.match(msg, "%((%w+)%)%s*$")
			table.insert(diags, {
				file = normalize(file),
				line = tonumber(l),
				col = tonumber(c),
				severity = if isErr then "Error" else "Warning",
				msg = msg,
				code = code,
			})
		end
	end
	return diags
end

-- Counts non-empty output lines that parseDiagnostics could not consume (noise ignored). Used to
-- detect lsp output we cannot attribute to a file, so a non-zero exit can't read as a clean pass.
local function unparsedDiagnosticLines(text: string): number
	local n, inDiag = 0, false
	for line in string.gmatch(text, "[^\r\n]+") do
		if line:match("^%[ERROR%]%s+%S") or line:match("^%[FATAL%]%s+%S") then
			inDiag = false
			n += 1
		elseif string.match(line, "^(.+)%((%d+),(%d+)%):%s*(.+)$") then
			inDiag = true
		elseif inDiag and string.match(line, "^%s+%S") then
			-- Multi-line indented continuation of a parsed luau-lsp diagnostic.
		elseif string.match(line, "%S") and not isAnalyzerNoise(line) then
			inDiag = false
			n += 1
		end
	end
	return n
end

-- Deduplicates diagnostics by (file, line, col, severity, code, message). Returns the deduped list
-- plus rawErrorCount / rawWarningCount (pre-dedup) and duplicateCount (removed by dedup).
local function dedupDiagnostics(diags: { any }): ({ any }, number, number, number)
	local seen, out = {}, Json.array()
	local rawErr, rawWarn, dups = 0, 0, 0
	for _, d in diags do
		if d.severity == "Error" then rawErr += 1 else rawWarn += 1 end
		local key = string.format("%s|%d|%d|%s|%s|%s", pathKey(tostring(d.file)), d.line or 0, d.col or 0,
			tostring(d.severity), tostring(d.code or ""), tostring(d.msg or ""))
		if seen[key] then
			dups += 1
		else
			seen[key] = true
			table.insert(out, d)
		end
	end
	return out, rawErr, rawWarn, dups
end

-- In touched scope, diagnostics on other mapped files are baseline.
local function runLuauAnalyze(projectPath: string, overlays: { string }, opts: any): any
	local scope = opts.scope or (if #overlays > 0 then "touched" else "all")
	local allowMissing = opts.allowMissingAnalyzer == true
	local function resultBase(): any
		return { ran = false, ok = true, status = "no_targets", scope = scope, warnings = 0, errorCount = 0,
			warningCount = 0, rawErrorCount = 0, rawWarningCount = 0, duplicateCount = 0,
			baselineIgnored = 0, diagnostics = Json.array(), errors = Json.array(), output = "" }
	end
	local function unavailable(reason: string): any
		local r = resultBase()
		r.status = "unavailable"
		r.ok = allowMissing
		r.output = reason
		return r
	end

	local configuredLsp = process.env.RBXSIM_LUAU_LSP
	local pinned = opts.luauLsp or (if configuredLsp ~= "" then configuredLsp else nil)
	local userProfile = process.env.USERPROFILE or ""
	local appData = process.env.APPDATA or ""
	local lsp = if pinned then toAbsolute(pinned)
		else latestMatch(userProfile .. "/.vscode/extensions", "^johnnymorganz%.luau%-lsp%-", "/bin/server.exe")
	if pinned then
		-- A user-pinned binary that is missing is a configuration error, not "analyzer unavailable".
		assert(pinned ~= "" and fs.isFile(lsp), "luau-lsp binary not found: " .. lsp)
	end

	-- Manifest + overlay resolution mirrors SimWorld's loader, so analyzed files always match
	-- runtime bytes (canonical src/ precedence, arbitrary mapped $path roots, explicit manifests).
	local manifest, root = ProjectLoader.resolveProjectManifest(projectPath)
	local resolution = ProjectLoader.resolveOverlays(projectPath, overlays)
	manifest, root = resolution.manifest, resolution.root
	if not (fs.isFile(manifest) and pathKey(manifest):match("%.json$")) then
		return unavailable("skipped (no default.project.json)")
	end
	local defs = latestMatch(appData .. "/Code/User/globalStorage/johnnymorganz.luau-lsp", "^globalTypes.*%.d%.luau$")
	if not lsp or not defs then
		return unavailable("skipped (luau-lsp or globalTypes not found)")
	end

	local tempStage = nil
	local tmpMap = runTemp() .. "/sourcemap.json"
	local okExec, res = pcall(function()
		local projectJson = fs.readFile(manifest)
		local roots = collectProjectRoots(serde.decode("json", projectJson).tree, root)
		local workDir = root
		local candidates
		if #overlays > 0 then
			tempStage = runTemp() .. "/stage"
			fs.writeDir(tempStage)
			-- Stage baseline project roots first, then overlay winners on top (authoritative
			-- logicalPath from resolveOverlays handles src/ precedence and mapped $path roots).
			for _, r in roots do
				local src = if r == "." then root else root .. "/" .. r
				local dst = if r == "." then tempStage else tempStage .. "/" .. r
				if fs.isDir(src) then
					copyRecursive(src, dst, tempStage)
				elseif fs.isFile(src) then
					local parent = dst:match("^(.*)/[^/]+$")
					if not fs.isDir(parent) then fs.writeDir(parent) end
					fs.writeFile(dst, fs.readFile(src))
				end
			end
			candidates = {}
			for _, entry in resolution.files do
				if entry.inProject then
					local dst = tempStage .. "/" .. entry.logicalPath
					local parent = dst:match("^(.*)/[^/]+$")
					if not fs.isDir(parent) then fs.writeDir(parent) end
					if fs.isFile(entry.physicalPath) then
						fs.writeFile(dst, fs.readFile(entry.physicalPath))
					end
					if entry.overlayDir and isLuauFile(entry.logicalPath) then
						table.insert(candidates, entry.logicalPath)
					end
				end
			end
			fs.writeFile(tempStage .. "/" .. manifest:match("[^/]+$"), projectJson)
			if fs.isFile(root .. "/.luaurc") then
				fs.writeFile(tempStage .. "/.luaurc", fs.readFile(root .. "/.luaurc"))
			end
			workDir = tempStage
		elseif scope == "touched" then
			candidates = gitTouchedFiles(root)
			if not candidates then scope = "all" end
		end

		local result = resultBase()
		result.ran = true
		result.status = "passed"
		result.conflicts = resolution.conflicts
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
		-- resolveOverlays already classified non-project overlay scripts authoritatively.
		if #overlays > 0 then
			local nonProjectLuau = 0
			for _, p in resolution.skippedNonProject do
				if isLuauFile(p) then nonProjectLuau += 1 end
			end
			skippedNonProject = math.max(skippedNonProject, nonProjectLuau)
		end
		result.skippedNonProject = skippedNonProject
		result.touchedCount = if scope == "touched" then #touched else nil
		if scope == "touched" and #touched == 0 then
			result.ran = false
			result.status = "no_targets"
			result.output = "skipped (no touched project Luau files)"
			return result
		end
		local targets = {}
		if scope == "touched" and #touched <= 150 then
			targets = touched
		else
			for _, r in roots do
				if scope == "all" and r:match("^[Pp]ackages/?") then
					continue
				end
				local path = workDir .. "/" .. r
				if fs.isDir(path) or (isLuauFile(r) and fs.isFile(path)) then
					table.insert(targets, r)
				end
			end
		end
		if #targets == 0 then
			result.ran = false
			result.status = "no_targets"
			result.output = "skipped (no mapped project Luau files)"
			return result
		end
		local manifestName = manifest:match("[^/]+$") or "default.project.json"
		local sm = process.exec("rojo", { "sourcemap", manifestName, "--include-non-scripts", "-o", tmpMap }, { cwd = workDir })
		if not sm.ok then
			result.ok = false
			result.status = "failed"
			result.output = "rojo sourcemap failed:\n" .. trunc(sm.stdout .. sm.stderr, 800)
			return result
		end
		local args = { "analyze", "--platform", "roblox", "--sourcemap", tmpMap, "--definitions", "@roblox=" .. defs }
		-- Mirror any --flag:<Name>=<Val> analyzer flags configured in the project's sync.ps1 (e.g. --flag:LuauSolverV2=false).
		local syncScript = root .. "/sync.ps1"
		if fs.isFile(syncScript) then
			local seenFlag = {}
			for flag in string.gmatch(fs.readFile(syncScript), "%-%-flag:[%w_]+=[%w_%-%.]+") do
				if not seenFlag[flag] then
					seenFlag[flag] = true
					table.insert(args, flag)
				end
			end
		end
		for _, t in targets do
			table.insert(args, t)
		end
		local child = process.create(lsp, args, { cwd = workDir })
		local an, open = { stdout = "", stderr = "" }, 2
		for _, name in { "stdout", "stderr" } do
			task.spawn(function()
				local ok, text = pcall(function() return child[name]:readToEnd() end)
				an[name] = if ok then text else ""
				open -= 1
			end)
		end
		if opts.launched then opts.launched(child) end
		an.ok = child:status().ok
		while open > 0 do task.wait(0.01) end
		local combined = an.stdout .. "\n" .. an.stderr
		local parsed = parseDiagnostics(combined)
		local prefix = pathKey(workDir:gsub("/+$", "")) .. "/"
		for _, d in parsed do
			d.file = normalize(tostring(d.file)):gsub("^%./", "")
			if pathKey(d.file:sub(1, #prefix)) == prefix then
				d.file = string.sub(d.file, #prefix + 1) -- project-relative (also hides the temp stage dir)
			end
		end
		local all, rawErr, rawWarn, dups = dedupDiagnostics(parsed)
		result.rawErrorCount, result.rawWarningCount, result.duplicateCount = rawErr, rawWarn, dups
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
				table.insert(result.errors, d)
			else
				result.warningCount += 1
			end
		end
		result.diagnostics = Json.array(mine)
		result.warnings = #mine
		local unparseable = not an.ok and (#all == 0 or unparsedDiagnosticLines(combined) > 0)
		result.ok = result.errorCount == 0
			and (opts.strictAnalyze ~= true or result.warningCount == 0)
			and not unparseable and (an.ok or #all > 0)
		result.status = if result.ok then "passed" else "failed"
		if unparseable then
			result.output = "unparseable luau-lsp diagnostics:\n" .. trunc(combined, 800)
		end
		return result
	end)
	pcall(fs.removeFile, tmpMap)
	if tempStage then
		local okClean, cleanErr = pcall(removeRecursive, tempStage)
		if not okClean then
			stdio.ewrite("rbxsim: warning: failed to clean up temp staging dir " .. tempStage .. ": " .. tostring(cleanErr) .. "\n")
		end
	end
	if not okExec then
		local r = resultBase()
		r.ran, r.ok, r.status = true, false, "failed"
		r.output = trunc(tostring(res), 800)
		return r
	end
	return res
end

-- Text/JSON-safe view of an analyze result: diagnostics capped to maxDiag, project-relative file names.
local function analyzeReport(an: any, maxDiag: number): any
	local shown, shownErrors = Json.array(), Json.array()
	for i = 1, math.min(#an.diagnostics, maxDiag) do
		shown[i] = an.diagnostics[i]
	end
	for i = 1, math.min(#(an.errors or {}), maxDiag) do
		shownErrors[i] = an.errors[i]
	end
	return {
		ran = an.ran,
		scope = an.scope,
		status = an.status,
		ok = an.ok,
		errorCount = an.errorCount,
		warnings = an.warningCount,
		warningCount = an.warningCount,
		rawErrorCount = an.rawErrorCount,
		rawWarningCount = an.rawWarningCount,
		duplicateCount = an.duplicateCount,
		baselineIgnored = an.baselineIgnored,
		baselineFiles = an.baselineFiles,
		touchedCount = an.touchedCount,
		skippedNonProject = if (an.skippedNonProject or 0) > 0 then an.skippedNonProject else nil,
		conflicts = if (an.conflicts and #an.conflicts > 0) then an.conflicts else nil,
		truncated = #an.diagnostics > maxDiag,
		note = if an.output ~= "" then an.output else nil,
		errors = shownErrors,
		diagnostics = shown,
	}
end

-- Finds the Lune executable used to re-spawn isolated workers.
local function luneExecutable(): string
	local env = process.env.RBXSIM_LUNE
	if env and env ~= "" then
		return env
	end
	local ok, res = pcall(process.exec, "lune", { "--version" })
	if ok and res.ok then
		return "lune"
	end
	return normalize(process.env.USERPROFILE or "") .. "/.local/bin/lune.exe"
end

-- Boots a clean baseline sim (no overlays), runs the same seconds/scenario/act, audits every
-- resolution and collects hanging waits. Returns (sim, audits, waits). The sim is left alive so
-- --diff-overlay can reuse it instead of booting a third sim.
-- gate --console / --device-matrix: label -> SimWorld device preset, in report order.
local function device(preset, resolution)
	return { label = Fingerprint.presetLabel(preset, resolution), preset = preset }
end
local CONSOLE_DEVICES = {
	device("xbox_720", "1280x720"),
	device("ps5_1080", "1920x1080"),
}
local MATRIX_DEVICES = {
	device("desktop", "1280x720"),
	device("tablet", "1024x768"),
	device("phone_notch", "844x390"),
	device("phone_se", "667x375"),
	CONSOLE_DEVICES[1],
	CONSOLE_DEVICES[2],
}
local function devicePlan(parsed): { any }
	if parsed.opts["device-matrix"] == true then
		return MATRIX_DEVICES
	elseif parsed.opts.console == true then
		return CONSOLE_DEVICES
	end
	return {}
end

local function runDeviceAudits(sim: any, plan: { any }, geomOpts: any?): ({ any }, { any }, { any })
	local audits, matrix, responsiveGeom = Json.array(), Json.array(), Json.array()
	if #plan == 0 or #(sim.clients or {}) == 0 then
		return audits, matrix, responsiveGeom
	end
	for _, device in plan do
		local issues, state, geom = sim:auditDevice(1, device.preset, if geomOpts then { auditGeometry = geomOpts } else nil)
		Fingerprint.tagAuditIssues(device.label, issues)
		table.insert(audits, { resolution = device.label, device = device.preset, issues = Json.array(issues) })
		if geom and geom.viewportsPopulated > 0 then
			table.insert(responsiveGeom, { resolution = device.label, device = device.preset, report = geom })
		end
		local counts, kinds = {}, Json.array()
		for _, issue in issues do
			counts[issue.kind] = (counts[issue.kind] or 0) + 1
		end
		for kind, count in counts do
			table.insert(kinds, { kind = kind, count = count })
		end
		table.sort(kinds, function(a, b) return a.kind < b.kind end)
		table.insert(matrix, {
			name = device.label,
			preset = device.preset,
			viewport = { state.viewport.X, state.viewport.Y },
			mode = state.mode,
			controller = state.controllerProfile,
			console = state.tenFoot == true,
			safeInsets = state.safeInsets,
			issueCount = #issues,
			kinds = kinds,
			issues = Json.array(issues),
		})
	end
	return audits, matrix, responsiveGeom
end

local function runAudits(sim, resolutions, mobileTouch, plan, geomOpts)
	local audits, responsiveGeom = Json.array(), Json.array()
	local total = 0
	local client = sim.clients[1]
	if client then
		for _, r in resolutions do
			local saved = if mobileTouch and r.w < 900 then client:getDeviceState() else nil
			local ok, issues, geom = pcall(function()
				if saved then
					client:setInputMode("touch")
					sim.scheduler:flushDeferred()
				end
				return sim:auditUI(1, { viewport = Vector2.new(r.w, r.h), auditGeometry = geomOpts })
			end)
			if saved then client:restoreDeviceState(saved) end
			sim.scheduler:flushDeferred()
			if not ok then error(issues, 0) end
			Fingerprint.tagAuditIssues(r.label, issues)
			table.insert(audits, { resolution = r.label, issues = Json.array(issues) })
			if geom and geom.viewportsPopulated > 0 then
				table.insert(responsiveGeom, { resolution = r.label, report = geom })
			end
			total += #issues
		end
	end
	local deviceAudits, matrix, deviceGeom = runDeviceAudits(sim, plan, geomOpts)
	for _, audit in deviceAudits do
		total += #audit.issues
		table.insert(audits, audit)
	end
	for _, entry in deviceGeom do
		table.insert(responsiveGeom, entry)
	end
	return audits, matrix, total, responsiveGeom
end

local function mergeResponsiveGeom(geomAudit: any, responsiveGeom: { any })
	local seenKey = {}
	local function findingKey(f)
		return string.format("%s|%s|%s|%s|%s",
			tostring(f.target or ""), tostring(f.kind or ""),
			tostring(f.nameA or ""), tostring(f.nameB or ""), tostring(f.detail or ""))
	end
	for _, f in geomAudit.issues do
		seenKey[findingKey(f)] = true
	end
	local respRows = Json.array()
	for _, entry in responsiveGeom do
		local rep = entry.report
		local newErrors, newWarnings = 0, 0
		for _, f in rep.issues do
			local k = findingKey(f)
			if not seenKey[k] then
				seenKey[k] = true
				local row = table.clone(f)
				row.resolution = entry.resolution
				table.insert(geomAudit.issues, row)
				geomAudit.counts[f.kind] = (geomAudit.counts[f.kind] or 0) + 1
				if f.severity == "error" then
					geomAudit.errors += 1
					newErrors += 1
					geomAudit.ok = false
				else
					geomAudit.warnings += 1
					newWarnings += 1
				end
				geomAudit.total += 1
			end
		end
		table.insert(respRows, {
			resolution = entry.resolution,
			device = entry.device,
			viewportsPopulated = rep.viewportsPopulated,
			errors = rep.errors,
			warnings = rep.warnings,
			newErrors = newErrors,
			newWarnings = newWarnings,
			cameraUnavailable = rep.cameraUnavailable,
		})
	end
	geomAudit.responsiveViewports = respRows
	local budgetPart = if (geomAudit.skippedBudget or 0) > 0 then string.format(", budget_skip=%d", geomAudit.skippedBudget) else ""
	geomAudit.summary = string.format(
		"%d checked (%d unsupported, %d parked, %d vp_skip, %d no_cam%s), viewports=%d/%d (visible=%d), %d errors, %d warnings",
		geomAudit.checked or 0,
		geomAudit.unsupported or 0,
		geomAudit.skippedParked or 0,
		geomAudit.skippedViewport or 0,
		geomAudit.cameraUnavailable or 0,
		budgetPart,
		geomAudit.viewportsPopulated or 0,
		geomAudit.viewportsTotal or 0,
		geomAudit.viewportsVisible or 0,
		geomAudit.errors or 0,
		geomAudit.warnings or 0
	)
	Json.array(geomAudit.issues)
	Json.array(geomAudit.targets)
	for _, t in geomAudit.targets do
		Json.array(t.findings)
	end
	Fingerprint.tagGeomIssues(geomAudit.issues)
end

local function bootAndAuditBaseline(SimWorld: any, projectPath: string, parsed, players: number, fps: number, seconds: number, resolutions: { any }, mobileTouch: boolean, noTelemetry: boolean, geomOpts: any?): (any, { any }, { any }, { any }?)
	local baseParsed = {
		opts = parsed.opts,
		lists = (function()
			local l = {}
			for k, v in parsed.lists do
				if k ~= "overlay" then l[k] = v end
			end
			return l
		end)(),
		positional = parsed.positional,
	}
	local sim = bootWorld(SimWorld, projectPath, bootOptions(baseParsed, { players = players, fps = fps, profile = true }))
	stepFor(sim, seconds, fps)
	if parsed.opts.scenario then
		local okRun, res = runScenario(parsed.opts.scenario, scenarioContext(SimWorld, projectPath, baseParsed, sim))
		if not okRun or res == false then
			error("baseline scenario failed: " .. tostring(if not okRun then res else "scenario returned false"), 0)
		end
	end
	local baseAct = applyActions(sim, baseParsed, fps, { noTelemetry = noTelemetry })
	if baseAct ~= nil and not baseAct.ok then
		error("baseline --act failed: " .. tostring(baseAct.error or "unknown error"), 0)
	end
	sim:endMeasuredWindow()
	local geomAudit = if geomOpts then sim:auditGeometry(geomOpts) else nil
	if geomAudit then geomAudit._serverReport = nil end
	local audits, _, _, responsiveGeom = runAudits(sim, resolutions, mobileTouch, devicePlan(parsed), geomOpts)
	if geomAudit then mergeResponsiveGeom(geomAudit, responsiveGeom) end
	local waits = loadAgentTools().pendingWaits(sim)
	Fingerprint.tagWaits(waits)
	return sim, audits, waits, if geomAudit then geomAudit.issues else nil
end

-- Builds an in-memory baseline set (fingerprint -> entry) from tagged audits and waits.
local function baselineSetFrom(audits: { any }, waits: { any }): any
	local ui = {}
	for _, a in audits do
		for _, issue in a.issues do
			ui[issue.fingerprint] = issue
		end
	end
	local waitsSet = {}
	for _, entry in waits do
		waitsSet[entry.fingerprint] = entry
	end
	return { ui = ui, waits = waitsSet }
end

-- Modules nobody required are never compiled by a run, so their syntax errors would only show in Studio.
local function findSyntaxErrors(sim: any): { any }
	local out = Json.array()
	local vms = { sim.server }
	for _, client in sim.clients do table.insert(vms, client) end
	for path, inst in sim.project.byPath do
		local seen = false
		for _, vm in vms do
			seen = seen or vm.started[inst] or vm.cache[inst] ~= nil
		end
		local source = if seen then nil else field(inst, "Source")
		if type(source) == "string" and source ~= "" then
			local compiled, err = Bytecode.get(source)
			if not compiled then
				local line, message = string.match(tostring(err), "(%d+): ([^\n]+)")
				local rel = if path:sub(1, #sim.project.root + 1) == sim.project.root .. "/" then path:sub(#sim.project.root + 2) else path
				table.insert(out, { path = rel, line = tonumber(line), message = message or tostring(err) })
			end
		end
	end
	table.sort(out, function(a, b) return a.path < b.path end)
	return out
end

local unfinishedAnalysis = nil
local function startLuauAnalyze(projectPath: string, overlays: { string }, opts: any): () -> any
	local state: any = {}
	opts.launched = function(child) state.child = child end
	unfinishedAnalysis = state
	task.spawn(function()
		state.ok, state.result = pcall(runLuauAnalyze, projectPath, overlays, opts)
		state.done = true
	end)
	while not (state.child or state.done) do task.wait(0.01) end
	if state.done and not state.ok then
		unfinishedAnalysis = nil
		error(state.result, 0)
	end
	task.wait(0.05)
	return function()
		while not state.done do task.wait(0.01) end
		unfinishedAnalysis = nil
		if not state.ok then error(state.result, 0) end
		return state.result
	end
end

local function countStartedScripts(sim: any): number
	local count = 0
	for _ in sim.server.started do count += 1 end
	for _, client in sim.clients do
		for _ in client.started do count += 1 end
	end
	return count
end

function commands.gate(parsed): number
	local gateStarted = os.clock()
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim gate <projectPath> [options]")
	end
	validateOverlays(parsed)
	local SimWorld = loadSimWorld()
	local Snapshot = require("./visual/Snapshot")
	local players = math.floor(toNumber(parsed.opts.players, 2))
	local fps = toNumber(parsed.opts.fps, 30)
	local seconds = toNumber(parsed.opts.seconds, 2)
	local plan = devicePlan(parsed)
	if players < 1 and (#plan > 0 or parsed.opts["capture-dir"]) then
		reportError("usage: --console, --device-matrix and --capture-dir require at least one player")
		return 2
	end
	for _, name in { "strict-ui", "mobile-touch", "resolutions", "fuzz-remotes" } do
		if players < 1 and parsed.given[name] then
			reportError("usage: --" .. name .. " requires at least one player")
			return 2
		end
	end
	local resSpec = parsed.opts.resolutions or (if parsed.opts["device-matrix"] then "800x450" else "1280x720,800x450,667x375")
	local maxInstances = tonumber(parsed.opts["max-frame-instances"] or "500")
	assert(maxInstances and maxInstances >= 0 and maxInstances % 1 == 0, "--max-frame-instances requires a non-negative integer")
	local maxDesc = toNumber(parsed.opts["max-frame-descendants"], 20)
	local maxAvgStep = toNumber(parsed.opts["max-avg-step-ms"], 50)
	local mobileTouch = parsed.opts["mobile-touch"] == true
	local analyzeMax = math.max(0, math.floor(toNumber(parsed.opts["analyze-max"], 25)))
	local analyzeScope = parsed.opts["analyze-scope"]
	if analyzeScope ~= nil and analyzeScope ~= "touched" and analyzeScope ~= "all" then
		error("--analyze-scope must be 'touched' or 'all'")
	end
	local noTelemetry = parsed.opts["no-telemetry"] == true
	local strict = parsed.opts.strict == true
	local strictUi = parsed.opts["strict-ui"] == true or strict
	local strictWaits = parsed.opts["strict-waits"] == true or strict
	local strictPerf = parsed.opts["strict-perf"] == true
	local writeBaseline = parsed.opts["write-baseline"]
	local skipStrictUiWait = writeBaseline ~= nil
	local hasOverlay = parsed.lists.overlay and #parsed.lists.overlay > 0

	-- --baseline boot and --diff-overlay both need an overlay to diff against. Fail fast (exit 2)
	-- before boot/staging rather than running a no-op gate.
	if parsed.opts["diff-overlay"] == true and not hasOverlay then
		reportError("usage: rbxsim gate --diff-overlay requires --overlay")
		return 2
	end
	if parsed.opts.baseline == "boot" and not hasOverlay then
		reportError("usage: rbxsim gate --baseline boot requires --overlay")
		return 2
	end

	-- --isolate parent: re-run this gate (including --probe-module) in a child Lune process with
	-- a fresh per-run diagnostic dir. The worker writes done.marker after reporting; missing marker
	-- means a native crash or unhandled worker abort.
	if parsed.opts.isolate == true and parsed.opts["_isolated-worker"] ~= true then
		local baseDiag = parsed.opts["_diag-dir"]
		if not baseDiag or baseDiag == "" then
			baseDiag = runTemp()
		end
		local runDir = string.gsub(normalize(baseDiag), "/+$", "")
			.. string.format("/rbxsim_diag_%d_%d", os.time(), math.random(10000, 99999))
		if not fs.isDir(runDir) then fs.writeDir(runDir) end
		local cliPath = rbxsimRoot .. "/src/cli.luau"
		local workerArgs = { "run", cliPath, "--" }
		local startIdx = if process.args[1] == "--" then 2 else 1
		local i = startIdx
		while i <= #process.args do
			local a = process.args[i]
			if a == "--isolate" or a == "--_isolated-worker" then
				i += 1
			elseif a == "--_diag-dir" then
				i += 2
			else
				table.insert(workerArgs, a)
				i += 1
			end
		end
		if not parsed.opts.epoch then
			table.insert(workerArgs, "--epoch")
			table.insert(workerArgs, tostring(runEpoch))
		end
		table.insert(workerArgs, "--_isolated-worker")
		table.insert(workerArgs, "--_diag-dir")
		table.insert(workerArgs, runDir)
		local doneMarker = runDir .. "/done.marker"
		local okExec, res = pcall(runLimited, luneExecutable(), workerArgs, { RBXSIM_ROOT = rbxsimRoot }, timeoutSeconds(),
			function() return fs.isFile(doneMarker) end)
		if not okExec then
			pcall(removeRecursive, runDir)
			error("failed to launch isolated worker: " .. tostring(res), 0)
		end
		local crashed = not fs.isFile(doneMarker)
		local crashReport: any = nil
		if crashed then
			crashReport = {
				timedOut = res.timedOut, phase = "unknown", vm = nil, logicalPath = nil, physicalPath = nil,
				requireChain = Json.array(), rawCode = res.code,
				stderr = if res.stderr and res.stderr ~= "" then trunc(res.stderr, 800) else nil,
				stdout = if res.stdout and res.stdout ~= "" then trunc(res.stdout, 800) else nil,
			}
			local breadcrumb = runDir .. "/breadcrumb.json"
			if fs.isFile(breadcrumb) then
				local ok, b = pcall(function() return Json.decode(fs.readFile(breadcrumb)) end)
				if ok and type(b) == "table" then
					crashReport.phase = b.phase
					crashReport.vm = b.vm
					crashReport.logicalPath = b.logicalPath
					crashReport.physicalPath = b.physicalPath
					crashReport.requireChain = Json.array(if type(b.requireChain) == "table" then b.requireChain else nil)
				end
			end
			local code = res.code
			if code < 0 then
				code = code + 2 ^ 32
			end
			crashReport.exitCode = string.format("0x%x", code)
		end
		pcall(removeRecursive, runDir)
		if crashed then
			if parsed.opts.json then
				emitJson({ ok = false, crashed = true, crash = crashReport,
					error = if res.timedOut then string.format("timed out after %gs", timeoutSeconds()) else nil })
			else
				print(if res.timedOut then string.format("[rbxsim gate] TIMED OUT after %gs during isolated run:", timeoutSeconds())
					else "[rbxsim gate] CRASH during isolated run:")
				print(string.format("  phase: %s", tostring(crashReport.phase)))
				print(string.format("  vm: %s", tostring(crashReport.vm)))
				print(string.format("  logicalPath: %s", tostring(crashReport.logicalPath)))
				print(string.format("  physicalPath: %s", tostring(crashReport.physicalPath)))
				print(string.format("  requireChain: %s", table.concat(crashReport.requireChain, " -> ")))
				print(string.format("  exitCode: %s (raw %d)", tostring(crashReport.exitCode), res.code))
				if crashReport.stderr then
					print("  stderr: " .. crashReport.stderr)
				end
				if crashReport.stdout then
					print("  stdout: " .. crashReport.stdout)
				end
			end
			return 1
		end
		if res.stdout and res.stdout ~= "" then
			print(res.stdout)
		end
		return if res.code >= 0 then res.code else 1
	end

	local workerMode = parsed.opts["_isolated-worker"] == true
	local diagDir = parsed.opts["_diag-dir"]
	local breadcrumbPath = if workerMode and diagDir and diagDir ~= "" then diagDir .. "/breadcrumb.json" else nil

	-- Validate resolution spec upfront before booting anything.
	local resolutions = parseResolutionList(resSpec)

	-- --probe-module: standalone fast-exit when no other gate checks are requested;
	-- additive pre-check when combined with analyze/strict/fuzz/diff/scenario/act/baseline/capture.
	local probeResult = nil
	if parsed.opts["probe-module"] then
		local target = parsed.opts["probe-module"]
		local probeBootOpts = bootOptions(parsed, { players = 0, autoStartScripts = false, profile = false })
		if breadcrumbPath then
			probeBootOpts.breadcrumbPath = breadcrumbPath
		end
		local psim = bootWorld(SimWorld, projectPath, probeBootOpts)
		local probe = psim:probeModule(target)
		pcall(function() psim:destroy() end)
		probeResult = { ok = probe.ok, error = probe.error, elapsedMs = probe.elapsedMs, modulePath = probe.modulePath }
		local combinedWithGate = false
		for name in parsed.given do
			combinedWithGate = combinedWithGate or not PROBE_ONLY[name]
		end
		if not combinedWithGate then
			if parsed.opts.json then
				emitJson(probeResult)
			else
				print(string.format("[rbxsim probe] %s: %s (%.1fms)",
					target, if probe.ok then "OK" else "FAIL: " .. tostring(probe.error), probe.elapsedMs))
			end
			return if probe.ok then 0 else 1
		end
	end

	if not parsed.opts.scenario and #(parsed.lists.act or {}) == 0 and not parsed.opts["no-smoke"] then
		local _, root = ProjectLoader.resolveProjectManifest(projectPath)
		local smoke = root .. "/.rbxsim/smoke.luau"
		if fs.isFile(smoke) then parsed.opts.scenario = smoke end
	end

	local runAnalyze = parsed.opts.analyze == true or parsed.opts["strict-analyze"] == true
	local analyzeResult = { ran = false, ok = true, status = "no_targets", scope = "all", warnings = 0, errorCount = 0, warningCount = 0, baselineIgnored = 0, diagnostics = Json.array(), errors = Json.array(), output = "" }
	local waitForAnalyze = nil
	if runAnalyze then
		waitForAnalyze = startLuauAnalyze(projectPath, parsed.lists.overlay or {}, {
			scope = analyzeScope, luauLsp = parsed.opts["luau-lsp"], strictAnalyze = parsed.opts["strict-analyze"],
			allowMissingAnalyzer = parsed.opts["allow-missing-analyzer"] == true,
		})
		if strictPerf or parsed.opts["max-avg-step-ms"] or parsed.opts["diff-overlay"] then
			analyzeResult = waitForAnalyze()
			waitForAnalyze = nil
		end
	end

	local started = os.clock()
	local bootOpts = bootOptions(parsed, { players = players, fps = fps, profile = true })
	if breadcrumbPath then
		bootOpts.breadcrumbPath = breadcrumbPath
	end
	local sim = bootWorld(SimWorld, projectPath, bootOpts)
	local bootSeconds = os.clock() - started
	sim:beginMeasuredWindow()
	local frames = stepFor(sim, seconds, fps)
	local scenarioResult = nil
	if parsed.opts.scenario then
		local scenarioPath = parsed.opts.scenario
		local okRun, res = runScenario(scenarioPath, scenarioContext(SimWorld, projectPath, parsed, sim))
		scenarioResult = { path = scenarioPath, ok = okRun and res ~= false, error = if not okRun then tostring(res) elseif res == false then "scenario returned false" else nil }
	end
	local actResult = applyActions(sim, parsed, fps, { noTelemetry = noTelemetry })

	local measured = sim:endMeasuredWindow()
	local wantGeom = parsed.opts["audit-geometry"] == true or parsed.opts["strict-geometry"] == true
	local geomOpts = if wantGeom then {
		maxParts = if parsed.opts["geom-budget"] then tonumber(parsed.opts["geom-budget"]) else nil,
		allViewports = parsed.opts["all-viewports"] == true,
	} else nil
	local geomAudit = if wantGeom then sim:auditGeometry(geomOpts) else nil
	local serverGeomReport = if geomAudit then geomAudit._serverReport else nil
	if geomAudit then geomAudit._serverReport = nil end
	local mapAudit = if parsed.opts["audit-map"] or parsed.opts["strict-map"]
		then sim:auditMap(if serverGeomReport then { geomReport = serverGeomReport } else nil) else nil
	local vfxAudit = if parsed.opts["audit-vfx"] then sim:auditVfx({ maxFrameInstances = maxInstances }) else nil
	if mapAudit then Json.array(mapAudit.issues) end
	if vfxAudit then Json.array(vfxAudit.issues) end
	local audits, deviceMatrix, totalUiIssues, responsiveGeom = runAudits(sim, resolutions, mobileTouch, plan, geomOpts)
	if geomAudit then mergeResponsiveGeom(geomAudit, responsiveGeom) end

	local summary = summarize(sim, parsed)
	local syntaxErrors = findSyntaxErrors(sim)
	local waits = loadAgentTools().pendingWaits(sim)
	Fingerprint.tagWaits(waits)
	local hangingWaitsDetail = Json.array()
	for _, w in waits do
		local parentPath = nil
		if w.parent ~= nil and type(w.parent) ~= "string" then
			local ok, path = pcall(function() return w.parent:GetFullName() end)
			if ok and type(path) == "string" then parentPath = path end
		end
		table.insert(hangingWaitsDetail, {
			fingerprint = w.fingerprint,
			parent = tostring(w.parent or ""), parentPath = parentPath,
			name = tostring(w.childName or w.name or ""),
			startedAt = w.startedAt, timeout = w.timeout, vmId = w.vmId and tostring(w.vmId) or nil, kind = w.kind,
		})
	end

	-- Logs, datastore failures, and large-chunk warnings for the rich report.
	local logEntries = listFrom(sim, "getLogs", "logs")
	local warningEntries = Json.array(listFrom(sim, "getWarnings", "warnings"))
	local datastoreLog = Json.array(listFrom(sim, "getDatastoreLog", "datastoreLog"))
	local datastoreFailed = Json.array(listFrom(sim, "getDatastoreFailed", "datastoreFailed"))
	local chunkWarnings = Json.array()
	local chunkMetrics = (sim.project and sim.project.chunkMetrics) or ProjectLoader.getChunkMetrics()
	for _, metric in chunkMetrics do
		if metric.warning then
			table.insert(chunkWarnings, {
				logicalPath = metric.logicalPath, bytes = metric.bytes, lines = metric.lines,
				largeTopLevelTable = metric.largeTopLevelTable, warning = metric.warning,
			})
		end
	end

	-- Baseline resolution (--baseline none|boot|FILE|auto-discovered).
	local baselineSet, baselineSource = nil, nil
	local baseSim, baseAudits, baseWaits, baseGeom = nil, nil, nil, nil
	local function ensureBaselineSim()
		if baseSim then return end
		baseSim, baseAudits, baseWaits, baseGeom = bootAndAuditBaseline(SimWorld, projectPath, parsed, players, fps, seconds, resolutions, mobileTouch, noTelemetry,
			if parsed.opts.baseline == "boot" then geomOpts else nil)
	end
	local baselineFile = parsed.opts.baseline
	if baselineFile == "none" then
		baselineSource = "none"
	elseif baselineFile == "boot" then
		if not (parsed.lists.overlay and #parsed.lists.overlay > 0) then
			error("usage: rbxsim gate --baseline boot requires --overlay", 0)
		end
		ensureBaselineSim()
		baselineSet = baselineSetFrom(baseAudits, baseWaits)
		if baseGeom then baselineSet.geom = Fingerprint.index(baseGeom) end
		baselineSource = "boot"
	elseif baselineFile then
		local normBase = normalize(baselineFile)
		if not fs.isFile(normBase) then
			error("baseline file not found: " .. baselineFile, 0)
		end
		local parsedBaseline, berr = Fingerprint.parseBaseline(fs.readFile(normBase))
		if not parsedBaseline then
			error(berr, 0)
		end
		baselineSet = { ui = parsedBaseline.ui, waits = parsedBaseline.waits, geom = parsedBaseline.geom }
		baselineSource = normBase:match("[^/]+$") or normBase
	else
		local _, projectRoot = ProjectLoader.resolveProjectManifest(projectPath)
		local autoPath = projectRoot .. "/.rbxsim/baseline.json"
		if fs.isFile(autoPath) then
			local parsedBaseline, berr = Fingerprint.parseBaseline(fs.readFile(autoPath))
			if not parsedBaseline then
				error(berr, 0)
			end
			baselineSet = { ui = parsedBaseline.ui, waits = parsedBaseline.waits, geom = parsedBaseline.geom }
			baselineSource = "auto"
		end
	end

	-- Partition current UI issues and waits against the baseline into new/known/fixed.
	local uiPartition, waitPartition
	if baselineSet then
		local allCurrentUi = Json.array()
		for _, a in audits do
			for _, issue in a.issues do
				table.insert(allCurrentUi, issue)
			end
		end
		local coverage = { client = #sim.clients > 0, clients = {} }
		for _, client in sim.clients do coverage.clients[client.id] = true end
		for _, audit in audits do coverage[audit.resolution] = true end
		uiPartition = Fingerprint.partition(allCurrentUi, baselineSet.ui, nil, coverage)
		waitPartition = Fingerprint.partition(waits, baselineSet.waits, nil, coverage)
	else
		uiPartition = { new = Json.array(), known = Json.array(), fixed = Json.array() }
		for _, a in audits do
			for _, issue in a.issues do
				table.insert(uiPartition.new, issue)
			end
		end
		waitPartition = { new = Json.array(), known = Json.array(), fixed = Json.array() }
		for _, w in waits do
			table.insert(waitPartition.new, w)
		end
	end

	local geomPartition = if geomAudit
		then Fingerprint.partition(geomAudit.issues, baselineSet and baselineSet.geom or {})
		else nil
	local newGeomErrors = 0
	if geomPartition then
		for _, finding in geomPartition.new do
			if finding.severity == "error" then newGeomErrors += 1 end
		end
	end

	if writeBaseline then
		local normOut = normalize(writeBaseline)
		local parent = normOut:match("^(.*)/[^/]+$")
		if parent and parent ~= "" and not fs.isDir(parent) then
			fs.writeDir(parent)
		end
		local meta = { project = projectPath, devicePlan = Json.array(plan), resolutions = resSpec, seconds = seconds, generatedAt = os.time() }
		fs.writeFile(normOut, Fingerprint.serializeBaseline(meta, audits, waits, if geomAudit then geomAudit.issues else nil))
	end

	local prof = summary.profile
	if measured and not prof.measured then
		prof.measured = summarizeMeasuredWindow(measured)
	end
	local perfBase = prof.measured or prof
	local perfFlags = Json.array()
	local perfFlagsStructured = Json.array()
	local function checkBudget(metric, value, limit, cap)
		if value > limit then
			table.insert(perfFlags, string.format("%s=%d (budget=%d)", metric, value, limit))
			table.insert(perfFlagsStructured, { metric = metric, value = value, budget = limit,
				severity = if cap and value > cap then "error" else "warning" })
		end
	end
	checkBudget("maxFrameInstances", perfBase.maxFrameInstances, maxInstances)
	-- Each VM renders its own set. Replicas share no draw slots across views.
	checkBudget("peakHighlightsPerView", perfBase.peakHighlightsPerView, 31, 255)
	checkBudget("maxFrameGetDescendants", perfBase.maxFrameGetDescendants or 0, maxDesc)
	if (perfBase.avgStepMs or 0) > maxAvgStep then
		table.insert(perfFlags, string.format("avgStepMs=%.2f (budget=%.2f)", perfBase.avgStepMs or 0, maxAvgStep))
		table.insert(perfFlagsStructured, { metric = "avgStepMs", value = perfBase.avgStepMs or 0, budget = maxAvgStep, severity = "warning" })
	end

	-- --diff-overlay runs BEFORE captures so capture viewport/input switches never skew GUI rects.
	local diffResult = nil
	if parsed.opts["diff-overlay"] == true then
		if not (parsed.lists.overlay and #parsed.lists.overlay > 0) then
			error("usage: rbxsim gate --diff-overlay requires --overlay", 0)
		end
		ensureBaselineSim()
		diffResult = loadAgentTools().diff(baseSim, sim, { resolutions = resolutions, baseAudits = baseAudits, patchedAudits = audits }) or {}
		diffResult.regressions = diffResult.regressions or Json.array()
	end

	local captures = Json.array()
	local captureDir = parsed.opts["capture-dir"]
	if captureDir then
		local outDir = string.gsub(normalize(captureDir), "/+$", "")
		local client = assert(sim.clients[1], "Captures require a client")
		local saved, camera = client:getDeviceState(), sim._cameraOverride
		-- Snapshots are taken in order while the client changes device; rendering them is independent work
		-- (20s a frame on a big map), so it runs afterwards in parallel.
		local jobs = {}
		local highlightGeom = parsed.opts["highlight-geom"] == true
		local function capture(name, preset, row)
			local entry = { name = name, path = outDir .. "/" .. name, ok = false, device = preset, stderr = "not rendered" }
			table.insert(captures, entry)
			table.insert(jobs, {
				entry = entry,
				row = row,
				snapshot = writeSnapshot(sim, entry.path, "client:1", false, { highlightGeom = highlightGeom, geomReport = geomAudit }),
			})
			return entry
		end
		-- Only client 1 changes. The server and all other clients keep their viewports.
		local okCap, capErr = pcall(function()
			if not fs.isDir(outDir) then fs.writeDir(outDir) end
			client:restoreDeviceState({ mode = "desktop", isConsole = false, connectedPads = {} })
			client:setDevicePreset("desktop")
			sim:clearCameraOverride()
			sim:stepFrames(1, fps)
			local desktop
			for _, row in deviceMatrix do
				if row.preset == "desktop" then desktop = row end
			end
			capture("desktop_1280x720.png", "desktop", desktop)
			local eye, target = Snapshot.computeOverviewCamera(sim, "client:1")
			sim:setCamera(eye, target)
			capture("overview.png")
			sim:clearCameraOverride()
			if mobileTouch then client:setDevicePreset("phone_se") else client:setViewport(Vector2.new(667, 375)) end
			sim:stepFrames(2, fps)
			capture("mobile_667x375.png")
			for _, row in deviceMatrix do
				if row.preset ~= "desktop" then
					client:restoreDeviceState(saved)
					client:setDevicePreset(row.preset)
					sim:stepFrames(2, fps)
					capture(row.name .. ".png", row.preset, row)
				end
			end
		end)
		sim._cameraOverride = camera
		client:restoreDeviceState(saved)
		sim.scheduler:flushDeferred()
		if not okCap then
			table.insert(captures, { name = "capture-dir", path = outDir, ok = false, stderr = tostring(capErr) })
		end
		pcall(findPython) -- resolve once, before the workers race for it
		local nextJob, busy = 1, 0
		for _ = 1, math.min(4, #jobs) do
			busy += 1
			task.spawn(function()
				while jobs[nextJob] do
					local job = jobs[nextJob]
					nextJob += 1
					local r = captureOne(nil, job.entry.path, { snapshot = job.snapshot, noTelemetry = noTelemetry, highlightGeom = highlightGeom })
					job.entry.ok, job.entry.code, job.entry.stderr = r.ok, r.code, if r.ok then nil else r.stderr
					if r.ok and job.row then job.row.capture = job.entry.path end
				end
				busy -= 1
			end)
		end
		while busy > 0 do task.wait(0.02) end
		-- Refresh runtime errors/logs/warnings after capture frames so capture-frame errors never vanish.
		local postCap = summarize(sim, parsed)
		summary.errors = postCap.errors
		summary.assets = postCap.assets
		logEntries = listFrom(sim, "getLogs", "logs")
		warningEntries = Json.array(listFrom(sim, "getWarnings", "warnings"))
		datastoreLog = Json.array(listFrom(sim, "getDatastoreLog", "datastoreLog"))
		datastoreFailed = Json.array(listFrom(sim, "getDatastoreFailed", "datastoreFailed"))
	end

	-- --fuzz-remotes: run AFTER captures + summarize so fuzz errors never pollute boot errors.
	local fuzzResult = nil
	if parsed.opts["fuzz-remotes"] == true then
		fuzzResult = loadAgentTools().fuzz(sim, {
			exploitRemotes = true,
			churnPlayers = false,
			fps = fps,
			seed = toNumber(parsed.opts.seed, 1),
			steps = toNumber(parsed.opts["fuzz-steps"] or parsed.opts.steps, 15),
			allowRemotes = parsed.lists["allow-remote"],
			denyRemotes = parsed.lists["deny-remote"],
			remoteTypes = parsed.opts["remote-types"],
		})
	end

	if waitForAnalyze then analyzeResult = waitForAnalyze() end
	local gaps = Json.array(sim:getSimGaps())
	local failReasons = Json.array()
	for _, capture in captures do
		if not capture.ok then table.insert(failReasons, "capture:" .. capture.name .. " " .. tostring(capture.stderr)) end
	end
	if mapAudit and parsed.opts["strict-map"] and #mapAudit.issues > 0 then
		table.insert(failReasons, "strictMap:" .. #mapAudit.issues)
	end
	if parsed.opts["strict-geometry"] and not skipStrictUiWait and newGeomErrors > 0 then
		table.insert(failReasons, "strictGeometry:" .. newGeomErrors)
	end
	if parsed.opts["strict-geometry"] and not skipStrictUiWait and geomAudit and geomAudit.truncated then
		table.insert(failReasons, "geometryTruncated:" .. tostring(geomAudit.skippedBudget or 0))
	end
	for _, finding in perfFlagsStructured do
		if finding.severity ~= "error" then continue end
		if finding.metric == "peakHighlightsPerView" then
			table.insert(failReasons, "highlights:" .. finding.value .. " exceeds hard cap 255")
		elseif strict or parsed.opts["audit-vfx"] then
			table.insert(failReasons, "perf:" .. finding.metric)
		end
	end
	if vfxAudit then
		local errors = 0
		for _, finding in vfxAudit.issues do
			if finding.severity == "error" then errors += 1 end
		end
		if errors > 0 then table.insert(failReasons, "vfxAudit:" .. errors) end
	end
	if probeResult ~= nil and not probeResult.ok then
		table.insert(failReasons, "probe:" .. tostring(probeResult.modulePath or parsed.opts["probe-module"] or ""))
	end
	if runAnalyze and not analyzeResult.ok then
		table.insert(failReasons, "analyze")
	end
	if scenarioResult ~= nil and not scenarioResult.ok then
		table.insert(failReasons, "scenario")
	end
	if actResult ~= nil and not actResult.ok then
		table.insert(failReasons, "act")
	end
	if #summary.errors > 0 then
		table.insert(failReasons, string.format("errors:%d", #summary.errors))
	end
	if #syntaxErrors > 0 then
		table.insert(failReasons, string.format("syntax:%d", #syntaxErrors))
	end
	if countStartedScripts(sim) == 0 and not (mapAudit or geomAudit or runAnalyze or probeResult or scenarioResult or actResult) then
		table.insert(failReasons, "nothingTested: no Script or LocalScript ran")
	end
	if strictUi and not skipStrictUiWait and #uiPartition.new > 0 then
		table.insert(failReasons, string.format("strictUi:%d new", #uiPartition.new))
	end
	if strictWaits and not skipStrictUiWait and #waitPartition.new > 0 then
		table.insert(failReasons, string.format("strictWaits:%d new", #waitPartition.new))
	end
	if strictPerf and #perfFlags > 0 then
		table.insert(failReasons, string.format("strictPerf:%d", #perfFlags))
	end
	if diffResult ~= nil and #diffResult.regressions > 0 then
		table.insert(failReasons, string.format("diff:%d regressions", #diffResult.regressions))
	end
	if fuzzResult ~= nil and not fuzzResult.ok then
		table.insert(failReasons, string.format("fuzz:%d crashes", fuzzResult.crashCount or 0))
	end
	local failed = #failReasons > 0

	pcall(function()
		sim:destroy()
	end)
	if baseSim then
		pcall(function()
			baseSim:destroy()
		end)
	end

	local wall = os.clock() - gateStarted
	if parsed.opts.json then
		emitJson({
			ok = not failed,
			project = projectPath,
			wallSeconds = wall,
			bootSeconds = bootSeconds,
			frames = frames,
			players = players,
			probe = probeResult,
			analyze = analyzeReport(analyzeResult, analyzeMax),
			scenario = scenarioResult,
			simGaps = gaps,
			mapAudit = mapAudit,
			vfxAudit = vfxAudit,
			geomAudit = geomAudit,
			act = actResult,
			errors = summary.errors,
			syntaxErrors = syntaxErrors,
			overlay = parsed.overlayReport,
			hangingWaits = #waits,
			hangingWaitsDetail = hangingWaitsDetail,
			logs = { total = #logEntries, warningCount = #warningEntries, warnings = warningEntries },
			datastore = { total = #datastoreLog, failedCount = #datastoreFailed, failed = datastoreFailed },
			chunkWarnings = chunkWarnings,
			profile = prof,
			perfFlags = perfFlags,
			perfFlagsStructured = perfFlagsStructured,
			assets = summary.assets,
			audits = audits,
			totalUiIssues = totalUiIssues,
			baseline = {
				source = baselineSource,
				ui = { new = #uiPartition.new, known = #uiPartition.known, fixed = #uiPartition.fixed, unexamined = #(uiPartition.unexamined or {}) },
				waits = { new = #waitPartition.new, known = #waitPartition.known, fixed = #waitPartition.fixed, unexamined = #(waitPartition.unexamined or {}) },
				geom = if geomPartition
					then { new = #geomPartition.new, baseline = #geomPartition.known, resolved = #geomPartition.fixed, newErrors = newGeomErrors }
					else nil,
			},
			failReasons = failReasons,
			fuzz = fuzzResult,
			diff = diffResult,
			captures = captures,
			deviceMatrix = if #plan > 0 then deviceMatrix else nil,
		})
	else
		print(string.format("[rbxsim gate] %s | players=%d | %d frames | %.2fs total (%.2fs boot)", projectPath, players, frames, wall, bootSeconds))
		printOverlay(parsed)
		printGaps(gaps)
		for name, audit in { map = mapAudit, vfx = vfxAudit } do
			print("  " .. name .. ": " .. audit.summary)
			local shown = 0
			for _, issue in audit.issues do
				shown += 1
				if shown > 20 then
					print(string.format("    ... (+%d more %s issues; use --json for full list)", #audit.issues - 20, name))
					break
				end
				print(string.format("    %s [%s] %s: %s", issue.severity, issue.kind, issue.path, issue.detail))
			end
		end
		if vfxAudit then
			local m = vfxAudit.metrics
			print(string.format("    instances=%d BulkMoveTo=%d (%d parts) highlights=%d enabled=%d particles=%d",
				m.instancesCreated, m.bulkMoveCalls, m.bulkMoveParts, m.residentHighlights, m.enabledHighlights, m.activeParticles))
		end
		if geomAudit then
			print("  geom: " .. geomAudit.summary)
			local c = geomAudit.counts or {}
			print(string.format("    z_coplanar=%d z_trans=%d dup=%d buried=%d clip=%d turntable=%d viewport=%d hidden=%d",
				c.z_fight_coplanar or 0, c.z_fight_transparent or 0, c.duplicate_part or 0,
				c.buried_dead or 0, c.component_clip or 0, c.turntable_clip or 0,
				c.viewport_precision or 0, geomAudit.hiddenFlicker or 0))
			print(string.format("  geom-baseline: new=%d, baseline=%d, resolved=%d, newErrors=%d",
				#geomPartition.new, #geomPartition.known, #geomPartition.fixed, newGeomErrors))
			local ordered = {}
			for _, f in geomPartition.new do
				if f.severity == "error" then table.insert(ordered, f) end
			end
			for _, f in geomPartition.new do
				if f.severity ~= "error" then table.insert(ordered, f) end
			end
			local shown = 0
			for _, f in ordered do
				shown += 1
				if shown > 20 then
					print(string.format("    ... (+%d more geom issues; use --json for full list)", #ordered - 20))
					break
				end
				local resTag = if f.resolution then " @" .. f.resolution else ""
				print(string.format("    %s [%s]%s %s: %s", f.severity, f.kind, resTag, tostring(f.target or f.path), f.detail))
			end
		end
		if probeResult then
			print(string.format("  probe: %s (%s, %.1fms)",
				if probeResult.ok then "PASS" else "FAIL: " .. tostring(probeResult.error),
				tostring(probeResult.modulePath or ""), probeResult.elapsedMs or 0))
		end
		if runAnalyze then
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
			"  runtime: errors=%d | warnings=%d | hangingWaits=%d (new=%d) | assets=%d (%d failed) | datastore=%d (%d failed)",
			#summary.errors,
			#warningEntries,
			#waits,
			#waitPartition.new,
			summary.assets.total,
			#summary.assets.failed,
			#datastoreLog,
			#datastoreFailed
		))
		for _, e in summary.errors do
			print("    ERROR: " .. e)
		end
		for _, s in syntaxErrors do
			print(string.format("    SYNTAX %s:%s: %s", s.path, tostring(s.line or "?"), s.message))
		end
		if #hangingWaitsDetail > 0 then
			for i = 1, math.min(#hangingWaitsDetail, 10) do
				local w = hangingWaitsDetail[i]
				if w.kind == "require" then
					print("    WAIT require of " .. (w.parentPath or w.parent) .. " never returned")
					continue
				end
				print(string.format("    WAIT %s:WaitForChild(%q)%s",
					w.parentPath or w.parent, w.name,
					if type(w.startedAt) == "number" then string.format(" for %.1fs", (sim.scheduler and sim.scheduler.now or 0) - w.startedAt) else ""))
			end
		end
		print(string.format(
			"  profile: bootWallMs=%.1f | avgStepMs=%.2f | maxStepMs=%.2f | frameDesc=%d | raycasts=%d",
			prof.bootWallMs or 0,
			perfBase.avgStepMs or 0,
			perfBase.maxStepMs or 0,
			perfBase.maxFrameGetDescendants or 0,
			prof.raycasts or 0
		))
		if #perfFlags > 0 then
			print("  PERF WARN: " .. table.concat(perfFlags, ", "))
		end
		for _, cw in chunkWarnings do
			print(string.format("  CHUNK WARN: %s (%d lines, %d bytes): %s", cw.logicalPath, cw.lines, cw.bytes, cw.warning))
		end
		local uiParts = {}
		for _, a in audits do
			table.insert(uiParts, string.format("%s=%d", a.resolution, #a.issues))
		end
		print(string.format("  ui-audit: %s (total=%d, new=%d, baseline=%d, fixed=%d, unexamined=%d)",
			table.concat(uiParts, " | "), totalUiIssues, #uiPartition.new, #uiPartition.known, #uiPartition.fixed, #(uiPartition.unexamined or {})))
		for _, row in deviceMatrix do
			local kinds = {}
			for _, k in row.kinds do
				table.insert(kinds, k.kind .. "=" .. k.count)
			end
			print(string.format("  device %s: %s %s%s, issues=%d%s", row.name, row.mode, row.controller,
				if row.console then " (10ft)" else "", row.issueCount, if #kinds > 0 then " [" .. table.concat(kinds, ", ") .. "]" else ""))
		end
		local uiToShow = if baselineSet then uiPartition.new else (function()
			local t = Json.array()
			for _, a in audits do
				for _, issue in a.issues do
					table.insert(t, issue)
				end
			end
			return t
		end)()
		for i = 1, math.min(#uiToShow, 10) do
			local issue = uiToShow[i]
			local res = " ?"
			for _, a in audits do
				if table.find(a.issues, issue) then res = a.resolution break end
			end
			print(string.format("    NEW UI %s [%s] %s: %s", res, tostring(issue.kind or "?"), tostring(issue.path or "?"), tostring(issue.message or "")))
		end
		if #uiToShow > 10 then
			print(string.format("    ... %d more UI issues", #uiToShow - 10))
		end
		for _, c in captures do
			print(string.format("  capture: %s (%s)", c.path, if c.ok then "OK" else "FAIL"))
		end
		if diffResult then
			print(string.format("  diff: %s (%d regressions)", if diffResult.ok then "PASS" else "FAIL", #diffResult.regressions))
			for _, r in diffResult.regressions do
				print("    - " .. tostring(r))
			end
		end
		if fuzzResult then
			print(string.format("  fuzz: %s (crashes=%d, remotes=%d, buttons=%d)",
				if fuzzResult.ok then "PASS" else "FAIL", fuzzResult.crashCount or 0, fuzzResult.remotesFuzzed or 0, fuzzResult.buttonsClicked or 0))
			if fuzzResult.didNothing then print("    WARN: fuzz tested 0 remotes and 0 buttons") end
		end
		if failed then
			print("FAIL REASONS: " .. table.concat(failReasons, ", "))
			if strictUi and not skipStrictUiWait and #uiPartition.new > 0 and not baselineSet then
				print("  hint: write a baseline with --write-baseline to track known UI issues, or pass --baseline <file>")
			end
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
	validateOverlays(parsed)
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
	local client = (sim.clients or {})[1]
	if dm == "client" and not client then
		error("no client available (use --players 1 or more)")
	end
	local res = table.pack(pcall(loadAgentTools().evaluate, sim, if dm == "client" then client else sim,
		if dm == "client" then client.eval else sim.evalServer, code, toNumber(parsed.opts.fps, 30)))
	local err = if res[1] then nil else tostring(res[2])
	if err == nil then
		local parts = {}
		for i = 2, res.n do
			table.insert(parts, tostring(res[i]))
		end
		if parsed.opts.json then
			emitJson({ ok = true, result = table.concat(parts, "\t") })
		else
			print(table.concat(parts, "\t"))
		end
		return 0
	end
	if parsed.opts.json then
		emitJson({ ok = false, error = err })
	else
		print("error: " .. err)
	end
	return 1
end

function commands.inspect(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim inspect <projectPath> [options]")
	end
	validateOverlays(parsed)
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

	local inspectOpts = {
		filter = parsed.opts.filter,
		maxGui = toNumber(parsed.opts["max-gui"], 80),
		audit = parsed.opts.audit == true,
	}
	local AgentTools = loadAgentTools()
	local diffOpts = {
		filter = parsed.opts.filter,
		maxGui = 100000,
		audit = false,
	}
	local before = nil
	if parsed.opts["diff-act"] == true then
		before = AgentTools.inspect(sim, diffOpts)
	end
	local actResult = applyActions(sim, parsed, fps)

	local data = AgentTools.inspect(sim, inspectOpts) or {}
	data.simGaps = Json.array(sim:getSimGaps())
	data.ok = (actResult == nil or actResult.ok) and (scenarioResult == nil or scenarioResult.ok)
	if actResult then
		data.act = actResult
	end
	if scenarioResult then
		data.scenario = scenarioResult
	end
	if parsed.opts["diff-act"] == true and before ~= nil then
		local afterFull = AgentTools.inspect(sim, diffOpts)
		data.changed = AgentTools.diffInspectSnapshots(before, afterFull)
	end

	pcall(function()
		sim:destroy()
	end)

	if parsed.opts.json then
		emitJson(data)
	else
		print("[rbxsim inspect] " .. projectPath)
		printGaps(data.simGaps)
		local s = data.summary or {}
		print(string.format(
			"  runtime: errors=%d | warnings=%d | hangingWaits=%d | assetsFailed=%d | datastoreFailed=%d",
			s.errorCount or 0, s.warningCount or 0, s.hangingWaitCount or 0, s.assetFailedCount or 0, s.datastoreFailedCount or 0
		))
		print(string.format(
			"  players: %d | gui: %d items (%d clickable) | workspace: %d parts",
			s.playerCount or 0, s.guiItemCount or 0, s.clickableCount or 0, (data.workspace and data.workspace.partCount) or 0
		))
		print(string.format("  errors: %d | hints: %d", s.errorCount or 0, #(data.diagnostics and data.diagnostics.hints or {})))
		if data.changed then
			print(string.format(
				"  changed: leaderstats=%d | guiText=%d | newErrors=%d | newWarnings=%d | remotes=%d",
				#(data.changed.leaderstats or {}), #(data.changed.guiText or {}),
				#(data.changed.newErrors or {}), #(data.changed.newWarnings or {}), #(data.changed.remotesFired or {})
			))
		end
		if data.uiAudit then
			print(string.format("  ui-audit: total=%d", data.uiAudit.total or 0))
		end
		print(Json.encode(data, false))
	end

	local failed = (actResult ~= nil and not actResult.ok) or (scenarioResult ~= nil and not scenarioResult.ok)
	return if failed then 1 else 0
end

local function cloneParsed(parsed)
	return {
		opts = (function()
			local o = {}
			for k, v in parsed.opts do
				o[k] = v
			end
			return o
		end)(),
		lists = (function()
			local l = {}
			for k, v in parsed.lists do
				l[k] = table.clone(v)
			end
			return l
		end)(),
		positional = parsed.positional,
	}
end

local AGAINST_FLAGS = optionSet("players seconds fps overlay fail-assets fail-datastore latency no-studio prod seed epoch",
	"signal-behavior resolution scenario act")

-- Applies --against-flag "<opt> [val]" strings to a cloned parsed table.
local function applyAgainstFlags(p, flags)
	for _, f in flags or {} do
		local rawName, val = string.match(f, "^%s*([^%s]+)%s*(.*)$")
		if not rawName then
			error("invalid --against-flag: empty specification")
		end
		local name = string.gsub(rawName, "^%-+", "")
		val = if val then string.match(val, "^(.-)%s*$") else nil
		val = if val and val ~= "" then val else nil
		if (BOOLEAN[name] or VALUE_OPTS[name]) and not AGAINST_FLAGS[name] then
			error("--against-flag --" .. name .. " has no effect on a diff", 0)
		end
		if val then checkNumber(name, val) end
		if BOOLEAN[name] then
			p.opts[name] = true
		elseif REPEATABLE[name] then
			if not val then
				error("--against-flag --" .. name .. " expects a value")
			end
			p.lists[name] = p.lists[name] or {}
			table.insert(p.lists[name], val)
		elseif VALUE_OPTS[name] then
			if not val then
				error("--against-flag --" .. name .. " expects a value")
			end
			p.opts[name] = val
		else
			error("unknown option in --against-flag: --" .. name)
		end
	end
end

function commands.diff(parsed): number
	local projectPath = parsed.positional[2]
	if not projectPath then
		error("usage: rbxsim diff <projectPath> [options]")
	end
	validateOverlays(parsed)
	local hasOverlay = parsed.lists.overlay and #parsed.lists.overlay > 0
	local hasAgainstFlag = parsed.lists["against-flag"] and #parsed.lists["against-flag"] > 0
	if not hasOverlay and not hasAgainstFlag then
		error("usage: rbxsim diff <projectPath> --overlay <dir>... | --against-flag \"<opt> [val]\"...")
	end
	local SimWorld = loadSimWorld()

	-- Baseline runs with overlays removed AND --against-flag values stripped (not applied).
	-- Patched runs with overlays kept AND --against-flag values applied on top.
	local baseParsed = cloneParsed(parsed)
	baseParsed.lists.overlay = nil
	baseParsed.lists["against-flag"] = nil
	local patchParsed = cloneParsed(parsed)
	applyAgainstFlags(patchParsed, parsed.lists["against-flag"])

	local function bootAndRun(p)
		local pFps = toNumber(p.opts.fps, 30)
		local pSeconds = toNumber(p.opts.seconds, 2)
		local sim = bootWorld(SimWorld, projectPath, bootOptions(p, { fps = pFps }))
		stepFor(sim, pSeconds, pFps)
		local scenarioResult = nil
		if p.opts.scenario then
			local okRun, res = runScenario(p.opts.scenario, scenarioContext(SimWorld, projectPath, p, sim))
			scenarioResult = { ok = okRun and res ~= false, error = if not okRun then tostring(res) elseif res == false then "scenario returned false" else nil }
		end
		local actResult = applyActions(sim, p, pFps)
		return sim, scenarioResult, actResult
	end

	local baseSim, baseScenario, baseAct = bootAndRun(baseParsed)
	local patchSim, patchScenario, patchAct = bootAndRun(patchParsed)

	local d = loadAgentTools().diff(baseSim, patchSim, {
		resolutions = parsed.opts.resolutions,
	}) or {}
	d.simGaps = Json.array(patchSim:getSimGaps())
	d.overlay = parsed.overlayReport
	d.regressions = d.regressions or Json.array()
	-- Preserve & report both baseline and patched act/scenario results.
	d.baseline = d.baseline or {}
	d.baseline.scenario = baseScenario
	d.baseline.act = baseAct
	d.patched = d.patched or {}
	d.patched.scenario = patchScenario
	d.patched.act = patchAct
	if baseScenario and not baseScenario.ok then
		table.insert(d.regressions, "baseline scenario: " .. tostring(baseScenario.error))
		d.ok = false
	end
	if baseAct and not baseAct.ok then
		table.insert(d.regressions, "baseline act: " .. tostring(baseAct.error or "unknown error"))
		d.ok = false
	end
	if patchScenario and not patchScenario.ok then
		table.insert(d.regressions, "scenario: " .. tostring(patchScenario.error))
		d.ok = false
	end
	if patchAct and not patchAct.ok then
		table.insert(d.regressions, "act: " .. tostring(patchAct.error or "unknown error"))
		d.ok = false
	end

	local baseSyntax = {}
	for _, s in findSyntaxErrors(baseSim) do baseSyntax[s.path] = true end
	d.syntaxErrors = Json.array()
	for _, s in findSyntaxErrors(patchSim) do
		if baseSyntax[s.path] then continue end
		table.insert(d.syntaxErrors, s)
		table.insert(d.regressions, string.format("syntax error in %s:%s: %s", s.path, tostring(s.line or "?"), s.message))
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
		local captureError = if not rBase.ok then rBase.stderr elseif not rPatch.ok then rPatch.stderr else nil
		if not captureError then
			local okExec, execRes = pcall(process.exec, findPython(), { rbxsimRoot .. "/renderer/render.py", "--diff", basePng, patchPng, "--out", diffPng })
			local okJson, visual = pcall(function() return serde.decode("json", execRes.stdout) end)
			if okExec and execRes.ok and okJson and type(visual) == "table" then
				d.visualDiff = visual
			else
				captureError = if okExec then execRes.stderr else tostring(execRes)
			end
		end
		if captureError then
			table.insert(d.regressions, "capture failed: " .. trunc(tostring(captureError), 400))
			d.ok = false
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
		printOverlay(parsed)
		printGaps(d.simGaps)
		print(string.format("  ok: %s", if d.ok then "true" else "false"))
		print(string.format("  regressions: %d", #d.regressions))
		for _, r in d.regressions do
			print("    - " .. tostring(r))
		end
		local function showSection(label: string, items: { any }, fmt: (any) -> string)
			if not items or #items == 0 then return end
			print(string.format("  %s: %d", label, #items))
			for i = 1, math.min(#items, 10) do
				print("    " .. fmt(items[i]))
			end
			if #items > 10 then
				print(string.format("    ... %d more", #items - 10))
			end
		end
		if d.errors then
			showSection("errors.added", d.errors.added, function(m) return tostring(m) end)
		end
		if d.uiAudit then
			showSection("uiAudit.added", d.uiAudit.addedIssues, function(i)
				return string.format("[%s] %s: %s", tostring(i.kind or "?"), tostring(i.path or "?"), tostring(i.message or ""))
			end)
		end
		if d.hangingWaits then
			showSection("hangingWaits.added", d.hangingWaits.added, function(fp) return tostring(fp) end)
		end
		if d.gui then
			showSection("gui.textChanges", d.gui.textChanges, function(c)
				return string.format("%s: %q -> %q", tostring(c.path), tostring(c.before), tostring(c.after))
			end)
		end
		if d.remotes then
			showSection("remotes.addedRemotes", d.remotes.addedRemotes, function(p) return tostring(p) end)
			showSection("remotes.callDeltas", d.remotes.callDeltas, function(c)
				return string.format("%s: %s -> %s (delta=%s)", tostring(c.path), tostring(c.before), tostring(c.after), tostring(c.delta))
			end)
		end
		if d.workspace then
			showSection("workspace.addedModels", d.workspace.addedModels, function(m) return tostring(m) end)
			showSection("workspace.removedModels", d.workspace.removedModels, function(m) return tostring(m) end)
		end
		if d.profile then
			local parts = {}
			for key, ch in d.profile do
				if type(ch) == "table" and type(ch.delta) == "number" then
					table.insert(parts, string.format("%s=%+g", key, ch.delta))
				end
			end
			if #parts > 0 then
				print("  profile: " .. table.concat(parts, ", "))
			end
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
	validateOverlays(parsed)
	local SimWorld = loadSimWorld()
	local fps = toNumber(parsed.opts.fps, 30)
	local seconds = toNumber(parsed.opts.seconds, 2)
	local sim = bootWorld(SimWorld, projectPath, bootOptions(parsed, { fps = fps }))
	stepFor(sim, seconds, fps)

	-- --act runs after stepFor; a failed action exits 1 before fuzzing (and is reported in JSON).
	local actResult = applyActions(sim, parsed, fps)
	if actResult ~= nil and not actResult.ok then
		pcall(function()
			sim:destroy()
		end)
		local payload = { ok = false, act = actResult, crashes = Json.array(), crashCount = 0 }
		if parsed.opts.json then
			emitJson(payload)
		else
			print(string.format("[rbxsim fuzz] %s", projectPath))
			print("  act: FAIL " .. tostring(actResult.error or "unknown error"))
		end
		return 1
	end

	local res = loadAgentTools().fuzz(sim, {
		seed = toNumber(parsed.opts.seed, 1),
		steps = toNumber(parsed.opts["fuzz-steps"] or parsed.opts.steps, 15),
		fps = fps,
		exploitRemotes = parsed.opts["exploit-remotes"] == true,
		churnPlayers = parsed.opts["no-churn"] ~= true,
		allowRemotes = parsed.lists["allow-remote"],
		denyRemotes = parsed.lists["deny-remote"],
		remoteTypes = parsed.opts["remote-types"],
	})
	if actResult ~= nil then
		res.act = actResult
	end

	pcall(function()
		sim:destroy()
	end)

	if parsed.opts.json then
		emitJson(res)
	else
		print(string.format("[rbxsim fuzz] %s", projectPath))
		printGaps(res.simGaps)
		print(string.format("  ok: %s", if res.ok then "true" else "false"))
		print(string.format(
			"  seed=%s | actionsRun=%s | buttonsClicked=%s | remotesFuzzed=%s",
			tostring(res.seed),
			tostring(res.actionsRun),
			tostring(res.buttonsClicked),
			tostring(res.remotesFuzzed)
		))
		if res.startupErrorCount and res.startupErrorCount > 0 then
			print(string.format("  startupErrors: %d", res.startupErrorCount))
			for i = 1, math.min(#(res.startupErrors or {}), 10) do
				print("    " .. tostring(res.startupErrors[i]))
			end
		end
		if res.didNothing == true then
			print("WARN: fuzz tested 0 remotes and 0 buttons; pass --exploit-remotes or add interactive GUI/remotes")
		end
		if res.crashes and #res.crashes > 0 then
			for _, c in res.crashes do
				local payloads = if type(c.payloads) == "table" then table.concat(c.payloads, ",") else tostring(c.payloads or "")
				print(string.format("  CRASH [%s] %s (count=%s, payloads=%s): %s",
					tostring(c.kind or "?"), tostring(c.target or "?"),
					tostring(c.errorCount or 0), payloads, tostring(c.firstError or c.message or c.error or "")))
				if c.repro then
					print("    repro: " .. tostring(c.repro))
				end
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
		reportError(parsed)
		return 2
	end
	if parsed.opts.version == true then
		local build = buildInfo()
		print(string.format("rbxsim %s (%s%s)", VERSION, build.sha, if build.dirty then "-dirty" else ""))
		return 0
	end
	local name = parsed.positional[1]
	if parsed.opts.help or name == nil or name == "help" then
		if name ~= nil and COMMAND_HELP[name] then
			print(COMMAND_HELP[name])
		else
			print(USAGE)
		end
		return 0
	end
	runEpoch = toNumber(parsed.opts.epoch, runEpoch)
	local command = commands[name]
	if not command then
		reportError("unknown command '" .. tostring(name) .. "'")
		if not parsed.opts.json then print(USAGE) end
		return 2
	end
	local okArgs, argError = pcall(checkCommandArgs, name, parsed)
	if not okArgs then
		reportError(argError)
		return 2
	end
	local success, code = pcall(command, parsed)
	local diagDir = parsed.opts["_diag-dir"]
	if parsed.opts["_isolated-worker"] == true and diagDir and diagDir ~= "" then
		pcall(fs.writeFile, diagDir .. "/done.marker", if success then "ok" else "error")
	end
	if not success then
		if unfinishedAnalysis then
			pcall(function() unfinishedAnalysis.child:kill() end)
			while not unfinishedAnalysis.done do task.wait(0.01) end
		end
		reportError(code)
	end
	if bootedWorld and not parsed.opts.json and not (success and code <= 0) then
		print(string.format("replay with the same clock: --epoch %d", runEpoch))
	end
	return if success then code else 1
end

local finished, exitCode = pcall(main)
if not finished then pcall(stdio.ewrite, tostring(exitCode) .. "\n") end
if runFolder and (not finished or exitCode >= 0) then pcall(fs.removeDir, runFolder) end
if not finished then process.exit(1) end
if exitCode >= 0 then
	if ownDoneFile and fs.isFile(ownDoneFile) then
		local ok, err = pcall(fs.writeFile, ownDoneFile, "done")
		if not ok then pcall(stdio.ewrite, string.format("rbxsim: cannot write %s: %s\n", ownDoneFile, tostring(err))) end
	end
	process.exit(if table.find(process.args, "--_supervised") then exitCode + DONE else exitCode)
end
