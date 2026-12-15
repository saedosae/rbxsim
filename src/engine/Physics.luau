--!nonstrict
--[[
	rbxsim Physics engine (per-world instance).

	- Collision groups registry + collidability matrix.
	- Spatial queries: exact OBB slab raycast, analytic sphere/cylinder raycast,
	  SAT OBB-vs-OBB overlap, closest-point OBB-vs-sphere overlap.
	- step(): rigid joints (Weld / Motor6D / WeldConstraint), AlignPosition /
	  AlignOrientation, gravity integration and simple anchored-floor support.

	Instances are duck-typed SimInstances (IsA / GetDescendants / Parent / props).
]]

local D = require("../core/Datatypes")
local roblox = require("@lune/roblox")
local Vector3 = D.Vector3
local CFrame = D.CFrame
local Enum = roblox.Enum

local INF = math.huge
local EPS = 1e-9
local DEFAULT_GRAVITY = 196.2
local DEFAULT_GROUP = "Default"
local MAX_GROUPS = 32

local Physics = {}
Physics.__index = Physics

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function get(inst: any, key: string, default: any?): any
	if type(inst)=="table" and rawget(inst,"__rbxType")=="Instance" then
		if key=="Parent" then return rawget(inst,"__parent") end
		local value = inst.__props[key]
		if value~=nil then return value end
	end
	local ok, v = pcall(function()
		return inst[key]
	end)
	if ok and v ~= nil then
		return v
	end
	return default
end

local function set(inst: any, key: string, value: any)
	pcall(function()
		inst[key] = value
	end)
end

local function isA(inst: any, className: string): boolean
	if type(inst)=="table" and rawget(inst,"__rbxType")=="Instance" then return inst:IsA(className) end
	local ok, res = pcall(function()
		return inst:IsA(className)
	end)
	if ok then
		return res == true
	end
	return get(inst, "ClassName") == className
end

local function enumName(v: any): string?
	if v == nil then
		return nil
	end
	if D.typeof(v) == "EnumItem" then
		return v.Name
	end
	if type(v) == "string" then
		return v
	end
	return tostring(v)
end

local function isDescendantOrSelf(inst: any, ancestor: any): boolean
	local cur = inst
	local guard = 0
	while cur ~= nil and guard < 10000 do
		if cur == ancestor then
			return true
		end
		cur = get(cur, "Parent")
		guard += 1
	end
	return false
end

local function axesOf(cf: any): { any }
	return {
		cf:VectorToWorldSpace(Vector3.new(1, 0, 0)),
		cf:VectorToWorldSpace(Vector3.new(0, 1, 0)),
		cf:VectorToWorldSpace(Vector3.new(0, 0, 1)),
	}
end

local function comp(v: any, i: number): number
	if i == 1 then
		return v.X
	elseif i == 2 then
		return v.Y
	end
	return v.Z
end

local function rotationOnly(cf: any): any
	return cf - cf.Position
end

-- World-space AABB of an oriented box.
local function obbAabb(cf: any, size: any): (any, any)
	local x,y,z,xx,xy,xz,yx,yy,yz,zx,zy,zz = cf:GetComponents()
	local a,b,c = size.X/2,size.Y/2,size.Z/2
	local ex = math.abs(xx)*a + math.abs(xy)*b + math.abs(xz)*c
	local ey = math.abs(yx)*a + math.abs(yy)*b + math.abs(yz)*c
	local ez = math.abs(zx)*a + math.abs(zy)*b + math.abs(zz)*c
	return Vector3.new(x-ex,y-ey,z-ez), Vector3.new(x+ex,y+ey,z+ez)
end

---------------------------------------------------------------------------
-- Geometry kernels (exposed for tests)
---------------------------------------------------------------------------

-- Slab test in local space. Returns (t, localNormal) with t in [0, 1] of dirL, or nil.
local function rayBoxLocal(o: any, d: any, half: any): (number?, any?)
	local tmin, tmax = -INF, INF
	local enterAxis, enterSign = 0, 0
	for i = 1, 3 do
		local oi, di, hi = comp(o, i), comp(d, i), comp(half, i)
		if math.abs(di) < EPS then
			if oi < -hi or oi > hi then
				return nil
			end
		else
			local t1 = (-hi - oi) / di
			local t2 = (hi - oi) / di
			local sign = -1 -- entering through the -face
			if t1 > t2 then
				t1, t2 = t2, t1
				sign = 1
			end
			if t1 > tmin then
				tmin = t1
				enterAxis = i
				enterSign = sign
			end
			if t2 < tmax then
				tmax = t2
			end
			if tmin > tmax then
				return nil
			end
		end
	end
	if enterAxis == 0 or tmin < 0 or tmin > 1 then
		-- origin inside box (Roblox rays don't hit a part they start inside) or out of range
		return nil
	end
	local n = Vector3.new(
		enterAxis == 1 and enterSign or 0,
		enterAxis == 2 and enterSign or 0,
		enterAxis == 3 and enterSign or 0
	)
	return tmin, n
end

local function raySphereLocal(o: any, d: any, r: number): (number?, any?)
	local a = d:Dot(d)
	if a < EPS then
		return nil
	end
	local b = 2 * o:Dot(d)
	local c = o:Dot(o) - r * r
	if c < 0 then
		return nil -- origin inside
	end
	local disc = b * b - 4 * a * c
	if disc < 0 then
		return nil
	end
	local t = (-b - math.sqrt(disc)) / (2 * a)
	if t < 0 or t > 1 then
		return nil
	end
	return t, (o + d * t).Unit
end

-- Cylinder: axis along local X, radius r, half-length h.
local function rayCylinderLocal(o: any, d: any, r: number, h: number): (number?, any?)
	local insideRadial = (o.Y * o.Y + o.Z * o.Z) <= r * r
	if insideRadial and math.abs(o.X) <= h then
		return nil -- origin inside
	end
	local bestT, bestN = INF, nil
	-- lateral surface
	local a = d.Y * d.Y + d.Z * d.Z
	if a > EPS then
		local b = 2 * (o.Y * d.Y + o.Z * d.Z)
		local c = o.Y * o.Y + o.Z * o.Z - r * r
		local disc = b * b - 4 * a * c
		if disc >= 0 then
			local t = (-b - math.sqrt(disc)) / (2 * a)
			if t >= 0 and t <= 1 then
				local p = o + d * t
				if math.abs(p.X) <= h and t < bestT then
					bestT = t
					bestN = Vector3.new(0, p.Y, p.Z).Unit
				end
			end
		end
	end
	-- caps
	if math.abs(d.X) > EPS then
		for _, sx in { -1, 1 } do
			local t = (sx * h - o.X) / d.X
			if t >= 0 and t <= 1 and t < bestT then
				local p = o + d * t
				if p.Y * p.Y + p.Z * p.Z <= r * r then
					-- only count entering hits (ray moving toward interior)
					if d.X * sx < 0 then
						bestT = t
						bestN = Vector3.new(sx, 0, 0)
					end
				end
			end
		end
	end
	if bestN == nil then
		return nil
	end
	return bestT, bestN
end

-- SAT OBB vs OBB. Touching (separation == 0) counts as overlap.
local function obbOverlap(cfA: any, sizeA: any, cfB: any, sizeB: any): boolean
	local A = axesOf(cfA)
	local B = axesOf(cfB)
	local a = { sizeA.X / 2, sizeA.Y / 2, sizeA.Z / 2 }
	local b = { sizeB.X / 2, sizeB.Y / 2, sizeB.Z / 2 }
	local tW = cfB.Position - cfA.Position
	local T = { tW:Dot(A[1]), tW:Dot(A[2]), tW:Dot(A[3]) }
	local R, AR = {}, {}
	for i = 1, 3 do
		R[i], AR[i] = {}, {}
		for j = 1, 3 do
			R[i][j] = A[i]:Dot(B[j])
			AR[i][j] = math.abs(R[i][j]) + 1e-6
		end
	end
	-- A axes
	for i = 1, 3 do
		local ra = a[i]
		local rb = b[1] * AR[i][1] + b[2] * AR[i][2] + b[3] * AR[i][3]
		if math.abs(T[i]) > ra + rb then
			return false
		end
	end
	-- B axes
	for j = 1, 3 do
		local ra = a[1] * AR[1][j] + a[2] * AR[2][j] + a[3] * AR[3][j]
		local rb = b[j]
		local tp = T[1] * R[1][j] + T[2] * R[2][j] + T[3] * R[3][j]
		if math.abs(tp) > ra + rb then
			return false
		end
	end
	-- cross products A_i x B_j
	for i = 1, 3 do
		local i1, i2 = (i % 3) + 1, ((i + 1) % 3) + 1
		for j = 1, 3 do
			local j1, j2 = (j % 3) + 1, ((j + 1) % 3) + 1
			local ra = a[i1] * AR[i2][j] + a[i2] * AR[i1][j]
			local rb = b[j1] * AR[i][j2] + b[j2] * AR[i][j1]
			local tp = T[i2] * R[i1][j] - T[i1] * R[i2][j]
			if math.abs(tp) > ra + rb then
				return false
			end
		end
	end
	return true
end

local function obbSphereOverlap(cf: any, size: any, center: any, radius: number): boolean
	local p = cf:PointToObjectSpace(center)
	local h = size / 2
	local q = Vector3.new(math.clamp(p.X, -h.X, h.X), math.clamp(p.Y, -h.Y, h.Y), math.clamp(p.Z, -h.Z, h.Z))
	local dv = p - q
	return dv:Dot(dv) <= radius * radius
end

Physics.rayBoxLocal = rayBoxLocal
Physics.raySphereLocal = raySphereLocal
Physics.rayCylinderLocal = rayCylinderLocal
Physics.obbOverlap = obbOverlap
Physics.obbSphereOverlap = obbSphereOverlap

---------------------------------------------------------------------------
-- Construction & collision groups
---------------------------------------------------------------------------

function Physics.new()
	local self = setmetatable({}, Physics)
	self._groups = {} -- name -> id (0-based)
	self._groupOrder = {} -- array of names
	self._nonCollidable = {} -- "a\0b" -> true
	self._bounds = setmetatable({}, { __mode = "k" })
	self._weldConstraintOffsets = setmetatable({}, { __mode = "k" })
	self:registerCollisionGroup(DEFAULT_GROUP)
	return self
end

local function pairKey(a: string, b: string): string
	if a > b then
		a, b = b, a
	end
	return a .. "\0" .. b
end

function Physics:registerCollisionGroup(name: string)
	assert(type(name) == "string" and #name > 0, "collision group name must be a non-empty string")
	if self._groups[name] ~= nil then
		return
	end
	if #self._groupOrder >= MAX_GROUPS then
		error("Could not create collision group, too many groups (max " .. MAX_GROUPS .. ")")
	end
	table.insert(self._groupOrder, name)
	self._groups[name] = #self._groupOrder - 1
end

function Physics:unregisterCollisionGroup(name: string)
	if name == DEFAULT_GROUP then
		error("Cannot remove the Default collision group")
	end
	if self._groups[name] == nil then
		return
	end
	self._groups[name] = nil
	local idx = table.find(self._groupOrder, name)
	if idx then
		table.remove(self._groupOrder, idx)
	end
	for i, n in self._groupOrder do
		self._groups[n] = i - 1
	end
	for key in table.clone(self._nonCollidable) do
		local a, b = string.match(key, "^(.-)%z(.*)$")
		if a == name or b == name then
			self._nonCollidable[key] = nil
		end
	end
end

function Physics:isCollisionGroupRegistered(name: string): boolean
	return self._groups[name] ~= nil
end

function Physics:collisionGroupSetCollidable(group1: string, group2: string, collidable: boolean)
	if self._groups[group1] == nil then
		error(`Collision group '{group1}' is not registered`)
	end
	if self._groups[group2] == nil then
		error(`Collision group '{group2}' is not registered`)
	end
	local key = pairKey(group1, group2)
	if collidable then
		self._nonCollidable[key] = nil
	else
		self._nonCollidable[key] = true
	end
end

function Physics:collisionGroupsAreCollidable(group1: string, group2: string): boolean
	group1 = group1 or DEFAULT_GROUP
	group2 = group2 or DEFAULT_GROUP
	-- Unknown groups behave like Default.
	if self._groups[group1] == nil then
		group1 = DEFAULT_GROUP
	end
	if self._groups[group2] == nil then
		group2 = DEFAULT_GROUP
	end
	return self._nonCollidable[pairKey(group1, group2)] == nil
end

function Physics:getRegisteredCollisionGroups(): { { name: string, mask: number? } }
	local out = {}
	for _, name in self._groupOrder do
		local mask = 0
		for _, other in self._groupOrder do
			if self:collisionGroupsAreCollidable(name, other) then
				mask = bit32.bor(mask, bit32.lshift(1, self._groups[other]))
			end
		end
		table.insert(out, { name = name, mask = mask })
	end
	return out
end

---------------------------------------------------------------------------
-- Query filtering
---------------------------------------------------------------------------

local function filterList(params: any): { any }
	local list = params and get(params, "FilterDescendantsInstances")
	if type(list) ~= "table" then
		return {}
	end
	return list
end

local function isInclude(params: any): boolean
	local n = enumName(params and get(params, "FilterType"))
	return n == "Include" or n == "Whitelist"
end

function Physics:_passesFilter(part: any, params: any, forQuery: boolean): boolean
	if forQuery and get(part, "CanQuery", true) == false then
		return false
	end
	if params == nil then
		return true
	end
	local list = filterList(params)
	local inList = false
	for _, f in list do
		if isDescendantOrSelf(part, f) then
			inList = true
			break
		end
	end
	if isInclude(params) then
		if not inList then
			return false
		end
	elseif inList then
		return false
	end
	if get(params, "RespectCanCollide", false) == true and get(part, "CanCollide", true) == false then
		return false
	end
	local group = get(params, "CollisionGroup")
	if type(group) == "string" and group ~= "" then
		if not self:collisionGroupsAreCollidable(group, get(part, "CollisionGroup", DEFAULT_GROUP)) then
			return false
		end
	end
	return true
end

local function maxParts(params: any): number
	local m = params and get(params, "MaxParts", 0) or 0
	if type(m) ~= "number" or m <= 0 then
		return INF
	end
	return m
end

---------------------------------------------------------------------------
-- Spatial queries
---------------------------------------------------------------------------

-- Reject distant parts before descendant filters and exact oriented tests.
function Physics:_near(part, lo, hi)
	local props = type(part)=="table" and rawget(part,"__props")
	if not props then return true end
	local cf, size = props.CFrame, props.Size
	if not cf or not size then return false end
	local bounds = self:_partBounds(part,cf,size)
	local a,b = bounds.min,bounds.max
	local pad = 1e-5 * (1 + size.X + size.Y + size.Z + hi.X-lo.X + hi.Y-lo.Y + hi.Z-lo.Z)
	return b.X+pad>=lo.X and a.X-pad<=hi.X and b.Y+pad>=lo.Y and a.Y-pad<=hi.Y and b.Z+pad>=lo.Z and a.Z-pad<=hi.Z
end

function Physics:_partBounds(part,cf,size)
	local bounds = self._bounds[part]
	if not bounds or bounds.cf ~= cf or bounds.size ~= size then
		local a,b = obbAabb(cf,size)
		bounds = {min=a,max=b,cf=cf,size=size}
		self._bounds[part] = bounds
	end
	return bounds
end

function Physics:_rayPart(part: any, origin: any, direction: any): (number?, any?)
	local cf = get(part, "CFrame")
	local size = get(part, "Size")
	if cf == nil or size == nil then
		return nil
	end
	local o = cf:PointToObjectSpace(origin)
	local d = cf:VectorToObjectSpace(direction)
	local shape = enumName(get(part, "Shape"))
	local t, nL
	if isA(part, "Part") and shape == "Ball" then
		t, nL = raySphereLocal(o, d, math.min(size.X, size.Y, size.Z) / 2)
	elseif isA(part, "Part") and shape == "Cylinder" then
		t, nL = rayCylinderLocal(o, d, math.min(size.Y, size.Z) / 2, size.X / 2)
	else
		t, nL = rayBoxLocal(o, d, size / 2)
	end
	if t == nil then
		return nil
	end
	return t, cf:VectorToWorldSpace(nL).Unit
end

-- Static cells are padded so exact face/edge contacts survive roundoff.
local CELL = 32
local function cell(x) return math.floor(x / CELL) + 0 end
local function cellKey(x,y,z) return x .. ":" .. y .. ":" .. z end
local function cells(lo,hi,pad,limit,visit)
	local x,y,z = cell(lo.X-pad),cell(lo.Y-pad),cell(lo.Z-pad)
	local a,b,c = cell(hi.X+pad),cell(hi.Y+pad),cell(hi.Z+pad)
	local count = (a-x+1)*(b-y+1)*(c-z+1)
	if not (count > 0 and count <= limit) or math.max(math.abs(x),math.abs(y),math.abs(z)) > 1e14 then return false end
	for i=x,a do
		for j=y,b do
			for k=z,c do visit(cellKey(i,j,k)) end
		end
	end
	return true
end

local function candidates(index,lo,hi)
	local found,seen = {},{}
	local function add(list)
		for _,p in list do
			if not seen[p] then
				seen[p] = true
				table.insert(found,p)
			end
		end
	end
	local pad = 1e-5*(1+hi.X-lo.X+hi.Y-lo.Y+hi.Z-lo.Z)
	if not cells(lo,hi,pad,4096,function(key)
		local list = index.grid[key]
		if list then add(list) end
	end) then return index.parts end
	add(index.moving)
	-- Restore workspace traversal order before applying MaxParts.
	table.sort(found,function(a,b) return index.order[a] < index.order[b] end)
	return found
end

local function axis(origin,dir,pos)
	if dir == 0 then return 0,INF,INF end
	local step = if dir > 0 then 1 else -1
	local boundary = if dir > 0 then pos+1 else pos
	return step,(boundary*CELL-origin)/dir,CELL/math.abs(dir)
end

function Physics:raycast(workspace: any, origin: any, direction: any, raycastParams: any?): any?
	origin, direction = D.fromRoblox(origin), D.fromRoblox(direction)
	local len = direction.Magnitude
	if len < EPS then
		return nil
	end
	local bestT, bestPart, bestN = INF, nil, nil
	local endpoint = origin + direction
	local lo,hi = origin:Min(endpoint),origin:Max(endpoint)
	local index = self:_index(workspace)
	local seen = {}
	local function test(part)
		if seen[part] then return end
		seen[part] = true
		if self:_near(part,lo,hi) and self:_passesFilter(part, raycastParams, true) then
			local t, n = self:_rayPart(part, origin, direction)
			if t and (t < bestT or (t == bestT and index.order[part] < index.order[bestPart])) then
				bestT, bestPart, bestN = t, part, n
			end
		end
	end
	for _,p in index.moving do test(p) end
	local x,y,z = cell(origin.X),cell(origin.Y),cell(origin.Z)
	local sx,tx,dx = axis(origin.X,direction.X,x)
	local sy,ty,dy = axis(origin.Y,direction.Y,y)
	local sz,tz,dz = axis(origin.Z,direction.Z,z)
	-- Parametric 3D DDA. Bound empty-space traversal for extremely long rays.
	for i=1,8192 do
		local list = index.grid[cellKey(x,y,z)]
		if list then for _,p in list do test(p) end end
		local nextT = math.min(tx,ty,tz)
		if nextT > math.min(1,bestT) then break end
		if i == 8192 then
			for _,p in index.parts do test(p) end
			break
		end
		if tx == nextT then x+=sx tx+=dx end
		if ty == nextT then y+=sy ty+=dy end
		if tz == nextT then z+=sz tz+=dz end
	end
	if bestPart == nil then
		return nil
	end
	return {
		Instance = bestPart,
		Position = origin + direction * bestT,
		Normal = bestN,
		Distance = bestT * len,
		Material = get(bestPart, "Material", Enum.Material.Plastic),
	}
end

function Physics:getPartBoundsInBox(workspace: any, cframe: any, size: any, overlapParams: any?): { any }
	cframe, size = D.fromRoblox(cframe), D.fromRoblox(size)
	local out, limit = {}, maxParts(overlapParams)
	local lo,hi = obbAabb(cframe,size)
	for _, part in candidates(self:_index(workspace),lo,hi) do
		if #out >= limit then
			break
		end
		if self:_near(part,lo,hi) and self:_passesFilter(part, overlapParams, true) then
			local pcf, psz = get(part, "CFrame"), get(part, "Size")
			if pcf and psz and obbOverlap(cframe, size, pcf, psz) then
				table.insert(out, part)
			end
		end
	end
	return out
end

function Physics:getPartBoundsInRadius(workspace: any, position: any, radius: number, overlapParams: any?): { any }
	position = D.fromRoblox(position)
	local out, limit = {}, maxParts(overlapParams)
	local extent = Vector3.one * radius
	local lo,hi = position-extent,position+extent
	for _, part in candidates(self:_index(workspace),lo,hi) do
		if #out >= limit then
			break
		end
		if self:_near(part,lo,hi) and self:_passesFilter(part, overlapParams, true) then
			local pcf, psz = get(part, "CFrame"), get(part, "Size")
			if pcf and psz and obbSphereOverlap(pcf, psz, position, radius) then
				table.insert(out, part)
			end
		end
	end
	return out
end

function Physics:getPartsInPart(workspace: any, part: any, overlapParams: any?): { any }
	local out, limit = {}, maxParts(overlapParams)
	local cf, size = get(part, "CFrame"), get(part, "Size")
	if cf == nil or size == nil then
		return out
	end
	local lo,hi = obbAabb(cf,size)
	for _, other in candidates(self:_index(workspace),lo,hi) do
		if #out >= limit then
			break
		end
		if other ~= part and self:_near(other,lo,hi) and self:_passesFilter(other, overlapParams, true) then
			local ocf, osz = get(other, "CFrame"), get(other, "Size")
			if ocf and osz and obbOverlap(cf, size, ocf, osz) then
				table.insert(out, other)
			end
		end
	end
	return out
end

function Physics:getTouchingParts(workspace: any, part: any): { any }
	local out = {}
	if get(part, "CanTouch", true) == false then
		return out
	end
	local cf, size = get(part, "CFrame"), get(part, "Size")
	if cf == nil or size == nil then
		return out
	end
	local groupA = get(part, "CollisionGroup", DEFAULT_GROUP)
	local lo,hi = obbAabb(cf,size)
	for _, other in candidates(self:_index(workspace),lo,hi) do
		if other ~= part and self:_near(other,lo,hi) and get(other, "CanTouch", true) ~= false then
			if self:collisionGroupsAreCollidable(groupA, get(other, "CollisionGroup", DEFAULT_GROUP)) then
				local ocf, osz = get(other, "CFrame"), get(other, "Size")
				if ocf and osz and obbOverlap(cf, size, ocf, osz) then
					table.insert(out, other)
				end
			end
		end
	end
	return out
end

---------------------------------------------------------------------------
-- Simulation step
---------------------------------------------------------------------------

local RIGID_JOINTS = { "Motor6D", "Weld", "ManualWeld", "Snap", "Glue" }

local function isRigidJoint(inst: any): boolean
	for _, c in RIGID_JOINTS do
		if isA(inst, c) then
			return true
		end
	end
	return false
end

local function attachmentWorldCFrame(att: any): any?
	local parent = get(att, "Parent")
	if parent == nil then
		return nil
	end
	local local_ = get(att, "CFrame")
	if local_ == nil then
		local pos = get(att, "Position", Vector3.new(0, 0, 0))
		local_ = CFrame.new(pos)
	end
	if isA(parent, "BasePart") then
		local pcf = get(parent, "CFrame")
		if pcf == nil then
			return nil
		end
		return pcf * local_
	end
	return local_ -- e.g. Terrain/world attachment
end

-- Collect joints, build union-find assemblies, and solve rigid joint chains.
function Physics:_collect(workspace: any)
	local parts = {}
	local joints = {} -- { kind, inst, p0, p1 }
	local aligns = {}
	local constraints = {}
	local desc = {}
	pcall(function()
		if type(workspace._rawDescendants) == "function" then
			desc = workspace:_rawDescendants()
		else
			desc = workspace:GetDescendants()
		end
	end)
	for _, d in desc do
		if isA(d, "BasePart") then
			table.insert(parts, d)
		elseif isA(d, "WeldConstraint") then
			constraints[d] = true
			if get(d, "Enabled", true) ~= false then
				local p0, p1 = get(d, "Part0"), get(d, "Part1")
				if p0 and p1 and p0 ~= p1 then
					table.insert(joints, { kind = "WeldConstraint", inst = d, p0 = p0, p1 = p1 })
				end
			end
		elseif isRigidJoint(d) then
			constraints[d] = true
			if get(d, "Enabled", true) ~= false then
				local p0, p1 = get(d, "Part0"), get(d, "Part1")
				if p0 and p1 and p0 ~= p1 then
					table.insert(joints, { kind = "Rigid", inst = d, p0 = p0, p1 = p1 })
				end
			end
		elseif isA(d, "AlignPosition") or isA(d, "AlignOrientation") then
			constraints[d] = true
			if get(d, "Enabled", true) ~= false then
				table.insert(aligns, d)
			end
		end
	end
	return parts, joints, aligns, constraints
end

function Physics:_buildAssemblies(parts: { any }, joints: { any })
	local parent = {}
	local function find(x)
		local p = parent[x]
		if p == nil then
			parent[x] = x
			return x
		end
		if p ~= x then
			p = find(p)
			parent[x] = p
		end
		return p
	end
	for _, p in parts do
		find(p)
	end
	for _, j in joints do
		local a, b = find(j.p0), find(j.p1)
		if a ~= b then
			parent[a] = b
		end
	end
	local assemblies = {} -- rootKey -> { parts = {}, anchored = bool, anchoredPart = part? }
	for _, p in parts do
		local k = find(p)
		local asm = assemblies[k]
		if asm == nil then
			asm = { parts = {}, anchored = false, anchoredPart = nil }
			assemblies[k] = asm
		end
		table.insert(asm.parts, p)
		if get(p, "Anchored", false) == true then
			asm.anchored = true
			asm.anchoredPart = asm.anchoredPart or p
		end
	end
	local partToAsm = {}
	for _, asm in assemblies do
		for _, p in asm.parts do
			partToAsm[p] = asm
		end
	end
	return assemblies, partToAsm
end

function Physics:_jointGraph(joints: { any })
	local adj = {}
	for _, j in joints do
		adj[j.p0] = adj[j.p0] or {}
		adj[j.p1] = adj[j.p1] or {}
		table.insert(adj[j.p0], j)
		table.insert(adj[j.p1], j)
		if j.kind == "WeldConstraint" then
			local rec = self._weldConstraintOffsets[j.inst]
			if rec == nil or rec.p0 ~= j.p0 or rec.p1 ~= j.p1 then
				local c0, c1 = get(j.p0, "CFrame"), get(j.p1, "CFrame")
				if c0 and c1 then
					self._weldConstraintOffsets[j.inst] = { p0 = j.p0, p1 = j.p1, offset = c0:Inverse() * c1 }
				end
			end
		end
	end
	return adj
end

-- Cache connectivity, but evaluate animated transforms on every solve.
function Physics:_solveJoints(index)
	local adj,assemblies = index.adj,index.assemblies
	local function relative(j): any?
		if j.kind == "WeldConstraint" then
			local rec = self._weldConstraintOffsets[j.inst]
			return rec and rec.offset
		end
		local c0 = get(j.inst, "C0", CFrame.new())
		local c1 = get(j.inst, "C1", CFrame.new())
		local tr = get(j.inst, "Transform", CFrame.new())
		return c0 * tr * c1:Inverse()
	end

	local visited = {}
	local function bfs(root)
		local queue = { root }
		visited[root] = true
		local head = 1
		while head <= #queue do
			local p = queue[head]
			head += 1
			for _, j in adj[p] or {} do
				local rel = relative(j)
				if rel then
					local other, cf
					if j.p0 == p and not visited[j.p1] then
						other = j.p1
						cf = get(p, "CFrame") * rel
					elseif j.p1 == p and not visited[j.p0] then
						other = j.p0
						cf = get(p, "CFrame") * rel:Inverse()
					end
					if other then
						visited[other] = true
						set(other, "CFrame", cf)
						table.insert(queue, other)
					end
				end
			end
		end
	end

	for _, asm in assemblies do
		if #asm.parts > 1 then
			bfs(asm.root)
		end
	end
end

-- Pick an assembly root: anchored part, else a part that is never a joint Part1.
local function chooseRoots(assemblies: any, joints: { any })
	local isChild = {}
	for _, j in joints do
		isChild[j.p1] = true
	end
	for _, asm in assemblies do
		if asm.anchoredPart then
			asm.root = asm.anchoredPart
		else
			local best = asm.parts[1]
			for _, p in asm.parts do
				if not isChild[p] then
					best = p
					break
				end
			end
			asm.root = best
		end
	end
end

local function translateAssembly(asm: any, delta: any)
	for _, p in asm.parts do
		local cf = get(p, "CFrame")
		if cf then
			set(p, "CFrame", cf + delta)
		end
	end
end

function Physics:_applyAligns(aligns: { any }, partToAsm: any, dt: number, alignedAsm: any)
	for _, a in aligns do
		local att0 = get(a, "Attachment0")
		if att0 == nil then
			continue
		end
		local part = get(att0, "Parent")
		if part == nil or not isA(part, "BasePart") then
			continue
		end
		local asm = partToAsm[part]
		if asm == nil or asm.anchored then
			continue
		end
		local responsiveness = get(a, "Responsiveness", 10)
		local alpha = 1 - math.exp(-math.max(responsiveness, 0) * dt)
		local rigid = get(a, "RigidityEnabled", false) == true
		if rigid then
			alpha = 1
		end
		local mode = enumName(get(a, "Mode", "TwoAttachment"))
		local w0 = attachmentWorldCFrame(att0)
		if w0 == nil then
			continue
		end
		if isA(a, "AlignPosition") then
			local target
			if mode == "OneAttachment" then
				target = get(a, "Position")
			else
				local att1 = get(a, "Attachment1")
				local w1 = att1 and attachmentWorldCFrame(att1)
				target = w1 and w1.Position
			end
			if target then
				local disp = (target - w0.Position) * alpha
				local maxV = get(a, "MaxVelocity", INF)
				if not rigid and type(maxV) == "number" and dt > 0 and disp.Magnitude > maxV * dt then
					disp = disp.Unit * maxV * dt
				end
				translateAssembly(asm, disp)
				local vel = dt > 0 and disp / dt or Vector3.new(0, 0, 0)
				for _, p in asm.parts do
					set(p, "AssemblyLinearVelocity", vel)
				end
				alignedAsm[asm] = true
			end
		else -- AlignOrientation
			local targetRot
			if mode == "OneAttachment" then
				local c = get(a, "CFrame")
				targetRot = c and rotationOnly(c)
			else
				local att1 = get(a, "Attachment1")
				local w1 = att1 and attachmentWorldCFrame(att1)
				targetRot = w1 and rotationOnly(w1)
			end
			if targetRot then
				local curRot = rotationOnly(w0)
				local newRot = curRot:Lerp(targetRot, alpha)
				local deltaRot = newRot * curRot:Inverse()
				local pivot = get(part, "CFrame").Position
				local deltaWorld = CFrame.new(pivot) * deltaRot * CFrame.new(-pivot)
				for _, p in asm.parts do
					local cf = get(p, "CFrame")
					if cf then
						set(p, "CFrame", deltaWorld * cf)
					end
				end
				set(part, "AssemblyAngularVelocity", Vector3.new(0, 0, 0))
			end
		end
	end
end

-- Instance clears __queryParts on both ancestor chains before parenting signals.
-- Keep topology on the workspace so removed clients can be collected.
local spatialKeys = {CFrame=true, Position=true, Orientation=true, Rotation=true, Size=true}
local function moved(index,obj)
	if index.static[obj] then
		index.static[obj] = nil
		-- Audit M1: evict the part's stale spatial-hash cells so broadphase no
		-- longer tests it at its pre-move location.
		for _, key in index.partCells[obj] or {} do
			local list = index.grid[key]
			if list then
				local j = table.find(list, obj)
				if j then
					table.remove(list, j)
				end
				if #list == 0 then
					index.grid[key] = nil
				end
			end
		end
		index.partCells[obj] = nil
		-- Audit M1: guard against duplicate entries so index.moving cannot grow
		-- unboundedly when a static part moves (or is re-observed) repeatedly.
		if not index.movingSet[obj] then
			index.movingSet[obj] = true
			table.insert(index.moving,obj)
		end
	end
end

local function observe(ws)
	local ctx = ws.__ctx
	if not ctx.__physicsObserver then
		ctx.__physicsObserver = true
		local previous = ctx.onMutate
		ctx.onMutate = function(kind,obj,key,...)
			if kind == "prop" and (spatialKeys[key] or key=="Anchored" or key=="Enabled" or key=="Part0" or key=="Part1") then
				local root = ctx.workspace
				local index = root and rawget(root,"__physicsIndex")
				if index then
					if spatialKeys[key] then
						moved(index,obj)
					elseif index.order[obj] or index.constraints[obj] then
						rawset(root,"__physicsIndex",nil)
					end
				end
			end
			if previous then return previous(kind,obj,key,...) end
		end
	end
	-- FireCFrameChanged bulk moves bypass the core mutation callback.
	if not rawget(ws,"BulkMoveTo") then
		local bulk = ws.BulkMoveTo
		rawset(ws,"BulkMoveTo",function(root,parts,...)
			local index = rawget(root,"__physicsIndex")
			if index and type(parts)=="table" then
				for _,part in parts do moved(index,part) end
			end
			return bulk(root,parts,...)
		end)
	end
end

function Physics:_index(ws)
	local cacheable = type(ws)=="table" and rawget(ws,"__ctx") ~= nil
	if cacheable then
		local cached = rawget(ws,"__physicsIndex")
		if cached and rawget(ws,"__queryParts")==cached.parts then return cached end
		observe(ws)
	end
	local parts,joints,aligns,constraints = self:_collect(ws)
	local index = {parts=parts,joints=joints,aligns=aligns,constraints=constraints,
		grid={},moving={},movingSet={},static={},order={},anchored={},partCells={}}
	local active = {}
	for _,j in joints do active[j.p0],active[j.p1] = true,true end
	local assemblyParts = {}
	for rank,p in parts do
		index.order[p] = rank
		local anchored = get(p,"Anchored",false)
		if not anchored or active[p] then table.insert(assemblyParts,p) end
		if anchored then index.anchored[p] = true end
		if anchored and not active[p] then
			local size = get(p,"Size")
			local bounds = self:_partBounds(p,get(p,"CFrame"),size)
			local pCells = {}
			if cells(bounds.min,bounds.max,1e-5*(1+size.X+size.Y+size.Z),128,function(key)
				local list = index.grid[key] or {}
				index.grid[key] = list
				table.insert(list,p)
				table.insert(pCells,key)
			end) then
				index.static[p] = true
				index.partCells[p] = pCells
				continue
			end
		end
		table.insert(index.moving,p)
		index.movingSet[p] = true
	end
	index.assemblies,index.partToAsm = self:_buildAssemblies(assemblyParts,joints)
	chooseRoots(index.assemblies,joints)
	for part,asm in index.partToAsm do
		if asm.anchored then index.anchored[part] = true end
	end
	if cacheable then
		rawset(ws,"__queryParts",parts)
		rawset(ws,"__physicsIndex",index)
	end
	return index
end

function Physics:_floorSupport(asm: any, index: any, oldMinY: number, dt: number)
	local mn, mx = Vector3.new(INF, INF, INF), Vector3.new(-INF, -INF, -INF)
	local anyCollide = false
	for _, p in asm.parts do
		local cf, size = get(p, "CFrame"), get(p, "Size")
		if cf and size and get(p, "CanCollide", true) ~= false then
			anyCollide = true
			local a, b = obbAabb(cf, size)
			mn = mn:Min(a)
			mx = mx:Max(b)
		end
	end
	if not anyCollide then
		return
	end
	local rootGroup = get(asm.root, "CollisionGroup", DEFAULT_GROUP)
	local bestTop = -INF
	local tolerance = 0.05
	local lo = Vector3.new(mn.X,mn.Y-tolerance,mn.Z)
	local hi = Vector3.new(mx.X,oldMinY+tolerance,mx.Z)
	if hi.Y < lo.Y then return end
	for _, part in candidates(index,lo,hi) do
		if not index.anchored[part] or get(part,"CanCollide",true)==false then continue end
		local s = self:_partBounds(part,get(part,"CFrame"),get(part,"Size"))
		local a, b = s.min, s.max
		local overlapXZ = mx.X > a.X and mn.X < b.X and mx.Z > a.Z and mn.Z < b.Z
		if overlapXZ and b.Y <= oldMinY + tolerance and b.Y > mn.Y - tolerance and b.Y > bestTop
			and self:collisionGroupsAreCollidable(rootGroup, get(part, "CollisionGroup", DEFAULT_GROUP)) then
			bestTop = b.Y
		end
	end
	if bestTop > -INF and mn.Y < bestTop then
		translateAssembly(asm, Vector3.new(0, bestTop - mn.Y, 0))
	end
	if bestTop > -INF then
		local v = get(asm.root, "AssemblyLinearVelocity", Vector3.new(0, 0, 0))
		local damp = math.max(0, 1 - 8 * dt) -- simple ground friction
		local vy = math.max(v.Y, 0)
		local nv = Vector3.new(v.X * damp, vy, v.Z * damp)
		for _, p in asm.parts do
			set(p, "AssemblyLinearVelocity", nv)
		end
	end
end

function Physics:step(workspace: any, dt: number)
	if dt <= 0 then
		return
	end
	local index = self:_index(workspace)
	local assemblies,partToAsm = index.assemblies,index.partToAsm
	local aligns = index.aligns
	if not index.adj then index.adj = self:_jointGraph(index.joints) end
	if not next(assemblies) and #aligns==0 then return end

	-- 1) rigid joints (Motor6D Transform may have changed since last frame)
	self:_solveJoints(index)

	-- 2) constraints
	local aligned = {}
	self:_applyAligns(aligns, partToAsm, dt, aligned)
	if #aligns > 0 then
		self:_solveJoints(index)
	end

	-- 3) gravity + integration for free assemblies
	local freeAssemblies = {}
	for _, asm in assemblies do
		if not asm.anchored and not aligned[asm] then
			table.insert(freeAssemblies, asm)
		end
	end
	if #freeAssemblies == 0 then
		return
	end

	local gravity = get(workspace, "Gravity", DEFAULT_GRAVITY)
	if type(gravity) ~= "number" then
		gravity = DEFAULT_GRAVITY
	end
	for _, asm in freeAssemblies do
		local root = asm.root
		local oldMinY = INF
		for _, p in asm.parts do
			local cf, size = get(p, "CFrame"), get(p, "Size")
			if cf and size and get(p, "CanCollide", true) ~= false then
				local a = obbAabb(cf, size)
				oldMinY = math.min(oldMinY, a.Y)
			end
		end
		local v = get(root, "AssemblyLinearVelocity", Vector3.new(0, 0, 0))
		v = v + Vector3.new(0, -gravity * dt, 0)
		for _, p in asm.parts do
			set(p, "AssemblyLinearVelocity", v)
		end
		translateAssembly(asm, v * dt)
		if oldMinY < INF then
			self:_floorSupport(asm, index, oldMinY, dt)
		end
	end
end

return Physics
