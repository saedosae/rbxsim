--!nonstrict
-- Read-only scene checks except for explicitly stepping a live animation.
local D = require("../core/Datatypes")
local Physics = require("./Physics")
local GeomAudit = require("./GeomAudit")
local V, CF = D.Vector3, D.CFrame
local SceneAudits = {}

local function descendants(root)
	return if root._rawDescendants then root:_rawDescendants() else root:GetDescendants()
end

local function rawChildren(inst)
	if type(inst) == "table" then
		local ch = rawget(inst, "__children")
		if type(ch) == "table" then return ch end
	end
	return inst:GetChildren()
end

local function report(metrics)
	return {ok=true, issues={}, metrics=metrics}
end

local function issue(result, kind, severity, obj, detail, frame)
	if severity == "error" then result.ok = false end
	table.insert(result.issues, {kind=kind, severity=severity, path=if type(obj) == "string" then obj else obj:GetFullName(),
		detail=detail, frame=frame})
end

local function finish(result, summary)
	result.summary = string.format("%s, %d issues", summary, #result.issues)
	return result
end

local function xyz(v) return {v.X,v.Y,v.Z} end

local function bounds(cf, size)
	local h = cf.RightVector:Abs() * (size.X/2) + cf.UpVector:Abs() * (size.Y/2) + cf.LookVector:Abs() * (size.Z/2)
	return cf.Position - h, cf.Position + h
end

local function finite(cf)
	for _, x in {cf:GetComponents()} do
		if x ~= x or math.abs(x) == math.huge then return false end
	end
	return true
end

local function lookup(map, inst)
	return map and (map[inst] or map[inst:GetFullName()] or map[inst.Name])
end

local function unpackPose(value)
	if not value then return nil end
	if D.typeof(value) == "CFrame" then return D.fromRoblox(value) end
	return D.fromRoblox(value.CFrame or value.cframe or value.Transform or value.transform)
end

local function floorUnder(rig, sim, root)
	local ws = rig:FindFirstAncestorOfClass("Workspace") or (sim and sim.server and sim.server.workspace)
	if not ws then return nil end
	local physics = (sim and sim.physics) or (ws.__ctx and ws.__ctx.physicsProvider) or Physics.new()
	if root and finite(root.CFrame) then
		local hit = physics:raycast(ws, root.Position, V.new(0,-10000,0),
			{FilterDescendantsInstances={rig}, RespectCanCollide=true})
		if hit then return hit.Position.Y end
	end
	local spawn = ws:FindFirstChildWhichIsA("SpawnLocation",true)
	if spawn then
		local _,hi = bounds(spawn.CFrame,spawn.Size)
		return hi.Y
	end
	return nil
end

local function rotationStep(a, b)
	local _, angle = a:ToObjectSpace(b):ToAxisAngle()
	local deg = math.deg(math.abs(angle)) % 360
	return math.min(deg, 360-deg)
end

-- A sample may be a joint-name -> Transform map or {joints=..., parts=...}.
-- Instance/full-path keys disambiguate duplicate names. Parts hold world CFrames.
function SceneAudits.auditAnimation(rig, sim, opts)
	opts = opts or {}
	local joints, parts, tracked = {}, {}, {}
	local m = {framesSampled=0, jointsTracked=0, maxJointStepDeg=0, maxDetachStuds=0, maxFloorClip=0}
	local result = report(m)
	local function track(part)
		if part and not tracked[part] then tracked[part] = true table.insert(parts,part) end
	end
	for _, obj in descendants(rig) do
		if obj:IsA("BasePart") then track(obj) end
		if obj:IsA("Motor6D") then
			table.insert(joints,obj)
			track(obj.Part0)
			track(obj.Part1)
		end
	end
	m.jointsTracked = #joints
	if #joints == 0 then issue(result,"missing_joints","error",rig,"Rig has no Motor6D joints") end
	local root = rig:FindFirstChild("HumanoidRootPart",true) or rig.PrimaryPart or parts[1]
	m.floorY = opts.floorY or floorUnder(rig,sim,root)
	local history = opts.samples
	local count = if history then #history else opts.frames or 30
	local previous, reported = {}, {}
	if count < 1 then issue(result,"missing_frames","error",rig,"No animation frames to inspect") end
	for frame = 1, count do
		if not history and sim and sim.step then sim:step(opts.dt or 1/60) end
		local sample = history and history[frame]
		local poses = sample and (sample.parts or sample.poses)
		local transforms = sample and (sample.joints or sample.transforms or sample)
		m.framesSampled += 1
		local function flag(kind, obj, detail)
			local flags = reported[obj] or {}
			reported[obj] = flags
			if flags[kind] then return end
			flags[kind] = true
			issue(result,kind,"error",obj,detail,frame)
		end
		local valid, recorded = {}, {}
		if history then
			-- Reconstruct unrecorded world poses from the recorded motor
			-- hierarchy. Measured part poses always win, even when detached.
			local incoming, queue = {}, {}
			for _, j in joints do
				if j.Part0 and j.Part1 then incoming[j.Part1] = j end
			end
			for _, p in parts do
				local cf = unpackPose(lookup(poses,p))
				if cf or not incoming[p] then
					recorded[p] = cf or p.CFrame
					table.insert(queue,p)
				end
			end
			local head = 1
			while head <= #queue do
				local parent = queue[head]
				head += 1
				for _, j in joints do
					if j.Part0 ~= parent or not j.Part1 or recorded[j.Part1] then continue end
					local tr = unpackPose(lookup(transforms,j)) or j.Transform or CF.identity
					recorded[j.Part1] = recorded[parent] * j.C0 * tr * j.C1:Inverse()
					table.insert(queue,j.Part1)
				end
			end
		end
		for _, p in parts do
			local cf = recorded[p] or p.CFrame
			if not finite(cf) then
				flag("nan_transform",p,"Non-finite part CFrame")
				continue
			end
			valid[p] = cf
			if m.floorY then
				local lo = bounds(cf,p.Size)
				local depth = m.floorY - lo.Y
				m.maxFloorClip = math.max(m.maxFloorClip, depth)
				if depth > (opts.floorTolerance or 0.35) then
					flag("floor_clip",p,string.format("Bottom is %.3f studs below floor",depth))
				end
			end
		end
		for _, j in joints do
			local a,b = valid[j.Part0],valid[j.Part1]
			if not j.Part0 or not j.Part1 then
				flag("detached_limb",j,"Motor6D endpoint is missing")
				continue
			end
			local sampled = unpackPose(lookup(transforms,j))
			local tr = sampled or j.Transform or CF.identity
			if not finite(tr) or not finite(j.C0) or not finite(j.C1) then
				flag("nan_transform",j,"Non-finite joint transform or offset")
				continue
			end
			if not a or not b then continue end
			local base, endpoint = a*j.C0, b*j.C1
			local hasWorldPose = not history or recorded[j.Part1] ~= nil
			if hasWorldPose then
				local gap = ((base * tr).Position - endpoint.Position).Magnitude
				m.maxDetachStuds = math.max(m.maxDetachStuds,gap)
				if gap > (opts.maxDetachStuds or 0.5) then
					flag("detached_limb",j,string.format("Solved joint misses limb by %.3f studs",gap))
				end
			end
			local relative = base:ToObjectSpace(endpoint)
			local prior = previous[j]
			if prior then
				local deg = rotationStep(prior.transform, tr)
				if hasWorldPose and prior.world then
					deg = math.max(deg, rotationStep(prior.world, relative))
				end
				if deg > m.maxJointStepDeg then m.maxJointStepDeg, m.worstJoint = deg,j.Name end
				if deg > (opts.maxJointStepDeg or 45) then
					flag("joint_snap",j,string.format("Joint rotated %.2f degrees in one step",deg))
				end
			end
			previous[j] = {transform=tr,world=hasWorldPose and relative}
		end
	end
	for _, key in {"framesSampled","jointsTracked","maxJointStepDeg","worstJoint"} do result[key] = m[key] end
	return finish(result,string.format("%d frames, %d joints, %.2f deg peak step",m.framesSampled,#joints,m.maxJointStepDeg))
end

-- Clip a projected face polygon against one half-plane of the other rectangle.
local function clip(poly, axis, sign, half)
	local out = {}
	local prev = poly[#poly]
	if not prev then return out end
	local d0 = sign*prev[axis] - half
	for _, point in poly do
		local d1 = sign*point[axis] - half
		if (d0 <= 0) ~= (d1 <= 0) then
			table.insert(out,prev:Lerp(point,d0/(d0-d1)))
		end
		if d1 <= 0 then table.insert(out,point) end
		prev,d0 = point,d1
	end
	return out
end

local function overlapArea(a, b)
	local poly = {}
	for _, sign in {{-1,-1},{1,-1},{1,1},{-1,1}} do
		local offset = b.center - a.center + b.u*(sign[1]*b.w) + b.v*(sign[2]*b.h)
		table.insert(poly,D.Vector2.new(offset:Dot(a.u),offset:Dot(a.v)))
	end
	for _, sign in {-1,1} do
		poly = clip(poly,"X",sign,a.w)
		poly = clip(poly,"Y",sign,a.h)
	end
	local area = 0
	for i, point in poly do area += point:Cross(poly[i % #poly + 1]) end
	return math.abs(area)/2
end

local function hasBoxFaces(p)
	if p:IsA("WedgePart") or p:IsA("CornerWedgePart") or p:IsA("MeshPart") or p:IsA("PartOperation") or p:IsA("TrussPart") then
		return false
	end
	if p:IsA("Part") and p.Shape ~= D.Enum.PartType.Block then return false end
	for _, child in rawChildren(p) do
		if child:IsA("DataModelMesh") then
			if child:IsA("BlockMesh") then
				continue
			elseif child:IsA("SpecialMesh") then
				local kind = child.MeshType.Name
				if kind ~= "Brick" and kind ~= "Block" then return false end
			else
				return false
			end
		end
	end
	return true
end
SceneAudits.hasBoxFaces = hasBoxFaces

local function faces(p)
	local cf, s = p.CFrame,p.Size/2
	local axes = {cf.RightVector,cf.UpVector,-cf.LookVector}
	local half = {s.X,s.Y,s.Z}
	local out = {}
	for i,axis in axes do
		local j,k = i%3+1,(i+1)%3+1
		for _, sign in {-1,1} do
			local normal = axis*sign
			table.insert(out,{normal=normal,center=cf.Position+normal*half[i],
				u=axes[j],v=axes[k],w=half[j],h=half[k]})
		end
	end
	return out
end

local function coincident(a,b)
	for _, lhs in a do
		for _, rhs in b do
			-- Opposing normals are abutting solids, not competing visible faces.
			if lhs.normal:Dot(rhs.normal) < 1-1e-6 then continue end
			if math.abs((rhs.center-lhs.center):Dot(lhs.normal)) > 0.020001 then continue end
			local area = overlapArea(lhs,rhs)
			-- Half-extents make w*h 25% of the smaller face's (2w)*(2h) area, ignoring thin edge grazes.
			if area > math.min(lhs.w*lhs.h,rhs.w*rhs.h) + 1e-6 then return area end
		end
	end
	return nil
end

local function checkHighlights(result, path, count, opts)
	local warn, cap = opts.maxHighlightsWarn or 31, opts.maxHighlightsCap or 255
	if count > cap then
		issue(result,"highlight_cap","error",path,string.format("%d resident Highlights exceed cap %d",count,cap))
	elseif count > warn then
		issue(result,"highlight_budget","warning",path,string.format("%d resident Highlights exceed warning threshold %d",count,warn))
	end
end

local function character(obj, characters)
	local parent = obj.Parent
	while parent do
		if characters[parent] then return true end
		parent = parent.Parent
	end
	return false
end

local rigidJoints = {WeldConstraint=true, Weld=true, Motor6D=true, Snap=true, RigidConstraint=true}

-- Traverse once from the anchored ends, including tiny intermediate parts.
local function anchoredAssembly(desc)
	local neighbors, supported, queue = {}, {}, {}
	local function link(a, b)
		neighbors[a] = neighbors[a] or {}
		table.insert(neighbors[a], b)
	end
	for _, joint in desc do
		if not rigidJoints[joint.ClassName] or joint.Enabled == false then continue end
		local a, b
		if joint.ClassName == "RigidConstraint" then
			a = joint.Attachment0 and joint.Attachment0:FindFirstAncestorWhichIsA("BasePart")
			b = joint.Attachment1 and joint.Attachment1:FindFirstAncestorWhichIsA("BasePart")
		else
			a, b = joint.Part0, joint.Part1
		end
		if a and b then
			link(a, b)
			link(b, a)
		end
	end
	for _, part in desc do
		if neighbors[part] and part.Anchored and not part:IsA("Terrain") then
			supported[part] = true
			table.insert(queue, part)
		end
	end
	local i = 1
	while i <= #queue do
		for _, other in neighbors[queue[i]] do
			if not supported[other] then
				supported[other] = true
				table.insert(queue, other)
			end
		end
		i += 1
	end
	return supported
end

function SceneAudits.auditMap(workspace, physics, opts)
	opts = opts or {}
	physics = physics or Physics.new()
	local m = {totalParts=0, anchored=0, unanchored=0, lights=0, residentHighlights=0, enabledHighlights=0,
		surfaceGuis=0, particleEmitters=0, spawns=0, pointLights=0, spotLights=0, surfaceLights=0}
	local result = report(m)
	local low, high = V.one*math.huge, V.one*-math.huge
	local desc, characters, parts, rank = descendants(workspace), {}, {}, {}
	local supported = anchoredAssembly(desc)
	local exclude = {}
	for _, o in desc do
		if o:IsA("Humanoid") and o.Parent and o.Parent:IsA("Model") then
			characters[o.Parent] = true
			table.insert(exclude,o.Parent)
		end
	end
	local lightTypes = {PointLight="pointLights", SpotLight="spotLights", SurfaceLight="surfaceLights"}
	for _, obj in desc do
		if character(obj,characters) then continue end
		local class = obj.ClassName
		if class == "Terrain" then
			table.insert(exclude,obj)
		elseif obj:IsA("BasePart") then
			local size = obj.Size
			if not opts.includeTiny and math.max(size.X,size.Y,size.Z) < 0.15 then
				table.insert(exclude,obj)
				continue
			end
			local lo,hi = bounds(obj.CFrame,size)
			low,high = low:Min(lo), high:Max(hi)
			m.totalParts += 1
			table.insert(parts,obj)
			rank[obj] = #parts
			if obj.Anchored then
				m.anchored += 1
			else
				m.unanchored += 1
				if not supported[obj] then
					issue(result,"loose_unanchored","warning",obj,"Unanchored map part can fall under gravity")
				end
			end
		elseif lightTypes[class] then
			m.lights += 1
			m[lightTypes[class]] += 1
		elseif class == "Highlight" then
			m.residentHighlights += 1
			if obj.Enabled then m.enabledHighlights += 1 end
		elseif class == "SurfaceGui" then m.surfaceGuis += 1
		elseif class == "ParticleEmitter" then m.particleEmitters += 1 end
	end
	if #parts == 0 then low,high = V.zero,V.zero end
	m.bounds = {min=xyz(low),max=xyz(high),size=xyz(high-low)}
	checkHighlights(result,workspace,m.residentHighlights,opts)
	local faceCache = {}
	local function partFaces(part)
		if faceCache[part] == nil then faceCache[part] = hasBoxFaces(part) and faces(part) end
		return faceCache[part]
	end
	local gap = opts.maxFloatGap or 6
	local function ground(p, maxDepth)
		local lo = bounds(p.CFrame,p.Size)
		local origin = V.new(p.Position.X,lo.Y+0.001,p.Position.Z)
		table.insert(exclude,p)
		local hit = physics:raycast(workspace, origin, -V.yAxis*(maxDepth+0.001),
			{FilterDescendantsInstances=exclude,RespectCanCollide=true,__auditGeometry=true})
		table.remove(exclude)
		return if hit then hit.Distance-0.001 else nil
	end
	local function obstruction(p, width, height, depth)
		local cf = p.CFrame * CF.new(0,(p.Size.Y+height)/2,0)
		local size = V.new(width,height,depth) - V.one*0.002
		for _, other in physics:getPartBoundsInBox(workspace,cf,size,{RespectCanCollide=true,__auditGeometry=true}) do
			if p ~= other and rank[other] then return other end
		end
	end
	local useLegacy = opts.legacyCoplanar == true
	local fullGeom = opts.geomAudit == true
	if not useLegacy then
		local gRep = opts.geomReport
		if not gRep then
			local gOpts = {
				mode = "world",
				allowSunkSupport = true,
				detectUntaggedClips = fullGeom,
				maxParts = opts.maxParts,
				gap = opts.gap,
				skipParked = opts.skipParked,
			}
			local solids, stats = GeomAudit.fromInstances(workspace, gOpts)
			gRep = GeomAudit.audit(solids, gOpts)
			gRep.skippedParked = stats.skippedParked
			gRep.skippedViewport = stats.skippedViewport
			gRep.skippedBudget = stats.skippedBudget
		end
		m.unsupportedGeometry = gRep.unsupported or 0
		m.skippedParked = gRep.skippedParked or 0
		m.skippedViewport = gRep.skippedViewport or 0
		for _, f in gRep.findings do
			if fullGeom then
				issue(result, f.kind, f.severity, f.nameA or workspace, f.detail)
			elseif f.kind == "z_fight_coplanar" or f.kind == "z_fight_transparent" then
				issue(result, "z_fighting", "warning", f.nameA or workspace, f.detail)
			elseif f.kind == "duplicate_part" then
				local sA = gRep.solids and f.a and gRep.solids[f.a]
				if not sA or (sA.shape ~= "ball" and sA.shape ~= "other") then
					issue(result, "z_fighting", "warning", f.nameA or workspace, f.detail)
				end
			end
		end
	end
	for i, p in parts do
		local touching = false
		local nearby = physics:getPartBoundsInBox(workspace,p.CFrame,p.Size+V.one*0.4,{__auditGeometry=true})
		for _, q in nearby do
			if q == p or not rank[q] then continue end
			if q.Anchored then
				touching = true
				if not useLegacy then break end
			end
			if not useLegacy or rank[q] <= i or p.Transparency >= 0.5 or q.Transparency >= 0.5 then continue end
			local a,b = partFaces(p),partFaces(q)
			local area = a and b and coincident(a,b)
			if area then
				issue(result,"z_fighting","warning",p,string.format("Coplanar face overlaps %s by %.3f square studs",q:GetFullName(),area))
			end
		end
		local label = p.Name:lower()
		if p:IsA("SpawnLocation") then
			m.spawns += 1
			local block = obstruction(p,4,5,4)
			if block then
				issue(result,"blocked_spawn","error",p,"Spawn clearance intersects "..block:GetFullName())
			elseif not ground(p,math.max(1,p.Position.Y-low.Y+1)) then
				issue(result,"blocked_spawn","error",p,"No solid ground below spawn")
			end
			if opts.checkScale and (math.min(p.Size.X,p.Size.Z) < 2 or obstruction(p,2,5,2)) then
				issue(result,"scale_mismatch","warning",p,"Spawn lacks 2 x 5 x 2 stud character clearance")
			end
		elseif p.Anchored and not touching and not label:find("floor") and not label:find("baseplate")
			and not label:find("ground") and not label:find("ceiling") and not label:find("sky") then
			local distance = ground(p,gap)
			if distance and distance >= 0.25 and distance <= gap then
				issue(result,"floating_prop","warning",p,string.format("Unsupported %.3f studs above solid surface",distance))
			end
		end
		if opts.checkScale and label:find("door") and (p.Size.Y < 5 or math.max(p.Size.X,p.Size.Z) < 2) then
			issue(result,"scale_mismatch","warning",p,"Doorway smaller than 2 x 5 stud R6 reference")
		end
	end
	return finish(result,string.format("%d parts, %d lights, %d Highlights",m.totalParts,m.lights,m.residentHighlights))
end

-- Only tracked Highlights under this view's Workspace or a live Player occupy slots.
function SceneAudits.countHighlights(vm)
	local ctx = vm.ctx or vm.workspace.__ctx
	local players = vm.services and vm.services.Players
	local resident, enabled = 0, 0
	for obj in ctx.highlights or {} do
		if obj.__destroyed then continue end
		local ancestor = obj.Parent
		while ancestor do
			local container = if ancestor == vm.workspace then ancestor
				elseif players and ancestor.ClassName == "Player" and ancestor.Parent == players then players else nil
			if container and (not vm.game or container.Parent == vm.game) then
				resident += 1
				if obj.Enabled then enabled += 1 end
				break
			end
			ancestor = ancestor.Parent
		end
	end
	return resident, enabled
end

function SceneAudits.auditVfx(world, opts)
	opts = opts or {}
	local profile = world:getProfile()
	profile = profile.measured or profile
	local m = {instancesCreated=profile.totalInstancesCreated or profile.instancesCreated or 0,
		instancesByClass=table.clone(profile.instancesByClass or {}),
		bulkMoveCalls=profile.bulkMoveCalls or 0, bulkMoveParts=profile.bulkMoveParts or 0,
		maxFrameInstances=profile.maxFrameInstances or 0, maxFrameGetDescendants=profile.maxFrameGetDescendants or 0,
		activeParticles=0, residentHighlights=0, enabledHighlights=0, views={}}
	local result = report(m)
	local function budget(kind,path,value,limit)
		if value > limit then
			issue(result,kind,"error",path,string.format("%d exceeds budget %d",value,limit))
		end
	end
	budget("frame_instances","SimWorld",m.maxFrameInstances,opts.maxFrameInstances or 250)
	budget("frame_get_descendants","SimWorld",m.maxFrameGetDescendants,opts.maxFrameGetDescendants or 20)
	local engines = {}
	local function particles(engine,path)
		if not engine or engines[engine] then return end
		engines[engine] = true
		local stats = engine:getStats()
		local count = stats.activeParticles or 0
		m.activeParticles += count
		budget("active_particles",path,count,opts.maxActiveParticles or 2000)
	end
	if world.getParticleStats then m.particles = world:getParticleStats() end
	particles(world.particles,"SimWorld")
	local function view(vm, path)
		if not vm then return end
		particles(vm.particles,path)
		if not vm.workspace then return end
		local resident, enabled = SceneAudits.countHighlights(vm)
		m.views[path] = {residentHighlights=resident,enabledHighlights=enabled}
		m.residentHighlights += resident
		m.enabledHighlights += enabled
		-- Replicated copies count against independent draw budgets.
		checkHighlights(result,path,resident,opts)
	end
	view(world.server or world,"server")
	for i, client in world.clients or {} do view(client,"client:"..i) end
	return finish(result,string.format("%d active particles, %d resident Highlights across views",m.activeParticles,m.residentHighlights))
end

function SceneAudits.auditGeometry(world, opts)
	return GeomAudit.auditWorld(world, opts)
end

return SceneAudits
