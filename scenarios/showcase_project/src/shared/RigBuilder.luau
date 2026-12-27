--!nonstrict
local RigBuilder = {}

local function makePart(parent: Instance, name: string, size: Vector3, cf: CFrame, color: Color3, anchored: boolean): Part
	local p = Instance.new("Part")
	p.Name = name
	p.Size = size
	p.CFrame = cf
	p.Color = color
	p.Material = Enum.Material.SmoothPlastic
	p.Anchored = anchored
	p.CanCollide = false
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	p.Parent = parent
	return p
end

local function makeMotor(parent: Instance, name: string, p0: BasePart, p1: BasePart, c0: CFrame, c1: CFrame): Motor6D
	local m = Instance.new("Motor6D")
	m.Name = name
	m.Part0 = p0
	m.Part1 = p1
	m.C0 = c0
	m.C1 = c1
	m.Parent = parent
	return m
end

function RigBuilder.buildR6(name: string, origin: CFrame, palette: { torso: Color3?, limbs: Color3?, head: Color3? }?): Model
	local pal = palette or {}
	local torsoCol = pal.torso or Color3.fromRGB(58, 92, 138)
	local limbCol = pal.limbs or Color3.fromRGB(168, 178, 192)
	local headCol = pal.head or Color3.fromRGB(232, 214, 184)

	local model = Instance.new("Model")
	model.Name = name

	local root = makePart(model, "HumanoidRootPart", Vector3.new(2, 2, 1), origin, torsoCol, true)
	root.Transparency = 1
	model.PrimaryPart = root

	local torso = makePart(model, "Torso", Vector3.new(2, 2, 1), origin, torsoCol, false)
	local head = makePart(model, "Head", Vector3.new(2, 1, 1), origin * CFrame.new(0, 1.5, 0), headCol, false)
	local leftArm = makePart(model, "Left Arm", Vector3.new(1, 2, 1), origin * CFrame.new(-1.5, 0, 0), limbCol, false)
	local rightArm = makePart(model, "Right Arm", Vector3.new(1, 2, 1), origin * CFrame.new(1.5, 0, 0), limbCol, false)
	local leftLeg = makePart(model, "Left Leg", Vector3.new(1, 2, 1), origin * CFrame.new(-0.5, -2, 0), limbCol, false)
	local rightLeg = makePart(model, "Right Leg", Vector3.new(1, 2, 1), origin * CFrame.new(0.5, -2, 0), limbCol, false)

	makeMotor(root, "RootJoint", root, torso, CFrame.identity, CFrame.identity)
	makeMotor(torso, "Neck", torso, head, CFrame.new(0, 1, 0), CFrame.new(0, -0.5, 0))
	makeMotor(torso, "Left Shoulder", torso, leftArm, CFrame.new(-1, 0.5, 0), CFrame.new(0.5, 0.5, 0))
	makeMotor(torso, "Right Shoulder", torso, rightArm, CFrame.new(1, 0.5, 0), CFrame.new(-0.5, 0.5, 0))
	makeMotor(torso, "Left Hip", torso, leftLeg, CFrame.new(-0.5, -1, 0), CFrame.new(0, 1, 0))
	makeMotor(torso, "Right Hip", torso, rightLeg, CFrame.new(0.5, -1, 0), CFrame.new(0, 1, 0))

	local hum = Instance.new("Humanoid")
	hum.RigType = Enum.HumanoidRigType.R6
	hum.RootPart = root
	hum.Parent = model
	local animator = Instance.new("Animator")
	animator.Parent = hum

	return model
end

function RigBuilder.buildR15(name: string, origin: CFrame, palette: { torso: Color3?, limbs: Color3?, head: Color3? }?): Model
	local pal = palette or {}
	local torsoCol = pal.torso or Color3.fromRGB(58, 92, 138)
	local limbCol = pal.limbs or Color3.fromRGB(168, 178, 192)
	local headCol = pal.head or Color3.fromRGB(232, 214, 184)

	local model = Instance.new("Model")
	model.Name = name

	local root = makePart(model, "HumanoidRootPart", Vector3.new(2, 2, 1), origin, torsoCol, true)
	root.Transparency = 1
	model.PrimaryPart = root

	local lowerTorso = makePart(model, "LowerTorso", Vector3.new(1.8, 0.8, 1), origin * CFrame.new(0, -0.6, 0), torsoCol, false)
	local upperTorso = makePart(model, "UpperTorso", Vector3.new(2, 1.2, 1), origin * CFrame.new(0, 0.4, 0), torsoCol, false)
	local head = makePart(model, "Head", Vector3.new(1.6, 1, 1), origin * CFrame.new(0, 1.5, 0), headCol, false)

	makeMotor(lowerTorso, "Root", root, lowerTorso, CFrame.new(0, -0.6, 0), CFrame.identity)
	makeMotor(upperTorso, "Waist", lowerTorso, upperTorso, CFrame.new(0, 0.4, 0), CFrame.new(0, -0.6, 0))
	makeMotor(head, "Neck", upperTorso, head, CFrame.new(0, 0.6, 0), CFrame.new(0, -0.5, 0))

	for _, sideInfo in { { prefix = "Left", sign = -1 }, { prefix = "Right", sign = 1 } } do
		local side = sideInfo.prefix
		local s = sideInfo.sign
		local uArm = makePart(model, side .. "UpperArm", Vector3.new(0.9, 1.0, 0.9), origin * CFrame.new(1.45 * s, 0.45, 0), limbCol, false)
		local lArm = makePart(model, side .. "LowerArm", Vector3.new(0.85, 0.9, 0.85), origin * CFrame.new(1.45 * s, -0.5, 0), limbCol, false)
		local hand = makePart(model, side .. "Hand", Vector3.new(0.85, 0.4, 0.85), origin * CFrame.new(1.45 * s, -1.15, 0), headCol, false)
		makeMotor(uArm, side .. "Shoulder", upperTorso, uArm, CFrame.new(1.0 * s, 0.45, 0), CFrame.new(-0.45 * s, 0.45, 0))
		makeMotor(lArm, side .. "Elbow", uArm, lArm, CFrame.new(0, -0.5, 0), CFrame.new(0, 0.45, 0))
		makeMotor(hand, side .. "Wrist", lArm, hand, CFrame.new(0, -0.45, 0), CFrame.new(0, 0.2, 0))

		local uLeg = makePart(model, side .. "UpperLeg", Vector3.new(0.95, 1.0, 0.95), origin * CFrame.new(0.5 * s, -1.5, 0), limbCol, false)
		local lLeg = makePart(model, side .. "LowerLeg", Vector3.new(0.9, 0.9, 0.9), origin * CFrame.new(0.5 * s, -2.45, 0), limbCol, false)
		local foot = makePart(model, side .. "Foot", Vector3.new(0.9, 0.3, 1.1), origin * CFrame.new(0.5 * s, -3.05, -0.05), limbCol, false)
		makeMotor(uLeg, side .. "Hip", lowerTorso, uLeg, CFrame.new(0.5 * s, -0.4, 0), CFrame.new(0, 0.5, 0))
		makeMotor(lLeg, side .. "Knee", uLeg, lLeg, CFrame.new(0, -0.5, 0), CFrame.new(0, 0.45, 0))
		makeMotor(foot, side .. "Ankle", lLeg, foot, CFrame.new(0, -0.45, 0), CFrame.new(0, 0.15, 0.05))
	end

	local hum = Instance.new("Humanoid")
	hum.RigType = Enum.HumanoidRigType.R15
	hum.RootPart = root
	hum.Parent = model
	local animator = Instance.new("Animator")
	animator.Parent = hum

	return model
end

function RigBuilder.buildRig(name: string, origin: CFrame, rigType: string?, palette: any?): Model
	if type(rigType) == "string" and string.upper(rigType) == "R15" then
		return RigBuilder.buildR15(name, origin, palette)
	end
	return RigBuilder.buildR6(name, origin, palette)
end

function RigBuilder.attachSword(rig: Model): (BasePart?, Trail?, ParticleEmitter?)
	local gripPart = (rig:FindFirstChild("RightHand") or rig:FindFirstChild("Right Arm")) :: BasePart?
	if not gripPart then
		return nil, nil, nil
	end
	local existing = rig:FindFirstChild("SanctumBlade")
	if existing and existing:IsA("BasePart") then
		local tr = existing:FindFirstChildOfClass("Trail")
		local em = existing:FindFirstChildOfClass("ParticleEmitter")
		return existing, tr, em
	end

	local blade = Instance.new("Part")
	blade.Name = "SanctumBlade"
	blade.Size = Vector3.new(0.22, 0.36, 3.6)
	blade.Color = Color3.fromRGB(110, 236, 255)
	blade.Material = Enum.Material.Neon
	blade.Anchored = false
	blade.CanCollide = false
	blade.Massless = true
	blade.CFrame = gripPart.CFrame * CFrame.new(0, -0.95, -1.6)
	blade.Parent = rig

	local gripMotor = Instance.new("Motor6D")
	gripMotor.Name = "BladeGrip"
	gripMotor.Part0 = gripPart
	gripMotor.Part1 = blade
	gripMotor.C0 = CFrame.new(0, -0.95, -0.2)
	gripMotor.C1 = CFrame.new(0, 0, 1.4)
	gripMotor.Parent = gripPart

	local baseAtt = Instance.new("Attachment")
	baseAtt.Name = "TrailBase"
	baseAtt.Position = Vector3.new(0, 0, 1.2)
	baseAtt.Parent = blade

	local tipAtt = Instance.new("Attachment")
	tipAtt.Name = "TrailTip"
	tipAtt.Position = Vector3.new(0, 0, -1.75)
	tipAtt.Parent = blade

	local trail = Instance.new("Trail")
	trail.Name = "SlashTrail"
	trail.Attachment0 = baseAtt
	trail.Attachment1 = tipAtt
	trail.Enabled = false
	trail.Lifetime = 0.24
	trail.MinLength = 0.05
	trail.FaceCamera = true
	trail.LightEmission = 0.9
	trail.Color = ColorSequence.new(Color3.fromRGB(120, 244, 255), Color3.fromRGB(255, 196, 92))
	trail.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.08),
		NumberSequenceKeypoint.new(1, 1),
	})
	trail.Parent = blade

	local emitter = Instance.new("ParticleEmitter")
	emitter.Name = "HitBurstEmitter"
	emitter.Enabled = false
	emitter.Rate = 0
	emitter.Lifetime = NumberRange.new(0.25, 0.45)
	emitter.Speed = NumberRange.new(7, 14)
	emitter.SpreadAngle = Vector2.new(180, 180)
	emitter.LightEmission = 0.85
	emitter.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.45),
		NumberSequenceKeypoint.new(1, 0.05),
	})
	emitter.Color = ColorSequence.new(Color3.fromRGB(255, 224, 128), Color3.fromRGB(88, 228, 255))
	emitter.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.05),
		NumberSequenceKeypoint.new(1, 1),
	})
	emitter.Parent = blade

	return blade, trail, emitter
end

return RigBuilder
