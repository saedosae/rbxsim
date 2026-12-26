--!nonstrict
-- One deterministic particle stream per simulated workspace. Snapshotting
-- never consumes randomness, including for NumberSequence envelopes.
local D = require("../core/Datatypes")
local V, CF = D.Vector3, D.CFrame
local Color = require("@lune/roblox").Color3
local nativeVector = vector.create

local ParticleEngine = {}
ParticleEngine.__index = ParticleEngine
local rates = {ParticleEmitter=20, Smoke=8, Fire=32, Sparkles=14}
local normals = {Left=-V.xAxis, Right=V.xAxis, Top=V.yAxis, Bottom=-V.yAxis, Front=-V.zAxis, Back=V.zAxis}

local Particle = {}
function Particle.__index(p, key)
	local value = if key == "pos" then p.at elseif key == "v" then p.velocity else nil
	return value and V.new(value.x, value.y, value.z)
end

local function xyz(v) return {v.X, v.Y, v.Z} end
local function rgb(c) return {c.R, c.G, c.B} end
local function name(item) return if type(item) == "string" then item else item and item.Name end
local function random(self)
	self.seed = (1664525 * self.seed + 1013904223) % 4294967296
	return self.seed / 4294967296
end
local function signed(self) return random(self) * 2 - 1 end
local function sample(self, range)
	if type(range) == "number" then return range end
	return range.Min + (range.Max - range.Min) * random(self)
end

local function evaluate(value, t, variation)
	local kind = typeof(value)
	if kind ~= "NumberSequence" and kind ~= "ColorSequence" then return value end
	local keys = value.Keypoints
	local a = keys[1]
	for i = 2, #keys do
		local b = keys[i]
		if t <= b.Time then
			local u = math.clamp((t - a.Time) / math.max(1e-8, b.Time - a.Time), 0, 1)
			if kind == "ColorSequence" then return a.Value:Lerp(b.Value, u) end
			return a.Value + (b.Value - a.Value) * u
				+ (variation or 0) * (a.Envelope + (b.Envelope - a.Envelope) * u)
		end
		a = b
	end
	return a.Value
end

function ParticleEngine.new(ctx, scheduler)
	ctx = ctx or {}
	return setmetatable({
		seed=math.floor(ctx.seed or 1) % 4294967296, scheduler=scheduler, time=0,
		cap=math.clamp(math.floor(ctx.maxActiveParticles or 4000), 1, 4000),
		buffer={}, head=1, count=0, peak=0, spawned=0, active=0,
		remainder=setmetatable({}, {__mode="k"}), seen=setmetatable({}, {__mode="k"}),
		trails={}, ribbons={}, blasts={},
	}, ParticleEngine)
end

-- Compact survivors in logical FIFO order, even after the ring wraps.
local function slot(self, offset)
	return (self.head + offset - 1) % self.cap + 1
end
local function retain(self, keep)
	local buffer, cap, write = self.buffer, self.cap, 0
	local from, to = self.head, self.head
	for _ = 1, self.count do
		local point = buffer[from]
		if keep(point) then
			if from ~= to then buffer[to] = point end
			to = to % cap + 1
			write += 1
		end
		from = from % cap + 1
	end
	for i = write, self.count - 1 do buffer[slot(self,i)] = nil end
	self.count = write
end
local function push(self, particle)
	self.buffer[slot(self,self.count)] = particle
	if self.count == self.cap then
		self.head = slot(self,1)
	else
		self.count += 1
		self.peak = math.max(self.peak, self.count)
	end
end

local function source(emitter)
	local parent = emitter.Parent
	if not parent then return end
	if parent:IsA("Attachment") then
		local part = parent.Parent
		if part and part:IsA("BasePart") then return parent.WorldCFrame, part, V.zero end
	elseif parent:IsA("BasePart") then
		return parent.CFrame, parent, parent.Size / 2
	end
end

local function distribution(self, props, extent)
	local shape = name(props.Shape)
	local surface = name(props.ShapeStyle) == "Surface"
	local dir = normals[name(props.EmissionDirection)] or V.yAxis
	local offset
	if shape == "Sphere" or shape == "Cylinder" or shape == "Disc" then
		local angle = random(self) * math.pi * 2
		local height = if shape == "Disc" then 0 else signed(self)
		local radius = if shape == "Sphere" then math.sqrt(1 - height * height) else 1
		if shape ~= "Sphere" and not surface then radius *= math.sqrt(random(self)) end
		offset = V.new(math.cos(angle)*radius, height, math.sin(angle)*radius)
		if shape == "Sphere" then
			dir = offset
			if not surface then offset *= random(self)^(1/3) end
		else
			dir = V.new(math.cos(angle), 0, math.sin(angle))
		end
	else
		offset = V.new(signed(self), signed(self), signed(self))
		if surface then offset = offset * (V.one - dir:Abs()) + dir end
	end
	local mode = name(props.ShapeInOut)
	if mode == "Inward" or (mode == "InAndOut" and random(self) < 0.5) then dir = -dir end
	local spread = props.SpreadAngle
	if spread and (spread.X ~= 0 or spread.Y ~= 0) then
		local right = if math.abs(dir.Y) > 0.99 then V.xAxis else dir:Cross(V.yAxis).Unit
		local up = right:Cross(dir)
		dir = (CF.fromAxisAngle(right, math.rad(signed(self)*spread.X/2))
			* CF.fromAxisAngle(up, math.rad(signed(self)*spread.Y/2))):VectorToWorldSpace(dir)
	end
	return offset * extent, dir
end

function ParticleEngine:emit(emitter, count)
	local cf, part, extent = source(emitter)
	if not cf then return end
	local class = emitter.ClassName
	if not rates[class] then return end
	local props = emitter.__props or emitter
	local path = emitter:GetFullName()
	count = math.max(0, math.floor(count or 1))
	if count >= math.huge then return end
	self.spawned += count
	-- An oversized burst can only leave its last cap particles visible.
	for _ = 1, math.min(self.cap, count) do
		local p = setmetatable({emitter=emitter, path=path, class=class, age=0, rot=0, spin=0, drag=0,
			accel=V.zero, shape="circle", variation=signed(self), opacity=1, color=props.Color, frame=false}, Particle)
		local pos, v
		if class == "ParticleEmitter" then
			local offset, dir = distribution(self, props, extent)
			pos = cf:PointToWorldSpace(offset)
			v = cf:VectorToWorldSpace(dir) * sample(self, props.Speed)
				+ part.AssemblyLinearVelocity * (props.VelocityInheritance or 0)
			p.life, p.drag, p.accel = sample(self,props.Lifetime), props.Drag, props.Acceleration
			p.rot, p.spin = sample(self,props.Rotation), sample(self,props.RotSpeed)
			p.size, p.transparency = props.Size, props.Transparency
			if props.LockedToPart then p.frame = cf end
		elseif class == "Fire" then
			p.life, p.size, p.secondary = 0.35 + random(self)*0.45, props.Size*0.25, props.SecondaryColor
			pos = cf.Position + V.new(signed(self),0,signed(self))*props.Size*0.25
			v = V.new(signed(self),props.Heat*(0.5+random(self)*0.5),signed(self))
			p.shape = "spark"
		elseif class == "Smoke" then
			p.life, p.size, p.opacity = 2+random(self), props.Size, props.Opacity
			pos, v = cf.Position, V.new(signed(self)*0.3,props.RiseVelocity,signed(self)*0.3)
		else
			p.life, p.size, p.color = 0.5+random(self), 0.25, props.SparkleColor
			pos = cf:PointToWorldSpace(V.new(signed(self),signed(self),signed(self))*(extent+V.one*0.5))
			v, p.spin, p.shape = V.yAxis*0.3, 120, "spark"
		end
		p.at, p.velocity = nativeVector(pos.X,pos.Y,pos.Z), nativeVector(v.X,v.Y,v.Z)
		if p.life > 0 then push(self, p) end
	end
end

function ParticleEngine:clear(emitter)
	retain(self, function(p) return p.emitter ~= emitter end)
	self.remainder[emitter] = nil
	local ribbon = self.ribbons[emitter]
	if ribbon then
		table.remove(self.trails, table.find(self.trails, ribbon))
		self.ribbons[emitter] = nil
	end
end

local function advance(self, dt)
	local steps, frames = {}, {}
	local before, after, turned
	local x, y, z, xx, xy, xz, yx, yy, yz, zx, zy, zz
	retain(self, function(p)
		local e = p.emitter
		local step = steps[e]
		if step == nil then
			step = not e.__destroyed and e.Parent ~= nil and dt * math.max(0, e.TimeScale or 1)
			steps[e] = step
		end
		if not step then return false end
		p.age += step
		if p.age >= p.life then return false end
		local v = p.velocity
		if p.frame then
			local frame = frames[e]
			if frame == nil then
				frame = source(e) or false
				frames[e] = frame
			end
			if not frame then return false end
			if not rawequal(before, p.frame) or not rawequal(after, frame) then
				before, after, turned = p.frame, frame, p.frame ~= frame
				if turned then x, y, z, xx, xy, xz, yx, yy, yz, zx, zy, zz = (frame * before:Inverse()):GetComponents() end
			end
			if turned then
				local a, b, c = p.at.x, p.at.y, p.at.z
				p.at = nativeVector(x+xx*a+xy*b+xz*c, y+yx*a+yy*b+yz*c, z+zx*a+zy*b+zz*c)
				a, b, c = v.x, v.y, v.z
				v = nativeVector(xx*a+xy*b+xz*c, yx*a+yy*b+yz*c, zx*a+zy*b+zz*c)
				p.frame = frame
			end
		end
		local accel, slowed = p.accel, 0.5 ^ (p.drag * step)
		v += nativeVector(accel.X*step, accel.Y*step, accel.Z*step)
		v = nativeVector(v.x*slowed, v.y*slowed, v.z*slowed)
		p.velocity = v
		p.at += nativeVector(v.x*step, v.y*step, v.z*step)
		p.rot += p.spin * step
		return true
	end)
end

local function trailSample(self, trail, now)
	local a, b = trail.Attachment0, trail.Attachment1
	if not a or not b or not a.Parent or not b.Parent or trail.Lifetime <= 0 then return end
	local line = self.ribbons[trail]
	if not line then
		line = {trail=trail, points={}}
		self.ribbons[trail] = line
		table.insert(self.trails, line)
	end
	local points = line.points
	local last = points[#points]
	local p0,p1 = a.WorldPosition,b.WorldPosition
	if last and math.max((p0-last.p0).Magnitude,(p1-last.p1).Magnitude) < trail.MinLength then return end
	if #points >= 1024 then table.remove(points,1) end
	table.insert(points, {p0=p0,p1=p1,t=now,lifetime=trail.Lifetime,color=trail.Color,transparency=trail.Transparency})
end

local function explode(self, e, desc)
	self.seen[e] = true
	local pos, radius, pressure = e.Position, e.BlastRadius, e.BlastPressure
	if radius <= 0 then return end
	if e.Visible ~= false then
		if #self.blasts >= 128 then table.remove(self.blasts,1) end
		table.insert(self.blasts, {pos=pos,radius=radius,age=0})
	end
	local hit = e.__signals and e.__signals.Hit
	local broken = {}
	local breakRadius = radius * math.clamp(e.DestroyJointRadiusPercent,0,1)
	for _, part in desc do
		if not part:IsA("BasePart") then continue end
		local offset = part.Position - pos
		local dist = offset.Magnitude
		if dist > radius then continue end
		if hit then hit:Fire(part, dist) end
		if pressure <= 0 then continue end
		if breakRadius > 0 and dist <= breakRadius then broken[part] = true end
		if not part.Anchored then
			local dir = if dist > 1e-6 then offset / dist else V.yAxis
			-- Approximate blast as a short pressure pulse with linear falloff.
			part:ApplyImpulse(dir * (pressure * 0.001 * (1 - dist/radius)))
		end
	end
	if next(broken) then
		for _, j in desc do
			if (j:IsA("JointInstance") or j:IsA("WeldConstraint")) and (broken[j.Part0] or broken[j.Part1]) then
				j:Destroy()
			end
		end
	end
end

function ParticleEngine:step(workspace, dt, simTime)
	self.time = simTime or (self.time + dt)
	-- SimWorld tracks effect creation. Standalone engines still scan by default.
	if workspace.__ctx and workspace.__ctx.hasEffects == false then return end
	advance(self, dt)
	for i = #self.blasts, 1, -1 do
		local blast = self.blasts[i]
		blast.age += dt
		if blast.age >= 0.4 then table.remove(self.blasts,i) end
	end
	for i = #self.trails, 1, -1 do
		local line = self.trails[i]
		local points = line.points
		local n = 0
		for _, point in points do
			if self.time - point.t < point.lifetime then
				n += 1
				points[n] = point
			end
		end
		for j = #points, n+1, -1 do points[j] = nil end
		if n == 0 or line.trail.__destroyed then
			self.ribbons[line.trail] = nil
			table.remove(self.trails,i)
		end
	end
	self.active = 0
	-- SimWorld registers effects as they are created; scanning a 5,000-part map every frame
	-- was the largest cost of a step. Creation order keeps the random stream repeatable.
	local registry = workspace.__ctx and workspace.__ctx.effects
	local effects
	if registry then
		effects = {}
		for e in registry do
			if e.__destroyed then registry[e] = nil continue end
			local node = rawget(e, "__parent")
			while node and node ~= workspace do node = rawget(node, "__parent") end
			if node then table.insert(effects, e) end
		end
		table.sort(effects, function(a, b) return a.__simId < b.__simId end)
	else
		effects = workspace:_rawDescendants()
	end
	for _, e in effects do
		local class, props = e.__className, e.__props
		if rates[class] and props.Enabled then
			self.active += 1
			local rate = if class == "ParticleEmitter" then props.Rate else rates[class]
			if not (rate > 0 and rate < math.huge) then continue end
			-- Keep even an overflowing finite rate in the exact integer range.
			local earned = rate * dt * math.max(0,props.TimeScale)
			if not (earned > 0) then continue end
			local credit = (self.remainder[e] or 0) + math.min(earned, 2^53 - 1)
			local count = math.floor(credit + 1e-9)
			self.remainder[e] = credit - count
			if count > 0 then self:emit(e, count) end
		elseif class == "Trail" and props.Enabled then
			trailSample(self,e,self.time)
		elseif class == "Explosion" and not self.seen[e] then
			explode(self,e,workspace:_rawDescendants())
		end
	end
end

function ParticleEngine:getSnapshotData()
	local data = {particles={},trails={},blasts={}}
	for i = 0, self.count - 1 do
		local p = self.buffer[slot(self,i)]
		local t = p.age / p.life
		local size = evaluate(p.size,t,p.variation)
		local color = evaluate(p.color,t)
		local alpha = p.opacity * (1 - evaluate(p.transparency or 0,t,p.variation))
		if p.class == "Fire" then
			color, size, alpha = color:Lerp(p.secondary,t), size*(1-t), 1-t
		elseif p.class == "Smoke" then
			size, alpha = size*(0.5+t), alpha*(1-t)
		elseif p.class == "Sparkles" then
			alpha = 0.5 + 0.5*math.cos(4*math.pi*t)
		end
		table.insert(data.particles, {pos={p.at.x+0,p.at.y+0,p.at.z+0},size=math.max(0,size),color=rgb(color),
			alpha=math.clamp(alpha,0,1),rot=p.rot,shape=p.shape,emitter=p.path})
	end
	for _, line in self.trails do
		local points = {}
		for _, point in line.points do
			local t = math.clamp((self.time-point.t)/point.lifetime,0,1)
			table.insert(points, {p0=xyz(point.p0),p1=xyz(point.p1),color=rgb(evaluate(point.color,t)),
				alpha=math.clamp(1-evaluate(point.transparency,t),0,1)})
		end
		table.insert(data.trails, {points=points,lightEmission=line.trail.LightEmission})
	end
	for _, blast in self.blasts do
		local t = blast.age / 0.4
		table.insert(data.blasts, {pos=xyz(blast.pos),radius=blast.radius*(1-(1-t)^3),
			alpha=1-t,color={1,0.65,0.16}})
	end
	return data
end

function ParticleEngine:getStats()
	local points = 0
	for _, line in self.trails do points += #line.points end
	return {activeParticles=self.count,peakParticles=self.peak,totalSpawned=self.spawned,
		activeEmitters=self.active,activeTrails=#self.trails,trailPoints=points,activeBlasts=#self.blasts}
end

return ParticleEngine
