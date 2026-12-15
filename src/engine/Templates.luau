--!nonstrict
-- Templates: rapid playable Rojo project scaffolds (`basic`, `arena`, `tycoon`).
-- Every generated project uses src/shared/{Config,Net}.luau, passes luau-lsp analyze cleanly,
-- and passes rbxsim gate with 0 UI layout issues across desktop & mobile resolutions.
local fs = require("@lune/fs")
local serde = require("@lune/serde")

local Templates = {}

local ORDER = { "basic", "arena", "tycoon" }

local function normalizePath(p: string): string
	local s = string.gsub(p, "\\", "/")
	s = string.gsub(s, "/+$", "")
	return s
end

local function makeSyncPs1(servePort: number): string
	return string.format([[# Gate between VS Code and Studio: src/ reaches the folder Rojo serves only after it passes Luau analysis.
Set-Location $PSScriptRoot
$checked = "$env:USERPROFILE\.local\rojo-checked\$(Split-Path $PSScriptRoot -Leaf)"

$lsp = Get-ChildItem "$env:USERPROFILE\.vscode\extensions\johnnymorganz.luau-lsp-*\bin\server.exe" | Select-Object -Last 1
$defs = Get-ChildItem "$env:APPDATA\Code\User\globalStorage\johnnymorganz.luau-lsp\globalTypes*.d.luau" -ErrorAction SilentlyContinue | Select-Object -Last 1
if (-not $lsp -or -not $defs) {
    Write-Host "CHECK NOT RUN - Luau LSP is not ready. Open this folder in VS Code, trust it, open a .luau file, then retry."
    exit 1
}

rojo sourcemap default.project.json --include-non-scripts -o sourcemap.json
if ($LASTEXITCODE -eq 0) {
    & $lsp.FullName analyze --platform roblox --sourcemap sourcemap.json --definitions "@roblox=$($defs.FullName)" src
}
if ($LASTEXITCODE -ne 0) {
    Write-Host "CHECK FAILED - nothing sent to Studio."
    exit 1
}

robocopy src "$checked\src" /MIR /NJH /NJS /NDL /NP | Out-Null
if ($LASTEXITCODE -ge 8) {
    Write-Host "COPY FAILED - Studio may be out of date."
    exit 1
}
Copy-Item default.project.json $checked

if (-not (Get-NetTCPConnection -LocalPort %d -State Listen -ErrorAction SilentlyContinue)) {
    Start-Process rojo -ArgumentList 'serve', "`"$checked`"" -WindowStyle Minimized
}
Write-Host "CHECK PASSED - synced to Studio."
exit 0
]], servePort)
end

local function makeProjectJson(name: string, servePort: number): string
	return serde.encode("json", {
		name = name,
		servePort = servePort,
		tree = {
			["$className"] = "DataModel",
			ReplicatedStorage = {
				Shared = { ["$path"] = "src/shared" },
			},
			ServerScriptService = {
				Server = { ["$path"] = "src/server" },
			},
			StarterPlayer = {
				StarterPlayerScripts = {
					Client = { ["$path"] = "src/client" },
				},
			},
			Lighting = {
				["$properties"] = {
					ClockTime = 14,
					Brightness = 2,
					GlobalShadows = true,
				},
			},
			Workspace = {
				["$properties"] = {
					StreamingEnabled = false,
				},
			},
		},
	}, true) .. "\n"
end

local SHARED_GITIGNORE = [[sourcemap.json
_preview/
*.rbxlx
*.rbxl
]]

local BASIC_CONFIG = [[--!nonstrict
return {
	Title = "Proto Basic",
	TargetCount = 5,
	TargetRadius = 16,
	PointsPerHit = 10,
	FloorSize = Vector3.new(90, 2, 90),
	SpawnPosition = Vector3.new(0, 0.5, 16),
}
]]

local BASIC_NET = [[--!nonstrict
return {
	Folder = "Remotes",
	Events = { "PulseTarget", "ResetTargets" },
}
]]

local BASIC_SERVER = [[--!nonstrict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Config = require(ReplicatedStorage.Shared.Config)
local Net = require(ReplicatedStorage.Shared.Net)

local remotes = Instance.new("Folder")
remotes.Name = Net.Folder
local events: { [string]: RemoteEvent } = {}
for _, name in Net.Events do
	local ev = Instance.new("RemoteEvent")
	ev.Name = name
	ev.Parent = remotes
	events[name] = ev
end
remotes.Parent = ReplicatedStorage

local world = Instance.new("Folder")
world.Name = "World"
world.Parent = workspace

local floor = Instance.new("Part")
floor.Name = "Floor"
floor.Anchored = true
floor.Size = Config.FloorSize
floor.Position = Vector3.new(0, -1, 0)
floor.Color = Color3.fromRGB(68, 76, 88)
floor.Material = Enum.Material.SmoothPlastic
floor.Parent = world

local sp = Instance.new("SpawnLocation")
sp.Name = "Spawn"
sp.Anchored = true
sp.Size = Vector3.new(8, 1, 8)
sp.Position = Config.SpawnPosition
sp.Color = Color3.fromRGB(56, 152, 236)
sp.Parent = world

local targetsFolder = Instance.new("Folder")
targetsFolder.Name = "Targets"
targetsFolder.Parent = world

local targetList: { Part } = {}

local function awardScore(player: Player, amount: number)
	local ls = player:FindFirstChild("leaderstats")
	if not ls then
		return
	end
	local score = ls:FindFirstChild("Score")
	if score and score:IsA("IntValue") then
		score.Value += amount
	end
end

local function buildTargets()
	for _, old in targetList do
		old:Destroy()
	end
	table.clear(targetList)
	for i = 1, Config.TargetCount do
		local ang = (i - 1) / Config.TargetCount * math.pi - math.pi * 0.5
		local part = Instance.new("Part")
		part.Name = "Target_" .. tostring(i)
		part.Anchored = true
		part.Size = Vector3.new(3.5, 6, 3.5)
		part.Position = Vector3.new(math.sin(ang) * Config.TargetRadius, 3, -math.cos(ang) * Config.TargetRadius + 2)
		part.Color = Color3.fromRGB(245, 178, 48)
		part.Material = Enum.Material.Neon
		part:SetAttribute("Hits", 0)
		local cd = Instance.new("ClickDetector")
		cd.MaxActivationDistance = 64
		cd.MouseClick:Connect(function(player: Player)
			local hits = ((part:GetAttribute("Hits") :: any) or 0) + 1
			part:SetAttribute("Hits", hits)
			part.Color = if hits % 2 == 1 then Color3.fromRGB(52, 211, 153) else Color3.fromRGB(245, 178, 48)
			awardScore(player, Config.PointsPerHit)
		end)
		cd.Parent = part
		part.Parent = targetsFolder
		table.insert(targetList, part)
	end
end

buildTargets()

events.PulseTarget.OnServerEvent:Connect(function(player: Player)
	local t = targetList[1]
	if t then
		local hits = ((t:GetAttribute("Hits") :: any) or 0) + 1
		t:SetAttribute("Hits", hits)
		t.Color = if hits % 2 == 1 then Color3.fromRGB(52, 211, 153) else Color3.fromRGB(245, 178, 48)
	end
	awardScore(player, Config.PointsPerHit)
end)

events.ResetTargets.OnServerEvent:Connect(function(player: Player)
	local ls = player:FindFirstChild("leaderstats")
	local score = if ls then ls:FindFirstChild("Score") else nil
	if score and score:IsA("IntValue") then
		score.Value = 0
	end
	buildTargets()
end)

local function onPlayerAdded(player: Player)
	local ls = Instance.new("Folder")
	ls.Name = "leaderstats"
	local score = Instance.new("IntValue")
	score.Name = "Score"
	score.Value = 0
	score.Parent = ls
	ls.Parent = player
end

Players.PlayerAdded:Connect(onPlayerAdded)
for _, p in Players:GetPlayers() do
	onPlayerAdded(p)
end

print("[Proto:Basic] server ready")
]]

local BASIC_CLIENT = [[--!nonstrict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Net = require(ReplicatedStorage.Shared.Net)
local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")
local remotes = ReplicatedStorage:WaitForChild(Net.Folder)
local pulseRemote = remotes:WaitForChild("PulseTarget") :: RemoteEvent
local resetRemote = remotes:WaitForChild("ResetTargets") :: RemoteEvent

local screen = Instance.new("ScreenGui")
screen.Name = "ProtoHud"
screen.ResetOnSpawn = false
screen.Parent = playerGui

local banner = Instance.new("TextLabel")
banner.Name = "ScoreBanner"
banner.Size = UDim2.fromOffset(240, 42)
banner.Position = UDim2.new(0.5, -120, 0, 10)
banner.BackgroundColor3 = Color3.fromRGB(20, 26, 38)
banner.BackgroundTransparency = 0.1
banner.TextColor3 = Color3.fromRGB(242, 245, 250)
banner.TextScaled = true
banner.Text = "Score: 0"
banner.Parent = screen

local bar = Instance.new("Frame")
bar.Name = "ActionBar"
bar.AnchorPoint = Vector2.new(0.5, 1)
bar.Position = UDim2.new(0.5, 0, 1, -16)
bar.Size = UDim2.fromOffset(330, 44)
bar.BackgroundTransparency = 1
bar.Parent = screen

local layout = Instance.new("UIListLayout")
layout.FillDirection = Enum.FillDirection.Horizontal
layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
layout.VerticalAlignment = Enum.VerticalAlignment.Center
layout.Padding = UDim.new(0, 10)
layout.Parent = bar

local function makeBtn(name: string, label: string, color: Color3): TextButton
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.Size = UDim2.fromOffset(150, 40)
	btn.BackgroundColor3 = color
	btn.TextColor3 = Color3.fromRGB(255, 255, 255)
	btn.TextSize = 16
	btn.Text = label
	btn.Parent = bar
	return btn
end

local pulseBtn = makeBtn("PulseButton", "Pulse (+10) [E]", Color3.fromRGB(37, 99, 235))
local resetBtn = makeBtn("ResetButton", "Reset [R]", Color3.fromRGB(71, 85, 105))

pulseBtn.Activated:Connect(function()
	pulseRemote:FireServer()
end)
resetBtn.Activated:Connect(function()
	resetRemote:FireServer()
end)

UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if processed then
		return
	end
	if input.KeyCode == Enum.KeyCode.E then
		pulseRemote:FireServer()
	elseif input.KeyCode == Enum.KeyCode.R then
		resetRemote:FireServer()
	end
end)

local function bindScore(ls: Instance)
	local score = ls:WaitForChild("Score") :: IntValue
	local function update()
		banner.Text = "Score: " .. tostring(score.Value)
	end
	score.Changed:Connect(update)
	update()
end

local existing = player:FindFirstChild("leaderstats")
if existing then
	bindScore(existing)
end
player.ChildAdded:Connect(function(child: Instance)
	if child.Name == "leaderstats" then
		bindScore(child)
	end
end)

print("[Proto:Basic] client ready")
]]

local ARENA_CONFIG = [[--!nonstrict
return {
	Title = "Proto Arena",
	ArenaHalf = 42,
	DummyCount = 3,
	DummyMaxHealth = 100,
	AttackDamage = 35,
	SpawnPosition = Vector3.new(0, 0.5, 24),
}
]]

local ARENA_NET = [[--!nonstrict
return {
	Folder = "Remotes",
	Events = { "StrikeNearest", "ResetWave" },
}
]]

local ARENA_SERVER = [[--!nonstrict
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Config = require(ReplicatedStorage.Shared.Config)
local Net = require(ReplicatedStorage.Shared.Net)

local remotes = Instance.new("Folder")
remotes.Name = Net.Folder
local events: { [string]: RemoteEvent } = {}
for _, name in Net.Events do
	local ev = Instance.new("RemoteEvent")
	ev.Name = name
	ev.Parent = remotes
	events[name] = ev
end
remotes.Parent = ReplicatedStorage

local arena = Instance.new("Folder")
arena.Name = "Arena"
arena.Parent = workspace

local half = Config.ArenaHalf
local floor = Instance.new("Part")
floor.Name = "ArenaFloor"
floor.Anchored = true
floor.Size = Vector3.new(half * 2, 2, half * 2)
floor.Position = Vector3.new(0, -1, 0)
floor.Color = Color3.fromRGB(214, 198, 152)
floor.Material = Enum.Material.Sand
floor.Parent = arena

local divider = Instance.new("Part")
divider.Name = "CenterDivider"
divider.Anchored = true
divider.Size = Vector3.new(half * 2 - 4, 0.2, 1.2)
divider.Position = Vector3.new(0, 0.1, 0)
divider.Color = Color3.fromRGB(185, 56, 56)
divider.Parent = arena

local walls = {
	{ "NorthWall", Vector3.new(half * 2 + 4, 12, 3), Vector3.new(0, 5, -half) },
	{ "SouthWall", Vector3.new(half * 2 + 4, 12, 3), Vector3.new(0, 5, half) },
	{ "WestWall", Vector3.new(3, 12, half * 2), Vector3.new(-half, 5, 0) },
	{ "EastWall", Vector3.new(3, 12, half * 2), Vector3.new(half, 5, 0) },
}
for _, spec in walls do
	local w = Instance.new("Part")
	w.Name = spec[1]
	w.Anchored = true
	w.Size = spec[2]
	w.Position = spec[3]
	w.Color = Color3.fromRGB(168, 149, 118)
	w.Material = Enum.Material.Brick
	w.Parent = arena
end

local sp = Instance.new("SpawnLocation")
sp.Name = "ArenaSpawn"
sp.Anchored = true
sp.Size = Vector3.new(8, 1, 8)
sp.Position = Config.SpawnPosition
sp.Color = Color3.fromRGB(59, 130, 246)
sp.Parent = arena

local dummiesFolder = Instance.new("Folder")
dummiesFolder.Name = "Dummies"
dummiesFolder.Parent = arena

local wave = 1
local dummies: { Model } = {}

local function syncStats()
	local alive = 0
	for _, m in dummies do
		local hum = m:FindFirstChildOfClass("Humanoid")
		if hum and hum.Health > 0 then
			alive += 1
		end
	end
	workspace:SetAttribute("Wave", wave)
	workspace:SetAttribute("TargetsAlive", alive)
end

local function spawnWave()
	for _, m in dummies do
		m:Destroy()
	end
	table.clear(dummies)
	for i = 1, Config.DummyCount do
		local x = (i - (Config.DummyCount + 1) * 0.5) * 12
		local model = Instance.new("Model")
		model.Name = "EnemyDummy_" .. tostring(i)

		local body = Instance.new("Part")
		body.Name = "HumanoidRootPart"
		body.Anchored = true
		body.Size = Vector3.new(2.4, 3.2, 1.4)
		body.Position = Vector3.new(x, 2.2, -14)
		body.Color = Color3.fromRGB(220, 68, 68)
		body.Parent = model

		local head = Instance.new("Part")
		head.Name = "Head"
		head.Anchored = true
		head.Size = Vector3.new(1.5, 1.5, 1.5)
		head.Position = Vector3.new(x, 4.6, -14)
		head.Color = Color3.fromRGB(242, 206, 172)
		head.Parent = model

		local hum = Instance.new("Humanoid")
		hum.MaxHealth = Config.DummyMaxHealth
		hum.Health = Config.DummyMaxHealth
		hum.Parent = model

		model.PrimaryPart = body
		model.Parent = dummiesFolder
		table.insert(dummies, model)
	end
	syncStats()
end

spawnWave()

events.StrikeNearest.OnServerEvent:Connect(function()
	for _, m in dummies do
		local hum = m:FindFirstChildOfClass("Humanoid")
		if hum and hum.Health > 0 then
			hum:TakeDamage(Config.AttackDamage)
			local root = m.PrimaryPart
			if root then
				root.Color = if hum.Health <= 0 then Color3.fromRGB(100, 116, 139) else Color3.fromRGB(248, 113, 113)
			end
			break
		end
	end
	syncStats()
end)

events.ResetWave.OnServerEvent:Connect(function()
	wave += 1
	spawnWave()
end)

print("[Proto:Arena] server ready")
]]

local ARENA_CLIENT = [[--!nonstrict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Net = require(ReplicatedStorage.Shared.Net)
local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")
local remotes = ReplicatedStorage:WaitForChild(Net.Folder)
local strikeRemote = remotes:WaitForChild("StrikeNearest") :: RemoteEvent
local resetRemote = remotes:WaitForChild("ResetWave") :: RemoteEvent

local screen = Instance.new("ScreenGui")
screen.Name = "ArenaHud"
screen.ResetOnSpawn = false
screen.Parent = playerGui

local banner = Instance.new("TextLabel")
banner.Name = "WaveBanner"
banner.Size = UDim2.fromOffset(260, 40)
banner.Position = UDim2.new(0.5, -130, 0, 10)
banner.BackgroundColor3 = Color3.fromRGB(30, 22, 24)
banner.BackgroundTransparency = 0.1
banner.TextColor3 = Color3.fromRGB(248, 250, 252)
banner.TextScaled = true
banner.Text = "Wave 1 | Targets: 3"
banner.Parent = screen

local bar = Instance.new("Frame")
bar.Name = "ArenaActions"
bar.AnchorPoint = Vector2.new(0.5, 1)
bar.Position = UDim2.new(0.5, 0, 1, -16)
bar.Size = UDim2.fromOffset(330, 44)
bar.BackgroundTransparency = 1
bar.Parent = screen

local layout = Instance.new("UIListLayout")
layout.FillDirection = Enum.FillDirection.Horizontal
layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
layout.VerticalAlignment = Enum.VerticalAlignment.Center
layout.Padding = UDim.new(0, 10)
layout.Parent = bar

local function makeBtn(name: string, label: string, color: Color3): TextButton
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.Size = UDim2.fromOffset(150, 40)
	btn.BackgroundColor3 = color
	btn.TextColor3 = Color3.fromRGB(255, 255, 255)
	btn.TextSize = 15
	btn.Text = label
	btn.Parent = bar
	return btn
end

local strikeBtn = makeBtn("StrikeButton", "Strike [F]", Color3.fromRGB(220, 38, 38))
local resetBtn = makeBtn("ResetWaveButton", "Next Wave [R]", Color3.fromRGB(71, 85, 105))

strikeBtn.Activated:Connect(function()
	strikeRemote:FireServer()
end)
resetBtn.Activated:Connect(function()
	resetRemote:FireServer()
end)

UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if processed then
		return
	end
	if input.KeyCode == Enum.KeyCode.F then
		strikeRemote:FireServer()
	elseif input.KeyCode == Enum.KeyCode.R then
		resetRemote:FireServer()
	end
end)

local function refreshBanner()
	local wave = (workspace:GetAttribute("Wave") :: any) or 1
	local alive = (workspace:GetAttribute("TargetsAlive") :: any) or 0
	banner.Text = string.format("Wave %d | Targets: %d", wave, alive)
end

workspace:GetAttributeChangedSignal("Wave"):Connect(refreshBanner)
workspace:GetAttributeChangedSignal("TargetsAlive"):Connect(refreshBanner)
refreshBanner()

print("[Proto:Arena] client ready")
]]

local TYCOON_CONFIG = [[--!nonstrict
return {
	Title = "Proto Tycoon",
	StoreName = "ProtoTycoonV1",
	TickInterval = 1.0,
	BaseIncome = 5,
	UpgradeCost = 25,
	IncomePerLevel = 5,
	SpawnPosition = Vector3.new(0, 0.5, 18),
}
]]

local TYCOON_NET = [[--!nonstrict
return {
	Folder = "Remotes",
	Events = { "CollectIncome", "BuyUpgrade" },
}
]]

local TYCOON_SERVER = [[--!nonstrict
local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Config = require(ReplicatedStorage.Shared.Config)
local Net = require(ReplicatedStorage.Shared.Net)

local remotes = Instance.new("Folder")
remotes.Name = Net.Folder
local events: { [string]: RemoteEvent } = {}
for _, name in Net.Events do
	local ev = Instance.new("RemoteEvent")
	ev.Name = name
	ev.Parent = remotes
	events[name] = ev
end
remotes.Parent = ReplicatedStorage

local okStore, store = pcall(function()
	return DataStoreService:GetDataStore(Config.StoreName)
end)

local plot = Instance.new("Folder")
plot.Name = "Plot"
plot.Parent = workspace

local floor = Instance.new("Part")
floor.Name = "PlotBase"
floor.Anchored = true
floor.Size = Vector3.new(80, 2, 80)
floor.Position = Vector3.new(0, -1, 0)
floor.Color = Color3.fromRGB(78, 128, 78)
floor.Material = Enum.Material.Grass
floor.Parent = plot

local pad = Instance.new("Part")
pad.Name = "WorkshopPad"
pad.Anchored = true
pad.Size = Vector3.new(36, 0.6, 32)
pad.Position = Vector3.new(0, 0.3, -4)
pad.Color = Color3.fromRGB(160, 166, 174)
pad.Material = Enum.Material.Concrete
pad.Parent = plot

local dropper = Instance.new("Part")
dropper.Name = "DropperMachine"
dropper.Anchored = true
dropper.Size = Vector3.new(6, 7, 6)
dropper.Position = Vector3.new(-10, 3.8, -8)
dropper.Color = Color3.fromRGB(59, 130, 246)
dropper.Parent = plot

local collector = Instance.new("Part")
collector.Name = "CollectorPad"
collector.Anchored = true
collector.Size = Vector3.new(6, 1, 6)
collector.Position = Vector3.new(10, 0.8, -8)
collector.Color = Color3.fromRGB(34, 197, 94)
collector.Material = Enum.Material.Neon
collector.Parent = plot

local sp = Instance.new("SpawnLocation")
sp.Name = "PlotSpawn"
sp.Anchored = true
sp.Size = Vector3.new(8, 1, 8)
sp.Position = Config.SpawnPosition
sp.Color = Color3.fromRGB(56, 152, 236)
sp.Parent = plot

local function getLeaderstat(player: Player, name: string): IntValue?
	local ls = player:FindFirstChild("leaderstats")
	if not ls then
		return nil
	end
	local val = ls:FindFirstChild(name)
	if val and val:IsA("IntValue") then
		return val
	end
	return nil
end

local function onPlayerAdded(player: Player)
	local ls = Instance.new("Folder")
	ls.Name = "leaderstats"
	local cash = Instance.new("IntValue")
	cash.Name = "Cash"
	cash.Value = 0
	cash.Parent = ls
	local level = Instance.new("IntValue")
	level.Name = "Level"
	level.Value = 1
	level.Parent = ls
	ls.Parent = player

	if okStore and store then
		local okRead, saved = pcall(function()
			return store:GetAsync("u_" .. tostring(player.UserId))
		end)
		if okRead and type(saved) == "table" then
			if type(saved.cash) == "number" then
				cash.Value = saved.cash
			end
			if type(saved.level) == "number" then
				level.Value = saved.level
			end
		end
	end
end

Players.PlayerAdded:Connect(onPlayerAdded)
for _, p in Players:GetPlayers() do
	onPlayerAdded(p)
end

events.CollectIncome.OnServerEvent:Connect(function(player: Player)
	local cash = getLeaderstat(player, "Cash")
	local level = getLeaderstat(player, "Level")
	if cash and level then
		cash.Value += Config.BaseIncome + (level.Value - 1) * Config.IncomePerLevel
	end
end)

events.BuyUpgrade.OnServerEvent:Connect(function(player: Player)
	local cash = getLeaderstat(player, "Cash")
	local level = getLeaderstat(player, "Level")
	if cash and level then
		local cost = Config.UpgradeCost * level.Value
		if cash.Value >= cost then
			cash.Value -= cost
			level.Value += 1
			dropper.Size = Vector3.new(6, 6 + level.Value, 6)
		end
	end
end)

local elapsed = 0
RunService.Heartbeat:Connect(function(dt: number)
	elapsed += dt
	if elapsed < Config.TickInterval then
		return
	end
	elapsed -= Config.TickInterval
	for _, player in Players:GetPlayers() do
		local cash = getLeaderstat(player, "Cash")
		local level = getLeaderstat(player, "Level")
		if cash and level then
			cash.Value += Config.BaseIncome + (level.Value - 1) * Config.IncomePerLevel
		end
	end
end)

print("[Proto:Tycoon] server ready")
]]

local TYCOON_CLIENT = [[--!nonstrict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Config = require(ReplicatedStorage.Shared.Config)
local Net = require(ReplicatedStorage.Shared.Net)
local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")
local remotes = ReplicatedStorage:WaitForChild(Net.Folder)
local collectRemote = remotes:WaitForChild("CollectIncome") :: RemoteEvent
local buyRemote = remotes:WaitForChild("BuyUpgrade") :: RemoteEvent

local screen = Instance.new("ScreenGui")
screen.Name = "TycoonHud"
screen.ResetOnSpawn = false
screen.Parent = playerGui

local banner = Instance.new("TextLabel")
banner.Name = "CashBanner"
banner.Size = UDim2.fromOffset(260, 40)
banner.Position = UDim2.new(0.5, -130, 0, 10)
banner.BackgroundColor3 = Color3.fromRGB(16, 40, 28)
banner.BackgroundTransparency = 0.1
banner.TextColor3 = Color3.fromRGB(240, 253, 244)
banner.TextScaled = true
banner.Text = "$0 | Dropper Lv.1"
banner.Parent = screen

local bar = Instance.new("Frame")
bar.Name = "TycoonActions"
bar.AnchorPoint = Vector2.new(0.5, 1)
bar.Position = UDim2.new(0.5, 0, 1, -16)
bar.Size = UDim2.fromOffset(340, 44)
bar.BackgroundTransparency = 1
bar.Parent = screen

local layout = Instance.new("UIListLayout")
layout.FillDirection = Enum.FillDirection.Horizontal
layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
layout.VerticalAlignment = Enum.VerticalAlignment.Center
layout.Padding = UDim.new(0, 10)
layout.Parent = bar

local function makeBtn(name: string, label: string, color: Color3): TextButton
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.Size = UDim2.fromOffset(156, 40)
	btn.BackgroundColor3 = color
	btn.TextColor3 = Color3.fromRGB(255, 255, 255)
	btn.TextSize = 15
	btn.Text = label
	btn.Parent = bar
	return btn
end

local collectBtn = makeBtn("CollectButton", "Collect [E]", Color3.fromRGB(22, 163, 74))
local buyBtn = makeBtn("BuyButton", "Upgrade ($25) [U]", Color3.fromRGB(37, 99, 235))

collectBtn.Activated:Connect(function()
	collectRemote:FireServer()
end)
buyBtn.Activated:Connect(function()
	buyRemote:FireServer()
end)

UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if processed then
		return
	end
	if input.KeyCode == Enum.KeyCode.E then
		collectRemote:FireServer()
	elseif input.KeyCode == Enum.KeyCode.U then
		buyRemote:FireServer()
	end
end)

local function bindStats(ls: Instance)
	local cash = ls:WaitForChild("Cash") :: IntValue
	local level = ls:WaitForChild("Level") :: IntValue
	local function update()
		banner.Text = string.format("$%d | Dropper Lv.%d", cash.Value, level.Value)
		buyBtn.Text = string.format("Upgrade ($%d) [U]", Config.UpgradeCost * level.Value)
	end
	cash.Changed:Connect(update)
	level.Changed:Connect(update)
	update()
end

local existing = player:FindFirstChild("leaderstats")
if existing then
	bindStats(existing)
end
player.ChildAdded:Connect(function(child: Instance)
	if child.Name == "leaderstats" then
		bindStats(child)
	end
end)

print("[Proto:Tycoon] client ready")
]]

local SETS = {
	basic = { Config = BASIC_CONFIG, Net = BASIC_NET, Server = BASIC_SERVER, Client = BASIC_CLIENT },
	arena = { Config = ARENA_CONFIG, Net = ARENA_NET, Server = ARENA_SERVER, Client = ARENA_CLIENT },
	tycoon = { Config = TYCOON_CONFIG, Net = TYCOON_NET, Server = TYCOON_SERVER, Client = TYCOON_CLIENT },
}

function Templates.list(): { string }
	return table.clone(ORDER)
end

function Templates.scaffold(targetDir: string, opts: any?)
	opts = opts or {}
	local templateName = string.lower(tostring(opts.template or "basic"))
	local spec = SETS[templateName]
	assert(spec ~= nil, "Unknown template '" .. templateName .. "' (available: " .. table.concat(ORDER, ", ") .. ")")

	local dir = normalizePath(targetDir)
	assert(dir ~= "", "Target directory cannot be empty")

	local name = opts.name or string.match(dir, "([^/]+)$") or "ProtoGame"
	local port = math.floor(tonumber(opts.port) or 34876)

	local files = {
		["default.project.json"] = makeProjectJson(name, port),
		["sync.ps1"] = makeSyncPs1(port),
		[".gitignore"] = SHARED_GITIGNORE,
		["src/shared/Config.luau"] = spec.Config,
		["src/shared/Net.luau"] = spec.Net,
		["src/server/init.server.luau"] = spec.Server,
		["src/client/init.client.luau"] = spec.Client,
	}

	-- Refuse to touch an existing project (a real game's src/ must never be clobbered by a stray `proto`).
	if not opts.force then
		local existing = {}
		for rel in files do
			if fs.isFile(dir .. "/" .. rel) then
				table.insert(existing, dir .. "/" .. rel)
			end
		end
		if fs.isDir(dir .. "/src") and #fs.readDir(dir .. "/src") > 0 then
			table.insert(existing, dir .. "/src (non-empty)")
		end
		if #existing > 0 then
			table.sort(existing)
			error("refusing to scaffold over existing files: " .. table.concat(existing, ", ") .. " (pass --force to overwrite)")
		end
	end

	for _, sub in { "", "/src", "/src/shared", "/src/server", "/src/client" } do
		if not fs.isDir(dir .. sub) then
			fs.writeDir(dir .. sub)
		end
	end

	local written = {}
	for rel, content in files do
		fs.writeFile(dir .. "/" .. rel, content)
		table.insert(written, rel)
	end
	table.sort(written)
	return {
		dir = dir,
		name = name,
		template = templateName,
		port = port,
		files = written,
	}
end

return Templates
