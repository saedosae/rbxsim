local r = require("@lune/roblox")
local ctx = ...
local sim = ctx.sim
sim:advance(0.5, 10)
local map = sim:getServer().workspace:FindFirstChild("Map")
local V = r.Vector3
local pos, look = V.new(40, 35, 50), V.new(0, 4, 0)
if map then
	local minX, minY, minZ = math.huge, math.huge, math.huge
	local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
	local count = 0
	for _, d in map:GetDescendants() do
		if d:IsA("BasePart") then
			local p, s = d.Position, d.Size
			minX, minY, minZ = math.min(minX, p.X - s.X * 0.5), math.min(minY, p.Y - s.Y * 0.5), math.min(minZ, p.Z - s.Z * 0.5)
			maxX, maxY, maxZ = math.max(maxX, p.X + s.X * 0.5), math.max(maxY, p.Y + s.Y * 0.5), math.max(maxZ, p.Z + s.Z * 0.5)
			count += 1
		end
	end
	if count > 0 then
		local cx, cy, cz = (minX + maxX) * 0.5, (minY + maxY) * 0.5, (minZ + maxZ) * 0.5
		local span = math.max(maxX - minX, maxZ - minZ, 40)
		pos = V.new(cx + span * 0.42, cy + math.max(24, span * 0.34), cz + span * 0.45)
		look = V.new(cx, cy + 2, cz)
	end
end
sim:setCamera(pos, look, 68)
sim:assertNoErrors()
