--!native
local roblox = require("@lune/roblox")
local datetime = require("@lune/datetime")
local Api = require("./ApiSnapshot")
local Fonts = require("./Fonts")
local D = {}
-- Roblox stores Vector3 as three 32-bit floats compared by value, so equal vectors are the
-- same table key. Interning on Luau's native vector gives both; weak values keep it bounded.
local vectors = setmetatable({}, {__mode="v"})
local nativeVector = vector.create
local fresh
-- Lune's locked userdata metamethods reject a scalar left operand. Keep
-- vector arithmetic in Luau and cross into native math only at the boundary.
local function vectorClass(dim)
	local three = dim == 3
	local class = {__type = "Vector"..dim}
	local new
	if three then
		function fresh(key: vector)
			-- "+ 0" folds -0 into 0: both hash alike, so results must not depend on which came first.
			local made = table.freeze(setmetatable({X=key.x+0, Y=key.y+0, Z=key.z+0}, class))
			if key == key then vectors[key] = made end -- NaN cannot be a key
			return made
		end
		function new(x, y, z)
			local key: vector = nativeVector(x or 0, y or 0, z or 0)
			return vectors[key] or fresh(key)
		end
	else
		function new(x, y)
			return table.freeze(setmetatable({X=x or 0, Y=y or 0}, class))
		end
	end
	class.new = new
	class.zero, class.one = new(), new(1,1,1)
	class.xAxis, class.yAxis = new(1), new(0,1)
	if three then class.zAxis = new(0,0,1) end
	local function size(a)
		local x,y = a.X,a.Y
		if not three then return math.sqrt(x*x+y*y) end
		local z = a.Z
		return math.sqrt(x*x+y*y+z*z)
	end
	function class.__index(a, k)
		if k == "x" then return a.X end
		if k == "y" then return a.Y end
		if k == "z" and three then return a.Z end
		if k == "Magnitude" or k == "magnitude" then return size(a) end
		if k == "Unit" or k == "unit" then
			local length = size(a)
			return new(a.X/length,a.Y/length,three and a.Z/length)
		end
		return class[k]
	end
	if three then
		function class.__add(a,b)
			local key: vector = nativeVector(a.X+b.X,a.Y+b.Y,a.Z+b.Z)
			return vectors[key] or fresh(key)
		end
		function class.__sub(a,b)
			local key: vector = nativeVector(a.X-b.X,a.Y-b.Y,a.Z-b.Z)
			return vectors[key] or fresh(key)
		end
	else
		function class.__add(a,b) return new(a.X+b.X,a.Y+b.Y) end
		function class.__sub(a,b) return new(a.X-b.X,a.Y-b.Y) end
	end
	function class.__unm(a) return new(-a.X,-a.Y,three and -a.Z) end
	local function binary(op,direct)
		return function(a,b)
			if direct == "mul" then
				if type(b) == "number" and getmetatable(a) == class then
					local key: vector = nativeVector(a.X*b,a.Y*b,a.Z*b)
					return vectors[key] or fresh(key)
				elseif type(a) == "number" and getmetatable(b) == class then
					local key: vector = nativeVector(a*b.X,a*b.Y,a*b.Z)
					return vectors[key] or fresh(key)
				end
			elseif direct == "div" and type(b) == "number" and getmetatable(a) == class then
				local key: vector = nativeVector(a.X/b,a.Y/b,a.Z/b)
				return vectors[key] or fresh(key)
			end
			if type(a) == "number" then return new(op(a,b.X),op(a,b.Y),three and op(a,b.Z)) end
			if type(b) == "number" then return new(op(a.X,b),op(a.Y,b),three and op(a.Z,b)) end
			return new(op(a.X,b.X),op(a.Y,b.Y),three and op(a.Z,b.Z))
		end
	end
	class.__mul = binary(function(x,y) return x*y end,three and "mul")
	class.__div = binary(function(x,y) return x/y end,three and "div")
	class.__idiv = binary(function(x,y) return x//y end)
	function class.__eq(a,b) return a.X == b.X and a.Y == b.Y and (not three or a.Z == b.Z) end
	function class.__tostring(a) return a.X..", "..a.Y..(if three then ", "..a.Z else "") end
	function class:Dot(b) return self.X*b.X+self.Y*b.Y+(if three then self.Z*b.Z else 0) end
	function class:Cross(b)
		local z = self.X*b.Y-self.Y*b.X
		if not three then return z end
		return new(self.Y*b.Z-self.Z*b.Y,self.Z*b.X-self.X*b.Z,z)
	end
	function class:Lerp(b,t)
		if three and type(t) == "number" and getmetatable(self) == class and getmetatable(b) == class then
			local x,y,z = self.X,self.Y,self.Z
			local span: vector = nativeVector(b.X-x,b.Y-y,b.Z-z)
			local step: vector = nativeVector(span.x*t,span.y*t,span.z*t)
			local key: vector = nativeVector(x+step.x,y+step.y,z+step.z)
			return vectors[key] or fresh(key)
		end
		return self + (D.fromRoblox(b)-self)*t
	end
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
function V.fromNormalId(id) return normals[id.Name] end
V.fromAxis = V.FromAxis
function V.FromNormalId(id) return normals[id.Name] end
for name,op in {MaxAxis=math.max,MinAxis=math.min} do
	V[name] = function(a)
		local value = op(a.X,a.Y,a.Z)
		local axis = D.Enum.Axis
		return if a.X==value then axis.X elseif a.Y==value then axis.Y else axis.Z
	end
end

local native = roblox.CFrame
local CFrame, Ray, Region3, Rect = {__type="CFrame"}, {__type="Ray"}, {__type="Region3"}, {__type="Rect"}
D.CFrame, D.Ray, D.Region3, D.Rect = CFrame, Ray, Region3, Rect
local wrappers = {Ray=Ray,Region3=Region3,Rect=Rect}
local function wrapped(class,raw)
	return table.freeze(setmetatable({__raw=raw},class))
end
local zero: vector, one: vector = vector.zero, vector.one
local infinite: vector, odd: vector, even: vector = one/0, nativeVector(-1,1,-1), nativeVector(1,-1,1)
local xAxis: vector, yAxis: vector, zAxis: vector = nativeVector(1,0,0), nativeVector(0,1,0), nativeVector(0,0,1)
local function affine(x: vector,y: vector,z: vector,p: vector)
	local sum: vector = x+y+z+p
	local total = sum.x+sum.y+sum.z
	if total-total == 0 then return table.freeze(setmetatable({__x=x,__y=y,__z=z,__p=p},CFrame)) end
	return table.freeze(setmetatable({__x=x,__y=y,__z=z,__p=p,__w=zero,__k=1},CFrame))
end
local function matrix(x: vector,y: vector,z: vector,p: vector,w: vector,k: number)
	if k == 1 and w == zero and one/w == infinite then return affine(x,y,z,p) end
	return table.freeze(setmetatable({__x=x,__y=y,__z=z,__p=p,__w=w,__k=k},CFrame))
end
local function product(ax: vector,ay: vector,az: vector,ap: vector,aw: vector,ak: number,bx: vector,by: vector,bz: vector,bp: vector,bw: vector,bk: number)
	local k: vector = nativeVector(bk,0,0)*ak+(nativeVector(bp.z,0,0)*aw.z+(nativeVector(bp.y,0,0)*aw.y+nativeVector(bp.x,0,0)*aw.x))
	return matrix(
		bw.x*ap+(bx.z*az+(bx.y*ay+bx.x*ax)),
		bw.y*ap+(by.z*az+(by.y*ay+by.x*ax)),
		bw.z*ap+(bz.z*az+(bz.y*ay+bz.x*ax)),
		bk*ap+(bp.z*az+(bp.y*ay+bp.x*ax)),
		bw*ak+(nativeVector(bx.z,by.z,bz.z)*aw.z+(nativeVector(bx.y,by.y,bz.y)*aw.y+nativeVector(bx.x,by.x,bz.x)*aw.x)),
		k.x)
end
local function minors(a: vector,b: vector)
	return nativeVector(a.y,b.z,a.x)*nativeVector(b.z,a.x,b.y)-nativeVector(b.y,a.z,b.x)*nativeVector(a.z,b.x,a.y)
end
local function inverse(x: vector,y: vector,z: vector,p: vector,w: vector,k: number)
	local a: vector, b: vector, c: vector = k*z-w.z*p, k*y-w.y*p, w.z*y-w.y*z
	local d: vector, e: vector, f: vector = minors(z,p), minors(y,p), minors(y,z)
	local xs: vector, xt: vector = nativeVector(x.y,x.x,x.x), nativeVector(x.z,x.z,x.y)
	local at: vector, as: vector = nativeVector(a.z,a.z,a.y), nativeVector(a.y,a.x,a.x)
	local r: vector = even*(w.y*d+(at*nativeVector(y.y,y.x,y.x)-as*nativeVector(y.z,y.z,y.y)))
	local s: vector = odd*(w.x*d+(at*xs-as*xt))
	local t: vector = even*(w.x*e+(nativeVector(b.z,b.z,b.y)*xs-nativeVector(b.y,b.x,b.x)*xt))
	local u: vector = odd*(w.x*f+(nativeVector(c.z,c.z,c.y)*xs-nativeVector(c.y,c.x,c.x)*xt))
	local q: vector = odd*(nativeVector(d.z,d.z,e.z)*nativeVector(y.z,x.z,x.z)+(nativeVector(d.x,d.x,e.x)*nativeVector(y.x,x.x,x.x)-nativeVector(d.y,d.y,e.y)*nativeVector(y.y,x.y,x.y)))
	local n: vector = nativeVector(f.z,0,0)*x.z+(nativeVector(f.x,0,0)*x.x-nativeVector(f.y,0,0)*x.y)
	local m: vector, l: vector = r*x, nativeVector(q.x,0,0)*w.x
	local halves: vector = nativeVector(m.z+m.x,l.x+m.y,0)
	local determinant: vector = nativeVector(halves.x+halves.y,0,0)
	local scale: vector = nativeVector(1/determinant.x,0,0)
	local corner: vector = scale.x*n
	return nativeVector(r.x,s.x,t.x)*scale.x, nativeVector(r.y,s.y,t.y)*scale.x, nativeVector(r.z,s.z,t.z)*scale.x, scale.x*q, u*scale.x, corner.x
end
local readNative = native.identity.GetComponents
local function fromNative(source)
	local x,y,z,a,b,c,d,e,f,g,h,i = readNative(source)
	return affine(nativeVector(a,d,g),nativeVector(b,e,h),nativeVector(c,f,i),nativeVector(x,y,z))
end
local function toNative(cf)
	local x: vector, y: vector, z: vector, p: vector = cf.__x,cf.__y,cf.__z,cf.__p
	return native.new(p.x,p.y,p.z,x.x,y.x,z.x,x.y,y.y,z.y,x.z,y.z,z.z)
end
local function splat(n) return nativeVector(n,n,n) end
local s1: vector, s2: vector, s3: vector, s4: vector, s5: vector = splat(-2.3889859e-8), splat(2.7525562e-6), splat(-0.00019840874), splat(0.008333331), splat(-0.16666667)
local c1: vector, c2: vector, c3: vector, c4: vector = splat(-0.0012624911), splat(0.00667009), splat(-0.017088126), splat(0.03089188)
local c5: vector, c6: vector, c7: vector, c8: vector = splat(-0.050174303), splat(0.08897899), splat(-0.2145988), splat(1.5707963)
local function quaternion(x: vector,y: vector,z: vector)
	local sum: vector, dif: vector = nativeVector(x.y+y.x,x.z+z.x,y.z+z.y), nativeVector(y.z-z.y,z.x-x.z,x.y-y.x)
	local low = z.z <= 0
	local t: vector = if low then nativeVector(y.y-x.x,1-z.z,0) else nativeVector(y.y+x.x,1+z.z,0)
	local first = t.x <= 0
	local four: vector = nativeVector(if first then t.y-t.x else t.y+t.x,0,0)
	local root: vector = nativeVector(math.sqrt(four.x),0,0)
	local half = 0.5/root.x
	if low then
		if first then return nativeVector(four.x,sum.x,sum.y)*half, nativeVector(dif.x,0,0)*half end
		return nativeVector(sum.x,four.x,sum.z)*half, nativeVector(dif.y,0,0)*half
	end
	if first then return nativeVector(sum.y,sum.z,four.x)*half, nativeVector(dif.z,0,0)*half end
	return dif*half, four*half
end
local function dot4(a: vector,aw: vector,b: vector,bw: vector)
	local m: vector, w: vector = a*b, aw*bw
	local t: vector = nativeVector(m.x+m.z,m.y+w.x,0)
	local d: vector = nativeVector(t.x+t.y,0,0)
	return d.x
end
local function slerp(a,b,alpha)
	local q: vector, qw: vector = quaternion(a.__x,a.__y,a.__z)
	local e: vector, ew: vector = quaternion(b.__x,b.__y,b.__z)
	local s: vector = nativeVector(alpha,0,0)
	local t: vector = nativeVector(1-s.x,s.x,1)
	local dot = dot4(q,qw,e,ew)
	if dot < 0 then e,ew,dot = -e,-ew,-dot end
	if dot > 1-2^-23 then
		q,qw = q*t.x+e*t.y, qw*t.x+ew*t.y
		local length = math.sqrt(dot4(q,qw,q,qw))
		q,qw = q/length, qw/length
	else
		local d: vector, rest: vector = nativeVector(dot,0,0), nativeVector(1-dot,0,0)
		local theta: vector = (((((((c1*d+c2)*d+c3)*d+c4)*d+c5)*d+c6)*d+c7)*d+c8)*math.sqrt(rest.x)
		local v: vector = t*theta.x
		local v2: vector = v*v
		v *= ((((s1*v2+s2)*v2+s3)*v2+s4)*v2+s5)*v2+one
		q,qw = (q*v.x+e*v.y)/v.z, (qw*v.x+ew*v.y)/v.z
	end
	local q2: vector = q+q
	local x: vector, y: vector, z: vector, w: vector = q2*q.x, q2*q.y, q2*q.z, q2*qw.x
	local sum: vector = nativeVector(y.y+z.z,x.x+z.z,x.x+y.y)
	return affine(nativeVector(1-sum.x,x.y+w.z,x.z-w.y),nativeVector(x.y-w.z,1-sum.y,y.z+w.x),nativeVector(x.z+w.y,y.z-w.x,1-sum.z),a.__p*t.x+b.__p*t.y)
end
local enumItems = {}
function D.fromRoblox(value)
	if type(value) ~= "userdata" then return value end
	local kind = typeof(value)
	if kind == "Vector3" then return V.new(value.X,value.Y,value.Z) end
	if kind == "Vector2" then return V2.new(value.X,value.Y) end
	if kind == "CFrame" then return fromNative(value) end
	local class = wrappers[kind]
	if class then return wrapped(class,value) end
	-- Lune returns a fresh userdata per lookup; one identity makes EnumItems usable as table keys.
	if kind == "EnumItem" then
		local text = tostring(value)
		local item = enumItems[text]
		if not item then
			local enum, name = string.match(text, "^Enum%.([%w_]+)%.([%w_]+)$")
			item = if enum then D.Enum[enum][name] else value
			enumItems[text] = item
		end
		return item
	end
	return value
end
function D.toRoblox(value)
	if type(value) ~= "table" then return value end
	local mt = getmetatable(value)
	if mt == V then return roblox.Vector3.new(value.X,value.Y,value.Z) end
	if mt == V2 then return roblox.Vector2.new(value.X,value.Y) end
	if mt == CFrame then return toNative(value) end
	if mt == Ray or mt == Region3 or mt == Rect then return value.__raw end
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
	[CFrame]={"Orthonormalize"},
} do
	for _,key in methods do
		class[key] = function(a,...)
			local source = a.__raw
			return D.fromRoblox(source[key](source,args(...)))
		end
	end
end
CFrame.Lerp = function(a,...)
	local b,alpha = ...
	if type(alpha) == "number" and alpha >= 0 and alpha <= 1 and 1/alpha > 0 and getmetatable(a) == CFrame and getmetatable(b) == CFrame then
		local value = slerp(a,b,alpha)
		if not rawget(value,"__w") then return value end
	end
	local source = a.__raw
	return D.fromRoblox(source.Lerp(source,args(...)))
end
function CFrame.__iter(self) return next,{__raw=toNative(self)} end
function CFrame.__eq(a,b)
	local p,q
	if type(a) == "table" and type(b) == "table" then p,q = a.__p,b.__p end
	if not p or not q then return a.__raw == b.__raw end
	if p ~= q or a.__x ~= b.__x or a.__y ~= b.__y or a.__z ~= b.__z then return false end
	local v,w = rawget(a,"__w"),rawget(b,"__w")
	if not v and not w then return true end
	return (v or zero) == (w or zero) and (rawget(a,"__k") or 1) == (rawget(b,"__k") or 1)
end
function CFrame.__tostring(a) return tostring(a.__raw) end
CFrame.Inverse = function(a,...)
	if getmetatable(a) == CFrame then return matrix(inverse(a.__x,a.__y,a.__z,a.__p,rawget(a,"__w") or zero,rawget(a,"__k") or 1)) end
	return D.fromRoblox(a.__raw.Inverse(a.__raw,args(...)))
end
-- Hot paths read the columns instead of converting a native Vector3 per call.
local function vectorFrom(key: vector) return vectors[key] or fresh(key) end
local members = {
	Position=function(self) return vectorFrom(self.__p) end,
	RightVector=function(self) return vectorFrom(self.__x) end,
	UpVector=function(self) return vectorFrom(self.__y) end,
	LookVector=function(self)
		local z: vector = self.__z
		return vectorFrom(-z)
	end,
	ZVector=function(self) return vectorFrom(self.__z) end,
	X=function(self) return self.__p.x end,
	Y=function(self) return self.__p.y end,
	Z=function(self) return self.__p.z end,
	Rotation=function(self)
		local w = rawget(self,"__w")
		return if w then matrix(self.__x,self.__y,self.__z,zero,w,1) else affine(self.__x,self.__y,self.__z,zero)
	end,
	__raw=toNative,
}
members.p, members.XVector, members.YVector = members.Position, members.RightVector, members.UpVector
members.x, members.y, members.z = members.X, members.Y, members.Z
function CFrame.__index(self,key)
	if key == "Position" then
		local p: vector = self.__p
		return vectors[p] or fresh(p)
	end
	local member = CFrame[key]
	if member then return member end
	local read = members[key]
	if read then return read(self) end
	return D.fromRoblox(toNative(self)[key])
end
CFrame.GetComponents = function(a)
	if getmetatable(a) ~= CFrame then return a.__raw.GetComponents(a.__raw) end
	local x: vector, y: vector, z: vector, p: vector = a.__x,a.__y,a.__z,a.__p
	return p.x,p.y,p.z,x.x,y.x,z.x,x.y,y.y,z.y,x.z,y.z,z.z
end
local components = CFrame.GetComponents
local transforms = {
	PointToWorldSpace=function(v,x,y,z,a,b,c,d,e,f,g,h,i)
		local p,q,r = v.X,v.Y,v.Z
		return V.new(x+a*p+b*q+c*r, y+d*p+e*q+f*r, z+g*p+h*q+i*r)
	end,
	PointToObjectSpace=function(v,x,y,z,a,b,c,d,e,f,g,h,i)
		local p,q,r = v.X-x,v.Y-y,v.Z-z
		return V.new(a*p+d*q+g*r, b*p+e*q+h*r, c*p+f*q+i*r)
	end,
	VectorToWorldSpace=function(v,_,_,_,a,b,c,d,e,f,g,h,i)
		local p,q,r = v.X,v.Y,v.Z
		return V.new(a*p+b*q+c*r, d*p+e*q+f*r, g*p+h*q+i*r)
	end,
	VectorToObjectSpace=function(v,_,_,_,a,b,c,d,e,f,g,h,i)
		local p,q,r = v.X,v.Y,v.Z
		return V.new(a*p+d*q+g*r, b*p+e*q+h*r, c*p+f*q+i*r)
	end,
}
for key,transform in transforms do
	CFrame[key] = function(self,first,...)
		first = D.fromRoblox(first)
		local value = if getmetatable(self) == CFrame then transform(first,components(self)) else transform(first,self.__raw:GetComponents())
		if select("#",...) == 0 then return value end
		return value,CFrame[key](self,...)
	end
end
for _,key in {"ToWorldSpace","ToObjectSpace"} do
	CFrame[key] = function(a,...)
		local values = table.pack(...)
		for i=1,values.n do
			local b = D.fromRoblox(values[i])
			if getmetatable(a) == CFrame and getmetatable(b) == CFrame then
				local x,y,z,p,w,k = a.__x,a.__y,a.__z,a.__p,rawget(a,"__w") or zero,rawget(a,"__k") or 1
				if key == "ToObjectSpace" then x,y,z,p,w,k = inverse(x,y,z,p,w,k) end
				values[i] = product(x,y,z,p,w,k,b.__x,b.__y,b.__z,b.__p,rawget(b,"__w") or zero,rawget(b,"__k") or 1)
			else
				local source = a.__raw
				values[i] = D.fromRoblox(source[key](source,raw(values[i])))
			end
		end
		return table.unpack(values,1,values.n)
	end
end
for _,key in {"ToEulerAnglesXYZ","ToEulerAnglesYXZ","ToOrientation"} do
	CFrame[key] = function(a)
		local source = a.__raw
		return source[key](source)
	end
end
function CFrame:ToEulerAngles(order)
	local name = if order then order.Name else "XYZ"
	if name == "XYZ" then return self:ToEulerAnglesXYZ() end
	if name == "YXZ" then return self:ToEulerAnglesYXZ() end
	error("[rbxsim-gap] CFrame:ToEulerAngles supports RotationOrder XYZ and YXZ only, got "..name, 2)
end
function CFrame:FuzzyEq(other,eps)
	eps = eps or 1e-5
	local a,b = table.pack(self:GetComponents()),table.pack(other:GetComponents())
	for i=1,12 do if math.abs(a[i]-b[i])>eps then return false end end
	return true
end
function CFrame:AngleBetween(other)
	local _,angle = self:ToObjectSpace(other):ToAxisAngle()
	return math.abs(angle)
end
CFrame.components = CFrame.GetComponents
function CFrame:ToAxisAngle()
	local axis,angle = self.__raw:ToAxisAngle()
	return D.fromRoblox(axis),angle
end
function CFrame.__add(a,b)
	if getmetatable(a) == CFrame and (getmetatable(b) == V or typeof(b) == "Vector3") then
		local p: vector, w = a.__p,rawget(a,"__w")
		p = nativeVector(b.X,b.Y,b.Z)+p
		return if w then matrix(a.__x,a.__y,a.__z,p,w,a.__k+0) else affine(a.__x,a.__y,a.__z,p)
	end
	return fromNative(a.__raw+raw(b))
end
function CFrame.__sub(a,b)
	if getmetatable(a) == CFrame and (getmetatable(b) == V or typeof(b) == "Vector3") then
		local p: vector, w = a.__p,rawget(a,"__w")
		p -= nativeVector(b.X,b.Y,b.Z)
		return if w then matrix(a.__x,a.__y,a.__z,p,w,a.__k) else affine(a.__x,a.__y,a.__z,p)
	end
	return fromNative(a.__raw-raw(b))
end
function CFrame.__mul(a,b)
	local mt = getmetatable(b)
	if getmetatable(a) == CFrame then
		local ax: vector, ay: vector, az: vector, ap: vector = a.__x,a.__y,a.__z,a.__p
		if mt == CFrame then
			local bx: vector, by: vector, bz: vector, bp: vector = b.__x,b.__y,b.__z,b.__p
			local aw,bw = rawget(a,"__w"),rawget(b,"__w")
			if aw or bw then
				return product(ax,ay,az,ap,aw or zero,rawget(a,"__k") or 1,bx,by,bz,bp,bw or zero,rawget(b,"__k") or 1)
			end
			local w: vector = ap*0
			return affine(ax*bx.x+ay*bx.y+az*bx.z+w, ax*by.x+ay*by.y+az*by.z+w, ax*bz.x+ay*bz.y+az*bz.z+w, ax*bp.x+ay*bp.y+az*bp.z+ap)
		elseif mt == V then
			local p,q,r = b.X,b.Y,b.Z
			return V.new(ap.x+ax.x*p+ay.x*q+az.x*r, ap.y+ax.y*p+ay.y*q+az.y*r, ap.z+ax.z*p+ay.z*q+az.z*r)
		end
	end
	if type(b) == "userdata" then
		b = D.fromRoblox(b)
		mt = getmetatable(b)
		if getmetatable(a) == CFrame and (mt == CFrame or mt == V) then return a*b end
	end
	if mt == CFrame then return fromNative(a.__raw*b.__raw) end
	if mt == V then return transforms.PointToWorldSpace(b,a.__raw:GetComponents()) end
	error("invalid argument #2 (Vector3 expected, got "..typeof(b)..")",2)
end
CFrame.identity = affine(xAxis,yAxis,zAxis,zero)
for _,key in {"Angles","fromOrientation","fromEulerAnglesXYZ","fromEulerAnglesYXZ","fromAxisAngle","fromMatrix"} do
	local make = native[key]
	CFrame[key] = function(...)
		if select("#",...) == 3 then
			local a,b,c = ...
			if type(a) == "number" and type(b) == "number" and type(c) == "number" then return fromNative(make(a,b,c)) end
		elseif key == "fromMatrix" and select("#",...) == 4 then
			local p,x,y,z = ...
			if getmetatable(p) == V and getmetatable(x) == V and getmetatable(y) == V and getmetatable(z) == V then
				return affine(nativeVector(x.X,x.Y,x.Z),nativeVector(y.X,y.Y,y.Z),nativeVector(z.X,z.Y,z.Z),nativeVector(p.X,p.Y,p.Z))
			end
		end
		return fromNative(make(args(...)))
	end
end
function CFrame.fromRotationBetweenVectors(from,to)
	local a,b = D.fromRoblox(from).Unit,D.fromRoblox(to).Unit
	local axis,cos = a:Cross(b),a:Dot(b)
	if axis.Magnitude < 1e-6 then
		if cos > 0 then return CFrame.identity end
		axis = a:Cross(if math.abs(a.X) < 0.9 then V.xAxis else V.yAxis)
	end
	return CFrame.fromAxisAngle(axis.Unit,math.atan2(a:Cross(b).Magnitude,cos))
end
function CFrame.fromEulerAngles(x,y,z,order)
	if not order or order.Name=="XYZ" then return CFrame.Angles(x,y,z) end
	local angles = {X=fromNative(native.Angles(x,0,0)),Y=fromNative(native.Angles(0,y,0)),Z=fromNative(native.Angles(0,0,z))}
	local result = CFrame.identity
	for axis in order.Name:gmatch(".") do result = if angles[axis] then result*angles[axis] else native.identity*angles[axis] end
	return result
end
local function length(v: vector) return math.sqrt(v.x*v.x+v.y*v.y+v.z*v.z) end
local function unit(v: vector)
	local size = length(v)
	return nativeVector(v.x/size,v.y/size,v.z/size)+zero
end
local function cross(a: vector,b: vector) return nativeVector(a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x)+zero end
function CFrame.lookAt(at,target,up)
	at,target,up = D.fromRoblox(at),D.fromRoblox(target),D.fromRoblox(up)
	if getmetatable(at) == V and getmetatable(target) == V and (up == nil or getmetatable(up) == V) then
		local p: vector = nativeVector(at.X,at.Y,at.Z)
		local diff: vector = nativeVector(target.X-at.X,target.Y-at.Y,target.Z-at.Z)+zero
		if length(diff) < 1e-6 then return affine(xAxis,yAxis,zAxis,p) end
		local look: vector, upVec: vector = unit(diff), if up then nativeVector(up.X,up.Y,up.Z) else yAxis
		local upUnit: vector = unit(upVec)
		if length(upVec) < 1e-6 or math.abs(look.x*upUnit.x+look.y*upUnit.y+look.z*upUnit.z) > 0.999 then
			upVec = if math.abs(look.z) < 0.9 then zAxis else xAxis
		end
		local right: vector = unit(cross(look,upVec))
		return affine(right,unit(cross(right,look)),-look+zero,p)
	end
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
	if select("#",...) == 3 then
		local x,y,z = ...
		if type(x) == "number" and type(y) == "number" and type(z) == "number" then return affine(xAxis,yAxis,zAxis,nativeVector(x,y,z)) end
	elseif select("#",...) == 12 then
		local x,y,z,a,b,c,d,e,f,g,h,i = ...
		if type(x) == "number" and type(y) == "number" and type(z) == "number" and type(a) == "number" and type(b) == "number" and type(c) == "number"
			and type(d) == "number" and type(e) == "number" and type(f) == "number" and type(g) == "number" and type(h) == "number" and type(i) == "number" then
			return affine(nativeVector(a,d,g),nativeVector(b,e,h),nativeVector(c,f,i),nativeVector(x,y,z))
		end
	end
	if select("#",...)==2 and D.typeof((...))=="Vector3" and D.typeof(select(2,...))=="Vector3" then
		return CFrame.lookAt(...)
	end
	local first = ...
	if select("#",...) == 1 and getmetatable(first) == V then
		return affine(xAxis,yAxis,zAxis,nativeVector(first.X,first.Y,first.Z))
	end
	return fromNative(native.new(args(...)))
end

local function lookup(obj, key) return obj[key] end
local function enumProxy(name)
	local ok, real = pcall(lookup, roblox.Enum, name)
	if not ok then real = nil end
	local extras, unknown = {}, {}
	local proxy = {}
	local function item(key, id)
		local made = setmetatable({Name = key, Value = id, EnumType = proxy}, {
			__type = "EnumItem", __sim = true, __tostring = function() return "Enum." .. name .. "." .. key end,
		})
		table.insert(extras, made)
		return made
	end
	-- Items Roblox added after Lune's reflection database.
	for key, id in (Api.enums[name] or ""):gmatch("(%w+):(%-?%d+)") do rawset(proxy, key, item(key, tonumber(id))) end
	-- By value: Lune lists them in another order in every process.
	local listed, extrasListed = {}, -1
	local function list()
		if extrasListed == #extras then return listed end
		listed, extrasListed = {}, #extras
		local rank = {}
		for _, item in if real then real:GetEnumItems() else {} do table.insert(listed, proxy[item.Name]) end
		for i, item in extras do
			table.insert(listed, item)
			rank[item] = i
		end
		table.sort(listed, function(a, b)
			if a.Value ~= b.Value then return a.Value < b.Value end
			return (rank[a] or 0) < (rank[b] or 0)
		end)
		return listed
	end
	function proxy:GetEnumItems() return table.clone(list()) end
	function proxy:FromName(key)
		for _, item in list() do if item.Name == key then return item end end
		return nil
	end
	function proxy:FromValue(key)
		for _, item in list() do if item.Value == key then return item end end
		return nil
	end
	return setmetatable(proxy, {
		__type = "Enum", __sim = true,
		__tostring = function() return "Enum." .. name end,
		__index = function(self, key)
			local found, value = pcall(lookup, real, key)
			if not found or value == nil then
				-- Newer than the API snapshot, or a typo that errors in Roblox: never cached on the
				-- proxy, so every VM that touches it can report it.
				if D.onUnknownEnum then D.onUnknownEnum(name, key) end
				if unknown[key] then return unknown[key] end
				local id = 0
				for i = 1, #key do id = (id * 131 + string.byte(key, i)) % 2147483647 end
				unknown[key] = item(key, id)
				return unknown[key]
			end
			rawset(self, key, value)
			return value
		end,
	})
end

-- Enum userdata throws on missing items, so intercept both levels of indexing.
local Enum = setmetatable({
	GetEnums = function()
		local enums = roblox.Enum:GetEnums()
		table.sort(enums, function(a, b) return tostring(a) < tostring(b) end)
		return enums
	end,
}, {__type = "Enums", __sim = true, __index = function(self, name)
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
			RespectCanCollide = false, CollisionGroup = "Default", BruteForceAllSlow = false,
			MaxParts = if name == "OverlapParams" then 0 else nil, Tolerance = if name == "OverlapParams" then 0 else nil,
			IgnoreWater = if name == "RaycastParams" then false else nil}, class)
		return params
	end
	-- Every real member is set above, so any other key is a typo that Roblox rejects.
	function class.__newindex(self, key, value)
		if type(key) == "string" and key:sub(1, 2) == "__" then rawset(self, key, value) return end
		error(string.format("%s is not a valid member of %s", tostring(key), name), 2)
	end
	function class:AddToFilter(items)
		if type(items) ~= "table" or rawget(items, "__rbxType") then items = {items} end
		for _, item in items do table.insert(self.FilterDescendantsInstances, item) end
	end
end

local Random = datatype("Random")
-- PCG32, the generator behind Luau's math.random. A plain LCG gave neighbouring seeds
-- (user IDs, wave numbers) almost the same first roll. 64-bit state is kept as two halves.
local MUL_HI, MUL_LO = 0x5851F42D, 0x4C957F2D
local function mul32(a, b)
	local low = a % 65536 * b
	local high = a // 65536 * b
	local sum = high % 65536 * 65536 + low
	return high // 65536 + sum // 2^32, sum % 2^32
end
local function nextUint(self)
	local hi, lo = self.hi, self.lo
	local carry, low = mul32(lo, MUL_LO)
	local _, a = mul32(lo, MUL_HI)
	local _, b = mul32(hi, MUL_LO)
	low += 105
	self.hi = (carry + a + b + low // 2^32) % 2^32
	self.lo = low % 2^32
	local xh = bit32.bxor(bit32.rshift(hi, 18), hi)
	local xl = bit32.bxor(bit32.bor(bit32.rshift(lo, 18), bit32.lshift(hi, 14)), lo)
	return bit32.rrotate(bit32.bor(bit32.rshift(xl, 27), bit32.lshift(xh, 5)), bit32.rshift(hi, 27))
end
function Random.new(seed)
	seed = math.floor(seed or math.random() * 2^32)
	local self = setmetatable({hi = 0, lo = 0}, Random)
	nextUint(self)
	local low = self.lo + seed % 2^32
	self.hi = (self.hi + seed // 2^32 + low // 2^32) % 2^32
	self.lo = low % 2^32
	nextUint(self)
	return self
end
function Random:NextNumber(lo, hi)
	local low, high = nextUint(self), nextUint(self)
	lo, hi = lo or 0, hi or 1
	-- Rounding to 53 bits must not reach the open upper bound.
	return lo + (hi - lo) * math.min((high + low / 2^32) / 2^32, 1 - 2^-53)
end
function Random:NextInteger(lo, hi)
	assert(lo <= hi, "empty integer range")
	lo, hi = math.ceil(lo), math.floor(hi)
	local span = hi - lo + 1
	if span >= 2^32 then return math.floor(self:NextNumber(lo, hi + 1)) end
	return lo + (mul32(span, nextUint(self)))
end
function Random:NextUnitVector()
	local z, angle = self:NextNumber(-1, 1), self:NextNumber(0, 2 * math.pi)
	local r = math.sqrt(1 - z*z)
	return V.new(r*math.cos(angle), r*math.sin(angle), z)
end
function Random:Clone() return setmetatable({hi = self.hi, lo = self.lo}, Random) end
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

-- What scripts see. A __type field on a game's own metatable means nothing in Roblox, and
-- engine objects are userdata there, so `type(v) == "table"` must reject them.
local scriptTypes = {Instance="Instance", InputObject="Instance", AnimationTrack="Instance", Tween="Instance",
	RBXScriptSignal="RBXScriptSignal", RBXScriptConnection="RBXScriptConnection",
	Enum="Enum", Enums="Enums", EnumItem="EnumItem"}
local function engineTag(value)
	local tag = rawget(value, "__rbxType")
	if tag then return scriptTypes[tag] or tag end
	local mt = getmetatable(value)
	if type(mt) ~= "table" then return nil end
	tag = rawget(mt, "__type")
	if tag == nil then return nil end
	return if D[tag] == mt then tag elseif rawget(mt, "__sim") then scriptTypes[tag] else nil
end
function D.scriptTypeof(value)
	return if type(value) == "table" then engineTag(value) or "table" else typeof(value)
end
function D.scriptType(value)
	local kind = type(value)
	if kind ~= "table" then return kind end
	local tag = engineTag(value)
	return if tag == nil then "table" elseif tag == "Vector3" then "vector" else "userdata"
end

-- Copy a value the way remotes and bindables do. The outer table (an argument pack or a
-- property value) is copied as is; nested tables follow the documented argument limitations:
-- metatables and identity are lost, holes truncate arrays, other keys become strings.
-- resolve(instance) maps an Instance to the receiving side; keepFunctions is for bindables.
function D.wireCopy(value, resolve, keepFunctions)
	local open = {}
	local function copy(item, nested)
		local kind = type(item)
		if kind == "buffer" then
			local out = buffer.create(buffer.len(item))
			buffer.copy(out, 0, item)
			return out
		end
		if kind == "function" or kind == "thread" then return if keepFunctions then item else nil end
		if kind ~= "table" then return D.fromRoblox(item) end
		if rawget(item, "__rbxType") == "Instance" then return resolve(item) end
		local mt = getmetatable(item)
		if mt then
			local tag = D.typeof(item)
			-- Frozen datatypes (Vector3, CFrame, ...) cross as values; mutable sim objects do not.
			if D[tag] == mt then return if keepFunctions or table.isfrozen(item) then item else nil end
			if type(mt) == "table" and D.scriptType(item) ~= "table" then return if keepFunctions or tag == "EnumItem" then item else nil end
		end
		if open[item] then error("tables cannot be cyclic", 0) end
		open[item] = true
		local out = {}
		if not nested then
			for k, v in next, item do out[k] = copy(v, true) end
		else
			local count = 0
			while rawget(item, count + 1) ~= nil do count += 1 end
			if count > 0 then
				for i = 1, count do out[i] = copy(rawget(item, i), true) end
			else
				for k, v in next, item do
					if type(k) == "table" and rawget(k, "__rbxType") == "Instance" then k = "<Instance> (" .. tostring(k) .. ")" end
					out[tostring(k)] = copy(v, true)
				end
			end
		end
		open[item] = nil
		return out
	end
	return copy(value, false)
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
	env.Font = setmetatable({ fromEnum = Fonts.fromEnum }, { __index = roblox.Font })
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
		return (customTypes and customTypes[value]) or D.scriptTypeof(value)
	end
	env.type = D.scriptType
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
		env.os.date = function(format, t) return os.date(format, t or math.floor(scheduler:unixNow())) end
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
