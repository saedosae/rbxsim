--!nonstrict
-- Agent-facing CLI: inspect, diff, fuzz, --act, --latency, --fail-datastore, render.py --diff,
-- baseline-aware gate (--baseline/--write-baseline/--strict-*), one-shot gate hubs
-- (--fuzz-remotes/--diff-overlay/--probe-module/--isolate) and the inspect/diff/fuzz fixes.
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local task = require("@lune/task")

local AgentTools = require("../src/engine/AgentTools")
local SimWorld = require("../src/engine/SimWorld")

local function normalize(path: string): string
	return (string.gsub(path, "\\", "/"))
end

local function rbxsimRoot(): string
	local env = process.env.RBXSIM_ROOT
	if env and env ~= "" then
		return normalize(env)
	end
	local source = normalize(debug.info(1, "s") or "")
	local dir = string.match(source, "^(.*)/[^/]*$") or "."
	return (string.match(dir, "^(.*)/[^/]*$")) or ".."
end
local ROOT = rbxsimRoot()

local function tempDir(label: string): string
	local base = normalize(process.env.TEMP or process.env.TMP or ".")
	return string.format("%s/rbxsim_%s_%d_%d", base, label, os.time(), math.random(1, 1e6))
end

local function writeFiles(root: string, files: { [string]: string })
	for rel, content in files do
		local full = root .. "/" .. rel
		fs.writeDir((string.match(full, "^(.*)/[^/]+$")))
		fs.writeFile(full, content)
	end
end

local lunePath: string? = nil
local function resolveLune(): string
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

-- Resolved once per spec file: probing `lune --version` before every CLI call cost ~14s a run.
local function luneExecutable(): string
	lunePath = lunePath or resolveLune()
	return lunePath :: string
end

local function runCli(args: { string }, cwd: string?)
	local full = { "run", ROOT .. "/src/cli.luau", "--" }
	for _, a in args do
		table.insert(full, a)
	end
	return process.exec(luneExecutable(), full, { cwd = cwd, env = { RBXSIM_ROOT = ROOT } })
end

local function findPython(): string?
	for _, exe in { "python", "py", "python3" } do
		local launched, res = pcall(process.exec, exe, { "--version" })
		if launched and res.ok then
			return exe
		end
	end
	return nil
end

local PROJECT = [[{
  "name": "AgentSpec",
  "tree": {
    "$className": "DataModel",
    "ServerScriptService": { "$className": "ServerScriptService", "$path": "src/server" },
    "ReplicatedStorage": { "$className": "ReplicatedStorage", "$path": "src/shared" },
    "StarterPlayer": {
      "$className": "StarterPlayer",
      "StarterPlayerScripts": { "$className": "StarterPlayerScripts", "$path": "src/client" }
    }
  }
}]]

local SHOP_SERVER = [[
local Players = game:GetService("Players")
local buy = Instance.new("RemoteEvent")
buy.Name = "Buy"
buy.Parent = game:GetService("ReplicatedStorage")

local model = Instance.new("Model")
model.Name = "Shop"
local part = Instance.new("Part")
part.Name = "Counter"
part.Anchored = true
part.Size = Vector3.new(4, 4, 4)
part.Parent = model
model.Parent = workspace

local function onPlayer(player)
	local stats = Instance.new("Folder")
	stats.Name = "leaderstats"
	local gold = Instance.new("IntValue")
	gold.Name = "Gold"
	gold.Value = 5
	gold.Parent = stats
	stats.Parent = player
end
Players.PlayerAdded:Connect(onPlayer)
for _, player in Players:GetPlayers() do
	onPlayer(player)
end

buy.OnServerEvent:Connect(function()
	workspace:SetAttribute("Bought", true)
end)
]]

local SHOP_CLIENT = [[
local buy = game:GetService("ReplicatedStorage"):WaitForChild("Buy")
local gui = Instance.new("ScreenGui")
gui.Name = "Hud"
gui.Parent = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
local button = Instance.new("TextButton")
button.Name = "BuyButton"
button.Text = "Buy"
button.Size = UDim2.fromOffset(160, 50)
button.Position = UDim2.fromOffset(40, 40)
button.Parent = gui
button.Activated:Connect(function()
	buy:FireServer()
end)
buy:FireServer()
]]

-- Writes a throwaway project, runs fn(root), always removes it.
local function withProject(files: { [string]: string }, fn: (string) -> ())
	local root = tempDir("agent")
	local all = {
		["default.project.json"] = PROJECT,
		["src/server/Main.server.luau"] = "print('server')",
		["src/client/Main.client.luau"] = "print('client')",
		["src/shared/Placeholder.luau"] = "return {}",
	}
	for k, v in files do
		all[k] = v
	end
	writeFiles(root, all)
	local ok, err = pcall(fn, root)
	pcall(fs.removeDir, root)
	if not ok then
		error(err, 0)
	end
end

local SHOP = {
	["src/server/Main.server.luau"] = SHOP_SERVER,
	["src/client/Main.client.luau"] = SHOP_CLIENT,
}

local INSPECT_SHOP = {
	["src/server/Main.server.luau"] = SHOP_SERVER .. [[
local prompt = Instance.new("ProximityPrompt")
prompt.Name = "ShopPrompt"
prompt.Parent = part
prompt.Triggered:Connect(function(player)
	workspace:SetAttribute("PromptPlayer", player.Name)
end)
buy.OnServerEvent:Connect(function(_, ...)
	local value, second = ...
	workspace:SetAttribute("RemoteArgCount", select("#", ...))
	workspace:SetAttribute("RemoteValue", if type(value) == "table" then value.name else value)
	workspace:SetAttribute("RemoteSecond", second)
end)
local sign = Instance.new("SurfaceGui")
sign.Name = "Sign"
sign.Face = Enum.NormalId.Right
sign.CanvasSize = Vector2.new(640, 320)
sign.Parent = part
local label = Instance.new("TextLabel")
label.Text = "Open"
label.Parent = sign
local hidden = Instance.new("Frame")
hidden.Visible = false
hidden.Parent = sign
local hiddenLabel = Instance.new("TextLabel")
hiddenLabel.Text = "Hidden"
hiddenLabel.Parent = hidden
workspace:WaitForChild("NeverArrives", 50)
]],
	["src/client/Main.client.luau"] = SHOP_CLIENT .. [[
local box = Instance.new("TextBox")
box.Name = "Search"
box.Position = UDim2.fromOffset(40, 100)
box.Size = UDim2.fromOffset(160, 30)
box.Parent = gui
local overlay = Instance.new("ScreenGui")
overlay.Name = "Overlay"
overlay.Enabled = false
overlay.IgnoreGuiInset = true
overlay.DisplayOrder = -1
overlay.Parent = gui.Parent
local sign = Instance.new("SurfaceGui")
sign.Name = "ClientSign"
sign.Adornee = workspace:WaitForChild("Shop"):WaitForChild("Counter")
sign.Parent = gui.Parent
local label = Instance.new("TextButton")
label.Text = "Client text"
label.Parent = sign
]],
}

-- A 24x24 touch button: `small_touch_target` in every audit below 900x500.
local SMALL_CLIENT = [[
local gui = Instance.new("ScreenGui")
gui.Name = "Hud"
gui.Parent = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
local button = Instance.new("TextButton")
button.Name = "TouchOnly"
button.Text = "Tap"
button.Size = UDim2.fromOffset(24, 24)
button.Position = UDim2.fromOffset(10, 10)
button.Parent = gui
]]

-- Same button at +1px, to prove fingerprints ignore sub-pixel-ish layout drift.
local MOVED_CLIENT = [[
local gui = Instance.new("ScreenGui")
gui.Name = "Hud"
gui.Parent = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
local button = Instance.new("TextButton")
button.Name = "TouchOnly"
button.Text = "Tap"
button.Size = UDim2.fromOffset(24, 24)
button.Position = UDim2.fromOffset(11, 10)
button.Parent = gui
]]

-- A second small button so an overlay adds exactly one new UI fingerprint.
local SECOND_SMALL_CLIENT = SMALL_CLIENT
	.. [[
local second = Instance.new("TextButton")
second.Name = "SecondSmall"
second.Text = "No"
second.Size = UDim2.fromOffset(20, 20)
second.Position = UDim2.fromOffset(60, 10)
second.Parent = gui
]]

local HANGING_SERVER = "workspace:WaitForChild('NeverArrives', 50)"

local UNGUARDED_REMOTE = [[
local remote = Instance.new("RemoteEvent")
remote.Name = "SetAmount"
remote.Parent = game:GetService("ReplicatedStorage")
remote.OnServerEvent:Connect(function(_, arg)
	error("bad " .. tostring(arg))
end)
]]

local GUARDED_REMOTE = [[
local remote = Instance.new("RemoteEvent")
remote.Name = "SetAmount"
remote.Parent = game:GetService("ReplicatedStorage")
remote.OnServerEvent:Connect(function(_, arg)
	if type(arg) ~= "number" then return end
end)
]]

local DATASTORE_SERVER = [[
local store = game:GetService("DataStoreService"):GetDataStore("PlayerStore")
store:GetAsync("k")
]]

local STUDIO_ONLY_SERVER = [[
local RunService = game:GetService("RunService")
if RunService:IsStudio() then
	local dev = Instance.new("RemoteEvent")
	dev.Name = "DevOnly"
	dev.Parent = game:GetService("ReplicatedStorage")
	dev.OnServerEvent:Connect(function() error("dev-only handler") end)
end
]]

local DELAYED_SERVER = [[
local remote = Instance.new("RemoteEvent")
remote.Name = "Slow"
remote.Parent = game:GetService("ReplicatedStorage")
remote.OnServerEvent:Connect(function()
	task.delay(0.1, function()
		error("delayed boom")
	end)
end)
]]

-- Two events and one function, so --allow-remote/--deny-remote/--remote-types are observable.
local TWO_REMOTES = {
	["src/server/Main.server.luau"] = [[
local rs = game:GetService("ReplicatedStorage")
local alpha = Instance.new("RemoteEvent")
alpha.Name = "Alpha"
alpha.Parent = rs
alpha.OnServerEvent:Connect(function() error("alpha boom") end)
local beta = Instance.new("RemoteEvent")
beta.Name = "Beta"
beta.Parent = rs
beta.OnServerEvent:Connect(function() error("beta boom") end)
local fetch = Instance.new("RemoteFunction")
fetch.Name = "Fetch"
fetch.Parent = rs
fetch.OnServerInvoke = function() error("fetch boom") end
]],
}

-- A menu button that reveals the only interactive control, so --act is required to reach it.
local NAV_CLIENT = [[
local gui = Instance.new("ScreenGui")
gui.Name = "Hud"
gui.Parent = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
local open = Instance.new("TextButton")
open.Name = "OpenMenu"
open.Text = "Menu"
open.Size = UDim2.fromOffset(120, 44)
open.Position = UDim2.fromOffset(20, 20)
open.Parent = gui
local boom = Instance.new("TextButton")
boom.Name = "Boom"
boom.Text = "Buy"
boom.Size = UDim2.fromOffset(120, 44)
boom.Position = UDim2.fromOffset(20, 80)
boom.Visible = false
boom.Parent = gui
open.Activated:Connect(function()
	open.Visible = false
	boom.Visible = true
end)
boom.Activated:Connect(function()
	error("boom behind menu")
end)
]]

local STOCK_SERVER = [[
local Players = game:GetService("Players")
local buy = Instance.new("RemoteEvent")
buy.Name = "Buy"
buy.Parent = game:GetService("ReplicatedStorage")
local function onPlayer(player)
	local stats = Instance.new("Folder")
	stats.Name = "leaderstats"
	local gold = Instance.new("IntValue")
	gold.Name = "Gold"
	gold.Value = 5
	gold.Parent = stats
	stats.Parent = player
end
Players.PlayerAdded:Connect(onPlayer)
for _, player in Players:GetPlayers() do
	onPlayer(player)
end
buy.OnServerEvent:Connect(function(player)
	local stats = player:FindFirstChild("leaderstats")
	if stats then
		stats.Gold.Value = stats.Gold.Value + 1
	end
end)
]]

local STOCK_CLIENT = [[
local gui = Instance.new("ScreenGui")
gui.Name = "Hud"
gui.Parent = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
local button = Instance.new("TextButton")
button.Name = "BuyButton"
button.Text = "Buy"
button.Size = UDim2.fromOffset(160, 50)
button.Position = UDim2.fromOffset(40, 40)
button.Parent = gui
]]

local STOCK = {
	["src/server/Main.server.luau"] = STOCK_SERVER,
	["src/client/Main.client.luau"] = STOCK_CLIENT,
}

-- A GUI button, a remote, a hanging wait and an error: one distinctive word each.
-- Separate scripts so the wait and the error both happen in the same boot.
local FILTER = {
	["src/server/Buy.server.luau"] = [[
local buy = Instance.new("RemoteEvent")
buy.Name = "Buy"
buy.Parent = game:GetService("ReplicatedStorage")
]],
	["src/server/Wait.server.luau"] = HANGING_SERVER,
	["src/server/Error.server.luau"] = "error('filter_marker_error')",
	["src/client/Main.client.luau"] = STOCK_CLIENT,
}

return function(t)
	local function run(args: { string }, code: number, cwd: string?)
		local res = runCli(args, cwd)
		t.eq(res.code, code, table.concat(args, " ") .. "\n" .. res.stdout .. res.stderr)
		return res
	end
	local function runJson(args: { string }, code: number, cwd: string?): any
		return serde.decode("json", run(args, code, cwd).stdout)
	end

	t.slow("inspect --json returns GUI rects, workspace bounds, player leaderstats & remote stats", function()
		withProject(SHOP, function(root)
			local data = runJson({ "inspect", root, "--seconds", "0.5", "--json" }, 0)
			local button
			for _, item in data.gui.items do
				if item.text == "Buy" then
					button = item
				end
			end
			t.ok(button, "Buy button listed in gui.items")
			t.eq(button.clickable, true)
			t.near(button.rect.w, 160, 1)
			t.near(button.rect.h, 50, 1)
			local shop
			for _, model in data.workspace.models do
				if model.name == "Shop" then
					shop = model
				end
			end
			t.ok(shop, "Shop model listed in workspace.models")
			t.eq(shop.partCount, 1)
			t.ok(shop.bounds ~= nil, "model bounds")
			t.ok(data.players[1].leaderstats, "players[1].leaderstats")
			t.eq(data.players[1].leaderstats.Gold, 5)
			t.ok(#data.remotes.items >= 1, "remotes.items")
			t.ok(data.remotes.totalCalls >= 1, "remotes.totalCalls")
			t.eq(data.uiAudit, nil)
		end)
	end)

	t.slow("inspect --audit reports clean waits, screen and surface GUIs, and the UI audit", function()
		withProject(INSPECT_SHOP, function(root)
			local res = run({ "inspect", root, "--seconds", "0.5", "--audit", "--json" }, 0)
			local data = serde.decode("json", res.stdout)
			local wait = data.diagnostics.hangingWaits[1]
			t.eq(wait.parent, "Workspace")
			t.eq(wait.name, "NeverArrives")
			t.eq(type(wait.startedAt), "number")
			t.eq(wait.timeout, 50)
			t.eq(type(wait.vmId), "string")
			t.ok(not res.stdout:find("thread:", 1, true) and not res.stdout:find("function:", 1, true))
			t.eq(data.screenGuis[1].name, "Overlay")
			t.eq(data.screenGuis[1].enabled, false)
			t.eq(data.screenGuis[1].displayOrder, -1)
			t.eq(data.screenGuis[1].ignoreGuiInset, true)
			t.eq(data.screenGuis[1].visibleCount, 0)
			t.eq(data.screenGuis[2].name, "Hud")
			t.eq(data.screenGuis[2].visibleCount, 2)
			t.eq(#data.surfaceGuis, 2)
			t.eq(data.surfaceGuis[1].texts[1], "Client text")
			local sign = data.surfaceGuis[2]
			t.eq(sign.path, "Workspace.Shop.Counter.Sign")
			t.eq(sign.adornee, "Workspace.Shop.Counter")
			t.eq(sign.face, "Right")
			t.eq(sign.canvasSize[1], 640)
			t.eq(sign.canvasSize[2], 320)
			t.eq(#sign.texts, 1)
			t.eq(sign.texts[1], "Open")
			t.eq(data.uiAudit.total, #data.uiAudit.issues)
		end)
	end)

	t.slow("--act edits GUI, triggers prompts and remotes, audits, sets cameras, and captures nested paths", function()
		withProject(INSPECT_SHOP, function(root)
			local snap = root .. "/shots/nested/overview.png"
			local data = runJson({
				"inspect", root, "--seconds", "0.5", "--json",
				"--act", "hideGui:playergui.hud; showGui:Hud; setText:Hud.Search=a=b; prompt:ShopPrompt; step:1",
				"--act", "assert:workspace:GetAttribute('PromptPlayer') ~= nil",
				"--act", "assertClient:game.Players.LocalPlayer.PlayerGui.Hud.Search.Text == 'a=b'",
				"--act", [[eval:local a=1\; return a; audit; audit:667x375; camera:1,2,3:0,1,0:55; camera:overview]],
				"--act", "snap:" .. snap .. "; camera:clear",
				"--act", [[fireRemote:ReplicatedStorage.Buy:[7,"a:b"]; step:1; assert:workspace:GetAttribute("RemoteValue") == 7]],
				"--act", [[assert:workspace:GetAttribute("RemoteSecond") == "a:b"; fireRemote:Buy:{"name":"object"}; step:1]],
				"--act", [[assert:workspace:GetAttribute("RemoteValue") == "object"; fireRemote:Buy; step:1]],
				"--act", [[assert:workspace:GetAttribute("RemoteArgCount") == 0]],
				"--act", [[setText:Hud.Search=tail\\; assertClient:game.Players.LocalPlayer.PlayerGui.Hud.Search.Text == "tail" .. string.char(92)]],
			}, 0)
			t.eq(data.act.log[1].result, false)
			t.eq(data.act.log[2].result, true)
			t.eq(data.act.log[8].result, 1)
			t.eq(data.act.log[9].result.total, #data.act.log[9].result.issues)
			t.eq(data.act.log[10].result.total, #data.act.log[10].result.issues)
			t.ok(fs.isFile(snap), "nested snap exists")
			local invalid = runJson({ "inspect", root, "--seconds", "0.5", "--act", "fireRemote:Buy:[bad", "--json" }, 1)
			t.contains(invalid.act.error, "Invalid JSON arguments")
			local missing = runJson({ "inspect", root, "--act", "hideGui:missing", "--json" }, 1)
			t.contains(missing.act.error, "ScreenGui not found")
		end)
	end)

	t.slow("boot and gate resolve relative project and overlay paths from the project directory", function()
		withProject({}, function(root)
			writeFiles(root .. "/staged", {
				["./src/server/Main.server.luau"] = "workspace:SetAttribute('Staged', true)",
			})
			run({ "boot", ".", "--seconds", "0.2" }, 0, root)
			run({
				"gate", ".", "--overlay", "./staged", "--seconds", "0.2",
				"--act", "assert:workspace:GetAttribute('Staged') == true",
			}, 0, root)
			run({ "boot", "..", "--seconds", "0.2" }, 0, root .. "/staged")
		end)
	end)

	t.slow("gate --mobile-touch audits touch-specific controls and captures desktop, overview, then mobile", function()
		withProject({
			["src/client/Main.client.luau"] = [[
local input = game:GetService("UserInputService")
local gui = Instance.new("ScreenGui")
gui.Parent = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
local button = Instance.new("TextButton")
button.Name = "TouchOnly"
button.Text = ""
button.Size = UDim2.fromOffset(24, 24)
button.Visible = input.TouchEnabled
button.Parent = gui
input.LastInputTypeChanged:Connect(function()
	button.Visible = input.TouchEnabled
end)
]],
		}, function(root)
			local data = runJson({
				"gate", ".", "--seconds", "0.2", "--mobile-touch", "--capture-dir", "captures", "--json",
			}, 0, root)
			t.eq(#data.audits[1].issues, 0)
			for i = 2, 3 do
				t.eq(data.audits[i].issues[1].kind, "small_touch_target")
				t.contains(data.audits[i].issues[1].path, "TouchOnly")
			end
			for i, name in { "desktop_1280x720.png", "overview.png", "mobile_667x375.png" } do
				t.eq(data.captures[i].name, name)
				t.eq(data.captures[i].ok, true)
				t.ok(fs.isFile(root .. "/captures/" .. name))
			end
			local reversed = runJson({
				"gate", ".", "--seconds", "0.2", "--resolutions", "667x375,1280x720", "--mobile-touch", "--json",
			}, 0, root)
			t.eq(reversed.audits[1].issues[1].kind, "small_touch_target")
			t.eq(#reversed.audits[2].issues, 0, "desktop mode restored after 667x375 touch audit")
		end)
	end)

	t.slow("gate --analyze skips non-project overlay scripts and analyzes optional mapped paths", function()
		local project = PROJECT:gsub('"src/shared"', '{"optional":"mapped/shared"}')
		withProject({
			["default.project.json"] = project,
			["mapped/shared/Baseline.luau"] = "return 42",
		}, function(root)
			writeFiles(root .. "/staged", {
				["src/server/Clean.luau"] = "return 1",
				["mapped/shared/Patch.luau"] = "return 2",
				["tools/extra.luau"] = "--!strict\nlocal broken: number = 'bad'\nreturn broken",
			})
			local args = { "gate", ".", "--overlay", "./staged", "--analyze", "--seconds", "0.2", "--json" }
			local data = runJson(args, 0, root)
			t.eq(data.analyze.ran, true)
			t.eq(data.analyze.skippedNonProject, 1)
			t.eq(data.analyze.touchedCount, 2)
			t.eq(data.analyze.errorCount, 0)
			table.insert(args, "--analyze-scope")
			table.insert(args, "all")
			data = runJson(args, 0, root)
			t.eq(data.analyze.ran, true)
			t.eq(data.analyze.skippedNonProject, 1)
			writeFiles(root .. "/staged", {
				["mapped/shared/Patch.luau"] = "--!strict\nlocal broken: number = 'bad'\nreturn broken",
			})
			data = runJson(args, 1, root)
			t.eq(data.analyze.errorCount, 1)
			t.eq(data.analyze.diagnostics[1].file, "mapped/shared/Patch.luau")
		end)
	end)

	t.slow("gate --analyze passes warnings by default and fails them in strict mode for both scopes", function()
		withProject({}, function(root)
			writeFiles(root .. "/staged", { ["src/shared/Warning.luau"] = "local TypeError = 1\nreturn true" })
			for _, scope in { "touched", "all" } do
				local args = {
					"gate", ".", "--overlay", "staged", "--analyze", "--analyze-scope", scope, "--seconds", "0.2", "--json",
				}
				local data = runJson(args, 0, root)
				t.eq(data.analyze.ran, true)
				t.eq(data.analyze.errorCount, 0)
				t.ok(data.analyze.warningCount > 0, "analyzer reports the unused local")
				table.insert(args, "--strict-analyze")
				data = runJson(args, 1, root)
				t.eq(data.analyze.ok, false)
				t.eq(data.analyze.errorCount, 0)
				t.ok(data.analyze.warningCount > 0)
			end
			local invalid = run({ "gate", ".", "--analyze", "--luau-lsp", "missing.exe" }, 1, root)
			t.contains(invalid.stdout .. invalid.stderr, "luau-lsp binary not found")
		end)
	end)

	t.slow("gate --analyze reports the same beside a busy simulation, and a failed gate leaves nothing behind", function()
		local warnings = table.create(3000, "do local TypeError = 1 end")
		withProject({ ["src/shared/Warning.luau"] = table.concat(warnings, "\n") .. "\nreturn true" }, function(root)
			writeFiles(root .. "/staged", { ["src/shared/Extra.luau"] = "return 1" })
			writeFiles(root, { ["busy.luau"] = "local t = os.clock() while os.clock() - t < 6 do end" })
			local args = { "gate", ".", "--analyze", "--analyze-max", "5000", "--scenario", "busy.luau", "--seconds", "0.1", "--json" }
			local beside = runJson(args, 0, root).analyze
			table.insert(args, "--max-avg-step-ms")
			table.insert(args, "100000")
			t.eq(beside.warningCount, 3000)
			t.ok(serde.encode("json", beside) == serde.encode("json", runJson(args, 0, root).analyze), "same report as a serial run")
			writeFiles(root, { ["crash.luau"] = "require('@lune/process').exit(3)", ["temp/keep.txt"] = "" })
			local kept = { "other", "still running" }
			local function endsEarly(text, args)
				local full = { "run", ROOT .. "/src/cli.luau", "--", "gate", ".", "--analyze", "--overlay", "staged", "--analyze-scope", "all", "--seconds", "0.1" }
				table.move(args, 1, #args, #full + 1, full)
				local res = process.exec(luneExecutable(), full,
					{ cwd = root, env = { RBXSIM_ROOT = ROOT, TEMP = root .. "/temp", TMP = root .. "/temp" } })
				t.eq(res.code, 1, res.stdout .. res.stderr)
				t.contains(res.stdout .. res.stderr, text)
				t.ok(not string.find(res.stdout, "GATE:", 1, true), "the gate stopped before its verdict")
				t.eq({ #fs.readDir(root .. "/temp"), #fs.readDir(root .. "/temp/rbxsim-runs") }, { 2, #kept }, "left behind when the command returns")
			end
			writeFiles(root, { ["temp/rbxsim-runs/rbxsim-run-1000000000-1-1/stage/a.txt"] = "days old", ["temp/rbxsim-runs/other/a.txt"] = "not ours",
				["temp/rbxsim-runs/rbxsim-run-" .. os.time() .. "-1-1/a.txt"] = "still running" })
			endsEarly("rbxsim:", { "--write-baseline", "src" })
			endsEarly("run crashed (exit 3)", { "--scenario", "crash.luau" })
			endsEarly("CRASH during isolated run", { "--scenario", "crash.luau", "--isolate" })
		end)
	end)

	t.slow("--act DSL drives clicks, eval, and assertions in inspect and gate", function()
		withProject(SHOP, function(root)
			run({
				"inspect",
				root,
				"--seconds",
				"0.5",
				"--act",
				"evalServer:workspace:SetAttribute('Bought', false); clickText:Buy; wait:0.2",
				"--act",
				"assert:workspace:GetAttribute('Bought') == true",
				"--json",
			}, 0)
			run({ "inspect", root, "--seconds", "0.2", "--act", "assert:false" }, 1)
			run({ "gate", root, "--seconds", "0.2", "--act", "assert:false" }, 1)
		end)
	end)

	t.slow("diff --overlay --json --capture-dir detects clean vs regressing patches", function()
		withProject(SHOP, function(root)
			local clean, bad = tempDir("diffclean"), tempDir("diffbad")
			local shots = root .. "/_preview"
			local ok, err = pcall(function()
				writeFiles(clean, { ["client/Main.client.luau"] = SHOP_CLIENT })
				writeFiles(bad, { ["client/Main.client.luau"] = SHOP_CLIENT .. "\nerror('patched boom')\n" })

				local good = runJson(
					{ "diff", root, "--overlay", clean, "--seconds", "0.5", "--capture-dir", shots, "--json" },
					0
				)
				t.eq(good.ok, true)
				t.eq(#good.regressions, 0)
				for _, name in { "baseline.png", "patched.png", "diff.png" } do
					t.ok(fs.isFile(shots .. "/" .. name), name .. " written")
				end
				t.ok(type(good.visualDiff.changedPercent) == "number", "visualDiff.changedPercent")

				local broken = runJson({ "diff", root, "--overlay", bad, "--seconds", "0.5", "--json" }, 1)
				t.eq(broken.ok, false)
				t.ok(#broken.regressions >= 1, "regressions reported")
			end)
			pcall(fs.removeDir, clean)
			pcall(fs.removeDir, bad)
			if not ok then
				error(err, 0)
			end
		end)
	end)

	t.slow("fuzz --exploit-remotes catches unguarded handlers and passes guarded ones", function()
		local function server(body: string): { [string]: string }
			return {
				["src/server/Main.server.luau"] = [[
local remote = Instance.new("RemoteEvent")
remote.Name = "SetAmount"
remote.Parent = game:GetService("ReplicatedStorage")
remote.OnServerEvent:Connect(function(player, arg)
]] .. body .. "\nend)\n",
			}
		end
		local args = { "--exploit-remotes", "--seed", "1", "--steps", "40", "--json" }
		withProject(server("error('bad ' .. tostring(arg))"), function(root)
			local data = runJson({ "fuzz", root, table.unpack(args) }, 1)
			t.eq(data.ok, false)
			t.ok(#data.crashes >= 1, "crash reported")
			t.contains(serde.encode("json", data.crashes), "SetAmount")
		end)
		withProject(server("if type(arg) ~= 'number' then return end"), function(root)
			local data = runJson({ "fuzz", root, table.unpack(args) }, 0)
			t.eq(data.ok, true)
			t.eq(#data.crashes, 0)
		end)
	end)

	t.slow("--latency and --fail-datastore fault injection work end to end", function()
		local load = "local store = game:GetService('DataStoreService'):GetDataStore('PlayerStore')\n"
		withProject({ ["src/server/Main.server.luau"] = load .. "store:GetAsync('k')\n" }, function(root)
			run({ "boot", root, "--seconds", "0.2" }, 0)
			run({ "boot", root, "--seconds", "0.2", "--fail-datastore", "Store" }, 1)
		end)
		withProject({
			["src/server/Main.server.luau"] = load
				.. "local ok = pcall(store.GetAsync, store, 'k')\nworkspace:SetAttribute('Loaded', ok)\n",
		}, function(root)
			run({
				"inspect",
				root,
				"--seconds",
				"0.2",
				"--fail-datastore",
				"Store",
				"--act",
				"assert:workspace:GetAttribute('Loaded') == false",
			}, 0)
		end)
		withProject({
			["src/server/Main.server.luau"] = [[
local ping = Instance.new("RemoteEvent")
ping.Name = "Ping"
ping.Parent = game:GetService("ReplicatedStorage")
ping.OnServerEvent:Connect(function()
	workspace:SetAttribute("Pinged", true)
end)
]],
		}, function(root)
			run({
				"inspect",
				root,
				"--seconds",
				"0.5",
				"--latency",
				"150",
				"--act",
				"eval:game:GetService('ReplicatedStorage'):WaitForChild('Ping'):FireServer()",
				"--act",
				"step:1; assert:workspace:GetAttribute('Pinged') == nil",
				"--act",
				"wait:0.25; assert:workspace:GetAttribute('Pinged') == true",
			}, 0)
		end)
	end)

	t.slow("render.py --diff computes zero vs non-zero pixel deltas cleanly", function()
		local python = findPython()
		t.ok(python ~= nil, "python not found on PATH")
		local dir = tempDir("pixdiff")
		fs.writeDir(dir)
		local ok, err = pcall(function()
			local a, b, out = dir .. "/a.png", dir .. "/b.png", dir .. "/diff.png"
			local made = process.exec(python, {
				"-c",
				"import sys; from PIL import Image; "
					.. "Image.new('RGB',(16,16),(255,0,0)).save(sys.argv[1]); "
					.. "Image.new('RGB',(16,16),(0,0,255)).save(sys.argv[2])",
				a,
				b,
			})
			t.ok(made.ok, made.stderr)
			local function diff(x: string, y: string): any
				local res = process.exec(python, { ROOT .. "/renderer/render.py", "--diff", x, y, "--out", out })
				t.ok(res.ok, "render.py --diff exit " .. tostring(res.code) .. ": " .. res.stderr)
				return serde.decode("json", res.stdout)
			end
			t.eq(diff(a, a).changedPercent, 0)
			t.ok(diff(a, b).changedPercent > 0, "different images report changes")
			t.ok(fs.isFile(out), "diff PNG written")
		end)
		pcall(fs.removeDir, dir)
		if not ok then
			error(err, 0)
		end
	end)

	t.slow("gate --json serializes every empty collection as [] and never as {}", function()
		withProject({}, function(root)
			local res = run({ "gate", ".", "--seconds", "0.2", "--json" }, 0, root)
			for _, needle in { '"errors": []', '"hangingWaitsDetail": []', '"diagnostics": []', '"issues": []', '"failReasons": []' } do
				t.contains(res.stdout, needle)
			end
			t.ok(not res.stdout:find('"errors": {}', 1, true), "empty errors must not encode as {}")
			local data = serde.decode("json", res.stdout)
			t.eq(data.errors, {})
			t.eq(data.hangingWaitsDetail, {})
			t.eq(data.audits[1].issues, {})
			local inspectJson = run({ "inspect", ".", "--seconds", "0.2", "--json" }, 0, root).stdout
			for _, needle in { '"errors": []', '"hints": []', '"warnings": []', '"failed": []' } do
				t.contains(inspectJson, needle)
			end
			local fuzzJson = run({ "fuzz", ".", "--seconds", "0.2", "--no-churn", "--json" }, 0, root).stdout
			t.contains(fuzzJson, '"crashes": []')
		end)
	end)

	t.slow("a missing --overlay path fails cleanly for gate and diff", function()
		withProject({}, function(root)
			for _, cmd in { "gate", "diff" } do
				local res = run({ cmd, ".", "--overlay", "missing-overlay", "--seconds", "0.2" }, 1, root)
				t.contains(res.stdout .. res.stderr, "overlay path does not exist")
			end
			writeFiles(root .. "/ok", { ["src/shared/Extra.luau"] = "return 1" })
			run({ "diff", ".", "--overlay", "ok", "--seconds", "0.2" }, 0, root)
		end)
	end)

	t.slow("gate --strict-ui fails on new small touch targets and --write-baseline tracks them", function()
		withProject({ ["src/client/Main.client.luau"] = SMALL_CLIENT }, function(root)
			local data = runJson(
				{ "gate", ".", "--seconds", "0.2", "--resolutions", "800x450", "--strict-ui", "--json" },
				1,
				root
			)
			t.eq(data.baseline.ui.new, 1)
			t.eq(data.baseline.source, nil)
			t.contains(table.concat(data.failReasons, ","), "strictUi")
			local plain = run({ "gate", ".", "--seconds", "0.2", "--resolutions", "800x450", "--strict-ui" }, 1, root)
			t.contains(plain.stdout, "FAIL REASONS: strictUi:1 new")
			t.contains(plain.stdout, "NEW UI 800x450 [small_touch_target]")

			run({
				"gate", ".", "--seconds", "0.2", "--resolutions", "800x450",
				"--strict-ui", "--write-baseline", "b.json",
			}, 0, root)
			local baseline = serde.decode("json", fs.readFile(root .. "/b.json"))
			t.eq(baseline.version, 1)
			t.eq(#baseline.ui, 1)
			t.contains(baseline.ui[1].fingerprint, "small_touch_target")
			t.contains(baseline.ui[1].fingerprint, "TouchOnly")
			t.eq(baseline.waits, {})

			local known = runJson({
				"gate", ".", "--seconds", "0.2", "--resolutions", "800x450",
				"--strict-ui", "--baseline", "b.json", "--json",
			}, 0, root)
			t.eq(known.baseline.ui.known, 1)
			t.eq(known.baseline.ui.new, 0)
			t.eq(known.baseline.source, "b.json")

			writeFiles(root .. "/ovl2", { ["src/client/Main.client.luau"] = SECOND_SMALL_CLIENT })
			local added = runJson({
				"gate", ".", "--overlay", "ovl2", "--seconds", "0.2", "--resolutions", "800x450",
				"--strict-ui", "--baseline", "b.json", "--json",
			}, 1, root)
			t.eq(added.baseline.ui.known, 1)
			t.eq(added.baseline.ui.new, 1)
			local addedPlain = run({
				"gate", ".", "--overlay", "ovl2", "--seconds", "0.2", "--resolutions", "800x450",
				"--strict-ui", "--baseline", "b.json",
			}, 1, root)
			t.contains(addedPlain.stdout, "NEW UI")
			t.contains(addedPlain.stdout, "SecondSmall")
		end)
	end)

	t.slow("gate --baseline boot, auto-discovery and --baseline none behave predictably", function()
		withProject({ ["src/client/Main.client.luau"] = SMALL_CLIENT }, function(root)
			writeFiles(root .. "/clean", { ["src/shared/Unrelated.luau"] = "return 1" })
			local boot = runJson({
				"gate", ".", "--overlay", "clean", "--baseline", "boot", "--strict-ui",
				"--seconds", "0.2", "--resolutions", "800x450", "--json",
			}, 0, root)
			t.eq(boot.baseline.source, "boot")
			t.eq(boot.baseline.ui.known, 1)
			t.eq(boot.baseline.ui.new, 0)

			local usage = run({ "gate", ".", "--baseline", "boot" }, 2, root)
			t.contains(usage.stdout .. usage.stderr, "--baseline boot requires --overlay")

			run({
				"gate", ".", "--seconds", "0.2", "--resolutions", "800x450",
				"--write-baseline", ".rbxsim/baseline.json",
			}, 0, root)
			t.ok(fs.isFile(root .. "/.rbxsim/baseline.json"), "auto-discovery baseline written")
			local auto = runJson({
				"gate", ".", "--seconds", "0.2", "--resolutions", "800x450", "--strict-ui", "--json",
			}, 0, root)
			t.eq(auto.baseline.source, "auto")
			t.eq(auto.baseline.ui.known, 1)
			t.eq(auto.baseline.ui.new, 0)

			local off = runJson({
				"gate", ".", "--seconds", "0.2", "--resolutions", "800x450",
				"--strict-ui", "--baseline", "none", "--json",
			}, 1, root)
			t.eq(off.baseline.source, "none")
			t.eq(off.baseline.ui.new, 1)

			writeFiles(root, { ["badver.json"] = '{"version": 2, "ui": [], "waits": []}' })
			local badVersion = run({ "gate", ".", "--seconds", "0.2", "--baseline", "badver.json" }, 1, root)
			t.contains(badVersion.stdout .. badVersion.stderr, "Unsupported baseline version")
			local missing = run({ "gate", ".", "--seconds", "0.2", "--baseline", "nope.json" }, 1, root)
			t.contains(missing.stdout .. missing.stderr, "baseline file not found")
		end)
	end)

	t.test("--epoch repeats the clock of an earlier run, and a failed run says how", function()
		withProject({ ["src/server/Main.server.luau"] = "if os.time() == 1700000000 then error('that second') end" }, function(root)
			local again = runJson({ "gate", ".", "--seconds", "0.2", "--epoch", "1700000001", "--json" }, 0, root)
			t.eq(again.meta.epoch, 1700000001)
			local failed = run({ "gate", ".", "--seconds", "0.2", "--epoch", "1700000000" }, 1, root)
			t.contains(failed.stdout .. failed.stderr, "--epoch 1700000000")
			local own = runJson({ "gate", ".", "--seconds", "0.2", "--json" }, 0, root)
			t.ok(own.meta.epoch > 1700000001, "without it the clock is today's")
			run({ "gate", ".", "--epoch", "soon" }, 2, root)
		end)
	end)

	t.slow("--strict-waits, --strict-perf and --strict only fail when asked", function()
		withProject({ ["src/server/Main.server.luau"] = HANGING_SERVER }, function(root)
			local waits = runJson({ "gate", ".", "--seconds", "0.2", "--strict-waits", "--json" }, 1, root)
			t.contains(table.concat(waits.failReasons, ","), "strictWaits")
			t.eq(waits.hangingWaits, 1)
			run({ "gate", ".", "--seconds", "0.2", "--write-baseline", "wb.json" }, 0, root)
			local known = runJson({
				"gate", ".", "--seconds", "0.2", "--strict-waits", "--baseline", "wb.json", "--json",
			}, 0, root)
			t.eq(known.baseline.waits.known, 1)
			t.eq(known.baseline.waits.new, 0)

			local noisy = run({ "gate", ".", "--seconds", "0.2", "--max-avg-step-ms", "0.0001" }, 0, root)
			t.contains(noisy.stdout, "PERF WARN")
			local perf = runJson({
				"gate", ".", "--seconds", "0.2", "--strict-perf", "--max-avg-step-ms", "0.0001", "--json",
			}, 1, root)
			t.contains(table.concat(perf.failReasons, ","), "strictPerf")
			t.ok(#perf.perfFlagsStructured >= 1, "structured perf flag reported")
		end)
		withProject({
			["src/server/Main.server.luau"] = HANGING_SERVER,
			["src/client/Main.client.luau"] = SMALL_CLIENT,
		}, function(root)
			local both = runJson({
				"gate", ".", "--seconds", "0.2", "--resolutions", "800x450", "--strict", "--json",
			}, 1, root)
			local reasons = table.concat(both.failReasons, ",")
			t.contains(reasons, "strictUi")
			t.contains(reasons, "strictWaits")
		end)
	end)

	t.slow("gate --fuzz-remotes fails on an unguarded remote and passes a guarded handler", function()
		withProject({ ["src/server/Main.server.luau"] = UNGUARDED_REMOTE }, function(root)
			local data = runJson({ "gate", ".", "--seconds", "0.2", "--fuzz-remotes", "--seed", "1", "--json" }, 1, root)
			t.contains(table.concat(data.failReasons, ","), "fuzz:")
			t.eq(data.fuzz.ok, false)
			t.eq(#data.fuzz.crashes, 1) -- deduped by (kind, target)
			t.ok(#data.fuzz.allCrashes > 1, "every crash payload is preserved in allCrashes")
			t.contains(data.fuzz.crashes[1].target, "SetAmount")
			t.contains(data.fuzz.crashes[1].repro, "FireServer(nil)")
		end)
		withProject({ ["src/server/Main.server.luau"] = GUARDED_REMOTE }, function(root)
			local data = runJson({ "gate", ".", "--seconds", "0.2", "--fuzz-remotes", "--seed", "1", "--json" }, 0, root)
			t.eq(data.fuzz.ok, true)
			t.eq(data.fuzz.crashCount, 0)
			t.eq(data.failReasons, {})
		end)
	end)

	t.slow("gate --diff-overlay compares this boot against an unpatched baseline", function()
		withProject(SHOP, function(root)
			writeFiles(root .. "/clean", { ["src/shared/Extra.luau"] = "return 1" })
			writeFiles(root .. "/bad", { ["src/client/Main.client.luau"] = SHOP_CLIENT .. "\nerror('patched boom')\n" })
			local clean = runJson({
				"gate", ".", "--overlay", "clean", "--seconds", "0.3", "--diff-overlay", "--json",
			}, 0, root)
			t.eq(clean.diff.ok, true)
			t.eq(#clean.diff.regressions, 0)
			local broken = runJson({
				"gate", ".", "--overlay", "bad", "--seconds", "0.3", "--diff-overlay", "--json",
			}, 1, root)
			t.eq(broken.diff.ok, false)
			t.ok(#broken.diff.regressions >= 1, "diff reports the regression")
			t.contains(table.concat(broken.failReasons, ","), "diff:")
			local usage = run({ "gate", ".", "--seconds", "0.2", "--diff-overlay" }, 2, root)
			t.contains(usage.stdout .. usage.stderr, "--diff-overlay requires --overlay")
		end)
	end)

	t.slow("gate --probe-module runs standalone or additive with gate checks", function()
		withProject({
			["src/shared/Good.luau"] = "return { value = 42 }",
			["src/shared/Bad.luau"] = "error('module exploded')",
			["src/server/Main.server.luau"] = "error('server boom')",
		}, function(root)
			local good = runJson({ "gate", ".", "--probe-module", "src/shared/Good.luau", "--json" }, 0, root)
			t.eq(good.ok, true)
			t.eq(good.modulePath, "src/shared/Good.luau")
			local bad = runJson({ "gate", ".", "--probe-module", "src/shared/Bad.luau", "--json" }, 1, root)
			t.eq(bad.ok, false)
			t.contains(bad.error, "module exploded")
			-- Combined with gate checks: runs the probe AND the full gate (catches server boom).
			local combined = runJson({
				"gate", ".", "--seconds", "0.2", "--probe-module", "src/shared/Good.luau", "--strict-ui", "--json",
			}, 1, root)
			t.eq(combined.ok, false)
			t.eq(combined.probe.ok, true)
			t.ok(#combined.errors >= 1, "combined gate still ran server scripts")
		end)
	end)

	t.slow("gate --isolate preserves normal errors without false crash reports", function()
		withProject({}, function(root)
			local data = runJson({ "gate", ".", "--seconds", "0.2", "--isolate", "--json" }, 0, root)
			t.eq(data.crashed, nil)
			t.eq(data.ok, true)
			local missing = run({ "gate", ".", "--seconds", "0.2", "--isolate", "--baseline", "nope.json" }, 1, root)
			t.contains(missing.stdout, "baseline file not found")
			t.ok(not missing.stdout:find("CRASH during isolated run", 1, true), "handled error must not report as crash")
		end)
	end)

	t.slow("gate --strict-perf uses measured gameplay window, not boot calls", function()
		withProject({
			["src/server/Main.server.luau"] = "for _ = 1, 5 do workspace:GetDescendants() end",
		}, function(root)
			local pass = runJson({
				"gate", ".", "--seconds", "0.2", "--strict-perf", "--max-frame-descendants", "0", "--json",
			}, 0, root)
			t.eq(pass.ok, true)
			t.ok(pass.profile.bootMaxGetDescendants >= 5, "boot calls recorded separately")
			t.eq(pass.profile.measured.maxFrameGetDescendants, 0)
		end)
		withProject({
			["src/server/Main.server.luau"] = 'game:GetService("RunService").Heartbeat:Connect(function() workspace:GetDescendants() end)',
		}, function(root)
			local fail = runJson({
				"gate", ".", "--seconds", "0.2", "--strict-perf", "--max-frame-descendants", "0", "--json",
			}, 1, root)
			t.contains(table.concat(fail.failReasons, ","), "strictPerf")
			t.ok(fail.profile.measured.maxFrameGetDescendants >= 1, "heartbeat calls fail measured budget")
		end)
	end)

	t.slow("fuzz handles yielding RemoteFunctions without aborting", function()
		withProject({
			["src/server/Main.server.luau"] = [[
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local rf = Instance.new("RemoteFunction")
rf.Name = "SlowRF"
rf.Parent = ReplicatedStorage
rf.OnServerInvoke = function(_p, x)
	task.wait(0.05)
	if type(x) ~= "number" then error("bad slow arg") end
	return x + 1
end
]],
		}, function(root)
			local data = runJson({
				"fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--remote-types", "function",
				"--fuzz-steps", "2", "--no-churn", "--json",
			}, 1, root)
			t.eq(data.ok, false)
			t.eq(data.steps, 2)
			t.eq(data.remotesTested, 1)
			t.ok(data.crashCount >= 1, "yielding RemoteFunction crash captured")
			t.contains(data.crashes[1].firstError, "bad slow arg")
		end)
	end)

	t.slow("CLI rejects malformed flags, supports backslash --write-baseline, and diffs duplicate GUI siblings", function()
		withProject({
			["src/client/Main.client.luau"] = [[
local Players = game:GetService("Players")
local sg = Instance.new("ScreenGui")
sg.Name = "DupGui"
sg.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")
for i = 1, 2 do
	local b = Instance.new("TextButton")
	b.Name = "Item"
	b.Size = UDim2.fromOffset(100, 44)
	b.Position = UDim2.fromOffset(10, 10 + (i - 1) * 50)
	b.Text = "Row" .. i
	b.Parent = sg
end
]],
		}, function(root)
			local badEq = run({ "gate", ".", "--strict-ui=true" }, 2, root)
			t.contains(badEq.stdout, "unsupported option syntax")
			local badFree = run({ "gate", ".", "--allow-remote", "--strict-perf" }, 2, root)
			t.contains(badFree.stdout, "expects a value")
			local badRes = run({ "gate", ".", "--resolutions", "," }, 1, root)
			t.contains(badRes.stdout, "invalid --resolutions")
			local wb = run({ "gate", ".", "--seconds", "0.2", "--write-baseline", "sub\\base.json" }, 0, root)
			t.ok(fs.isFile(root .. "/sub/base.json"), "backslash baseline path created")
			local insp = runJson({
				"inspect", ".", "--seconds", "0.2", "--diff-act",
				"--act", "eval:game.Players.LocalPlayer.PlayerGui.DupGui:GetChildren()[1].Text = 'Changed1'", "--json",
			}, 0, root)
			t.eq(#insp.changed.guiText, 1)
			t.eq(insp.changed.guiText[1].before, "Row1")
			t.eq(insp.changed.guiText[1].after, "Changed1")
		end)
	end)

	t.slow("gate --chunk-warn-lines reports large chunks without failing the gate", function()
		withProject({}, function(root)
			local data = runJson({ "gate", ".", "--seconds", "0.2", "--chunk-warn-lines", "1", "--json" }, 0, root)
			t.eq(data.ok, true)
			t.ok(#data.chunkWarnings >= 1, "chunkWarnings reported")
			t.contains(data.chunkWarnings[1].warning, "Large chunk")
			local plain = run({ "gate", ".", "--seconds", "0.2", "--chunk-warn-lines", "1" }, 0, root)
			t.contains(plain.stdout, "CHUNK WARN")
			t.contains(plain.stdout, "GATE: PASS")
		end)
	end)

	t.slow("diff --act is symmetric, so identical state changes are not regressions", function()
		withProject(SHOP, function(root)
			writeFiles(root .. "/clean", { ["src/shared/Extra.luau"] = "return 1" })
			local data = runJson({
				"diff", ".", "--overlay", "clean", "--seconds", "0.4", "--resolutions", "800x450",
				"--act", "evalServer:workspace:SetAttribute('Bumped', true)", "--json",
			}, 0, root)
			t.eq(data.ok, true)
			t.eq(#data.regressions, 0)
			t.eq(data.workspace.changedAttributes, {})
			t.eq(data.remotes.trafficDelta, 0)
			t.eq(#data.gui.rectChanges, 0)
			t.eq(data.baseline.act.ok, true)
			t.eq(data.patched.act.ok, true)
		end)
	end)

	t.slow("diff treats a 1px layout drift as movement, not a new UI regression", function()
		withProject({ ["src/client/Main.client.luau"] = SMALL_CLIENT }, function(root)
			writeFiles(root .. "/shift", { ["src/client/Main.client.luau"] = MOVED_CLIENT })
			local data = runJson({
				"diff", ".", "--overlay", "shift", "--seconds", "0.2", "--resolutions", "800x450", "--json",
			}, 0, root)
			t.eq(data.ok, true)
			t.eq(#data.regressions, 0)
			t.eq(#data.uiAudit.added, 0)
			t.eq(#data.uiAudit.addedIssues, 0)
			t.eq(#data.gui.rectChanges, 1)
			t.contains(data.gui.rectChanges[1].path, "TouchOnly")
		end)
	end)

	t.slow("diff --against-flag diffs a single flag without an overlay", function()
		withProject({ ["src/server/Main.server.luau"] = DATASTORE_SERVER }, function(root)
			local data = runJson({
				"diff", ".", "--seconds", "0.2", "--resolutions", "800x450",
				"--against-flag", "--fail-datastore .*", "--json",
			}, 1, root)
			t.eq(data.ok, false)
			t.eq(data.regressions[1], "New runtime errors: 1")
			t.contains(data.errors.added[1], "datastore unavailable")
		end)
	end)

	t.slow("plain-mode diff prints the failing error text, not just a count", function()
		withProject(SHOP, function(root)
			writeFiles(root .. "/bad", { ["src/client/Main.client.luau"] = SHOP_CLIENT .. "\nerror('patched boom')\n" })
			local res = run({ "diff", ".", "--overlay", "bad", "--seconds", "0.3" }, 1, root)
			t.contains(res.stdout, "regressions: 1")
			t.contains(res.stdout, "errors.added: 1")
			t.contains(res.stdout, "patched boom")
		end)
	end)

	t.slow("plain-mode fuzz prints the remote path and a repro without table addresses", function()
		withProject({ ["src/server/Main.server.luau"] = UNGUARDED_REMOTE }, function(root)
			local res = run({
				"fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--seed", "1", "--no-churn",
			}, 1, root)
			t.contains(res.stdout, "CRASH [remote] ReplicatedStorage.SetAmount")
			t.contains(res.stdout, "repro: eval:game:GetService(\"ReplicatedStorage\")[\"SetAmount\"]:FireServer(nil)")
			t.ok(not res.stdout:find("table: 0x", 1, true), "crash text leaked a table address")
		end)
	end)

	t.slow("fuzz --act reaches controls behind a navigation step", function()
		withProject({ ["src/client/Main.client.luau"] = NAV_CLIENT }, function(root)
			local direct = runJson({ "fuzz", ".", "--seconds", "0.3", "--no-churn", "--steps", "1", "--json" }, 0, root)
			t.eq(direct.crashCount, 0)
			local data = runJson({
				"fuzz", ".", "--seconds", "0.3", "--no-churn", "--steps", "1",
				"--act", "clickText:Menu; step:1", "--json",
			}, 1, root)
			t.eq(data.act.ok, true)
			t.eq(#data.crashes, 1)
			t.contains(data.crashes[1].target, "Hud.Boom")
			t.contains(data.crashes[1].firstError, "boom behind menu")
		end)
	end)

	t.slow("fuzz --allow-remote, --deny-remote and --remote-types filter the fuzzed set", function()
		withProject(TWO_REMOTES, function(root)
			local function targets(data: any): string
				local list = {}
				for _, crash in data.crashes do
					table.insert(list, crash.target)
				end
				table.sort(list)
				return table.concat(list, ",")
			end
			local all = runJson({ "fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--seed", "1", "--no-churn", "--json" }, 1, root)
			t.eq(all.remotesTested, 3)
			t.eq(targets(all), "ReplicatedStorage.Alpha,ReplicatedStorage.Beta,ReplicatedStorage.Fetch")

			local denied = runJson({
				"fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--seed", "1", "--no-churn",
				"--deny-remote", "ReplicatedStorage.Beta", "--json",
			}, 1, root)
			t.eq(denied.remotesTested, 2)
			t.eq(targets(denied), "ReplicatedStorage.Alpha,ReplicatedStorage.Fetch")

			local allowed = runJson({
				"fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--seed", "1", "--no-churn",
				"--allow-remote", "Alpha", "--json",
			}, 1, root)
			t.eq(allowed.remotesTested, 1)
			t.eq(targets(allowed), "ReplicatedStorage.Alpha")

			local events = runJson({
				"fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--seed", "1", "--no-churn",
				"--remote-types", "event", "--json",
			}, 1, root)
			t.eq(events.remotesTested, 2)
			t.eq(targets(events), "ReplicatedStorage.Alpha,ReplicatedStorage.Beta")

			local functions = runJson({
				"fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--seed", "1", "--no-churn",
				"--remote-types", "function", "--json",
			}, 1, root)
			t.eq(functions.remotesTested, 1)
			t.eq(targets(functions), "ReplicatedStorage.Fetch")
		end)
	end)

	t.slow("fuzz --no-studio and --prod skip Studio-only dev handlers", function()
		withProject({ ["src/server/Main.server.luau"] = STUDIO_ONLY_SERVER }, function(root)
			local studio = runJson({ "fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--no-churn", "--json" }, 1, root)
			t.eq(studio.remotesTested, 1)
			t.ok(studio.crashCount > 0, "Studio run fuzzes the dev remote")
			for _, flag in { "--no-studio", "--prod" } do
				local data = runJson({
					"fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--no-churn", flag, "--json",
				}, 0, root)
				t.eq(data.ok, true, flag)
				t.eq(data.remotesTested, 0, flag)
			end
		end)
	end)

	t.slow("fuzz reports didNothing, dedupes crashes and keeps delayed errors", function()
		withProject({}, function(root)
			local quiet = runJson({ "fuzz", ".", "--seconds", "0.2", "--no-churn", "--json" }, 0, root)
			t.eq(quiet.didNothing, true)
			local plain = run({ "fuzz", ".", "--seconds", "0.2", "--no-churn" }, 0, root)
			t.contains(plain.stdout, "tested 0 remotes and 0 buttons")
		end)
		withProject({ ["src/server/Main.server.luau"] = UNGUARDED_REMOTE }, function(root)
			local data = runJson({
				"fuzz", ".", "--seconds", "0.2", "--exploit-remotes", "--seed", "1", "--no-churn", "--json",
			}, 1, root)
			t.eq(#data.crashes, 1)
			t.ok(#data.allCrashes > 1, "allCrashes keeps every payload")
			t.eq(data.crashes[1].errorCount, #data.allCrashes)
		end)
		withProject({ ["src/server/Main.server.luau"] = DELAYED_SERVER }, function(root)
			local data = runJson({
				"fuzz", ".", "--seconds", "0.3", "--exploit-remotes", "--latency", "150", "--no-churn", "--json",
			}, 1, root)
			t.eq(data.latencyMs, 150)
			t.ok(data.crashCount > 0, "delayed error captured")
			t.contains(data.crashes[1].firstError, "delayed boom")
		end)
	end)

	t.slow("inspect prints summary lines and --json exposes summary, logs, datastore and hints", function()
		withProject(STOCK, function(root)
			local plain = run({ "inspect", ".", "--seconds", "0.3" }, 0, root)
			for _, line in { "runtime:", "players:", "gui:", "workspace:" } do
				t.contains(plain.stdout, line)
			end
			t.contains(plain.stdout, "hints:")
			local data = runJson({ "inspect", ".", "--seconds", "0.3", "--audit", "--json" }, 0, root)
			t.eq(data.summary.playerCount, 1)
			t.eq(data.summary.guiItemCount, 1)
			t.eq(type(data.logs.total), "number")
			t.eq(data.logs.warnings, {})
			t.eq(data.datastore.total, 0)
			t.eq(data.datastore.failed, {})
			t.eq(data.diagnostics.hints, {})
			t.eq(data.uiAudit.total, 0)
			t.eq(data.uiAudit.resolution, "1280x720")
		end)
	end)

	t.slow("inspect --diff-act reports leaderstats and remote deltas", function()
		withProject(STOCK, function(root)
			local data = runJson({
				"inspect", ".", "--seconds", "0.3", "--diff-act",
				"--act", "fireRemote:ReplicatedStorage.Buy; step:1", "--json",
			}, 0, root)
			t.eq(data.act.ok, true)
			t.eq(#data.changed.leaderstats, 1)
			t.eq(data.changed.leaderstats[1].stat, "Gold")
			t.eq(data.changed.leaderstats[1].before, 5)
			t.eq(data.changed.leaderstats[1].after, 6)
			t.eq(#data.changed.remotesFired, 1)
			t.contains(data.changed.remotesFired[1].path, "ReplicatedStorage.Buy")
			t.eq(data.changed.remotesFired[1].delta, 1)
			t.eq(data.changed.remoteCallDelta, 1)
		end)
	end)

	t.slow("inspect --filter narrows remotes, errors, waits and the GUI", function()
		withProject(FILTER, function(root)
			local buy = runJson({ "inspect", ".", "--seconds", "0.3", "--filter", "Buy", "--json" }, 0, root)
			t.eq(#buy.gui.items, 1)
			t.eq(#buy.remotes.items, 1)
			t.eq(#buy.diagnostics.errors, 0)
			t.eq(#buy.diagnostics.hangingWaits, 0)

			local waits = runJson({ "inspect", ".", "--seconds", "0.3", "--filter", "NeverArrives", "--json" }, 0, root)
			t.eq(#waits.diagnostics.hangingWaits, 1)
			t.eq(#waits.gui.items, 0)
			t.eq(#waits.remotes.items, 0)
			t.eq(#waits.diagnostics.errors, 0)

			local errors = runJson({ "inspect", ".", "--seconds", "0.3", "--filter", "filter_marker", "--json" }, 0, root)
			t.eq(#errors.diagnostics.errors, 1)
			t.eq(#errors.gui.items, 0)
			t.eq(#errors.remotes.items, 0)
			t.eq(#errors.diagnostics.hangingWaits, 0)
		end)
	end)

	t.slow("--version and focused command --help document the new flags", function()
		local version = run({ "--version" }, 0)
		t.contains(version.stdout, "rbxsim ")
		t.ok(version.stdout:match("%d+%.%d+%.%d+") ~= nil, "version triple printed")
		local gateHelp = run({ "gate", "--help" }, 0)
		t.contains(gateHelp.stdout, "rbxsim gate -")
		t.contains(gateHelp.stdout, "--audit-geometry")
		t.contains(gateHelp.stdout, "--strict-geometry")
		for _, flag in { "--baseline", "--strict-waits", "--strict-perf", "--fuzz-remotes", "--diff-overlay", "--probe-module", "--isolate" } do
			t.contains(gateHelp.stdout, flag)
		end
		local fuzzHelp = run({ "fuzz", "--help" }, 0)
		t.contains(fuzzHelp.stdout, "rbxsim fuzz -")
		for _, flag in { "--remote-types", "--allow-remote", "--deny-remote", "--no-studio" } do
			t.contains(fuzzHelp.stdout, flag)
		end
	end)
	local DEVICE_CLIENT = [[
local UIS = game:GetService("UserInputService")
_G.rec = { touchBegan = 0, touchEnded = 0, contacts = 0, pinch = 0, long = 0, r2 = 0, stick = "" }
local seen = {}
UIS.InputBegan:Connect(function(i)
	if i.UserInputType == Enum.UserInputType.Touch then
		_G.rec.touchBegan += 1
		if not seen[i] then seen[i] = true _G.rec.contacts += 1 end
	elseif i.KeyCode == Enum.KeyCode.ButtonR2 then
		_G.rec.r2 += 1
	end
end)
UIS.InputEnded:Connect(function(i) if seen[i] then _G.rec.touchEnded += 1 end end)
UIS.InputChanged:Connect(function(i)
	if i.KeyCode == Enum.KeyCode.Thumbstick1 then _G.rec.stick = i.UserInputType.Name .. "@" .. i.Position.X end
end)
UIS.TouchPinch:Connect(function() _G.rec.pinch += 1 end)
UIS.TouchLongPress:Connect(function() _G.rec.long += 1 end)
local gui = Instance.new("ScreenGui")
gui.Parent = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
local corner = Instance.new("TextButton")
corner.Name = "CornerMenu"
corner.Text = "Menu"
corner.Size = UDim2.fromOffset(90, 44)
corner.Position = UDim2.fromOffset(4, 4)
corner.Parent = gui
local tiny = Instance.new("TextLabel")
tiny.Name = "TinyHint"
tiny.Text = "press to continue"
tiny.TextSize = 9
tiny.Size = UDim2.fromOffset(200, 24)
tiny.Position = UDim2.fromOffset(300, 200)
tiny.Parent = gui
local stick = Instance.new("TextButton")
stick.Name = "StickZoneBtn"
stick.Text = "Use"
stick.Size = UDim2.fromOffset(80, 60)
stick.Position = UDim2.new(0, 30, 1, -100)
stick.Parent = gui
]]

	t.slow("--act drives console and mobile tokens: device, controller, sticks, triggers, pads, gestures, auditDevice", function()
		withProject({ ["src/client/Main.client.luau"] = DEVICE_CLIENT }, function(root)
			local data = runJson({
				"inspect", root, "--seconds", "0.2", "--json",
				"--act", "device:ps5_1080; controller:ps4; padConnect:2; gamepad:ButtonX:0.2:2; stick:L:0.5,0.25:2; trigger:R2:0.9",
				"--act", "assertClient:game:GetService('UserInputService'):GetStringForKeyCode(Enum.KeyCode.ButtonA) == 'ButtonCross'",
				"--act", "assertClient:#game:GetService('UserInputService'):GetConnectedGamepads() == 2",
				"--act", "assertClient:game:GetService('UserInputService'):IsGamepadButtonDown(Enum.UserInputType.Gamepad2, Enum.KeyCode.ButtonX)",
				"--act", "assertClient:game:GetService('UserInputService'):IsGamepadButtonDown(Enum.UserInputType.Gamepad1, Enum.KeyCode.ButtonR2)",
				"--act", "assertClient:_G.rec.stick == 'Gamepad2@0.5' and _G.rec.r2 == 1",
				"--act", "auditDevice; padDisconnect:2; wait:0.3",
				"--act", "assertClient:not game:GetService('UserInputService'):IsGamepadButtonDown(Enum.UserInputType.Gamepad2, Enum.KeyCode.ButtonX)",
				"--act", "device:phone_notch; touchDrag:400,200,500,220:0.1; touchPinch:420,200,80,160:0.1; touchHold:420,200:0.2; touchMove:0,-1",
				"--act", "assertClient:_G.rec.contacts == 4 and _G.rec.touchEnded == 4 and _G.rec.pinch >= 3 and _G.rec.long >= 1",
				"--act", "assertClient:require(game.Players.LocalPlayer.PlayerScripts.PlayerModule):GetControls():GetMoveVector().Z == -1",
				"--act", "auditDevice; auditDevice:xbox_720; padConnect",
			}, 0)
			t.eq(data.act.ok, true)
			local audits = {}
			for _, entry in data.act.log do
				if string.sub(entry.action, 1, 11) == "auditDevice" then
					table.insert(audits, entry.result)
				end
			end
			t.eq(#audits, 3)
			local function kinds(result)
				local out = {}
				for _, issue in result.issues do out[issue.kind] = true end
				return out
			end
			t.eq(audits[1].device, "ps5_1080")
			t.eq(audits[1].console, true)
			t.eq(audits[1].controller, "ps4")
			t.ok(kinds(audits[1]).tv_overscan and kinds(audits[1]).console_small_text, "console rules ran on ps5_1080")
			t.eq(audits[2].device, "phone_notch")
			t.eq(audits[2].mode, "touch")
			t.ok(kinds(audits[2]).thumbstick_overlap, "thumbstick rule ran on phone_notch")
			t.eq(audits[3].device, "xbox_720")
			t.eq(audits[3].resolution, "1280x720")
			t.eq(data.act.log[#data.act.log].result, true, "padConnect:1 connects on the restored touch device")

			run({ "inspect", root, "--seconds", "0.1", "--act", "stick:Q:1,1" }, 1)
			run({ "inspect", root, "--seconds", "0.1", "--act", "device:fridge" }, 1)
			run({ "inspect", root, "--seconds", "0.1", "--act", "touchDrag:1,2,3" }, 1)
			run({ "inspect", root, "--seconds", "0.1", "--act", "controller:n64" }, 1)
		end)
	end)

	t.slow("fuzz points at the game line when an error is raised inside a simulated API", function()
		withProject({ ["src/server/Main.server.luau"] = [[
local r = Instance.new("RemoteEvent")
r.Name = "Bad"
r.Parent = game:GetService("ReplicatedStorage")
r.OnServerEvent:Connect(function()
	workspace.Transparency = 1
end)
]] }, function(root)
			local crash = runJson({ "fuzz", ".", "--exploit-remotes", "--seed", "1", "--steps", "1", "--json" }, 1, root).crashes[1]
			t.contains(normalize(crash.location), "src/server/Main.server")
			t.contains(crash.location, ":5")
		end)
	end)

	t.slow("gate --console and --device-matrix audit and capture every device preset", function()
		withProject({ ["src/client/Main.client.luau"] = DEVICE_CLIENT .. [[
game:GetService("UserInputService").GamepadDisconnected:Connect(function()
	error("unexpected disconnect between device captures")
end)
]] }, function(root)
			local data = runJson({ "gate", ".", "--seconds", "0.2", "--device-matrix", "--capture-dir", "caps", "--json" }, 0, root)
			local names = {}
			for _, row in data.deviceMatrix do table.insert(names, row.name) end
			t.eq(table.concat(names, ","), "desktop_1280x720,tablet_1024x768,phone_notch_844x390,phone_se_667x375,console_xbox_1280x720,console_ps5_1920x1080")
			local byName = {}
			for _, row in data.deviceMatrix do byName[row.name] = row end
			local function hasKind(row, kind)
				for _, k in row.kinds do
					if k.kind == kind and k.count > 0 then return true end
				end
				return false
			end
			t.eq(byName.console_ps5_1920x1080.viewport, { 1920, 1080 })
			t.eq(byName.console_ps5_1920x1080.console, true)
			t.eq(byName.console_ps5_1920x1080.controller, "ps5")
			t.eq(byName.console_xbox_1280x720.controller, "xbox")
			t.ok(hasKind(byName.console_xbox_1280x720, "tv_overscan"))
			t.ok(hasKind(byName.console_ps5_1920x1080, "console_small_text"))
			t.eq(byName.phone_notch_844x390.mode, "touch")
			t.ok(hasKind(byName.phone_notch_844x390, "thumbstick_overlap"))
			t.eq(byName.desktop_1280x720.console, false)
			t.eq(hasKind(byName.desktop_1280x720, "tv_overscan"), false)
			t.eq(#byName.desktop_1280x720.kinds, 0, "empty kinds serialize as []")
			local auditLabels = {}
			for _, a in data.audits do auditLabels[a.resolution] = true end
			t.ok(auditLabels["desktop_1280x720"] and auditLabels.console_ps5_1920x1080 and auditLabels.phone_notch_844x390, "device audits join the gate audits")
			for _, row in data.deviceMatrix do
				t.contains(row.capture or "", row.name .. ".png")
				t.ok(fs.isFile(root .. "/caps/" .. row.name .. ".png"), "capture for " .. row.name)
			end
			local captureNames = {}
			for _, cap in data.captures do captureNames[cap.name] = cap.ok end
			t.eq(captureNames["console_ps5_1920x1080.png"], true)
			t.eq(captureNames["mobile_667x375.png"], true, "the standard captures still run")

			local consoleOnly = runJson({ "gate", ".", "--seconds", "0.2", "--console", "--json" }, 0, root)
			t.eq(#consoleOnly.deviceMatrix, 2)
			t.eq(consoleOnly.deviceMatrix[1].name, "console_xbox_1280x720")
			local plain = runJson({ "gate", ".", "--seconds", "0.2", "--json" }, 0, root)
			t.eq(plain.deviceMatrix, nil, "no deviceMatrix without the flags")

			run({ "gate", ".", "--seconds", "0.2", "--console", "--strict-ui" }, 1, root)
			run({ "gate", ".", "--seconds", "0.2", "--console", "--write-baseline", "base.json" }, 0, root)
			run({ "gate", ".", "--seconds", "0.2", "--console", "--strict-ui", "--baseline", "base.json" }, 0, root)
			writeFiles(root .. "/staged", { ["src/server/Clean.luau"] = "return 1" })
			local booted = runJson({ "gate", ".", "--overlay", "staged", "--baseline", "boot", "--console", "--strict-ui", "--seconds", "0.2", "--json" }, 0, root)
			t.ok(booted.baseline.ui.known > 0, "--baseline boot audits the same console devices")
			t.eq(booted.baseline.ui.new, 0)
			local text = run({ "gate", ".", "--seconds", "0.2", "--console" }, 0, root)
			t.contains(text.stdout, "device console_ps5_1920x1080: gamepad ps5 (10ft)")
		end)
	end)

	local BURST = [[evalServer:for i = 1, 60 do Instance.new("Part").Parent = workspace end]]

	t.slow("gate runs --probe-module and --device-matrix together; --players 0 --device-matrix is a usage error", function()
		withProject({ ["src/shared/Good.luau"] = "return { value = 1 }" }, function(root)
			local data = runJson({
				"gate", ".", "--seconds", "0.1", "--probe-module", "src/shared/Good.luau", "--device-matrix", "--json",
			}, 0, root)
			t.eq(data.probe.ok, true)
			t.eq(#data.deviceMatrix, 6)
			run({ "gate", ".", "--players", "0", "--device-matrix" }, 2, root)
		end)
	end)

	t.slow("gate --diff-overlay with --console reports a console-only regression", function()
		withProject(SHOP, function(root)
			writeFiles(root .. "/corner", {
				["src/client/Main.client.luau"] = SHOP_CLIENT .. [[
local score = Instance.new("TextLabel")
score.Name = "CornerScore"
score.Text = "score"
score.Size = UDim2.fromOffset(100, 30)
score.Position = UDim2.fromOffset(2, 2)
score.Parent = gui
]],
			})
			local args = { "gate", ".", "--overlay", "corner", "--seconds", "0.2", "--diff-overlay", "--json" }
			t.eq(runJson(args, 0, root).diff.ok, true)
			table.insert(args, "--console")
			local data = runJson(args, 1, root)
			t.eq(data.diff.ok, false)
			t.contains(table.concat(data.failReasons, ","), "diff:")
		end)
	end)

	t.slow("gate fails when --capture-dir cannot be written and claims no capture path", function()
		withProject({}, function(root)
			local data = runJson({
				"gate", ".", "--seconds", "0.1", "--device-matrix", "--capture-dir", "default.project.json", "--json",
			}, 1, root)
			t.contains(table.concat(data.failReasons, ","), "capture:")
			t.eq(data.captures[1].ok, false)
			for _, row in data.deviceMatrix do
				t.eq(row.capture, nil)
			end
		end)
	end)

	t.slow("gate measures --act and --scenario gameplay against instance and Highlight budgets", function()
		withProject({
			["burst.luau"] = [[
local ctx = ...
ctx.sim:evalServer("for i = 1, 40 do Instance.new('Folder').Parent = workspace end")
ctx.sim:step(1 / 30)
]],
		}, function(root)
			local args = { "gate", ".", "--seconds", "0.1", "--max-frame-instances", "30", "--strict-perf", "--audit-vfx", "--json" }
			t.eq(runJson(args, 0, root).profile.measured.maxFrameInstances <= 30, true)
			for _, extra in { { "--act", BURST }, { "--scenario", "burst.luau" } } do
				local withExtra = table.clone(args)
				table.move(extra, 1, 2, #withExtra + 1, withExtra)
				local data = runJson(withExtra, 1, root)
				t.ok(data.profile.measured.maxFrameInstances >= 40, extra[1] .. " burst measured")
				t.eq(data.vfxAudit.metrics.maxFrameInstances, data.profile.measured.maxFrameInstances)
				t.eq(data.vfxAudit.ok, false)
				t.contains(table.concat(data.failReasons, ","), "strictPerf")
			end
			local capped = runJson({
				"gate", ".", "--seconds", "0.1", "--json", "--act",
				[[evalServer:for i = 1, 256 do Instance.new("Highlight").Parent = workspace end; step:1]],
			}, 1, root)
			t.contains(table.concat(capped.failReasons, ","), "exceeds hard cap 255")
		end)
	end)

	t.slow("--act rejects malformed gamepad and stick suffixes", function()
		withProject({}, function(root)
			for _, token in { "gamepad:ButtonA:oops:BAD", "stick:L:1,,0:bad" } do
				local data = runJson({ "inspect", ".", "--seconds", "0.1", "--act", token, "--json" }, 1, root)
				t.eq(data.act.ok, false, token)
			end
		end)
	end)

	t.slow("gate --audit-map/--audit-vfx report and --strict-map fails; --map-sheet and --vfx-sheet render", function()
		withProject({
			["src/server/Main.server.luau"] = [[
local loose = Instance.new("Part")
loose.Name = "Loose"
loose.Parent = workspace
local emitter = Instance.new("ParticleEmitter")
emitter.Parent = loose
]],
		}, function(root)
			local data = runJson({ "gate", ".", "--seconds", "0.1", "--strict", "--audit-map", "--audit-vfx", "--json" }, 0, root)
			t.eq(data.mapAudit.issues[1].kind, "loose_unanchored")
			t.ok(data.vfxAudit.metrics.activeParticles > 0)
			t.ok(data.wallSeconds > data.bootSeconds and data.bootSeconds > 0)
			local strict = runJson({ "gate", ".", "--seconds", "0.1", "--strict-map", "--json" }, 1, root)
			t.contains(table.concat(strict.failReasons, ","), "strictMap:")
			writeFiles(root, { ["src/client/Main.client.luau"] = [[
local gui = Instance.new("ScreenGui")
gui.IgnoreGuiInset = true
gui.Parent = game.Players.LocalPlayer.PlayerGui
local cover = Instance.new("Frame")
cover.Size = UDim2.fromScale(1,1)
cover.BackgroundColor3 = Color3.new(1,0,0)
cover.Parent = gui
]] })
			local function sheet(name, ...)
				local result = runJson({ "capture", ".", "--map-sheet", name, "--resolution", "320x180",
					"--no-telemetry", "--json", ... }, 0, root)
				t.eq(result.frames, 6)
				return result.view
			end
			t.eq(sheet("map.png"), "server")
			t.eq(sheet("hud.png", "--view", "client:1"), "client:1")
			t.eq(sheet("clean.png", "--view", "client:1", "--no-hud"), "client:1")
			-- The HUD covers every tile in solid red. Only the six angle badges differ.
			local badges = process.exec(findPython(), { "-c", [[
from PIL import Image
im = Image.open("hud.png")
tiles = [im.crop((x,y,x+100,y+30)).tobytes() for y in (0,180) for x in (0,320,640)]
assert len(set(tiles)) == 6, "missing or repeated view label"
]] }, { cwd = root })
			t.ok(badges.ok, badges.stderr)
			t.ok(fs.readFile(root .. "/map.png") ~= fs.readFile(root .. "/hud.png"))
			t.ok(fs.readFile(root .. "/clean.png") ~= fs.readFile(root .. "/hud.png"))
			run({ "capture", ".", "--seconds", "0.1", "--vfx-sheet", "vfx.png", "--frames", "2" }, 0, root)
			t.ok(fs.isFile(root .. "/map.png") and fs.isFile(root .. "/vfx.png"))
		end)
	end)

	t.slow("gate --audit-vfx excludes boot and detached Highlights, includes between-step allocations", function()
		withProject({ ["src/server/Main.server.luau"] = [[
game:GetService("RunService").Heartbeat:Once(function()
	for i = 1, 600 do Instance.new("Folder") end
	for i = 1, 30 do workspace:GetDescendants() end
end)
]] }, function(root)
			local args = { "gate", ".", "--seconds", "0.1", "--audit-vfx", "--max-frame-instances", "500", "--json",
				"--act", [[evalServer:local f = Instance.new("Folder") for i=1,256 do Instance.new("Highlight").Parent=f end]] }
			local clean = runJson(args, 0, root)
			t.ok(clean.profile.maxFrameInstances >= 600)
			t.eq(clean.vfxAudit.metrics.residentHighlights, 0)
			t.eq(clean.vfxAudit.metrics.instancesByClass.Folder, 1)
			t.eq(clean.vfxAudit.metrics.maxFrameGetDescendants, 0)
			args[#args] = [[evalServer:for i=1,600 do Instance.new("Folder") end]]
			local burst = runJson(args, 1, root)
			t.contains(table.concat(burst.failReasons, ","), "vfxAudit:")
			t.eq(burst.vfxAudit.metrics.maxFrameInstances, 600)
			t.eq(burst.vfxAudit.metrics.instancesCreated, 600)
			t.eq(burst.vfxAudit.metrics.instancesByClass.Folder, 600)
		end)
	end)

	t.slow("gate --audit-vfx errors fail without --strict-perf and --strict enforces the Highlight cap", function()
		withProject({}, function(root)
			local data = runJson({ "gate", ".", "--seconds", "0.1", "--audit-vfx", "--max-frame-instances", "1",
				"--act", BURST .. "; step:1", "--json" }, 1, root)
			t.contains(table.concat(data.failReasons, ","), "vfxAudit:")
			local capped = runJson({ "gate", ".", "--seconds", "0.1", "--strict", "--audit-vfx", "--json", "--act",
				[[evalServer:for i = 1, 256 do Instance.new("Highlight").Parent = workspace end; step:1]],
			}, 1, root)
			t.contains(table.concat(capped.failReasons, ","), "exceeds hard cap 255")
			t.contains(table.concat(capped.failReasons, ","), "vfxAudit:")
		end)
	end)

	t.slow("gate wait baseline detects a wait moving between clients", function()
		local scriptPath = "src/client/Main.client.luau"
		local waitFor = [[if game.Players.LocalPlayer.Name == "Player%d" then workspace:WaitForChild("Missing") end]]
		withProject({ [scriptPath] = waitFor:format(1) }, function(root)
			run({ "gate", ".", "--players", "2", "--seconds", "0.1", "--write-baseline", "base.json" }, 0, root)
			writeFiles(root, { [scriptPath] = waitFor:format(2) })
			local data = runJson({ "gate", ".", "--players", "2", "--seconds", "0.1",
				"--strict-waits", "--baseline", "base.json", "--json" }, 1, root)
			t.eq({ data.baseline.waits.new, data.baseline.waits.fixed }, { 1, 1 })
		end)
	end)

	t.slow("watchdog: infinite loops time out and a scenario that never resumes is not a pass", function()
		withProject({
			["loop/src/server/Main.server.luau"] = "while true do end",
			["stuck.luau"] = "coroutine.yield()",
			["empty.luau"] = "-- nothing here\n--[[ still\nnothing ]]\n",
			["noisy.luau"] = "print('{not json')",
		}, function(root)
			local data = runJson({ "gate", ".", "--overlay", "loop", "--timeout", "5", "--json" }, 1, root)
			t.eq(data.timedOut, true)
			t.contains(data.error, "timed out after 5s")
			local iso = runJson({ "gate", ".", "--overlay", "loop", "--timeout", "15", "--isolate", "--json" }, 1, root)
			t.eq(iso.crash.timedOut, true)
			t.contains(iso.crash.physicalPath, "loop/src/server/Main.server.luau")
			t.contains(runJson({ "gate", ".", "--scenario", "stuck.luau", "--json" }, 1, root).error, "never resumed")
			t.contains(run({ "test", ".", "stuck.luau" }, 1, root).stdout, "never resumed")
			t.contains(runJson({ "gate", ".", "--seconds", "0.1", "--scenario", "empty.luau", "--json" }, 1, root).scenario.error, "empty")
			local noisy = runJson({ "gate", ".", "--seconds", "0.1", "--scenario", "noisy.luau", "--json" }, 0, root)
			t.eq(noisy.scenario.ok, true)
		end)
	end)

	t.slow("a scenario that ends the process itself, or a capture script that returns false, is not a pass", function()
		withProject({
			["exit64.luau"] = "require('@lune/process').exit(64)",
			["exit65.luau"] = "require('@lune/process').exit(65)",
			["exit0.luau"] = "require('@lune/process').exit(0)",
			["no.luau"] = "return false",
			["yes.luau"] = "return true",
		}, function(root)
			t.contains(run({ "test", ".", "exit64.luau" }, 1, root).stdout, "process.exit(64)")
			t.contains(runJson({ "gate", ".", "--scenario", "exit65.luau", "--json" }, 1, root).error, "process.exit(65)")
			local jobs = runJson({ "test", ".", "exit64.luau", "exit0.luau", "yes.luau", "--jobs", "2", "--json" }, 1, root)
			t.eq({ jobs.scenarios[1].ok, jobs.scenarios[2].ok, jobs.scenarios[3].ok }, { false, false, true })
			local capture = { "capture", ".", "--script", "no.luau", "--seconds", "0.1", "--png", "shot.png" }
			t.contains(run(capture, 1, root).stdout, "returned false")
			capture[4] = "yes.luau"
			run(capture, 0, root)
			writeFiles(root, { ["temp.luau"] = "local process = require('@lune/process')\nprocess.env.TEMP = 'Z:/elsewhere'\nreturn true" })
			run({ "test", ".", "temp.luau" }, 0, root)
			local noTemp = { RBXSIM_ROOT = ROOT, TEMP = root .. "/yes.luau/no", TMP = root .. "/yes.luau/no" }
			for file, code in { ["yes.luau"] = 0, ["no.luau"] = 1 } do
				t.eq(process.exec(luneExecutable(), { "run", ROOT .. "/src/cli.luau", "--", "test", ".", file }, { cwd = root, env = noTemp }).code, code, "TEMP that cannot be written: " .. file)
			end
		end)
	end)

	t.slow("test --jobs runs each scenario as a run of its own and fails when one fails, hangs or never resumes", function()
		withProject({
			["src/server/Main.server.luau"] = "workspace:SetAttribute('Runs', (workspace:GetAttribute('Runs') or 0) + 1)",
			["a.luau"] = "local ctx = ... print('a sees', ctx.sim:evalServer(\"local n = workspace:GetAttribute('Runs') workspace:SetAttribute('Runs', 9) return n\"))",
			["b.luau"] = "local ctx = ... print('b sees', ctx.sim:evalServer(\"return workspace:GetAttribute('Runs')\"))",
			["bad.luau"] = "error('scenario boom')",
			["stuck.luau"] = "coroutine.yield()",
			["loop.luau"] = "while true do end",
		}, function(root)
			local good = run({ "test", ".", "a.luau", "b.luau", "a.luau", "--jobs", "2", "--players", "1" }, 0, root).stdout
			t.contains(good, "b sees 1")
			t.contains(good, "3 of 3 scenarios passed, 2 at a time")
			t.contains(good, "RESULT: PASS")
			local bad = run({ "test", ".", "a.luau", "bad.luau", "stuck.luau", "loop.luau", "--jobs", "2", "--timeout", "6" }, 1, root).stdout
			for _, text in { "scenario boom", "never resumed", "timed out after 6s", "1 of 4 scenarios passed", "RESULT: FAIL" } do t.contains(bad, text) end
			local data = runJson({ "test", ".", "bad.luau", "b.luau", "--jobs", "2", "--json" }, 1, root)
			t.eq({ data.ok, data.passed, data.scenarios[1].ok, data.scenarios[2].ok }, { false, 1, false, true })
			t.contains(data.scenarios[1].report.scenarioError, "scenario boom")
			writeFiles(root, { ["noisy.luau"] = "require('@lune/stdio').write('noise')" })
			local mixed = runJson({ "test", ".", "noisy.luau", "b.luau", "--jobs", "2", "--json" }, 0, root)
			t.contains(mixed.scenarios[1].error, "not valid JSON")
			t.eq(mixed.scenarios[2].report.ok, true)
			local reader = [[
import subprocess, sys
p = subprocess.Popen(sys.argv[2:], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
for _ in range(int(sys.argv[1])): p.stdout.readline()
p.stdout.close()
try: print("ended with", p.wait(60))
finally: p.kill()
]]
			for _, case in { { "1" }, { "0", "--json" } } do
				t.contains(process.exec("python", { "-c", reader, case[1], luneExecutable(), "run", ROOT .. "/src/cli.luau", "--", "test", ".", "b.luau", "b.luau", "--jobs", "2", case[2] },
					{ cwd = root, env = { RBXSIM_ROOT = ROOT } }).stdout, "ended with 1", "a reader that stops early, as head does")
			end
			t.contains(run({ "test", ".", "a.luau", "b.luau" }, 2, root).stdout, "--jobs N")
			run({ "gate", ".", "--jobs", "2" }, 2, root)
		end)
	end)

	t.slow("ctx.captureLater draws the picture ctx.capture draws, and a missing picture fails the run", function()
		withProject({
			["src/client/Main.client.luau"] = "local g = Instance.new('ScreenGui') g.Parent = game.Players.LocalPlayer.PlayerGui local f = Instance.new('Frame') f.Size = UDim2.fromScale(0.3, 0.3) f.Parent = g game:GetService('RunService').RenderStepped:Connect(function() f.Position += UDim2.fromOffset(5, 0) end)",
			["src/server/Scene.server.luau"] = [[
local function part(i, shape)
	local p = Instance.new("Part")
	p.Shape, p.Anchored = Enum.PartType[shape], true
	p.Size, p.Color = Vector3.new(3, 2 + i % 3, 2), Color3.fromHSV(i / 12, 0.8, 0.9)
	p.CFrame = CFrame.new(i * 4 - 24, 4, -20) * CFrame.Angles(0.3 * i, 0.5 * i, 0.2)
	p.Parent = workspace
	return p
end
for i, shape in { "Block", "Ball", "Cylinder", "Wedge", "CornerWedge" } do part(i, shape) end
part(6, "Block").Transparency = 0.5
part(7, "Block").Material = Enum.Material.Neon
part(8, "Block").Material = Enum.Material.Metal
Instance.new("SpecialMesh", part(9, "Block")).MeshType = Enum.MeshType.Sphere
Instance.new("Decal", part(10, "Block")).Texture = "rbxassetid://1"
Instance.new("Highlight", part(11, "Block"))
local wall, hidden = part(12, "Block"), part(13, "Block")
wall.Size, wall.CFrame = Vector3.new(80, 20, 1), CFrame.new(0, 10, -30)
hidden.CFrame = CFrame.new(0, 10, -40)
]],
			["shots.luau"] = [[
local ctx = ...
for i = 1, 6 do
	assert(ctx.capture(ctx.sim, "now" .. i .. ".png", { view = "client:1" }).ok)
	ctx.captureLater(ctx.sim, "later" .. i .. ".png", { view = "client:1" })
	ctx.sim:advance(0.2, 30)
end
ctx.captureLater(ctx.sim, "twice.png", { view = "client:1", width = 1920, height = 1080 })
ctx.captureLater(ctx.sim, "./Twice.png", { view = "client:1", width = 64, height = 36 })
ctx.captureLater(ctx.sim, "both.png", { view = "client:1", width = 1920, height = 1080 })
assert(ctx.capture(ctx.sim, "both.png", { view = "client:1", width = 64, height = 36 }).ok)
local blocked = ctx.capture(ctx.sim, "blocked.png", { view = "client:1" })
assert(not blocked.ok and blocked.code == 1 and string.find(blocked.stderr, "blocked.png", 1, true), "the renderer's own error")
assert(ctx.capture(ctx.sim, "small.png", { view = "client:1", width = 64, height = 36, keepSnapshot = true }).ok)
local Vector3 = require("@lune/roblox").Vector3
ctx.sim:setCamera(Vector3.new(0, 10, 12), Vector3.new(0, 4, -20))
ctx.captureLater(ctx.sim, "packed.png", { view = "client:1" })
assert(ctx.capture(ctx.sim, "plain.png", { view = "client:1", keepSnapshot = true }).ok)]],
			["missing.luau"] = "local ctx = ... ctx.captureLater(ctx.sim, 'blocked.png', { view = 'client:1' })",
			["dies.luau"] = "local ctx = ... for i = 1, 3 do ctx.captureLater(ctx.sim, 'dies' .. i .. '.png', { view = 'client:1' }) end require('@lune/process').exit(3)",
			["blocked.png/keep.txt"] = "a folder",
		}, function(root)
			run({ "test", ".", "shots.luau" }, 0, root)
			local seen = {}
			for i = 1, 6 do
				local later = fs.readFile(root .. "/later" .. i .. ".png")
				t.ok(later == fs.readFile(root .. "/now" .. i .. ".png"), "picture " .. i)
				t.ok(not seen[later], "the frame moved")
				seen[later] = true
			end
			for _, name in { "twice", "both" } do
				t.ok(fs.readFile(root .. "/" .. name .. ".png") == fs.readFile(root .. "/small.png"), name .. ": the last picture stays")
			end
			local alone = process.exec("python", { ROOT .. "/renderer/render.py", "--input", root .. "/small.snapshot.json", "--png", root .. "/alone.png", "--width", "64", "--height", "36" })
			t.ok(alone.ok and fs.readFile(root .. "/alone.png") == fs.readFile(root .. "/small.png"), "the shared renderer draws what a single run draws")
			t.ok(fs.readFile(root .. "/packed.png") == fs.readFile(root .. "/plain.png"), "a packed and a plain snapshot draw the same")
			t.contains(run({ "test", ".", "missing.luau" }, 1, root).stdout, "captureLater blocked.png failed")
			run({ "test", ".", "dies.luau" }, 1, root)
			for _, name in fs.readDir(root) do
				t.ok(not string.find(name, "snapshot", 1, true) or name == "small.snapshot.json" or name == "plain.snapshot.json", name .. " was left behind")
			end
			t.contains(table.concat(runJson({ "gate", ".", "--seconds", "0.1", "--scenario", "missing.luau", "--json" }, 1, root).failReasons, ","), "scenario")
		end)
	end)

	t.slow("killing the supervisor does not leave a looping child behind", function()
		if process.os ~= "windows" then return end
		withProject({ ["src/server/Main.server.luau"] = "while true do end" }, function(root)
			local supervisor = process.create(luneExecutable(), { "run", ROOT .. "/src/cli.luau", "--", "gate", root, "--timeout", "90" },
				{ env = { RBXSIM_ROOT = ROOT } })
			local function children()
				local res = process.exec("powershell", { "-NoProfile", "-Command", string.format(
					"@(Get-CimInstance Win32_Process -Filter \"Name='lune.exe'\" | Where-Object { $_.CommandLine -like '*%s*--_supervised*' }).Count", root) })
				return tonumber(string.match(res.stdout, "%d+"))
			end
			task.wait(5) -- past REAPER_DELAY
			local before = children()
			supervisor:kill()
			local left = before
			for _ = 1, 15 do
				task.wait(1)
				left = children()
				if left == 0 then break end
			end
			t.eq({ before, left }, { 1, 0 })
		end)
	end)

	t.slow("options that are mistyped or ignored by the command exit 2", function()
		withProject({}, function(root)
			for _, case in {
				{ { "--seconds", "6s" }, "--seconds expects a number" },
				{ { "--players", "abc" }, "--players expects an integer" },
				{ { "--fps", "0" }, "--fps expects a number > 0" },
				{ { "--exploit-remotes" }, "use --fuzz-remotes" },
				{ { "other" }, "unexpected argument 'other'" },
				{ { "--fuzz-remotes", "--players", "0" }, "requires at least one player" },
			} do
				local args = { "gate", ".", "--json" }
				for _, arg in case[1] do table.insert(args, arg) end
				t.contains(runJson(args, 2, root).error, case[2])
			end
			t.contains(runJson({ "diff", ".", "--against-flag", "exploit-remotes", "--json" }, 1, root).error, "no effect on a diff")
			t.contains(runJson({ "gate", ".", "--resolutions", "0x0", "--json" }, 1, root).error, "invalid resolution")
			t.eq(runJson({ "eval", ".", "--code", "1+1", "--seconds", "0", "--json" }, 0, root).result, "2")
		end)
	end)

	t.slow("a script file of zero bytes fails the run", function()
		withProject({ ["src/server/Broken.server.luau"] = string.rep("\0", 64) }, function(root)
			t.contains(run({ "boot", ".", "--players", "0", "--seconds", "0.1" }, 1, root).stdout, "RESULT: FAIL")
			t.contains(run({ "gate", ".", "--no-smoke", "--seconds", "0.1" }, 1, root).stdout, "GATE: FAIL")
		end)
	end)

	t.slow("gate fails when nothing was tested or a mapped script cannot compile", function()
		withProject({
			["typo/src/servr/Main.server.luau"] = "error('x')",
			["mixed/src/server/Main.server.luau"] = "print('ok')",
			["mixed/src/servr/Extra.luau"] = "return 1",
			["broken/src/shared/Unused.luau"] = "return {",
			["bare/default.project.json"] = '{"name":"Bare","tree":{"$className":"DataModel"}}',
			["bad/src/server/Main.server.luau"] = "error('from the project')",
		}, function(root)
			t.contains(runJson({ "gate", ".", "--overlay", "typo", "--json" }, 1, root).error, "src/servr/Main.server.luau")
			t.contains(runJson({ "diff", ".", "--overlay", "typo", "--json" }, 1, root).error, "overlay changes nothing")
			local mixed = runJson({ "gate", ".", "--overlay", "mixed", "--seconds", "0.1", "--json" }, 0, root)
			t.eq(mixed.overlay.applied, 1)
			t.eq(mixed.overlay.skipped[1], "src/servr/Extra.luau")
			local broken = runJson({ "gate", ".", "--overlay", "broken", "--seconds", "0.1", "--json" }, 1, root)
			t.eq(broken.failReasons[1], "syntax:1")
			t.eq(broken.syntaxErrors[1].path, "src/shared/Unused.luau")
			t.contains(runJson({ "diff", ".", "--overlay", "broken", "--seconds", "0.1", "--json" }, 1, root).regressions[1], "Unused.luau:1")
			t.contains(runJson({ "gate", "bare", "--seconds", "0.1", "--json" }, 1, root).failReasons[1], "nothingTested")
			-- Any gate option next to --probe-module asks for the full gate, not the module-only exit.
			local probe = { "gate", ".", "--overlay", "bad", "--probe-module", "src/shared/Placeholder.luau", "--json" }
			t.eq(runJson(probe, 0, root).ok, true)
			table.insert(probe, "--mobile-touch")
			t.eq(runJson(probe, 1, root).failReasons[1], "errors:1")
		end)
	end)

	t.test("--act rejects unknown keys, off-screen points and empty scripts; Interactable=false cannot be clicked", function()
		withProject({
			["src/server/Main.server.luau"] = SHOP["src/server/Main.server.luau"],
			["src/client/Main.client.luau"] = SHOP_CLIENT .. "button.Interactable = false",
		}, function(root)
			local sim = SimWorld.boot(root, { players = 1 })
			local function act(text) return AgentTools.runActions(sim, { text }) end
			for _, case in {
				{ "key:Zork", "Unknown key" }, { "keyDown:", "Unknown key" }, { "click:9999,9999", "outside the" },
				{ "tap:-1,5", "outside the" }, { " ; ", "no actions" }, { "eval:", "Expected Luau code" },
				{ "clickGui:BuyButton", "noninteractive" },
			} do
				local res = act(case[1])
				t.eq(res.ok, false, case[1])
				t.contains(res.error, case[2])
			end
			t.eq(act("key:E; click:5,5").ok, true)
			sim:destroy()
		end)
	end)

	t.test("--act eval and assert wait for code that yields, so late errors and results count", function()
		withProject({}, function(root)
			local sim = SimWorld.boot(root, { players = 1 })
			local function act(text) return AgentTools.runActions(sim, { text }) end
			t.contains(act("evalServer:task.wait(0.2) error('late')").error, "late")
			t.contains(act("eval:task.wait(0.2) error('late client')").error, "late client")
			t.eq(act("assert:task.wait(0.2) return 1 == 1").ok, true)
			t.contains(act("assert:task.wait(0.2) return false").error, "Assertion failed")
			t.contains(act("evalServer:while true do task.wait() end").error, "still running")
			t.contains(act("evalServer:local x = = 1").error, "x")
			t.eq(act("evalServer:task.spawn(function() while true do task.wait() end end)").ok, true)
			t.eq(select(2, AgentTools.evaluate(sim, sim, sim.evalServer, "return 1, 2, nil", 30)), 2)
			sim:destroy()
		end)
	end)

	t.test("diff ignores moved lines, overlay paths and addresses but reports an extra error", function()
		local old = "task.spawn(function() error('known') end)\ntask.spawn(function() error({}) end)\n"
		withProject({
			["src/server/Main.server.luau"] = old,
			["shift/src/server/Main.server.luau"] = "-- moved\n" .. old,
			["extra/src/server/Main.server.luau"] = old .. "task.spawn(function() error('known') end)\n",
		}, function(root)
			local function errorsWith(overlay)
				local base, patched = SimWorld.boot(root, {}), SimWorld.boot(root, { overlays = { root .. "/" .. overlay } })
				local result = AgentTools.diff(base, patched, { resolutions = "800x450" }).errors
				base:destroy()
				patched:destroy()
				return result
			end
			local shifted = errorsWith("shift")
			t.eq(#shifted.added, 0, tostring(shifted.added[1]))
			t.eq(#shifted.fixed, 0)
			t.eq(#errorsWith("extra").added, 1)
		end)
	end)

	t.test("a require that can never return is a pending wait; one on a timer is not", function()
		withProject({
			["src/shared/Stuck.luau"] = "coroutine.yield() return 1",
			["src/shared/Slow.luau"] = "task.wait(9) return 1",
			["src/server/Main.server.luau"] = [[
local shared = game:GetService("ReplicatedStorage")
task.spawn(function() require(shared.Slow) end)
require(shared.Stuck)]],
		}, function(root)
			local sim = SimWorld.boot(root, { players = 0 })
			sim:advance(0.2)
			local waits = AgentTools.pendingWaits(sim)
			t.eq(#waits, 1)
			t.eq(waits[1].kind, "require")
			t.eq(waits[1].parent.Name, "Stuck")
			sim:destroy()
		end)
	end)

	t.test("a require that waits for a remote callback is pending only when that callback hangs", function()
		withProject({
			["src/shared/Data.luau"] = "return { data = game:GetService('ReplicatedStorage'):WaitForChild('Get'):InvokeServer() }",
			["src/client/Main.client.luau"] = "require(game:GetService('ReplicatedStorage'):WaitForChild('Data')) shared.done = true",
			["src/server/Main.server.luau"] = [[
local get = Instance.new("RemoteFunction")
get.Name = "Get"
get.OnServerInvoke = function() if shared.hang then coroutine.yield() end task.wait(shared.wait or 0) return 1 end
get.Parent = game:GetService("ReplicatedStorage")]],
		}, function(root)
			for _, case in { { "shared.wait = 5", 0, 0.5, 0 }, { "shared.wait = 0", 0.2, 0.3, 0 }, { "shared.hang = true", 0, 0.5, 1 }, { "shared.hang = true", 0.1, 0.5, 1 } } do
				local sim = SimWorld.boot(root, { players = 0, latencySeconds = case[2] })
				sim:evalServer(case[1])
				sim:addPlayer()
				sim:advance(case[3], 30)
				t.eq(sim:getClient(1):eval("return shared.done"), nil, case[1] .. " is still waiting")
				t.eq(#AgentTools.pendingWaits(sim), case[4], case[1] .. " at " .. case[2])
				sim:destroy()
			end
		end)
	end)

	t.test("a require whose loading thread was cancelled during a call is pending", function()
		for _, case in {
			{ latency = 0.1, callback = "return 1" },
			{ latency = 0.1, callback = "task.wait(5) return 1" },
			{ latency = 0, callback = "task.wait(5) return 1" },
			{ latency = 0.1, callback = "task.wait(5) return 1", keep = true },
			{ latency = 0, callback = "task.wait(5) return 1", keep = true },
		} do
			withProject({
				["src/shared/Data.luau"] = "return game:GetService('ReplicatedStorage'):WaitForChild('Get'):InvokeServer()",
				["src/client/Main.client.luau"] = string.gsub([[
local data = game:GetService("ReplicatedStorage"):WaitForChild("Data")
local thread = task.spawn(function() require(data) end)
task.wait(0.15)
CANCEL
require(data)]], "CANCEL", if case.keep then "" else "task.cancel(thread)"),
				["src/server/Main.server.luau"] = string.gsub([[
local get = Instance.new("RemoteFunction")
get.Name = "Get"
get.OnServerInvoke = function() CALLBACK end
get.Parent = game:GetService("ReplicatedStorage")]], "CALLBACK", case.callback),
			}, function(root)
				local sim = SimWorld.boot(root, { players = 1, latencySeconds = case.latency })
				sim:advance(1, 30)
				t.eq(#AgentTools.pendingWaits(sim), if case.keep then 0 else 1, `{case.latency} {case.callback}`)
				sim:destroy()
			end)
		end
	end)

	t.test("fuzz refuses an --allow-remote pattern that matches nothing", function()
		withProject(SHOP, function(root)
			local sim = SimWorld.boot(root, { players = 1 })
			t.throws(function()
				AgentTools.fuzz(sim, { exploitRemotes = true, steps = 0, allowRemotes = { "Byu" } })
			end, "No remote matches")
			sim:destroy()
		end)
	end)

	t.slow("a capture leaves the snapshot of another run in the same folder alone", function()
		withProject({ ["_preview/desktop_1280x720.snapshot.json"] = "other run" }, function(root)
			runJson({ "gate", ".", "--seconds", "0.1", "--capture-dir", "_preview", "--json" }, 0, root)
			t.eq(fs.readFile(root .. "/_preview/desktop_1280x720.snapshot.json"), "other run")
			local left = 0
			for _, name in fs.readDir(root .. "/_preview") do
				left += if string.match(name, "%.json$") then 1 else 0
			end
			t.eq(left, 1, "its own snapshots are removed")
		end)
	end)

	t.slow("sync-stable.ps1 refuses dirty or concurrent promotions and swaps in a complete build", function()
		local root = tempDir("sync")
		local repo, dest = root .. "/repo", root .. "/stable"
		writeFiles(repo, {
			["sync-stable.ps1"] = fs.readFile(ROOT .. "/sync-stable.ps1"),
			["src/a.luau"] = "return 1",
			["src/gone.luau"] = "return 1",
		})
		local function git(...: string)
			local res = process.exec("git", { "-C", repo, "-c", "user.name=t", "-c", "user.email=t@localhost", ... })
			t.ok(res.ok, res.stderr)
		end
		local function promote(code: number, ...: string): string
			local args = { "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", repo .. "/sync-stable.ps1", "-SkipTests" }
			for _, arg in { "-Destination", dest, ... } do
				table.insert(args, arg)
			end
			local res = process.exec("powershell", args)
			t.eq(res.code, code, res.stdout .. res.stderr)
			return res.stdout
		end
		local ok, err = pcall(function()
			git("init", "-q")
			git("add", "-A")
			git("commit", "-qm", "one")
			promote(0)
			t.eq(serde.decode("json", fs.readFile(dest .. "/BUILD.json")).dirty, false)

			fs.writeFile(repo .. "/src/a.luau", "return 2")
			fs.removeFile(repo .. "/src/gone.luau")
			t.contains(promote(1), "uncommitted changes")
			t.eq(fs.readFile(dest .. "/src/a.luau"), "return 1", "a refused promotion changes nothing")

			-- A promotion killed between its two renames leaves only the .old copy.
			fs.move(dest, dest .. ".old")
			t.contains(promote(1), "restored the build before it")
			t.eq(fs.readFile(dest .. "/src/a.luau"), "return 1")

			promote(0, "-AllowDirty")
			t.eq(serde.decode("json", fs.readFile(dest .. "/BUILD.json")).dirty, true)
			t.eq(fs.readFile(dest .. "/src/a.luau"), "return 2")
			t.ok(not fs.isFile(dest .. "/src/gone.luau"), "removed files leave the stable copy")
			t.eq(fs.readFile(dest .. ".old/src/a.luau"), "return 1", "the build before stays for a rollback")
			t.ok(not fs.isDir(dest .. ".new") and not fs.isFile(dest .. ".lock"))
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)

	t.slow("BUILD.json supplies stable version and unknown builds omit dirty", function()
		withProject({ ["src/cli.luau"] = "" }, function(root)
			local function invoke(...)
				return process.exec(luneExecutable(), { "run", ROOT .. "/src/cli.luau", "--", ... },
					{ cwd = root, env = { RBXSIM_ROOT = root } }).stdout
			end
			local meta = serde.decode("json", invoke("gate", "missing", "--json")).meta
			t.eq(meta.sha, "unknown")
			t.eq(meta.dirty, nil)
			t.contains(invoke("--version"), "rbxsim 0.9.0 (unknown)")
			writeFiles(root, { ["BUILD.json"] = '{"sha":"abc1234","dirty":true}' })
			t.contains(invoke("--version"), "rbxsim 0.9.0 (abc1234-dirty)")
			writeFiles(root, { ["BUILD.json"] = '{"sha":"abc1234","dirty":false}' })
			t.eq(serde.decode("json", invoke("gate", "missing", "--json")).meta.dirty, false)
		end)
	end)

	t.slow("gate --strict-geometry fails only on geometry errors absent from the baseline", function()
		local function walls(x)
			return string.format([[
local a = Instance.new("Part")
a.Name, a.Anchored, a.Size, a.CFrame, a.Color = "WallA", true, Vector3.new(6, 6, 1), CFrame.new(%d, 3, -10), Color3.fromRGB(220, 40, 40)
a.Parent = workspace
local b = Instance.new("Part")
b.Name, b.Anchored, b.Size, b.CFrame, b.Color = "WallB", true, Vector3.new(4, 4, 1), CFrame.new(%d, 3, -10.005), Color3.fromRGB(40, 40, 220)
b.Parent = workspace
]], x, x)
		end
		withProject({
			["src/server/Main.server.luau"] = walls(0),
			["src/client/Main.client.luau"] = [[
local gui = Instance.new("ScreenGui")
gui.Parent = game.Players.LocalPlayer.PlayerGui
local vp = Instance.new("ViewportFrame")
vp.Name = "Card"
vp.Size = UDim2.fromScale(0.3, 0.3)
local cam = Instance.new("Camera")
cam.CFrame = CFrame.lookAt(Vector3.new(0, 0, 12), Vector3.zero)
cam.Parent = vp
vp.CurrentCamera = cam
vp.Parent = gui
for i, color in { Color3.fromRGB(255, 220, 40), Color3.fromRGB(40, 220, 40) } do
	local p = Instance.new("Part")
	p.Name, p.Anchored, p.Size, p.CFrame, p.Color = "Face" .. i, true, Vector3.new(5 - i, 5 - i, 1), CFrame.new(), color
	p.Parent = vp
end
]],
		}, function(root)
			local base = { "gate", ".", "--seconds", "0.1", "--strict-geometry", "--json" }
			local function gate(extra, code)
				local args = table.clone(base)
				table.move(extra, 1, #extra, #args + 1, args)
				return runJson(args, code, root)
			end

			local unbaselined = gate({}, 1)
			local errors = unbaselined.geomAudit.errors
			t.ok(errors >= 2)
			t.eq(unbaselined.baseline.geom.newErrors, errors)
			t.contains(unbaselined.geomAudit.issues[1].fingerprint, "geom|")

			gate({ "--write-baseline", "b.json" }, 0)
			local written = serde.decode("json", fs.readFile(root .. "/b.json"))
			t.eq(#written.geom, unbaselined.geomAudit.total)

			local known = gate({ "--baseline", "b.json" }, 0)
			t.eq(known.baseline.geom.new, 0)
			t.eq(known.baseline.geom.baseline, unbaselined.geomAudit.total)
			t.eq(known.baseline.geom.resolved, 0)

			writeFiles(root .. "/added", { ["src/server/Extra.server.luau"] = walls(30) })
			local added = gate({ "--overlay", "added", "--baseline", "b.json" }, 1)
			local addedErrors = added.geomAudit.errors - errors
			t.ok(addedErrors >= 1)
			t.eq(added.baseline.geom.newErrors, addedErrors)
			t.contains(table.concat(added.failReasons, ","), "strictGeometry:" .. addedErrors)
			local plain = run({ "gate", ".", "--seconds", "0.1", "--strict-geometry", "--overlay", "added", "--baseline", "b.json" }, 1, root)
			t.contains(plain.stdout, string.format("geom-baseline: new=%d", added.baseline.geom.new))

			writeFiles(root .. "/clean", { ["src/shared/Unrelated.luau"] = "return 1" })
			local boot = gate({ "--overlay", "clean", "--baseline", "boot" }, 0)
			t.eq(boot.baseline.geom.new, 0)
			t.eq(boot.baseline.geom.baseline, unbaselined.geomAudit.total)
			local bootAdded = gate({ "--overlay", "added", "--baseline", "boot" }, 1)
			t.eq(bootAdded.baseline.geom.newErrors, addedErrors)

			run({ "gate", ".", "--seconds", "0.1", "--write-baseline", "legacy.json" }, 0, root)
			t.eq(serde.decode("json", fs.readFile(root .. "/legacy.json")).geom, nil)
			local legacy = gate({ "--baseline", "legacy.json" }, 1)
			t.eq(legacy.baseline.geom.newErrors, errors)
		end)
	end)

	t.slow("gate --audit-geometry/--strict-geometry and capture --viewport-sheet/--highlight-geom", function()
		withProject({
			["src/server/Main.server.luau"] = [[
local a = Instance.new("Part")
a.Name, a.Anchored, a.Size, a.CFrame, a.Color = "SameA", true, Vector3.new(6, 2, 6), CFrame.new(0, 1, 0), Color3.fromRGB(200, 60, 60)
a.Parent = workspace
local b = Instance.new("Part")
b.Name, b.Anchored, b.Size, b.CFrame, b.Color = "SameB", true, Vector3.new(3, 2, 3), CFrame.new(0, 1, 0), Color3.fromRGB(200, 60, 60)
b.Parent = workspace
]],
		}, function(root)
			local warnOnly = runJson({ "gate", ".", "--seconds", "0.1", "--strict-geometry", "--json" }, 0, root)
			t.eq(warnOnly.ok, true, "--strict-geometry must pass on warnings only")
			t.ok(warnOnly.geomAudit.warnings >= 1 and warnOnly.geomAudit.errors == 0)

			writeFiles(root, {
				["src/server/Main.server.luau"] = [[
local a = Instance.new("Part")
a.Name, a.Anchored, a.Size, a.CFrame, a.Color = "WallA", true, Vector3.new(6, 6, 1), CFrame.new(0, 3, -10), Color3.fromRGB(220, 40, 40)
a.Parent = workspace
local b = Instance.new("Part")
b.Name, b.Anchored, b.Size, b.CFrame, b.Color = "WallB", true, Vector3.new(4, 4, 1), CFrame.new(0, 3, -10.005), Color3.fromRGB(40, 40, 220)
b.Parent = workspace
]],
				["src/client/Main.client.luau"] = [[
local gui = Instance.new("ScreenGui")
gui.Parent = game.Players.LocalPlayer.PlayerGui
local vp = Instance.new("ViewportFrame")
vp.Name = "EggCard"
vp.Size = UDim2.fromOffset(240, 240)
local cam = Instance.new("Camera")
cam.CFrame = CFrame.lookAt(Vector3.new(0, 2, 10), Vector3.new(0, 2, 0))
cam.Parent = vp
vp.CurrentCamera = cam
vp.Parent = gui
local p1 = Instance.new("Part")
p1.Name, p1.Anchored, p1.Size, p1.CFrame, p1.Color = "Egg", true, Vector3.new(4, 3, 2), CFrame.new(0, 2, 0), Color3.fromRGB(255, 220, 40)
p1.Parent = vp
local p2 = Instance.new("Part")
p2.Name, p2.Anchored, p2.Size, p2.CFrame, p2.Color = "Trim", true, Vector3.new(2, 3, 2), CFrame.new(0, 2, 0.004), Color3.fromRGB(40, 120, 255)
p2.Parent = vp
local stage = Instance.new("Part")
stage.Name, stage.Anchored, stage.Size, stage.CFrame = "StagePedestal", true, Vector3.new(6, 0.4, 6), CFrame.new(0, 0.2, 0)
stage.Parent = vp
]],
			})

			local reportOnly = runJson({ "gate", ".", "--seconds", "0.1", "--audit-geometry", "--json" }, 0, root)
			t.eq(reportOnly.ok, true)
			t.ok(reportOnly.geomAudit.errors >= 2)
			t.eq(reportOnly.geomAudit.viewportsPopulated, 1)

			local strictFail = runJson({ "gate", ".", "--seconds", "0.1", "--strict-geometry", "--json" }, 1, root)
			t.eq(strictFail.ok, false)
			t.contains(table.concat(strictFail.failReasons, ","), "strictGeometry:")

			local vpCap = runJson({
				"capture", ".", "--seconds", "0.1", "--viewport-sheet", "vp.png",
				"--resolution", "160x160", "--highlight-geom", "--json",
			}, 0, root)
			t.eq(vpCap.viewports, 1)
			t.eq(vpCap.frames, 4)
			t.ok(fs.isFile(root .. "/vp.png"))

			local worldCap = runJson({
				"capture", ".", "--seconds", "0.1", "--view", "server",
				"--act", "camera:0,3,0:0,3,-10", "--png", "zf.png",
				"--resolution", "320x240", "--highlight-geom", "--no-telemetry", "--json",
			}, 0, root)
			t.eq(worldCap.ok, true)
			local verifyPy = process.exec(findPython(), { "-c", [[
import numpy as np
from PIL import Image
vp = Image.open("vp.png").convert("RGB")
assert vp.size == (640, 160), vp.size
arr = np.array(Image.open("zf.png").convert("RGB"))
mag = (arr[:, :, 0] == 255) & (arr[:, :, 1] == 0) & (arr[:, :, 2] == 220)
assert mag.sum() > 30, f"expected magenta z-fight overlay, got {mag.sum()}"
]] }, { cwd = root })
			t.ok(verifyPy.ok, verifyPy.stderr)
		end)
	end)

	t.slow("--json wraps unhandled errors and --version reports the build SHA", function()
		local data = runJson({ "gate", "no_such_project_dir", "--json" }, 1)
		t.eq(data.ok, false)
		t.ok(#data.error > 0)
		t.ok(data.meta.version and data.meta.sha)
		local git = process.exec("git", { "rev-parse", "--short", "HEAD" }, { cwd = ROOT })
		if git.ok then
			local sha = string.match(git.stdout, "%x+")
			t.eq(data.meta.sha, sha)
			t.contains(run({ "--version" }, 0).stdout, sha)
		end
	end)
end
