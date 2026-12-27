--!nonstrict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Config = require(ReplicatedStorage.Shared.Config)
local Net = require(ReplicatedStorage.Shared.Net)
local ProceduralAnim = require(ReplicatedStorage.Shared.ProceduralAnim)
local RigBuilder = require(ReplicatedStorage.Shared.RigBuilder)

local LightingController = require(script.LightingController)
local TempleBuilder = require(script.TempleBuilder)

local remotesFolder = Instance.new("Folder")
remotesFolder.Name = Net.Folder
local events: { [string]: RemoteEvent } = {}
for _, evName in Net.Events do
	local ev = Instance.new("RemoteEvent")
	ev.Name = evName
	ev.Parent = remotesFolder
	events[evName] = ev
end
remotesFolder.Parent = ReplicatedStorage

workspace:SetAttribute("RigMode", Config.RIG_TYPE)

local temple = TempleBuilder.build(workspace)
local lightingCtrl = LightingController.init(temple)

local guardianFolder = Instance.new("Folder")
guardianFolder.Name = "NPCs"
guardianFolder.Parent = workspace

local guardianModel: Model = nil :: any
local guardianAnim: any = nil
local patrolAngle = 0
local totalStrikes = 0

local function updateBoardText()
	if temple.stateLabel then
		local state = if guardianAnim and guardianModel then tostring(guardianModel:GetAttribute("AnimState") or "Patrol") else "Patrol"
		temple.stateLabel.Text = string.format("GUARDIAN: %s | STRIKES: %d", string.upper(state), totalStrikes)
	end
end

local function spawnGuardian(rigMode: string)
	if guardianModel then
		guardianModel:Destroy()
	end
	local startPos = Config.PatrolCenter + Vector3.new(Config.PatrolRadius, 3.0, 0)
	local startCF = CFrame.lookAt(startPos, startPos + Vector3.new(0, 0, -1))
	guardianModel = RigBuilder.buildRig("TempleGuardian", startCF, rigMode, {
		torso = Color3.fromRGB(122, 86, 48),
		limbs = Color3.fromRGB(96, 104, 118),
		head = Color3.fromRGB(212, 196, 168),
	})
	guardianModel:SetAttribute("Role", "ServerProceduralNPC")
	guardianModel.Parent = guardianFolder
	local _, trail, burst = RigBuilder.attachSword(guardianModel)
	guardianAnim = ProceduralAnim.newController(guardianModel, {
		trail = trail,
		burstEmitter = burst,
	})
	updateBoardText()
end

spawnGuardian(Config.RIG_TYPE)

local lastSlashAt: { [Player]: number } = {}
local lastActionAt: { [Player]: number } = {}

local function allowRate(player: Player, bucket: { [Player]: number }, cooldown: number): boolean
	if typeof(player) ~= "Instance" or not player:IsA("Player") then
		return false
	end
	local now = os.clock()
	local prev = bucket[player] or -100
	if now - prev < cooldown then
		return false
	end
	bucket[player] = now
	return true
end

local function awardStrike(player: Player, amount: number)
	local ls = player:FindFirstChild("leaderstats")
	if not ls then
		return
	end
	local strikes = ls:FindFirstChild("Strikes")
	if strikes and strikes:IsA("IntValue") then
		strikes.Value += amount
	end
end

local function attachCharacterWeapon(char: Model)
	RigBuilder.attachSword(char)
end

local function onPlayerAdded(player: Player)
	local ls = Instance.new("Folder")
	ls.Name = "leaderstats"
	local strikes = Instance.new("IntValue")
	strikes.Name = "Strikes"
	strikes.Value = 0
	strikes.Parent = ls
	ls.Parent = player

	player.CharacterAdded:Connect(attachCharacterWeapon)
	if player.Character then
		attachCharacterWeapon(player.Character)
	end
end

Players.PlayerAdded:Connect(onPlayerAdded)
for _, p in Players:GetPlayers() do
	onPlayerAdded(p)
end
Players.PlayerRemoving:Connect(function(player: Player)
	lastSlashAt[player] = nil
	lastActionAt[player] = nil
end)

events.PerformSlash.OnServerEvent:Connect(function(player: Player)
	if not allowRate(player, lastSlashAt, Config.SlashCooldown * 0.5) then
		return
	end
	local char = player.Character
	local root = if char then char:FindFirstChild("HumanoidRootPart") else nil
	if not root or not root:IsA("BasePart") then
		return
	end
	totalStrikes += 1
	workspace:SetAttribute("TotalStrikes", totalStrikes)
	awardStrike(player, 1)
	if guardianAnim and guardianModel and guardianModel.PrimaryPart then
		local dist = (guardianModel.PrimaryPart.Position - root.Position).Magnitude
		if dist <= Config.SlashRange then
			guardianAnim:triggerSlash()
		end
	end
	updateBoardText()
end)

events.TriggerSalute.OnServerEvent:Connect(function(player: Player)
	if not allowRate(player, lastActionAt, 0.2) then
		return
	end
	if guardianAnim then
		guardianAnim:triggerSalute()
		updateBoardText()
	end
end)

events.SetLightingPhase.OnServerEvent:Connect(function(player: Player, phaseOrClock: any)
	if not allowRate(player, lastActionAt, 0.05) then
		return
	end
	local phase = Net.sanitizePhase(phaseOrClock)
	if phase then
		lightingCtrl:setPhase(phase)
		return
	end
	local clockVal = Net.sanitizeClock(phaseOrClock)
	if clockVal ~= nil then
		lightingCtrl:setClockSmooth(clockVal)
	end
end)

events.SetRigMode.OnServerEvent:Connect(function(player: Player, modeArg: any)
	if not allowRate(player, lastActionAt, 0.25) then
		return
	end
	local mode = Net.sanitizeRigMode(modeArg)
	if not mode then
		return
	end
	Config.RIG_TYPE = mode
	workspace:SetAttribute("RigMode", mode)
	spawnGuardian(mode)
end)

local guardianSaluteCooldown = 3.2
RunService.Heartbeat:Connect(function(dt: number)
	local safeDt = math.clamp(dt, 1 / 240, 0.05)
	if Config.AutoSweepLighting then
		local nextClock = (game:GetService("Lighting").ClockTime + safeDt * Config.LightingSweepRate) % 24
		lightingCtrl:setClockSmooth(nextClock)
	end

	if temple.crystalLantern and temple.crystalLantern.Parent then
		local spin = os.clock() * 0.85
		local bob = math.sin(os.clock() * 1.9) * 0.08
		temple.crystalLantern.CFrame = CFrame.new(0, 9.3 + bob, -16) * CFrame.Angles(0, spin, 0)
	end

	if guardianModel and guardianModel.PrimaryPart and guardianAnim then
		patrolAngle += safeDt * (Config.PatrolSpeed / math.max(1, Config.PatrolRadius))
		local px = Config.PatrolCenter.X + math.cos(patrolAngle) * Config.PatrolRadius
		local pz = Config.PatrolCenter.Z + math.sin(patrolAngle) * Config.PatrolRadius
		local tangent = Vector3.new(-math.sin(patrolAngle), 0, math.cos(patrolAngle))
		local targetPos = Vector3.new(px, Config.PatrolCenter.Y + 3.0, pz)
		local nextCF = CFrame.lookAt(targetPos, targetPos + tangent)
		guardianModel:PivotTo(nextCF)
		guardianAnim:step(safeDt, workspace, Config.LanternLookTarget)

		guardianSaluteCooldown -= safeDt
		if guardianSaluteCooldown <= 0 then
			guardianSaluteCooldown = 4.5
			guardianAnim:triggerSalute()
		end
		updateBoardText()
	end
end)

print("[ShowcaseTemple] server ready")
