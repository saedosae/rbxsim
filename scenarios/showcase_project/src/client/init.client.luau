--!nonstrict
local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local Config = require(ReplicatedStorage.Shared.Config)
local Net = require(ReplicatedStorage.Shared.Net)
local ProceduralAnim = require(ReplicatedStorage.Shared.ProceduralAnim)
local RigBuilder = require(ReplicatedStorage.Shared.RigBuilder)

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")
local remotes = ReplicatedStorage:WaitForChild(Net.Folder)
local slashRemote = remotes:WaitForChild("PerformSlash") :: RemoteEvent
local saluteRemote = remotes:WaitForChild("TriggerSalute") :: RemoteEvent
local lightingRemote = remotes:WaitForChild("SetLightingPhase") :: RemoteEvent

local screen = Instance.new("ScreenGui")
screen.Name = "ShowcaseHud"
screen.ResetOnSpawn = false
screen.Parent = playerGui

local statusPill = Instance.new("Frame")
statusPill.Name = "StatusCard"
statusPill.Size = UDim2.fromOffset(244, 52)
statusPill.Position = UDim2.fromOffset(12, 10)
statusPill.BackgroundColor3 = Color3.fromRGB(18, 24, 34)
statusPill.BackgroundTransparency = 0.12
statusPill.Parent = screen

local pillCorner = Instance.new("UICorner")
pillCorner.CornerRadius = UDim.new(0, 8)
pillCorner.Parent = statusPill

local pillStroke = Instance.new("UIStroke")
pillStroke.Color = Color3.fromRGB(72, 96, 132)
pillStroke.Thickness = 1
pillStroke.Parent = statusPill

local statusTop = Instance.new("TextLabel")
statusTop.Name = "StatusHeader"
statusTop.Size = UDim2.new(1, -16, 0, 22)
statusTop.Position = UDim2.fromOffset(8, 4)
statusTop.BackgroundTransparency = 1
statusTop.Font = Enum.Font.GothamBold
statusTop.TextSize = 13
statusTop.TextXAlignment = Enum.TextXAlignment.Left
statusTop.TextColor3 = Color3.fromRGB(255, 214, 128)
statusTop.Text = "Sanctum | GoldenHour 17.2h"
statusTop.Parent = statusPill

local statusSub = Instance.new("TextLabel")
statusSub.Name = "StatusMetrics"
statusSub.Size = UDim2.new(1, -16, 0, 20)
statusSub.Position = UDim2.fromOffset(8, 27)
statusSub.BackgroundTransparency = 1
statusSub.Font = Enum.Font.Gotham
statusSub.TextSize = 12
statusSub.TextXAlignment = Enum.TextXAlignment.Left
statusSub.TextColor3 = Color3.fromRGB(186, 218, 246)
statusSub.Text = "Anim: Idle | Slope: 0.0d | Hits: 0"
statusSub.Parent = statusPill

local previewCard = Instance.new("Frame")
previewCard.Name = "RelicPreviewCard"
previewCard.AnchorPoint = Vector2.new(1, 0)
previewCard.Position = UDim2.new(1, -12, 0, 10)
previewCard.Size = UDim2.fromOffset(132, 136)
previewCard.BackgroundColor3 = Color3.fromRGB(18, 24, 34)
previewCard.BackgroundTransparency = 0.10
previewCard.Parent = screen

local previewCorner = Instance.new("UICorner")
previewCorner.CornerRadius = UDim.new(0, 8)
previewCorner.Parent = previewCard

local previewStroke = Instance.new("UIStroke")
previewStroke.Color = Color3.fromRGB(84, 198, 232)
previewStroke.Thickness = 1
previewStroke.Parent = previewCard

local vp = Instance.new("ViewportFrame")
vp.Name = "RelicViewport"
vp.Position = UDim2.fromOffset(6, 6)
vp.Size = UDim2.fromOffset(120, 102)
vp.BackgroundColor3 = Color3.fromRGB(12, 16, 24)
vp.BackgroundTransparency = 0.05
vp.Ambient = Color3.fromRGB(168, 178, 196)
vp.LightColor = Color3.fromRGB(255, 224, 168)
vp.LightDirection = Vector3.new(-1, -1, -1)
vp.Parent = previewCard

local vpCorner = Instance.new("UICorner")
vpCorner.CornerRadius = UDim.new(0, 6)
vpCorner.Parent = vp

local vpModel = Instance.new("Model")
vpModel.Name = "MiniSanctumRelic"
vpModel.Parent = vp

local vpBase = Instance.new("Part")
vpBase.Name = "MiniPedestalBase"
vpBase.Anchored = true
vpBase.Size = Vector3.new(2.8, 0.5, 2.8)
vpBase.CFrame = CFrame.new(0, -1.25, 0)
vpBase.Color = Color3.fromRGB(142, 148, 162)
vpBase.Material = Enum.Material.Slate
vpBase.Parent = vpModel

local vpCol = Instance.new("Part")
vpCol.Name = "MiniPedestalStem"
vpCol.Anchored = true
vpCol.Size = Vector3.new(1.4, 1.0, 1.4)
vpCol.CFrame = CFrame.new(0, -0.5, 0)
vpCol.Color = Color3.fromRGB(178, 166, 144)
vpCol.Material = Enum.Material.Slate
vpCol.Parent = vpModel

local vpGem = Instance.new("Part")
vpGem.Name = "MiniRelicCrystal"
vpGem.Anchored = true
vpGem.Size = Vector3.new(1.1, 1.7, 1.1)
vpGem.CFrame = CFrame.new(0, 1.05, 0)
vpGem.Color = Color3.fromRGB(96, 234, 255)
vpGem.Material = Enum.Material.Neon
vpGem.Parent = vpModel

local vpCrest = Instance.new("WedgePart")
vpCrest.Name = "MiniRelicCrest"
vpCrest.Anchored = true
vpCrest.Size = Vector3.new(0.46, 0.85, 0.55)
vpCrest.CFrame = vpGem.CFrame * CFrame.new(0, 0, -0.83)
vpCrest.Color = Color3.fromRGB(255, 206, 108)
vpCrest.Material = Enum.Material.Neon
vpCrest.Parent = vpModel

local vpCam = Instance.new("Camera")
vpCam.Name = "RelicCamera"
vpCam.FieldOfView = 46
vpCam.CFrame = CFrame.lookAt(Vector3.new(3.8, 2.3, 4.4), Vector3.new(0, 0.1, 0))
vpCam.Parent = vp
vp.CurrentCamera = vpCam

local vpCaption = Instance.new("TextLabel")
vpCaption.Name = "PreviewCaption"
vpCaption.Position = UDim2.fromOffset(6, 111)
vpCaption.Size = UDim2.fromOffset(120, 20)
vpCaption.BackgroundTransparency = 1
vpCaption.Font = Enum.Font.GothamMedium
vpCaption.TextSize = 12
vpCaption.TextColor3 = Color3.fromRGB(132, 232, 255)
vpCaption.Text = "Relic Preview"
vpCaption.Parent = previewCard

local actionBar = Instance.new("Frame")
actionBar.Name = "ActionBar"
actionBar.AnchorPoint = Vector2.new(0.5, 1)
actionBar.Position = UDim2.new(0.5, 0, 1, -10)
actionBar.Size = UDim2.fromOffset(364, 44)
actionBar.BackgroundTransparency = 1
actionBar.Parent = screen

local barLayout = Instance.new("UIListLayout")
barLayout.FillDirection = Enum.FillDirection.Horizontal
barLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
barLayout.VerticalAlignment = Enum.VerticalAlignment.Center
barLayout.Padding = UDim.new(0, 8)
barLayout.Parent = actionBar

local function makeActionBtn(name: string, label: string, bg: Color3, order: number): TextButton
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.LayoutOrder = order
	btn.Size = UDim2.fromOffset(114, 44)
	btn.BackgroundColor3 = bg
	btn.Font = Enum.Font.GothamBold
	btn.TextSize = 14
	btn.TextColor3 = Color3.fromRGB(248, 250, 255)
	btn.Text = label
	btn.Parent = actionBar
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 8)
	corner.Parent = btn
	return btn
end

local slashBtn = makeActionBtn("SlashButton", "Slash [F]", Color3.fromRGB(37, 99, 235), 1)
local saluteBtn = makeActionBtn("SaluteButton", "Salute [G]", Color3.fromRGB(16, 132, 118), 2)
local phaseBtn = makeActionBtn("PhaseButton", "Light [T]", Color3.fromRGB(142, 84, 38), 3)

local heroCtrl: any = nil
local strikesCount = 0

local function bindCharacter(char: Model)
	local _, trail, burst = RigBuilder.attachSword(char)
	heroCtrl = ProceduralAnim.newController(char, {
		trail = trail,
		burstEmitter = burst,
	})
end

if player.Character then
	bindCharacter(player.Character)
end
player.CharacterAdded:Connect(bindCharacter)

local function doSlash()
	if heroCtrl then
		heroCtrl:triggerSlash()
	end
	slashRemote:FireServer()
end

local function doSalute()
	if heroCtrl then
		heroCtrl:triggerSalute()
	end
	saluteRemote:FireServer()
end

local function doCycleLighting()
	lightingRemote:FireServer("Cycle")
end

slashBtn.Activated:Connect(doSlash)
saluteBtn.Activated:Connect(doSalute)
phaseBtn.Activated:Connect(doCycleLighting)

UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if processed then
		return
	end
	if input.KeyCode == Enum.KeyCode.F then
		doSlash()
	elseif input.KeyCode == Enum.KeyCode.G then
		doSalute()
	elseif input.KeyCode == Enum.KeyCode.T then
		doCycleLighting()
	end
end)

local function bindLeaderstats(ls: Instance)
	local s = ls:WaitForChild("Strikes") :: IntValue
	local function sync()
		strikesCount = s.Value
	end
	s.Changed:Connect(sync)
	sync()
end

local existingLs = player:FindFirstChild("leaderstats")
if existingLs then
	bindLeaderstats(existingLs)
end
player.ChildAdded:Connect(function(ch: Instance)
	if ch.Name == "leaderstats" then
		bindLeaderstats(ch)
	end
end)

_G.ShowcaseHero = {
	slash = doSlash,
	salute = doSalute,
	cycleLighting = doCycleLighting,
	getController = function()
		return heroCtrl
	end,
}

RunService.Stepped:Connect(function(_, dt: number)
	if heroCtrl and heroCtrl.rig and heroCtrl.rig.Parent then
		heroCtrl:step(dt, workspace, Config.LanternLookTarget)
	elseif player.Character then
		bindCharacter(player.Character)
	end
end)

RunService.RenderStepped:Connect(function(dt: number)
	if vpGem and vpGem.Parent then
		vpGem.CFrame = vpGem.CFrame * CFrame.Angles(0, dt * 0.9, 0)
		if vpCrest and vpCrest.Parent then
			vpCrest.CFrame = vpGem.CFrame * CFrame.new(0, 0, -0.83)
		end
	end
	local phase = tostring(Lighting:GetAttribute("LightingPhase") or "GoldenHour")
	statusTop.Text = string.format("Sanctum | %s %.1fh", phase, Lighting.ClockTime)
	local char = player.Character
	local animState = if char then tostring(char:GetAttribute("AnimState") or "Idle") else "Idle"
	local slope = if char then tonumber(char:GetAttribute("GroundSlopeDeg")) or 0 else 0
	statusSub.Text = string.format("Anim: %s | Slope: %.1fd | Hits: %d", animState, slope, strikesCount)
end)

print("[ShowcaseTemple] client ready")
