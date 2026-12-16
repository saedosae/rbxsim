--!nonstrict
-- Agent-facing CLI: inspect, diff, fuzz, --act, --latency, --fail-datastore, render.py --diff.
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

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

return function(t)
	local function run(args: { string }, code: number, cwd: string?)
		local res = runCli(args, cwd)
		t.eq(res.code, code, table.concat(args, " ") .. "\n" .. res.stdout .. res.stderr)
		return res
	end
	local function runJson(args: { string }, code: number, cwd: string?): any
		return serde.decode("json", run(args, code, cwd).stdout)
	end

	t.test("inspect --json returns GUI rects, workspace bounds, player leaderstats & remote stats", function()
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

	t.test("inspect --audit reports clean waits, screen and surface GUIs, and the UI audit", function()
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

	t.test("--act edits GUI, triggers prompts and remotes, audits, sets cameras, and captures nested paths", function()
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

	t.test("boot and gate resolve relative project and overlay paths from the project directory", function()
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

	t.test("gate --mobile-touch audits touch-specific controls and captures desktop, overview, then mobile", function()
		withProject({
			["src/client/Main.client.luau"] = [[
local input = game:GetService("UserInputService")
local gui = Instance.new("ScreenGui")
gui.Parent = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
local button = Instance.new("TextButton")
button.Name = "TouchOnly"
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

	t.test("gate --analyze skips non-project overlay scripts and analyzes optional mapped paths", function()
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

	t.test("gate --analyze passes warnings by default and fails them in strict mode for both scopes", function()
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

	t.test("--act DSL drives clicks, eval, and assertions in inspect and gate", function()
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

	t.test("diff --overlay --json --capture-dir detects clean vs regressing patches", function()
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

	t.test("fuzz --exploit-remotes catches unguarded handlers and passes guarded ones", function()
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

	t.test("--latency and --fail-datastore fault injection work end to end", function()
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

	t.test("render.py --diff computes zero vs non-zero pixel deltas cleanly", function()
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
end
