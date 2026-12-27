--!nonstrict
local process = require("@lune/process")
local r = require("@lune/roblox")

local V = r.Vector3
local V2 = r.Vector2

local ctx = ...
local sim = ctx.sim or ctx.boot({ players = 1 })
if #sim:getClients() < 1 then
	sim:addPlayer("Hero")
end

local argsOpts = (ctx.args and ctx.args.opts) or {}
local tempRoot = process.env.TEMP or process.env.TMP or "/tmp"
local outDir = argsOpts["out-dir"]
	or argsOpts["capture-dir"]
	or argsOpts.out
	or process.env.RBXSIM_SHOWCASE_OUT
	or (string.gsub(tempRoot, "\\", "/") .. "/rbxsim-showcase-captures")
outDir = string.gsub(outDir, "/+$", "")

local captureFn = ctx.captureLater or ctx.capture

sim:advance(0.8, 60)
sim:assertNoErrors()

local serverWs = sim:getServer().workspace
local serverLighting = sim:getServer().game:GetService("Lighting")
local c1 = assert(sim:getClient(1), "Client 1 missing")

local temple = assert(serverWs:FindFirstChild("TempleCourtyard"), "Server TempleCourtyard missing")
local pedestal = assert(temple:FindFirstChild("CrystalPedestal"), "CrystalPedestal missing")
local lantern = assert(pedestal:FindFirstChild("SculptedCrystalLantern"), "SculptedCrystalLantern missing")
assert(lantern:IsA("MeshPart"), "Expected SculptedCrystalLantern to be a MeshPart")
assert(lantern:GetAttribute("MeshSource") == "EditableMesh", "Expected EditableMesh MeshSource attribute")
assert(lantern:GetAttribute("VertexCount") == 10, "Expected 10 sculpted vertices")
assert(lantern:GetAttribute("TriangleCount") == 16, "Expected 16 sculpted triangles")

assert(serverLighting.GlobalShadows == true, "Expected Lighting.GlobalShadows == true")
assert(math.abs(serverLighting.ClockTime - 17.2) < 0.05, "Expected initial Golden Hour ClockTime 17.2")
assert(serverLighting:FindFirstChildOfClass("Atmosphere") ~= nil, "Missing Atmosphere")
assert(serverLighting:FindFirstChildOfClass("BloomEffect") ~= nil, "Missing BloomEffect")
assert(serverLighting:FindFirstChildOfClass("ColorCorrectionEffect") ~= nil, "Missing ColorCorrectionEffect")
assert(serverLighting:FindFirstChildOfClass("SunRaysEffect") ~= nil, "Missing SunRaysEffect")
assert(serverLighting:FindFirstChildOfClass("Sky") ~= nil, "Missing Sky")

assert(c1.workspace:FindFirstChild("TempleCourtyard") ~= nil, "Client TempleCourtyard did not replicate")
local hud = assert(c1.playerGui:FindFirstChild("ShowcaseHud"), "Client ShowcaseHud missing")
local relicCard = assert(hud:FindFirstChild("RelicPreviewCard"), "Client RelicPreviewCard missing")
assert(relicCard:FindFirstChild("RelicViewport") ~= nil, "Client RelicViewport ViewportFrame missing")

if captureFn then
	sim:setCamera(V.new(-16, 13, 18), V.new(0, 6.2, -13), 62)
	captureFn(sim, outDir .. "/01_golden_hour.png", { view = "client:1" })
	sim:clearCameraOverride()
end

sim:evalServer([[
	local p = game:GetService("Players"):GetPlayers()[1]
	local char = p and p.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if char and hum then
		char:PivotTo(CFrame.new(8, 3.0, 5.6))
		hum:MoveTo(Vector3.new(8, 3.0, -4.5))
	end
]])

local peakSlope = 0
for _ = 1, 54 do
	sim:step(1 / 60)
	local clientChar = c1.player and c1.player.Character
	if clientChar then
		local s = tonumber(clientChar:GetAttribute("GroundSlopeDeg")) or 0
		if s > peakSlope then
			peakSlope = s
		end
	end
end
sim:assertNoErrors()
assert(peakSlope >= 12.0 and peakSlope <= 18.5, string.format("Expected ~15 deg ramp raycast slope on client hero, got %.2f", peakSlope))

local serverHero = assert(sim:getServer().services.Players:GetPlayers()[1].Character, "Server hero character missing")
local heroRoot = assert(serverHero:FindFirstChild("HumanoidRootPart"), "Hero HumanoidRootPart missing")
assert(heroRoot.Position.Y >= 4.2, string.format("Expected hero to climb ramp above Y=4.2, got %.2f", heroRoot.Position.Y))

sim:evalServer([[
	local p = game:GetService("Players"):GetPlayers()[1]
	local char = p and p.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if char and hum then
		char:PivotTo(CFrame.new(-8, 3.0, 4.8))
		hum:MoveTo(Vector3.new(-8, 6.0, -7.5))
	end
]])
sim:advance(0.95, 60)
assert(heroRoot.Position.Y >= 5.5, string.format("Expected hero to climb stepped stairs onto terrace (Y>=5.5), got %.2f", heroRoot.Position.Y))

c1:clickGui("SaluteButton")
sim:advance(0.36, 60)
local clientChar = assert(c1.player.Character, "Client hero character missing")
assert((tonumber(clientChar:GetAttribute("SaluteMarkers")) or 0) >= 1, "Expected KeyframeSequence SalutePeak marker to fire")

c1:clickGui("SlashButton")
sim:advance(0.22, 60)
assert((tonumber(clientChar:GetAttribute("SlashCount")) or 0) >= 1, "Expected client procedural slash to trigger")
assert((tonumber(serverWs:GetAttribute("TotalStrikes")) or 0) >= 1, "Expected server strike remote to register")

if captureFn then
	sim:setCamera(V.new(4, 9.2, -5.5), V.new(-6, 5.8, -14), 60)
	captureFn(sim, outDir .. "/02_combat_slash.png", { view = "client:1" })
	sim:clearCameraOverride()
end

sim:advance(0.30, 60)

c1:fireRemote("SetLightingPhase", "Dusk")
sim:advance(0.25, 60)
assert(math.abs(serverLighting.ClockTime - 18.1) < 0.05, "Expected Dusk ClockTime 18.1")

for _, clockStep in { 19.2, 20.6, 22.0 } do
	c1:fireRemote("SetLightingPhase", clockStep)
	sim:advance(0.15, 60)
end
c1:fireRemote("SetLightingPhase", "Night")
sim:advance(0.25, 60)
assert(math.abs(serverLighting.ClockTime - 22.0) < 0.05, "Expected Night ClockTime 22.0")

if captureFn then
	sim:setCamera(V.new(15, 11.5, 13), V.new(0, 6.5, -15), 62)
	captureFn(sim, outDir .. "/03_night_lights.png", { view = "client:1" })
	sim:setCamera(V.new(-28, 25, 30), V.new(0, 4.5, -8), 60)
	captureFn(sim, outDir .. "/04_overview.png", { view = "client:1" })
	sim:clearCameraOverride()
end

local mapAudit = sim:auditMap()
assert(mapAudit.ok, "auditMap failed: " .. tostring(mapAudit.summary))
assert(#mapAudit.issues == 0, "Expected 0 map audit issues, got " .. tostring(#mapAudit.issues))

local vfxAudit = sim:auditVfx()
assert(vfxAudit.ok, "auditVfx failed: " .. tostring(vfxAudit.summary))
assert(#vfxAudit.issues == 0, "Expected 0 VFX audit issues, got " .. tostring(#vfxAudit.issues))

local npcsFolder = assert(serverWs:FindFirstChild("NPCs"), "NPCs folder missing")
local guardian = assert(npcsFolder:FindFirstChild("TempleGuardian"), "TempleGuardian NPC missing")
local guardianAudit = sim:auditAnimation(guardian, { frames = 24 })
assert(guardianAudit.ok, "Guardian server animation audit failed: " .. tostring(guardianAudit.summary))
assert(#guardianAudit.issues == 0, "Expected 0 Guardian animation issues")

local heroAudit = sim:auditAnimation(clientChar, { frames = 24 })
assert(heroAudit.ok, "Hero client animation audit failed: " .. tostring(heroAudit.summary))
assert(#heroAudit.issues == 0, "Expected 0 Hero client animation issues")

local uiDesktop = sim:auditUI(1, { viewport = V2.new(1280, 720) })
assert(#uiDesktop == 0, "Expected 0 desktop UI issues, got " .. tostring(#uiDesktop))
local uiCompact = sim:auditUI(1, { viewport = V2.new(800, 450) })
assert(#uiCompact == 0, "Expected 0 compact UI issues, got " .. tostring(#uiCompact))
local uiMobile = sim:auditUI(1, { viewport = V2.new(667, 375) })
assert(#uiMobile == 0, "Expected 0 mobile UI issues, got " .. tostring(#uiMobile))
sim:setViewport(1280, 720)

c1:fireRemote("SetRigMode", "R15")
sim:advance(0.45, 60)
local guardianR15 = assert(npcsFolder:FindFirstChild("TempleGuardian"), "R15 TempleGuardian missing")
local r15Audit = sim:auditAnimation(guardianR15, { frames = 16 })
assert(r15Audit.ok and r15Audit.jointsTracked >= 15, "R15 rig mode hook audit failed: " .. tostring(r15Audit.summary))
c1:fireRemote("SetRigMode", "R6")
sim:advance(0.35, 60)

local extHookOk = sim:evalServer([[
	local MeshHook = require(game:GetService("ReplicatedStorage").Shared.MeshHook)
	local ext = MeshHook.loadExternalMesh("models/blender_lantern.glb", Vector3.new(2, 3, 2), Color3.fromRGB(255, 200, 120))
	local valid = ext:IsA("MeshPart") and ext:GetAttribute("rbxsim_mesh") == "models/blender_lantern.glb"
	ext:Destroy()
	return valid
]])
assert(extHookOk == true, "External Blender .glb/.obj MeshHook check failed")

local gaps = sim:getSimGaps()
assert(#gaps == 0, "Expected 0 simGaps in showcase project, got " .. tostring(#gaps))
sim:assertNoErrors()

print(string.format(
	"Showcase E2E OK: mapParts=%d lights=%d peakSlope=%.1f heroMaxStep=%.2f guardianMaxStep=%.2f outDir=%s",
	mapAudit.metrics.totalParts,
	mapAudit.metrics.lights,
	peakSlope,
	heroAudit.maxJointStepDeg or 0,
	guardianAudit.maxJointStepDeg or 0,
	outDir
))
