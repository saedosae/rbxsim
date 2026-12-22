--!nonstrict
local fs = require("@lune/fs")
local process = require("@lune/process")
local roblox = require("@lune/roblox")

local SimWorld = require("../src/engine/SimWorld")

local Vector3 = require("../src/core/Datatypes").Vector3

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function tempDir(label: string): string
	local base = string.gsub(process.env.TEMP or process.env.TMP or ".", "\\", "/")
	return string.format("%s/rbxsim_%s_%d_%d", base, label, os.time(), math.random(1, 1e6))
end

local function writeFiles(root: string, files: { [string]: string })
	for rel, content in files do
		local full = root .. "/" .. rel
		fs.writeDir((string.match(full, "^(.*)/[^/]+$")))
		fs.writeFile(full, content)
	end
end

local PROJECT = [[{
  "name": "MultiplayerSpec",
  "tree": {
    "$className": "DataModel",
    "ServerScriptService": { "$className": "ServerScriptService", "$path": "src/server" },
    "ReplicatedStorage": { "$className": "ReplicatedStorage", "$path": "src/shared" }
  }
}]]

local MAIN_SERVER = [[
local RS = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")

local part = Instance.new("Part")
part.Name = "Shared"
part.Anchored = true
part.Position = Vector3.new(1, 2, 3)
part:SetAttribute("Level", 7)
part:AddTag("Replicated")
part.Parent = workspace

local secret = Instance.new("StringValue")
secret.Name = "Secret"
secret.Value = "server only"
secret.Parent = game:GetService("ServerStorage")

local score = Instance.new("IntValue")
score.Name = "Score"
score.Value = 5
score.Parent = RS

local ping = Instance.new("RemoteEvent")
ping.Name = "Ping"
ping.Parent = RS
ping.OnServerEvent:Connect(function(player, text, instance)
	_G.lastPing = { player.Name, text, instance and instance.Name, instance }
end)

local echo = Instance.new("RemoteFunction")
echo.Name = "Echo"
echo.Parent = RS
echo.OnServerInvoke = function(player, value)
	return value * 2, player.Name
end

_G.joined, _G.left = 0, 0
Players.PlayerAdded:Connect(function(player)
	_G.joined += 1
	_G.lastJoined = player.Name
end)
Players.PlayerRemoving:Connect(function(player)
	_G.left += 1
	_G.lastLeft = player.Name
end)
]]

local function withGame(files: { [string]: string }?, opts: any, fn: (any) -> ())
	local root = tempDir("mp")
	local all = {
		["default.project.json"] = PROJECT,
		["src/server/Main.server.luau"] = MAIN_SERVER,
		["src/shared/Placeholder.luau"] = "return {}",
	}
	for k, v in files or {} do
		all[k] = v
	end
	writeFiles(root, all)
	local sim
	local ok, err = pcall(function()
		sim = SimWorld.boot(root, opts or { players = 2 })
		fn(sim)
	end)
	if sim then
		pcall(function()
			sim:destroy()
		end)
	end
	pcall(fs.removeDir, root)
	if not ok then
		error(err, 0)
	end
end

local function serverValue(sim, code: string): any
	return sim:evalServer(code)
end

return function(t)
	t.test("Server + 2 clients boot with a character each", function()
		withGame(nil, { players = 2 }, function(sim)
			t.eq(#sim.clients, 2)
			t.eq(sim.clients[1].Name, "Player1")
			t.eq(sim.clients[2].Name, "Player2")
			t.eq(#sim.server.services.Players:GetPlayers(), 2)
			t.eq(sim.clients[1].game.Players.LocalPlayer.Name, "Player1")
			t.eq(sim.clients[2].game.Players.LocalPlayer.Name, "Player2")
			t.eq(serverValue(sim, "return _G.joined"), 2, "PlayerAdded fired for both")
			t.ok(sim.clients[1].player.Character ~= nil, "character replicated to its owner")
			t.ok(sim.clients[1].workspace:FindFirstChild("Player2") ~= nil, "other players' characters are visible")
			t.eq(sim.clients[1].id, "client:Player1")
			t.eq(sim.server.id, "server")
			t.eq(#sim:getErrors(), 0)
		end)
	end)

	t.test("Server changes replicate: parts, values, attributes, tags, destroy", function()
		withGame(nil, { players = 2 }, function(sim)
			for _, client in sim.clients do
				local shared = client.workspace:FindFirstChild("Shared")
				t.ok(shared ~= nil, "Workspace part replicated on boot")
				t.vec(shared.Position, 1, 2, 3)
				t.eq(shared:GetAttribute("Level"), 7)
				t.ok(shared:HasTag("Replicated"))
				t.eq(client.game.ReplicatedStorage.Score.Value, 5)
			end
			serverValue(
				sim,
				[[
				workspace.Shared.Position = Vector3.new(4, 5, 6)
				workspace.Shared:SetAttribute("Level", 8)
				workspace.Shared:RemoveTag("Replicated")
				game.ReplicatedStorage.Score.Value = 9
				local late = Instance.new("Part")
				late.Name = "Late"
				late.Parent = workspace
			]]
			)
			sim:step(1 / 30)
			for _, client in sim.clients do
				local shared = client.workspace.Shared
				t.vec(shared.Position, 4, 5, 6)
				t.eq(shared:GetAttribute("Level"), 8)
				t.ok(not shared:HasTag("Replicated"))
				t.eq(client.game.ReplicatedStorage.Score.Value, 9)
				t.ok(client.workspace:FindFirstChild("Late") ~= nil, "parts created after boot replicate")
			end
			serverValue(sim, "workspace.Shared:Destroy()")
			sim:step(1 / 30)
			t.eq(sim.clients[1].workspace:FindFirstChild("Shared"), nil, "destroy replicates")
			t.eq(sim.clients[2].workspace:FindFirstChild("Shared"), nil)
			-- clients are not authoritative: a client-side edit does not flow back
			sim.clients[1].workspace.Late.Position = Vector3.new(99, 0, 0)
			sim:step(1 / 30)
			t.ok(sim.server.workspace.Late.Position.X ~= 99, "client edits stay local")
		end)
	end)

	t.test("Server-only containers are invisible to clients", function()
		withGame(nil, { players = 2 }, function(sim)
			t.eq(serverValue(sim, 'return game.ServerStorage:FindFirstChild("Secret") ~= nil'), true)
			t.eq(serverValue(sim, 'return game.ServerScriptService:FindFirstChild("Main") ~= nil'), true)
			for _, client in sim.clients do
				t.eq(client.game:GetService("ServerStorage"):FindFirstChild("Secret"), nil, "ServerStorage content hidden")
				t.eq(#client.game:GetService("ServerStorage"):GetChildren(), 0)
				t.eq(#client.game:GetService("ServerScriptService"):GetChildren(), 0, "server scripts hidden")
				t.eq(client.game:GetService("ServerScriptService"):FindFirstChild("Main"), nil)
			end
			t.eq(sim.clients[1].game.Players:FindFirstChild("Player2"):FindFirstChild("PlayerGui"), nil, "other player's PlayerGui hidden")
			t.ok(sim.clients[1].playerGui ~= nil, "own PlayerGui is visible")
			-- the client's `Source` of replicated server scripts never leaks either
			local leaked = sim.clients[1]:eval('return game.ServerStorage:FindFirstChild("Secret")')
			t.eq(leaked, nil)
		end)
	end)

	t.test("Fidelity: remotes queue until a handler connects; unreliable ones drop; cyclic tables error", function()
		withGame(nil, { players = 1 }, function(sim)
			local c1 = sim.clients[1]
			serverValue(sim, [[
				local r = Instance.new("RemoteEvent") r.Name = "Late" r.Parent = game.ReplicatedStorage
				local u = Instance.new("UnreliableRemoteEvent") u.Name = "Loose" u.Parent = game.ReplicatedStorage
				local f = Instance.new("RemoteFunction") f.Name = "LateFn" f.Parent = game.ReplicatedStorage
				r:FireAllClients(1) r:FireAllClients(2) u:FireAllClients("lost")
			]])
			sim:stepFrames(3)
			c1:eval([[
				_G.log = {}
				game.ReplicatedStorage.Late.OnClientEvent:Connect(function(x) table.insert(_G.log, x) end)
				game.ReplicatedStorage.Loose.OnClientEvent:Connect(function(x) table.insert(_G.log, x) end)
				local cycle = {} cycle.self = cycle
				_G.cycleOk = pcall(function() game.ReplicatedStorage.Late:FireServer(cycle) end)
				task.spawn(function() _G.answer = game.ReplicatedStorage.LateFn:InvokeServer(20) end)
			]])
			sim:stepFrames(3)
			t.eq(c1.globals.log, { 1, 2 }, "early events arrive in order")
			t.eq(c1.globals.cycleOk, false)
			t.eq(c1.globals.answer, nil, "invoke waits for the callback")
			serverValue(sim, "game.ReplicatedStorage.LateFn.OnServerInvoke = function(_, x) return x + 1 end")
			sim:stepFrames(3)
			t.eq(c1.globals.answer, 21)
			t.eq(#sim:getErrors(), 0)
		end)
	end)

	t.test("Fidelity: a reference replicates even when its target arrives later", function()
		withGame(nil, { players = 1 }, function(sim)
			serverValue(sim, [[
				local a, b = Instance.new("Part"), Instance.new("Part")
				a.Name, b.Name, a.Anchored, b.Anchored = "RefA", "RefB", true, true
				local weld = Instance.new("WeldConstraint") weld.Part0, weld.Part1 = a, b weld.Parent = a
				a.Parent = workspace
				b.Parent = workspace
			]])
			sim:step()
			t.eq(sim.clients[1]:eval("return workspace.RefA.WeldConstraint.Part1 == workspace.RefB"), true)
		end)
	end)

	t.test("Fidelity: remotes that answer each other span frames instead of hanging one", function()
		withGame(nil, { players = 1 }, function(sim)
			serverValue(sim, [[local r = Instance.new("RemoteEvent") r.Name = "Pong" r.Parent = game.ReplicatedStorage
				r.OnServerEvent:Connect(function(player, n) _G.n = n r:FireClient(player, n + 1) end)]])
			sim:step()
			sim.clients[1]:eval([[local r = game.ReplicatedStorage.Pong
				r.OnClientEvent:Connect(function(n) r:FireServer(n + 1) end) r:FireServer(1)]])
			sim:stepFrames(20)
			t.ok(sim.server.globals.n > 20, "exchange keeps going")
			t.eq(#sim:getErrors(), 0)
		end)
	end)

	t.test("RemoteEvent: FireServer / FireClient / FireAllClients with instance remapping", function()
		withGame(nil, { players = 2 }, function(sim)
			local c1, c2 = sim.clients[1], sim.clients[2]
			c1:eval([[game.ReplicatedStorage.Ping.OnClientEvent:Connect(function(...) _G.got = table.pack(...) end)]])
			c2:eval([[game.ReplicatedStorage.Ping.OnClientEvent:Connect(function(...) _G.got = table.pack(...) end)]])

			-- client -> server: instance handles are remapped to the server's copy
			c1:eval([[game.ReplicatedStorage.Ping:FireServer("hi", workspace.Shared)]])
			sim:step(1 / 30)
			t.eq(serverValue(sim, "return _G.lastPing[1]"), "Player1", "server receives the real Player")
			t.eq(serverValue(sim, "return _G.lastPing[2]"), "hi")
			t.eq(serverValue(sim, "return _G.lastPing[3]"), "Shared")
			t.eq(serverValue(sim, "return _G.lastPing[4] == workspace.Shared"), true, "handle remapped to the server instance")

			-- server -> one client
			serverValue(sim, 'game.ReplicatedStorage.Ping:FireClient(game.Players.Player2, "direct", workspace.Shared)')
			sim:step(1 / 30)
			t.eq(c2:eval("return _G.got[1]"), "direct")
			t.eq(c2:eval("return _G.got[2] == workspace.Shared"), true, "handle remapped to the client's replica")
			t.eq(c1:eval("return _G.got"), nil, "other client did not receive it")

			-- server -> everyone
			serverValue(sim, 'game.ReplicatedStorage.Ping:FireAllClients("broadcast")')
			sim:step(1 / 30)
			t.eq(c1:eval("return _G.got[1]"), "broadcast")
			t.eq(c2:eval("return _G.got[1]"), "broadcast")

			-- traffic log
			local traffic = sim:getRemoteTraffic()
			t.eq(#traffic, 4, "1 C->S + 1 S->C + 2 broadcast")
			t.eq(traffic[1].dir, "C->S")
			t.eq(traffic[1].player, "Player1")
			t.eq(traffic[1].remote, "ReplicatedStorage.Ping")
			t.eq(traffic[1].args[1], "hi")
			t.eq(traffic[2].dir, "S->C")
			t.eq(traffic[2].player, "Player2")
			t.eq(traffic[3].dir, "S->C")
			t.eq(traffic[4].dir, "S->C")
			t.eq(#sim:getRemoteTraffic(sim.scheduler.now + 100), 0, "since filter")
			t.eq(#sim:getErrors(), 0)
		end)
	end)

	t.test("RemoteFunction InvokeServer returns values synchronously", function()
		withGame(nil, { players = 1 }, function(sim)
			local doubled, who = sim.clients[1]:eval("return game.ReplicatedStorage.Echo:InvokeServer(21)")
			t.eq(doubled, 42)
			t.eq(who, "Player1")
			t.eq(#sim:getRemoteTraffic(), 1)
			t.eq(sim:getRemoteTraffic()[1].remote, "ReplicatedStorage.Echo")
			-- a remote that only exists on the client never reaches the server (and does not throw)
			local ok = sim.clients[1]:eval(
				[[local r = Instance.new("RemoteEvent"); r.Name = "Ping"; return pcall(function() r:FireServer("ghost") end)]]
			)
			t.eq(ok, true)
			sim:step(1 / 30)
			t.eq(sim:evalServer("return _G.lastPing"), nil, "client-only remote is not delivered")
			t.eq(#sim:getErrors(), 0)
		end)
	end)

	t.test("Replication latency delays state changes and remote delivery", function()
		withGame(nil, { players = 1, latencySeconds = 0.5 }, function(sim)
			local client = sim.clients[1]
			t.eq(client.workspace.Shared:GetAttribute("Level"), 7, "initial state arrives immediately on join")
			serverValue(sim, 'workspace.Shared:SetAttribute("Level", 99)')
			sim:step(0.25)
			t.eq(client.workspace.Shared:GetAttribute("Level"), 7, "not yet delivered at 0.25s")
			sim:step(0.3)
			t.eq(client.workspace.Shared:GetAttribute("Level"), 99, "delivered after 0.5s")

			client:eval('game.ReplicatedStorage.Ping:FireServer("late")')
			sim:step(0.25)
			t.eq(serverValue(sim, "return _G.lastPing"), nil, "remote still in flight")
			sim:step(0.3)
			t.eq(serverValue(sim, "return _G.lastPing[2]"), "late")
		end)
	end)

	t.test("A departed client runs no code while its VM is torn down", function()
		withGame(nil, { players = 2 }, function(sim)
			sim.clients[2]:eval([[
local f = Instance.new("Folder", workspace)
f.Destroying:Connect(function() error("teardown ran") end)
f.AncestryChanged:Connect(function() error("teardown ran") end)
]])
			sim:removePlayer(sim.clients[2].name)
			sim:stepFrames(2)
			sim:assertNoErrors()
			t.eq(#sim:getClients(), 1)
		end)
	end)

	t.test("maxFrameInstances is the busiest VM, not the sum over players", function()
		withGame(nil, { players = 4 }, function(sim)
			sim:beginMeasuredWindow()
			for _, client in sim.clients do
				client:eval('task.delay(0.5, function() for _ = 1, 100 do Instance.new("Folder") end end)')
			end
			sim:advance(1)
			local most = sim:getProfile().measured.maxFrameInstances
			t.ok(most >= 100 and most < 200, "got " .. most)
		end)
	end)

	t.test("Players belong to no group", function()
		withGame(nil, { players = 1 }, function(sim)
			local code = [[
local p = game:GetService("Players"):GetPlayers()[1]
return table.concat({ tostring(p:IsInGroup(7)), p:GetRankInGroup(7), p:GetRoleInGroup(7) }, ",")
]]
			t.eq(sim:evalServer(code), "false,0,Guest")
			t.eq(sim.clients[1]:eval(code), "false,0,Guest")
		end)
	end)

	t.test("addPlayer / removePlayer fire PlayerAdded / PlayerRemoving", function()
		withGame(nil, { players = 1 }, function(sim)
			t.eq(serverValue(sim, "return _G.joined"), 1)
			local bob = sim:addPlayer("Bob")
			t.eq(bob.Name, "Bob")
			t.eq(#sim.clients, 2)
			t.eq(serverValue(sim, "return _G.joined"), 2)
			t.eq(serverValue(sim, "return _G.lastJoined"), "Bob")
			t.eq(#sim.server.services.Players:GetPlayers(), 2)
			t.ok(bob.workspace:FindFirstChild("Shared") ~= nil, "late joiner gets the full world")
			t.eq(sim:getClient("Bob"), bob)
			t.throws(function()
				sim:addPlayer("Bob")
			end, "Duplicate player")

			local departed = bob.serverPlayer
			sim:removePlayer("Bob")
			local before = #sim:getRemoteLog()
			sim.server.game.ReplicatedStorage.Ping:FireClient(departed, "late")
			t.eq(#sim:getRemoteLog(), before)
			t.eq(#sim.clients, 1)
			t.eq(serverValue(sim, "return _G.left"), 1)
			t.eq(serverValue(sim, "return _G.lastLeft"), "Bob")
			t.eq(#sim.server.services.Players:GetPlayers(), 1)
			t.eq(sim.server.services.Players:FindFirstChild("Bob"), nil)
			t.throws(function()
				sim:removePlayer("Nobody")
			end, "Player not found")
			-- stepping after a removal is safe
			sim:advance(0.5, 30)
			t.eq(#sim:getErrors(), 0)
		end)
	end)

	t.test("Script errors are captured without crashing the simulation", function()
		withGame({
			["src/server/Broken.server.luau"] = 'error("kaboom")',
			["src/server/Ticking.server.luau"] = [[
				game:GetService("RunService").Heartbeat:Connect(function() error("tick failure") end)
			]],
			["src/server/Waiter.server.luau"] = 'workspace:WaitForChild("NeverExists")',
		}, { players = 1 }, function(sim)
			sim:advance(0.2, 30)
			local errors = sim:getErrors()
			t.ok(#errors >= 2, "boot error plus per-frame errors recorded")
			local sawBoom, sawTick = false, false
			for _, e in errors do
				t.eq(e.level, "error")
				t.eq(e.vm, "server")
				if string.find(e.message, "kaboom", 1, true) then
					sawBoom = true
					t.contains(e.script, "Broken", "error carries the script path")
				end
				if string.find(e.message, "tick failure", 1, true) then
					sawTick = true
				end
			end
			t.ok(sawBoom and sawTick)
			-- the healthy parts of the game kept running
			t.eq(serverValue(sim, "return workspace.Shared.Name"), "Shared")
			t.eq(serverValue(sim, "return 1 + 1"), 2)
			t.throws(function()
				sim:assertNoErrors()
			end, "kaboom")
			-- an infinite WaitForChild is reported as a hanging wait
			local waits = sim:getHangingWaits()
			local found = false
			for _, w in waits do
				if w.childName == "NeverExists" then
					found = true
				end
			end
			t.ok(found, "hanging WaitForChild listed")
			-- errors raised by eval are logged, not thrown
			local before = #sim:getErrors()
			serverValue(sim, 'error("from eval")')
			t.eq(#sim:getErrors(), before + 1)
			-- compile errors are returned
			local errorsBefore = #sim:getErrors()
			local value, message = sim:evalServer("return +")
			t.eq(value, nil)
			t.ok(message ~= nil, "compile error is returned")
			t.eq(#sim:getErrors(), errorsBefore + 1, "and recorded")
		end)
	end)

	t.test("Server stepping stays deterministic with the virtual clock", function()
		withGame(nil, { players = 1 }, function(sim)
			serverValue(
				sim,
				[[
				_G.ticks = 0
				game:GetService("RunService").Heartbeat:Connect(function(dt) _G.ticks += 1; _G.last = dt end)
				task.delay(1, function() _G.delayed = true end)
			]]
			)
			sim:advance(0.5, 30)
			t.eq(serverValue(sim, "return _G.ticks"), 15)
			t.eq(serverValue(sim, "return _G.delayed"), nil)
			sim:advance(0.6, 30)
			t.eq(serverValue(sim, "return _G.delayed"), true)
			t.near(sim.scheduler.now, 1.1, 1e-6)
			t.near(serverValue(sim, "return _G.last"), 1 / 30, 1e-9)
			t.throws(function()
				sim:step(-1)
			end, "Negative timestep")
		end)
	end)

	t.test("Replication serialises tables like Roblox: metatables, sparse and mixed arrays, numeric keys", function()
		withGame({
			["src/server/Shapes.server.luau"] = [[
				local probe = Instance.new("RemoteFunction")
				probe.Name = "Shapes"
				probe.Parent = game:GetService("ReplicatedStorage")
				probe.OnServerInvoke = function(_, data)
					local m, s, x, n = data.meta, data.sparse, data.mixed, data.numeric
					return table.concat({
						tostring(m and m.hp), tostring(m and getmetatable(m)),
						tostring(#s), tostring(s[3]),
						tostring(#x), tostring(x.extra),
						tostring(n["5"]), tostring(n[5]),
					}, ",")
				end
			]],
		}, { players = 1 }, function(sim)
			local result = sim.clients[1]:eval([[
				local shapes = game:GetService("ReplicatedStorage"):WaitForChild("Shapes")
				return shapes:InvokeServer({
					meta = setmetatable({ hp = 10 }, { __index = {} }),
					sparse = { "a", [3] = "c" },
					mixed = { "a", "b", extra = true },
					numeric = { [5] = "five" },
				})
			]])
			t.eq(result, "10,nil,1,nil,2,nil,five,nil")
		end)
	end)

	t.test("InvokeServer waits one latency each way", function()
		withGame(nil, { players = 1, latencySeconds = 0.25 }, function(sim)
			sim:advance(1, 30)
			sim.clients[1]:eval([[
				local echo = game:GetService("ReplicatedStorage"):WaitForChild("Echo")
				task.spawn(function()
					local started = os.clock()
					_G.echo = echo:InvokeServer(21)
					_G.elapsed = os.clock() - started
				end)
			]])
			sim:advance(0.4, 60)
			t.eq(sim.clients[1]:eval("return _G.echo"), nil, "still in flight")
			sim:advance(0.3, 60)
			t.eq(sim.clients[1]:eval("return _G.echo"), 42)
			t.ok(sim.clients[1]:eval("return _G.elapsed") >= 0.5 - 1e-6, "round trip includes both legs")
		end)
	end)
end
