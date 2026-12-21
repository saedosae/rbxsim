local roblox = require("@lune/roblox")
local datetime = require("@lune/datetime")
local D = {}
-- Lune's locked userdata metamethods reject a scalar left operand. Keep
-- vector arithmetic in Luau and cross into native math only at the boundary.
local function vectorClass(dim)
	local three = dim == 3
	local class = {__type = "Vector"..dim}
	local function new(x, y, z)
		return table.freeze(setmetatable({X=x or 0, Y=y or 0, Z=if three then z or 0 else nil}, class))
	end
	class.new = new
	class.zero, class.one = new(), new(1,1,1)
	class.xAxis, class.yAxis = new(1), new(0,1)
	if three then class.zAxis = new(0,0,1) end
	function class.__index(a, k)
		if k == "x" then return a.X end
		if k == "y" then return a.Y end
		if k == "z" and three then return a.Z end
		if k == "Magnitude" or k == "magnitude" then return math.sqrt(a:Dot(a)) end
		if k == "Unit" or k == "unit" then return a / a.Magnitude end
		return class[k]
	end
	function class.__add(a,b) return new(a.X+b.X,a.Y+b.Y,three and a.Z+b.Z) end
	function class.__sub(a,b) return new(a.X-b.X,a.Y-b.Y,three and a.Z-b.Z) end
	function class.__unm(a) return new(-a.X,-a.Y,three and -a.Z) end
	local function binary(op)
		return function(a,b)
			if type(a) == "number" then return new(op(a,b.X),op(a,b.Y),three and op(a,b.Z)) end
			if type(b) == "number" then return new(op(a.X,b),op(a.Y,b),three and op(a.Z,b)) end
			return new(op(a.X,b.X),op(a.Y,b.Y),three and op(a.Z,b.Z))
		end
	end
	class.__mul = binary(function(x,y) return x*y end)
	class.__div = binary(function(x,y) return x/y end)
	class.__idiv = binary(function(x,y) return x//y end)
	function class.__eq(a,b) return a.X == b.X and a.Y == b.Y and (not three or a.Z == b.Z) end
	function class.__tostring(a) return a.X..", "..a.Y..(if three then ", "..a.Z else "") end
	function class:Dot(b) return self.X*b.X+self.Y*b.Y+(if three then self.Z*b.Z else 0) end
	function class:Cross(b)
		local z = self.X*b.Y-self.Y*b.X
		if not three then return z end
		return new(self.Y*b.Z-self.Z*b.Y,self.Z*b.X-self.X*b.Z,z)
	end
	function class:Lerp(b,t) return self + (D.fromRoblox(b)-self)*t end
	function class:FuzzyEq(b,eps)
		eps = eps or 1e-5
		return math.abs(self.X-b.X)<=eps and math.abs(self.Y-b.Y)<=eps and (not three or math.abs(self.Z-b.Z)<=eps)
	end
	for name,op in {Min=math.min,Max=math.max} do
		local combine = binary(op)
		class[name] = function(a,...)
			for i=1,select("#",...) do a = combine(a,(select(i,...))) end
			return a
		end
	end
	for name,op in {Abs=math.abs,Floor=math.floor,Ceil=math.ceil,Sign=math.sign} do
		class[name] = function(a) return new(op(a.X),op(a.Y),three and op(a.Z)) end
	end
	function class:Angle(b,axis)
		local cross = self:Cross(b)
		if not three then return math.atan2(cross,self:Dot(b)) end
		local angle = math.atan2(cross.Magnitude,self:Dot(b))
		return if axis and cross:Dot(axis)<0 then -angle else angle
	end
	return class
end
local V, V2 = vectorClass(3), vectorClass(2)
D.Vector3, D.Vector2 = V, V2
function V.FromAxis(axis) return V[axis.Name:lower().."Axis"] end
local normals = {Left=-V.xAxis,Right=V.xAxis,Top=V.yAxis,Bottom=-V.yAxis,Front=-V.zAxis,Back=V.zAxis}
function V.FromNormalId(id) return normals[id.Name] end
for name,op in {MaxAxis=math.max,MinAxis=math.min} do
	V[name] = function(a)
		local value = op(a.X,a.Y,a.Z)
		local axis = roblox.Enum.Axis
		return if a.X==value then axis.X elseif a.Y==value then axis.Y else axis.Z
	end
end

local native = roblox.CFrame
local CFrame, Ray, Region3, Rect = {__type="CFrame"}, {__type="Ray"}, {__type="Region3"}, {__type="Rect"}
D.CFrame, D.Ray, D.Region3, D.Rect = CFrame, Ray, Region3, Rect
local wrappers = {CFrame=CFrame,Ray=Ray,Region3=Region3,Rect=Rect}
local function wrapped(class,raw)
	return table.freeze(setmetatable({__raw=raw},class))
end
function D.fromRoblox(value)
	if type(value) ~= "userdata" then return value end
	local kind = typeof(value)
	if kind == "Vector3" then return V.new(value.X,value.Y,value.Z) end
	if kind == "Vector2" then return V2.new(value.X,value.Y) end
	local class = wrappers[kind]
	if class then return wrapped(class,value) end
	return value
end
function D.toRoblox(value)
	if type(value) ~= "table" then return value end
	local mt = getmetatable(value)
	if mt == V then return roblox.Vector3.new(value.X,value.Y,value.Z) end
	if mt == V2 then return roblox.Vector2.new(value.X,value.Y) end
	if mt == CFrame or mt == Ray or mt == Region3 or mt == Rect then return value.__raw end
	return value
end
local raw = D.toRoblox
local function args(...)
	local values = table.pack(...)
	for i=1,values.n do values[i] = raw(values[i]) end
	return table.unpack(values,1,values.n)
end
local aliases = {p="Position",x="X",y="Y",z="Z"}
for name,class in wrappers do
	class.new = function(...) return wrapped(class,roblox[name].new(args(...))) end
	function class.__index(self,key)
		if class[key] then return class[key] end
		return D.fromRoblox(self.__raw[aliases[key] or key])
	end
	function class.__eq(a,b) return a.__raw == b.__raw end
	function class.__tostring(a) return tostring(a.__raw) end
end
for class,methods in {
	[Ray]={"ClosestPoint","Distance"}, [Region3]={"ExpandToGrid"},
	[CFrame]={"Inverse","Lerp","Orthonormalize"},
} do
	for _,key in methods do
		class[key] = function(a,...) return D.fromRoblox(a.__raw[key](a.__raw,args(...))) end
	end
end
for _,key in {"ToWorldSpace","ToObjectSpace","PointToWorldSpace","PointToObjectSpace","VectorToWorldSpace","VectorToObjectSpace"} do
	CFrame[key] = function(a,...)
		local values = table.pack(...)
		for i=1,values.n do values[i] = D.fromRoblox(a.__raw[key](a.__raw,raw(values[i]))) end
		return table.unpack(values,1,values.n)
	end
end
for _,key in {"ToEulerAnglesXYZ","ToEulerAnglesYXZ","ToOrientation","GetComponents"} do
	CFrame[key] = function(a) return a.__raw[key](a.__raw) end
end
CFrame.components = CFrame.GetComponents
function CFrame:ToAxisAngle()
	local axis,angle = self.__raw:ToAxisAngle()
	return D.fromRoblox(axis),angle
end
function CFrame.__add(a,b) return wrapped(CFrame,a.__raw+raw(b)) end
function CFrame.__sub(a,b) return wrapped(CFrame,a.__raw-raw(b)) end
function CFrame.__mul(a,b) return D.fromRoblox(a.__raw*raw(b)) end
CFrame.identity = wrapped(CFrame,native.identity)
for _,key in {"Angles","fromOrientation","fromEulerAnglesXYZ","fromEulerAnglesYXZ","fromAxisAngle","fromMatrix"} do
	CFrame[key] = function(...) return wrapped(CFrame,native[key](args(...))) end
end
function CFrame.fromEulerAngles(x,y,z,order)
	if not order or order.Name=="XYZ" then return CFrame.Angles(x,y,z) end
	local angles = {X=native.Angles(x,0,0),Y=native.Angles(0,y,0),Z=native.Angles(0,0,z)}
	local result = native.identity
	for axis in order.Name:gmatch(".") do result *= angles[axis] end
	return wrapped(CFrame,result)
end
function CFrame.lookAt(at,target,up)
	at,target,up = D.fromRoblox(at),D.fromRoblox(target),D.fromRoblox(up)
	local diff = target - at
	if diff.Magnitude < 1e-6 then return CFrame.new(at) end
	local look, upVec = diff.Unit, up or V.yAxis
	if upVec.Magnitude < 1e-6 or math.abs(look:Dot(upVec.Unit)) > 0.999 then
		upVec = if math.abs(look.Z) < 0.9 then V.zAxis else V.xAxis
	end
	local right = look:Cross(upVec).Unit
	return CFrame.fromMatrix(at,right,right:Cross(look).Unit,-look)
end
function CFrame.lookAlong(at,dir,up) return CFrame.lookAt(at,D.fromRoblox(at)+D.fromRoblox(dir),up) end
function CFrame.new(...)
	if select("#",...)==2 and D.typeof((...))=="Vector3" and D.typeof(select(2,...))=="Vector3" then
		return CFrame.lookAt(...)
	end
	return wrapped(CFrame,native.new(args(...)))
end

local function lookup(obj, key) return obj[key] end
local function enumProxy(name)
	local ok, real = pcall(lookup, roblox.Enum, name)
	if not ok then real = nil end
	local extras = {}
	local proxy = {}
	function proxy:GetEnumItems()
		local items = if real then real:GetEnumItems() else {}
		for _, item in extras do table.insert(items, item) end
		return items
	end
	return setmetatable(proxy, {
		__type = "Enum",
		__tostring = function() return "Enum." .. name end,
		__index = function(self, key)
			local found, value = pcall(lookup, real, key)
			if not found or value == nil then
				local id = 0
				for i = 1, #key do id = (id * 131 + string.byte(key, i)) % 2147483647 end
				value = setmetatable({Name = key, Value = id, EnumType = self}, {
					__type = "EnumItem", __tostring = function() return "Enum." .. name .. "." .. key end,
				})
				table.insert(extras, value)
			end
			rawset(self, key, value)
			return value
		end,
	})
end

-- Enum userdata throws on missing items, so intercept both levels of indexing.
local Enum = setmetatable({
	GetEnums = function() return roblox.Enum:GetEnums() end,
}, {__type = "Enums", __index = function(self, name)
	local proxy = enumProxy(name)
	rawset(self, name, proxy)
	return proxy
end})
D.Enum = Enum

local Content = {__type = "Content"}
local function content(source, uri, object)
	return table.freeze(setmetatable({SourceType=source, Uri=uri, Object=object}, Content))
end
Content.none = content(Enum.ContentSourceType.None)
function Content.fromUri(uri)
	assert(type(uri)=="string", "Content.fromUri expects a string")
	return content(Enum.ContentSourceType.Uri, uri)
end
function Content.fromAssetId(id)
	assert(type(id)=="number" and id>=0 and id%1==0, "Content.fromAssetId expects an asset ID")
	return Content.fromUri("rbxassetid://"..tostring(id))
end
function Content.fromObject(obj)
	assert(type(obj)=="table" or type(obj)=="userdata", "Content.fromObject expects an object")
	return content(Enum.ContentSourceType.Object, nil, obj)
end
function Content.__tostring(c)
	if c.Uri then return c.Uri end
	if c.Object then
		local kind = if type(c.Object) == "table" and type(c.Object.ClassName) == "string" then c.Object.ClassName else "Object"
		return "rbxsim://object/" .. kind
	end
	return ""
end
function Content.__eq(a,b)
	return a.SourceType==b.SourceType and a.Uri==b.Uri and a.Object==b.Object
end
D.Content = table.freeze(Content)

local function datatype(name)
	local class = {__type = name}
	class.__index = class
	D[name] = class
	return class
end

local TweenInfo = datatype("TweenInfo")
function TweenInfo.new(time, style, direction, repeats, reverses, delay)
	return setmetatable({Time = time or 1, EasingStyle = style or Enum.EasingStyle.Quad,
		EasingDirection = direction or Enum.EasingDirection.Out, RepeatCount = repeats or 0,
		Reverses = reverses or false, DelayTime = delay or 0}, TweenInfo)
end

for _, name in {"RaycastParams", "OverlapParams"} do
	local class = datatype(name)
	function class.new()
		local params = setmetatable({FilterDescendantsInstances = {}, FilterType = Enum.RaycastFilterType.Exclude,
			RespectCanCollide = false, CollisionGroup = "Default", BruteForceAllSlow = false}, class)
		if name == "OverlapParams" then params.MaxParts = 0 else params.IgnoreWater = false end
		return params
	end
	function class:AddToFilter(items)
		if type(items) ~= "table" or rawget(items, "__rbxType") then items = {items} end
		for _, item in items do table.insert(self.FilterDescendantsInstances, item) end
	end
end

local Random = datatype("Random")
function Random.new(seed)
	return setmetatable({state = math.floor(seed or math.random() * 2^32) % 2^32}, Random)
end
function Random:NextNumber(lo, hi)
	self.state = (1664525 * self.state + 1013904223) % 2^32
	lo, hi = lo or 0, hi or 1
	return lo + (hi - lo) * (self.state / 2^32)
end
function Random:NextInteger(lo, hi)
	assert(lo <= hi, "empty integer range")
	return math.floor(self:NextNumber(math.ceil(lo), math.floor(hi) + 1))
end
function Random:NextUnitVector()
	local z, angle = self:NextNumber(-1, 1), self:NextNumber(0, 2 * math.pi)
	local r = math.sqrt(1 - z*z)
	return V.new(r*math.cos(angle), r*math.sin(angle), z)
end
function Random:Clone() return Random.new(self.state) end
function Random:Shuffle(items)
	for i = #items, 2, -1 do
		local j = self:NextInteger(1, i)
		items[i], items[j] = items[j], items[i]
	end
end

local DateTime = datatype("DateTime")
local function wrap(date)
	return setmetatable({date = date, UnixTimestamp = date.unixTimestamp,
		UnixTimestampMillis = date.unixTimestampMillis}, DateTime)
end
function DateTime.now() return wrap(datetime.now()) end
function DateTime.fromUnixTimestampMillis(ms)
	-- Avoid rounding a large Unix timestamp down by a millisecond in the native float conversion.
	ms = math.floor(ms)
	local whole = datetime.fromUnixTimestamp(math.floor(ms / 1000))
	local t = table.clone(whole:toUniversalTime())
	t.millisecond = ms % 1000
	return wrap(datetime.fromUniversalTime(t))
end
function DateTime.fromUnixTimestamp(sec) return DateTime.fromUnixTimestampMillis(math.round(sec * 1000)) end
function DateTime.fromIsoDate(str)
	local ok, date = pcall(datetime.fromIsoDate, str)
	return if ok and date then wrap(date) else nil
end
local formats = {YYYY="%Y", YY="%y", MMMM="%B", MMM="%b", MM="%m", DD="%d", dddd="%A",
	ddd="%a", HH="%H", hh="%I", mm="%M", ss="%S", SSS="%3f", A="%p", L="%m/%d/%Y", LT="%H:%M", LTS="%H:%M:%S"}
for _, zone in {"LocalTime", "UniversalTime"} do
	DateTime["from"..zone] = function(y, m, d, h, min, s, ms)
		return wrap(datetime["from"..zone]({year=y, month=m or 1, day=d or 1, hour=h or 0,
			minute=min or 0, second=s or 0, millisecond=ms or 0}))
	end
	DateTime["To"..zone] = function(self)
		local t = self.date["to"..zone](self.date)
		return {Year=t.year, Month=t.month, Day=t.day, Hour=t.hour, Minute=t.minute,
			Second=t.second, Millisecond=t.millisecond}
	end
	DateTime["Format"..zone] = function(self, fmt, locale)
		local pattern = string.gsub(fmt, "%a+", formats)
		return self.date["format"..zone](self.date, pattern, locale or "en-us")
	end
end
function DateTime:ToIsoDate() return (self.date:toIsoDate():gsub("%+00:00$", "Z")) end

function D.typeof(value)
	if type(value) == "table" then
		local mt = getmetatable(value)
		local tag = rawget(value, "__rbxType") or (type(mt) == "table" and rawget(mt, "__type"))
		if tag then return tag end
	end
	return typeof(value)
end

-- Lune's scalar overload ignores the second endpoint. Keep native sequence values.
for _, name in {"NumberSequence", "ColorSequence"} do
	local sequence, point = roblox[name], roblox[name.."Keypoint"]
	D[name] = table.freeze({new = function(a, b)
		if b == nil then return sequence.new(a) end
		return sequence.new({point.new(0, a), point.new(1, b)})
	end})
end

function D.buildEnvDatatypes(scheduler, customTypes)
	local env = {}
	for _, name in {"Vector3","Vector2","Vector3int16","Vector2int16","CFrame","UDim","UDim2","Color3",
		"BrickColor","Rect","Region3","Region3int16","Ray","Faces","Axes","PhysicalProperties","NumberRange",
		"NumberSequence","NumberSequenceKeypoint","ColorSequence","ColorSequenceKeypoint","Font","Enum",
		"TweenInfo","RaycastParams","OverlapParams","Random","DateTime","Content"} do
		env[name] = D[name] or roblox[name]
	end
	-- Accept the sim Vector3, a Lune Vector3 and a native Luau vector alike.
	local function xyz(v)
		if type(v) == "number" then return v, v, v end
		return v.X or v.x or 0, v.Y or v.y or 0, v.Z or v.z or 0
	end
	local function map1(op)
		return function(v)
			local x, y, z = xyz(v)
			return V.new(op(x), op(y), op(z))
		end
	end
	local function fold(op)
		return function(first, ...)
			local x, y, z = xyz(first)
			for i = 1, select("#", ...) do
				local bx, by, bz = xyz((select(i, ...)))
				x, y, z = op(x, bx), op(y, by), op(z, bz)
			end
			return V.new(x, y, z)
		end
	end
	local function dot(a, b)
		local ax, ay, az = xyz(a)
		local bx, by, bz = xyz(b)
		return ax*bx + ay*by + az*bz
	end
	local function cross(a, b)
		local ax, ay, az = xyz(a)
		local bx, by, bz = xyz(b)
		return V.new(ay*bz - az*by, az*bx - ax*bz, ax*by - ay*bx)
	end
	env.vector = table.freeze({
		create = function(x, y, z) return V.new(x or 0, y or 0, z or 0) end,
		zero = V.zero,
		one = V.one,
		magnitude = function(v) return math.sqrt(dot(v, v)) end,
		normalize = function(v)
			local x, y, z = xyz(v)
			local m = math.sqrt(x*x + y*y + z*z)
			return V.new(x/m, y/m, z/m)
		end,
		dot = dot,
		cross = cross,
		abs = map1(math.abs),
		floor = map1(math.floor),
		ceil = map1(math.ceil),
		sign = map1(math.sign),
		clamp = function(v, lo, hi)
			local x, y, z = xyz(v)
			local lx, ly, lz = xyz(lo)
			local hx, hy, hz = xyz(hi)
			return V.new(math.clamp(x, lx, hx), math.clamp(y, ly, hy), math.clamp(z, lz, hz))
		end,
		min = fold(math.min),
		max = fold(math.max),
		lerp = function(a, b, t)
			local ax, ay, az = xyz(a)
			local bx, by, bz = xyz(b)
			return V.new(ax + (bx-ax)*t, ay + (by-ay)*t, az + (bz-az)*t)
		end,
		angle = function(a, b, axis)
			if dot(a, a) == 0 or dot(b, b) == 0 then return 0 end
			local c = cross(a, b)
			local ang = math.atan2(c.Magnitude, dot(a, b))
			if axis and dot(c, axis) < 0 then return -ang end
			return ang
		end,
	})
	env.typeof = function(value)
		return (customTypes and customTypes[value]) or D.typeof(value)
	end
	env.time = function() return scheduler:clock() end
	env.tick = function() return scheduler:unixNow() end
	env.os = table.clone(os)
	env.os.clock = env.time
	-- Virtual epoch: wall-clock APIs advance with simulated time, not real time.
	if scheduler and scheduler.epoch then
		env.os.time = function(t)
			if t ~= nil then return os.time(t) end
			return math.floor(scheduler:unixNow())
		end
		local SimDateTime = table.clone(D.DateTime)
		SimDateTime.now = function()
			return D.DateTime.fromUnixTimestampMillis(math.floor(scheduler:unixNow() * 1000))
		end
		env.DateTime = table.freeze(SimDateTime)
	end
	local task = scheduler:makeTaskLib("legacy")
	env.wait, env.delay, env.spawn = task.wait, task.delay, task.spawn
	return env
end

return D
