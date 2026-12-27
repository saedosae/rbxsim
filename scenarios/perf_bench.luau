--!nonstrict
local fs = require("@lune/fs")
local serde = require("@lune/serde")
local roblox = require("@lune/roblox")
local Datatypes = require("../src/core/Datatypes")
local Instance = require("../src/core/Instance")
local SimWorld = require("../src/engine/SimWorld")
local Services = require("../src/engine/Services")
local Snapshot = require("../src/visual/Snapshot")

local process = require("@lune/process")
local rawArgs = process.args
local opts = {}
local index = 1
while index <= #rawArgs do
	local arg = rawArgs[index]
	if arg == "--" then
		index += 1
	elseif string.sub(arg, 1, 2) == "--" then
		opts[string.sub(arg, 3)] = rawArgs[index + 1]
		index += 2
	else
		index += 1
	end
end

local project = assert(opts.project, "perf_bench needs --project PATH")
local outDir = opts.out or "."
local frameCount = tonumber(opts.frames) or 120

local V = Datatypes.Vector3
local V2 = Datatypes.Vector2
local CF = Datatypes.CFrame
local UDim2 = roblox.UDim2
local NumberRange = roblox.NumberRange
local Color3 = roblox.Color3
local ColorSequence = Datatypes.ColorSequence
local Enum = Datatypes.Enum
local RaycastParams = Datatypes.RaycastParams

local function sinceMs(start)
	return (os.clock() - start) * 1000
end

local function average(list)
	local total = 0
	for _, value in list do
		total += value
	end
	return total / math.max(1, #list)
end

local started = os.clock()
local sim = SimWorld.boot(project, { players = 2 })
local bootWallMs = sinceMs(started)
sim:setViewport(1280, 720)

local server = sim.server
local ctx = server.ctx
local workspace = server.workspace
local client1 = assert(sim:getClient(1))
local client2 = assert(sim:getClient(2))

local sceneStart = os.clock()
local function makePart(name, size, position)
	local part = Instance.new("Part", ctx)
	part.Name = name
	part.Size = size
	part.Position = position
	part.Anchored = true
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth
	part.Parent = workspace
	return part
end

local floor = makePart("BenchFloor", V.new(400, 2, 400), V.new(0, -1, 0))
floor.Color = Color3.fromRGB(40, 44, 52)

local staticParts = { floor }
for row = 0, 11 do
	for column = 0, 17 do
		local height = 1 + ((row * 7 + column * 3) % 5)
		local part = makePart(string.format("BenchPart%02d_%02d", row, column),
			V.new(5 + (column % 3), height, 5 + (row % 3)),
			V.new(-66 + column * 8, height / 2, -52 + row * 9))
		part.Color = Color3.fromRGB(60 + (row * 11) % 120, 70 + (column * 13) % 110, 90 + ((row + column) * 7) % 100)
		staticParts[#staticParts + 1] = part
	end
end

for i = 1, 16 do
	local host = staticParts[1 + i * 9]
	local light = Instance.new("PointLight", ctx)
	light.Name = "BenchLight" .. i
	light.Brightness = 1.5
	light.Range = 18
	light.Color = Color3.fromRGB(255, 200 - i * 6, 140 + i * 4)
	light.Parent = host
end

for i = 1, 8 do
	local host = staticParts[2 + i * 17]
	local emitter = Instance.new("ParticleEmitter", ctx)
	emitter.Name = "BenchEmitter" .. i
	emitter.Rate = 14
	emitter.Lifetime = NumberRange.new(0.4, 0.9)
	emitter.Speed = NumberRange.new(2, 5)
	emitter.SpreadAngle = V2.new(20, 20)
	emitter.Color = ColorSequence.new(Color3.fromRGB(120, 200, 255))
	emitter.Parent = host
end

local rigs = {}
for i = 1, 8 do
	local r15 = i % 2 == 0
	local rig = Services.character(ctx, "PerfRig" .. i, { rigType = if r15 then "R15" else "R6" })
	rig.Parent = workspace
	rig:PivotTo(CF.new(-38 + (i - 1) * 11, 4, 16))
	local torso = rig:FindFirstChild("UpperTorso") or rig:FindFirstChild("Torso")
	local head = assert(rig:FindFirstChild("Head"))
	local neck = rig:FindFirstChild("Neck", true)
	if torso and head then
		local attachment0 = Instance.new("Attachment", ctx)
		attachment0.Name = "PerfAC0"
		attachment0.Parent = torso
		local attachment1 = Instance.new("Attachment", ctx)
		attachment1.Name = "PerfAC1"
		attachment1.Parent = head
		local constraint = Instance.new("AnimationConstraint", ctx)
		constraint.Name = "PerfAC"
		constraint.Attachment0 = attachment0
		constraint.Attachment1 = attachment1
		constraint.Parent = rig
		if neck then
			neck.Enabled = false
		end
	end
	rigs[#rigs + 1] = rig
end

local hud = Instance.new("ScreenGui", client1.ctx)
hud.Name = "PerfHud"
hud.ResetOnSpawn = false
hud.Parent = client1.playerGui
local hudFrame = Instance.new("Frame", client1.ctx)
hudFrame.Name = "PerfHudFrame"
hudFrame.Size = UDim2.new(0.6, 0, 0.46, 0)
hudFrame.Position = UDim2.new(0.02, 0, 0.5, 0)
hudFrame.BackgroundColor3 = Color3.fromRGB(12, 14, 20)
hudFrame.BackgroundTransparency = 0.35
hudFrame.Parent = hud
local hudElements = 0
for i = 1, 60 do
	local label = Instance.new("TextLabel", client1.ctx)
	label.Name = "PerfLabel" .. i
	label.Size = UDim2.new(0.22, 0, 0.07, 0)
	label.Position = UDim2.new(0.01 + ((i - 1) % 4) * 0.245, 0, 0.01 + math.floor((i - 1) / 4) * 0.075, 0)
	label.BackgroundColor3 = Color3.fromRGB(30 + i, 40 + i, 70 + i)
	label.BackgroundTransparency = 0.4
	label.TextColor3 = Color3.fromRGB(230, 235, 245)
	label.TextScaled = true
	label.Text = "HUD " .. i
	label.Parent = hudFrame
	hudElements += 1
end

sim:stepFrames(4)
local sceneBuildMs = sinceMs(sceneStart)

local jointMs = 0
local castMs = 0
local frameNumber = 0

local function installAnimation(client)
	local views = {}
	for _, rig in rigs do
		local view = client.workspace:FindFirstChild(rig.Name)
		if view then
			local joints = {}
			local constraint
			for _, descendant in view:GetDescendants() do
				if descendant:IsA("Motor6D") then
					joints[#joints + 1] = descendant
				elseif descendant:IsA("AnimationConstraint") then
					constraint = descendant
				end
			end
			views[#views + 1] = {
				rig = view,
				joints = joints,
				constraint = constraint,
				root = assert(view:FindFirstChild("HumanoidRootPart")),
				leftFoot = assert(view:FindFirstChild("LeftFoot") or view:FindFirstChild("Left Leg")),
				rightFoot = assert(view:FindFirstChild("RightFoot") or view:FindFirstChild("Right Leg")),
			}
		end
	end
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local down = V.new(0, -4, 0)
	client.services.RunService.RenderStepped:Connect(function()
		frameNumber += 1
		local phase = frameNumber * 0.21
		local jointStart = os.clock()
		for i, view in views do
			local angle = CF.Angles(math.sin(phase + i * 0.7) * 0.45, 0, math.cos(phase * 0.5 + i) * 0.3)
			for _, joint in view.joints do
				joint.Transform = angle
			end
			if view.constraint then
				view.constraint.Transform = CF.new(0, math.sin(phase + i) * 0.15, 0)
			end
		end
		jointMs += sinceMs(jointStart)
		local castStart = os.clock()
		for _, view in views do
			params.FilterDescendantsInstances = { view.rig }
			client.workspace:Raycast(view.leftFoot.Position + V.new(0, 0.2, 0), down, params)
			client.workspace:Raycast(view.rightFoot.Position + V.new(0, 0.2, 0), down, params)
			client.workspace:Spherecast(view.root.Position + V.new(0, 0.5, 0), 0.4, V.new(0, -3, 0), params)
		end
		castMs += sinceMs(castStart)
	end)
end

installAnimation(client1)
installAnimation(client2)
sim:stepFrames(6)
sim:assertNoErrors()

local profileBefore = sim:getProfile()
local phasesBefore = table.clone(profileBefore.phases)
local samplesBefore = #profileBefore.stepSamplesMs
local raycastsBefore = profileBefore.raycasts
local descendantsBefore = profileBefore.getDescendants
local createdBefore = profileBefore.instancesCreated
local jointsBefore = jointMs
local castsBefore = castMs

local windowStart = os.clock()
sim:stepFrames(frameCount, 60)
local windowWallMs = sinceMs(windowStart)

local profileAfter = sim:getProfile()
local samples = {}
for i = samplesBefore + 1, #profileAfter.stepSamplesMs do
	samples[#samples + 1] = profileAfter.stepSamplesMs[i]
end
local samplesSorted = table.clone(samples)
table.sort(samplesSorted)

local phases = {}
for key, value in profileAfter.phases do
	phases[key] = (value - (phasesBefore[key] or 0)) / frameCount
end

local auditRig = rigs[1]
local auditStart = os.clock()
local auditReport = sim:auditAnimation(auditRig, { terrain = true, frames = 6, preset = "locomotion" })
local auditMs = sinceMs(auditStart)

if not fs.isDir(outDir) then
	fs.writeDir(outDir)
end
local frames = {}
local packedSamples = {}
local jsonSamples = {}
for i = 1, 5 do
	sim:stepFrames(1, 60)
	local packedStart = os.clock()
	local packed = Snapshot.capturePacked(sim, "client:1")
	packedSamples[#packedSamples + 1] = sinceMs(packedStart)
	frames[#frames + 1] = packed
	local jsonStart = os.clock()
	Snapshot.captureJson(sim, "client:1")
	jsonSamples[#jsonSamples + 1] = sinceMs(jsonStart)
end
fs.writeFile(outDir .. "/frames.jsonl", Snapshot.PACKED .. table.concat(frames))

local physics = client1.physics
local clientWorkspace = client1.workspace
local function averageCall(count, fn)
	local startedAt = os.clock()
	for i = 1, count do
		fn(i)
	end
	return sinceMs(startedAt) / count
end

physics:_index(clientWorkspace)
local index = assert(rawget(clientWorkspace, "__physicsIndex"))
local movingCount = #index.moving
local rigOne = assert(clientWorkspace:FindFirstChild("PerfRig1"))
local rigRoot = assert(rigOne:FindFirstChild("HumanoidRootPart"))
local probeLo = rigRoot.Position - V.new(6, 3, 6)
local probeHi = rigRoot.Position + V.new(6, 6, 6)
local excluded = RaycastParams.new()
excluded.FilterType = Enum.RaycastFilterType.Exclude
excluded.FilterDescendantsInstances = { rigOne }
local probeOrigin = V.new(0, 40, 0)
local probeDirection = V.new(0, -80, 0)
local probeJoint = assert(rigOne:FindFirstChildWhichIsA("Motor6D", true))
local micro = {
	movingParts = movingCount,
	indexMs = averageCall(50, function()
		physics:_index(clientWorkspace)
	end),
	movingScanMs = averageCall(50, function()
		physics:_filterNear(index.moving, index.movingBounds, probeLo, probeHi, function() end)
	end),
	raycastExcludeRigMs = averageCall(50, function()
		clientWorkspace:Raycast(probeOrigin, probeDirection, excluded)
	end),
	raycastNoFilterMs = averageCall(50, function()
		clientWorkspace:Raycast(probeOrigin, probeDirection)
	end),
	spherecastExcludeRigMs = averageCall(50, function()
		clientWorkspace:Spherecast(probeOrigin, 0.4, probeDirection, excluded)
	end),
	jointWriteSolveMs = averageCall(30, function(step)
		probeJoint.Transform = CF.Angles(step * 0.01, 0, 0)
		physics:_solveJoints(physics:_jointIndex(clientWorkspace))
	end),
	stepAnimationsServerMs = averageCall(50, function()
		Instance.stepAnimations(server.ctx, 1 / 60)
	end),
	stepAnimationsClientMs = averageCall(50, function()
		Instance.stepAnimations(client1.ctx, 1 / 60)
	end),
}

sim:assertNoErrors()
local profile = sim:getProfile()

local result = {
	project = project,
	frames = frameCount,
	bootWallMs = bootWallMs,
	simBootWallMs = profile.bootWallMs,
	sceneBuildMs = sceneBuildMs,
	scene = {
		staticParts = #staticParts,
		rigs = #rigs,
		rigsR6 = 4,
		rigsR15 = 4,
		lights = 16,
		particles = 8,
		hudElements = hudElements,
		clients = 2,
		instances = profile.instancesCreated,
	},
	step = {
		wallMsPerFrame = windowWallMs / frameCount,
		sampleAvgMs = average(samples),
		sampleP50Ms = samplesSorted[math.max(1, math.ceil(#samplesSorted * 0.5))] or 0,
		sampleP95Ms = samplesSorted[math.max(1, math.ceil(#samplesSorted * 0.95))] or 0,
		sampleMaxMs = samplesSorted[#samplesSorted] or 0,
		samplesMs = samples,
	},
	phasesMs = phases,
	animation = {
		jointWriteMsPerFrame = (jointMs - jointsBefore) / frameCount,
		raycastAndSpherecastMsPerFrame = (castMs - castsBefore) / frameCount,
	},
	auditAnimation = {
		ms = auditMs,
		framesSampled = auditReport.metrics.framesSampled,
		jointsTracked = auditReport.metrics.jointsTracked,
		ok = auditReport.ok,
	},
	snapshot = {
		packedAvgMs = average(packedSamples),
		packedMaxMs = math.max(table.unpack(packedSamples)),
		jsonAvgMs = average(jsonSamples),
		jsonMaxMs = math.max(table.unpack(jsonSamples)),
	},
	micro = micro,
	counters = {
		raycasts = profile.raycasts - raycastsBefore,
		getDescendants = profile.getDescendants - descendantsBefore,
		instancesCreated = profile.instancesCreated - createdBefore,
		maxFrameGetDescendants = profile.maxFrameGetDescendants,
		errors = #sim:getErrors(),
	},
	framesPath = outDir .. "/frames.jsonl",
}

print(serde.encode("json", result))
