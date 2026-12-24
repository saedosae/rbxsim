--!nonstrict
local fs = require("@lune/fs")
local process = require("@lune/process")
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
end
