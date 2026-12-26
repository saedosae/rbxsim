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

local serde = require("@lune/serde")
local VERSION = "0.9.0"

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

local function printVersion()
	local build = buildInfo()
	print(string.format("rbxsim %s (%s%s)", VERSION, build.sha, if build.dirty then "-dirty" else ""))
end

local first = if process.args[1] == "--" then 2 else 1
if #process.args == first and process.args[first] == "--version" then
	printVersion()
	process.exit(0)
end

local source = debug.info(1, "s")
local path = string.gsub(source, "[^/\\]*$", "cliMain.luau", 1)
local run = luau.load(fs.readFile(path), { debugName = "@" .. source })
local main, cleanup = run({
	rbxsimRoot = rbxsimRoot, buildInfo = buildInfo, printVersion = printVersion, normalize = normalize,
	timeoutSeconds = timeoutSeconds, launchChild = launchChild, verdictOf = verdictOf, runLimited = runLimited,
})

local finished, exitCode = pcall(main)
if not finished then pcall(stdio.ewrite, tostring(exitCode) .. "\n") end
if not finished or exitCode >= 0 then cleanup() end
if not finished then process.exit(1) end
if exitCode >= 0 then
	if ownDoneFile and fs.isFile(ownDoneFile) then
		local ok, err = pcall(fs.writeFile, ownDoneFile, "done")
		if not ok then pcall(stdio.ewrite, string.format("rbxsim: cannot write %s: %s\n", ownDoneFile, tostring(err))) end
	end
	process.exit(if table.find(process.args, "--_supervised") then exitCode + DONE else exitCode)
end
