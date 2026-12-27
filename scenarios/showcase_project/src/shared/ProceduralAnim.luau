--!nonstrict
local ProceduralAnim = {}

local Spring = {}
Spring.__index = Spring

function Spring.new(freq: number, damping: number, initial: number?)
	return setmetatable({
		freq = freq,
		damping = damping,
		pos = initial or 0,
		vel = 0,
	}, Spring)
end

function Spring:step(dt: number, target: number): number
	local stepDt = math.clamp(dt, 0, 0.05)
	local f = self.freq
	local d = self.damping
	local accel = f * f * (target - self.pos) - 2 * d * f * self.vel
	self.vel += accel * stepDt
	self.pos += self.vel * stepDt
	return self.pos
end

ProceduralAnim.Spring = Spring

local function addPose(parent: Instance, partName: string, cf: CFrame): Pose
	local p = Instance.new("Pose")
	p.Name = partName
	p.CFrame = cf
	p.Weight = 1
	p.EasingStyle = Enum.PoseEasingStyle.Cubic
	p.EasingDirection = Enum.PoseEasingDirection.InOut
	p.Parent = parent
	return p
end

function ProceduralAnim.buildSaluteSequence(isR15: boolean): KeyframeSequence
	local seq = Instance.new("KeyframeSequence")
	seq.Name = "TempleSalute"
	seq.Loop = false
	seq.Priority = Enum.AnimationPriority.Action

	local times = { 0.0, 0.25, 0.58, 0.88 }
	local weights = { 0.0, 1.0, 0.92, 0.0 }
	for idx, t in times do
		local w = weights[idx]
		local kf = Instance.new("Keyframe")
		kf.Name = if idx == 2 then "SaluteHold" else ("Frame_" .. tostring(idx))
		kf.Time = t
		kf.Parent = seq
		if idx == 2 then
			local marker = Instance.new("KeyframeMarker")
			marker.Name = "SalutePeak"
			marker.Value = "SanctumHonor"
			marker.Parent = kf
		end
		if isR15 then
			local rootPose = addPose(kf, "LowerTorso", CFrame.Angles(math.rad(3 * w), 0, 0))
			local upperPose = addPose(rootPose, "UpperTorso", CFrame.Angles(math.rad(4 * w), math.rad(-8 * w), 0))
			addPose(upperPose, "Head", CFrame.Angles(math.rad(6 * w), math.rad(6 * w), 0))
			local rUpper = addPose(upperPose, "RightUpperArm", CFrame.Angles(math.rad(110 * w), 0, math.rad(-22 * w)))
			addPose(rUpper, "RightLowerArm", CFrame.Angles(math.rad(55 * w), 0, 0))
			addPose(upperPose, "LeftUpperArm", CFrame.Angles(math.rad(-8 * w), 0, math.rad(-6 * w)))
		else
			local torsoPose = addPose(kf, "Torso", CFrame.Angles(math.rad(4 * w), math.rad(-8 * w), 0))
			addPose(torsoPose, "Head", CFrame.Angles(math.rad(6 * w), math.rad(6 * w), 0))
			addPose(torsoPose, "Right Arm", CFrame.Angles(math.rad(128 * w), math.rad(-14 * w), math.rad(-20 * w)))
			addPose(torsoPose, "Left Arm", CFrame.Angles(math.rad(-8 * w), 0, math.rad(-6 * w)))
		end
	end
	return seq
end

local function clampTransformStep(prev: CFrame?, target: CFrame, maxDeg: number): CFrame
	if not prev then
		return target
	end
	local rel = prev:ToObjectSpace(target)
	local _, angle = rel:ToAxisAngle()
	local deg = math.deg(math.abs(angle)) % 360
	if deg > 180 then
		deg = 360 - deg
	end
	if deg <= maxDeg or deg < 1e-4 then
		return target
	end
	return prev:Lerp(target, maxDeg / deg)
end

local function findMotorByPart1(rig: Model, part1Name: string, fallbackName: string): Motor6D?
	for _, d in rig:GetDescendants() do
		if d:IsA("Motor6D") then
			if (d.Part1 and d.Part1.Name == part1Name) or d.Name == fallbackName then
				return d
			end
		end
	end
	return nil
end

function ProceduralAnim.newController(rig: Model, opts: { trail: Trail?, burstEmitter: ParticleEmitter? }?)
	local cfg = opts or {}
	local hum = rig:FindFirstChildOfClass("Humanoid")
	local root = (rig:FindFirstChild("HumanoidRootPart") or rig.PrimaryPart) :: BasePart?
	local isR15 = (hum ~= nil and hum.RigType == Enum.HumanoidRigType.R15) or rig:FindFirstChild("UpperTorso") ~= nil

	local joints = {
		root = if isR15 then findMotorByPart1(rig, "LowerTorso", "Root") else findMotorByPart1(rig, "Torso", "RootJoint"),
		waist = if isR15 then findMotorByPart1(rig, "UpperTorso", "Waist") else nil,
		neck = findMotorByPart1(rig, "Head", "Neck"),
		rightShoulder = if isR15 then findMotorByPart1(rig, "RightUpperArm", "RightShoulder") else findMotorByPart1(rig, "Right Arm", "Right Shoulder"),
		leftShoulder = if isR15 then findMotorByPart1(rig, "LeftUpperArm", "LeftShoulder") else findMotorByPart1(rig, "Left Arm", "Left Shoulder"),
		rightElbow = if isR15 then findMotorByPart1(rig, "RightLowerArm", "RightElbow") else nil,
		leftElbow = if isR15 then findMotorByPart1(rig, "LeftLowerArm", "LeftElbow") else nil,
		rightHip = if isR15 then findMotorByPart1(rig, "RightUpperLeg", "RightHip") else findMotorByPart1(rig, "Right Leg", "Right Hip"),
		leftHip = if isR15 then findMotorByPart1(rig, "LeftUpperLeg", "LeftHip") else findMotorByPart1(rig, "Left Leg", "Left Hip"),
		rightKnee = if isR15 then findMotorByPart1(rig, "RightLowerLeg", "RightKnee") else nil,
		leftKnee = if isR15 then findMotorByPart1(rig, "LeftLowerLeg", "LeftKnee") else nil,
	}

	local animator: Animator? = nil
	if hum then
		animator = hum:FindFirstChildOfClass("Animator")
		if not animator then
			local created = Instance.new("Animator")
			created.Parent = hum
			animator = created
		end
	end

	local saluteSeq = ProceduralAnim.buildSaluteSequence(isR15)
	local saluteTrack: AnimationTrack? = nil
	local saluteMarkers = 0
	if animator then
		local ok, tr = pcall(function()
			return animator:LoadAnimation(saluteSeq)
		end)
		if ok and tr then
			saluteTrack = tr
			tr:GetMarkerReachedSignal("SalutePeak"):Connect(function()
				saluteMarkers += 1
				rig:SetAttribute("SaluteMarkers", saluteMarkers)
			end)
		end
	end

	local rayParams = RaycastParams.new()
	rayParams.FilterType = Enum.RaycastFilterType.Exclude
	rayParams.FilterDescendantsInstances = { rig }
	rayParams.RespectCanCollide = true

	local ctrl = {
		rig = rig,
		humanoid = hum,
		root = root,
		isR15 = isR15,
		joints = joints,
		saluteTrack = saluteTrack,
		trail = cfg.trail,
		burstEmitter = cfg.burstEmitter,
		clock = 0,
		stridePhase = 0,
		lastPos = if root then root.Position else Vector3.zero,
		slashTimer = -1,
		slashDuration = 0.46,
		slashBurstFired = false,
		slashCount = 0,
		saluteCount = 0,
		prevTransforms = {} :: { [Motor6D]: CFrame },
		breathSpring = Spring.new(7.5, 0.85, 0),
		speedSpring = Spring.new(11.0, 0.9, 0),
		headYawSpring = Spring.new(10.0, 0.88, 0),
		headPitchSpring = Spring.new(10.0, 0.88, 0),
		leftFootPitchSpring = Spring.new(14.0, 0.9, 0),
		rightFootPitchSpring = Spring.new(14.0, 0.9, 0),
		pelvisOffsetSpring = Spring.new(14.0, 0.9, 0),
	}

	local function writeMotor(motor: Motor6D?, target: CFrame, maxStepDeg: number?)
		if not motor then
			return
		end
		local clamped = clampTransformStep(ctrl.prevTransforms[motor], target, maxStepDeg or 28)
		ctrl.prevTransforms[motor] = clamped
		motor.Transform = clamped
	end

	function ctrl:triggerSlash(): boolean
		if self.slashTimer >= 0 and self.slashTimer < self.slashDuration then
			return false
		end
		self.slashTimer = 0
		self.slashBurstFired = false
		self.slashCount += 1
		if self.trail then
			self.trail.Enabled = true
		end
		self.rig:SetAttribute("SlashCount", self.slashCount)
		self.rig:SetAttribute("AnimState", "Slash")
		return true
	end

	function ctrl:triggerSalute(): boolean
		if not self.saluteTrack then
			return false
		end
		self.saluteCount += 1
		self.saluteTrack:Play(0.12, 1.0, 1.0)
		self.rig:SetAttribute("SaluteCount", self.saluteCount)
		self.rig:SetAttribute("AnimState", "Salute")
		return true
	end

	function ctrl:step(dt: number, ws: Workspace, lookTarget: Vector3?)
		local r = self.root
		if not r or not r.Parent then
			return
		end
		local safeDt = math.clamp(dt, 1 / 240, 0.05)
		self.clock += safeDt

		local pos = r.Position
		local delta = Vector3.new(pos.X - self.lastPos.X, 0, pos.Z - self.lastPos.Z)
		self.lastPos = pos
		local measuredSpeed = delta.Magnitude / safeDt
		if measuredSpeed > 45 then
			measuredSpeed = 0
		end
		if self.humanoid and self.humanoid.MoveDirection.Magnitude > 0.05 then
			measuredSpeed = math.max(measuredSpeed, self.humanoid.MoveDirection.Magnitude * (self.humanoid.WalkSpeed or 16) * 0.85)
		end

		local walkBlend = self.speedSpring:step(safeDt, math.clamp(measuredSpeed / 14, 0, 1))
		if walkBlend > 0.04 then
			self.stridePhase += safeDt * (3.5 + walkBlend * 6.5)
		end

		local breath = self.breathSpring:step(safeDt, math.sin(self.clock * 2.4))

		local targetYaw, targetPitch = 0, 0
		if lookTarget then
			local torsoRef = if self.joints.root and self.joints.root.Part1 then self.joints.root.Part1.CFrame else r.CFrame
			local localDir = torsoRef:PointToObjectSpace(lookTarget)
			if localDir.Magnitude > 0.25 then
				local unit = localDir.Unit
				targetYaw = math.clamp(math.atan2(-unit.X, -unit.Z), -0.88, 0.88)
				targetPitch = math.clamp(math.asin(math.clamp(unit.Y, -1, 1)), -0.45, 0.45)
			end
		end
		local headYaw = self.headYawSpring:step(safeDt, targetYaw)
		local headPitch = self.headPitchSpring:step(safeDt, targetPitch)

		local leftSlopePitch, rightSlopePitch = 0, 0
		local maxSlopeDeg = 0
		local footDiffLift = 0
		local leftOrigin = r.CFrame:PointToWorldSpace(Vector3.new(-0.5, 0.2, 0))
		local rightOrigin = r.CFrame:PointToWorldSpace(Vector3.new(0.5, 0.2, 0))
		local hitL = ws:Raycast(leftOrigin, Vector3.new(0, -4.6, 0), rayParams)
		local hitR = ws:Raycast(rightOrigin, Vector3.new(0, -4.6, 0), rayParams)
		if hitL then
			local nLocal = r.CFrame:VectorToObjectSpace(hitL.Normal)
			leftSlopePitch = math.clamp(math.atan2(-nLocal.Z, math.max(0.2, nLocal.Y)), -0.42, 0.42)
			local degL = math.deg(math.acos(math.clamp(hitL.Normal.Y, -1, 1)))
			if degL > maxSlopeDeg then
				maxSlopeDeg = degL
			end
		end
		if hitR then
			local nLocal = r.CFrame:VectorToObjectSpace(hitR.Normal)
			rightSlopePitch = math.clamp(math.atan2(-nLocal.Z, math.max(0.2, nLocal.Y)), -0.42, 0.42)
			local degR = math.deg(math.acos(math.clamp(hitR.Normal.Y, -1, 1)))
			if degR > maxSlopeDeg then
				maxSlopeDeg = degR
			end
		end
		if hitL and hitR then
			footDiffLift = math.clamp(math.abs(hitL.Position.Y - hitR.Position.Y) * 0.18, 0, 0.22)
		end
		local smoothSlopeL = self.leftFootPitchSpring:step(safeDt, leftSlopePitch)
		local smoothSlopeR = self.rightFootPitchSpring:step(safeDt, rightSlopePitch)
		local pelvisSlopeLift = self.pelvisOffsetSpring:step(safeDt, footDiffLift)
		self.rig:SetAttribute("GroundSlopeDeg", math.floor(maxSlopeDeg * 10 + 0.5) / 10)

		local slashAlpha = 0
		local slashTwist = 0
		local slashArmCF: CFrame? = nil
		if self.slashTimer >= 0 then
			self.slashTimer += safeDt
			local u = math.clamp(self.slashTimer / self.slashDuration, 0, 1)
			slashAlpha = math.sin(u * math.pi)
			local swingPhase = if u < 0.28
				then -(u / 0.28) * 0.45
				elseif u < 0.72 then -0.45 + ((u - 0.28) / 0.44) * 1.55
				else 1.10 * (1 - (u - 0.72) / 0.28)
			slashTwist = -swingPhase * 0.34
			if self.isR15 then
				slashArmCF = CFrame.Angles(math.rad(72) - swingPhase * 1.05, math.rad(-18) * slashAlpha, math.rad(16) * slashAlpha)
			else
				slashArmCF = CFrame.Angles(0, math.rad(-14) * slashAlpha, math.rad(92) - swingPhase * 1.12)
			end
			if not self.slashBurstFired and u >= 0.46 then
				self.slashBurstFired = true
				if self.burstEmitter then
					self.burstEmitter:Emit(14)
				end
			end
			if u >= 1 then
				self.slashTimer = -1
				if self.trail then
					self.trail.Enabled = false
				end
			end
		end

		local strideSin = math.sin(self.stridePhase)
		local strideCos = math.cos(self.stridePhase)
		local bobY = breath * 0.045 * (1 - walkBlend * 0.5) + math.abs(strideCos) * 0.11 * walkBlend + pelvisSlopeLift
		local forwardLean = -0.09 * walkBlend + breath * 0.025
		local hipRoll = strideSin * 0.05 * walkBlend

		local saluteActive = self.saluteTrack ~= nil and self.saluteTrack.IsPlaying
		if slashAlpha > 0.01 then
			self.rig:SetAttribute("AnimState", "Slash")
		elseif saluteActive then
			self.rig:SetAttribute("AnimState", "Salute")
		elseif walkBlend > 0.12 then
			self.rig:SetAttribute("AnimState", "Walk")
		else
			self.rig:SetAttribute("AnimState", "Idle")
		end

		if self.isR15 then
			writeMotor(self.joints.root, CFrame.new(0, bobY, 0) * CFrame.Angles(forwardLean * 0.5, slashTwist * 0.5, hipRoll))
			if not saluteActive then
				writeMotor(self.joints.waist, CFrame.Angles(forwardLean * 0.5 + breath * 0.03, slashTwist * 0.5, 0))
			end
			writeMotor(self.joints.neck, CFrame.Angles(headPitch, headYaw, 0))

			local legSwing = 0.62 * walkBlend
			local lLegAngle = strideSin * legSwing + smoothSlopeL * 0.55
			local rLegAngle = -strideSin * legSwing + smoothSlopeR * 0.55
			writeMotor(self.joints.leftHip, CFrame.Angles(lLegAngle, 0, 0))
			writeMotor(self.joints.rightHip, CFrame.Angles(rLegAngle, 0, 0))
			writeMotor(self.joints.leftKnee, CFrame.Angles(-math.max(0, -strideSin) * 0.55 * walkBlend, 0, 0))
			writeMotor(self.joints.rightKnee, CFrame.Angles(-math.max(0, strideSin) * 0.55 * walkBlend, 0, 0))

			local armSwing = 0.48 * walkBlend
			writeMotor(self.joints.leftShoulder, CFrame.Angles(-strideSin * armSwing, 0, -0.06 - breath * 0.03))
			writeMotor(self.joints.leftElbow, CFrame.Angles(0.18 + 0.15 * walkBlend, 0, 0))
			if slashArmCF then
				writeMotor(self.joints.rightShoulder, slashArmCF, 32)
				writeMotor(self.joints.rightElbow, CFrame.Angles(0.35 * slashAlpha, 0, 0), 32)
			elseif not saluteActive then
				writeMotor(self.joints.rightShoulder, CFrame.Angles(strideSin * armSwing + 0.12, 0, 0.06 + breath * 0.03))
				writeMotor(self.joints.rightElbow, CFrame.Angles(0.22, 0, 0))
			elseif self.joints.rightShoulder then
				self.prevTransforms[self.joints.rightShoulder] = self.joints.rightShoulder.Transform
			end
		else
			local rootTarget = CFrame.new(0, bobY, 0) * CFrame.Angles(forwardLean, slashTwist, hipRoll)
			if saluteActive and self.joints.root then
				rootTarget = self.joints.root.Transform:Lerp(rootTarget, 0.55)
			end
			writeMotor(self.joints.root, rootTarget)
			writeMotor(self.joints.neck, CFrame.Angles(headPitch, headYaw, 0))

			local legSwing = 0.65 * walkBlend
			local lHipCF = CFrame.new(0, math.max(0, smoothSlopeL) * 0.12, 0) * CFrame.Angles(0, 0, -strideSin * legSwing + smoothSlopeL * 0.5)
			local rHipCF = CFrame.new(0, math.max(0, smoothSlopeR) * 0.12, 0) * CFrame.Angles(0, 0, strideSin * legSwing - smoothSlopeR * 0.5)
			writeMotor(self.joints.leftHip, lHipCF)
			writeMotor(self.joints.rightHip, rHipCF)

			local armSwing = 0.52 * walkBlend
			local lArmCF = CFrame.Angles(0, 0, strideSin * armSwing - 0.05 - breath * 0.035)
			writeMotor(self.joints.leftShoulder, lArmCF)

			if slashArmCF then
				writeMotor(self.joints.rightShoulder, slashArmCF, 32)
			elseif saluteActive and self.joints.rightShoulder then
				self.prevTransforms[self.joints.rightShoulder] = self.joints.rightShoulder.Transform
			else
				local rArmCF = CFrame.Angles(0, 0, -strideSin * armSwing + 0.14 + breath * 0.035)
				writeMotor(self.joints.rightShoulder, rArmCF)
			end
		end
	end

	return ctrl
end

return ProceduralAnim
