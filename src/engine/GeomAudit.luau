--!nonstrict
local GeomAudit = {}

GeomAudit.NORMAL_DOT = 0.9998

GeomAudit.DEFAULTS = {
	mode = "world",
	gap = 0.025,
	viewportGapRatio = 0.0035,
	viewportMinGap = 0.018,
	viewportMaxGap = 0.06,
	worldDistFactor = 0.0004,
	worldMaxGap = 0.08,
	minArea = 0.02,
	minLinear = 0.02,
	clipTol = 0.05,
	crossAngleTol = 0.08,
	untaggedClipTol = 0.18,
	detectUntaggedClips = true,
	duplicateTol = 0.05,
	buriedMargin = 0.005,
	visibleAlpha = 0.95,
	opaqueAlpha = 0.05,
	allowSunkSupport = false,
	sunkSupportMaxDepth = 0.15,
	nearPlaneMin = 0.35,
	nearPlaneZ = 0.1,
	cameraFov = 70,
	cameraAspect = 1.5,
	viewportMinSpan = 0.4,
	viewportMaxSpan = 500,
	turntableStepDeg = 5,
	skipParked = true,
	parkedFloorY = -900,
	parkedCeilY = 5000,
	maxParts = 25000,
	maxFindings = 5000,
}

local function mergeOpts(opts)
	local o = {}
	for k, v in GeomAudit.DEFAULTS do
		o[k] = v
	end
	if opts then
		for k, v in opts do
			o[k] = v
		end
	end
	return o
end

local function dot3(ax, ay, az, bx, by, bz)
	return ax * bx + ay * by + az * bz
end

local function cross3(ax, ay, az, bx, by, bz)
	return ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx
end

local function norm3(x, y, z)
	local m = math.sqrt(x * x + y * y + z * z)
	if m < 1e-9 then
		return 0, 0, 0, 0
	end
	return x / m, y / m, z / m, m
end

local function mulMat(a, b)
	return {
		a[1] * b[1] + a[2] * b[4] + a[3] * b[7], a[1] * b[2] + a[2] * b[5] + a[3] * b[8], a[1] * b[3] + a[2] * b[6] + a[3] * b[9],
		a[4] * b[1] + a[5] * b[4] + a[6] * b[7], a[4] * b[2] + a[5] * b[5] + a[6] * b[8], a[4] * b[3] + a[5] * b[6] + a[6] * b[9],
		a[7] * b[1] + a[8] * b[4] + a[9] * b[7], a[7] * b[2] + a[8] * b[5] + a[9] * b[8], a[7] * b[3] + a[8] * b[6] + a[9] * b[9],
	}
end

local ROT_Z90 = { 0, -1, 0, 1, 0, 0, 0, 0, 1 }

function GeomAudit.rotation(yaw, pitch, roll)
	yaw, pitch, roll = yaw or 0, pitch or 0, roll or 0
	if yaw % 360 == 0 and pitch == 0 and roll == 0 then
		return { 1, 0, 0, 0, 1, 0, 0, 0, 1 }
	end
	local y, p, r = math.rad(yaw), math.rad(pitch), math.rad(roll)
	local cy, sy, cp, sp, cr, sr = math.cos(y), math.sin(y), math.cos(p), math.sin(p), math.cos(r), math.sin(r)
	return {
		cy * cr + sy * sp * sr, -cy * sr + sy * sp * cr, sy * cp,
		cp * sr, cp * cr, -sp,
		-sy * cr + cy * sp * sr, sy * sr + cy * sp * cr, cy * cp,
	}
end

function GeomAudit.angles(m)
	local pitch = math.asin(math.clamp(-m[6], -1, 1))
	if math.abs(m[6]) > 0.99999 then
		return math.deg(math.atan2(-m[7], m[1])), math.deg(pitch), 0
	end
	return math.deg(math.atan2(m[3], m[9])), math.deg(pitch), math.deg(math.atan2(m[4], m[5]))
end

local function toWorld(s, lx, ly, lz)
	local m = s.m
	return s.x + m[1] * lx + m[2] * ly + m[3] * lz,
		s.y + m[4] * lx + m[5] * ly + m[6] * lz,
		s.z + m[7] * lx + m[8] * ly + m[9] * lz
end

local function toLocal(s, wx, wy, wz)
	local m = s.m
	local dx, dy, dz = wx - s.x, wy - s.y, wz - s.z
	return m[1] * dx + m[4] * dy + m[7] * dz,
		m[2] * dx + m[5] * dy + m[8] * dz,
		m[3] * dx + m[6] * dy + m[9] * dz
end

local function vecToWorld(m, lx, ly, lz)
	return m[1] * lx + m[2] * ly + m[3] * lz,
		m[4] * lx + m[5] * ly + m[6] * lz,
		m[7] * lx + m[8] * ly + m[9] * lz
end

local function worldExtents(s)
	local m = s.m
	local hx, hy, hz = s.w * 0.5, s.h * 0.5, s.d * 0.5
	local ex = math.abs(m[1]) * hx + math.abs(m[2]) * hy + math.abs(m[3]) * hz
	local ey = math.abs(m[4]) * hx + math.abs(m[5]) * hy + math.abs(m[6]) * hz
	local ez = math.abs(m[7]) * hx + math.abs(m[8]) * hy + math.abs(m[9]) * hz
	return ex, ey, ez
end

function GeomAudit.bounds(solids, filterFn)
	local minX, minY, minZ = math.huge, math.huge, math.huge
	local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
	local count = 0
	for _, s in solids do
		if filterFn and not filterFn(s) then
			continue
		end
		local ex, ey, ez = worldExtents(s)
		minX = math.min(minX, s.x - ex)
		minY = math.min(minY, s.y - ey)
		minZ = math.min(minZ, s.z - ez)
		maxX = math.max(maxX, s.x + ex)
		maxY = math.max(maxY, s.y + ey)
		maxZ = math.max(maxZ, s.z + ez)
		count += 1
	end
	if count == 0 then
		return nil
	end
	local sx, sy, sz = maxX - minX, maxY - minY, maxZ - minZ
	return {
		min = { minX, minY, minZ },
		max = { maxX, maxY, maxZ },
		center = { (minX + maxX) * 0.5, (minY + maxY) * 0.5, (minZ + maxZ) * 0.5 },
		size = { sx, sy, sz },
		span = math.sqrt(sx * sx + sy * sy + sz * sz),
		count = count,
	}
end

function GeomAudit.gapForWorld(distance, opts)
	local o = mergeOpts(opts)
	return math.clamp(math.max(o.gap, (distance or 0) * o.worldDistFactor), o.gap, o.worldMaxGap)
end

function GeomAudit.gapForViewport(span, opts)
	local o = mergeOpts(opts)
	return math.clamp((span or 6) * o.viewportGapRatio, o.viewportMinGap, o.viewportMaxGap)
end

local function normalizeColor(rawColor)
	local color = rawColor or "#CCCCCC"
	if type(color) ~= "string" then
		local okHex, hex = pcall(function()
			return color:ToHex()
		end)
		if okHex and type(hex) == "string" then
			color = "#" .. hex
		else
			color = string.format(
				"#%02X%02X%02X",
				math.floor((color.R or 0.8) * 255 + 0.5),
				math.floor((color.G or 0.8) * 255 + 0.5),
				math.floor((color.B or 0.8) * 255 + 0.5)
			)
		end
	end
	return string.upper(color)
end

local function normalizeSolid(raw, idx)
	local m = raw.m
	if not m then
		if raw.cf then
			local _, _, _, r00, r01, r02, r10, r11, r12, r20, r21, r22 = raw.cf:GetComponents()
			m = { r00, r01, r02, r10, r11, r12, r20, r21, r22 }
		else
			m = GeomAudit.rotation(raw.yaw or 0, raw.pitch or 0, raw.roll or 0)
		end
	else
		m = { m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8], m[9] }
	end
	local x, y, z = raw.x, raw.y, raw.z
	if x == nil and raw.cf then
		local p = raw.cf.Position
		x, y, z = p.X, p.Y, p.Z
	end
	local w, h, d = raw.w, raw.h, raw.d
	if w == nil and raw.size then
		w, h, d = raw.size.X, raw.size.Y, raw.size.Z
	end
	local shape = raw.shape or "box"
	if type(shape) ~= "string" then
		shape = shape.Name
	end
	shape = string.lower(shape)
	if shape == "block" or shape == "brick" then
		shape = "box"
	elseif shape ~= "box" and shape ~= "wedge" and shape ~= "cylinder" and shape ~= "ball" then
		shape = "other"
	end
	local mat = raw.material or raw.mat or "SmoothPlastic"
	if type(mat) ~= "string" then
		mat = mat.Name
	end
	local compId = raw.componentId
	if compId == nil then
		compId = raw.component
	end
	local isCollider = raw.collider == true
	local isFixed = raw.fixed == true or isCollider
	local nw = math.max(1e-5, math.abs(w or 1))
	local nh = math.max(1e-5, math.abs(h or 1))
	local nd = math.max(1e-5, math.abs(d or 1))
	local isNonUniform = raw.nonUniform == true or (raw.hasMeshAdjust == true and (
		(shape == "ball" and (math.abs(nw - nh) > 1e-4 or math.abs(nh - nd) > 1e-4))
		or (shape == "cylinder" and math.abs(nh - nd) > 1e-4)
	))
	return {
		__norm = true,
		id = raw.id or idx,
		simId = raw.simId,
		name = raw.name or ("Part_" .. tostring(idx)),
		component = raw.component,
		componentId = compId,
		componentAncestors = raw.componentAncestors,
		x = x or 0,
		y = y or 0,
		z = z or 0,
		w = nw,
		h = nh,
		d = nd,
		m = m,
		shape = shape,
		color = normalizeColor(raw.color),
		material = mat,
		alpha = raw.alpha or raw.transparency or 0,
		fixed = isFixed,
		groupFixed = raw.groupFixed == true,
		collider = isCollider,
		canCollide = raw.canCollide == true or isCollider,
		hasMeshAdjust = raw.hasMeshAdjust == true,
		nonUniform = isNonUniform,
		exempt = raw.exempt == true,
		isSpawnLocation = raw.isSpawnLocation == true,
		inCharacter = raw.inCharacter == true,
		allowOverlap = raw.allowOverlap == true,
		turntableStage = raw.turntableStage == true,
		turntableOrbit = raw.turntableOrbit == true,
		source = raw.source or raw,
		sourceKind = raw.sourceKind,
		meshKey = raw.meshKey or "",
		class = raw.class or "Part",
		hasContents = raw.hasContents == true,
		hasInboundRef = raw.hasInboundRef == true,
		role = raw.role,
	}
end

function GeomAudit.fromSolids(solids, opts)
	local out = {}
	for i, raw in solids do
		local s = normalizeSolid(raw, i)
		if opts and opts.component and not s.component then
			s.component = opts.component
			s.componentId = opts.component
		end
		table.insert(out, s)
	end
	return out
end

local function isInstance(v)
	if typeof(v) == "Instance" then
		return true
	end
	return type(v) == "table" and rawget(v, "__rbxType") == "Instance"
end

local function rawDescendants(root)
	if root == nil then
		return {}
	end
	if type(root) == "table" and type(root._rawDescendants) == "function" then
		return root:_rawDescendants()
	end
	return root:GetDescendants()
end

local function rawChildren(inst)
	if type(inst) == "table" then
		local ch = rawget(inst, "__children")
		if type(ch) == "table" then
			return ch
		end
	end
	return inst:GetChildren()
end

local function simIdOf(inst)
	if type(inst) == "table" then
		local sid = rawget(inst, "__simId")
		if sid ~= nil then
			return tostring(sid)
		end
	end
	return nil
end

local function instKey(inst)
	if type(inst) == "table" then
		local sid = rawget(inst, "__simId")
		if sid ~= nil then
			return sid
		end
	end
	return inst
end

local function safeRead(inst, prop)
	if type(inst) == "table" then
		local props = rawget(inst, "__props")
		if type(props) == "table" then
			if prop == "Parent" then
				return rawget(inst, "__parent")
			elseif prop == "ClassName" then
				return rawget(inst, "__className")
			end
			local v = props[prop]
			if v ~= nil then
				return v
			end
			if prop == "AbsoluteSize" then
				local ok, val = pcall(function()
					return inst.AbsoluteSize
				end)
				return if ok then val else nil
			end
			return nil
		end
	end
	local ok, v = pcall(function()
		return inst[prop]
	end)
	return if ok then v else nil
end

local function safeAttr(inst, name)
	if type(inst) == "table" then
		local attrs = rawget(inst, "__attributes")
		if type(attrs) == "table" then
			return attrs[name]
		end
	end
	local ok, val = pcall(function()
		return inst:GetAttribute(name)
	end)
	return if ok then val else nil
end

local function hasTagOrAttr(inst, name)
	if type(inst) == "table" then
		local attrs = rawget(inst, "__attributes")
		if type(attrs) == "table" and attrs[name] then
			return true
		end
		local tags = rawget(inst, "__tags")
		if type(tags) == "table" then
			return tags[name] == true
		end
	end
	local okA, attr = pcall(function()
		return inst:GetAttribute(name)
	end)
	if okA and attr then
		return true
	end
	local okT, has = pcall(function()
		return inst:HasTag(name)
	end)
	return okT and has == true
end

local function hasTagsOrCustomAttrs(inst)
	if type(inst) == "table" then
		local tags = rawget(inst, "__tags")
		if type(tags) == "table" and next(tags) ~= nil then
			return true
		end
		local attrs = rawget(inst, "__attributes")
		if type(attrs) == "table" then
			for k in attrs do
				if k ~= "GeomGuardId" and k ~= "__GeomGuardRunId" then
					return true
				end
			end
		end
		return false
	end
	local okT, tags = pcall(function()
		return inst:GetTags()
	end)
	if okT and type(tags) == "table" and #tags > 0 then
		return true
	end
	local okA, attrs = pcall(function()
		return inst:GetAttributes()
	end)
	if okA and type(attrs) == "table" then
		for k in attrs do
			if k ~= "GeomGuardId" and k ~= "__GeomGuardRunId" then
				return true
			end
		end
	end
	return false
end

local function findChildWhichIsA(inst, className)
	for _, ch in rawChildren(inst) do
		if ch:IsA(className) then
			return ch
		end
	end
	return nil
end

local function hasFunctionalContents(p)
	if hasTagsOrCustomAttrs(p) then
		return true
	end
	for _, ch in rawChildren(p) do
		if ch:IsA("DataModelMesh") then
			if #rawChildren(ch) > 0 or hasTagsOrCustomAttrs(ch) then
				return true
			end
		else
			return true
		end
	end
	return false
end

local function shapeAndMeshAdjust(p, size, m, px, py, pz, uniqId)
	local mesh = findChildWhichIsA(p, "DataModelMesh")
	if mesh then
		local sc = safeRead(mesh, "Scale")
		local off = safeRead(mesh, "Offset")
		local sx, sy, sz = size.X, size.Y, size.Z
		if sc then
			sx *= math.abs(sc.X)
			sy *= math.abs(sc.Y)
			sz *= math.abs(sc.Z)
		end
		if off then
			local wx, wy, wz = vecToWorld(m, off.X, off.Y, off.Z)
			px += wx
			py += wy
			pz += wz
		end
		if mesh:IsA("BlockMesh") then
			return "box", sx, sy, sz, m, px, py, pz, "", true
		elseif mesh:IsA("CylinderMesh") then
			return "cylinder", sy, sx, sz, mulMat(m, ROT_Z90), px, py, pz, "", true
		elseif mesh:IsA("SpecialMesh") then
			local mt = safeRead(mesh, "MeshType")
			local mname = if mt then mt.Name else ""
			if mname == "Brick" or mname == "Block" then
				return "box", sx, sy, sz, m, px, py, pz, "", true
			elseif mname == "Cylinder" then
				return "cylinder", sx, sy, sz, m, px, py, pz, "", true
			elseif mname == "Sphere" then
				return "ball", sx, sy, sz, m, px, py, pz, "", true
			elseif mname == "Wedge" then
				return "wedge", sx, sy, sz, m, px, py, pz, "", true
			end
			local mkey = "sm:" .. tostring(safeRead(mesh, "MeshId"))
				.. "|" .. tostring(safeRead(mesh, "TextureId"))
				.. "|" .. tostring(safeRead(mesh, "VertexColor"))
				.. "|" .. mname .. "|" .. tostring(sc)
			return "other", sx, sy, sz, m, px, py, pz, mkey, true
		end
		return "other", sx, sy, sz, m, px, py, pz, "mesh:" .. tostring(safeRead(mesh, "ClassName")), true
	end
	local sx, sy, sz = size.X, size.Y, size.Z
	if p:IsA("WedgePart") then
		return "wedge", sx, sy, sz, m, px, py, pz, "", false
	elseif p:IsA("MeshPart") then
		local mkey = "mesh:" .. tostring(safeRead(p, "MeshId")) .. "|" .. tostring(safeRead(p, "TextureID"))
		return "other", sx, sy, sz, m, px, py, pz, mkey, false
	elseif p:IsA("CornerWedgePart") or p:IsA("PartOperation") or p:IsA("TrussPart") then
		return "other", sx, sy, sz, m, px, py, pz, "uniq:" .. tostring(uniqId), false
	elseif p:IsA("Part") then
		local sh = safeRead(p, "Shape")
		local sn = if sh then sh.Name else "Block"
		if sn == "Block" then
			return "box", sx, sy, sz, m, px, py, pz, "", false
		elseif sn == "Cylinder" then
			return "cylinder", sx, sy, sz, m, px, py, pz, "", false
		elseif sn == "Ball" then
			return "ball", sx, sy, sz, m, px, py, pz, "", false
		elseif sn == "Wedge" then
			return "wedge", sx, sy, sz, m, px, py, pz, "", false
		end
	end
	return "box", sx, sy, sz, m, px, py, pz, "", false
end

local function isStagePartName(name)
	local low = string.lower(name)
	if string.find(low, "stagepedestal") or string.find(low, "stagering") or string.find(low, "stageshadow")
		or string.find(low, "groundshadow") or string.find(low, "stageray") or string.find(low, "turntablestage") then
		return true, false
	end
	if string.find(low, "stagemote") or string.find(low, "stageorbit") or string.find(low, "orbitmote")
		or string.find(low, "orbitaura") or string.find(low, "stageaura") then
		return true, true
	end
	return false, false
end

function GeomAudit.isStagePartName(name)
	return isStagePartName(name)
end

function GeomAudit.isGuiShown(inst)
	local node = inst
	while node do
		local cn = safeRead(node, "ClassName")
		if cn == "ScreenGui" or cn == "SurfaceGui" or cn == "BillboardGui" then
			local en = safeRead(node, "Enabled")
			if en == false then
				return false
			end
			return true
		elseif node:IsA("GuiObject") then
			local vis = safeRead(node, "Visible")
			if vis == false then
				return false
			end
		end
		node = safeRead(node, "Parent")
	end
	return true
end

local function validAspect(v)
	return type(v) == "number" and v == v and v > 0.05 and v < 20
end

function GeomAudit.aspectOfViewport(vp)
	local absSz = safeRead(vp, "AbsoluteSize")
	if absSz and absSz.X > 1 and absSz.Y > 1 then
		local a = absSz.X / absSz.Y
		if validAspect(a) then
			return a
		end
	end
	local sz = safeRead(vp, "Size")
	if sz then
		if sz.X.Offset > 1 and sz.Y.Offset > 1 and sz.X.Scale == 0 and sz.Y.Scale == 0 then
			local a = sz.X.Offset / sz.Y.Offset
			if validAspect(a) then
				return a
			end
		elseif sz.X.Scale > 0 and sz.Y.Scale > 0 then
			local parent = safeRead(vp, "Parent")
			local pAbs = parent and safeRead(parent, "AbsoluteSize")
			if pAbs and pAbs.X > 1 and pAbs.Y > 1 then
				local pw = pAbs.X * sz.X.Scale + sz.X.Offset
				local ph = pAbs.Y * sz.Y.Scale + sz.Y.Offset
				if pw > 1 and ph > 1 then
					local a = pw / ph
					if validAspect(a) then
						return a
					end
				end
			elseif sz.X.Offset == 0 and sz.Y.Offset == 0 then
				local a = sz.X.Scale / sz.Y.Scale
				if validAspect(a) then
					return a
				end
			end
		end
	end
	return 1.5
end

local refClassCache = {}
local function refKindOf(inst)
	local cn = if type(inst) == "table" then rawget(inst, "__className") else nil
	if type(cn) == "string" then
		local cached = refClassCache[cn]
		if cached ~= nil then
			return cached
		end
		local kind = false
		if inst:IsA("JointInstance") or inst:IsA("WeldConstraint") or inst:IsA("NoCollisionConstraint") then
			kind = "joint"
		elseif inst:IsA("Constraint") then
			kind = "constraint"
		elseif inst:IsA("Model") then
			kind = "model"
		elseif inst:IsA("ObjectValue") then
			kind = "objval"
		elseif inst:IsA("GuiBase3d") or inst:IsA("LayerCollector") or inst:IsA("Highlight") then
			kind = "adornee"
		elseif inst:IsA("Camera") then
			kind = "camera"
		end
		refClassCache[cn] = kind
		return kind
	end
	if inst:IsA("JointInstance") or inst:IsA("WeldConstraint") or inst:IsA("NoCollisionConstraint") then
		return "joint"
	elseif inst:IsA("Constraint") then
		return "constraint"
	elseif inst:IsA("Model") then
		return "model"
	elseif inst:IsA("ObjectValue") then
		return "objval"
	elseif inst:IsA("GuiBase3d") or inst:IsA("LayerCollector") or inst:IsA("Highlight") then
		return "adornee"
	elseif inst:IsA("Camera") then
		return "camera"
	end
	return false
end

local basePartClassCache = {}
local function isBasePartNonTerrain(inst)
	local cn = if type(inst) == "table" then rawget(inst, "__className") else nil
	if type(cn) == "string" then
		local cached = basePartClassCache[cn]
		if cached ~= nil then
			return cached
		end
		local ok = cn ~= "Terrain" and inst:IsA("BasePart")
		basePartClassCache[cn] = ok
		return ok
	end
	return inst:IsA("BasePart") and not inst:IsA("Terrain")
end

function GeomAudit.fromInstances(root, opts)
	local o = mergeOpts(opts)
	local all = rawDescendants(root)
	table.insert(all, 1, root)
	local skipAncestors = {}
	local charAncestors = {}
	local inboundRefs = {}
	local jointPairs = {}
	local function markRef(target)
		if isInstance(target) then
			if isBasePartNonTerrain(target) then
				inboundRefs[instKey(target)] = true
			else
				local ancPart = target:FindFirstAncestorWhichIsA("BasePart")
				if ancPart then
					inboundRefs[instKey(ancPart)] = true
				end
			end
		end
	end
	local function markJointPair(p0, p1)
		if isInstance(p0) and isInstance(p1) then
			local k0, k1 = tostring(instKey(p0)), tostring(instKey(p1))
			if k0 > k1 then k0, k1 = k1, k0 end
			jointPairs[k0 .. "|" .. k1] = true
		end
	end
	local function scanRefsIn(nodeList)
		for _, d in nodeList do
			local rk = refKindOf(d)
			if not rk then
				continue
			elseif rk == "joint" then
				local p0, p1 = safeRead(d, "Part0"), safeRead(d, "Part1")
				markRef(p0)
				markRef(p1)
				markJointPair(p0, p1)
			elseif rk == "constraint" then
				local a0, a1 = safeRead(d, "Attachment0"), safeRead(d, "Attachment1")
				local p0 = if a0 then safeRead(a0, "Parent") else nil
				local p1 = if a1 then safeRead(a1, "Parent") else nil
				if p0 then markRef(p0) end
				if p1 then markRef(p1) end
				markJointPair(p0, p1)
			elseif rk == "model" then
				markRef(safeRead(d, "PrimaryPart"))
			elseif rk == "objval" then
				markRef(safeRead(d, "Value"))
			elseif rk == "adornee" then
				markRef(safeRead(d, "Adornee"))
			elseif rk == "camera" then
				markRef(safeRead(d, "CameraSubject"))
			end
		end
	end
	for _, d in all do
		if safeRead(d, "ClassName") == "Humanoid" then
			local parent = safeRead(d, "Parent")
			if parent and parent:IsA("Model") then
				charAncestors[instKey(parent)] = true
				if not o.includeCharacters then
					skipAncestors[instKey(parent)] = true
				end
			end
		end
	end
	if o.refRoot then
		local rRoots = if isInstance(o.refRoot) then { o.refRoot } else o.refRoot
		for _, rr in rRoots do
			local desc = rawDescendants(rr)
			table.insert(desc, 1, rr)
			scanRefsIn(desc)
		end
	else
		scanRefsIn(all)
	end
	local allowSet = {}
	local hasAllowPaths = false
	for _, path in o.allowPaths or {} do
		allowSet[path] = true
		hasAllowPaths = true
	end
	local activeSolids, parkedSolids = {}, {}
	local stats = {
		totalParts = 0,
		skippedInvisible = 0,
		skippedCharacters = 0,
		skippedExempt = 0,
		skippedParked = 0,
		skippedViewport = 0,
		skippedBudget = 0,
		truncated = false,
		unsupported = 0,
	}
	local uniqueMeshCounter = 0
	local fullNameCache = {}
	local function cachedFullName(node)
		local nk = instKey(node)
		local name = fullNameCache[nk]
		if name then
			return name
		end
		local parent = safeRead(node, "Parent")
		local pClass = parent and safeRead(parent, "ClassName")
		if parent and pClass ~= "DataModel" then
			name = cachedFullName(parent) .. "." .. tostring(safeRead(node, "Name"))
		else
			name = tostring(safeRead(node, "Name"))
		end
		fullNameCache[nk] = name
		return name
	end

	local ancestorCache = {}
	local function resolveAncestors(node)
		local nk = instKey(node)
		local cached = ancestorCache[nk]
		if cached then
			return cached
		end
		local base = nil
		local parent = safeRead(node, "Parent")
		if node ~= root and parent then
			base = resolveAncestors(parent)
		end
		local insideViewport = (base and base.insideViewport) or (node ~= root and node:IsA("ViewportFrame"))
		local skippedChar = (base and base.skippedChar) or skipAncestors[nk] == true
		local inCharacter = (base and base.inCharacter) or charAncestors[nk] == true
		local allowOverlap = (base and base.allowOverlap) or hasTagOrAttr(node, "AllowOverlap") or hasTagOrAttr(node, "OrganicCluster")
		if not allowOverlap and hasAllowPaths and allowSet[cachedFullName(node)] then
			allowOverlap = true
		end
		local stageAttr = (base and base.stageAttr) or safeAttr(node, "TurntableStage") == true or safeAttr(node, "StagePart") == true
		local orbitAttr = (base and base.orbitAttr) or safeAttr(node, "TurntableOrbit") == true
		local rVal = safeAttr(node, "ClipRole")
		local roleAttr = if type(rVal) == "string" then rVal elseif base then base.roleAttr else nil
		local exempt = (base and base.exempt) or roleAttr == "Exempt"
		local compId = if base then base.compId else nil
		local compName = if base then base.compName else nil
		local compAncestors = if base then base.compAncestors else nil
		local cVal = safeAttr(node, "GeomComponent")
		if cVal == nil then
			cVal = safeAttr(node, "ClipStructure")
		end
		local addedKey = nil
		if cVal ~= nil then
			addedKey = "attr:" .. tostring(cVal)
			compId = addedKey
			compName = tostring(cVal)
		elseif node ~= root and node:IsA("Model") and not node:IsA("WorldRoot") then
			addedKey = nk
			compId = nk
			compName = cachedFullName(node)
		end
		if addedKey then
			local nextAnc = {}
			if compAncestors then
				for k2, v2 in compAncestors do nextAnc[k2] = v2 end
			end
			nextAnc[addedKey] = true
			compAncestors = nextAnc
		end
		local info = {
			insideViewport = insideViewport,
			skippedChar = skippedChar,
			inCharacter = inCharacter,
			allowOverlap = allowOverlap,
			stageAttr = stageAttr,
			orbitAttr = orbitAttr,
			roleAttr = roleAttr,
			exempt = exempt,
			compId = compId,
			compName = compName,
			compAncestors = compAncestors,
		}
		ancestorCache[nk] = info
		return info
	end

	local hiddenDirectComps = {}
	local hiddenAncComps = {}
	local maxParts = if type(o.maxParts) == "number" and o.maxParts > 0 then o.maxParts else math.huge

	for _, inst in all do
		if not isBasePartNonTerrain(inst) then
			continue
		end
		stats.totalParts += 1
		local anc = resolveAncestors(inst)
		if anc.insideViewport then
			stats.skippedViewport += 1
			continue
		end
		if anc.skippedChar then
			stats.skippedCharacters += 1
			continue
		end
		local allowOverlap = anc.allowOverlap
		local roleAttr = anc.roleAttr
		local exempt = anc.exempt
		local compId = anc.compId
		local compName = anc.compName
		local compAncestors = anc.compAncestors
		local alpha = safeRead(inst, "Transparency") or 0
		if alpha >= o.visibleAlpha then
			stats.skippedInvisible += 1
			if o.mode ~= "viewport" then
				if compId ~= nil then hiddenDirectComps[compId] = true end
				if compAncestors then
					for ak in compAncestors do hiddenAncComps[ak] = true end
				end
			end
			continue
		end
		local isSpawn = inst:IsA("SpawnLocation")
		if roleAttr == "Exempt" then
			exempt = true
		end
		if exempt then
			stats.skippedExempt += 1
			continue
		end
		local cf = safeRead(inst, "CFrame")
		local size = safeRead(inst, "Size")
		if not cf or not size then
			continue
		end
		local px, py, pz, r00, r01, r02, r10, r11, r12, r20, r21, r22 = cf:GetComponents()
		local m0 = { r00, r01, r02, r10, r11, r12, r20, r21, r22 }
		uniqueMeshCounter += 1
		local shape, sx, sy, sz, mAdj, wx, wy, wz, meshKey, hasMeshAdjust = shapeAndMeshAdjust(inst, size, m0, px, py, pz, uniqueMeshCounter)
		local isParked = o.skipParked and (wy <= o.parkedFloorY or wy >= o.parkedCeilY)
		if not isParked and #activeSolids >= maxParts then
			stats.skippedBudget += 1
			stats.truncated = true
			continue
		end
		if isParked and #activeSolids > 0 then
			stats.skippedParked += 1
			continue
		end
		local canCollide = safeRead(inst, "CanCollide") == true
		local maxDim = math.max(sx, sy, sz)
		local minDim = math.min(sx, sy, sz)
		local midDim = sx + sy + sz - maxDim - minDim
		local isStructural = roleAttr == "Structural" or (o.mode ~= "viewport" and roleAttr == nil and canCollide and (maxDim >= 8 or midDim >= 4))
		local isCollider = o.mode ~= "viewport" and canCollide and roleAttr ~= "Detail" and roleAttr ~= "Prop"
		local isFixed = isStructural or isCollider
		local partName = tostring(safeRead(inst, "Name"))
		local isStage, isOrbit = isStagePartName(partName)
		if anc.stageAttr then
			isStage = true
		end
		if anc.orbitAttr then
			isStage = true
			isOrbit = true
		end
		local ik = instKey(inst)
		local targetList = if isParked then parkedSolids else activeSolids
		local s = normalizeSolid({
			id = #targetList + 1,
			simId = simIdOf(inst),
			name = cachedFullName(inst),
			component = compName,
			componentId = compId,
			componentAncestors = compAncestors,
			x = wx, y = wy, z = wz,
			w = sx, h = sy, d = sz,
			m = mAdj,
			shape = shape,
			color = safeRead(inst, "Color"),
			material = safeRead(inst, "Material"),
			alpha = alpha,
			fixed = isFixed,
			collider = isCollider,
			canCollide = canCollide,
			hasMeshAdjust = hasMeshAdjust,
			isSpawnLocation = isSpawn,
			inCharacter = anc.inCharacter,
			allowOverlap = allowOverlap,
			turntableStage = isStage,
			turntableOrbit = isOrbit,
			source = inst,
			sourceKind = "instance",
			meshKey = meshKey,
			class = tostring(safeRead(inst, "ClassName")),
			hasContents = hasFunctionalContents(inst),
			hasInboundRef = inboundRefs[ik] == true,
			role = roleAttr or (if isStructural then "Structural" elseif not canCollide then "Detail" elseif maxDim < 2 then "Detail" else "Prop"),
		}, #targetList + 1)
		table.insert(targetList, s)
	end

	local finalSolids
	if #activeSolids > 0 then
		stats.skippedParked += #parkedSolids
		finalSolids = activeSolids
	else
		if #parkedSolids > maxParts then
			finalSolids = {}
			for i = 1, maxParts do
				finalSolids[i] = parkedSolids[i]
			end
			stats.skippedBudget += #parkedSolids - maxParts
			stats.truncated = true
		else
			finalSolids = parkedSolids
		end
	end

	if next(hiddenDirectComps) ~= nil then
		for _, s in finalSolids do
			if s.componentId ~= nil and (hiddenDirectComps[s.componentId] or hiddenAncComps[s.componentId]) then
				s.groupFixed = true
			elseif s.componentAncestors then
				for ak in s.componentAncestors do
					if hiddenDirectComps[ak] then
						s.groupFixed = true
						break
					end
				end
			end
		end
	end

	for i, s in finalSolids do
		s.id = i
		if s.shape == "other" or s.nonUniform then
			stats.unsupported += 1
		end
	end
	stats.jointPairs = jointPairs
	return finalSolids, stats
end

local function hullOf(s)
	local hx, hy, hz = s.w * 0.5, s.h * 0.5, s.d * 0.5
	local m = s.m
	local rx, ry, rz = m[1], m[4], m[7]
	local ux, uy, uz = m[2], m[5], m[8]
	local zx, zy, zz = m[3], m[6], m[9]
	if s.shape == "wedge" then
		local verts = {}
		local pts = {
			{ hx, -hy, hz }, { -hx, -hy, hz }, { hx, -hy, -hz },
			{ -hx, -hy, -hz }, { hx, hy, hz }, { -hx, hy, hz },
		}
		for _, pt in pts do
			local wx, wy, wz = toWorld(s, pt[1], pt[2], pt[3])
			table.insert(verts, { wx, wy, wz })
		end
		local snx, sny, snz = norm3(vecToWorld(m, 0, hz, -hy))
		local ax, ay, az = norm3(vecToWorld(m, 0, hy, hz))
		local v1, v2, v3, v4, v5, v6 = verts[1], verts[2], verts[3], verts[4], verts[5], verts[6]
		return {
			verts = verts,
			normals = { { rx, ry, rz }, { ux, uy, uz }, { zx, zy, zz }, { snx, sny, snz } },
			edges = { { rx, ry, rz }, { ux, uy, uz }, { zx, zy, zz }, { ax, ay, az } },
			edgeSegs = {
				{ v1, v2 }, { v3, v4 }, { v1, v3 }, { v2, v4 },
				{ v1, v5 }, { v2, v6 }, { v5, v6 }, { v3, v5 }, { v4, v6 },
			},
			polyFaces = {
				{ n = { -ux, -uy, -uz }, pts = { v1, v2, v4, v3 } },
				{ n = { zx, zy, zz }, pts = { v1, v5, v6, v2 } },
				{ n = { rx, ry, rz }, pts = { v1, v3, v5 } },
				{ n = { -rx, -ry, -rz }, pts = { v2, v6, v4 } },
				{ n = { snx, sny, snz }, pts = { v3, v4, v6, v5 } },
			},
		}
	elseif s.shape == "cylinder" then
		local verts = {}
		local normals = { { rx, ry, rz } }
		local edges = { { rx, ry, rz } }
		local rad = math.min(hy, hz)
		for _, sign in { -1, 1 } do
			for k = 0, 15 do
				local t = k * math.pi / 8
				local wx, wy, wz = toWorld(s, sign * hx, rad * math.cos(t), rad * math.sin(t))
				table.insert(verts, { wx, wy, wz })
			end
		end
		for k = 0, 7 do
			local t = k * math.pi / 8
			local nx, ny, nz = vecToWorld(m, 0, math.cos(t), math.sin(t))
			local ex, ey, ez = vecToWorld(m, 0, -math.sin(t), math.cos(t))
			table.insert(normals, { nx, ny, nz })
			table.insert(edges, { ex, ey, ez })
		end
		return { verts = verts, normals = normals, edges = edges }
	elseif s.shape == "ball" then
		local rad = math.min(hx, hy, hz)
		local verts = {}
		local dirs = {
			{ 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 },
		}
		local diag = 1 / math.sqrt(3)
		for _, sx in { -1, 1 } do
			for _, sy in { -1, 1 } do
				for _, sz in { -1, 1 } do
					table.insert(dirs, { sx * diag, sy * diag, sz * diag })
				end
			end
		end
		for _, d in dirs do
			table.insert(verts, { s.x + d[1] * rad, s.y + d[2] * rad, s.z + d[3] * rad })
		end
		return {
			verts = verts,
			normals = { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 }, { diag, diag, diag }, { -diag, diag, diag }, { diag, -diag, diag }, { diag, diag, -diag } },
			edges = { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 } },
		}
	end
	local verts = {}
	for _, sx in { -1, 1 } do
		for _, sy in { -1, 1 } do
			for _, sz in { -1, 1 } do
				local wx, wy, wz = toWorld(s, sx * hx, sy * hy, sz * hz)
				table.insert(verts, { wx, wy, wz })
			end
		end
	end
	return {
		verts = verts,
		normals = { { rx, ry, rz }, { ux, uy, uz }, { zx, zy, zz } },
		edges = { { rx, ry, rz }, { ux, uy, uz }, { zx, zy, zz } },
		edgeSegs = {
			{ verts[1], verts[2] }, { verts[3], verts[4] }, { verts[5], verts[6] }, { verts[7], verts[8] },
			{ verts[1], verts[3] }, { verts[2], verts[4] }, { verts[5], verts[7] }, { verts[6], verts[8] },
			{ verts[1], verts[5] }, { verts[2], verts[6] }, { verts[3], verts[7] }, { verts[4], verts[8] },
		},
	}
end

local function closestPointOnTri(px, py, pz, a, b, c)
	local abx, aby, abz = b[1] - a[1], b[2] - a[2], b[3] - a[3]
	local acx, acy, acz = c[1] - a[1], c[2] - a[2], c[3] - a[3]
	local apx, apy, apz = px - a[1], py - a[2], pz - a[3]
	local d1 = abx * apx + aby * apy + abz * apz
	local d2 = acx * apx + acy * apy + acz * apz
	if d1 <= 0 and d2 <= 0 then
		return a[1], a[2], a[3]
	end
	local bpx, bpy, bpz = px - b[1], py - b[2], pz - b[3]
	local d3 = abx * bpx + aby * bpy + abz * bpz
	local d4 = acx * bpx + acy * bpy + acz * bpz
	if d3 >= 0 and d4 <= d3 then
		return b[1], b[2], b[3]
	end
	local vc = d1 * d4 - d3 * d2
	if vc <= 0 and d1 >= 0 and d3 <= 0 then
		local v = d1 / (d1 - d3)
		return a[1] + v * abx, a[2] + v * aby, a[3] + v * abz
	end
	local cpx, cpy, cpz = px - c[1], py - c[2], pz - c[3]
	local d5 = abx * cpx + aby * cpy + abz * cpz
	local d6 = acx * cpx + acy * cpy + acz * cpz
	if d6 >= 0 and d5 <= d6 then
		return c[1], c[2], c[3]
	end
	local vb = d5 * d2 - d1 * d6
	if vb <= 0 and d2 >= 0 and d6 <= 0 then
		local w = d2 / (d2 - d6)
		return a[1] + w * acx, a[2] + w * acy, a[3] + w * acz
	end
	local va = d3 * d6 - d5 * d4
	if va <= 0 and (d4 - d3) >= 0 and (d5 - d6) >= 0 then
		local w = (d4 - d3) / ((d4 - d3) + (d5 - d6))
		return b[1] + w * (c[1] - b[1]), b[2] + w * (c[2] - b[2]), b[3] + w * (c[3] - b[3])
	end
	local denom = 1 / (va + vb + vc)
	local v = vb * denom
	local w = vc * denom
	return a[1] + abx * v + acx * w, a[2] + aby * v + acy * w, a[3] + abz * v + acz * w
end

local function satBallPoly(ball, polyHull)
	local r = math.min(ball.w, ball.h, ball.d) * 0.5
	local px, py, pz = ball.x, ball.y, ball.z
	local inside = true
	local maxSigned = -math.huge
	local bestN = { 0, 1, 0 }
	for _, face in polyHull.polyFaces do
		local n = face.n
		local p0 = face.pts[1]
		local sd = (px - p0[1]) * n[1] + (py - p0[2]) * n[2] + (pz - p0[3]) * n[3]
		if sd > 0 then
			inside = false
		end
		if sd > maxSigned then
			maxSigned = sd
			bestN = n
		end
	end
	if inside then
		return maxSigned - r, { bestN[1], bestN[2], bestN[3] }
	end
	local bestD2 = math.huge
	local bestQx, bestQy, bestQz = px, py, pz
	for _, face in polyHull.polyFaces do
		local pts = face.pts
		local v0 = pts[1]
		for k = 2, #pts - 1 do
			local qx, qy, qz = closestPointOnTri(px, py, pz, v0, pts[k], pts[k + 1])
			local dx, dy, dz = px - qx, py - qy, pz - qz
			local d2 = dx * dx + dy * dy + dz * dz
			if d2 < bestD2 then
				bestD2 = d2
				bestQx, bestQy, bestQz = qx, qy, qz
			end
		end
	end
	local dist = math.sqrt(bestD2)
	if dist > 1e-9 then
		return dist - r, { (px - bestQx) / dist, (py - bestQy) / dist, (pz - bestQz) / dist }
	end
	return -r, { bestN[1], bestN[2], bestN[3] }
end

local function closestSegSeg(p1, q1, p2, q2)
	local d1x, d1y, d1z = q1[1] - p1[1], q1[2] - p1[2], q1[3] - p1[3]
	local d2x, d2y, d2z = q2[1] - p2[1], q2[2] - p2[2], q2[3] - p2[3]
	local rx, ry, rz = p1[1] - p2[1], p1[2] - p2[2], p1[3] - p2[3]
	local a = d1x * d1x + d1y * d1y + d1z * d1z
	local e = d2x * d2x + d2y * d2y + d2z * d2z
	local f = d2x * rx + d2y * ry + d2z * rz
	local s, t
	if a <= 1e-12 and e <= 1e-12 then
		s, t = 0, 0
	elseif a <= 1e-12 then
		s = 0
		t = math.clamp(f / e, 0, 1)
	else
		local c = d1x * rx + d1y * ry + d1z * rz
		if e <= 1e-12 then
			t = 0
			s = math.clamp(-c / a, 0, 1)
		else
			local b = d1x * d2x + d1y * d2y + d1z * d2z
			local denom = a * e - b * b
			if denom ~= 0 then
				s = math.clamp((b * f - c * e) / denom, 0, 1)
			else
				s = 0
			end
			t = (b * s + f) / e
			if t < 0 then
				t = 0
				s = math.clamp(-c / a, 0, 1)
			elseif t > 1 then
				t = 1
				s = math.clamp((b - c) / a, 0, 1)
			end
		end
	end
	return p1[1] + d1x * s, p1[2] + d1y * s, p1[3] + d1z * s,
		p2[1] + d2x * t, p2[2] + d2y * t, p2[3] + d2z * t
end

local function satBallBall(a, b)
	local ra = math.min(a.w, a.h, a.d) * 0.5
	local rb = math.min(b.w, b.h, b.d) * 0.5
	local dx, dy, dz = b.x - a.x, b.y - a.y, b.z - a.z
	local nx, ny, nz, dist = norm3(dx, dy, dz)
	local gap = dist - (ra + rb)
	if dist < 1e-9 then
		return gap, { 0, 1, 0 }
	end
	return gap, { nx, ny, nz }
end

local function satBallBox(ball, box)
	local r = math.min(ball.w, ball.h, ball.d) * 0.5
	local lx, ly, lz = toLocal(box, ball.x, ball.y, ball.z)
	local hx, hy, hz = box.w * 0.5, box.h * 0.5, box.d * 0.5
	local cx = math.clamp(lx, -hx, hx)
	local cy = math.clamp(ly, -hy, hy)
	local cz = math.clamp(lz, -hz, hz)
	local dx, dy, dz = lx - cx, ly - cy, lz - cz
	local d2 = dx * dx + dy * dy + dz * dz
	if d2 > 1e-12 then
		local dist = math.sqrt(d2)
		local wx, wy, wz = vecToWorld(box.m, dx / dist, dy / dist, dz / dist)
		return dist - r, { wx, wy, wz }
	end
	local ox, oy, oz = hx - math.abs(lx), hy - math.abs(ly), hz - math.abs(lz)
	local ax, ay, az, pen = 0, 1, 0, oy
	if ox <= oy and ox <= oz then
		ax, ay, az, pen = if lx >= 0 then 1 else -1, 0, 0, ox
	elseif oy <= oz then
		ax, ay, az, pen = 0, if ly >= 0 then 1 else -1, 0, oy
	else
		ax, ay, az, pen = 0, 0, if lz >= 0 then 1 else -1, oz
	end
	local wx, wy, wz = vecToWorld(box.m, ax, ay, az)
	return -(pen + r), { wx, wy, wz }
end

local function satBallCylinder(ball, cyl)
	local rb = math.min(ball.w, ball.h, ball.d) * 0.5
	local rc = math.min(cyl.h, cyl.d) * 0.5
	local hx = cyl.w * 0.5
	local lx, ly, lz = toLocal(cyl, ball.x, ball.y, ball.z)
	local cx = math.clamp(lx, -hx, hx)
	local radDist = math.sqrt(ly * ly + lz * lz)
	local cy, cz = ly, lz
	if radDist > rc and radDist > 1e-9 then
		cy = ly * (rc / radDist)
		cz = lz * (rc / radDist)
	end
	local dx, dy, dz = lx - cx, ly - cy, lz - cz
	local d2 = dx * dx + dy * dy + dz * dz
	if d2 > 1e-12 then
		local dist = math.sqrt(d2)
		local wx, wy, wz = vecToWorld(cyl.m, dx / dist, dy / dist, dz / dist)
		return dist - rb, { wx, wy, wz }
	end
	local penX = hx - math.abs(lx)
	local penR = rc - radDist
	local ax, ay, az, pen
	if penX <= penR then
		ax, ay, az, pen = if lx >= 0 then 1 else -1, 0, 0, penX
	elseif radDist > 1e-9 then
		ax, ay, az, pen = 0, ly / radDist, lz / radDist, penR
	else
		ax, ay, az, pen = 0, 1, 0, penR
	end
	local wx, wy, wz = vecToWorld(cyl.m, ax, ay, az)
	return -(pen + rb), { wx, wy, wz }
end

function GeomAudit.sat(a, b, hullA, hullB)
	if a.shape == "ball" and b.shape == "ball" then
		return satBallBall(a, b)
	elseif a.shape == "ball" and b.shape == "box" then
		local gap, axis = satBallBox(a, b)
		return gap, { -axis[1], -axis[2], -axis[3] }
	elseif b.shape == "ball" and a.shape == "box" then
		return satBallBox(b, a)
	elseif a.shape == "ball" and b.shape == "cylinder" then
		local gap, axis = satBallCylinder(a, b)
		return gap, { -axis[1], -axis[2], -axis[3] }
	elseif b.shape == "ball" and a.shape == "cylinder" then
		return satBallCylinder(b, a)
	end
	local ha = hullA or hullOf(a)
	local hb = hullB or hullOf(b)
	if a.shape == "ball" and hb.polyFaces then
		local gap, axis = satBallPoly(a, hb)
		return gap, { -axis[1], -axis[2], -axis[3] }
	elseif b.shape == "ball" and ha.polyFaces then
		return satBallPoly(b, ha)
	end
	local maxGap = -math.huge
	local bestAxis = nil
	local function projectSphere(s, nx, ny, nz)
		local c = s.x * nx + s.y * ny + s.z * nz
		local r = math.min(s.w, s.h, s.d) * 0.5
		return c - r, c + r
	end
	local function projectCylinder(s, nx, ny, nz)
		local m = s.m
		local c = s.x * nx + s.y * ny + s.z * nz
		local axisDot = m[1] * nx + m[4] * ny + m[7] * nz
		local sinSq = math.max(0, 1 - axisDot * axisDot)
		local ext = math.abs(axisDot) * (s.w * 0.5) + math.sqrt(sinSq) * (math.min(s.h, s.d) * 0.5)
		return c - ext, c + ext
	end
	local function projectHull(h, s, nx, ny, nz)
		if s.shape == "ball" then
			return projectSphere(s, nx, ny, nz)
		elseif s.shape == "cylinder" then
			return projectCylinder(s, nx, ny, nz)
		end
		local lo, hi = math.huge, -math.huge
		for _, v in h.verts do
			local p = v[1] * nx + v[2] * ny + v[3] * nz
			if p < lo then lo = p end
			if p > hi then hi = p end
		end
		return lo, hi
	end
	local function testAxis(ax, ay, az)
		local nx, ny, nz, len = norm3(ax, ay, az)
		if len < 1e-5 then
			return
		end
		local aLo, aHi = projectHull(ha, a, nx, ny, nz)
		local bLo, bHi = projectHull(hb, b, nx, ny, nz)
		local gapPos = bLo - aHi
		local gapNeg = aLo - bHi
		if gapPos >= gapNeg then
			if gapPos > maxGap then
				maxGap = gapPos
				bestAxis = { nx, ny, nz }
			end
		else
			if gapNeg > maxGap then
				maxGap = gapNeg
				bestAxis = { -nx, -ny, -nz }
			end
		end
	end
	for _, n in ha.normals do testAxis(n[1], n[2], n[3]) end
	for _, n in hb.normals do testAxis(n[1], n[2], n[3]) end
	for _, ea in ha.edges do
		for _, eb in hb.edges do
			local cx, cy, cz = cross3(ea[1], ea[2], ea[3], eb[1], eb[2], eb[3])
			testAxis(cx, cy, cz)
		end
	end
	if a.shape == "cylinder" or b.shape == "cylinder" then
		local dx, dy, dz = b.x - a.x, b.y - a.y, b.z - a.z
		testAxis(dx, dy, dz)
		local function testCylAgainstHull(cyl, otherHull)
			local ax, ay, az = cyl.m[1], cyl.m[4], cyl.m[7]
			local hx = cyl.w * 0.5
			local p1 = { cyl.x - ax * hx, cyl.y - ay * hx, cyl.z - az * hx }
			local q1 = { cyl.x + ax * hx, cyl.y + ay * hx, cyl.z + az * hx }
			local proj = dx * ax + dy * ay + dz * az
			testAxis(dx - ax * proj, dy - ay * proj, dz - az * proj)
			for _, v in otherHull.verts do
				local vx, vy, vz = v[1] - cyl.x, v[2] - cyl.y, v[3] - cyl.z
				local vp = vx * ax + vy * ay + vz * az
				testAxis(vx - ax * vp, vy - ay * vp, vz - az * vp)
			end
			if otherHull.edgeSegs then
				for _, seg in otherHull.edgeSegs do
					local c1x, c1y, c1z, c2x, c2y, c2z = closestSegSeg(p1, q1, seg[1], seg[2])
					local sx, sy, sz = c2x - c1x, c2y - c1y, c2z - c1z
					testAxis(sx, sy, sz)
					local sp = sx * ax + sy * ay + sz * az
					testAxis(sx - ax * sp, sy - ay * sp, sz - az * sp)
				end
			end
		end
		if a.shape == "cylinder" then
			testCylAgainstHull(a, hb)
		end
		if b.shape == "cylinder" then
			testCylAgainstHull(b, ha)
		end
	end
	if a.shape == "ball" then
		for _, v in hb.verts do testAxis(v[1] - a.x, v[2] - a.y, v[3] - a.z) end
	elseif b.shape == "ball" then
		for _, v in ha.verts do testAxis(b.x - v[1], b.y - v[2], b.z - v[3]) end
	end
	return maxGap, bestAxis or { 0, 1, 0 }
end

local function basisForNormal(nx, ny, nz)
	local sx, sy, sz = 0, 1, 0
	if math.abs(ny) > 0.9 then
		sx, sy, sz = 1, 0, 0
	end
	local ux, uy, uz = norm3(cross3(sx, sy, sz, nx, ny, nz))
	local vx, vy, vz = cross3(nx, ny, nz, ux, uy, uz)
	return ux, uy, uz, vx, vy, vz
end

local function facesOf(s)
	local hx, hy, hz = s.w * 0.5, s.h * 0.5, s.d * 0.5
	local m = s.m
	local out = {}
	local function addFace(faceId, axisIdx, sideSign, lnx, lny, lnz, localPts)
		local nx, ny, nz = norm3(vecToWorld(m, lnx, lny, lnz))
		local poly = {}
		local minX, minY, minZ = math.huge, math.huge, math.huge
		local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
		for i, pt in localPts do
			local wx, wy, wz = toWorld(s, pt[1], pt[2], pt[3])
			poly[i] = { wx, wy, wz }
			if wx < minX then minX = wx end
			if wy < minY then minY = wy end
			if wz < minZ then minZ = wz end
			if wx > maxX then maxX = wx end
			if wy > maxY then maxY = wy end
			if wz > maxZ then maxZ = wz end
		end
		local rdx, rdy, rdz = maxX - minX, maxY - minY, maxZ - minZ
		table.insert(out, {
			faceId = faceId,
			axisIdx = axisIdx,
			sideSign = sideSign,
			nx = nx, ny = ny, nz = nz,
			d = dot3(nx, ny, nz, poly[1][1], poly[1][2], poly[1][3]),
			cx = (minX + maxX) * 0.5,
			cy = (minY + maxY) * 0.5,
			cz = (minZ + maxZ) * 0.5,
			rad = 0.5 * math.sqrt(rdx * rdx + rdy * rdy + rdz * rdz),
			poly = poly,
			x0 = minX, y0 = minY, z0 = minZ,
			x1 = maxX, y1 = maxY, z1 = maxZ,
		})
	end
	if s.shape == "box" then
		addFace(1, 1, -1, -1, 0, 0, { { -hx, -hy, -hz }, { -hx, -hy, hz }, { -hx, hy, hz }, { -hx, hy, -hz } })
		addFace(2, 1, 1, 1, 0, 0, { { hx, -hy, -hz }, { hx, hy, -hz }, { hx, hy, hz }, { hx, -hy, hz } })
		addFace(3, 2, -1, 0, -1, 0, { { -hx, -hy, -hz }, { hx, -hy, -hz }, { hx, -hy, hz }, { -hx, -hy, hz } })
		addFace(4, 2, 1, 0, 1, 0, { { -hx, hy, -hz }, { -hx, hy, hz }, { hx, hy, hz }, { hx, hy, -hz } })
		addFace(5, 3, -1, 0, 0, -1, { { -hx, -hy, -hz }, { -hx, hy, -hz }, { hx, hy, -hz }, { hx, -hy, -hz } })
		addFace(6, 3, 1, 0, 0, 1, { { -hx, -hy, hz }, { hx, -hy, hz }, { hx, hy, hz }, { -hx, hy, hz } })
	elseif s.shape == "wedge" then
		addFace(3, 2, -1, 0, -1, 0, { { hx, -hy, hz }, { hx, -hy, -hz }, { -hx, -hy, -hz }, { -hx, -hy, hz } })
		addFace(6, 3, 1, 0, 0, 1, { { hx, hy, hz }, { hx, -hy, hz }, { -hx, -hy, hz }, { -hx, hy, hz } })
		addFace(7, 0, 1, 0, hz, -hy, { { -hx, hy, hz }, { hx, hy, hz }, { hx, -hy, -hz }, { -hx, -hy, -hz } })
		addFace(1, 1, -1, -1, 0, 0, { { -hx, -hy, -hz }, { -hx, -hy, hz }, { -hx, hy, hz } })
		addFace(2, 1, 1, 1, 0, 0, { { hx, -hy, -hz }, { hx, hy, hz }, { hx, -hy, hz } })
	elseif s.shape == "cylinder" then
		local r = math.min(hy, hz)
		for _, sign in { -1, 1 } do
			local pts = {}
			for k = 0, 15 do
				local t = k * math.pi / 8
				table.insert(pts, { sign * hx, r * math.cos(t), r * math.sin(t) })
			end
			addFace(if sign < 0 then 1 else 2, 1, sign, sign, 0, 0, pts)
		end
	end
	return out
end

local function projectCCW(poly, ux, uy, uz, vx, vy, vz)
	local n = #poly
	local pts = table.create(n)
	for i = 1, n do
		local p = poly[i]
		pts[i] = {
			p[1] * ux + p[2] * uy + p[3] * uz,
			p[1] * vx + p[2] * vy + p[3] * vz,
		}
	end
	local a2 = 0
	for i = 1, n do
		local p, q = pts[i], pts[if i == n then 1 else i + 1]
		a2 += p[1] * q[2] - q[1] * p[2]
	end
	if a2 < 0 then
		for i = 1, n // 2 do
			pts[i], pts[n - i + 1] = pts[n - i + 1], pts[i]
		end
	end
	return pts
end

local function clipPolygon2D(subject, clip)
	local out = subject
	for i = 1, #clip do
		local a, b = clip[i], clip[i % #clip + 1]
		local input = out
		out = {}
		if #input == 0 then
			break
		end
		local bax, bay = b[1] - a[1], b[2] - a[2]
		local prev = input[#input]
		local sp = bax * (prev[2] - a[2]) - bay * (prev[1] - a[1])
		for _, cur in input do
			local sc = bax * (cur[2] - a[2]) - bay * (cur[1] - a[1])
			if sc >= -1e-9 then
				if sp < -1e-9 then
					local t = sp / (sp - sc)
					table.insert(out, { prev[1] + (cur[1] - prev[1]) * t, prev[2] + (cur[2] - prev[2]) * t })
				end
				table.insert(out, cur)
			elseif sp >= -1e-9 then
				local t = sp / (sp - sc)
				table.insert(out, { prev[1] + (cur[1] - prev[1]) * t, prev[2] + (cur[2] - prev[2]) * t })
			end
			prev, sp = cur, sc
		end
	end
	return out
end

local function polyStats2D(pts)
	local area2, cx, cy = 0, 0, 0
	local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
	for i = 1, #pts do
		local p, q = pts[i], pts[i % #pts + 1]
		local w = p[1] * q[2] - q[1] * p[2]
		area2 += w
		cx += (p[1] + q[1]) * w
		cy += (p[2] + q[2]) * w
		minX, minY = math.min(minX, p[1]), math.min(minY, p[2])
		maxX, maxY = math.max(maxX, p[1]), math.max(maxY, p[2])
	end
	local span = math.min(maxX - minX, maxY - minY)
	if math.abs(area2) < 1e-9 then
		return 0, 0, 0, 0
	end
	return math.abs(area2) * 0.5, cx / (3 * area2), cy / (3 * area2), span
end

local function faceConflict(fa, fb, gap, minArea, minLinear, checkOpposing)
	local nd = dot3(fa.nx, fa.ny, fa.nz, fb.nx, fb.ny, fb.nz)
	local sameDir = nd >= GeomAudit.NORMAL_DOT
	local oppDir = checkOpposing and nd <= -GeomAudit.NORMAL_DOT
	if not sameDir and not oppDir then
		return nil
	end
	local quickDist = math.abs(dot3(fb.nx, fb.ny, fb.nz, fa.cx, fa.cy, fa.cz) - fb.d)
	if quickDist > gap + fa.rad * 0.025 + 1e-3 then
		return nil
	end
	local ux, uy, uz, vx, vy, vz = basisForNormal(fa.nx, fa.ny, fa.nz)
	local pa = projectCCW(fa.poly, ux, uy, uz, vx, vy, vz)
	local pb = projectCCW(fb.poly, ux, uy, uz, vx, vy, vz)
	local shared = clipPolygon2D(pb, pa)
	if #shared < 3 then
		return nil
	end
	local area, cx, cy, minSpan = polyStats2D(shared)
	if minSpan < minLinear or area < minArea then
		return nil
	end
	local mx = fa.nx * fa.d + ux * cx + vx * cy
	local my = fa.ny * fa.d + uy * cx + vy * cy
	local mz = fa.nz * fa.d + uz * cx + vz * cy
	local distB = dot3(fb.nx, fb.ny, fb.nz, mx, my, mz) - fb.d
	local sep = math.abs(distB)
	if sep >= gap - 1e-4 then
		return nil
	end
	local samplePts = { { mx, my, mz } }
	local step = math.max(1, #shared // 6)
	for idx = 1, #shared, step do
		local q = shared[idx]
		local ix = cx + (q[1] - cx) * 0.85
		local iy = cy + (q[2] - cy) * 0.85
		table.insert(samplePts, {
			fa.nx * fa.d + ux * ix + vx * iy,
			fa.ny * fa.d + uy * ix + vy * iy,
			fa.nz * fa.d + uz * ix + vz * iy,
		})
	end
	return {
		area = area,
		sep = sep,
		signedAB = distB,
		sameDir = sameDir,
		at = { mx, my, mz },
		samples = samplePts,
		normal = { fa.nx, fa.ny, fa.nz },
		fa = fa,
		fb = fb,
	}
end

local function pointInsideSolid(s, wx, wy, wz)
	local lx, ly, lz = toLocal(s, wx, wy, wz)
	local hx, hy, hz = s.w * 0.5, s.h * 0.5, s.d * 0.5
	if math.abs(lx) > hx or math.abs(ly) > hy or math.abs(lz) > hz then
		return false
	end
	if s.shape == "wedge" then
		return hz * ly - hy * lz <= 1e-5
	elseif s.shape == "cylinder" then
		local r = math.min(hy, hz)
		return ly * ly + lz * lz <= r * r + 1e-5
	elseif s.shape == "ball" then
		local r = math.min(hx, hy, hz)
		return lx * lx + ly * ly + lz * lz <= r * r + 1e-5
	end
	return true
end

local function outsideDistance(s, wx, wy, wz)
	local lx, ly, lz = toLocal(s, wx, wy, wz)
	local hx, hy, hz = s.w * 0.5, s.h * 0.5, s.d * 0.5
	if s.shape == "ball" then
		return math.sqrt(lx * lx + ly * ly + lz * lz) - math.min(hx, hy, hz)
	end
	local best = math.max(math.abs(lx) - hx, math.abs(ly) - hy, math.abs(lz) - hz)
	if s.shape == "cylinder" then
		best = math.max(math.abs(lx) - hx, math.sqrt(ly * ly + lz * lz) - math.min(hy, hz))
	elseif s.shape == "wedge" then
		local d = (hz * ly - hy * lz) / math.sqrt(hz * hz + hy * hy)
		best = math.max(best, d)
	end
	return best
end

local function signedMaxOutside(small, large, hullSmall)
	if small.nonUniform then
		local hx, hy, hz = small.w * 0.5, small.h * 0.5, small.d * 0.5
		local worst = -math.huge
		for _, sx in { -1, 1 } do
			for _, sy in { -1, 1 } do
				for _, sz in { -1, 1 } do
					local wx, wy, wz = toWorld(small, sx * hx, sy * hy, sz * hz)
					local d = outsideDistance(large, wx, wy, wz)
					if d > worst then worst = d end
				end
			end
		end
		return worst
	elseif small.shape == "ball" then
		local rs = math.min(small.w, small.h, small.d) * 0.5
		return outsideDistance(large, small.x, small.y, small.z) + rs
	elseif small.shape == "cylinder" then
		local rs = math.min(small.h, small.d) * 0.5
		local hxs = small.w * 0.5
		if large.shape == "ball" then
			local rl = math.min(large.w, large.h, large.d) * 0.5
			local lx, ly, lz = toLocal(small, large.x, large.y, large.z)
			local dx = math.abs(lx) + hxs
			local dr = math.sqrt(ly * ly + lz * lz) + rs
			return math.sqrt(dx * dx + dr * dr) - rl
		end
		local sm = small.m
		local sax, say, saz = sm[1], sm[4], sm[7]
		local function cylMaxAlong(nx, ny, nz)
			local c = small.x * nx + small.y * ny + small.z * nz
			local adot = sax * nx + say * ny + saz * nz
			local sinSq = math.max(0, 1 - adot * adot)
			return c + math.abs(adot) * hxs + math.sqrt(sinSq) * rs
		end
		local worst = -math.huge
		local lm = large.m
		local hx, hy, hz = large.w * 0.5, large.h * 0.5, large.d * 0.5
		if large.shape == "box" or large.shape == "wedge" then
			local halfs = { hx, hy, hz }
			for axis = 1, 3 do
				local nx, ny, nz = lm[axis], lm[axis + 3], lm[axis + 6]
				local lc = large.x * nx + large.y * ny + large.z * nz
				local dPos = cylMaxAlong(nx, ny, nz) - (lc + halfs[axis])
				local dNeg = cylMaxAlong(-nx, -ny, -nz) - (-lc + halfs[axis])
				if dPos > worst then worst = dPos end
				if dNeg > worst then worst = dNeg end
			end
			if large.shape == "wedge" then
				local snx, sny, snz = norm3(vecToWorld(lm, 0, hz, -hy))
				local sd = dot3(snx, sny, snz, large.x, large.y, large.z)
				local dSlope = cylMaxAlong(snx, sny, snz) - sd
				if dSlope > worst then worst = dSlope end
			end
			return worst
		elseif large.shape == "cylinder" then
			local nx, ny, nz = lm[1], lm[4], lm[7]
			local lc = large.x * nx + large.y * ny + large.z * nz
			worst = math.max(
				cylMaxAlong(nx, ny, nz) - (lc + hx),
				cylMaxAlong(-nx, -ny, -nz) - (-lc + hx)
			)
			local rl = math.min(hy, hz)
			for _, sign in { -1, 1 } do
				local ex = small.x + sax * (sign * hxs)
				local ey = small.y + say * (sign * hxs)
				local ez = small.z + saz * (sign * hxs)
				local _, ly, lz = toLocal(large, ex, ey, ez)
				local rBound = math.sqrt(ly * ly + lz * lz) + rs - rl
				if rBound > worst then worst = rBound end
			end
			return worst
		end
	end
	local h = hullSmall or hullOf(small)
	local worst = -math.huge
	for _, v in h.verts do
		local d = outsideDistance(large, v[1], v[2], v[3])
		if d > worst then
			worst = d
		end
	end
	return worst
end

local function isAxisAligned90(ma, mb)
	for i = 1, 3 do
		local ax, ay, az = ma[i], ma[i + 3], ma[i + 6]
		local matched = false
		for j = 1, 3 do
			local bx, by, bz = mb[j], mb[j + 3], mb[j + 6]
			if math.abs(dot3(ax, ay, az, bx, by, bz)) >= GeomAudit.NORMAL_DOT then
				matched = true
				break
			end
		end
		if not matched then
			return false
		end
	end
	return true
end

local function axisSinTheta(ax, ay, az, bx, by, bz)
	local cx, cy, cz = cross3(ax, ay, az, bx, by, bz)
	return math.sqrt(cx * cx + cy * cy + cz * cz)
end

local function isDuplicate(a, b, tol)
	if a.class ~= b.class or a.shape ~= b.shape or a.meshKey ~= b.meshKey or a.nonUniform ~= b.nonUniform then
		return false, 0
	end
	local minDim = math.min(a.w, a.h, a.d, b.w, b.h, b.d)
	local maxSpan = math.max(a.w, a.h, a.d, b.w, b.h, b.d)
	local effTol = math.min(tol, math.max(1e-4, minDim * 0.45))
	local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
	local cDistSq = dx * dx + dy * dy + dz * dz
	if cDistSq > effTol * effTol then
		return false, 0
	end
	local maxDiff = math.sqrt(cDistSq)
	if a.shape == "ball" and not a.nonUniform then
		local sd = math.abs(math.min(a.w, a.h, a.d) - math.min(b.w, b.h, b.d))
		return sd <= effTol, math.max(maxDiff, sd)
	elseif a.shape == "cylinder" and not a.nonUniform then
		local ax, ay, az = a.m[1], a.m[4], a.m[7]
		local bx, by, bz = b.m[1], b.m[4], b.m[7]
		local ad = math.abs(dot3(ax, ay, az, bx, by, bz))
		local angDisp = 0.5 * maxSpan * axisSinTheta(ax, ay, az, bx, by, bz)
		local dw = math.abs(a.w - b.w)
		local dr = math.abs(math.min(a.h, a.d) - math.min(b.h, b.d))
		local ok = ad >= GeomAudit.NORMAL_DOT and angDisp <= effTol and dw <= effTol and dr <= effTol
		return ok, math.max(maxDiff, dw, dr, angDisp)
	elseif a.shape == "cylinder" and a.nonUniform then
		local ax1, ay1, az1 = a.m[1], a.m[4], a.m[7]
		local bx1, by1, bz1 = b.m[1], b.m[4], b.m[7]
		local ad1 = math.abs(dot3(ax1, ay1, az1, bx1, by1, bz1))
		local dw = math.abs(a.w - b.w)
		local ang1 = 0.5 * maxSpan * axisSinTheta(ax1, ay1, az1, bx1, by1, bz1)
		if ad1 < GeomAudit.NORMAL_DOT or dw > effTol or ang1 > effTol then
			return false, 0
		end
		maxDiff = math.max(maxDiff, dw, ang1)
		local as = { a.w, a.h, a.d }
		local bs = { b.w, b.h, b.d }
		local usedB = { true, false, false }
		for i = 2, 3 do
			local ax, ay, az = a.m[i], a.m[i + 3], a.m[i + 6]
			local found = false
			for j = 2, 3 do
				if not usedB[j] then
					local bx, by, bz = b.m[j], b.m[j + 3], b.m[j + 6]
					local ad = math.abs(dot3(ax, ay, az, bx, by, bz))
					local sd = math.abs(as[i] - bs[j])
					local angDisp = 0.5 * maxSpan * axisSinTheta(ax, ay, az, bx, by, bz)
					if ad >= GeomAudit.NORMAL_DOT and sd <= effTol and angDisp <= effTol then
						usedB[j] = true
						found = true
						maxDiff = math.max(maxDiff, sd, angDisp)
						break
					end
				end
			end
			if not found then
				return false, 0
			end
		end
		return true, maxDiff
	elseif a.shape == "wedge" or a.shape == "other" then
		local as = { a.w, a.h, a.d }
		local bs = { b.w, b.h, b.d }
		for i = 1, 3 do
			local ax, ay, az = a.m[i], a.m[i + 3], a.m[i + 6]
			local bx, by, bz = b.m[i], b.m[i + 3], b.m[i + 6]
			local d = dot3(ax, ay, az, bx, by, bz)
			local sd = math.abs(as[i] - bs[i])
			local angDisp = 0.5 * maxSpan * axisSinTheta(ax, ay, az, bx, by, bz)
			if d < GeomAudit.NORMAL_DOT or sd > effTol or angDisp > effTol then
				return false, 0
			end
			maxDiff = math.max(maxDiff, sd, angDisp)
		end
		return true, maxDiff
	end
	local as = { a.w, a.h, a.d }
	local bs = { b.w, b.h, b.d }
	local usedB = { false, false, false }
	for i = 1, 3 do
		local ax, ay, az = a.m[i], a.m[i + 3], a.m[i + 6]
		local found = false
		for j = 1, 3 do
			if not usedB[j] then
				local bx, by, bz = b.m[j], b.m[j + 3], b.m[j + 6]
				local ad = math.abs(dot3(ax, ay, az, bx, by, bz))
				local sd = math.abs(as[i] - bs[j])
				local angDisp = 0.5 * maxSpan * axisSinTheta(ax, ay, az, bx, by, bz)
				if ad >= GeomAudit.NORMAL_DOT and sd <= effTol and angDisp <= effTol then
					usedB[j] = true
					found = true
					maxDiff = math.max(maxDiff, sd, angDisp)
					break
				end
			end
		end
		if not found then
			return false, 0
		end
	end
	return true, maxDiff
end

local function cellHash(x, y, z)
	return (x + 32768) * 4294967296 + (y + 32768) * 65536 + (z + 32768)
end

local function buildSpatialIndex(solids, pad)
	local cell = 8
	local b = GeomAudit.bounds(solids)
	if b and b.span > 0 then
		cell = math.clamp(b.span / 16, 2, 24)
	end
	local coarseCell = cell * 8
	local cells, coarseCells, big = {}, {}, {}
	for i, s in solids do
		local ex, ey, ez = worldExtents(s)
		ex += pad
		ey += pad
		ez += pad
		local loX, loY, loZ = s.x - ex, s.y - ey, s.z - ez
		local hiX, hiY, hiZ = s.x + ex, s.y + ey, s.z + ez
		local x0, x1 = math.floor(loX / cell), math.floor(hiX / cell)
		local y0, y1 = math.floor(loY / cell), math.floor(hiY / cell)
		local z0, z1 = math.floor(loZ / cell), math.floor(hiZ / cell)
		local cx0, cx1 = math.floor(loX / coarseCell), math.floor(hiX / coarseCell)
		local cy0, cy1 = math.floor(loY / coarseCell), math.floor(hiY / coarseCell)
		local cz0, cz1 = math.floor(loZ / coarseCell), math.floor(hiZ / coarseCell)
		local coarseCount = (cx1 - cx0 + 1) * (cy1 - cy0 + 1) * (cz1 - cz0 + 1)
		if (x1 - x0 + 1) * (y1 - y0 + 1) * (z1 - z0 + 1) <= 128 then
			for x = x0, x1 do
				for y = y0, y1 do
					for z = z0, z1 do
						local k = cellHash(x, y, z)
						local list = cells[k]
						if not list then
							list = {}
							cells[k] = list
						end
						table.insert(list, i)
					end
				end
			end
		elseif coarseCount <= 128 then
			for x = cx0, cx1 do
				for y = cy0, cy1 do
					for z = cz0, cz1 do
						local ck = cellHash(x, y, z)
						local list = coarseCells[ck]
						if not list then
							list = {}
							coarseCells[ck] = list
						end
						table.insert(list, i)
					end
				end
			end
		else
			table.insert(big, i)
		end
	end
	local function queryPoint(px, py, pz)
		local fk = cellHash(math.floor(px / cell), math.floor(py / cell), math.floor(pz / cell))
		local ck = cellHash(math.floor(px / coarseCell), math.floor(py / coarseCell), math.floor(pz / coarseCell))
		return cells[fk], coarseCells[ck], big
	end
	return { queryPoint = queryPoint }
end

local function isNestedComponent(a, b)
	if a.componentId == nil or b.componentId == nil then
		return false
	end
	if a.componentId == b.componentId then
		return true
	end
	if a.componentAncestors and a.componentAncestors[b.componentId] then
		return true
	end
	if b.componentAncestors and b.componentAncestors[a.componentId] then
		return true
	end
	return false
end

local function pairAllowed(a, b, allowPairs)
	if a.allowOverlap or b.allowOverlap then
		return true
	end
	if not allowPairs then
		return false
	end
	local ca, cb = a.component, b.component
	if ca and cb then
		if allowPairs[ca .. "|" .. cb] == true or allowPairs[cb .. "|" .. ca] == true then
			return true
		end
	end
	local ia, ib = a.componentId, b.componentId
	if ia and ib then
		local sa, sb = tostring(ia), tostring(ib)
		if allowPairs[sa .. "|" .. sb] == true or allowPairs[sb .. "|" .. sa] == true then
			return true
		end
	end
	return false
end

function GeomAudit.audit(solidsRaw, opts)
	local o = mergeOpts(opts)
	local solids = {}
	local unsupported = 0
	for i, raw in solidsRaw do
		local s = if raw.__norm then raw else normalizeSolid(raw, i)
		if s.shape == "other" or s.nonUniform then
			unsupported += 1
		end
		solids[i] = s
	end
	local overall = GeomAudit.bounds(solids)
	local effectiveGap = o.gap
	local camPos = o.cameraPos
	local camLook = o.cameraLook
	local camRight, camUp = nil, nil
	if o.cameraCf then
		local okC, cx, cy, cz, r00, r01, r02, r10, r11, r12, r20, r21, r22 = pcall(function()
			return o.cameraCf:GetComponents()
		end)
		if okC and type(cx) == "number" then
			camPos = { cx, cy, cz }
			camRight = { r00, r10, r20 }
			camUp = { r01, r11, r21 }
			camLook = { -r02, -r12, -r22 }
		else
			local okP, p = pcall(function() return o.cameraCf.Position end)
			local okL, lv = pcall(function() return o.cameraCf.LookVector end)
			if okP and p then camPos = { p.X, p.Y, p.Z } end
			if okL and lv then camLook = { lv.X, lv.Y, lv.Z } end
		end
	end
	if o.mode == "viewport" then
		effectiveGap = GeomAudit.gapForViewport(if overall then overall.span else 6, o)
	elseif camPos and overall then
		local dx = overall.center[1] - camPos[1]
		local dy = overall.center[2] - camPos[2]
		local dz = overall.center[3] - camPos[3]
		effectiveGap = GeomAudit.gapForWorld(math.sqrt(dx * dx + dy * dy + dz * dz), o)
	end

	local n = #solids
	local loX, loY, loZ, hiX, hiY, hiZ = table.create(n), table.create(n), table.create(n), table.create(n), table.create(n), table.create(n)
	local rLoX, rLoY, rLoZ, rHiX, rHiY, rHiZ = table.create(n), table.create(n), table.create(n), table.create(n), table.create(n), table.create(n)
	local pad = effectiveGap + 0.05
	local order = table.create(n)
	local minCX, maxCX, minCY, maxCY, minCZ, maxCZ = math.huge, -math.huge, math.huge, -math.huge, math.huge, -math.huge
	for i = 1, n do
		local s = solids[i]
		local ex, ey, ez = worldExtents(s)
		rLoX[i], rLoY[i], rLoZ[i] = s.x - ex, s.y - ey, s.z - ez
		rHiX[i], rHiY[i], rHiZ[i] = s.x + ex, s.y + ey, s.z + ez
		loX[i], loY[i], loZ[i] = s.x - ex - pad, s.y - ey - pad, s.z - ez - pad
		hiX[i], hiY[i], hiZ[i] = s.x + ex + pad, s.y + ey + pad, s.z + ez + pad
		if s.x < minCX then minCX = s.x end
		if s.x > maxCX then maxCX = s.x end
		if s.y < minCY then minCY = s.y end
		if s.y > maxCY then maxCY = s.y end
		if s.z < minCZ then minCZ = s.z end
		if s.z > maxCZ then maxCZ = s.z end
		order[i] = i
	end
	local spreadX = if n > 0 then maxCX - minCX else 0
	local spreadY = if n > 0 then maxCY - minCY else 0
	local spreadZ = if n > 0 then maxCZ - minCZ else 0
	local sweepAxis = 1
	local sweepLo, sweepHi = loX, hiX
	if spreadZ >= spreadX and spreadZ >= spreadY then
		sweepAxis = 3
		sweepLo, sweepHi = loZ, hiZ
	elseif spreadY > spreadX and spreadY > spreadZ then
		sweepAxis = 2
		sweepLo, sweepHi = loY, hiY
	end
	table.sort(order, function(a, b)
		return sweepLo[a] < sweepLo[b]
	end)

	local occGrid = nil
	local function getOccGrid()
		if not occGrid then
			occGrid = buildSpatialIndex(solids, pad)
		end
		return occGrid
	end
	local hullCache, faceCache = {}, {}
	local function getHull(i)
		local h = hullCache[i]
		if not h then
			h = hullOf(solids[i])
			hullCache[i] = h
		end
		return h
	end
	local function getFaces(i)
		local f = faceCache[i]
		if not f then
			f = facesOf(solids[i])
			faceCache[i] = f
		end
		return f
	end

	local function pointOccluded(px, py, pz, skipA, skipB)
		local g = getOccGrid()
		local bucket, coarseBucket, big = g.queryPoint(px, py, pz)
		for _, list in { bucket, coarseBucket, big } do
			if not list then continue end
			for _, idx in list do
				if idx == skipA or idx == skipB then continue end
				local s = solids[idx]
				if s.alpha < o.opaqueAlpha and s.shape ~= "other" and pointInsideSolid(s, px, py, pz) then
					return true
				end
			end
		end
		return false
	end

	local function samplesOccluded(samples, nx, ny, nz, skipA, skipB)
		local lift = math.min(effectiveGap + 0.008, 0.03)
		for _, pt in samples do
			if not pointOccluded(pt[1] + nx * lift, pt[2] + ny * lift, pt[3] + nz * lift, skipA, skipB) then
				return false
			end
		end
		return true
	end

	local findings = {}
	local counts = {
		z_fight_coplanar = 0,
		z_fight_transparent = 0,
		duplicate_part = 0,
		buried_dead = 0,
		component_clip = 0,
		turntable_clip = 0,
		viewport_precision = 0,
	}
	local hiddenFlicker = 0
	local errorCount = 0
	local warningCount = 0
	local totalFindings = 0
	local findingsTruncated = false
	local maxFindings = if type(o.maxFindings) == "number" and o.maxFindings > 0 then o.maxFindings else math.huge
	local function pushFinding(f)
		counts[f.kind] = (counts[f.kind] or 0) + 1
		totalFindings += 1
		if f.severity == "error" then
			errorCount += 1
		else
			warningCount += 1
		end
		if #findings < maxFindings then
			table.insert(findings, f)
		else
			findingsTruncated = true
		end
	end

	local buriedSeen = {}

	local function inspectPair(i, j)
		if i > j then i, j = j, i end
		local a, b = solids[i], solids[j]
		if a.exempt or b.exempt then return end

		local dupMatch, dupDiff = isDuplicate(a, b, o.duplicateTol)
		if dupMatch then
			if not pairAllowed(a, b, o.allowPairs) then
				pushFinding({
					kind = "duplicate_part",
					severity = "error",
					a = i, b = j,
					idA = a.simId, idB = b.simId,
					nameA = a.name, nameB = b.name,
					compA = a.component, compB = b.component,
					maxDiff = dupDiff,
					at = { (a.x + b.x) * 0.5, (a.y + b.y) * 0.5, (a.z + b.z) * 0.5 },
					detail = string.format("Duplicate part '%s' and '%s' (diff=%.4f)", a.name, b.name, dupDiff),
				})
			end
			return
		end

		local aTrans = a.alpha > o.opaqueAlpha and a.alpha < o.visibleAlpha
		local bTrans = b.alpha > o.opaqueAlpha and b.alpha < o.visibleAlpha
		local eitherTrans = aTrans or bTrans
		local bothTrans = aTrans and bTrans
		local sameLook = a.color == b.color and a.material == b.material and math.abs(a.alpha - b.alpha) < 0.02
		local bestFace = nil
		if a.shape ~= "ball" and a.shape ~= "other" and b.shape ~= "ball" and b.shape ~= "other" then
			local faList, fbList = getFaces(i), getFaces(j)
			if #faList > 0 and #fbList > 0 then
				for _, fa in faList do
					for _, fb in fbList do
						if fa.x0 - effectiveGap > fb.x1 or fb.x0 - effectiveGap > fa.x1
							or fa.y0 - effectiveGap > fb.y1 or fb.y0 - effectiveGap > fa.y1
							or fa.z0 - effectiveGap > fb.z1 or fb.z0 - effectiveGap > fa.z1 then
							continue
						end
						local hit = faceConflict(fa, fb, effectiveGap, o.minArea, o.minLinear, bothTrans)
						if hit then
							if o.underY and hit.normal[2] < -0.9 and hit.at[2] <= o.underY then
								hiddenFlicker += 1
							elseif o.mode == "viewport" and overall and hit.normal[2] < -0.95 and hit.at[2] <= overall.min[2] + effectiveGap then
								hiddenFlicker += 1
							elseif not eitherTrans and samplesOccluded(hit.samples, hit.normal[1], hit.normal[2], hit.normal[3], i, j) then
								hiddenFlicker += 1
							elseif not bestFace or hit.area > bestFace.area then
								bestFace = hit
							end
						end
					end
				end
			end
		end

		if bestFace then
			local kind = if eitherTrans then "z_fight_transparent" else "z_fight_coplanar"
			local sev = if sameLook and not bothTrans then "warning" else "error"
			pushFinding({
				kind = kind,
				severity = sev,
				a = i, b = j,
				idA = a.simId, idB = b.simId,
				nameA = a.name, nameB = b.name,
				compA = a.component, compB = b.component,
				at = bestFace.at,
				normal = bestFace.normal,
				area = bestFace.area,
				sep = bestFace.sep,
				signedAB = bestFace.signedAB,
				sameDir = bestFace.sameDir,
				gap = effectiveGap,
				faceA = bestFace.fa.faceId,
				faceB = bestFace.fb.faceId,
				detail = string.format(
					"Coplanar %s faces '%s' x '%s' (area=%.3f sq, sep=%.4f < %.3f%s)",
					if eitherTrans then "transparent" else "opaque",
					a.name, b.name, bestFace.area, bestFace.sep, effectiveGap,
					if sameLook then ", same look" else ""
				),
			})
		end

		if a.shape == "other" or b.shape == "other" or a.nonUniform or b.nonUniform then
			return
		end
		if a.isSpawnLocation or b.isSpawnLocation then
			return
		end
		if rHiX[i] - rLoX[j] <= o.clipTol or rHiX[j] - rLoX[i] <= o.clipTol
			or rHiY[i] - rLoY[j] <= o.clipTol or rHiY[j] - rLoY[i] <= o.clipTol
			or rHiZ[i] - rLoZ[j] <= o.clipTol or rHiZ[j] - rLoZ[i] <= o.clipTol then
			return
		end
		if pairAllowed(a, b, o.allowPairs) then
			return
		end

		local volA, volB = a.w * a.h * a.d, b.w * b.h * b.d
		local si, li = if volA <= volB then i else j, if volA <= volB then j else i
		local S, L = solids[si], solids[li]
		local sameComp = a.componentId ~= nil and a.componentId == b.componentId
		local ancestorDesc = a.componentId ~= nil and b.componentId ~= nil and not sameComp and isNestedComponent(a, b)
		local distinctComponents = a.componentId ~= nil and b.componentId ~= nil and not sameComp and not ancestorDesc

		if not distinctComponents and not bestFace and not S.nonUniform and S.alpha < o.opaqueAlpha and L.alpha < o.opaqueAlpha
			and not S.hasContents and not S.hasInboundRef and not S.collider and not buriedSeen[si] then
			local bm = o.buriedMargin - 1e-4
			if rLoX[si] >= rLoX[li] + bm and rHiX[si] <= rHiX[li] - bm
				and rLoY[si] >= rLoY[li] + bm and rHiY[si] <= rHiY[li] - bm
				and rLoZ[si] >= rLoZ[li] + bm and rHiZ[si] <= rHiZ[li] - bm then
				local maxOut = signedMaxOutside(S, L, getHull(si))
				if maxOut <= -o.buriedMargin then
					buriedSeen[si] = true
					pushFinding({
						kind = "buried_dead",
						severity = "warning",
						a = si, b = li,
						idA = S.simId, idB = L.simId,
						nameA = S.name, nameB = L.name,
						compA = S.component, compB = L.component,
						at = { S.x, S.y, S.z },
						lip = math.max(0, maxOut),
						detail = string.format("Buried dead part '%s' strictly inside '%s' (margin=%.4f)", S.name, L.name, -maxOut),
					})
					return
				end
			end
		end

		if o.mode == "viewport" and a.turntableStage ~= b.turntableStage then
			return
		end
		if o.jointPairs and a.inCharacter and b.inCharacter and a.source and b.source then
			local ka, kb = tostring(instKey(a.source)), tostring(instKey(b.source))
			if ka > kb then ka, kb = kb, ka end
			if o.jointPairs[ka .. "|" .. kb] then
				return
			end
		end
		local allowWithinModel = if o.mode == "viewport" then not ancestorDesc else (not ancestorDesc and not sameComp)
		local canClip = distinctComponents or (allowWithinModel and o.detectUntaggedClips and a.alpha < 0.5 and b.alpha < 0.5)
		if not canClip then
			return
		end

		local gapVal, axis = GeomAudit.sat(a, b, getHull(i), getHull(j))
		local depth = -gapVal
		if depth <= o.clipTol then
			return
		end

		local isClip = false
		local clipReason = ""
		local clipSev = "error"
		if distinctComponents then
			local sunkSkip = false
			if o.allowSunkSupport and depth <= o.sunkSupportMaxDepth then
				if math.abs(axis[2]) > 0.95 and (a.role == "Structural" or b.role == "Structural") then
					sunkSkip = true
				end
			end
			if not sunkSkip then
				isClip = true
				clipReason = string.format("components '%s' x '%s'", tostring(a.component or a.componentId), tostring(b.component or b.componentId))
			end
		else
			local aligned = isAxisAligned90(a.m, b.m)
			local centerDist = math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2)
			local minSpanS = math.min(S.w, S.h, S.d)
			local maxSpanS = math.max(S.w, S.h, S.d)
			if not aligned and depth > o.crossAngleTol then
				local symmetricCross = centerDist < 0.05 * math.max(maxSpanS, 1) and a.color == b.color and a.material == b.material
				if not symmetricCross then
					isClip = true
					clipReason = "cross-angle slicing"
					clipSev = if o.mode == "world" then "warning" else "error"
				end
			elseif aligned and a.color ~= b.color and depth > o.untaggedClipTol then
				local concentric = centerDist < 0.18 * math.max(maxSpanS, 1)
				local shallowMount = depth <= 0.18 or depth < minSpanS * 0.35
				if not concentric and not shallowMount then
					isClip = true
					clipReason = "deep cross-color penetration"
					clipSev = if o.mode == "world" then "warning" else "error"
				end
			end
		end

		if isClip then
			local mtv = { axis[1] * depth, axis[2] * depth, axis[3] * depth }
			pushFinding({
				kind = "component_clip",
				severity = clipSev,
				a = i, b = j,
				idA = a.simId, idB = b.simId,
				nameA = a.name, nameB = b.name,
				compA = a.component, compB = b.component,
				at = { (a.x + b.x) * 0.5, (a.y + b.y) * 0.5, (a.z + b.z) * 0.5 },
				depth = depth,
				mtv = mtv,
				reason = clipReason,
				detail = string.format(
					"Clipping (%s): '%s' x '%s' depth=%.3f MTV=(%.2f, %.2f, %.2f)",
					clipReason, a.name, b.name, depth, mtv[1], mtv[2], mtv[3]
				),
			})
		end
	end

	if sweepAxis == 1 then
		for aIdx = 1, n do
			local i = order[aIdx]
			local hiXi = hiX[i]
			local loYi, hiYi = loY[i], hiY[i]
			local loZi, hiZi = loZ[i], hiZ[i]
			for bIdx = aIdx + 1, n do
				local j = order[bIdx]
				if loX[j] > hiXi then break end
				if loYi <= hiY[j] and loY[j] <= hiYi and loZi <= hiZ[j] and loZ[j] <= hiZi then
					inspectPair(i, j)
				end
			end
		end
	elseif sweepAxis == 2 then
		for aIdx = 1, n do
			local i = order[aIdx]
			local hiYi = hiY[i]
			local loXi, hiXi = loX[i], hiX[i]
			local loZi, hiZi = loZ[i], hiZ[i]
			for bIdx = aIdx + 1, n do
				local j = order[bIdx]
				if loY[j] > hiYi then break end
				if loXi <= hiX[j] and loX[j] <= hiXi and loZi <= hiZ[j] and loZ[j] <= hiZi then
					inspectPair(i, j)
				end
			end
		end
	else
		for aIdx = 1, n do
			local i = order[aIdx]
			local hiZi = hiZ[i]
			local loXi, hiXi = loX[i], hiX[i]
			local loYi, hiYi = loY[i], hiY[i]
			for bIdx = aIdx + 1, n do
				local j = order[bIdx]
				if loZ[j] > hiZi then break end
				if loXi <= hiX[j] and loX[j] <= hiXi and loYi <= hiY[j] and loY[j] <= hiYi then
					inspectPair(i, j)
				end
			end
		end
	end

	if o.mode == "viewport" and overall then
		if overall.span < o.viewportMinSpan then
			pushFinding({
				kind = "viewport_precision",
				severity = "warning",
				at = overall.center,
				detail = string.format("ViewportFrame model span %.3f < %.2f studs (near-plane precision hazard)", overall.span, o.viewportMinSpan),
			})
		elseif overall.span > o.viewportMaxSpan then
			pushFinding({
				kind = "viewport_precision",
				severity = "warning",
				at = overall.center,
				detail = string.format("ViewportFrame model span %.1f > %.0f studs (far depth precision loss)", overall.span, o.viewportMaxSpan),
			})
		end
		if camPos then
			local camX, camY, camZ = camPos[1], camPos[2], camPos[3]
			local lx, ly, lz = 0, 0, -1
			local hasLook = false
			if camLook then
				lx, ly, lz = norm3(camLook[1], camLook[2], camLook[3])
				hasLook = (lx ~= 0 or ly ~= 0 or lz ~= 0)
			end
			local nearLimit = math.max(o.nearPlaneMin, math.abs(o.nearPlaneZ or 0.1) + 0.15)
			local frustumSolid, frustumHull = nil, nil
			if hasLook then
				local rx, ry, rz, ux, uy, uz
				if camRight and camUp then
					rx, ry, rz = norm3(camRight[1], camRight[2], camRight[3])
					ux, uy, uz = norm3(camUp[1], camUp[2], camUp[3])
				else
					rx, ry, rz, ux, uy, uz = basisForNormal(lx, ly, lz)
				end
				local tanY = math.tan(math.rad(o.cameraFov or 70) * 0.5)
				local tanX = tanY * (o.cameraAspect or 1.5)
				local p0 = { camX, camY, camZ }
				local cxF = camX + lx * nearLimit
				local cyF = camY + ly * nearLimit
				local czF = camZ + lz * nearLimit
				local sxR, syR, szR = rx * (nearLimit * tanX), ry * (nearLimit * tanX), rz * (nearLimit * tanX)
				local sxU, syU, szU = ux * (nearLimit * tanY), uy * (nearLimit * tanY), uz * (nearLimit * tanY)
				local p1 = { cxF - sxR - sxU, cyF - syR - syU, czF - szR - szU }
				local p2 = { cxF + sxR - sxU, cyF + syR - syU, czF + szR - szU }
				local p3 = { cxF + sxR + sxU, cyF + syR + syU, czF + szR + szU }
				local p4 = { cxF - sxR + sxU, cyF - syR + syU, czF - szR + szU }
				local nTopX, nTopY, nTopZ = norm3(ux - lx * tanY, uy - ly * tanY, uz - lz * tanY)
				local nBotX, nBotY, nBotZ = norm3(-ux - lx * tanY, -uy - ly * tanY, -uz - lz * tanY)
				local nRgtX, nRgtY, nRgtZ = norm3(rx - lx * tanX, ry - ly * tanX, rz - lz * tanX)
				local nLftX, nLftY, nLftZ = norm3(-rx - lx * tanX, -ry - ly * tanX, -rz - lz * tanX)
				frustumSolid = {
					shape = "poly",
					x = camX + lx * nearLimit * 0.5,
					y = camY + ly * nearLimit * 0.5,
					z = camZ + lz * nearLimit * 0.5,
					w = nearLimit, h = nearLimit, d = nearLimit,
					m = { rx, ux, -lx, ry, uy, -ly, rz, uz, -lz },
				}
				frustumHull = {
					verts = { p0, p1, p2, p3, p4 },
					normals = {
						{ lx, ly, lz },
						{ nTopX, nTopY, nTopZ },
						{ nBotX, nBotY, nBotZ },
						{ nRgtX, nRgtY, nRgtZ },
						{ nLftX, nLftY, nLftZ },
					},
					edges = {
						{ p1[1] - camX, p1[2] - camY, p1[3] - camZ },
						{ p2[1] - camX, p2[2] - camY, p2[3] - camZ },
						{ p3[1] - camX, p3[2] - camY, p3[3] - camZ },
						{ p4[1] - camX, p4[2] - camY, p4[3] - camZ },
						{ rx, ry, rz },
						{ ux, uy, uz },
					},
					edgeSegs = {
						{ p0, p1 }, { p0, p2 }, { p0, p3 }, { p0, p4 },
						{ p1, p2 }, { p2, p3 }, { p3, p4 }, { p4, p1 },
					},
					polyFaces = {
						{ n = { lx, ly, lz }, pts = { p1, p2, p3, p4 } },
						{ n = { nTopX, nTopY, nTopZ }, pts = { p0, p4, p3 } },
						{ n = { nBotX, nBotY, nBotZ }, pts = { p0, p2, p1 } },
						{ n = { nRgtX, nRgtY, nRgtZ }, pts = { p0, p3, p2 } },
						{ n = { nLftX, nLftY, nLftZ }, pts = { p0, p1, p4 } },
					},
				}
			end
			local worstDist = math.huge
			local worstIdx = nil
			for i, s in solids do
				if s.shape == "other" or s.nonUniform then
					continue
				end
				local d = math.huge
				if hasLook and frustumSolid then
					local fGap = GeomAudit.sat(frustumSolid, s, frustumHull, getHull(i))
					if fGap < 0 then
						if s.shape == "ball" then
							local fwd = (s.x - camX) * lx + (s.y - camY) * ly + (s.z - camZ) * lz
							d = fwd - math.min(s.w, s.h, s.d) * 0.5
						elseif s.shape == "cylinder" then
							local fwd = (s.x - camX) * lx + (s.y - camY) * ly + (s.z - camZ) * lz
							local sm = s.m
							local adot = sm[1] * lx + sm[4] * ly + sm[7] * lz
							local sinSq = math.max(0, 1 - adot * adot)
							local ext = math.abs(adot) * (s.w * 0.5) + math.sqrt(sinSq) * (math.min(s.h, s.d) * 0.5)
							d = fwd - ext
						else
							local h = getHull(i)
							local minZ = math.huge
							for _, v in h.verts do
								local fwd = (v[1] - camX) * lx + (v[2] - camY) * ly + (v[3] - camZ) * lz
								if fwd < minZ then minZ = fwd end
							end
							d = minZ
						end
					end
				else
					local plx, ply, plz = toLocal(s, camX, camY, camZ)
					local hx, hy, hz = s.w * 0.5, s.h * 0.5, s.d * 0.5
					local clx = math.clamp(plx, -hx, hx)
					local cly = math.clamp(ply, -hy, hy)
					local clz = math.clamp(plz, -hz, hz)
					d = math.sqrt((plx - clx) ^ 2 + (ply - cly) ^ 2 + (plz - clz) ^ 2)
				end
				if d < worstDist then
					worstDist = d
					worstIdx = i
				end
			end
			if worstIdx and worstDist < nearLimit then
				local ws = solids[worstIdx]
				pushFinding({
					kind = "viewport_precision",
					severity = "error",
					a = worstIdx,
					idA = ws.simId,
					nameA = ws.name,
					at = { ws.x, ws.y, ws.z },
					detail = string.format(
						"ViewportFrame part '%s' forward depth %.3f studs (< %.2f near-plane clip risk)",
						ws.name, worstDist, nearLimit
					),
				})
			end
		end
	end

	return {
		ok = errorCount == 0,
		errors = errorCount,
		warnings = warningCount,
		total = totalFindings,
		checked = #solids,
		unsupported = unsupported,
		skippedParked = 0,
		skippedViewport = 0,
		skippedBudget = 0,
		truncated = false,
		findingsTruncated = findingsTruncated,
		cameraUnavailable = false,
		gap = effectiveGap,
		hiddenFlicker = hiddenFlicker,
		counts = counts,
		bounds = overall,
		findings = findings,
		solids = solids,
	}
end

local function radialYInterval(s, cx, cz)
	local ex, ey, ez = worldExtents(s)
	local loY, hiY = s.y - ey, s.y + ey
	local h = hullOf(s)
	local maxR = 0
	for _, v in h.verts do
		local r = math.sqrt((v[1] - cx) ^ 2 + (v[3] - cz) ^ 2)
		if r > maxR then maxR = r end
	end
	local dx = math.max(0, (s.x - ex) - cx, cx - (s.x + ex))
	local dz = math.max(0, (s.z - ez) - cz, cz - (s.z + ez))
	local minR = math.sqrt(dx * dx + dz * dz)
	return minR, maxR, loY, hiY
end

function GeomAudit.auditTurntable(modelSolidsRaw, stageSolidsRaw, opts)
	local o = mergeOpts(opts)
	local modelSolids = GeomAudit.fromSolids(modelSolidsRaw)
	local stageSolids = GeomAudit.fromSolids(stageSolidsRaw)
	local mb = GeomAudit.bounds(modelSolids)
	local findings = {}
	if not mb or #stageSolids == 0 then
		return { ok = true, findings = findings, steps = 0 }
	end
	local cx = if o.pivot then o.pivot[1] else mb.center[1]
	local cz = if o.pivot then o.pivot[3] else mb.center[3]
	local reported = {}

	local modelIntervals = {}
	for idx, ms in modelSolids do
		if ms.shape ~= "other" and not ms.nonUniform then
			local minR, maxR, loY, hiY = radialYInterval(ms, cx, cz)
			modelIntervals[idx] = { minR = minR, maxR = maxR, loY = loY, hiY = hiY }
		end
	end
	local stageIntervals = {}
	for idx, ss in stageSolids do
		if ss.alpha < 0.8 and ss.shape ~= "other" and not ss.nonUniform then
			local minR, maxR, loY, hiY = radialYInterval(ss, cx, cz)
			stageIntervals[idx] = { minR = minR, maxR = maxR, loY = loY, hiY = hiY }
		end
	end

	local function rotateModelSolid(ms, rad)
		local c, sn = math.cos(rad), math.sin(rad)
		local rMat = { c, 0, sn, 0, 1, 0, -sn, 0, c }
		local dx, dz = ms.x - cx, ms.z - cz
		return {
			id = ms.id, simId = ms.simId, name = ms.name, component = ms.component,
			x = cx + dx * c + dz * sn,
			y = ms.y,
			z = cz - dx * sn + dz * c,
			w = ms.w, h = ms.h, d = ms.d,
			m = mulMat(rMat, ms.m),
			shape = ms.shape, nonUniform = ms.nonUniform,
			color = ms.color, material = ms.material, alpha = ms.alpha,
		}
	end

	for sIdx, ss in stageSolids do
		local si = stageIntervals[sIdx]
		if not si or not ss.turntableOrbit then continue end
		local ssAz = math.atan2(ss.x - cx, ss.z - cz)
		for mIdx, ms in modelSolids do
			if reported[ss.id] then break end
			local mi = modelIntervals[mIdx]
			if not mi then continue end
			if si.hiY < mi.loY - o.clipTol or mi.hiY < si.loY - o.clipTol then continue end
			if si.maxR < mi.minR + o.clipTol or mi.maxR < si.minR + o.clipTol then continue end
			local msAz = math.atan2(ms.x - cx, ms.z - cz)
			local baseRad = ssAz - msAz
			for _, offDeg in { 0, -3, 3, -8, 8 } do
				local rad = baseRad + math.rad(offDeg)
				local rotated = rotateModelSolid(ms, rad)
				local gapVal, axis = GeomAudit.sat(rotated, ss, nil, nil)
				if -gapVal > o.clipTol then
					reported[ss.id] = true
					local deg = math.floor((math.deg(rad) % 360) + 0.5) % 360
					table.insert(findings, {
						kind = "turntable_clip",
						severity = "error",
						angle = deg,
						idA = ms.simId,
						idB = ss.simId,
						nameA = ms.name,
						nameB = ss.name,
						depth = -gapVal,
						mtv = { axis[1] * -gapVal, axis[2] * -gapVal, axis[3] * -gapVal },
						at = { ss.x, ss.y, ss.z },
						detail = string.format(
							"Orbit stage part '%s' hits model '%s' at %d deg (depth=%.3f)",
							ss.name, ms.name, deg, -gapVal
						),
					})
					break
				end
			end
		end
	end

	local stepDeg = math.clamp(o.turntableStepDeg or 5, 2, 15)
	local steps = 0
	for deg = 0, 359, stepDeg do
		steps += 1
		local rad = math.rad(deg)
		for mIdx, ms in modelSolids do
			local mi = modelIntervals[mIdx]
			if not mi then continue end
			local rotated = nil
			local hRot = nil
			for sIdx, ss in stageSolids do
				if reported[ss.id] then continue end
				local si = stageIntervals[sIdx]
				if not si then continue end
				if si.hiY < mi.loY - o.clipTol or mi.hiY < si.loY - o.clipTol then continue end
				if si.maxR < mi.minR + o.clipTol or mi.maxR < si.minR + o.clipTol then continue end
				if not rotated then
					rotated = rotateModelSolid(ms, rad)
					hRot = hullOf(rotated)
				end
				local gapVal, axis = GeomAudit.sat(rotated, ss, hRot, nil)
				if -gapVal > o.clipTol then
					reported[ss.id] = true
					table.insert(findings, {
						kind = "turntable_clip",
						severity = "error",
						angle = deg,
						idA = ms.simId,
						idB = ss.simId,
						nameA = ms.name,
						nameB = ss.name,
						depth = -gapVal,
						mtv = { axis[1] * -gapVal, axis[2] * -gapVal, axis[3] * -gapVal },
						at = { ss.x, ss.y, ss.z },
						detail = string.format(
							"Turntable clip at %d deg: model '%s' hits stage '%s' (depth=%.3f)",
							deg, ms.name, ss.name, -gapVal
						),
					})
				end
			end
		end
	end
	return { ok = #findings == 0, findings = findings, steps = steps }
end

function GeomAudit.auditViewportFrame(vp, opts)
	local baseOpts = opts or {}
	local extractOpts = {
		mode = "viewport",
		skipParked = baseOpts.skipParked,
		parkedFloorY = baseOpts.parkedFloorY,
		parkedCeilY = baseOpts.parkedCeilY,
		maxParts = baseOpts.maxParts,
		allowPaths = baseOpts.allowPaths,
		refRoot = baseOpts.refRoot,
		includeCharacters = if baseOpts.includeCharacters ~= nil then baseOpts.includeCharacters else true,
	}
	local solids, vpStats = GeomAudit.fromInstances(vp, extractOpts)
	if #solids == 0 then
		return nil, vpStats
	end
	local modelSolids, stageSolids = {}, {}
	for _, s in solids do
		if s.turntableStage then
			table.insert(stageSolids, s)
		else
			table.insert(modelSolids, s)
		end
	end
	local cam = safeRead(vp, "CurrentCamera") or findChildWhichIsA(vp, "Camera")
	local camCf = nil
	local nearZ = 0.1
	local fov = 70
	if cam then
		camCf = safeRead(cam, "CFrame")
		local nz = safeRead(cam, "NearPlaneZ")
		if type(nz) == "number" then
			nearZ = math.abs(nz)
		end
		local fv = safeRead(cam, "FieldOfView")
		if type(fv) == "number" and fv >= 1 and fv <= 179 then
			fov = fv
		end
	end
	local vpOpts = {
		mode = "viewport",
		cameraCf = camCf,
		nearPlaneZ = nearZ,
		cameraFov = fov,
		cameraAspect = GeomAudit.aspectOfViewport(vp),
		detectUntaggedClips = if baseOpts.detectUntaggedClips ~= nil then baseOpts.detectUntaggedClips else true,
		allowPairs = baseOpts.allowPairs,
		turntableStepDeg = baseOpts.turntableStepDeg,
		jointPairs = vpStats.jointPairs,
	}
	if baseOpts.gap then
		vpOpts.gap = baseOpts.gap
		vpOpts.viewportMinGap = baseOpts.gap
		vpOpts.viewportMaxGap = baseOpts.gap
	end
	local rep = GeomAudit.audit(solids, vpOpts)
	rep.checked = #solids
	rep.unsupported = vpStats.unsupported
	rep.skippedParked = vpStats.skippedParked
	rep.skippedViewport = vpStats.skippedViewport
	rep.skippedBudget = vpStats.skippedBudget
	rep.truncated = vpStats.truncated
	rep.cameraUnavailable = camCf == nil
	rep.allSolids = solids
	rep.modelSolids = modelSolids
	rep.stageSolids = stageSolids
	if #modelSolids > 0 and #stageSolids > 0 then
		local sweep = GeomAudit.auditTurntable(modelSolids, stageSolids, vpOpts)
		for _, f in sweep.findings do
			rep.counts[f.kind] = (rep.counts[f.kind] or 0) + 1
			if f.severity == "error" then
				rep.errors += 1
				rep.ok = false
			else
				rep.warnings += 1
			end
			rep.total += 1
			table.insert(rep.findings, f)
		end
	end
	return rep, vpStats
end

function GeomAudit.plain(report, title)
	local list = {}
	for _, f in report.findings do
		table.insert(list, {
			kind = f.kind,
			severity = f.severity,
			idA = f.idA,
			idB = f.idB,
			nameA = f.nameA,
			nameB = f.nameB,
			compA = f.compA,
			compB = f.compB,
			at = f.at,
			normal = f.normal,
			depth = f.depth,
			mtv = f.mtv,
			area = f.area,
			sep = f.sep,
			gap = f.gap,
			angle = f.angle,
			reason = f.reason,
			detail = f.detail,
		})
	end
	return {
		title = title or "scene",
		ok = report.ok,
		errors = report.errors,
		warnings = report.warnings,
		total = report.total,
		checked = report.checked,
		unsupported = report.unsupported or 0,
		skippedParked = report.skippedParked or 0,
		skippedViewport = report.skippedViewport or 0,
		skippedBudget = report.skippedBudget or 0,
		truncated = report.truncated == true,
		cameraUnavailable = report.cameraUnavailable == true,
		gap = report.gap,
		hiddenFlicker = report.hiddenFlicker or 0,
		counts = report.counts,
		bounds = report.bounds,
		findings = list,
	}
end

function GeomAudit.format(report, title)
	local extra = ""
	if (report.skippedParked or 0) > 0 then
		extra ..= string.format(" parked=%d", report.skippedParked)
	end
	if (report.skippedViewport or 0) > 0 then
		extra ..= string.format(" vp_skip=%d", report.skippedViewport)
	end
	if (report.skippedBudget or 0) > 0 then
		extra ..= string.format(" budget_skip=%d", report.skippedBudget)
	end
	if report.cameraUnavailable then
		extra ..= " no_camera"
	end
	local header = string.format(
		"GeomAudit %s: %d checked (%d unsupported%s) | gap=%.3f | errors=%d warnings=%d (z_coplanar=%d z_trans=%d dup=%d buried=%d clip=%d turntable=%d viewport=%d hidden=%d)",
		title or "scene",
		report.checked,
		report.unsupported or 0,
		extra,
		report.gap,
		report.errors,
		report.warnings,
		report.counts.z_fight_coplanar or 0,
		report.counts.z_fight_transparent or 0,
		report.counts.duplicate_part or 0,
		report.counts.buried_dead or 0,
		report.counts.component_clip or 0,
		report.counts.turntable_clip or 0,
		report.counts.viewport_precision or 0,
		report.hiddenFlicker or 0
	)
	local lines = { header }
	local limit = math.min(#report.findings, 40)
	for i = 1, limit do
		local f = report.findings[i]
		local pos = if f.at then string.format("(%.2f, %.2f, %.2f)", f.at[1], f.at[2], f.at[3]) else "(?, ?, ?)"
		table.insert(lines, string.format("  [%s] %-19s %s %s", string.upper(f.severity), f.kind, pos, f.detail))
	end
	if #report.findings > limit then
		table.insert(lines, string.format("  ... %d more findings", #report.findings - limit))
	end
	table.insert(lines, if report.ok then "GEOMAUDIT PASS" else "GEOMAUDIT FAIL")
	return lines
end

function GeomAudit.overlayFromReport(report)
	local compSet, turnSet = {}, {}
	local compIds, turnIds = {}, {}
	local function add(set, list, id)
		if id ~= nil and id ~= "" and not set[id] then
			set[id] = true
			table.insert(list, id)
		end
	end
	for _, f in report.findings or report.issues or {} do
		if f.kind == "component_clip" then
			add(compSet, compIds, f.idA)
			add(compSet, compIds, f.idB)
		elseif f.kind == "turntable_clip" or f.kind == "viewport_precision" then
			add(turnSet, turnIds, f.idA)
			add(turnSet, turnIds, f.idB)
		end
	end
	return {
		gap = report.gap,
		componentClipParts = compIds,
		turntableClipParts = turnIds,
	}
end

function GeomAudit.collectViewportFrames(sim, opts)
	opts = opts or {}
	local client = if opts.client ~= false and sim.getClient then sim:getClient(opts.client or 1) else nil
	local roots = {}
	if client and client.playerGui then
		table.insert(roots, client.playerGui)
	end
	if client and client.workspace then
		table.insert(roots, client.workspace)
	elseif sim.server and sim.server.workspace then
		table.insert(roots, sim.server.workspace)
	end
	local seen = {}
	local frames = {}
	local vpTotal, vpVisible = 0, 0
	for _, root in roots do
		for _, inst in rawDescendants(root) do
			if safeRead(inst, "ClassName") ~= "ViewportFrame" then
				continue
			end
			local ik = instKey(inst)
			if seen[ik] then
				continue
			end
			seen[ik] = true
			vpTotal += 1
			if not opts.allViewports and not GeomAudit.isGuiShown(inst) then
				continue
			end
			vpVisible += 1
			table.insert(frames, inst)
		end
	end
	return frames, vpTotal, vpVisible
end

function GeomAudit.auditWorld(sim, opts)
	opts = opts or {}
	local viewportsOnly = opts.viewportsOnly == true
	local includeServer = not viewportsOnly and opts.includeServer ~= false
	local includeClient = not viewportsOnly and opts.includeClient ~= false
	local includeViewports = opts.includeViewports ~= false
	local client = if opts.client ~= false and sim.getClient then sim:getClient(opts.client or 1) else nil

	local counts = {
		z_fight_coplanar = 0,
		z_fight_transparent = 0,
		duplicate_part = 0,
		buried_dead = 0,
		component_clip = 0,
		turntable_clip = 0,
		viewport_precision = 0,
	}
	local totals = {
		errors = 0,
		warnings = 0,
		checked = 0,
		unsupported = 0,
		skippedParked = 0,
		skippedViewport = 0,
		skippedBudget = 0,
		cameraUnavailable = 0,
		hiddenFlicker = 0,
	}
	local targets = {}
	local issues = {}
	local serverWsQueue = {}
	local serverRawReport = nil

	local function wsDedupKey(f)
		local a, b = tostring(f.nameA or ""), tostring(f.nameB or "")
		if a > b then a, b = b, a end
		local posKey = if f.at then string.format("%.2f,%.2f,%.2f", f.at[1], f.at[2], f.at[3]) else ""
		return tostring(f.kind or "") .. "|" .. tostring(f.severity or "") .. "|" .. a .. "|" .. b .. "|" .. posKey .. "|" .. tostring(f.detail or "")
	end

	local function recordTarget(label, scopeKind, rep)
		local plain = GeomAudit.plain(rep, label)
		plain.scope = scopeKind
		table.insert(targets, plain)
		totals.checked += plain.checked
		totals.unsupported += plain.unsupported
		totals.skippedParked += plain.skippedParked
		totals.skippedViewport += plain.skippedViewport
		totals.skippedBudget += plain.skippedBudget
		totals.hiddenFlicker += plain.hiddenFlicker
		if plain.cameraUnavailable then
			totals.cameraUnavailable += 1
		end
		if scopeKind ~= "workspace" then
			totals.errors += plain.errors
			totals.warnings += plain.warnings
			for k, v in plain.counts do
				counts[k] = (counts[k] or 0) + v
			end
			for _, f in plain.findings do
				local row = table.clone(f)
				row.target = label
				row.path = f.nameA or label
				table.insert(issues, row)
			end
			return
		end
		local isClientWs = label == "Client.Workspace"
		for _, f in plain.findings do
			local dk = wsDedupKey(f)
			local bucket = serverWsQueue[dk]
			if isClientWs and bucket and bucket.used < #bucket.rows then
				bucket.used += 1
				local existing = bucket.rows[bucket.used]
				if not existing.targets then
					existing.targets = { existing.target }
				end
				if not table.find(existing.targets, label) then
					table.insert(existing.targets, label)
				end
			else
				local row = table.clone(f)
				row.target = label
				row.path = f.nameA or label
				if not isClientWs then
					if not bucket then
						bucket = { rows = {}, used = 0 }
						serverWsQueue[dk] = bucket
					end
					table.insert(bucket.rows, row)
				end
				table.insert(issues, row)
				counts[f.kind] = (counts[f.kind] or 0) + 1
				if f.severity == "error" then
					totals.errors += 1
				else
					totals.warnings += 1
				end
			end
		end
	end

	local worldOpts = {
		mode = "world",
		allowSunkSupport = if opts.allowSunkSupport ~= nil then opts.allowSunkSupport else true,
		detectUntaggedClips = if opts.detectUntaggedClips ~= nil then opts.detectUntaggedClips else true,
		skipParked = opts.skipParked,
		parkedFloorY = opts.parkedFloorY,
		parkedCeilY = opts.parkedCeilY,
		maxParts = opts.maxParts,
		allowPaths = opts.allowPaths,
		allowPairs = opts.allowPairs,
		includeCharacters = opts.includeCharacters,
	}
	if opts.gap then
		worldOpts.gap = opts.gap
	end

	local function refRootsFor(vm)
		local r = {}
		if vm.workspace then table.insert(r, vm.workspace) end
		local services = vm.services
		if services then
			for _, name in { "ReplicatedStorage", "ServerStorage", "StarterGui" } do
				if services[name] then table.insert(r, services[name]) end
			end
		end
		if vm.playerGui then table.insert(r, vm.playerGui) end
		return r
	end

	if includeServer and sim.server and sim.server.workspace then
		local sOpts = table.clone(worldOpts)
		sOpts.refRoot = refRootsFor(sim.server)
		local sSolids, sStats = GeomAudit.fromInstances(sim.server.workspace, sOpts)
		local sRep = GeomAudit.audit(sSolids, sOpts)
		sRep.skippedParked = sStats.skippedParked
		sRep.skippedViewport = sStats.skippedViewport
		sRep.skippedBudget = sStats.skippedBudget
		sRep.truncated = sStats.truncated
		serverRawReport = sRep
		recordTarget("Server.Workspace", "workspace", sRep)
	end

	if includeClient and client and client.workspace then
		local cOpts = table.clone(worldOpts)
		cOpts.refRoot = refRootsFor(client)
		local cSolids, cStats = GeomAudit.fromInstances(client.workspace, cOpts)
		local cRep = GeomAudit.audit(cSolids, cOpts)
		cRep.skippedParked = cStats.skippedParked
		cRep.skippedViewport = cStats.skippedViewport
		cRep.skippedBudget = cStats.skippedBudget
		cRep.truncated = cStats.truncated
		recordTarget("Client.Workspace", "workspace", cRep)
	end

	local vpTotal, vpVisible, vpPopulated = 0, 0, 0
	if includeViewports then
		local frames
		frames, vpTotal, vpVisible = GeomAudit.collectViewportFrames(sim, opts)
		for _, vp in frames do
			local vpOpts = table.clone(opts)
			vpOpts.refRoot = nil
			local vpRep = GeomAudit.auditViewportFrame(vp, vpOpts)
			if vpRep then
				vpPopulated += 1
				local title = "ViewportFrame:" .. vp:GetFullName()
				if opts.labelPrefix then
					title = opts.labelPrefix .. title
				end
				recordTarget(title, "viewport", vpRep)
			end
		end
	end

	local totalIssues = totals.errors + totals.warnings
	local isTruncated = totals.skippedBudget > 0
	local budgetPart = if totals.skippedBudget > 0 then string.format(", budget_skip=%d", totals.skippedBudget) else ""
	local summary = string.format(
		"%d checked (%d unsupported, %d parked, %d vp_skip, %d no_cam%s), viewports=%d/%d (visible=%d), %d errors, %d warnings",
		totals.checked,
		totals.unsupported,
		totals.skippedParked,
		totals.skippedViewport,
		totals.cameraUnavailable,
		budgetPart,
		vpPopulated,
		vpTotal,
		vpVisible,
		totals.errors,
		totals.warnings
	)

	return {
		ok = totals.errors == 0 and not isTruncated,
		errors = totals.errors,
		warnings = totals.warnings,
		total = totalIssues,
		checked = totals.checked,
		unsupported = totals.unsupported,
		skippedParked = totals.skippedParked,
		skippedViewport = totals.skippedViewport,
		skippedBudget = totals.skippedBudget,
		truncated = isTruncated,
		cameraUnavailable = totals.cameraUnavailable,
		hiddenFlicker = totals.hiddenFlicker,
		viewportsTotal = vpTotal,
		viewportsVisible = vpVisible,
		viewportsPopulated = vpPopulated,
		counts = counts,
		targets = targets,
		issues = issues,
		summary = summary,
		_serverReport = serverRawReport,
	}
end

return GeomAudit
