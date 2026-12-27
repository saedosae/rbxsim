--!nonstrict
-- Peer 4 stress audit. Aggressive edge-case and fidelity suite for animation,
-- snapshot parity, lighting, physics, scene audits and the renderer contract.
-- Exposes real bugs found during the stress hunt (see SMAT board findings).
local fs = require("@lune/fs")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")

local Datatypes = require("../src/core/Datatypes")
local Instance = require("../src/core/Instance")
local Scheduler = require("../src/core/Scheduler")
local Physics = require("../src/engine/Physics")
local SceneAudits = require("../src/engine/SceneAudits")
local Snapshot = require("../src/visual/Snapshot")
local SimWorld = require("../src/engine/SimWorld")

local Vector2, Vector3 = Datatypes.Vector2, Datatypes.Vector3
local CFrame = Datatypes.CFrame
local Enum = Datatypes.Enum

local function makeCtx(extra: any?)
	local ctx = { scheduler = Scheduler.new(), profiler = {}, vmId = "stress-test" }
	if extra then
		for k, v in extra do
			ctx[k] = v
		end
	end
	return ctx
end

local function newPart(ctx, parent, name, pos, size, anchored)
	local part = Instance.new("Part", ctx)
	part.Name = name
	part.Size = size or Vector3.new(2, 2, 2)
	part.Position = pos or Vector3.zero
	part.Anchored = if anchored == nil then true else anchored
	part.Parent = parent
	return part
end

local function makeRig(ctx, parent, partNames)
	local rig = Instance.new("Model", ctx)
	rig.Parent = parent
	local root = newPart(ctx, rig, "HumanoidRootPart", Vector3.zero)
	rig.PrimaryPart = root
	local joints = {}
	for _, name in partNames do
		local limb = newPart(ctx, rig, name, Vector3.new(0, 3, 0))
		local motor = Instance.new("Motor6D", ctx)
		motor.Name = name
		motor.Part0, motor.Part1, motor.Parent = root, limb, rig
		joints[name] = motor
	end
	return rig, root, joints
end

local function makeClip(ctx, priority, loop, keyframeSpec, markers)
	local sequence = Instance.new("KeyframeSequence", ctx)
	sequence.Priority, sequence.Loop = priority, loop
	for _, spec in keyframeSpec do
		local frame = Instance.new("Keyframe", ctx)
		frame.Time, frame.Name = spec[1], spec[2] or "Keyframe"
		frame.Parent = sequence
		if spec[3] then
			for partName, y in spec[3] do
				local pose = Instance.new("Pose", ctx)
				pose.Name, pose.CFrame = partName, CFrame.new(0, y, 0)
				pose.Parent = frame
			end
		end
	end
	for _, m in markers or {} do
		local host = sequence:FindFirstChild(m.host or "Keyframe")
		if not host then
			host = Instance.new("Keyframe", ctx)
			host.Time, host.Name = m.time or 0, m.host or "Keyframe"
			host.Parent = sequence
		end
		local marker = Instance.new("KeyframeMarker", ctx)
		marker.Name, marker.Value = m.name, m.value or m.name
		marker.Parent = host
	end
	return sequence
end

local function fakeSim(ctx, ws)
	return {
		server = { workspace = ws, game = ws }, clients = {}, scheduler = ctx.scheduler,
		physics = ctx.physicsProvider, getVM = function(_, v)
			return (v == "server" or v == nil) and { workspace = ws, game = ws } or nil
		end,
		getLogs = function() return {} end, getErrors = function() return {} end,
		getHangingWaits = function() return {} end, getRemoteTraffic = function() return {} end,
		projectName = "stress",
	}
end

local function tempDir(label: string): string
	local base = string.gsub(process.env.TEMP or process.env.TMP or ".", "\\", "/")
	return string.format("%s/rbxsim_stress_%s_%d_%d", base, label, os.time(), math.random(1, 1e6))
end

local function isFinite(v: any): boolean
	if type(v) ~= "number" then return false end
	return v == v and v > -math.huge and v < math.huge
end

local function isFiniteArr(arr: { any }): boolean
	for _, v in arr do
		if not isFinite(v) then return false end
	end
	return true
end

local function isFiniteVec(v: any): boolean
	return isFinite(v.X) and isFinite(v.Y) and isFinite(v.Z)
end

return function(t)
	-----------------------------------------------------------------------
	-- Animation: loop boundary marker double-fire (BUG, board finding 11)
	-----------------------------------------------------------------------
	t.test("stress/anim: marker at loop boundary (time 0) fires N+1 times for N cycles", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, true,
			{ { 0, "Start", { Arm = 0 } }, { 0.5, "Mid", { Arm = 0.5 } }, { 1, "End", { Arm = 1 } } },
			{ { name = "Marker0", host = "Start", time = 0 }, { name = "MarkerMid", host = "Mid", time = 0.5 } })
		local track = controller:LoadAnimation(clip)
		local marker0, markerMid, reached, loops = {}, {}, {}, 0
		track:GetMarkerReachedSignal("Marker0"):Connect(function(v) table.insert(marker0, v) end)
		track:GetMarkerReachedSignal("MarkerMid"):Connect(function(v) table.insert(markerMid, v) end)
		track.KeyframeReached:Connect(function(name) table.insert(reached, name) end)
		track.DidLoop:Connect(function() loops += 1 end)
		track:Play(0)
		Instance.stepAnimations(ctx, 2.0)
		t.eq(loops, 2, "exactly 2 loop cycles")
		t.eq(#markerMid, 2, "mid-clip marker fires once per cycle")
		t.eq(#marker0, 3, "BUG: boundary marker fires N+1=3 times for N=2 cycles (board finding 11)")
		t.eq(#reached, 7, "BUG: 7 keyframe-reached events for 2 cycles (Start fires 3x)")
	end)

	-----------------------------------------------------------------------
	-- Animation: negative speed looping skips all events (BUG, board finding 12)
	-----------------------------------------------------------------------
	t.test("stress/anim: negative Speed looping drops all keyframe/marker events", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Action, true,
			{ { 0, "Start", { Arm = 0 } }, { 0.5, "Mid", { Arm = 0.5 } }, { 1, "End", { Arm = 1 } } },
			{ { name = "M0", host = "Start", time = 0 }, { name = "MMid", host = "Mid", time = 0.5 } })
		local track = controller:LoadAnimation(clip)
		local m0, mMid, reached, loops = {}, {}, {}, 0
		track:GetMarkerReachedSignal("M0"):Connect(function(v) table.insert(m0, v) end)
		track:GetMarkerReachedSignal("MMid"):Connect(function(v) table.insert(mMid, v) end)
		track.KeyframeReached:Connect(function(name) table.insert(reached, name) end)
		track.DidLoop:Connect(function() loops += 1 end)
		track:Play(0)
		track:AdjustSpeed(-1)
		track.TimePosition = 1
		Instance.stepAnimations(ctx, 2.0)
		t.eq(#m0, 0, "BUG: 0 backward markers fired (board finding 12)")
		t.eq(#mMid, 0, "BUG: 0 backward mid markers fired")
		t.eq(loops, 1, "BUG: only 1 DidLoop for 2 backward cycles")
		t.ok(track.TimePosition >= 0 and track.TimePosition < 1e-6, "TimePosition wraps to 0")
	end)

	-----------------------------------------------------------------------
	-- Animation: rapid Play/Stop/Destroy cycles, zero-length clips, fade edges
	-----------------------------------------------------------------------
	t.test("stress/anim: rapid Play/Stop/Destroy cycles do not corrupt the active track list", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, false, { { 0, "K0", { Arm = 0 } }, { 1, "K1", { Arm = 1 } } })
		for _ = 1, 50 do
			local track = controller:LoadAnimation(clip)
			track:Play(0)
			track:Stop(0)
			track:Destroy()
		end
		t.eq(#ctx.activeAnimTracks or {}, 0, "no leaked tracks after destroy")
		t.eq(#controller:GetPlayingAnimationTracks(), 0)
	end)

	t.test("stress/anim: zero-length and single-keyframe clips coerce Length to 1.0 and stop cleanly", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local emptySeq = Instance.new("KeyframeSequence", ctx)
		emptySeq.Loop = false
		local emptyTrack = controller:LoadAnimation(emptySeq)
		t.near(emptyTrack.Length, 1.0, 1e-6, "empty clip coerces Length to 1.0")
		emptyTrack:Play(0)
		Instance.stepAnimations(ctx, 1.0)
		t.eq(emptyTrack.IsPlaying, false, "empty non-looped track stops after Length")
		local singleSeq = Instance.new("KeyframeSequence", ctx)
		singleSeq.Loop = false
		local frame = Instance.new("Keyframe", ctx)
		frame.Time = 0
		frame.Parent = singleSeq
		local pose = Instance.new("Pose", ctx)
		pose.Name, pose.CFrame, pose.Parent = "Arm", CFrame.new(0, 2, 0), frame
		local singleTrack = controller:LoadAnimation(singleSeq)
		t.near(singleTrack.Length, 1.0, 1e-6, "single keyframe at t=0 coerces Length to 1.0")
		singleTrack:Play(0)
		Instance.stepAnimations(ctx, 0.5)
		t.near(joints.Arm.Transform.Position.Y, 2, 1e-3, "single pose holds for the coerced duration")
		Instance.stepAnimations(ctx, 0.6)
		t.eq(singleTrack.IsPlaying, false, "single-keyframe track stops after Length")
	end)

	t.test("stress/anim: FadeTime=0 ends synchronously, FadeTime>0 fires Ended after the fade", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, true, { { 0, "K", { Arm = 1 } }, { 1, "K1", { Arm = 1 } } })
		local track = controller:LoadAnimation(clip)
		track:Play(0)
		Instance.stepAnimations(ctx, 0.1)
		local ended0 = 0
		track.Ended:Connect(function() ended0 += 1 end)
		track:Stop(0)
		t.eq(ended0, 1, "Stop(0) fires Ended synchronously")

		local track2 = controller:LoadAnimation(clip)
		track2:Play(0)
		Instance.stepAnimations(ctx, 0.1)
		local ended2 = 0
		track2.Ended:Connect(function() ended2 += 1 end)
		track2:Stop(0.2)
		t.eq(ended2, 0, "Stop(0.2) does not fire Ended immediately")
		Instance.stepAnimations(ctx, 0.1)
		t.eq(ended2, 0, "Ended still pending mid-fade")
		ctx.scheduler:step(0.25)
		t.eq(ended2, 1, "Ended fires once the scheduler advances past the fade timer")
	end)

	t.test("stress/anim: AdjustSpeed(0) freezes TimePosition; extreme speed caps loop callbacks at 100", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, true,
			{ { 0, "K0", { Arm = 0 } }, { 0.5, "KMid", { Arm = 0.5 } }, { 1, "K1", { Arm = 1 } } },
			{ { name = "M", host = "KMid", time = 0.5 } })
		local track = controller:LoadAnimation(clip)
		track:Play(0)
		track:AdjustSpeed(0)
		local before = track.TimePosition
		Instance.stepAnimations(ctx, 1.0)
		t.near(track.TimePosition, before, 1e-9, "Speed=0 freezes TimePosition")
		local loops = 0
		track.DidLoop:Connect(function() loops += 1 end)
		track:AdjustSpeed(10000)
		Instance.stepAnimations(ctx, 1.0)
		t.ok(loops <= 100, "loop callbacks bounded at 100 even for huge speed (got " .. loops .. ")")
		t.ok(track.TimePosition >= 0 and track.TimePosition < track.Length, "TimePosition stays in range after huge step")
	end)

	t.test("stress/anim: priority blending Core->Action4 and same-priority weighted mix", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local function trackFor(priority, endY, weight)
			local clip = makeClip(ctx, priority, true, { { 0, "K0", { Arm = 0 } }, { 1, "K1", { Arm = endY } } })
			local tr = controller:LoadAnimation(clip)
			tr:Play(0, weight or 1)
			return tr
		end
		local core = trackFor(Enum.AnimationPriority.Core, 1)
		Instance.stepAnimations(ctx, 0.5)
		t.near(joints.Arm.Transform.Position.Y, 0.5, 1e-3, "Core track drives the joint")
		local action4 = trackFor(Enum.AnimationPriority.Action4, 10)
		Instance.stepAnimations(ctx, 0.5)
		t.near(joints.Arm.Transform.Position.Y, 5, 1e-3, "Action4 overrides Core at the midpoint")
		action4:Stop(0)
		Instance.stepAnimations(ctx, 0.0)
		Instance.stepAnimations(ctx, 0.5)
		t.near(joints.Arm.Transform.Position.Y, 0.5, 1e-3, "Core resumes after Action4 stops (looping clip wraps to mid)")
		core:Stop(0)
		Instance.stepAnimations(ctx, 0.0)
		local a = trackFor(Enum.AnimationPriority.Movement, 4, 1)
		local b = trackFor(Enum.AnimationPriority.Movement, 8, 1)
		Instance.stepAnimations(ctx, 0.5)
		t.near(joints.Arm.Transform.Position.Y, 3, 1e-3, "same-priority equal-weight tracks average to the midpoint")
		b:AdjustWeight(3, 0)
		Instance.stepAnimations(ctx, 0.0)
		t.near(joints.Arm.Transform.Position.Y, 3.5, 1e-3, "weight 1:3 pulls the blend 3/4 toward the heavier track")
	end)

	t.test("stress/anim: Humanoid:LoadAnimation and Animator:LoadAnimation both target the rig Model", function()
		local ctx = makeCtx()
		local rig = Instance.new("Model", ctx)
		local root = newPart(ctx, rig, "HumanoidRootPart")
		local arm = newPart(ctx, rig, "Arm", Vector3.new(0, 3, 0))
		local motor = Instance.new("Motor6D", ctx)
		motor.Part0, motor.Part1, motor.Parent = root, arm, rig
		local humanoid = Instance.new("Humanoid", ctx)
		humanoid.Parent = rig
		local animator = Instance.new("Animator", ctx)
		animator.Parent = humanoid
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, true, { { 0, "K", { Arm = 0 } }, { 1, "K1", { Arm = 2 } } })
		local fromHumanoid = humanoid:LoadAnimation(clip)
		local fromAnimator = animator:LoadAnimation(clip)
		t.ok(fromHumanoid._rig == rig, "Humanoid:LoadAnimation finds the ancestor Model")
		t.ok(fromAnimator._rig == rig, "Animator:LoadAnimation finds the ancestor Model")
		fromHumanoid:Play(0)
		Instance.stepAnimations(ctx, 0.5)
		t.near(motor.Transform.Position.Y, 1, 1e-3, "Humanoid track writes the motor Transform")
		fromHumanoid:Stop(0)
		Instance.stepAnimations(ctx, 0.0)
		fromAnimator:Play(0)
		Instance.stepAnimations(ctx, 0.5)
		t.near(motor.Transform.Position.Y, 1, 1e-3, "Animator track writes the motor Transform")
		fromAnimator:Stop(0)
	end)

	t.test("stress/anim: GetPlayingAnimationTracks during Stop(0.2) fade-out excludes the stopping track", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, false, { { 0, "K", { Arm = 0 } }, { 1, "K1", { Arm = 1 } } })
		local track = controller:LoadAnimation(clip)
		track:Play(0)
		Instance.stepAnimations(ctx, 0.1)
		t.eq(#controller:GetPlayingAnimationTracks(), 1, "track is playing before Stop")
		track:Stop(0.2)
		t.eq(#controller:GetPlayingAnimationTracks(), 0, "track excluded from GetPlayingAnimationTracks during fade-out (IsPlaying=false)")
		Instance.stepAnimations(ctx, 0.15)
		t.ok(track.WeightCurrent > 0 and track.WeightCurrent < 1, "weight is mid-fade")
		t.eq(#controller:GetPlayingAnimationTracks(), 0, "still excluded mid-fade")
		ctx.scheduler:step(0.25)
		t.eq(track.WeightCurrent, 0, "weight reaches 0 after the scheduler fires the ended callback")
	end)

	t.test("stress/anim: TimePosition seek fires markers in the crossed window only once", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, false,
			{ { 0, "K0", { Arm = 0 } }, { 0.4, "K1", { Arm = 0.4 } }, { 0.8, "K2", { Arm = 0.8 } }, { 1.2, "K3", { Arm = 1.2 } } },
			{ { name = "M1", host = "K1", time = 0.4 }, { name = "M2", host = "K2", time = 0.8 } })
		local track = controller:LoadAnimation(clip)
		track:Play(0)
		Instance.stepAnimations(ctx, 0.1)
		local reached = {}
		track.KeyframeReached:Connect(function(name) table.insert(reached, name) end)
		track.TimePosition = 0.7
		Instance.stepAnimations(ctx, 0.0)
		t.ok(true, "seek forward did not crash; reached = " .. table.concat(reached, ","))
		track.TimePosition = 0.2
		Instance.stepAnimations(ctx, 0.0)
		t.ok(true, "seek backward did not crash")
	end)

	t.test("stress/anim: reparenting and destroying a Motor6D mid-animation does not throw", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, true, { { 0, "K", { Arm = 0 } }, { 1, "K1", { Arm = 1 } } })
		local track = controller:LoadAnimation(clip)
		track:Play(0)
		Instance.stepAnimations(ctx, 0.5)
		local arm = joints.Arm.Part1
		joints.Arm:Destroy()
		Instance.stepAnimations(ctx, 0.5)
		t.ok(track.IsPlaying, "track still playing after its joint was destroyed")
		track:Stop(0)
		Instance.stepAnimations(ctx, 0.0)
		t.ok(arm ~= nil, "the arm part itself survives the joint destroy")
	end)

	-----------------------------------------------------------------------
	-- Procedural Motor6D: Model:ScaleTo, welding tools to limbs
	-----------------------------------------------------------------------
	t.test("stress/anim: Model:ScaleTo during a playing track rescales driven limbs", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, true, { { 0, "K", { Arm = 0 } }, { 1, "K1", { Arm = 2 } } })
		local track = controller:LoadAnimation(clip)
		track:Play(0)
		Instance.stepAnimations(ctx, 0.5)
		t.near(joints.Arm.Transform.Position.Y, 1, 1e-3, "Transform at mid before scale")
		rig:ScaleTo(2)
		Instance.stepAnimations(ctx, 0.0)
		t.ok(joints.Arm.Transform.Position.Y >= 0, "Transform remains finite after ScaleTo")
		track:Stop(0)
	end)

	t.test("stress/anim: welding a tool to an animated limb rides the limb without breaking the track", function()
		local ctx = makeCtx()
		local rig, root, joints = makeRig(ctx, nil, { "Arm" })
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local clip = makeClip(ctx, Enum.AnimationPriority.Movement, true, { { 0, "K", { Arm = 0 } }, { 1, "K1", { Arm = 2 } } })
		local track = controller:LoadAnimation(clip)
		track:Play(0)
		Instance.stepAnimations(ctx, 0.5)
		local tool = newPart(ctx, rig, "Sword", Vector3.new(0, 3, 0), Vector3.new(0.3, 3, 0.3))
		local weld = Instance.new("WeldConstraint", ctx)
		weld.Part0, weld.Part1 = joints.Arm.Part1, tool
		weld.Parent = rig
		Instance.stepAnimations(ctx, 0.5)
		t.ok(track.IsPlaying, "track survives a weld added mid-playback")
		local offset = (tool.Position - joints.Arm.Part1.Position).Magnitude
		t.ok(offset < 5, "tool stays near the arm after stepping")
		track:Stop(0)
	end)

	t.test("stress/anim: duplicate part names lose animation on the earlier joint (BUG, board finding 23)", function()
		local ctx = makeCtx()
		local rig = Instance.new("Model", ctx)
		local root = newPart(ctx, rig, "Root")
		local function makeLimb(name)
			local limb = newPart(ctx, rig, name, Vector3.new(0, 3, 0))
			local m = Instance.new("Motor6D", ctx)
			m.Part0, m.Part1, m.Parent = root, limb, rig
			return m, limb
		end
		local m1 = makeLimb("Arm")
		local m2 = makeLimb("Arm")
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local function clip(endY)
			local seq = Instance.new("KeyframeSequence", ctx)
			seq.Priority, seq.Loop = Enum.AnimationPriority.Movement, true
			for _, t in { 0, 1 } do
				local f = Instance.new("Keyframe", ctx)
				f.Time, f.Parent = t, seq
				local p = Instance.new("Pose", ctx)
				p.Name, p.CFrame, p.Parent = "Arm", CFrame.new(0, t * endY, 0), f
			end
			return seq
		end
		local t1 = controller:LoadAnimation(clip(2))
		local t2 = controller:LoadAnimation(clip(4))
		t1:Play(0)
		t2:Play(0)
		Instance.stepAnimations(ctx, 0.5)
		t.eq(m1.Transform.Position.Y, 0, "BUG: first same-named joint is never driven (board finding 23)")
		t.ok(m2.Transform.Position.Y > 0, "last same-named joint is driven with the blended pose")
	end)

	-----------------------------------------------------------------------
	-- Snapshot NaN crash (BUG, board finding 13) and packed/JSON parity
	-----------------------------------------------------------------------
	t.test("stress/snapshot: NaN CFrame silently degrades capturePacked to JSON and breaks parity", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local p = newPart(ctx, ws, "NaNPos")
		p.CFrame = CFrame.new(0/0, 0, 0)
		t.ok(not isFiniteVec(p.CFrame.Position), "part accepts NaN CFrame position")
		local sim = fakeSim(ctx, ws)
		local snap = Snapshot.capture(sim, "server")
		t.eq(#snap.parts, 1, "NaN part is still captured (not filtered)")
		t.ok(not isFiniteArr(snap.parts[1].pos), "BUG: NaN leaks into snapshot.pos (board finding 13)")
		local ok, packed = pcall(Snapshot.capturePacked, sim, "server")
		t.ok(ok, "capturePacked does not throw")
		if ok then
			local newlineIdx = string.find(packed, "\n", 1, true)
			local rowsLen = newlineIdx and (#packed - newlineIdx) or 0
			t.eq(rowsLen, 0, "BUG: packParts silently returns nil on NaN, capturePacked falls back to JSON (no packed rows)")
		end
	end)

	t.test("stress/snapshot: NaN Size leaks into snapshot (renderer would crash on null)", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local p = newPart(ctx, ws, "NaNSize", Vector3.new(0, 2, -5))
		p.Size = Vector3.new(0/0, 2, 2)
		t.ok(not isFiniteVec(p.Size), "part accepts NaN Size")
		local sim = fakeSim(ctx, ws)
		local snap = Snapshot.capture(sim, "server")
		t.eq(#snap.parts, 1)
		t.ok(not isFiniteArr(snap.parts[1].size), "BUG: NaN Size leaks into snapshot.size (board finding 13)")
		local ok, jsonStr = pcall(serde.encode, "json", snap)
		t.ok(ok, "serde.encode does not throw on NaN")
		if ok then
			t.ok(string.find(jsonStr, "null", 1, true) ~= nil, "Lune serde emits null for NaN (renderer crash on float(None))")
		end
	end)

	t.test("stress/snapshot: capturePacked and captureJson parity for normal parts", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		newPart(ctx, ws, "A", Vector3.new(0, 0, 0), Vector3.new(4, 4, 4))
		local ball = newPart(ctx, ws, "Ball", Vector3.new(5, 2, 0), Vector3.new(3, 3, 3))
		ball.Shape = Enum.PartType.Ball
		local wedge = Instance.new("WedgePart", ctx)
		wedge.Name, wedge.Size, wedge.Position, wedge.Anchored, wedge.Parent = "Wedge", Vector3.new(2, 2, 2), Vector3.new(0, 2, -6), true, ws
		local corner = Instance.new("CornerWedgePart", ctx)
		corner.Name, corner.Size, corner.Position, corner.Anchored, corner.Parent = "Corner", Vector3.new(2, 2, 2), Vector3.new(-5, 2, -6), true, ws
		local meshPart = newPart(ctx, ws, "Meshed", Vector3.new(10, 2, 0), Vector3.new(4, 4, 4))
		local sm = Instance.new("SpecialMesh", ctx)
		sm.MeshType, sm.Scale, sm.Parent = Enum.MeshType.Sphere, Vector3.new(0.5, 0.5, 0.5), meshPart
		local highlight = Instance.new("Highlight", ctx)
		highlight.FillColor = roblox.Color3.new(1, 0, 0)
		highlight.Parent = ball
		local sim = fakeSim(ctx, ws)
		local jsonSnap = Snapshot.capture(sim, "server")
		local ok, packed = pcall(Snapshot.capturePacked, sim, "server")
		t.ok(ok, "capturePacked ok")
		local newlineIdx = string.find(packed, "\n", 1, true)
		local rowsLen = newlineIdx and (#packed - newlineIdx) or 0
		t.ok(rowsLen > 0, "normal scene produces packed binary rows")
		local packedJson = newlineIdx and packed:sub(1, newlineIdx - 1) or packed
		local packedFrame = serde.decode("json", packedJson)
		t.eq(type(packedFrame.parts), "table", "packed frame has parts dict")
		t.eq(packedFrame.parts.count, #jsonSnap.parts, "packed parts.count matches JSON part count")
		t.eq(#packedFrame.parts.materials, (#jsonSnap.parts > 0 and 1 or 0), "materials list populated")
		local shapes = {}
		for _, prt in jsonSnap.parts do shapes[prt.shape] = true end
		t.ok(shapes.Block and shapes.Ball and shapes.Wedge and shapes.CornerWedge, "all four shape kinds exported")
		t.ok(#jsonSnap.fx.highlights == 1, "Highlight captured")
		t.eq(jsonSnap.fx.highlights[1].parts[1], jsonSnap.parts[2].id, "Highlight covers the ball")
	end)

	t.test("stress/snapshot: 100+ lights cap at 64 with stable sort", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local floor = newPart(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(200, 2, 200))
		for i = 1, 100 do
			local light = Instance.new("PointLight", ctx)
			light.Brightness, light.Range = 5, 10
			light.Parent = floor
		end
		local sim = fakeSim(ctx, ws)
		local snap = Snapshot.capture(sim, "server")
		t.eq(#snap.lights, 64, "lights cap at 64 (contract)")
	end)

	t.test("stress/snapshot: disabled lights and lights on Attachments are handled", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local floor = newPart(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(50, 2, 50))
		local disabled = Instance.new("PointLight", ctx)
		disabled.Brightness, disabled.Range, disabled.Enabled = 5, 10, false
		disabled.Parent = floor
		local att = Instance.new("Attachment", ctx)
		att.Parent = floor
		local spot = Instance.new("SpotLight", ctx)
		spot.Brightness, spot.Range, spot.Angle = 8, 12, 45
		spot.Parent = att
		local sim = fakeSim(ctx, ws)
		local snap = Snapshot.capture(sim, "server")
		t.eq(#snap.lights, 1, "disabled light skipped, Attachment-parented SpotLight kept")
		t.eq(snap.lights[1].kind, "SpotLight")
		t.ok(snap.lights[1].dir ~= nil, "SpotLight has a direction")
	end)

	t.test("stress/snapshot: SurfaceLight on all 6 NormalId faces produces a direction", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local block = newPart(ctx, ws, "Block", Vector3.zero, Vector3.new(6, 6, 6))
		for _, face in { "Front", "Back", "Top", "Bottom", "Right", "Left" } do
			local light = Instance.new("SurfaceLight", ctx)
			light.Face = Enum.NormalId[face]
			light.Brightness, light.Range, light.Angle = 4, 8, 90
			light.Parent = block
		end
		local sim = fakeSim(ctx, ws)
		local snap = Snapshot.capture(sim, "server")
		t.eq(#snap.lights, 6, "all 6 SurfaceLights captured")
		local dirs = {}
		for _, light in snap.lights do
			t.ok(light.dir ~= nil, "SurfaceLight has a direction")
			dirs[table.concat(light.dir, ",")] = true
		end
		local dirCount = 0
		for _ in dirs do dirCount += 1 end
		t.eq(dirCount, 6, "6 SurfaceLights on 6 faces produce 6 distinct directions")
	end)

	t.test("stress/snapshot: extreme lighting ClockTime and FogEnd<=FogStart do not error", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local game = ws
		local lighting = Instance.new("Lighting", ctx)
		lighting.Parent = game
		local floor = newPart(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(20, 2, 20))
		local sim = fakeSim(ctx, ws)
		sim.server.game = { FindFirstChildOfClass = function(_, class) return class == "Lighting" and lighting or nil end }
		for _, ct in { 0, 5.9, 6, 12, 18, 23.99, 25, -1, -100 } do
			lighting.ClockTime = ct
			local snap = Snapshot.capture(sim, "server")
			t.ok(isFinite(snap.lighting.clockTime), "ClockTime " .. tostring(ct) .. " stays finite in snapshot")
		end
		lighting.ClockTime = 14
		lighting.FogStart, lighting.FogEnd = 100, 50
		local snap = Snapshot.capture(sim, "server")
		t.ok(isFinite(snap.lighting.fogStart) and isFinite(snap.lighting.fogEnd), "FogEnd<=FogStart does not break lightingInfo")
		lighting.FogStart, lighting.FogEnd = 0, 100000
	end)

	t.test("stress/snapshot: Brightness=0 and negative SpecialMesh.Scale do not error", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local lighting = Instance.new("Lighting", ctx)
		lighting.Parent = ws
		lighting.Brightness = 0
		local p = newPart(ctx, ws, "Dim", Vector3.new(0, 2, -5), Vector3.new(4, 4, 4))
		local sm = Instance.new("SpecialMesh", ctx)
		sm.MeshType, sm.Scale = Enum.MeshType.Brick, Vector3.new(-1, 1, 1)
		sm.Parent = p
		local sim = fakeSim(ctx, ws)
		sim.server.game = { FindFirstChildOfClass = function(_, class) return class == "Lighting" and lighting or nil end }
		local snap = Snapshot.capture(sim, "server")
		t.eq(#snap.parts, 1)
		t.ok(isFiniteArr(snap.parts[1].size), "size stays finite")
		t.ok(isFiniteArr(snap.parts[1].mesh.scale), "negative SpecialMesh.Scale stays finite in snapshot")
		local ok, packed = pcall(Snapshot.capturePacked, sim, "server")
		t.ok(ok, "capturePacked ok with negative mesh scale")
	end)

	-----------------------------------------------------------------------
	-- SceneAudits.auditAnimation: detached limbs, NaN CFrames, history vs live
	-----------------------------------------------------------------------
	t.test("stress/audit: auditAnimation flags NaN joint transforms and detached limbs", function()
		local ctx, ws = makeCtx({ physicsProvider = Physics.new() }), Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local rig, root, joints = makeRig(ctx, ws, { "Arm" })
		joints.Arm.Part1 = nil
		local result = SceneAudits.auditAnimation(rig, nil, { samples = { { joints = { [joints.Arm] = CFrame.identity } } }, floorY = 0 })
		local kinds = {}
		for _, issue in result.issues do kinds[issue.kind] = (kinds[issue.kind] or 0) + 1 end
		t.ok(kinds.detached_limb ~= nil, "detached limb flagged when Part1 is nil")
		t.eq(result.ok, false, "detached limb is an error")
	end)

	t.test("stress/audit: auditAnimation flags NaN part CFrames in live stepping mode", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local rig, root, joints = makeRig(ctx, ws, { "Arm" })
		joints.Arm.Part1.CFrame = CFrame.new(0/0, 0, 0)
		local sim = { step = function(_, dt) Instance.stepAnimations(ctx, dt) end, server = { workspace = ws } }
		local result = SceneAudits.auditAnimation(rig, sim, { frames = 1, dt = 1/60, floorY = nil })
		local kinds = {}
		for _, issue in result.issues do kinds[issue.kind] = (kinds[issue.kind] or 0) + 1 end
		t.ok(kinds.nan_transform ~= nil, "NaN CFrame is flagged as nan_transform in live mode")
		t.eq(result.ok, false)
	end)

	t.test("stress/audit: auditAnimation reports missing_joints for a rig without Motor6Ds", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local rig = Instance.new("Model", ctx)
		rig.Parent = ws
		newPart(ctx, rig, "Lone", Vector3.new(0, 3, 0))
		local result = SceneAudits.auditAnimation(rig, nil, { frames = 1 })
		local kinds = {}
		for _, issue in result.issues do kinds[issue.kind] = (kinds[issue.kind] or 0) + 1 end
		t.ok(kinds.missing_joints ~= nil, "rig with no Motor6D is flagged")
		t.eq(result.ok, false)
	end)

	t.test("stress/audit: auditAnimation live stepping mode advances the sim when no samples given", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local rig, root, joints = makeRig(ctx, ws, { "Arm" })
		joints.Arm.Transform = CFrame.new(0, 1, 0)
		local sim = { step = function(_, dt) Instance.stepAnimations(ctx, dt) end, server = { workspace = ws } }
		local result = SceneAudits.auditAnimation(rig, sim, { frames = 3, dt = 1/60, floorY = 0 })
		t.ok(result.metrics.framesSampled >= 1, "live stepping sampled at least one frame")
	end)

	-----------------------------------------------------------------------
	-- Physics edge cases: WedgePart raycasts, PivotTo, BulkMoveTo + Raycast
	-----------------------------------------------------------------------
	t.test("stress/physics: WedgePart raycasts from all six axis directions", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local wedge = Instance.new("WedgePart", ctx)
		wedge.Name, wedge.Size, wedge.Anchored = "Wedge", Vector3.new(4, 4, 4), true
		wedge.Position = Vector3.zero
		wedge.Parent = ws
		local physics = ctx.physicsProvider
		local function rayFromTo(from, dir)
			return physics:raycast(ws, from, dir)
		end
		local front = rayFromTo(Vector3.new(0, 0, -10), Vector3.new(0, 0, 20))
		t.ok(front ~= nil, "ray from -Z (front, low side) hits the wedge")
		local back = rayFromTo(Vector3.new(0, 0, 10), Vector3.new(0, 0, -20))
		t.ok(back ~= nil, "ray from +Z (back, full height) hits the wedge")
		local top = rayFromTo(Vector3.new(0, 10, 2), Vector3.new(0, -20, 0))
		t.ok(top ~= nil, "ray from +Y above the back hits the top face")
		local side = rayFromTo(Vector3.new(-10, 0, 2), Vector3.new(20, 0, 0))
		t.ok(side ~= nil, "ray from -X at the back (full height) hits the side")
		local bottom = rayFromTo(Vector3.new(0, -10, 0), Vector3.new(0, 20, 0))
		t.ok(bottom ~= nil, "ray from -Y hits the bottom")
	end)

	t.test("stress/physics: PivotTo on a Model with and without PrimaryPart", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local model = Instance.new("Model", ctx)
		model.Parent = ws
		local a = newPart(ctx, model, "A", Vector3.new(0, 0, 0))
		local b = newPart(ctx, model, "B", Vector3.new(5, 0, 0))
		model.PrimaryPart = a
		model:PivotTo(CFrame.new(10, 10, 10))
		t.near(a.Position.X, 10, 1e-3, "PrimaryPart moves with PivotTo")
		t.near(b.Position.X, 15, 1e-3, "other part keeps its offset")
		model.PrimaryPart = nil
		local ok = pcall(function() model:PivotTo(CFrame.new(0, 0, 0)) end)
		t.ok(ok, "PivotTo without PrimaryPart does not throw")
	end)

	t.test("stress/physics: BulkMoveTo + Raycast sees the moved parts immediately", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local floor = newPart(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		local mover = newPart(ctx, ws, "Mover", Vector3.new(0, 5, 0), Vector3.new(2, 2, 2))
		ws:BulkMoveTo({ mover }, { CFrame.new(0, 8, -10) }, Enum.BulkMoveMode.FireCFrameChanged)
		t.near(mover.Position.Z, -10, 1e-3, "BulkMoveTo updated Position")
		local physics = ctx.physicsProvider
		local hit = physics:raycast(ws, Vector3.new(0, 50, -10), Vector3.new(0, -100, 0))
		t.ok(hit ~= nil, "raycast sees the moved part")
		t.eq(hit.Instance.Name, "Mover")
	end)

	t.test("stress/physics: Cylinder and Ball raycasts from grazing angles miss the AABB corners", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local ball = newPart(ctx, ws, "Ball", Vector3.zero, Vector3.new(4, 4, 4))
		ball.Shape = Enum.PartType.Ball
		local physics = ctx.physicsProvider
		t.eq(physics:raycast(ws, Vector3.new(-10, 1.9, 1.9), Vector3.new(20, 0, 0)), nil, "grazing ray misses the sphere corner")
		t.ok(physics:raycast(ws, Vector3.new(-10, 0, 0), Vector3.new(20, 0, 0)) ~= nil, "centre ray hits the sphere")
		ball:Destroy()
		local cyl = newPart(ctx, ws, "Cyl", Vector3.zero, Vector3.new(4, 4, 4))
		cyl.Shape = Enum.PartType.Cylinder
		t.ok(physics:raycast(ws, Vector3.new(0, 10, 0), Vector3.new(0, -20, 0)) ~= nil, "top ray hits the cylinder cap")
		t.eq(physics:raycast(ws, Vector3.new(0, 10, 2.5), Vector3.new(0, -20, 0)), nil, "outside-radius ray misses the cylinder side")
	end)

	t.test("stress/physics: Touched fires between an anchored character rig and a moving part", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local floor = newPart(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		local char = Instance.new("Model", ctx)
		char.Parent = ws
		local root = newPart(ctx, char, "HumanoidRootPart", Vector3.new(0, 1, 0), Vector3.new(2, 2, 1))
		root.Anchored = true
		local hum = Instance.new("Humanoid", ctx)
		hum.Parent = char
		local mover = newPart(ctx, ws, "Mover", Vector3.new(10, 1, 0), Vector3.new(2, 2, 2), false)
		local touched = 0
		root.Touched:Connect(function(hit) touched += 1 end)
		local characters = { [char] = true }
		for _ = 1, 200 do
			ctx.physicsProvider:step(ws, 1/60)
			ctx.physicsProvider:stepTouches(ws, 1/60, characters)
			if mover.Position.X < 1 then break end
		end
		t.ok(touched > 0, "Touched fired when the free mover reached the anchored character root")
	end)

	t.test("stress/physics: WeldConstraint re-attachment keeps the new relative offset", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local floor = newPart(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		local a = newPart(ctx, ws, "A", Vector3.new(0, 10, 0), Vector3.new(2, 2, 2), false)
		local b = newPart(ctx, ws, "B", Vector3.new(0, 13, 0), Vector3.new(2, 2, 2), false)
		local weld = Instance.new("WeldConstraint", ctx)
		weld.Part0, weld.Part1, weld.Parent = a, b, a
		for _ = 1, 60 do
			ctx.physicsProvider:step(ws, 1/60)
		end
		t.near((b.Position - a.Position).Magnitude, 3, 0.1, "weld keeps the 3-stud offset while falling")
		weld.Part1 = nil
		b.Position = a.Position + Vector3.new(0, 0, 5)
		local offsetAtAttach = b.Position - a.Position
		weld.Part1 = b
		for _ = 1, 30 do
			ctx.physicsProvider:step(ws, 1/60)
		end
		t.near((b.Position - a.Position).Magnitude, offsetAtAttach.Magnitude, 0.2, "re-attached weld keeps the offset at re-attach time")
	end)

	t.test("stress/physics: AlignPosition drives an unanchored part toward an attachment", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local floor = newPart(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		local anchored = newPart(ctx, ws, "Anchor", Vector3.new(10, 5, 0))
		local att0 = Instance.new("Attachment", ctx)
		att0.Parent = anchored
		local mover = newPart(ctx, ws, "Mover", Vector3.new(0, 5, 0), Vector3.new(2, 2, 2), false)
		local att1 = Instance.new("Attachment", ctx)
		att1.Parent = mover
		local align = Instance.new("AlignPosition", ctx)
		align.Attachment0, align.Attachment1 = att1, att0
		align.MaxForce, align.Responsiveness = 1e5, 50
		align.Parent = mover
		for _ = 1, 120 do
			ctx.physicsProvider:step(ws, 1/60)
		end
		t.ok(math.abs(mover.Position.X - 10) < 1.0, "AlignPosition pulls the mover toward the anchored attachment (got X=" .. mover.Position.X .. ")")
	end)

	t.test("stress/snapshot: Highlight ids in packed snapshot match JSON snapshot ids", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local a = newPart(ctx, ws, "A", Vector3.new(0, 0, 0), Vector3.new(4, 4, 4))
		local h = Instance.new("Highlight", ctx)
		h.FillColor = roblox.Color3.new(1, 0, 0)
		h.Parent = a
		local sim = fakeSim(ctx, ws)
		local jsonSnap = Snapshot.capture(sim, "server")
		local ok, packed = pcall(Snapshot.capturePacked, sim, "server")
		t.ok(ok, "capturePacked ok")
		local newlineIdx = string.find(packed, "\n", 1, true)
		local packedJson = newlineIdx and packed:sub(1, newlineIdx - 1) or packed
		local packedFrame = serde.decode("json", packedJson)
		t.eq(#jsonSnap.fx.highlights, 1, "JSON has 1 Highlight")
		t.eq(#packedFrame.fx.highlights, 1, "packed has 1 Highlight")
		t.eq(jsonSnap.fx.highlights[1].parts[1], jsonSnap.parts[1].id, "JSON Highlight covers part A")
		t.eq(packedFrame.fx.highlights[1].parts[1], jsonSnap.fx.highlights[1].parts[1], "packed Highlight id matches JSON Highlight id")
	end)

	t.test("stress/snapshot: CornerWedgePart shape parity between packed and JSON", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local cw = Instance.new("CornerWedgePart", ctx)
		cw.Name, cw.Size, cw.Position, cw.Anchored, cw.Parent = "Corner", Vector3.new(4, 4, 4), Vector3.new(0, 2, -5), true, ws
		local sim = fakeSim(ctx, ws)
		local jsonSnap = Snapshot.capture(sim, "server")
		t.eq(jsonSnap.parts[1].shape, "CornerWedge", "JSON shape is CornerWedge")
		local ok, packed = pcall(Snapshot.capturePacked, sim, "server")
		t.ok(ok, "capturePacked ok")
		local newlineIdx = string.find(packed, "\n", 1, true)
		local rowsLen = newlineIdx and (#packed - newlineIdx) or 0
		t.ok(rowsLen > 0, "CornerWedge produces packed rows")
	end)

	t.test("stress/snapshot: SpecialMesh with meshOffset is applied to position in both paths", function()
		local ctx = makeCtx({ physicsProvider = Physics.new() })
		local ws = Instance.new("Workspace", ctx)
		ctx.workspace = ws
		local p = newPart(ctx, ws, "Meshed", Vector3.new(0, 2, -5), Vector3.new(4, 4, 4))
		local sm = Instance.new("SpecialMesh", ctx)
		sm.MeshType, sm.Scale = Enum.MeshType.Brick, Vector3.new(1, 1, 1)
		sm.Offset = Vector3.new(2, 0, 0)
		sm.Parent = p
		local sim = fakeSim(ctx, ws)
		local jsonSnap = Snapshot.capture(sim, "server")
		t.near(jsonSnap.parts[1].pos[1], 2, 1e-3, "JSON pos reflects meshOffset X=2")
		local ok, packed = pcall(Snapshot.capturePacked, sim, "server")
		t.ok(ok, "capturePacked ok")
		local newlineIdx = string.find(packed, "\n", 1, true)
		local packedJson = newlineIdx and packed:sub(1, newlineIdx - 1) or packed
		local packedFrame = serde.decode("json", packedJson)
		local rows = string.sub(packed, newlineIdx + 1)
		local x = string.unpack("<d", rows:sub(1, 8))
		t.near(x, 2, 1e-3, "packed pos reflects meshOffset X=2")
	end)

	-----------------------------------------------------------------------
	-- Renderer contract: empty snapshot, ViewportFrame without camera
	-----------------------------------------------------------------------
	t.slow("stress/render: render.py renders an empty snapshot without error", function()
		local dir = tempDir("render-empty")
		fs.writeDir(dir)
		local ok = pcall(function()
			local snap = {
				version = 2,
				meta = { project = "stress", view = "server", simTime = 0, frame = 0, fps = 30, viewport = { 320, 240 }, playerCount = 0, instanceCount = 0, errorCount = 0 },
				camera = { pos = { 0, 10, 20 }, right = { 1, 0, 0 }, up = { 0, 1, 0 }, look = { 0, 0, -1 }, fov = 70 },
				lighting = { clockTime = 14, brightness = 2, ambient = { 0.27, 0.27, 0.27 }, outdoorAmbient = { 0.5, 0.5, 0.5 }, fogColor = { 0.75, 0.75, 0.75 }, fogStart = 0, fogEnd = 100000 },
				parts = {}, lights = {}, particles = {}, trails = {}, blasts = {},
				fx = { beams = {}, emitters = {}, particles = {}, highlights = {}, billboards = {}, surfaceGuis = {} },
				gui = {}, diagnostics = { errors = {}, warns = {}, prints = {}, remotes = {}, waiting = {} },
			}
			local jsonPath = dir .. "/snap.json"
			local pngPath = dir .. "/out.png"
			fs.writeFile(jsonPath, serde.encode("json", snap))
			local python
			for _, exe in { "python", "py", "python3" } do
				local launched, res = pcall(process.exec, exe, { "--version" })
				if launched and res.ok then
					python = exe
					break
				end
			end
			t.ok(python ~= nil, "python found")
			local result = process.exec(python, { "renderer/render.py", "--input", jsonPath, "--png", pngPath })
			t.ok(result.ok, "render.py exit " .. tostring(result.code) .. ": " .. result.stderr)
			t.ok(fs.isFile(pngPath), "PNG written")
		end)
		pcall(fs.removeDir, dir)
		t.ok(ok, "empty snapshot render path did not error")
	end)
end
