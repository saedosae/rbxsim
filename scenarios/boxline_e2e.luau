local ctx = ...
local sim = assert(ctx.sim, "boxline_e2e expects pre-booted sim or call boot")
if #sim:getClients() < 2 then
	sim:addPlayer("Player2")
end
sim:advance(1.5, 10)
sim:assertNoErrors()

local serverWs = sim:getServer().workspace
local map = assert(serverWs:FindFirstChild("Map"), "Server Workspace.Map missing")
local mapParts = 0
for _, d in map:GetDescendants() do
	if d:IsA("BasePart") then
		mapParts += 1
	end
end
assert(mapParts > 1000, "Expected Map.rbxm to populate >1000 BaseParts, got " .. tostring(mapParts))

local c1 = assert(sim:getClient(1), "Client 1 missing")
local c2 = assert(sim:getClient(2), "Client 2 missing")
assert(c1.workspace:FindFirstChild("Map"), "Client 1 Map did not replicate")
assert(c2.workspace:FindFirstChild("Map"), "Client 2 Map did not replicate")
assert(#c1.playerGui:GetChildren() > 0, "Client 1 PlayerGui HUD missing")
assert(#c2.playerGui:GetChildren() > 0, "Client 2 PlayerGui HUD missing")

local logs = sim:getLogs()
local srvReady, cliReady = false, 0
for _, entry in logs do
	if entry.text:find("[BoxLine] server ready", 1, true) then
		srvReady = true
	elseif entry.text:find("[BoxLine] client ready", 1, true) then
		cliReady += 1
	end
end
assert(srvReady, "Missing [BoxLine] server ready print")
assert(cliReady >= 2, "Expected >=2 [BoxLine] client ready prints, got " .. tostring(cliReady))

c1:moveMouse(640, 360)
c1:clickScreen(640, 360)
sim:advance(0.5, 10)
sim:assertNoErrors()

print(string.format("BoxLine E2E OK: mapParts=%d clients=%d ui=%d", mapParts, #sim:getClients(), #c1.playerGui:GetChildren()))
