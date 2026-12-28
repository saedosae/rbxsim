--!nonstrict
--[[
	rbxsim Physics engine (per-world instance).

	- Collision groups registry + collidability matrix.
	- Spatial queries: exact OBB slab raycast, analytic sphere/cylinder raycast,
	  SAT OBB-vs-OBB overlap, closest-point OBB-vs-sphere overlap.
	- step(): rigid joints (Weld / Motor6D / WeldConstraint), AlignPosition /
	  AlignOrientation, movers, angular integration and swept anchored contacts.

	Instances are duck-typed SimInstances (IsA / GetDescendants / Parent / props).
]]

local D = require("../core/Datatypes")
local Instance = require("../core/Instance")
local roblox = require("@lune/roblox")
local Vector3 = D.Vector3
local CFrame = D.CFrame
local Enum = D.Enum
local nativeVector = vector.create
local componentsOf = CFrame.GetComponents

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

local function assign(inst: any, key: string, value: any)
	inst[key] = value
end

local function set(inst: any, key: string, value: any)
	pcall(assign, inst, key, value)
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

-- World-space AABB of an oriented box, as native vectors.
local function obbAabb(cf: any, size: any): (any, any)
	local x,y,z,xx,xy,xz,yx,yy,yz,zx,zy,zz
	if getmetatable(cf) == CFrame then x,y,z,xx,xy,xz,yx,yy,yz,zx,zy,zz = componentsOf(cf)
	else x,y,z,xx,xy,xz,yx,yy,yz,zx,zy,zz = cf:GetComponents() end
	local a,b,c = size.X/2,size.Y/2,size.Z/2
	local ex = math.abs(xx)*a + math.abs(xy)*b + math.abs(xz)*c
	local ey = math.abs(yx)*a + math.abs(yy)*b + math.abs(yz)*c
	local ez = math.abs(zx)*a + math.abs(zy)*b + math.abs(zz)*c
	return nativeVector(x-ex,y-ey,z-ez), nativeVector(x+ex,y+ey,z+ez)
end

---------------------------------------------------------------------------
-- Geometry kernels (exposed for tests)
---------------------------------------------------------------------------

-- Slab test in local space. Returns (t, localNormal) with t in [0, 1] of dirL, or nil.
-- slope: outward normal of an extra face through the centre, which makes the box a wedge.
local function rayBoxLocalFast(
	ox: number, oy: number, oz: number,
	dx: number, dy: number, dz: number,
	hx: number, hy: number, hz: number,
	sx: number?, sy: number?, sz: number?
): (number?, number?, number?)
	local tmin, tmax = -INF, INF
	local enterAxis, enterSign = 0, 0
	if math.abs(dx) < EPS then
		if ox < -hx or ox > hx then return nil end
	else
		local t1, t2, sign = (-hx - ox) / dx, (hx - ox) / dx, -1
		if t1 > t2 then t1, t2, sign = t2, t1, 1 end
		if t1 > tmin then tmin, enterAxis, enterSign = t1, 1, sign end
		if t2 < tmax then tmax = t2 end
		if tmin > tmax then return nil end
	end
	if math.abs(dy) < EPS then
		if oy < -hy or oy > hy then return nil end
	else
		local t1, t2, sign = (-hy - oy) / dy, (hy - oy) / dy, -1
		if t1 > t2 then t1, t2, sign = t2, t1, 1 end
		if t1 > tmin then tmin, enterAxis, enterSign = t1, 2, sign end
		if t2 < tmax then tmax = t2 end
		if tmin > tmax then return nil end
	end
	if math.abs(dz) < EPS then
		if oz < -hz or oz > hz then return nil end
	else
		local t1, t2, sign = (-hz - oz) / dz, (hz - oz) / dz, -1
		if t1 > t2 then t1, t2, sign = t2, t1, 1 end
		if t1 > tmin then tmin, enterAxis, enterSign = t1, 3, sign end
		if t2 < tmax then tmax = t2 end
		if tmin > tmax then return nil end
	end
	if sx ~= nil then
		local outside = sx * ox + (sy :: number) * oy + (sz :: number) * oz
		local speed = sx * dx + (sy :: number) * dy + (sz :: number) * dz
		if math.abs(speed) < EPS then
			if outside > 0 then return nil end
		elseif speed < 0 then
			local tw = -outside / speed
			if tw > tmin then tmin, enterAxis = tw, 4 end
		else
			local tw = -outside / speed
			if tw < tmax then tmax = tw end
		end
		if tmin > tmax then return nil end
	end
	if enterAxis == 0 or tmin < 0 or tmin > 1 then
		return nil
	end
	return tmin, enterAxis, enterSign
end

local function rayBoxLocal(o: any, d: any, half: any, slope: any?): (number?, any?)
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
	if slope then
		local outside, speed = slope:Dot(o), slope:Dot(d)
		if math.abs(speed) < EPS then
			if outside > 0 then return nil end
		elseif speed < 0 then
			if -outside / speed > tmin then tmin, enterAxis = -outside / speed, 4 end
		else
			tmax = math.min(tmax, -outside / speed)
		end
		if tmin > tmax then return nil end
	end
	if enterAxis == 0 or tmin < 0 or tmin > 1 then
		-- origin inside box (Roblox rays don't hit a part they start inside) or out of range
		return nil
	end
	if enterAxis == 4 then return tmin, slope end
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
	local ax,ay,az,a11,a12,a13,a21,a22,a23,a31,a32,a33 = cfA:GetComponents()
	local bx,by,bz,b11,b12,b13,b21,b22,b23,b31,b32,b33 = cfB:GetComponents()
	if (a11+a12+a13+a21+a22+a23+a31+a32+a33+b11+b12+b13+b21+b22+b23+b31+b32+b33)*0 ~= 0 then
		a11,a12,a13 = a11+a12*0+a13*0, a11*0+a12+a13*0, a11*0+a12*0+a13
		a21,a22,a23 = a21+a22*0+a23*0, a21*0+a22+a23*0, a21*0+a22*0+a23
		a31,a32,a33 = a31+a32*0+a33*0, a31*0+a32+a33*0, a31*0+a32*0+a33
		b11,b12,b13 = b11+b12*0+b13*0, b11*0+b12+b13*0, b11*0+b12*0+b13
		b21,b22,b23 = b21+b22*0+b23*0, b21*0+b22+b23*0, b21*0+b22*0+b23
		b31,b32,b33 = b31+b32*0+b33*0, b31*0+b32+b33*0, b31*0+b32*0+b33
	end
	local a1,a2,a3 = sizeA.X/2, sizeA.Y/2, sizeA.Z/2
	local b1,b2,b3 = sizeB.X/2, sizeB.Y/2, sizeB.Z/2
	local gap = nativeVector(bx-ax, by-ay, bz-az)
	local t1 = gap.x*a11 + gap.y*a21 + gap.z*a31
	local t2 = gap.x*a12 + gap.y*a22 + gap.z*a32
	local t3 = gap.x*a13 + gap.y*a23 + gap.z*a33
	local r11,r12,r13 = a11*b11+a21*b21+a31*b31, a11*b12+a21*b22+a31*b32, a11*b13+a21*b23+a31*b33
	local r21,r22,r23 = a12*b11+a22*b21+a32*b31, a12*b12+a22*b22+a32*b32, a12*b13+a22*b23+a32*b33
	local r31,r32,r33 = a13*b11+a23*b21+a33*b31, a13*b12+a23*b22+a33*b32, a13*b13+a23*b23+a33*b33
	local s11,s12,s13 = math.abs(r11)+1e-6, math.abs(r12)+1e-6, math.abs(r13)+1e-6
	local s21,s22,s23 = math.abs(r21)+1e-6, math.abs(r22)+1e-6, math.abs(r23)+1e-6
	local s31,s32,s33 = math.abs(r31)+1e-6, math.abs(r32)+1e-6, math.abs(r33)+1e-6
	-- A axes, B axes, then the cross products A_i x B_j.
	return not (math.abs(t1) > a1 + (b1*s11+b2*s12+b3*s13)
		or math.abs(t2) > a2 + (b1*s21+b2*s22+b3*s23)
		or math.abs(t3) > a3 + (b1*s31+b2*s32+b3*s33)
		or math.abs(t1*r11+t2*r21+t3*r31) > a1*s11+a2*s21+a3*s31 + b1
		or math.abs(t1*r12+t2*r22+t3*r32) > a1*s12+a2*s22+a3*s32 + b2
		or math.abs(t1*r13+t2*r23+t3*r33) > a1*s13+a2*s23+a3*s33 + b3
		or math.abs(t3*r21-t2*r31) > (a2*s31+a3*s21) + (b2*s13+b3*s12)
		or math.abs(t3*r22-t2*r32) > (a2*s32+a3*s22) + (b3*s11+b1*s13)
		or math.abs(t3*r23-t2*r33) > (a2*s33+a3*s23) + (b1*s12+b2*s11)
		or math.abs(t1*r31-t3*r11) > (a3*s11+a1*s31) + (b2*s23+b3*s22)
		or math.abs(t1*r32-t3*r12) > (a3*s12+a1*s32) + (b3*s21+b1*s23)
		or math.abs(t1*r33-t3*r13) > (a3*s13+a1*s33) + (b1*s22+b2*s21)
		or math.abs(t2*r11-t1*r21) > (a1*s21+a2*s11) + (b2*s33+b3*s32)
		or math.abs(t2*r12-t1*r22) > (a1*s22+a2*s12) + (b3*s31+b1*s33)
		or math.abs(t2*r13-t1*r23) > (a1*s23+a2*s13) + (b1*s32+b2*s31))
end

local function obbSphereOverlap(cf: any, size: any, center: any, radius: number): boolean
	local x,y,z,a,b,c,d,e,f,g,h,i = cf:GetComponents()
	local dx,dy,dz = center.X-x, center.Y-y, center.Z-z
	local p = nativeVector(a*dx+d*dy+g*dz, b*dx+e*dy+h*dz, c*dx+f*dy+i*dz)
	local half = nativeVector(size.X/2, size.Y/2, size.Z/2)
	local gap = p - nativeVector(math.clamp(p.x,-half.x,half.x), math.clamp(p.y,-half.y,half.y), math.clamp(p.z,-half.z,half.z))
	return gap.x*gap.x+gap.y*gap.y+gap.z*gap.z <= radius * radius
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

local function passAny()
	return true
end

local function passCanQuery(part: any): boolean
	local props = if type(part) == "table" then rawget(part, "__props") else nil
	if props then
		return props.CanQuery ~= false
	end
	return get(part, "CanQuery", true) ~= false
end

function Physics:_compileFilter(params: any, forQuery: boolean): (((any) -> boolean)?, boolean)
	if params == nil then
		return if forQuery then passCanQuery else passAny, false
	end
	local auditGeometry = type(params) == "table" and rawget(params, "__auditGeometry") and true or false
	local checkCanQuery = forQuery and not auditGeometry
	local list = filterList(params)
	local include = isInclude(params)
	local roots: { [any]: boolean }? = nil
	for _, f in list do
		if f ~= nil and f == f then
			if not roots then
				roots = {}
			end
			(roots :: { [any]: boolean })[f] = true
		end
	end
	if include and not roots then
		return nil, true
	end
	local respectCanCollide = get(params, "RespectCanCollide", false) == true
	local group = get(params, "CollisionGroup")
	local resolvedGroup: string? = nil
	if type(group) == "string" and group ~= "" and next(self._nonCollidable) ~= nil then
		resolvedGroup = if self._groups[group] ~= nil then group else DEFAULT_GROUP
	end
	local groups = self._groups
	local nonCollidable = self._nonCollidable
	return function(part: any): boolean
		local props = if type(part) == "table" then rawget(part, "__props") else nil
		if checkCanQuery then
			if props then
				if props.CanQuery == false then
					return false
				end
			elseif get(part, "CanQuery", true) == false then
				return false
			end
		end
		if roots then
			local inList = false
			local cur = part
			local guard = 0
			while cur ~= nil and guard < 10000 do
				if (roots :: { [any]: boolean })[cur] then
					inList = true
					break
				end
				if type(cur) == "table" and rawget(cur, "__rbxType") == "Instance" then
					cur = rawget(cur, "__parent")
				else
					cur = get(cur, "Parent")
				end
				guard += 1
			end
			if include then
				if not inList then
					return false
				end
			elseif inList then
				return false
			end
		end
		if respectCanCollide then
			if props then
				if props.CanCollide == false then
					return false
				end
			elseif get(part, "CanCollide", true) == false then
				return false
			end
		end
		if resolvedGroup ~= nil then
			local pg = if props then props.CollisionGroup else get(part, "CollisionGroup", DEFAULT_GROUP)
			if pg == nil or groups[pg] == nil then
				pg = DEFAULT_GROUP
			end
			if nonCollidable[pairKey(resolvedGroup, pg)] ~= nil then
				return false
			end
		end
		return true
	end, false
end

function Physics:_passesFilter(part: any, params: any, forQuery: boolean): boolean
	if forQuery and get(part, "CanQuery", true) == false and not (type(params) == "table" and rawget(params, "__auditGeometry")) then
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
	return b.x+pad>=lo.X and a.x-pad<=hi.X and b.y+pad>=lo.Y and a.y-pad<=hi.Y and b.z+pad>=lo.Z and a.z-pad<=hi.Z
end

local function measure(bounds,cf,size)
	bounds.min,bounds.max = obbAabb(cf,size)
	bounds.cf,bounds.size,bounds.pad = cf,size,1e-5*(size.X+size.Y+size.Z)
	return bounds
end

-- _near over a list. Moving parts are not in the grid, so every query walks all of them.
function Physics:_filterNear(list, known, lo, hi, visit)
	local lx,ly,lz,hx,hy,hz = lo.X,lo.Y,lo.Z,hi.X,hi.Y,hi.Z
	local span = 1e-5 * (1 + hx-lx + hy-ly + hz-lz)
	for i, part in list do
		local props = part.__props
		if not props then visit(part) continue end
		local cf, size = props.CFrame, props.Size
		if not cf or not size then continue end
		local bounds = known[i]
		if not bounds then
			bounds = self:_partBounds(part,cf,size)
			known[i] = bounds
		elseif not rawequal(bounds.cf,cf) or not rawequal(bounds.size,size) then
			measure(bounds,cf,size)
		end
		local a, b, pad = bounds.min, bounds.max, span + bounds.pad
		if b.x+pad >= lx and a.x-pad <= hx and b.y+pad >= ly and a.y-pad <= hy and b.z+pad >= lz and a.z-pad <= hz then visit(part) end
	end
end

function Physics:_partBounds(part,cf,size)
	local bounds = self._bounds[part]
	if not bounds then
		bounds = measure({min=false,max=false,cf=false,size=false,pad=0},cf,size)
		self._bounds[part] = bounds
	elseif not rawequal(bounds.cf,cf) or not rawequal(bounds.size,size) then
		measure(bounds,cf,size)
	end
	return bounds
end

function Physics:_rayPart(part: any, origin: any, direction: any): (number?, any?)
	local props = if type(part) == "table" then rawget(part, "__props") else nil
	local cf = if props then props.CFrame else get(part, "CFrame")
	local size = if props then props.Size else get(part, "Size")
	if cf == nil or size == nil then
		return nil
	end
	if getmetatable(cf) == CFrame then
		local px, py, pz, a, b, c, d, e, f, g, h, i = componentsOf(cf)
		local rx, ry, rz = origin.X - px, origin.Y - py, origin.Z - pz
		local dxW, dyW, dzW = direction.X, direction.Y, direction.Z
		local ov: vector = nativeVector(a * rx + d * ry + g * rz, b * rx + e * ry + h * rz, c * rx + f * ry + i * rz)
		local dv: vector = nativeVector(a * dxW + d * dyW + g * dzW, b * dxW + e * dyW + h * dzW, c * dxW + f * dyW + i * dzW)
		local shapeRaw = if props then props.Shape else get(part, "Shape")
		local shape: string? = nil
		if shapeRaw ~= nil and shapeRaw ~= Enum.PartType.Block and isA(part, "Part") then
			shape = enumName(shapeRaw)
		end
		if shape == "Ball" then
			local t, nL = raySphereLocal(Vector3.new(ov.x, ov.y, ov.z), Vector3.new(dv.x, dv.y, dv.z), math.min(size.X, size.Y, size.Z) / 2)
			if t == nil then return nil end
			return t, cf:VectorToWorldSpace(nL).Unit
		elseif shape == "Cylinder" then
			local t, nL = rayCylinderLocal(Vector3.new(ov.x, ov.y, ov.z), Vector3.new(dv.x, dv.y, dv.z), math.min(size.Y, size.Z) / 2, size.X / 2)
			if t == nil then return nil end
			return t, cf:VectorToWorldSpace(nL).Unit
		end
		local wedge = (props and rawget(part, "__className") == "WedgePart") or shape == "Wedge" or (not props and isA(part, "WedgePart"))
		local hv: vector = nativeVector(size.X / 2, size.Y / 2, size.Z / 2)
		local sx: number?, sy: number?, sz: number? = nil, nil, nil
		if wedge then
			local len = math.sqrt(size.Z * size.Z + size.Y * size.Y)
			local sv: vector = nativeVector(0, size.Z / len, -size.Y / len)
			sx, sy, sz = sv.x, sv.y, sv.z
		end
		local t, enterAxis, enterSign = rayBoxLocalFast(ov.x, ov.y, ov.z, dv.x, dv.y, dv.z, hv.x, hv.y, hv.z, sx, sy, sz)
		if t == nil then
			return nil
		end
		if enterAxis == 1 then
			local s = enterSign :: number
			return t, Vector3.new(a * s, d * s, g * s).Unit
		elseif enterAxis == 2 then
			local s = enterSign :: number
			return t, Vector3.new(b * s, e * s, h * s).Unit
		elseif enterAxis == 3 then
			local s = enterSign :: number
			return t, Vector3.new(c * s, f * s, i * s).Unit
		else
			local s1, s2, s3 = sx :: number, sy :: number, sz :: number
			return t, Vector3.new(a * s1 + b * s2 + c * s3, d * s1 + e * s2 + f * s3, g * s1 + h * s2 + i * s3).Unit
		end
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
		local wedge = isA(part, "WedgePart") or (isA(part, "Part") and shape == "Wedge")
		t, nL = rayBoxLocal(o, d, size / 2, if wedge then Vector3.new(0, size.Z, -size.Y).Unit else nil)
	end
	if t == nil then
		return nil
	end
	return t, cf:VectorToWorldSpace(nL).Unit
end

-- Static cells are padded so exact face/edge contacts survive roundoff.
local CELL = 32
local function cell(x) return math.floor(x / CELL) + 0 end
local function cellKey(x,y,z)
	if math.max(math.abs(x),math.abs(y),math.abs(z)) < 65536 then return (x*131072+y)*131072+z end
	return x .. ":" .. y .. ":" .. z
end
local function cells(x0,y0,z0,x1,y1,z1,pad,limit)
	local x,y,z = cell(x0-pad),cell(y0-pad),cell(z0-pad)
	local a,b,c = cell(x1+pad),cell(y1+pad),cell(z1+pad)
	local count = (a-x+1)*(b-y+1)*(c-z+1)
	if not (count > 0 and count <= limit) or math.max(math.abs(x),math.abs(y),math.abs(z)) > 1e14 then return nil end
	return x,y,z,a,b,c
end

-- Every part in traversal order, for the rare query too large for the grid.
local function allParts(index)
	if not index.parts then
		local parts, node = {}, index.next[index]
		while node do
			if index.isPart[node] then table.insert(parts,node) end
			node = index.next[node]
		end
		index.parts = parts
	end
	return index.parts
end

local function ranked(index,set)
	local ranks, byRank, out = {}, {}, {}
	for node in set do
		local rank = index.order[node]
		table.insert(ranks,rank)
		byRank[rank] = node
	end
	table.sort(ranks)
	for i, rank in ranks do out[i] = byRank[rank] end
	return out
end

local function candidates(index,lo,hi,anchoredOnly)
	local seen = {}
	local function visit(p) seen[p] = true end
	local pad = 1e-5*(1+hi.X-lo.X+hi.Y-lo.Y+hi.Z-lo.Z)
	local x,y,z,a,b,c = cells(lo.X,lo.Y,lo.Z,hi.X,hi.Y,hi.Z,pad,4096)
	if not x then return allParts(index) end
	local grid = index.grid
	for i=x,a do
		for j=y,b do
			for k=z,c do
				local list = grid[cellKey(i,j,k)]
				if list then for _,p in list do seen[p] = true end end
			end
		end
	end
	if anchoredOnly then index.owner:_filterNear(index.anchoredMoving, index.anchoredBounds, lo, hi, visit)
	else index.owner:_filterNear(index.moving, index.movingBounds, lo, hi, visit) end
	local only = next(seen)
	if only and next(seen,only) == nil then return {only} end
	-- Restore workspace traversal order before applying MaxParts.
	return ranked(index,seen)
end

local function visitCandidates(index, lo, hi, anchoredOnly, visit)
	local pad = 1e-5 * (1 + hi.X - lo.X + hi.Y - lo.Y + hi.Z - lo.Z)
	local x, y, z, a, b, c = cells(lo.X, lo.Y, lo.Z, hi.X, hi.Y, hi.Z, pad, 4096)
	if not x then
		for _, p in allParts(index) do
			visit(p)
		end
		return
	end
	local seen = {}
	local grid = index.grid
	for i = x, a do
		for j = y, b do
			for k = z, c do
				local list = grid[cellKey(i, j, k)]
				if list then
					for _, p in list do
						if not seen[p] then
							seen[p] = true
							visit(p)
						end
					end
				end
			end
		end
	end
	local function visitMoving(p)
		if not seen[p] then
			seen[p] = true
			visit(p)
		end
	end
	if anchoredOnly then
		index.owner:_filterNear(index.anchoredMoving, index.anchoredBounds, lo, hi, visitMoving)
	else
		index.owner:_filterNear(index.moving, index.movingBounds, lo, hi, visitMoving)
	end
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
	local passes, empty = self:_compileFilter(raycastParams, true)
	if empty then
		return nil
	end
	local check = passes :: (any) -> boolean
	local bestT, bestPart, bestN = INF, nil, nil
	local endpoint = origin + direction
	local lo,hi = origin:Min(endpoint),origin:Max(endpoint)
	local index = self:_index(workspace)
	local seen = {}
	local function exact(part)
		if check(part) then
			local t, n = self:_rayPart(part, origin, direction)
			if t and (t < bestT or (t == bestT and index.order[part] < index.order[bestPart])) then
				bestT, bestPart, bestN = t, part, n
			end
		end
	end
	local function test(part)
		if seen[part] then return end
		seen[part] = true
		if self:_near(part,lo,hi) then exact(part) end
	end
	self:_filterNear(index.moving,index.movingBounds,lo,hi,exact)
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
			for _,p in allParts(index) do test(p) end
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

local function dot(a: vector,b: vector): number return a.x*b.x+a.y*b.y+a.z*b.z end
local function magnitude(a: vector): number return math.sqrt(a.x*a.x+a.y*a.y+a.z*a.z) end
local function unit(a: vector): vector
	local length = magnitude(a)
	return nativeVector(a.x/length,a.y/length,a.z/length)
end
local function scaled(a: vector,s: number): vector return nativeVector(a.x*s,a.y*s,a.z*s) end
local function cross(a: vector,b: vector): vector
	return nativeVector(a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x)
end

local function support(d: vector,half: vector,shape): vector
	local x,y,z = math.sign(d.x)*half.x,math.sign(d.y)*half.y,math.sign(d.z)*half.z
	if shape == "Cylinder" then
		local length = math.sqrt(d.y*d.y+d.z*d.z)
		local scale = if length > EPS then math.min(half.y,half.z)/length else 0
		y,z = d.y*scale,d.z*scale
	elseif shape == "Wedge" and y*half.z > z*half.y then
		local sign = math.sign(d.y*half.y+d.z*half.z)
		y,z = sign*half.y,sign*half.z
	end
	return nativeVector(x,y,z)
end

local function closestSimplex(points)
	local dist, closest, contact, ka, kb, kc = INF
	local function consider(p: vector,q: vector,a,b,c)
		local d = dot(p,p)
		if d < dist then
			dist,closest,contact,ka,kb,kc = d,p,q,a,b,c
		end
	end
	local enclosed = #points == 4
	for i,a in points do
		consider(a.p,a.q,a)
		for j = i+1,#points do
			local b = points[j]
			local edge: vector = b.p-a.p
			local length2 = dot(edge,edge)
			if length2 < EPS*EPS then enclosed = false continue end
			local t = -dot(edge,a.p)/length2
			if t > 0 and t < 1 then
				local q: vector = a.q
				consider(a.p+scaled(edge,t),q+scaled(b.q-q,t),a,b)
			end
			for k = j+1,#points do
				local c = points[k]
				local side: vector = c.p-a.p
				local n = cross(edge,side)
				local area = dot(n,n)
				if area < EPS*EPS then enclosed = false continue end
				if enclosed and dot(n,a.p)*dot(n,points[10-i-j-k].p-a.p) > 0 then enclosed = false end
				local u = dot(cross(side,a.p),n)/area
				local v = dot(cross(a.p,edge),n)/area
				if u >= 0 and v >= 0 and u+v <= 1 then
					local q: vector = a.q
					consider(scaled(n,dot(n,a.p)/area),q+scaled(b.q-q,u)+scaled(c.q-q,v),a,b,c)
				end
			end
		end
	end
	return if enclosed then vector.zero else closest,contact,{ka,kb,kc}
end

local function sweepLocal(cf,half: vector?,radius,direction,part)
	local full = get(part,"Size")
	local size = nativeVector(full.X/2,full.Y/2,full.Z/2)
	local shape = if isA(part,"WedgePart") then "Wedge" elseif isA(part,"Part") then enumName(get(part,"Shape")) else "Block"
	local ball = if shape == "Ball" then math.min(size.x,size.y,size.z) else 0
	local margin = radius + ball
	local delta: vector = cf.__p
	local cx: vector, cy: vector, cz: vector = cf.__x, cf.__y, cf.__z
	local dir = nativeVector(direction.X,direction.Y,direction.Z)
	local v,t,normal,points = delta,0,nil,{}
	for _ = 1,48 do
		if magnitude(v) < 1e-7 then return nil end
		local axis = unit(v)
		local q = if ball > 0 then vector.zero else support(axis,size,shape)
		local p: vector = delta + scaled(dir,t) - q
		if half then
			local back = -axis
			local corner = support(nativeVector(dot(cx,back),dot(cy,back),dot(cz,back)),half,"Block")
			p += nativeVector(cx.x*corner.x+cy.x*corner.y+cz.x*corner.z,
				cx.y*corner.x+cy.y*corner.y+cz.y*corner.z,cx.z*corner.x+cy.z*corner.y+cz.z*corner.z)
		end
		local gap = dot(p,axis)-margin
		if gap > 1e-6 then
			local closing = -dot(dir,axis)
			if closing <= EPS then return nil end
			local step = gap/closing
			t += step
			if t > 1+1e-6 then return nil end
			normal = axis
			local shift = scaled(dir,step)
			p += shift
			for _,point in points do point.p += shift end
		end
		table.insert(points,{p=p,q=q})
		local contact
		v,contact,points = closestSimplex(points)
		if magnitude(v) <= margin+1e-5 then
			if not normal then return nil end
			if margin > 0 and magnitude(v) > EPS then normal = unit(v) end
			local at: vector = contact+scaled(normal,ball)
			return math.min(t,1),Vector3.new(normal.x,normal.y,normal.z),Vector3.new(at.x,at.y,at.z)
		end
	end
	return nil
end

function Physics:_shapeCast(ws,cf,half,radius,dir,params)
	local dirLen = dir.Magnitude
	if dirLen < EPS then return nil end
	local passes, empty = self:_compileFilter(params, true)
	if empty then return nil end
	local check = passes :: (any) -> boolean
	local extent = if half then cf.RightVector:Abs()*half.X + cf.UpVector:Abs()*half.Y + cf.LookVector:Abs()*half.Z
		else Vector3.one*radius
	local a,b = cf.Position,cf.Position+dir
	local lo,hi = a:Min(b)-extent,a:Max(b)+extent
	local best,bestPart,hit = INF,nil,nil
	local box = if half then nativeVector(half.X,half.Y,half.Z) else nil
	local index = self:_index(ws)
	visitCandidates(index,lo,hi,false,function(part)
		if not self:_near(part,lo,hi) or not check(part) then return end
		local target = get(part,"CFrame")
		local t,normal,position = sweepLocal(target:ToObjectSpace(cf),box,radius,target:VectorToObjectSpace(dir),part)
		if t and (t < best or (t == best and index.order[part] < index.order[bestPart])) then
			best,bestPart = t,part
			hit = {Instance=part,Distance=t*dirLen,Normal=target:VectorToWorldSpace(normal),Position=target*position,
				Material=get(part,"Material",Enum.Material.Plastic)}
		end
	end)
	return hit
end

function Physics:spherecast(ws,origin,radius,direction,params)
	assert(radius > 0, "Spherecast requires a positive radius")
	return self:_shapeCast(ws,CFrame.new(D.fromRoblox(origin)),nil,radius,D.fromRoblox(direction),params)
end

function Physics:blockcast(ws,cf,size,direction,params)
	size = D.fromRoblox(size)
	assert(math.min(size.X,size.Y,size.Z) > 0, "Blockcast requires positive dimensions")
	return self:_shapeCast(ws,D.fromRoblox(cf),size/2,0,D.fromRoblox(direction),params)
end

function Physics:getPartBoundsInBox(workspace: any, cframe: any, size: any, overlapParams: any?): { any }
	cframe, size = D.fromRoblox(cframe), D.fromRoblox(size)
	local passes, empty = self:_compileFilter(overlapParams, true)
	if empty then
		return {}
	end
	local check = passes :: (any) -> boolean
	local out, limit = {}, maxParts(overlapParams)
	local lo,hi = obbAabb(cframe,size)
	for _, part in candidates(self:_index(workspace),lo,hi) do
		if #out >= limit then
			break
		end
		if self:_near(part,lo,hi) and check(part) then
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
	local passes, empty = self:_compileFilter(overlapParams, true)
	if empty then
		return {}
	end
	local check = passes :: (any) -> boolean
	local out, limit = {}, maxParts(overlapParams)
	local extent = Vector3.one * radius
	local lo,hi = position-extent,position+extent
	for _, part in candidates(self:_index(workspace),lo,hi) do
		if #out >= limit then
			break
		end
		if self:_near(part,lo,hi) and check(part) then
			local pcf, psz = get(part, "CFrame"), get(part, "Size")
			if pcf and psz and obbSphereOverlap(pcf, psz, position, radius) then
				table.insert(out, part)
			end
		end
	end
	return out
end

function Physics:getPartsInPart(workspace: any, part: any, overlapParams: any?): { any }
	local passes, empty = self:_compileFilter(overlapParams, true)
	if empty then
		return {}
	end
	local check = passes :: (any) -> boolean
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
		if other ~= part and self:_near(other,lo,hi) and check(other) then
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

function Physics.jointEndpoints(joint, linked)
	if joint.ClassName == "AnimationConstraint" then
		local a = Instance.attachmentFrame(joint.Attachment0, false, linked)
		local b = Instance.attachmentFrame(joint.Attachment1, false, linked)
		return a, b
	end
	return get(joint,"Part0"), get(joint,"Part1")
end

function Physics.jointFrames(joint)
	if joint.ClassName == "AnimationConstraint" then
		local _,a = Instance.attachmentFrame(joint.Attachment0, true)
		local _,b = Instance.attachmentFrame(joint.Attachment1, true)
		return a,b
	end
	return get(joint,"C0",CFrame.identity), get(joint,"C1",CFrame.identity)
end

local function isRigidJoint(inst: any): boolean
	for _, c in RIGID_JOINTS do
		if isA(inst, c) then
			return true
		end
	end
	return false
end

local function attachmentWorldCFrame(att: any): any?
	if type(att) == "table" and rawget(att,"__rbxType") == "Instance" then
		local owner, cf = Instance.attachmentFrame(att, true)
		return if owner then owner.CFrame * cf else nil
	end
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

local movers = {
	LinearVelocity=true, VectorForce=true, BodyVelocity=true,
	BodyPosition=true, BodyGyro=true, BodyForce=true,
}
local mechanical = {HingeConstraint=true, PrismaticConstraint=true, BallSocketConstraint=true}

-- Cache classification by class, never by instance.
local kinds = {}
local function kindOf(d)
	local class = type(d) == "table" and rawget(d, "__className") or d.ClassName
	local kind = kinds[class]
	if kind == nil then
		-- Terrain is a BasePart, but its box is the voxel limits, not geometry: no voxels are stored.
		kind = if class == "Terrain" then false elseif isA(d, "BasePart") then "Part"
			elseif movers[class] then "Mover"
			elseif mechanical[class] then "Mechanical"
			elseif class == "AlignPosition" or class == "AlignOrientation" then "Align"
			elseif class == "WeldConstraint" then class
			elseif class == "AnimationConstraint" or isRigidJoint(d) then "Rigid" else false
		kinds[class] = kind
	end
	return kind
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

-- `sent` maps a client's instances to the server's. A weld the server made takes the server's offset: a
-- script here may have moved a part, or the server may have used the weld again, since this client looked.
function Physics:_jointGraph(joints: { any }, sent: any)
	local adj = {}
	for _, j in joints do
		adj[j.p0] = adj[j.p0] or {}
		adj[j.p1] = adj[j.p1] or {}
		table.insert(adj[j.p0], j)
		table.insert(adj[j.p1], j)
		if j.kind == "WeldConstraint" then
			local rec = self._weldConstraintOffsets[j.inst]
			local same = rec ~= nil and rec.p0 == j.p0 and rec.p1 == j.p1
			local original = sent and sent[j.inst]
			local theirs = original and self._weldConstraintOffsets[original]
			if theirs and theirs.p0 == sent[j.p0] and theirs.p1 == sent[j.p1] then
				if not same or rec.offset ~= theirs.offset then
					self._weldConstraintOffsets[j.inst] = { p0 = j.p0, p1 = j.p1, offset = theirs.offset }
				end
			elseif not same then
				local c0, c1 = get(j.p0, "CFrame"), get(j.p1, "CFrame")
				if c0 and c1 then
					self._weldConstraintOffsets[j.inst] = { p0 = j.p0, p1 = j.p1, offset = c0:Inverse() * c1 }
				end
			end
		end
	end
	return adj
end

local function propsOf(inst)
	return if type(inst) == "table" and rawget(inst, "__rbxType") == "Instance" then inst.__props else nil
end

local function isHumanoid(node) return rawget(node,"__className") == "Humanoid" end
-- A joint never moves an anchored part. Humanoid rigs are the exception: the simulator anchors players'.
local function fixed(index, part)
	if index.loose[part] then return false end
	local model = part.FindFirstAncestorWhichIsA and part:FindFirstAncestorWhichIsA("Model")
	if not model then return true end
	-- One look per model: a map model can hold hundreds of welded parts.
	if index.rigs[model] == nil then index.rigs[model] = model:FindFirstChildOfClass("Humanoid") ~= nil end
	return not index.rigs[model]
end

-- Compile a deterministic root-to-leaf spanning tree once per topology.
-- Mark on enqueue so a cycle or redundant weld cannot drive a part twice.
function Physics:_jointOrder(index)
	local adj = self:_jointGraph(index.joints, index.vm and index.vm.clientToServer)
	index.adjacency, index.animationEdges = adj, {}
	local visited, order = {}, {}
	index.rigs = {}
	for part in index.jointed do
		if fixed(index, part) then visited[part] = true end
	end
	for _, joint in index.joints do
		-- Both ends stay where scripts put them; take the offset again once one comes loose.
		if joint.kind == "WeldConstraint" and visited[joint.p0] and visited[joint.p1] then
			self._weldConstraintOffsets[joint.inst] = nil
		end
	end
	for _, root in index.assemblyParts do
		local asm = index.partToAsm[root]
		if not asm or not adj[root] or (root ~= asm.root and not visited[root]) then continue end
		local queue = {root}
		visited[root] = true
		local head = 1
		while head <= #queue do
			local part = queue[head]
			head += 1
			for _, joint in adj[part] do
				local reverse = joint.p1 == part
				local child = if reverse then joint.p0 else joint.p1
				if visited[child] then continue end
				visited[child] = true
				table.insert(queue, child)
				local childProps = propsOf(child)
				local edge = {joint=joint, parent=part, child=child, reverse=reverse, weld=if joint.kind == "WeldConstraint" then joint.inst else nil,
					animation=joint.inst.ClassName == "AnimationConstraint", source=propsOf(joint.inst), parentProps=propsOf(part), childProps=childProps, write=if childProps then child._rawSet else nil}
				table.insert(order, edge)
				if edge.animation then index.animationEdges[joint.inst] = edge end
			end
		end
	end
	return order
end

function Physics:_solveJoints(index)
	local offsets = self._weldConstraintOffsets
	for _, edge in index.jointOrder do
		-- CFrames are immutable, so the same objects as last time mean nothing moved.
		local source, childProps, parentProps = edge.source, edge.childProps, edge.parentProps
		local parentCF, out = parentProps and parentProps.CFrame, edge.out
		local c0, c1
		if edge.animation then c0, c1 = Physics.jointFrames(edge.joint.inst)
		elseif source then c0, c1 = source.C0, source.C1 end
		if out and source and rawequal(parentCF, edge.input) and rawequal(childProps.CFrame, out) then
			if edge.weld then
				if offsets[edge.weld] == edge.rec then continue end
			elseif rawequal(source.Transform, edge.transform) and rawequal(c0, edge.c0) and rawequal(c1, edge.c1) then continue end
		end
		local rec = if edge.weld then offsets[edge.weld] else nil
		if parentCF == nil then parentCF = get(edge.parent, "CFrame") end
		local rel, inverse
		if source and childProps then
			local transform = source.Transform
			local sameC1 = rawequal(c1, edge.c1)
			if rec == edge.rec and sameC1 and rawequal(c0, edge.c0) and rawequal(transform, edge.transform) then
				rel = edge.rel
			else edge.rel = nil end
			if sameC1 then inverse = edge.inverse end
			edge.input, edge.rec, edge.c0, edge.c1, edge.transform = parentCF, rec, c0, c1, transform
		end
		if not rel then
			if edge.weld then
				if not rec then continue end
				rel = rec.offset
			elseif source then
				inverse = inverse or (c1 or CFrame.identity):Inverse()
				rel = (c0 or CFrame.identity) * (source.Transform or CFrame.identity) * inverse
			else
				local joint = edge.joint.inst
				c0, c1 = Physics.jointFrames(joint)
				rel = c0 * get(joint,"Transform",CFrame.identity) * c1:Inverse()
			end
			if edge.reverse then rel = rel:Inverse() end
			edge.rel, edge.inverse = rel, inverse
		end
		local target = parentCF * rel
		if childProps and getmetatable(target) == CFrame then
			pcall(edge.write, edge.child, "CFrame", target)
		else
			set(edge.child, "CFrame", target)
		end
		if childProps then edge.out = childProps.CFrame end
	end
end

-- Pick an assembly root: anchored part, else a part that is never a joint Part1.
-- On a client, a part the server sent leads the parts and joints the client made.
local function chooseRoots(assemblies: any, joints: { any }, sent: any)
	local isChild = {}
	local animationParts = {}
	for _, j in joints do
		if not sent or sent[j.inst] or not sent[j.p1] then isChild[j.p1] = true end
		if j.inst.ClassName == "AnimationConstraint" then
			animationParts[j.p0], animationParts[j.p1] = true, true
		end
	end
	for _, asm in assemblies do
		if next(animationParts) then
			for _, part in asm.parts do
				if not animationParts[part] or (asm.anchored and not part.Anchored) or (sent and not sent[part]) then continue end
				local model = part:FindFirstAncestorWhichIsA("Model")
				if part.Name == "HumanoidRootPart" or (model and model.PrimaryPart == part) then
					asm.root = part
					break
				end
			end
			if asm.root then continue end
		end
		if asm.anchoredPart then
			asm.root = asm.anchoredPart
		else
			local best
			for _, p in asm.parts do
				if not isChild[p] and (not sent or sent[p]) then
					best = p
					break
				end
			end
			for _, p in asm.parts do
				if best then break end
				if not isChild[p] then best = p end
			end
			best = best or asm.parts[1]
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
		if not get(a, "Enabled", true) then continue end
		local att0 = get(a, "Attachment0")
		if att0 == nil then
			continue
		end
		local part = Instance.attachmentFrame(att0, false)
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

-- Instance appends reparented subtrees to index.pending before parenting signals.
-- Keep topology on the workspace so removed clients can be collected.
local spatialKeys = {CFrame=true, Position=true, Orientation=true, Rotation=true, Size=true}
-- Audit M1: a part that moves leaves its grid cells, so broadphase never tests its old location.
local function evict(index,part)
	local keys = index.static[part]
	if not keys then return end
	index.static[part] = nil
	for _, key in keys do
		local list = index.grid[key]
		table.remove(list,table.find(list,part))
		if #list == 0 then index.grid[key] = nil end
	end
end

local function moved(index,part)
	if not index.static[part] then return end
	evict(index,part)
	index.movingSet[part] = true
	index.shifted[part] = true
	table.insert(index.moving,part)
	table.insert(index.anchoredMoving,part)
end

local function observe(ws)
	local ctx = ws.__ctx
	if not ctx.__physicsObserver then
		ctx.__physicsObserver = true
		local previous = ctx.onMutate
		ctx.onMutate = function(kind,obj,key,value,old)
			if kind == "prop" and (spatialKeys[key] or key=="AssemblyLinearVelocity" or key=="AssemblyAngularVelocity" or key=="Anchored" or key=="Enabled" or key=="Attachment0" or key=="Attachment1" or key=="IsKinematic" or key=="Part0" or key=="Part1") then
				local root = ctx.workspace or ws
				local index = rawget(root,"__physicsIndex")
				-- A weld takes a new offset when it is tied again, even to the same part.
				if (key=="Part0" or key=="Part1") and index then index.owner._weldConstraintOffsets[obj] = nil end
				-- Contexts can be shared by multiple test workspaces.
				if not index or not index.order[obj] then
					root = rawget(obj,"__parent")
					while root and not rawget(root,"__physicsIndex") do root = rawget(root,"__parent") end
					index = root and rawget(root,"__physicsIndex")
				end
				if index then
					if (key=="AssemblyLinearVelocity" or key=="AssemblyAngularVelocity") then
						-- A velocity set on any part belongs to its whole assembly.
						local asm = index.partToAsm[obj]
						if asm and not index.stepping and index.pendingCount > 0 then
							asm = index.owner:_jointIndex(root).partToAsm[obj]
						end
						if asm and asm.root ~= obj and not index.stepping then
							asm.root:_rawSet(key, obj.__props[key], true)
						end
					elseif spatialKeys[key] then
						moved(index,obj)
					elseif index.constraints[obj] or (key=="Anchored" and index.order[obj]) then
						Instance.markSpatial(index,{obj})
					end
				end
			end
			if previous then return previous(kind,obj,key,value,old) end
		end
	end
	-- FireCFrameChanged bulk moves bypass the core mutation callback.
	if not rawget(ws,"BulkMoveTo") then
		local bulk = ws.BulkMoveTo
		rawset(ws,"BulkMoveTo",function(root,parts,...)
			local index = rawget(root,"__physicsIndex")
			if index and type(parts)=="table" then
				local static = index.static
				for _,part in parts do
					if static[part] then moved(index,part) end
				end
			end
			return bulk(root,parts,...)
		end)
	end
end

-- Members keep their traversal order as a rank in a linked list, so adding one part
-- numbers one part. Ranks start far apart to leave room between neighbours.
local RANK_GAP = 2^30
local function lastRanked(index,node)
	local children = node.__children
	for i = #children, 1, -1 do
		local hit = lastRanked(index,children[i])
		if hit then return hit end
	end
	return if index.order[node] then node else nil
end
local function rankedBefore(index,ws,node)
	while node ~= ws do
		local parent = node.__parent
		local siblings = parent.__children
		local at = if siblings[#siblings] == node then #siblings else table.find(siblings,node)
		for i = at-1, 1, -1 do
			local hit = lastRanked(index,siblings[i])
			if hit then return hit end
		end
		if index.order[parent] then return parent end
		node = parent
	end
	return index
end
-- False when there is no room left between two neighbours.
local function link(index,ws,node)
	local before = rankedBefore(index,ws,node)
	local after, low = index.next[before], index.order[before]
	local gap = if after then index.order[after]-low else 2*RANK_GAP
	local rank = low + math.min(math.sqrt(gap),gap/2)
	if rank <= low or (after and rank >= index.order[after]) then return false end
	index.order[node], index.next[before], index.prev[node], index.next[node] = rank, node, before, after
	if after then index.prev[after] = node end
	return true
end
local function unlink(index,node)
	local before, after = index.prev[node], index.next[node]
	index.next[before], index.order[node], index.prev[node], index.next[node] = after, nil, nil, nil
	if after then index.prev[after] = before end
end

-- Fixed parts live in the grid; everything else is walked by every query.
function Physics:_settle(index,part)
	if index.shifted[part] then index.shifted[part] = nil end
	if index.anchored[part] and not index.jointed[part] then
		local size = get(part,"Size")
		local bounds = self:_partBounds(part,get(part,"CFrame"),size)
		local lo,hi = bounds.min,bounds.max
		local x,y,z,a,b,c = cells(lo.x,lo.y,lo.z,hi.x,hi.y,hi.z,1e-5*(1+size.X+size.Y+size.Z),128)
		if x then
			local grid, keys = index.grid, table.create((a-x+1)*(b-y+1)*(c-z+1))
			for i=x,a do
				for j=y,b do
					for k=z,c do
						local key = cellKey(i,j,k)
						local list = grid[key]
						if list then table.insert(list,part) else grid[key] = {part} end
						table.insert(keys,key)
					end
				end
			end
			index.static[part] = keys
			if index.movingSet[part] then index.movingSet[part] = nil end
			return
		end
	end
	index.movingSet[part] = true
end

function Physics:_enter(index,node,kind)
	index.kinds[kind][node] = true
	if kind ~= "Part" then
		if kind == "WeldConstraint" or kind == "Rigid" then index.constraints[node] = true end
		index.rejoin = true
		return
	end
	local anchored = get(node,"Anchored",false) == true
	if anchored then index.anchored[node] = true else index.loose[node] = true end
	if not anchored or index.linked[node] then index.rejoin = true end
	self:_settle(index,node)
end

local function leave(index,node,kind)
	unlink(index,node)
	index.kinds[kind][node] = nil
	index.constraints[node] = nil
	if kind ~= "Part" or index.loose[node] or index.linked[node] then index.rejoin = true end
	if kind == "Part" then
		evict(index,node)
		index.loose[node], index.anchored[node], index.jointed[node] = nil, nil, nil
		index.movingSet[node], index.shifted[node] = nil, nil
	end
end

-- Rebuild joints and assemblies: only loose and jointed parts, never the fixed map.
function Physics:_rejoin(index)
	index.rejoin = false
	index.aligns, index.forces = ranked(index,index.kinds.Align), ranked(index,index.kinds.Mover)
	index.mechanical = ranked(index,index.kinds.Mechanical)
	local joints, linked, jointed = {}, {}, {}
	for _, inst in ranked(index,index.constraints) do
		if inst.ClassName == "AnimationConstraint" then
			if not inst.IsKinematic then
				Instance.recordDynamicAnimationConstraint(inst)
				continue
			end
		end
		local p0, p1 = Physics.jointEndpoints(inst, linked)
		if p0 then linked[p0] = true end
		if p1 then linked[p1] = true end
		-- Ignore dangling endpoints, including parts stored outside this workspace.
		if get(inst,"Enabled",true) and p0 and p1 and p0 ~= p1 and index.isPart[p0] and index.isPart[p1] then
			table.insert(joints,{kind=kindOf(inst),inst=inst,p0=p0,p1=p1})
			jointed[p0], jointed[p1] = true, true
		end
	end
	for part, asm in index.partToAsm do
		-- An assembly with a fixed part counts as fixed; go back to each part's own flag.
		if index.order[part] then index.anchored[part] = if index.loose[part] then nil else true end
	end
	local before = index.jointed
	index.joints, index.linked, index.jointed = joints, linked, jointed
	local members = table.clone(index.loose)
	for part in jointed do
		members[part] = true
		evict(index,part)
		index.movingSet[part], index.shifted[part] = true, nil
	end
	for part in before do
		if not jointed[part] then self:_settle(index,part) end
	end
	index.assemblyParts = ranked(index,members)
	index.assemblies, index.partToAsm = self:_buildAssemblies(index.assemblyParts,joints)
	chooseRoots(index.assemblies,joints,index.vm and index.vm.clientToServer)
	index.jointOrder = self:_jointOrder(index)
	for part, asm in index.partToAsm do
		if asm.anchored then index.anchored[part] = true end
	end
end

function Physics:_finish(index)
	if index.rejoin then self:_rejoin(index) end
	-- New tables, so a caller part-way through the old ones is not disturbed.
	local moving, anchoredMoving, free = {}, {}, {}
	for part in index.movingSet do
		table.insert(moving,part)
		if index.anchored[part] then table.insert(anchoredMoving,part) else free[part] = true end
	end
	index.moving, index.anchoredMoving, index.free, index.parts = moving, anchoredMoving, ranked(index,free), nil
	index.movingBounds, index.anchoredBounds = {}, {}
end

function Physics:_build(ws)
	local isPart, constraints = {}, {}
	local index = {owner=self,vm=type(ws)=="table" and rawget(ws,"__ctx") and ws.__ctx.vm,pending={},pendingCount=0,checked=0,size=0,rejoin=true,
		order={},next={},prev={},isPart=isPart,constraints=constraints,kinds={Part=isPart,Mover={},Align={},Mechanical={},WeldConstraint={},Rigid={}},
		grid={},static={},movingSet={},shifted={},anchored={},loose={},linked={},jointed={},partToAsm={}}
	index.order[index] = 0
	local last = index
	for _, node in if type(ws) == "table" and ws._rawDescendants then ws:_rawDescendants() else ws:GetDescendants() do
		local kind = kindOf(node)
		if not kind then continue end
		index.size += 1
		index.order[node], index.next[last], index.prev[node] = index.size*RANK_GAP, node, last
		last = node
		self:_enter(index,node,kind)
	end
	self:_finish(index)
	return index
end

-- Apply only what was added, removed, re-anchored or re-jointed since the last query.
function Physics:_update(index,ws)
	local pending, seen, arrived = index.pending, {}, {}
	index.pending, index.pendingCount, index.checked = {}, 0, 0
	local inside = {[ws]=true}
	local function isInside(node)
		local known = inside[node]
		if known == nil then
			local parent = rawget(node,"__parent")
			known = parent ~= nil and isInside(parent)
			inside[node] = known
		end
		return known
	end
	for _, nodes in pending do
		for _, node in nodes do
			local kind = kindOf(node)
			-- A Humanoid decides whether joints may move anchored parts.
			if isHumanoid(node) or index.linked[node] then index.rejoin = true end
			if not kind or seen[node] or node == ws then continue end
			seen[node] = true
			if index.order[node] then
				leave(index,node,kind)
				index.size -= 1
			end
			if isInside(node) then table.insert(arrived,node) end
		end
	end
	for _, node in arrived do
		if not link(index,ws,node) then return false end
		index.size += 1
		self:_enter(index,node,kindOf(node))
	end
	-- Parts that moved once and stopped go back into the grid; the rest stay out of it.
	for part, last in index.shifted do
		local cf = part.__props.CFrame
		if rawequal(last,cf) then self:_settle(index,part) else index.shifted[part] = cf end
	end
	self:_finish(index)
	return true
end

function Physics:_index(ws)
	if type(ws) ~= "table" or rawget(ws,"__ctx") == nil then return self:_build(ws) end
	local index = rawget(ws,"__physicsIndex")
	if index and index.owner == self and index.pending then
		if index.pendingCount == 0 then return index end
		if self:_update(index,ws) then return index end
	end
	observe(ws)
	index = self:_build(ws)
	rawset(ws,"__physicsIndex",index)
	return index
end

-- The index with its joints current. Other pending changes wait for the next query, which a
-- client that never raycasts may not make.
function Physics:_jointIndex(ws)
	local index = rawget(ws,"__physicsIndex")
	if not index or index.owner ~= self or not index.pending then return self:_index(ws) end
	for i = index.checked+1, #index.pending do
		for _, node in index.pending[i] do
			local kind = kindOf(node)
			if kind == "WeldConstraint" or kind == "Rigid" or index.linked[node] or isHumanoid(node) then return self:_index(ws) end
		end
	end
	index.checked = #index.pending
	return index
end

function Physics:getJoints(workspace, part)
	local result = {}
	for _, edge in self:_jointIndex(workspace).adjacency[part] or {} do
		table.insert(result, edge.inst)
	end
	return result
end

function Physics:getAnimationEdges(workspace)
	return self:_jointIndex(workspace).animationEdges
end

function Physics:getConnectedParts(workspace, part, recursive)
	local index = self:_jointIndex(workspace)
	local result, seen = {}, {[part]=true}
	if recursive then
		local assembly = index.partToAsm[part]
		if assembly then
			for _, other in assembly.parts do
				if other ~= part then table.insert(result, other) end
			end
		end
	else
		for _, edge in index.adjacency[part] or {} do
			local other = if edge.p0 == part then edge.p1 else edge.p0
			if not seen[other] then
				seen[other] = true
				table.insert(result, other)
			end
		end
	end
	return result
end

function Physics:getAssembly(workspace: any, part: any)
	local assembly = self:_index(workspace).partToAsm[part]
	if assembly then return assembly.root, assembly.parts end
	return part, { part }
end

function Physics:getAssemblyRoot(workspace: any, part: any)
	local assembly = self:_index(workspace).partToAsm[part]
	return if assembly then assembly.root else part
end

local function limited(v, cap)
	if type(cap) == "number" then
		local speed = v.Magnitude
		if speed > cap and speed > EPS then return v * (math.max(cap, 0) / speed) end
	elseif cap then
		local bound = cap:Abs()
		return v:Max(-bound):Min(bound)
	end
	return v
end

local function referenceFrame(m)
	local space = enumName(m.RelativeTo)
	local att = if space == "Attachment0" then m.Attachment0 elseif space == "Attachment1" then m.Attachment1 else nil
	return att and attachmentWorldCFrame(att)
end

local function linearVelocity(m, v, scale)
	local cf = referenceFrame(m)
	if not cf and enumName(m.RelativeTo) == "Attachment1" then return v end
	local velocity = if cf then cf:VectorToObjectSpace(v) else v
	local mode = enumName(m.VelocityConstraintMode)
	local perAxis = m.ForceLimitsEnabled and enumName(m.ForceLimitMode) == "PerAxis"
	local delta
	if mode == "Line" then
		if m.LineDirection.Magnitude < EPS then return v end
		local axis = m.LineDirection.Unit
		delta = axis * (m.LineVelocity - velocity:Dot(axis))
	elseif mode == "Plane" then
		if m.PrimaryTangentAxis.Magnitude < EPS then return v end
		local x = m.PrimaryTangentAxis.Unit
		local y = m.SecondaryTangentAxis - x * x:Dot(m.SecondaryTangentAxis)
		if y.Magnitude < 1e-6 then return v end
		y = y.Unit
		local dx = m.PlaneVelocity.X - velocity:Dot(x)
		local dy = m.PlaneVelocity.Y - velocity:Dot(y)
		if perAxis then
			local cap = m.MaxPlanarAxesForce * scale
			dx = math.clamp(dx, -math.abs(cap.X), math.abs(cap.X))
			dy = math.clamp(dy, -math.abs(cap.Y), math.abs(cap.Y))
		end
		delta = x * dx + y * dy
	else
		delta = m.VectorVelocity - velocity
		if perAxis then delta = limited(delta, m.MaxAxesForce * scale) end
	end
	if m.ForceLimitsEnabled and (not perAxis or mode == "Line") then
		delta = limited(delta, m.MaxForce * scale)
	end
	return v + (if cf then cf:VectorToWorldSpace(delta) else delta)
end

-- Implicit spring update stays bounded for the legacy movers' high P and D.
local function spring(errorVector, velocity, m, mass, dt, limit)
	local k, damping = m.P or 0, m.D or 0
	local force = (errorVector * k - velocity * (damping + k * dt)) / (1 + dt * (damping + k * dt) / mass)
	return velocity + limited(force, limit) * (dt / mass)
end

local function assemblyMass(asm, axis, pivot)
	local mass = 0
	for _, part in asm.parts do
		if part == asm.root or not get(part, "Massless", false) then
			local m = get(part, "Mass", 1)
			if axis then
				local dir = part.CFrame:VectorToObjectSpace(axis)
				local size = part.Size
				local offset = (part.CFrame.Position - pivot):Cross(axis)
				m *= (size:Dot(size) - (dir * size):Dot(dir * size)) / 12 + offset:Dot(offset)
			end
			mass += m
		end
	end
	return math.max(1e-6, mass)
end

local function applyMovers(asm, controls, v, w, dt)
	if not controls then return v, w end
	local mass = assemblyMass(asm)
	for _, mover in controls do
		local m = mover.__props or mover
		local class = mover.ClassName
		if class == "VectorForce" or class == "BodyForce" then
			local cf = if class == "VectorForce" then referenceFrame(m) else nil
			local force = if cf then cf:VectorToWorldSpace(m.Force) else m.Force
			v += force * (dt / mass)
		elseif class == "LinearVelocity" then
			v = linearVelocity(m, v, dt / mass)
		elseif class == "BodyVelocity" then
			local gain = math.clamp((m.P or INF) * dt / mass, 0, 1)
			v += limited((m.Velocity - v) * gain, m.MaxForce * (dt / mass))
		elseif class == "BodyPosition" then
			v = spring(m.Position - mover.Parent.Position, v, m, mass, dt, m.MaxForce)
		elseif class == "BodyGyro" then
			local delta = m.CFrame.Rotation * mover.Parent.CFrame.Rotation:Inverse()
			local axis, angle = delta:ToAxisAngle()
			if angle > math.pi then angle -= 2 * math.pi end
			w = spring(if math.abs(angle) > EPS then axis * angle else Vector3.zero, w, m, mass, dt, m.MaxTorque)
		end
	end
	return v, w
end

local function mechanisms(index)
	if #index.mechanical == 0 then return nil end
	local driven, order = {}, {}
	for _, joint in index.mechanical do
		if not joint.Enabled then continue end
		local a, c0 = Instance.attachmentFrame(joint.Attachment0, true)
		local b, c1 = Instance.attachmentFrame(joint.Attachment1, true)
		local asm = index.partToAsm[b]
		if not index.isPart[a] or not asm or asm.anchored or asm == index.partToAsm[a] or driven[asm] then continue end
		local link = {joint=joint, a=a, b=b, c0=c0, c1=c1, asm=asm, parent=index.partToAsm[a],
			start=(a.CFrame * c0):ToObjectSpace(b.CFrame * c1)}
		driven[asm] = link
		table.insert(order, link)
	end
	return driven, order
end

local function actuate(link, frame, rate, dt)
	local joint, start, asm = link.joint, link.start, link.asm
	local hinge = joint.ClassName == "HingeConstraint"
	local pos = if hinge then math.atan2(start.UpVector.Z, start.UpVector.Y) else start.Position.X
	local mode = enumName(joint.ActuatorType)
	if mode == "Motor" or mode == "Servo" then
		local motor = mode == "Motor"
		local acceleration = if motor then joint.MotorMaxAcceleration else INF
		if hinge then
			local torque = if motor then joint.MotorMaxTorque else joint.ServoMaxTorque
			local inertia = assemblyMass(asm, frame.RightVector, link.b.CFrame:PointToWorldSpace(link.c1.Position))
			acceleration = math.min(acceleration, torque / inertia)
		else
			local force = if motor then joint.MotorMaxForce else joint.ServoMaxForce
			if force > 0 then acceleration = math.min(acceleration, force / assemblyMass(asm)) end
		end
		local goal
		if motor then
			goal = if hinge then joint.AngularVelocity else joint.Velocity
		else
			local diff = (if hinge then math.rad(joint.TargetAngle) else joint.TargetPosition) - pos
			local speed = if hinge then joint.AngularSpeed else joint.Speed
			local response = if hinge then joint.AngularResponsiveness else joint.LinearResponsiveness
			goal = diff * (1 - math.exp(-response * dt)) / dt
			if speed > 0 then goal = math.clamp(goal, -speed, speed) end
		end
		local change = math.max(0, acceleration) * dt
		rate += math.clamp(goal - rate, -change, change)
	end
	pos += rate * dt
	if joint.LimitsEnabled then
		local lo = if hinge then math.rad(joint.LowerAngle) else joint.LowerLimit
		local hi = if hinge then math.rad(joint.UpperAngle) else joint.UpperLimit
		if pos <= lo and rate < 0 or pos >= hi and rate > 0 then rate = 0 end
		pos = math.clamp(pos, lo, math.max(lo, hi))
	elseif hinge then
		pos = (pos + math.pi) % (2 * math.pi) - math.pi
	end
	if hinge then joint:_rawSet("CurrentAngle", math.deg(pos)) else joint:_rawSet("CurrentPosition", pos) end
	return pos, rate
end

local function socket(joint, frame, rotation, spin, baseSpin, dt)
	local speed = spin.Magnitude
	if speed > EPS then rotation = CFrame.fromAxisAngle(spin / speed, speed * dt) * rotation end
	if joint.LimitsEnabled then
		local from, to = rotation.RightVector, frame.RightVector
		local angle = math.acos(math.clamp(from:Dot(to), -1, 1))
		local limit = math.rad(math.clamp(joint.UpperAngle, 0, 180))
		if angle > limit then
			local cross = from:Cross(to)
			local inward = if cross.Magnitude > 1e-6 then cross.Unit else frame.UpVector
			rotation = CFrame.fromAxisAngle(inward, angle - limit) * rotation
			spin -= inward * math.min(0, (spin - baseSpin):Dot(inward))
		end
	end
	return rotation + frame.Position, spin
end

local function solveMechanism(link, driven, dt)
	if link.done or not link.v then return end
	link.done = true
	local parent = driven[link.parent]
	if parent then solveMechanism(parent, driven, dt) end
	local a, b, joint, asm = link.a, link.b, link.joint, link.asm
	local frame = a.CFrame * link.c0
	local axis, spin = frame.RightVector, a.AssemblyAngularVelocity
	local origin = if link.parent then link.parent.root else a
	local velocity = a.AssemblyLinearVelocity + spin:Cross(frame.Position - origin.CFrame.Position)
	local target
	if joint.ClassName == "BallSocketConstraint" then
		target, spin = socket(joint, frame, (b.CFrame * link.c1).Rotation, link.w, spin, dt)
	elseif joint.ClassName == "HingeConstraint" then
		local angle, rate = actuate(link, frame, (link.w - spin):Dot(axis), dt)
		target = frame * CFrame.Angles(angle, 0, 0)
		spin += axis * rate
	else
		local pos, rate = actuate(link, frame, (link.v - velocity):Dot(axis), dt)
		target = frame + axis * pos
		velocity += axis * rate + spin:Cross(axis * pos)
	end
	local partFrame = target * link.c1:Inverse()
	local delta = partFrame * b.CFrame:Inverse()
	local rootFrame = if b == asm.root then partFrame else delta * asm.root.CFrame
	velocity += spin:Cross(rootFrame.Position - target.Position)
	for _, part in asm.parts do
		part.CFrame = if part == b then partFrame else delta * part.CFrame
		part.AssemblyLinearVelocity = velocity
		part.AssemblyAngularVelocity = spin
	end
end

local function combine(a, b, key, fallback)
	if not a and not b then return fallback end
	if not a or not b then return (a or b)[key] or fallback end
	local wa, wb = a[key .. "Weight"] or 1, b[key .. "Weight"] or 1
	if wa + wb <= 0 then wa, wb = 1, 1 end
	return ((a[key] or fallback) * wa + (b[key] or fallback) * wb) / (wa + wb)
end

-- Sweep each moving box against the anchored box expanded by its projected
-- extents in obstacle space. This is conservative at rotated box corners.
function Physics:_sweep(asm, index, motion)
	local first, normal, moving, obstacle, correction = INF, nil, nil, nil, 0
	for _, p in asm.parts do
		if not get(p, "CanCollide", true) then continue end
		local cf, size = get(p,"CFrame"), get(p,"Size")
		local a,b = obbAabb(cf, size)
		local shift = nativeVector(motion.X,motion.Y,motion.Z)
		local c,d = a + shift, b + shift
		local lo = nativeVector(math.min(a.x,c.x), math.min(a.y,c.y), math.min(a.z,c.z))
		local hi = nativeVector(math.max(b.x,d.x), math.max(b.y,d.y), math.max(b.z,d.z))
		for _, other in candidates(index, lo, hi, true) do
			if not index.anchored[other] or not self:_near(other,lo,hi) or not get(other,"CanCollide",true) then continue end
			if not self:collisionGroupsAreCollidable(get(p,"CollisionGroup"),get(other,"CollisionGroup")) then continue end
			local frame = get(other, "CFrame")
			local rel = frame:ToObjectSpace(cf)
			local _, extents = obbAabb(rel.Rotation, size)
			local half = get(other, "Size") / 2 + extents
			local origin, direction = rel.Position, frame:VectorToObjectSpace(motion)
			local t, n = rayBoxLocal(origin, direction, half)
			local depth = 0
			if not t then
				-- Recover shallow penetration caused by rotation or float rounding.
				local gap = half - origin:Abs()
				local distance = math.min(gap.X, gap.Y, gap.Z)
				if distance < 0 or distance > math.max(0.05, size.Magnitude * 0.1) then continue end
				n = if distance == gap.Y then Vector3.yAxis * math.sign(origin.Y)
					elseif distance == gap.X then Vector3.xAxis * math.sign(origin.X)
					else Vector3.zAxis * math.sign(origin.Z)
				if direction:Dot(n) >= -EPS then continue end
				t, depth = 0, distance
			end
			if t < first then
				first, normal = t, frame:VectorToWorldSpace(n).Unit
				moving, obstacle, correction = p, other, depth
			end
		end
	end
	return first, normal, moving, obstacle, correction
end

function Physics:_advance(asm, index, v, dt)
	local remaining = dt
	-- Use residual time for sliding along the floor and a second wall hit.
	for _ = 1, 4 do
		if remaining <= EPS or v.Magnitude < EPS then break end
		local displacement = v * remaining
		local t, n, p, wall, depth = self:_sweep(asm, index, displacement)
		if not n then
			translateAssembly(asm, displacement)
			break
		end
		translateAssembly(asm, displacement * t + n * depth)
		local a,b = get(p,"CustomPhysicalProperties"), get(wall,"CustomPhysicalProperties")
		local bounce = math.clamp(combine(a,b,"Elasticity",0),0,1)
		local friction = math.max(0,combine(a,b,"Friction",0))
		local speed = math.max(0,-v:Dot(n))
		local tangent = v + n * speed
		local damp = if a or b then math.max(0, 1 - friction * (1 + bounce) * speed / math.max(tangent.Magnitude, EPS))
			else math.max(0, 1 - 8 * dt)
		v = tangent * damp + n * (speed * bounce)
		remaining *= 1 - t
	end
	return v
end

---------------------------------------------------------------------------
-- Humanoids
---------------------------------------------------------------------------

-- Distance from the root's centre to the ground: R15 HipHeight counts from the root's bottom,
-- R6 HipHeight is added to the leg length.
function Physics.standHeight(humanoid: any, root: any): number
	local leg = 0
	if enumName(humanoid.RigType) ~= "R15" then
		local part = humanoid.Parent:FindFirstChild("Left Leg") or humanoid.Parent:FindFirstChild("Right Leg")
		if part and isA(part, "BasePart") then leg = part.Size.Y end
	end
	return leg + root.Size.Y / 2 + humanoid.HipHeight
end

local function humanoidParams(model, root)
	return { FilterDescendantsInstances = { model }, RespectCanCollide = true, CollisionGroup = get(root, "CollisionGroup"),
		__auditGeometry = true } -- CanQuery does not matter for collisions
end

local function standing(asm, partToAsm)
	local model = asm.root:FindFirstAncestorWhichIsA("Model")
	local humanoid = model and model:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 or humanoid.PlatformStand or humanoid.Sit then return nil end
	local state = enumName(humanoid:GetState())
	if state == "Physics" or state == "Ragdoll" or state == "FallingDown" or state == "Dead" then return nil end
	local root = model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart
	if not root or partToAsm[root] ~= asm then return nil end
	return humanoid, root, model
end

-- A living humanoid is held at its standing height above whatever is under its root, so it
-- steps up anything lower than the root's centre.
function Physics:_stand(workspace, asm, partToAsm, v, before, dt)
	if v.Y > 0 then return v end
	local humanoid, root, model = standing(asm, partToAsm)
	if not humanoid then return v end
	local height = Physics.standHeight(humanoid, root)
	local position = root.CFrame.Position
	local from = math.max(before, position.Y)
	local params = humanoidParams(model, root)
	for _, p in asm.parts do
		if not isDescendantOrSelf(p, model) then table.insert(params.FilterDescendantsInstances, p) end
	end
	local ground = self:raycast(workspace, Vector3.new(position.X, from, position.Z), Vector3.new(0, position.Y - from - height, 0), params)
	if not ground then return v end
	translateAssembly(asm, Vector3.new(0, ground.Position.Y + height - position.Y, 0))
	return Vector3.new(v.X, 0, v.Z) * math.max(0, 1 - 8 * dt)
end

-- Collision shapes the simulator only knows as a bounding box.
local function shapeUnknown(part)
	if isA(part, "MeshPart") or isA(part, "PartOperation") then return enumName(get(part, "CollisionFidelity")) ~= "Box" end
	return isA(part, "CornerWedgePart") or enumName(get(part, "Shape")) == "CornerWedge"
end

-- What stops a humanoid walking by `motion`, or nil. Only a steep face of a fixed part of known shape
-- counts: Roblox pushes loose parts and other characters aside, and an uncertain case may pass.
function Physics:walkObstacle(workspace: any, humanoid: any, root: any, motion: any, isCharacter: (any) -> boolean): any?
	local index = self:_index(workspace)
	local params = humanoidParams(humanoid.Parent, root)
	local walkable = math.cos(math.rad(get(humanoid, "MaxSlopeAngle", 89)))
	for _ = 1, 16 do
		local hit = self:raycast(workspace, root.Position, motion, params)
		if not hit then return nil end
		local part = hit.Instance
		if index.anchored[part] and hit.Normal.Y < walkable and not shapeUnknown(part) and not isCharacter(part) then return hit end
		table.insert(params.FilterDescendantsInstances, part)
	end
	return nil
end

function Physics:step(workspace: any, dt: number)
	if dt <= 0 then return end
	if type(workspace) == "table" then Instance.stepHumanoids(rawget(workspace,"__ctx"), dt) end
	local index = self:_index(workspace)
	if not next(index.assemblies) then return end
	index.stepping = true
	self:_solveJoints(index)
	local aligned = {}
	self:_applyAligns(index.aligns, index.partToAsm, dt, aligned)
	if #index.aligns > 0 then self:_solveJoints(index) end
	local driven, order = mechanisms(index)

	-- Resolve attachments every step so retargeting a mover needs no rebuild.
	local controls = {}
	for _, mover in index.forces do
		local props = mover.__props or mover
		if props.Enabled == false then continue end
		local part = mover.Parent
		if mover.ClassName == "LinearVelocity" or mover.ClassName == "VectorForce" then
			part = Instance.attachmentFrame(props.Attachment0, false)
		end
		local asm = index.partToAsm[part]
		if asm then
			controls[asm] = controls[asm] or {}
			table.insert(controls[asm], mover)
		end
	end
	local gravity = get(workspace, "Gravity", DEFAULT_GRAVITY)
	local dv = Vector3.new(0, -(tonumber(gravity) or DEFAULT_GRAVITY) * dt, 0)
	local floor = get(workspace, "FallenPartsDestroyHeight", -500)
	local fallen = {}
	-- Traversal order, not hash order: contact and removal events must replay identically.
	-- A CFrame listener can change the topology meanwhile; finish the step on the assemblies it began with.
	local partToAsm = index.partToAsm
	for _, first in index.assemblyParts do
		local asm = partToAsm[first]
		if not asm or asm.root ~= first or asm.anchored then continue end
		if first.CFrame.Position.Y < floor then
			for _, p in asm.parts do table.insert(fallen, p) end
			continue
		end
		local link = driven and driven[asm]
		if aligned[asm] and not link then continue end
		local root = asm.root
		local v = get(root, "AssemblyLinearVelocity", Vector3.zero) + dv
		local w = get(root, "AssemblyAngularVelocity", Vector3.zero)
		v, w = applyMovers(asm, controls[asm], v, w, dt)
		if link then
			link.v, link.w = v, w
			continue
		end
		local speed = w.Magnitude
		if speed > 1e-5 then
			local pivot = root.CFrame.Position
			local delta = CFrame.new(pivot) * CFrame.fromAxisAngle(w / speed, speed * dt) * CFrame.new(-pivot)
			for _, p in asm.parts do set(p, "CFrame", delta * p.CFrame) end
			w *= math.exp(-0.15 * dt)
		end
		local before = root.CFrame.Position.Y
		v = self:_advance(asm, index, v, dt)
		v = self:_stand(workspace, asm, partToAsm, v, before, dt)
		for _, p in asm.parts do
			set(p, "AssemblyLinearVelocity", v)
			set(p, "AssemblyAngularVelocity", w)
		end
	end
	if order then
		for _, link in order do solveMechanism(link, driven, dt) end
	end
	index.stepping = nil
	for _, p in fallen do
		if p.Destroy then p:Destroy() end
	end
end

---------------------------------------------------------------------------
-- Touched / TouchEnded
---------------------------------------------------------------------------

local TOUCH_MARGIN = Vector3.one * 0.02
local SUBSTEP = 1 / 240 -- Roblox physics rate; fast parts are tested at each substep

local function shapesTouch(a, cfA, b)
	local sizeA, sizeB, cfB = a.__props.Size + TOUCH_MARGIN, b.__props.Size + TOUCH_MARGIN, b.__props.CFrame
	if enumName(a.__props.Shape) == "Ball" then
		return obbSphereOverlap(cfB, sizeB, cfA.Position, math.min(sizeA.X, sizeA.Y, sizeA.Z) / 2)
	elseif enumName(b.__props.Shape) == "Ball" then
		return obbSphereOverlap(cfA, sizeA, cfB.Position, math.min(sizeB.X, sizeB.Y, sizeB.Z) / 2)
	end
	return obbOverlap(cfA, sizeA, cfB, sizeB)
end

-- Fire contact events for parts with a Touched or TouchEnded listener. As in Roblox at least one
-- part must be free to move; player characters count, though the simulator anchors their parts.
function Physics:stepTouches(workspace: any, dt: number, characters: { [any]: boolean })
	local ctx = workspace.__ctx
	local listeners = ctx.touchParts
	if not listeners or #listeners == 0 or dt <= 0 then return end
	local index = self:_index(workspace)
	local listening = {}
	for i = #listeners, 1, -1 do
		local part = listeners[i]
		if part.__destroyed then table.remove(listeners, i) elseif index.order[part] then listening[part] = true end
	end
	local useGroups = get(workspace, "TouchesUseCollisionGroups", false)
	local function character(part)
		local node = part.Parent
		while node and node ~= workspace do
			if characters[node] then return node end
			node = node.Parent
		end
		return nil
	end
	local contacts, order = {}, {}
	local function consider(a, cfA, b)
		if a == b then return end
		local first, second = a, b
		if index.order[a] > index.order[b] then first, second = b, a end
		if contacts[first] and contacts[first][second] then return end
		if a.__props.CanTouch == false or b.__props.CanTouch == false then return end
		local asm = index.partToAsm[a]
		if asm and asm == index.partToAsm[b] then return end
		local charA, charB = character(a), character(b)
		if charA and charA == charB then return end
		if index.anchored[a] and index.anchored[b] and not charA and not charB then return end
		if useGroups and not self:collisionGroupsAreCollidable(a.__props.CollisionGroup, b.__props.CollisionGroup) then return end
		if not shapesTouch(a, cfA, b) then return end
		contacts[first] = contacts[first] or {}
		contacts[first][second] = true
		table.insert(order, { first, second })
	end
	local function near(part, cf, onlyListeners)
		local lo, hi = obbAabb(cf, part.__props.Size + TOUCH_MARGIN)
		for _, other in candidates(index, lo, hi) do
			if (not onlyListeners or listening[other]) and self:_near(other, lo, hi) then consider(part, cf, other) end
		end
	end
	for _, part in listeners do
		if listening[part] then near(part, part.__props.CFrame) end
	end
	for _, part in index.free do
		local props = part.__props
		local v = props.AssemblyLinearVelocity
		if v.Magnitude * SUBSTEP * 2 < math.min(props.Size.X, props.Size.Y, props.Size.Z) and dt <= 1 / 30 then continue end
		local samples = math.min(32, math.round(dt / SUBSTEP))
		for i = 1, samples - 1 do near(part, props.CFrame - v * (dt * i / samples), not listening[part]) end
	end
	local previous = ctx.touchContacts or {}
	local old = {}
	ctx.touchContacts = order
	for _, pair in previous do
		old[pair[1]] = old[pair[1]] or {}
		old[pair[1]][pair[2]] = true
	end
	local function notify(pair, event)
		for i = 1, 2 do
			local part, other = pair[i], pair[3 - i]
			local signal = part.__signals[event]
			if signal and not part.__destroyed and not other.__destroyed then signal:Fire(other) end
		end
	end
	for _, pair in order do
		if not (old[pair[1]] and old[pair[1]][pair[2]]) then notify(pair, "Touched") end
	end
	for _, pair in previous do
		if not (contacts[pair[1]] and contacts[pair[1]][pair[2]]) then notify(pair, "TouchEnded") end
	end
end

return Physics
