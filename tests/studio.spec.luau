--!nonstrict
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local SimWorld = require("../src/engine/SimWorld")

local HERE = string.match(string.gsub(debug.info(1, "s"), "\\", "/"), "^(.*)/[^/]*$") .. "/studio/"
local PROJECT = [[{"name": "Studio", "tree": {"$className": "DataModel",
"Workspace": {"$className": "Workspace",
	"Floor": {"$className": "Part", "$properties": {"Anchored": true, "Size": [200, 4, 200], "Position": [0, -2, 0]}}},
"ReplicatedStorage": {"$className": "ReplicatedStorage", "Ask": {"$className": "RemoteFunction"},
	"GearTool": {"$className": "Tool", "$properties": {"RequiresHandle": false}, "Run": {"$path": "gear.client.luau"}}},
"ServerScriptService": {"$className": "ServerScriptService", "Server": {"$path": "server"}},
"StarterPlayer": {"$className": "StarterPlayer", "StarterPlayerScripts": {"$className": "StarterPlayerScripts", "Client": {"$path": "client"}}}}}]]

local DIFFERENT = {
	tools = {
		["rig ="] = "Studio used an R15 avatar",
		["grip A ="] = "Studio used an R15 avatar",
		["equip from workspace S|"] = "the simulator spawns the player next to the tool, which picks it up",
		["equip from workspace C|"] = "the simulator spawns the player next to the tool, which picks it up",
	},
	identity = {},
	order = { ["server destroys ="] = "a client in Studio disconnects the root's listeners before it destroys the children" },
	local_events = {
		["server respawn ="] = "Studio used an R15 avatar",
		["three trees ="] = "Studio splits what arrives over several packets",
		["large tree ="] = "Studio splits what arrives over several packets",
	},
	locks = {},
	deaths_and_calls = {},
	npc_and_leaving = {},
	npc_tools = {
		["full NPC grip ="] = "Studio used an R15 avatar",
		["parented NPC grip ="] = "Studio used an R15 avatar",
		["full NPC equips C|"] = "a client in Studio equips an NPC's tool only in some cases; the simulator always does",
		["full NPC unequips C|"] = "a client in Studio equips an NPC's tool only in some cases; the simulator always does",
	},
	replaced = { ["enabled on the client only C|"] = "a client in Studio equips an NPC's tool only in some cases; the simulator always does" },
	kill_and_remote = {},
	destroy_and_died = {
		["tool before the arm ="] = "a client in Studio equips an NPC's tool only in some cases; the simulator always does",
		["arm added after the tool ="] = "a humanoid new in the world equips on its first step in Studio, at once in the simulator",
	},
	first_spawn = {},
	arrival = {
		["server respawn with tools ="] = "Studio used an R15 avatar",
		["respawn with a tool in hand ="] = "Studio used an R15 avatar",
	},
}

local function rows(text)
	local out = {}
	for line in string.gmatch(string.gsub(text, "\r", ""), "[^\n]+") do
		local name, mark, value = string.match(line, "^(.-) ([CS]|) ?(.*)$")
		if not name then name, mark, value = string.match(line, "^(.-) (=) ?(.*)$") end
		if name then out[name .. " " .. mark] = string.gsub(value, "%s+$", "") end
	end
	return out
end

return function(t: any)
	for name, different in DIFFERENT do
		t.test("Studio: " .. name .. " behaves as recorded in Roblox Studio, with and without latency", function()
			local recorded = rows(fs.readFile(HERE .. name .. ".txt"))
			local base = string.gsub(process.env.TEMP or process.env.TMP or ".", "\\", "/")
			local root = string.format("%s/rbxsim_studio_%s_%d_%d", base, name, os.time(), math.random(1, 1e6))
			fs.writeDir(root .. "/server")
			fs.writeDir(root .. "/client")
			fs.writeFile(root .. "/default.project.json", PROJECT)
			local before = HERE .. name .. ".before.luau"
			fs.writeFile(root .. "/server/init.server.luau", (if fs.isFile(before) then fs.readFile(before) else "") .. fs.readFile(HERE .. "prelude.luau") .. fs.readFile(HERE .. name .. ".luau"))
			fs.writeFile(root .. "/client/init.client.luau", fs.readFile(HERE .. "client.luau"))
			fs.writeFile(root .. "/gear.client.luau", "shared.ran=shared.ran or {} table.insert(shared.ran,script.Parent.Parent.ClassName)")
			local ok, err = pcall(function()
				for _, latency in { 0, 0.1 } do
					local sim = SimWorld.boot(root, { players = 1, latencySeconds = latency, seed = 1, epoch = 1700000000 })
					local lines, done = {}, false
					for _ = 1, 120 do
						sim:advance(1, 30)
						local last = sim.logs[#sim.logs]
						if last and last.text == "PROBE END" then done = true break end
					end
					for _, entry in sim.logs do
						local line = string.match(entry.text, "^PROBE %d+ (.*)$")
						if line then table.insert(lines, (string.gsub(line, "Player1", "ME"))) end
					end
					sim:destroy()
					t.ok(done, "the probe did not finish")
					local got = rows(table.concat(lines, "\n"))
					for row, value in recorded do
						if not different[row] then t.eq(got[row], value, string.format("%s at %d ms", row, latency * 1000)) end
					end
				end
			end)
			pcall(fs.removeDir, root)
			if not ok then error(err, 0) end
		end)
	end

	t.test("text is as wide and high as measured in Roblox Studio, and wraps, scales and fits the same", function()
		local recorded = serde.decode("json", fs.readFile(HERE .. "text.json"))
		local root = string.gsub(process.env.TEMP or process.env.TMP or "/tmp", "\\", "/") .. "/rbxsim_text_" .. math.random(1, 1e9)
		fs.writeDir(root)
		fs.writeFile(root .. "/default.project.json", [[{"name": "Text", "tree": {"$className": "DataModel"}}]])
		local ok, err = pcall(function()
			local sim = SimWorld.boot(root, { players = 1, seed = 1, epoch = 1700000000 })
			local wrong, checks = {}, 0
			local function near(what, got, want, slack)
				checks += 1
				if math.abs(got - want) > slack then table.insert(wrong, string.format("%s: %g, Studio %g", what, got, want)) end
			end
			sim.clients[1]:eval([[
				_G.size = function(text, size, font)
					local v = game:GetService("TextService"):GetTextSize(text, size, Enum.Font[font], Vector2.new(1e6, 1e6))
					return { v.X, v.Y }
				end
				local gui = Instance.new("ScreenGui") gui.Parent = game.Players.LocalPlayer:WaitForChild("PlayerGui")
				_G.label = function(c)
					local l = Instance.new(c.class or "TextLabel")
					l.Text, l.TextSize, l.LineHeight = c.text, c.ts or 14, c.lineHeight or 1
					if c.font then l.Font = Enum.Font[c.font] end
					if c.family then
						l.FontFace = Font.new("rbxasset://fonts/families/" .. c.family .. ".json", Enum.FontWeight[c.weight], Enum.FontStyle[c.style or "Normal"])
					end
					l.Size = UDim2.fromOffset(c.w or 0, c.h or 0)
					l.TextWrapped, l.TextScaled, l.RichText = c.wrap == true, c.scaled == true, c.rich == true
					if c.auto then l.AutomaticSize = Enum.AutomaticSize[c.auto] end
					if c.max then
						local k = Instance.new("UITextSizeConstraint") k.MaxTextSize = c.max k.MinTextSize = c.min or 1 k.Parent = l
					end
					if c.pad then
						local p = Instance.new("UIPadding")
						for _, side in { "Left", "Right", "Top", "Bottom" } do p["Padding" .. side] = UDim.new(0, c.pad) end
						p.Parent = l
					end
					if c.maxW then local k = Instance.new("UISizeConstraint") k.MaxSize = Vector2.new(c.maxW, 1000) k.Parent = l end
					if c.scale then local s = Instance.new("UIScale") s.Scale = c.scale s.Parent = l end
					l.Parent = gui
					local out = { l.TextBounds.X, l.TextBounds.Y, l.TextFits, l.AbsoluteSize.X, l.AbsoluteSize.Y }
					l:Destroy()
					return out
				end
			]])
			local shared = sim.clients[1]:eval("return _G")
			for _, font in recorded.fonts do
				for size, row in font.sizes do
					for i, want in row do
						local text = recorded.samples[i]
						if font.font == "Garamond" and text == "iiiii" then continue end -- Studio joins these letters
						local got = shared.size(text, tonumber(size), font.font)
						local what = string.format("%s %s %q", font.font, size, text)
						near(what .. " width", got[1], want[1], math.max(1, want[1] * 0.03))
						near(what .. " height", got[2], want[2], 0)
					end
				end
			end
			for _, case in recorded.labels do
				if case.trunc then continue end
				local got, want = shared.label(case), case.r
				local what = serde.encode("json", case)
				near(what .. " width", got[1], want[1], if string.find(case.text, "[\128-\255]") then 5 else math.max(1, want[1] * if case.scaled then 0.09 else 0.05))
				near(what .. " height", got[2], want[2], if case.scaled then 3 else 1)
				near(what .. " object width", got[4], want[4], 1)
				near(what .. " object height", got[5], want[5], 1)
				near(what .. " fits", if got[3] then 1 else 0, if want[3] then 1 else 0, 0)
			end
			sim:destroy()
			t.ok(checks > 3500, "too few checks: " .. checks)
			t.eq(table.concat(wrong, "\n"), "")
		end)
		pcall(fs.removeDir, root)
		if not ok then error(err, 0) end
	end)
end
