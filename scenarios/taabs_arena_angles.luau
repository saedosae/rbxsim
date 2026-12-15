local fs = require("@lune/fs")
local r = require("@lune/roblox")

local ctx = ...
local sim = ctx.sim
local client = assert(sim:getClient(1))
sim:advance(3, 10)
if client.playerGui:FindFirstChild("ClickToPlay", true) then
	pcall(function() client:clickGui("ClickToPlay.Face") end)
end
sim:advance(4, 10)
sim:assertNoErrors()

local V = r.Vector3
local angles = {
	{ pos = V.new(0, 35, 75), look = V.new(0, 4, 0) },
	{ pos = V.new(75, 25, 0), look = V.new(0, 4, 0) },
	{ pos = V.new(-65, 20, -45), look = V.new(0, 4, 0) },
	{ pos = V.new(0, 215, 28), look = V.new(0, 0, 0) },
}

local outDir = "C:/Users/pwen/Documents/development/roblox/rbxsim/artifacts/taabs"
local jsonlPath = outDir .. "/arena_angles.jsonl"
local chunks = {}
for i, a in ipairs(angles) do
	sim:setCamera(a.pos, a.look, 70)
	local tmpPng = string.format("%s/_angle_%d.png", outDir, i)
	local snapJson = string.format("%s/_angle_%d.snapshot.json", outDir, i)
	ctx.capture(sim, tmpPng, { view = "server", keepSnapshot = true })
	table.insert(chunks, fs.readFile(snapJson))
	pcall(fs.removeFile, tmpPng)
	pcall(fs.removeFile, snapJson)
end
sim:clearCameraOverride()
fs.writeFile(jsonlPath, table.concat(chunks, "\n") .. "\n")
local res = ctx.render(jsonlPath, { sheet = outDir .. "/arena_angles.png", cols = 2 })
pcall(fs.removeFile, jsonlPath)
assert(res.ok, "render arena_angles failed: " .. tostring(res.stderr))
print("Captured TAABS multi-angle sheet:", outDir .. "/arena_angles.png")
