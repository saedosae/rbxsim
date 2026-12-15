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

local function runCli(args: { string })
	local full = { "run", ROOT .. "/src/cli.luau", "--" }
	for _, a in args do
		table.insert(full, a)
	end
	return process.exec(luneExecutable(), full, { env = { RBXSIM_ROOT = ROOT } })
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

return function(t)
	local function run(args: { string }, code: number)
		local res = runCli(args)
		t.eq(res.code, code, table.concat(args, " ") .. "\n" .. res.stdout .. res.stderr)
		return res
	end
	local function runJson(args: { string }, code: number): any
		return serde.decode("json", run(args, code).stdout)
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
