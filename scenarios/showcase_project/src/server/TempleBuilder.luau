--!nonstrict
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Config = require(ReplicatedStorage.Shared.Config)
local MeshHook = require(ReplicatedStorage.Shared.MeshHook)

local TempleBuilder = {}

local function makePart(parent: Instance, name: string, size: Vector3, cf: CFrame, color: Color3, material: Enum.Material): Part
	local p = Instance.new("Part")
	p.Name = name
	p.Anchored = true
	p.CanCollide = true
	p.Size = size
	p.CFrame = cf
	p.Color = color
	p.Material = material
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	p.Parent = parent
	return p
end

function TempleBuilder.build(rootParent: Instance)
	local temple = Instance.new("Folder")
	temple.Name = "TempleCourtyard"
	temple.Parent = rootParent

	local stoneDark = Color3.fromRGB(74, 80, 92)
	local stoneMid = Color3.fromRGB(108, 115, 128)
	local stoneLight = Color3.fromRGB(146, 152, 164)
	local stoneTrim = Color3.fromRGB(178, 166, 144)
	local bronze = Color3.fromRGB(132, 98, 62)
	local warmGlow = Color3.fromRGB(255, 192, 98)
	local cyanGlow = Color3.fromRGB(92, 232, 255)

	makePart(temple, "CourtyardFloor", Vector3.new(84, 2, 84), CFrame.new(0, -1, 0), stoneDark, Enum.Material.Cobblestone)

	local walls = Instance.new("Folder")
	walls.Name = "PerimeterWalls"
	walls.Parent = temple
	makePart(walls, "WallNorth", Vector3.new(84, 3.5, 2), CFrame.new(0, 1.75, -41), stoneMid, Enum.Material.Brick)
	makePart(walls, "WallSouth", Vector3.new(84, 3.5, 2), CFrame.new(0, 1.75, 41), stoneMid, Enum.Material.Brick)
	makePart(walls, "WallWest", Vector3.new(2, 3.5, 80), CFrame.new(-41, 1.75, 0), stoneMid, Enum.Material.Brick)
	makePart(walls, "WallEast", Vector3.new(2, 3.5, 80), CFrame.new(41, 1.75, 0), stoneMid, Enum.Material.Brick)

	local spawn = Instance.new("SpawnLocation")
	spawn.Name = "CourtyardSpawn"
	spawn.Anchored = true
	spawn.CanCollide = true
	spawn.Neutral = true
	spawn.Size = Vector3.new(8, 0.5, 8)
	spawn.CFrame = CFrame.new(Config.SpawnPosition)
	spawn.Color = stoneTrim
	spawn.Material = Enum.Material.Slate
	spawn.TopSurface = Enum.SurfaceType.Smooth
	spawn.BottomSurface = Enum.SurfaceType.Smooth
	spawn.Parent = temple

	makePart(temple, "SanctumTerrace", Vector3.new(36, 3, 22), CFrame.new(0, 1.5, -17), stoneMid, Enum.Material.Slate)

	local stairsFolder = Instance.new("Folder")
	stairsFolder.Name = "SteppedStairs"
	stairsFolder.Parent = temple
	local stepCount = 5
	local treadDepth = 2.2
	for i = 1, stepCount do
		local h = i * 0.5
		local zBack = -6 + (stepCount - i) * treadDepth
		local zCenter = zBack + treadDepth * 0.5
		makePart(
			stairsFolder,
			"StairStep_" .. tostring(i),
			Vector3.new(10, h, treadDepth),
			CFrame.new(-8, h * 0.5, zCenter),
			stoneLight,
			Enum.Material.Slate
		)
	end

	local rampHeight = 3.0
	local rampAngleRad = math.rad(15)
	local rampLength = rampHeight / math.tan(rampAngleRad)
	local ramp = Instance.new("WedgePart")
	ramp.Name = "TempleRamp15Deg"
	ramp.Anchored = true
	ramp.CanCollide = true
	ramp.Size = Vector3.new(10, rampHeight, rampLength)
	ramp.CFrame = CFrame.new(8, rampHeight * 0.5, -6 + rampLength * 0.5) * CFrame.Angles(0, math.pi, 0)
	ramp.Color = stoneTrim
	ramp.Material = Enum.Material.Slate
	ramp.TopSurface = Enum.SurfaceType.Smooth
	ramp.BottomSurface = Enum.SurfaceType.Smooth
	ramp:SetAttribute("SlopeDegrees", 15)
	ramp.Parent = temple

	local archFolder = Instance.new("Folder")
	archFolder.Name = "EntryArchway"
	archFolder.Parent = temple
	makePart(archFolder, "ArchPierLeft", Vector3.new(3, 11, 3), CFrame.new(-7.5, 5.5, 10), stoneLight, Enum.Material.Slate)
	makePart(archFolder, "ArchPierRight", Vector3.new(3, 11, 3), CFrame.new(7.5, 5.5, 10), stoneLight, Enum.Material.Slate)
	local archLintel = makePart(archFolder, "ArchLintel", Vector3.new(18, 2.2, 3.4), CFrame.new(0, 12.1, 10), stoneTrim, Enum.Material.Slate)
	makePart(archFolder, "ArchKeystone", Vector3.new(4, 1.4, 3.8), CFrame.new(0, 13.9, 10), bronze, Enum.Material.Slate)

	local archSurfaceLight = Instance.new("SurfaceLight")
	archSurfaceLight.Name = "ArchUnderLight"
	archSurfaceLight.Face = Enum.NormalId.Bottom
	archSurfaceLight.Color = Color3.fromRGB(255, 214, 156)
	archSurfaceLight.Brightness = 2.6
	archSurfaceLight.Range = 18
	archSurfaceLight.Angle = 110
	archSurfaceLight.Shadows = true
	archSurfaceLight.Parent = archLintel

	local pillarsFolder = Instance.new("Folder")
	pillarsFolder.Name = "SanctumPillars"
	pillarsFolder.Parent = temple
	local pillarCoords = {
		{ name = "NW", x = -15, z = -25, inwardX = 1, spot = false },
		{ name = "NE", x = 15, z = -25, inwardX = -1, spot = false },
		{ name = "SW", x = -15, z = -9, inwardX = 1, spot = true },
		{ name = "SE", x = 15, z = -9, inwardX = -1, spot = true },
	}
	local pointLights = {}
	local spotLights = {}
	for _, info in pillarCoords do
		local pGroup = Instance.new("Folder")
		pGroup.Name = "Pillar_" .. info.name
		pGroup.Parent = pillarsFolder
		makePart(pGroup, "Plinth_" .. info.name, Vector3.new(3.6, 1.0, 3.6), CFrame.new(info.x, 3.5, info.z), stoneTrim, Enum.Material.Slate)
		makePart(pGroup, "Shaft_" .. info.name, Vector3.new(2.6, 10.0, 2.6), CFrame.new(info.x, 9.0, info.z), stoneLight, Enum.Material.Slate)
		makePart(pGroup, "Capital_" .. info.name, Vector3.new(3.6, 1.0, 3.6), CFrame.new(info.x, 14.5, info.z), stoneTrim, Enum.Material.Slate)

		local armX = info.x + info.inwardX * 1.7
		makePart(pGroup, "LanternBracket_" .. info.name, Vector3.new(0.8, 0.4, 0.4), CFrame.new(armX, 9.4, info.z), bronze, Enum.Material.Metal)
		local lampX = info.x + info.inwardX * 1.9
		local lanternBulb = makePart(pGroup, "WallLantern_" .. info.name, Vector3.new(0.7, 1.0, 0.7), CFrame.new(lampX, 8.7, info.z), warmGlow, Enum.Material.Neon)
		local pl = Instance.new("PointLight")
		pl.Name = "LanternPointLight"
		pl.Color = Color3.fromRGB(255, 186, 92)
		pl.Brightness = 2.4
		pl.Range = 22
		pl.Shadows = true
		pl.Parent = lanternBulb
		table.insert(pointLights, pl)

		if info.spot then
			local armSpotX = info.x + info.inwardX * 1.75
			makePart(pGroup, "SpotBracket_" .. info.name, Vector3.new(0.9, 0.35, 0.35), CFrame.new(armSpotX, 13.0, info.z), bronze, Enum.Material.Metal)
			local spotPos = Vector3.new(info.x + info.inwardX * 2.8, 13.0, info.z)
			local spotHousing = makePart(
				pGroup,
				"SpotFixture_" .. info.name,
				Vector3.new(0.7, 0.7, 1.0),
				CFrame.lookAt(spotPos, Vector3.new(0, 8.5, -16)),
				bronze,
				Enum.Material.Metal
			)
			local sl = Instance.new("SpotLight")
			sl.Name = "PedestalSpotLight"
			sl.Face = Enum.NormalId.Front
			sl.Color = Color3.fromRGB(140, 232, 255)
			sl.Brightness = 3.4
			sl.Range = 28
			sl.Angle = 44
			sl.Shadows = true
			sl.Parent = spotHousing
			table.insert(spotLights, sl)
		end
	end

	local pedestalFolder = Instance.new("Folder")
	pedestalFolder.Name = "CrystalPedestal"
	pedestalFolder.Parent = temple
	makePart(pedestalFolder, "PedestalBase", Vector3.new(5.6, 1.2, 5.6), CFrame.new(0, 3.6, -16), stoneTrim, Enum.Material.Slate)
	makePart(pedestalFolder, "PedestalColumn", Vector3.new(3.6, 2.2, 3.6), CFrame.new(0, 5.3, -16), stoneLight, Enum.Material.Slate)
	makePart(pedestalFolder, "PedestalRuneCollar", Vector3.new(4.2, 0.4, 4.2), CFrame.new(0, 6.6, -16), cyanGlow, Enum.Material.Neon)
	makePart(pedestalFolder, "PedestalCrystalStem", Vector3.new(0.9, 0.6, 0.9), CFrame.new(0, 7.1, -16), bronze, Enum.Material.Metal)

	local externalPath = tostring(workspace:GetAttribute("ExternalMeshPath") or Config.ExternalMeshPath or "")
	local crystalLantern = MeshHook.buildTempleLantern({
		externalPath = externalPath,
		size = Vector3.new(2.6, 3.8, 2.6),
		color = cyanGlow,
	})
	crystalLantern.CFrame = CFrame.new(0, 9.3, -16)
	crystalLantern.Parent = pedestalFolder

	local crystalLight = Instance.new("PointLight")
	crystalLight.Name = "CrystalCoreLight"
	crystalLight.Color = cyanGlow
	crystalLight.Brightness = 2.8
	crystalLight.Range = 24
	crystalLight.Parent = crystalLantern

	local steleFolder = Instance.new("Folder")
	steleFolder.Name = "StatusMonolith"
	steleFolder.Parent = temple
	makePart(steleFolder, "MonolithPlinth", Vector3.new(5.6, 0.8, 1.6), CFrame.new(-10.5, 3.4, -22), stoneTrim, Enum.Material.Slate)
	local boardPart = makePart(
		steleFolder,
		"StatusBoardSlab",
		Vector3.new(5.0, 3.6, 0.8),
		CFrame.new(-10.5, 5.6, -22) * CFrame.Angles(0, math.pi, 0),
		stoneDark,
		Enum.Material.Slate
	)

	local sgui = Instance.new("SurfaceGui")
	sgui.Name = "SanctumStatusGui"
	sgui.Face = Enum.NormalId.Front
	sgui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	sgui.CanvasSize = Vector2.new(500, 360)
	sgui.Parent = boardPart

	local bg = Instance.new("Frame")
	bg.Name = "BoardFrame"
	bg.Size = UDim2.fromScale(1, 1)
	bg.BackgroundColor3 = Color3.fromRGB(18, 24, 34)
	bg.BackgroundTransparency = 0.08
	bg.Parent = sgui

	local titleLbl = Instance.new("TextLabel")
	titleLbl.Name = "BoardTitle"
	titleLbl.Size = UDim2.new(1, -24, 0, 64)
	titleLbl.Position = UDim2.fromOffset(12, 16)
	titleLbl.BackgroundTransparency = 1
	titleLbl.TextColor3 = Color3.fromRGB(255, 214, 128)
	titleLbl.Font = Enum.Font.GothamBold
	titleLbl.TextSize = 36
	titleLbl.Text = "TEMPLE SANCTUM"
	titleLbl.Parent = bg

	local phaseLbl = Instance.new("TextLabel")
	phaseLbl.Name = "PhaseReadout"
	phaseLbl.Size = UDim2.new(1, -24, 0, 56)
	phaseLbl.Position = UDim2.fromOffset(12, 96)
	phaseLbl.BackgroundTransparency = 1
	phaseLbl.TextColor3 = Color3.fromRGB(122, 236, 255)
	phaseLbl.Font = Enum.Font.GothamMedium
	phaseLbl.TextSize = 28
	phaseLbl.Text = "PHASE: GOLDEN HOUR (17.2h)"
	phaseLbl.Parent = bg

	local stateLbl = Instance.new("TextLabel")
	stateLbl.Name = "StateReadout"
	stateLbl.Size = UDim2.new(1, -24, 0, 56)
	stateLbl.Position = UDim2.fromOffset(12, 168)
	stateLbl.BackgroundTransparency = 1
	stateLbl.TextColor3 = Color3.fromRGB(226, 234, 244)
	stateLbl.Font = Enum.Font.Gotham
	stateLbl.TextSize = 26
	stateLbl.Text = "GUARDIAN: PATROL | STRIKES: 0"
	stateLbl.Parent = bg

	local meshLbl = Instance.new("TextLabel")
	meshLbl.Name = "MeshReadout"
	meshLbl.Size = UDim2.new(1, -24, 0, 52)
	meshLbl.Position = UDim2.fromOffset(12, 240)
	meshLbl.BackgroundTransparency = 1
	meshLbl.TextColor3 = Color3.fromRGB(164, 214, 184)
	meshLbl.Font = Enum.Font.Gotham
	meshLbl.TextSize = 24
	meshLbl.Text = "RELIC: EDITABLEMESH (16 TRIS)"
	meshLbl.Parent = bg

	return {
		folder = temple,
		crystalLantern = crystalLantern,
		ramp = ramp,
		phaseLabel = phaseLbl,
		stateLabel = stateLbl,
		meshLabel = meshLbl,
		pointLights = pointLights,
		spotLights = spotLights,
		archSurfaceLight = archSurfaceLight,
	}
end

return TempleBuilder
