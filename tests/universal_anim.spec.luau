--!nonstrict
local fs = require("@lune/fs")
local process = require("@lune/process")
local D = require("../src/core/Datatypes")
local Instance = require("../src/core/Instance")
local Scheduler = require("../src/core/Scheduler")
local Physics = require("../src/engine/Physics")
local SceneAudits = require("../src/engine/SceneAudits")
local SimWorld = require("../src/engine/SimWorld")
local V, V2, CF, E = D.Vector3, D.Vector2, D.CFrame, D.Enum

local function scene(gravity)
	local physics = Physics.new()
	local ctx = {scheduler=Scheduler.new(), physicsProvider=physics, profiler={}}
	local ws = Instance.new("Workspace",ctx)
	ws.Gravity = gravity or 0
	ctx.workspace = ws
	return ws, function(dt, count)
		for _ = 1, count or 1 do
			Instance.stepAnimations(ctx,dt)
			physics:step(ws,dt)
			ctx.scheduler:step(dt)
		end
	end
end

local function new(class, parent, name)
	local obj = Instance.new(class,parent.__ctx)
	if name then obj.Name = name end
	if obj:IsA("BasePart") then obj.CanCollide, obj.Size = false, V.one end
	obj.Parent = parent
	return obj
end

local function attach(parent, cf)
	local att = new("Attachment",parent)
	att.CFrame = cf or CF.identity
	return att
end

local function joint(class, a, b)
	local j = new(class,a)
	j.Attachment0, j.Attachment1 = a,b
	return j
end

local function pose(parent, name, cf)
	local p = new("Pose",parent,name)
	p.CFrame = cf or CF.identity
	return p
end

local function track(animator, build)
	local seq = Instance.new("KeyframeSequence",animator.__ctx)
	seq.Loop = true
	for time = 0,1 do
		local kf = new("Keyframe",seq)
		kf.Time = time
		build(kf,time)
	end
	return animator:LoadAnimation(seq)
end

local function world(opts, fn)
	local root = string.format("%s/rbxsim_anim_%d_%d",(process.env.TEMP or process.env.TMP or "."):gsub("\\","/"),os.time(),math.random(1,1e8))
	fs.writeDir(root)
	fs.writeFile(root.."/default.project.json",'{"name":"Rig","tree":{"$className":"DataModel"}}')
	local sim = SimWorld.boot(root,opts)
	local ok, err = pcall(fn,sim)
	sim:destroy()
	fs.removeDir(root)
	if not ok then error(err,0) end
end

return function(t)
	local function same(actual, expected)
		t.ok((actual - expected).Magnitude < 1e-3,tostring(actual).." differs from "..tostring(expected))
	end
	local function frame(actual, expected)
		same(actual.Position,expected.Position)
		same(actual.UpVector,expected.UpVector)
		same(actual.RightVector,expected.RightVector)
	end

	t.test("LinearVelocity projects PlaneVelocity in each reference frame without cancelling gravity",function()
		for _, space in {"World","Attachment0","Attachment1"} do
			local ws, step = scene(10)
			local root, ref = new("Part",ws), new("Part",ws)
			ref.Anchored = true
			local a = attach(attach(root,CF.Angles(0,math.pi/2,0)))
			local b = attach(ref,CF.Angles(0,-math.pi/2,0))
			local drive = joint("LinearVelocity",a,b)
			drive.RelativeTo = E.ActuatorRelativeTo[space]
			drive.VelocityConstraintMode = E.VelocityConstraintMode.Plane
			drive.PrimaryTangentAxis, drive.SecondaryTangentAxis = V.xAxis,V.zAxis
			drive.PlaneVelocity, drive.MaxForce = V2.new(3,4),45000
			local target = if space == "World" then V.new(3,0,4)
				elseif space == "Attachment0" then V.new(4,0,-3) else V.new(-4,0,3)
			step(.1,10)
			same(root.AssemblyLinearVelocity,target - V.yAxis*10)
			same(root.Position,target - V.yAxis*5.5)
			drive.Enabled = false
			drive.PlaneVelocity = V2.zero
			step(.1)
			same(root.AssemblyLinearVelocity,target - V.yAxis*11)
		end
	end)

	t.test("Tilted plane and line drives retain the unconstrained components of a fall",function()
		local ws, step = scene(20)
		local part = new("Part",ws)
		local a = attach(part,CF.Angles(.4,-.7,.5))
		local drive = joint("LinearVelocity",a,nil)
		drive.RelativeTo = E.ActuatorRelativeTo.Attachment0
		drive.VelocityConstraintMode = E.VelocityConstraintMode.Plane
		drive.PlaneVelocity, drive.ForceLimitsEnabled = V2.new(4,-2),false
		local normal = a.WorldAxis:Cross(a.WorldSecondaryAxis)
		local start = V.new(2,1,-1)
		part.AssemblyLinearVelocity = start
		step(.25)
		local projected = normal * (start - V.yAxis*5):Dot(normal) + a.WorldAxis*4 - a.WorldSecondaryAxis*2
		same(part.AssemblyLinearVelocity,projected)
		drive.VelocityConstraintMode = E.VelocityConstraintMode.Line
		drive.LineVelocity = -6
		step(.25)
		local falling = projected - V.yAxis*5
		same(part.AssemblyLinearVelocity,falling + a.WorldAxis*(-6-falling:Dot(a.WorldAxis)))
		drive.Attachment0 = nil
		local before = part.AssemblyLinearVelocity
		step(.25)
		same(part.AssemblyLinearVelocity,before - V.yAxis*5)
	end)

	t.test("LinearVelocity bounds assembly impulse in Vector, Line and Plane modes",function()
		local ws, step = scene()
		local root, child, ref = new("Part",ws),new("Part",ws),new("Part",ws)
		ref.Anchored = true
		local weld = new("WeldConstraint",root)
		weld.Part0, weld.Part1 = root,child
		local a,b = attach(child,CF.Angles(0,0,math.pi/2)),attach(ref,CF.Angles(0,math.pi/2,0))
		local drive = joint("LinearVelocity",a,b)
		local m = root.AssemblyMass
		t.near(m,root.Mass + child.Mass)
		drive.VectorVelocity, drive.MaxForce = V.new(6,8,0), 2*m
		step(.5)
		same(root.AssemblyLinearVelocity,V.new(.6,.8,0))
		root.AssemblyLinearVelocity = V.zero
		drive.ForceLimitMode, drive.MaxAxesForce = E.ForceLimitMode.PerAxis,V.new(1,3,0)*m
		drive.RelativeTo = E.ActuatorRelativeTo.Attachment0
		step(1)
		same(root.AssemblyLinearVelocity,V.new(-3,1,0))
		drive.RelativeTo, drive.VelocityConstraintMode = E.ActuatorRelativeTo.Attachment1,E.VelocityConstraintMode.Line
		drive.LineDirection, drive.LineVelocity = V.xAxis*3,8
		step(.5)
		same(root.AssemblyLinearVelocity,V.new(-3,1,-1))
		drive.ForceLimitsEnabled = false
		step(.1)
		same(root.AssemblyLinearVelocity,V.new(-3,1,-8))
		drive.ForceLimitsEnabled = true
		drive.VelocityConstraintMode = E.VelocityConstraintMode.Plane
		drive.PlaneVelocity, drive.MaxPlanarAxesForce = V2.new(2,-4),V2.new(2*m,m)
		step(.5)
		same(root.AssemblyLinearVelocity,V.new(-3,.5,-7))
		drive.Attachment1 = nil
		step(.1)
		same(root.AssemblyLinearVelocity,V.new(-3,.5,-7))
		drive.RelativeTo = E.ActuatorRelativeTo.World
		drive.PrimaryTangentAxis, drive.SecondaryTangentAxis = V.zero,V.zero
		step(.1)
		same(root.AssemblyLinearVelocity,V.new(-3,.5,-7))
	end)

	t.test("Bone bind and posed chains remain live under reparenting, rotation and deep nesting",function()
		local ws = scene()
		local mesh = new("MeshPart",ws)
		mesh.CFrame = CF.new(5,3,-7)*CF.Angles(.2,.3,.1)
		local parent, bind, posed = mesh, mesh.CFrame, mesh.CFrame
		for i=1,64 do
			local bone = new("Bone",parent,"Link"..i)
			t.eq(bone.Transform,CF.identity)
			t.eq(bone.CFrame,CF.identity)
			bone.CFrame = CF.new(0,.1,0)*CF.Angles(.01,0,0)
			bone.Transform = CF.Angles(0,.025,.02)*CF.new(0,0,.03)
			bind, posed = bind * bone.CFrame, posed * bone.CFrame * bone.Transform
			frame(bone.TransformedCFrame,bone.CFrame * bone.Transform)
			parent = bone
		end
		frame(parent.WorldCFrame,bind)
		frame(parent.TransformedWorldCFrame,posed)
		same(parent.WorldPosition,bind.Position)
		same(parent.WorldAxis,bind.RightVector)
		same(parent.WorldSecondaryAxis,bind.UpVector)
		local x = attach(parent,CF.Angles(0,0,.2))
		local y = attach(x,CF.new(2,0,0))
		frame(y.WorldCFrame,posed*x.CFrame*y.CFrame)
		local props = mesh.__props
		mesh.CFrame += V.xAxis
		t.ok(rawequal(mesh.__props,props) and rawget(props,"Position") == nil)
		same(y.WorldPosition,(posed*x.CFrame*y.CFrame).Position + V.xAxis)
		x.Parent = mesh
		y.Axis = V.yAxis
		same(y.WorldAxis,(mesh.CFrame*x.CFrame).UpVector)
		same(y.WorldSecondaryAxis,(mesh.CFrame*x.CFrame).RightVector * -1)
		y.WorldPosition = V.new(1,2,3)
		same(y.WorldPosition,V.new(1,2,3))
		t.throws(function() parent.TransformedWorldCFrame = CF.identity end,"read only")
	end)

	t.test("Nested AnimationConstraint solves from the root with either polarity and follows rebinding",function()
		for _, reversed in {false,true} do
			local ws, step = scene()
			local rig = new("Model",ws)
			local limb, root = new("Part",rig,"Leg"),new("Part",rig,"Root")
			rig.PrimaryPart, root.Anchored = root,true
			local origin = CF.new(7,5,-2)*CF.Angles(.3,.4,.5)
			root.CFrame = origin
			local hub = attach(root,CF.new(1,0,2)*CF.Angles(0,.5,0))
			local a = attach(hub,CF.new(0,1,0))
			local b = attach(attach(limb,CF.Angles(-.3,0,.2)),CF.new(.2,-.4,.1))
			local j = joint("AnimationConstraint",if reversed then b else a,if reversed then a else b)
			j.Transform = CF.new(.5,0,.8)*CF.Angles(-.4,.2,.3)
			local function check()
				step(1/60)
				frame(j.Attachment0.WorldCFrame*j.Transform,j.Attachment1.WorldCFrame)
				frame(root.CFrame,origin)
			end
			check()
			hub.CFrame *= CF.Angles(0,-.8,0)
			check()
			root.Anchored = false
			check()
			local nextRoot = new("Part",rig,"Next")
			nextRoot.Anchored, nextRoot.CFrame = true,CF.new(3,9,1)
			hub.Parent = nextRoot
			check()
			t.eq(limb.AssemblyRootPart,nextRoot)
			t.eq(root:GetJoints(),{})
		end
	end)

	t.test("Reversed multi-link rigs bind poses and reconstruct recorded samples outward from the root",function()
		local ws, step = scene()
		local rig = new("Model",ws)
		local root, arm, hand = new("Part",rig,"Root"),new("Part",rig,"Arm"),new("Part",rig,"Hand")
		rig.PrimaryPart, root.Anchored = root,true
		local wrist = joint("AnimationConstraint",attach(hand),attach(arm,CF.new(1,0,0)))
		local shoulder = joint("AnimationConstraint",attach(arm),attach(root,CF.new(0,1,0)))
		local animator = new("Animator",new("AnimationController",rig))
		local clip = track(animator,function(k)
			pose(pose(k,"Arm",CF.new(0,1,0)),"Hand",CF.new(2,0,0))
		end)
		clip:Play(0)
		step(.1)
		t.near(shoulder.Transform.Y,1)
		t.near(wrist.Transform.X,2)
		frame(shoulder.Attachment0.WorldCFrame*shoulder.Transform,shoulder.Attachment1.WorldCFrame)
		frame(wrist.Attachment0.WorldCFrame*wrist.Transform,wrist.Attachment1.WorldCFrame)
		local report = SceneAudits.auditAnimation(rig,nil,{samples={
			{parts={[root]=CF.new(7,4,0)},joints={[wrist]=CF.new(3,0,0),[shoulder]=CF.new(0,2,0)}},
		}})
		t.ok(report.ok,report.summary)
		t.near(report.metrics.maxDetachStuds,0)
	end)

	t.test("Mixed animator blends duplicate bone names by branch and restores idle poses on fade",function()
		local ws, step = scene()
		local rig = new("Model",ws)
		local animator = new("Animator",new("AnimationController",rig))
		local mesh = new("MeshPart",rig)
		mesh.Anchored = true
		local left, right = new("Bone",mesh,"Left"),new("Bone",mesh,"Right")
		local l, r = new("Bone",left,"Tip"),new("Bone",right,"Tip")
		local motor = new("Motor6D",rig)
		motor.Part0, motor.Part1 = mesh,new("Part",rig,"Wing")
		local ac = joint("AnimationConstraint",attach(mesh),attach(new("Part",rig,"Fin")))
		local idle = track(animator,function(k)
			pose(pose(k,"Left"),"Tip",CF.new(1,0,0))
			pose(pose(k,"Right"),"Tip",CF.new(3,0,0))
			pose(k,"Wing",CF.new(0,1,0))
			pose(k,"Fin",CF.new(0,2,0))
		end)
		idle.Priority = E.AnimationPriority.Idle
		idle:Play(0)
		step(.1)
		t.eq(l.Transform.X,1)
		t.eq(r.Transform.X,3)
		t.eq(motor.Transform.Y,1)
		t.eq(ac.Transform.Y,2)
		local a = track(animator,function(k) pose(k,"Tip",CF.new(5,0,0)) end)
		local b = track(animator,function(k) pose(k,"Tip",CF.new(9,0,0)) end)
		a:Play(0,.25)
		b:Play(0,.75)
		step(.1)
		t.near(l.Transform.X,8)
		t.eq(l.Transform,r.Transform)
		b:Stop(0)
		a:AdjustWeight(1,0)
		a:Stop(.2)
		step(.1)
		t.near(l.Transform.X,2.5)
		step(.1)
		t.eq(l.Transform.X,1)
		t.eq(r.Transform.X,3)
		idle:Stop(0)
		t.eq(l.Transform,CF.identity)
		t.eq(r.Transform,CF.identity)
	end)

	t.test("Server Bone poses reach arriving and joining clients and survive a local override",function()
		world({players=1},function(sim)
			local first = sim:getClient(1)
			local rig = new("Model",sim.server.workspace,"Serpent")
			local animator = new("Animator",new("AnimationController",rig))
			local mesh = new("MeshPart",rig)
			mesh.Anchored = true
			local bone = new("Bone",new("Bone",mesh,"Spine"),"Tail")
			bone.Transform = CF.new(1,0,0)
			sim:step(.1)
			local copy = first.serverToClient[bone]
			t.eq(copy.Transform.X,1)
			t.eq(rawget(copy,"__serverPose"),bone.Transform)
			local serverTrack = track(animator,function(k,time) pose(k,"Tail",CF.new(10*time,0,0)) end)
			serverTrack:Play(0)
			sim:step(.2)
			t.near(copy.Transform.X,2)
			local late = sim:addPlayer("Joiner")
			local other = late.serverToClient[bone]
			t.eq(rawget(other,"__serverPose"),bone.Transform)
			local localTrack = track(late.serverToClient[animator],function(k) pose(k,"Tail",CF.new(20,0,0)) end)
			localTrack:Play(0)
			sim:step(.1)
			t.near(other.Transform.X,20)
			t.eq(copy.Transform,bone.Transform)
			t.eq(rawget(other,"__serverPose"),bone.Transform)
			serverTrack:Stop(0)
			bone.Transform = CF.new(6,0,0)
			sim:step(.1)
			t.near(other.Transform.X,20)
			t.near(copy.Transform.X,6)
			localTrack:Stop(0)
			t.eq(other.Transform,bone.Transform)
			sim:assertNoErrors()
		end)
	end)

	t.test("Animation audit inspects live and recorded chains and isolates non-finite bones",function()
		local ws = scene()
		local mesh = new("MeshPart",ws)
		local neck = new("Bone",mesh,"Neck")
		local jaw = new("Bone",neck,"Jaw")
		local n = 0
		local sim = {step=function()
			n += 1
			jaw.Transform = CF.new(0,n*.25,0)*CF.Angles(math.rad(15*n),0,0)
		end}
		local live = SceneAudits.auditAnimation(mesh,sim,{frames=3})
		t.ok(live.ok,live.summary)
		t.eq(live.bonesTracked,2)
		t.eq(live.jointsTracked,2)
		t.near(live.maxBoneStepDeg,15,.01)
		t.near(live.maxBoneStepStuds,.25)
		local invalid = CF.new(0/0,0,0)
		local result = SceneAudits.auditAnimation(mesh,nil,{samples={
			{joints={[jaw]=CF.identity}},
			{bones={[jaw:GetFullName()]=CF.new(2,0,0)*CF.Angles(0,math.pi/2,0)}},
			{bones={Neck=invalid}},{bones={Neck=invalid}},
		},maxBoneStepStuds=1})
		local kinds = {}
		for _, issue in result.issues do kinds[issue.kind] = issue end
		t.ok(kinds.joint_snap and kinds.joint_shift and kinds.nan_transform)
		t.eq(kinds.nan_transform.path,neck:GetFullName())
		t.eq(result.nonFiniteBones,1)
		t.near(result.metrics.maxJointStepDeg,90,.01)
		t.near(result.metrics.maxJointStepStuds,2)
	end)

	t.test("All pose curves and directions use outgoing keys and preserve elastic overshoot",function()
		local ws, step = scene()
		local rig = new("Model",ws)
		local animator = new("Animator",new("AnimationController",rig))
		local mesh = new("MeshPart",rig)
		mesh.Anchored = true
		local bone = new("Bone",mesh,"Pivot")
		local expected = {
			Linear={.25,.25,.25}, Constant={0,0,0},
			Cubic={.578125,.015625,.0625}, CubicV2={.015625,.578125,.0625},
			Bounce={.02734375,.47265625,.1171875}, Elastic={-.00552427,.91161165,-.0078125},
		}
		for style, values in expected do
			for i, dir in {"In","Out","InOut"} do
				local tr = track(animator,function(k,time)
					local p = pose(k,"Pivot",CF.new(time,0,0)*CF.Angles(0,0,time))
					if time == 0 then
						p.EasingStyle, p.EasingDirection = E.PoseEasingStyle[style], E.PoseEasingDirection[dir]
					else
						local last = new("Keyframe",k.Parent)
						last.Time = 2
						pose(last,"Pivot",CF.new(2,0,0))
					end
				end)
				tr:Play(0)
				step(.125)
				if style == "Elastic" and dir == "Out" then t.ok(bone.Transform.X > 1.3) end
				step(.125)
				t.near(bone.Transform.X,values[i],1e-4,style.." "..dir)
				if style == "Constant" then
					step(.749)
					frame(bone.Transform,CF.identity)
					step(.001)
					frame(bone.Transform,CF.new(1,0,0)*CF.Angles(0,0,1))
				end
				tr:Stop(0)
			end
		end
	end)

	local function mechanism(class)
		local ws, step = scene(12)
		local base, link = new("Part",ws), new("Part",ws)
		base.Anchored = true
		base.CFrame = CF.new(5,8,2) * CF.Angles(0,math.pi/2,0)
		local a = attach(attach(base,CF.new(0,1,0)),CF.new(0,.5,0))
		local offset = CF.new(0,-2,.25)*CF.Angles(.3,0,.1)
		local b = attach(attach(link,offset),CF.new(0,.3,0))
		link.CFrame = a.WorldCFrame * (offset*b.CFrame):Inverse()
		return joint(class,a,b),link,a,b,step
	end

	t.test("Hinge motor and servo honor pivot offsets, torque, angular speed and both limits",function()
		local j, part, a, b, step = mechanism("HingeConstraint")
		j.ActuatorType, j.AngularVelocity = E.ActuatorType.Motor,math.pi/2
		j.MotorMaxTorque = 0
		step(.1)
		t.near(j.CurrentAngle,0,.001)
		j.MotorMaxTorque = .1
		step(.1)
		t.ok(j.CurrentAngle > 0 and j.CurrentAngle < 1)
		j.MotorMaxTorque = 1e6
		local first = j.CurrentAngle
		step(.05,10)
		t.near(j.CurrentAngle,45+first,.01)
		frame(b.WorldCFrame,a.WorldCFrame * CF.Angles(math.rad(j.CurrentAngle),0,0))
		j.LimitsEnabled, j.LowerAngle, j.UpperAngle = true,-20,60
		step(.05,10)
		t.near(j.CurrentAngle,60,.001)
		same(part.AssemblyAngularVelocity,V.zero)
		j.ActuatorType, j.TargetAngle = E.ActuatorType.Servo,-90
		j.AngularSpeed, j.ServoMaxTorque = math.pi,0
		step(.1)
		t.near(j.CurrentAngle,60,.001)
		j.ServoMaxTorque = 1e6
		step(.1)
		t.near(j.CurrentAngle,42,.01)
		step(.05,10)
		t.near(j.CurrentAngle,-20,.001)
		j.TargetAngle = 15
		step(.025,20)
		t.near(j.CurrentAngle,15,.01)
		frame(b.WorldCFrame,a.WorldCFrame * CF.Angles(math.rad(15),0,0))
		t.throws(function() j.CurrentAngle = 180 end,"read only")
		j.Enabled = false
		step(.1)
		t.ok((a.WorldPosition-b.WorldPosition).Magnitude > .05)
	end)

	t.test("Prismatic motor, servo and passive sliding constrain the attachment X axis",function()
		local j, part, a, b, step = mechanism("PrismaticConstraint")
		j.ActuatorType, j.Velocity = E.ActuatorType.Motor,4
		step(.05,10)
		t.near(j.CurrentPosition,2)
		frame(b.WorldCFrame,a.WorldCFrame*CF.new(2,0,0))
		same(part.AssemblyLinearVelocity,a.WorldAxis*4)
		j.LimitsEnabled, j.LowerLimit, j.UpperLimit = true,-1,3
		step(.1,5)
		t.near(j.CurrentPosition,3)
		j.ActuatorType, j.TargetPosition, j.Speed = E.ActuatorType.Servo,-4,8
		step(.125)
		t.near(j.CurrentPosition,2)
		step(.05,12)
		t.near(j.CurrentPosition,-1)
		j.TargetPosition = 1.5
		step(.05,12)
		t.near(j.CurrentPosition,1.5)
		j.ActuatorType = E.ActuatorType.None
		part.AssemblyLinearVelocity = a.WorldAxis*3 + V.yAxis
		step(.1)
		frame(b.WorldCFrame,a.WorldCFrame*CF.new(1.8,0,0))
		t.throws(function() j.CurrentPosition = 12 end,"read only")
	end)

	t.test("Ball sockets pin nested offsets, keep free twist and clamp a ragdoll cone",function()
		local j, part, a, b, step = mechanism("BallSocketConstraint")
		local offset = part.CFrame:ToObjectSpace(b.WorldCFrame)
		local bent = a.WorldCFrame*CF.Angles(0,math.pi/2,0)*CF.Angles(.4,0,0)
		part.CFrame = bent * offset:Inverse() + V.new(2,4,0)
		step(.1)
		frame(b.WorldCFrame,bent)
		j.LimitsEnabled, j.UpperAngle = true,30
		step(.1)
		frame(b.WorldCFrame,a.WorldCFrame*CF.Angles(0,math.rad(30),0)*CF.Angles(.4,0,0))
		part.CFrame = a.WorldCFrame*CF.Angles(0,math.pi,0)*offset:Inverse()
		step(.1)
		same(a.WorldPosition,b.WorldPosition)
		t.near(a.WorldAxis:Dot(b.WorldAxis),math.cos(math.rad(30)),.001)
		part.AssemblyAngularVelocity = V.new(0,0,5)
		step(1/60,120)
		same(a.WorldPosition,b.WorldPosition)
		t.ok(a.WorldAxis:Dot(b.WorldAxis) > math.cos(math.rad(30))-.001)
	end)

	t.test("Ragdoll and FallingDown recover only through enabled states and cancel on death",function()
		local ws, step = scene()
		local h = new("Humanoid",new("Model",ws))
		local state, events = E.HumanoidStateType, {}
		for _, name in {"Ragdoll","GettingUp","FallingDown"} do
			h[name]:Connect(function(active) table.insert(events,{name,active}) end)
		end
		h:SetStateEnabled(state.Ragdoll,false)
		h:ChangeState(state.Ragdoll)
		t.eq(h:GetState(),state.Running)
		h:SetStateEnabled(state.Ragdoll,true)
		h:SetStateEnabled(state.GettingUp,false)
		h:ChangeState(state.Ragdoll)
		step(.1,12)
		t.eq(h:GetState(),state.Ragdoll)
		h:SetStateEnabled(state.GettingUp,true)
		step(.1)
		t.eq(h:GetState(),state.GettingUp)
		step(.1,3)
		t.eq(h:GetState(),state.Running)
		t.eq(events,{{"Ragdoll",true},{"Ragdoll",false},{"GettingUp",true},{"GettingUp",false}})
		h:ChangeState(state.FallingDown)
		step(.1,29)
		t.eq(h:GetState(),state.FallingDown)
		step(.1)
		t.eq(h:GetState(),state.GettingUp)
		h:ChangeState(state.Ragdoll)
		step(.1,9)
		t.eq(h:GetState(),state.Ragdoll)
		step(.1)
		t.eq(h:GetState(),state.GettingUp)
		h:ChangeState(state.Dead)
		step(.1,4)
		t.eq(h:GetState(),state.Dead)
	end)

	t.test("Server and client R6 and R15 humanoids recover with their normal root and joints",function()
		for _, kind in {"R6","R15"} do
			world({players=1,rigType=kind},function(sim)
				local client = sim:getClient(1)
				local model = client.serverPlayer.Character
				local root = model.HumanoidRootPart
				local before = #root:GetConnectedParts(true)
				local h, localH = model.Humanoid,client.player.Character.Humanoid
				t.eq(h.RigType,E.HumanoidRigType[kind])
				h:ChangeState(E.HumanoidStateType.Ragdoll)
				localH:ChangeState(E.HumanoidStateType.Ragdoll)
				sim:stepFrames(10,10)
				t.eq(h:GetState(),E.HumanoidStateType.GettingUp)
				t.eq(localH:GetState(),h:GetState())
				sim:stepFrames(3,10)
				t.eq(h:GetState(),E.HumanoidStateType.Running)
				t.eq(localH:GetState(),h:GetState())
				t.ok(before > 0 and #root:GetConnectedParts(true) == before)
				sim:assertNoErrors()
			end)
		end
	end)

	t.test("Quadruped, skinned serpent and two-axis turret step together without cross-driving",function()
		local ws, step = scene()
		local legs, spine = {}, {}
		local walker = new("Model",ws,"Quadruped")
		local body = new("Part",walker,"Body")
		body.Anchored = true
		for i=1,4 do
			local m = new("Motor6D",body)
			m.Part0, m.Part1 = body,new("Part",walker,"Link"..i)
			m.C0 = CF.new(if i <= 2 then 1 else -1,0,if i%2 == 0 then 1 else -1)
			legs[i] = m
		end
		local serpent = new("Model",ws,"Serpent")
		local skin = new("MeshPart",serpent)
		skin.Anchored, skin.Position = true,V.new(10,5,0)
		for i=1,12 do
			local bone = new("Bone",spine[i-1] or skin,"Link"..i)
			bone.CFrame = CF.new(0,0,1)
			spine[i] = bone
		end
		local turret = new("Model",ws,"Turret")
		local base, pan, gun = new("Part",turret),new("Part",turret),new("Part",turret)
		base.Anchored, base.Position = true,V.new(-10,2,0)
		local pitch = joint("HingeConstraint",attach(pan,CF.new(0,2,0)),attach(gun))
		local yaw = joint("HingeConstraint",attach(base,CF.Angles(0,0,math.pi/2)),attach(pan,CF.Angles(0,0,math.pi/2)))
		for _, j in {pitch,yaw} do
			j.ActuatorType, j.MotorMaxTorque = E.ActuatorType.Motor,1e6
		end
		yaw.AngularVelocity, pitch.AngularVelocity = math.pi/2,math.pi/4
		for _, rig in {walker,serpent} do
			local animator = new("Animator",new("AnimationController",rig))
			track(animator,function(k,time)
				for i=1,if rig == walker then 4 else 12 do
					local cf = if rig == walker then CF.Angles((-1)^i*time,0,0) else CF.Angles(0,.1*time,0)
					pose(k,"Link"..i,cf)
				end
			end):Play(0)
		end
		step(1/60,30)
		for i,m in legs do frame(m.Part1.CFrame,m.C0*CF.Angles((-1)^i*.5,0,0)) end
		local cf = skin.CFrame
		for _=1,12 do cf *= CF.new(0,0,1)*CF.Angles(0,.05,0) end
		frame(spine[12].TransformedWorldCFrame,cf)
		t.near(yaw.CurrentAngle,45,.01)
		t.near(pitch.CurrentAngle,22.5,.01)
		same(pitch.Attachment0.WorldPosition,pitch.Attachment1.WorldPosition)
		frame(gun.CFrame,base.CFrame*CF.Angles(0,math.pi/4,0)*CF.new(0,2,0)*CF.Angles(math.pi/8,0,0))
	end)
end
