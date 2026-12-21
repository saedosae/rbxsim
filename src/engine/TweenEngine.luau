--!nonstrict
--[[
	rbxsim TweenEngine: deterministic TweenService on the virtual clock.

	local engine = TweenEngine.new(scheduler)
	local tween = engine:create(inst, TweenInfo-like, { Prop = goal })
	tween:Play(); engine:step(dt) -- advanced by the sim loop

	TweenInfo is duck-typed: Time, EasingStyle, EasingDirection, RepeatCount,
	Reverses, DelayTime (EnumItems or names accepted).
]]

local D = require("../core/Datatypes")
local Types = require("../core/Types")
local roblox = require("@lune/roblox")
local Enum = D.Enum
local UDim = roblox.UDim
local UDim2 = roblox.UDim2
local Color3 = roblox.Color3

local Signal
do
	local ok, mod = pcall(function()
		return require("../core/Signal")
	end)
	if ok and type(mod) == "table" and type(mod.new) == "function" then
		Signal = mod
	else
		-- Minimal fallback used only while core/Signal is unavailable.
		local S = {}
		S.__index = S
		function S.new(name: string?)
			return setmetatable({ _name = name, _handlers = {} }, S)
		end
		function S:Connect(fn)
			local h = { fn = fn, connected = true }
			table.insert(self._handlers, h)
			return {
				Connected = true,
				Disconnect = function(conn)
					h.connected = false
					conn.Connected = false
				end,
			}
		end
		function S:Once(fn)
			local conn
			conn = self:Connect(function(...)
				conn:Disconnect()
				fn(...)
			end)
			return conn
		end
		function S:Fire(...)
			for _, h in table.clone(self._handlers) do
				if h.connected then
					h.fn(...)
				end
			end
		end
		function S:DisconnectAll()
			table.clear(self._handlers)
		end
		function S:Destroy()
			self:DisconnectAll()
		end
		Signal = S
	end
end

local PI = math.pi

---------------------------------------------------------------------------
-- Easing
---------------------------------------------------------------------------

local function enumName(v: any, default: string): string
	if v == nil then
		return default
	end
	if D.typeof(v) == "EnumItem" then
		return v.Name
	end
	if type(v) == "string" then
		return v
	end
	return default
end

local function bounceOut(t: number): number
	local n1, d1 = 7.5625, 2.75
	if t < 1 / d1 then
		return n1 * t * t
	elseif t < 2 / d1 then
		t -= 1.5 / d1
		return n1 * t * t + 0.75
	elseif t < 2.5 / d1 then
		t -= 2.25 / d1
		return n1 * t * t + 0.9375
	else
		t -= 2.625 / d1
		return n1 * t * t + 0.984375
	end
end

-- "In" variants; Out(t) = 1 - In(1 - t); InOut splits at 0.5.
local EASE_IN: { [string]: (number) -> number } = {
	Linear = function(t)
		return t
	end,
	Sine = function(t)
		return 1 - math.cos(t * PI / 2)
	end,
	Quad = function(t)
		return t * t
	end,
	Cubic = function(t)
		return t * t * t
	end,
	Quart = function(t)
		return t * t * t * t
	end,
	Quint = function(t)
		return t * t * t * t * t
	end,
	Exponential = function(t)
		if t <= 0 then
			return 0
		end
		return 2 ^ (10 * t - 10)
	end,
	Circular = function(t)
		return 1 - math.sqrt(math.max(0, 1 - t * t))
	end,
	Back = function(t)
		local s = 1.70158
		return t * t * ((s + 1) * t - s)
	end,
	Elastic = function(t)
		if t <= 0 then
			return 0
		elseif t >= 1 then
			return 1
		end
		local p = 0.3
		return -(2 ^ (10 * (t - 1))) * math.sin((t - 1 - p / 4) * (2 * PI) / p)
	end,
	Bounce = function(t)
		return 1 - bounceOut(1 - t)
	end,
}

local function ease(style: string, direction: string, t: number): number
	t = math.clamp(t, 0, 1)
	local f = EASE_IN[style] or EASE_IN.Linear
	if direction == "In" then
		return f(t)
	elseif direction == "InOut" then
		if t < 0.5 then
			return f(t * 2) / 2
		end
		return 1 - f((1 - t) * 2) / 2
	end
	return 1 - f(1 - t) -- Out (Roblox default)
end

---------------------------------------------------------------------------
-- Interpolation
---------------------------------------------------------------------------

local function lerpNum(a: number, b: number, t: number): number
	return a + (b - a) * t
end

local function lerpValue(a: any, b: any, t: number): any
	local ta = D.typeof(b)
	if D.typeof(a) ~= ta then
		return if t >= 1 then b else a
	end
	if ta == "number" then
		return lerpNum(a, b, t)
	elseif ta == "Vector3" or ta == "Vector2" or ta == "CFrame" then
		return a:Lerp(b, t)
	elseif ta == "Color3" then
		return Color3.new(lerpNum(a.R, b.R, t), lerpNum(a.G, b.G, t), lerpNum(a.B, b.B, t))
	elseif ta == "UDim" then
		return UDim.new(lerpNum(a.Scale, b.Scale, t), math.round(lerpNum(a.Offset, b.Offset, t)))
	elseif ta == "UDim2" then
		return UDim2.new(
			lerpNum(a.X.Scale, b.X.Scale, t),
			math.round(lerpNum(a.X.Offset, b.X.Offset, t)),
			lerpNum(a.Y.Scale, b.Y.Scale, t),
			math.round(lerpNum(a.Y.Offset, b.Y.Offset, t))
		)
	elseif ta == "Rect" then
		return D.Rect.new(a.Min:Lerp(b.Min, t), a.Max:Lerp(b.Max, t))
	end
	return if t >= 1 then b else a
end

local function readProp(inst: any, key: string): any
	local ok, v = pcall(function()
		return inst[key]
	end)
	if ok then
		return v
	end
	return nil
end

local function writeProp(inst: any, key: string, value: any)
	local rawSet = nil
	pcall(function()
		rawSet = inst._rawSet
	end)
	if type(rawSet) == "function" then
		rawSet(inst, key, value)
	else
		inst[key] = value
	end
end

---------------------------------------------------------------------------
-- Tween
---------------------------------------------------------------------------

local Tween = { __type = "Tween", __sim = true }
Tween.__index = Tween

function Tween:IsA(className: string): boolean
	return className == "Tween" or className == "TweenBase" or className == "Instance"
end

local function readInfo(info: any)
	local function f(k, d)
		local ok, v = pcall(function()
			return info[k]
		end)
		if ok and v ~= nil then
			return v
		end
		return d
	end
	return {
		Time = math.max(0, tonumber(f("Time", 1)) or 1),
		Style = enumName(f("EasingStyle", nil), "Quad"),
		Direction = enumName(f("EasingDirection", nil), "Out"),
		RepeatCount = math.floor(tonumber(f("RepeatCount", 0)) or 0),
		Reverses = f("Reverses", false) == true,
		DelayTime = math.max(0, tonumber(f("DelayTime", 0)) or 0),
	}
end

function Tween:_setState(state: any)
	self.PlaybackState = state
end

function Tween:Play()
	if self._destroyed then
		return
	end
	local state = self.PlaybackState
	if state == Enum.PlaybackState.Playing or state == Enum.PlaybackState.Delayed then
		return
	end
	local engine = self._engine
	if state == Enum.PlaybackState.Paused then
		self:_setState(self._pausedFrom or Enum.PlaybackState.Playing)
		engine:_activate(self)
		return
	end
	-- Fresh start (Begin, Completed, Cancelled)
	engine:_claimProperties(self)
	self._elapsed = 0
	self._startValues = {}
	for key in self._goals do
		self._startValues[key] = readProp(self.Instance, key)
	end
	local info = self._info
	self:_setState(if info.DelayTime > 0 then Enum.PlaybackState.Delayed else Enum.PlaybackState.Playing)
	-- Even a zero-length tween completes on the next step, so Play() then Completed:Wait() works.
	engine:_activate(self)
end

function Tween:Pause()
	local state = self.PlaybackState
	if state ~= Enum.PlaybackState.Playing and state ~= Enum.PlaybackState.Delayed then
		return
	end
	self._pausedFrom = state
	self:_setState(Enum.PlaybackState.Paused)
	self._engine:_deactivate(self)
end

function Tween:Cancel()
	local state = self.PlaybackState
	if state == Enum.PlaybackState.Completed or state == Enum.PlaybackState.Cancelled then
		return
	end
	local wasRunning = state ~= Enum.PlaybackState.Begin
	self._engine:_deactivate(self)
	self._engine:_releaseProperties(self)
	self._elapsed = 0
	self:_setState(Enum.PlaybackState.Cancelled)
	if wasRunning then
		self.Completed:Fire(Enum.PlaybackState.Cancelled)
	end
end

function Tween:Destroy()
	if self._destroyed then
		return
	end
	self._engine:_deactivate(self)
	self._engine:_releaseProperties(self)
	self._destroyed = true
	if self.Completed.DisconnectAll then
		self.Completed:DisconnectAll()
	elseif self.Completed.Destroy then
		self.Completed:Destroy()
	end
end

function Tween:_apply(alpha: number)
	local inst = self.Instance
	for key, goal in self._goals do
		local start = self._startValues[key]
		if start == nil then
			start = goal
		end
		writeProp(inst, key, lerpValue(start, goal, alpha))
	end
end

-- Returns true when the tween finished during this advance.
function Tween:_advance(dt: number): boolean
	local info = self._info
	self._elapsed += dt
	local legDur = info.Time
	local cycleDur = info.DelayTime + legDur * (if info.Reverses then 2 else 1)
	local cycles = if info.RepeatCount < 0 then math.huge else info.RepeatCount + 1

	local elapsed = self._elapsed
	local finished = false
	local cycleIndex, inCycle
	if cycleDur <= 0 then
		finished = cycles ~= math.huge
		cycleIndex, inCycle = 0, 0
		if not finished then
			-- degenerate infinite zero-length tween: just snap to goal
			self:_apply(if info.Reverses then 0 else 1)
			return false
		end
	else
		cycleIndex = math.floor(elapsed / cycleDur)
		inCycle = elapsed - cycleIndex * cycleDur
		if cycleIndex >= cycles then
			finished = true
		end
	end

	if finished then
		self:_apply(if info.Reverses then 0 else 1)
		self._engine:_deactivate(self)
		self._engine:_releaseProperties(self)
		self:_setState(Enum.PlaybackState.Completed)
		self.Completed:Fire(Enum.PlaybackState.Completed)
		return true
	end

	if inCycle < info.DelayTime then
		self:_setState(Enum.PlaybackState.Delayed)
		return false
	end
	self:_setState(Enum.PlaybackState.Playing)
	local t = inCycle - info.DelayTime
	local alpha
	if legDur <= 0 then
		alpha = 1
	elseif t <= legDur then
		alpha = ease(info.Style, info.Direction, t / legDur)
	else
		-- reverse leg mirrors the forward easing curve
		alpha = ease(info.Style, info.Direction, 1 - (t - legDur) / legDur)
	end
	self:_apply(alpha)
	return false
end

---------------------------------------------------------------------------
-- Engine
---------------------------------------------------------------------------

local TweenEngine = {}
TweenEngine.__index = TweenEngine

TweenEngine.ease = ease
TweenEngine.lerpValue = lerpValue

function TweenEngine.new(scheduler: any?)
	local self = setmetatable({}, TweenEngine)
	self._scheduler = scheduler
	self._active = {} -- array of tweens currently advancing
	self._owners = setmetatable({}, { __mode = "k" }) -- instance -> { [prop] = tween }
	return self
end

local tweenable = {}
for name in string.gmatch("number boolean CFrame Rect Color3 UDim UDim2 Vector2 Vector2int16 Vector3 EnumItem", "%S+") do
	tweenable[name] = true
end

function TweenEngine:create(instance: any, tweenInfo: any, propertyTable: { [string]: any })
	assert(instance ~= nil, "TweenService:Create - instance is nil")
	assert(type(propertyTable) == "table", "TweenService:Create - propertyTable must be a table")
	local goals = {}
	for k, v in propertyTable do
		assert(type(k) == "string", "TweenService:Create - property names must be strings")
		local cur = readProp(instance, k)
		local tv = D.typeof(v)
		if D.typeof(instance) == "Instance" and instance.__props[k] == nil and not Types.hasProperty(instance.ClassName, k) then
			error(`TweenService:Create no property named '{k}' for object '{instance.Name}'`, 3)
		end
		if not tweenable[tv] then
			error(`TweenService:Create property named '{k}' cannot be tweened due to type mismatch (property is a '{D.scriptTypeof(cur)}', but given type is '{D.scriptTypeof(v)}')`, 3)
		end
		if cur ~= nil and D.typeof(cur) ~= tv and not (tv == "number" and D.typeof(cur) == "number") then
			error(`TweenService:Create property {k} type mismatch: {D.typeof(cur)} vs {tv}`)
		end
		goals[k] = v
	end
	local tween = setmetatable({
		Instance = instance,
		TweenInfo = tweenInfo,
		PlaybackState = Enum.PlaybackState.Begin,
		Completed = Signal.new("TweenCompleted", self._scheduler, self._deferred),
		ClassName = "Tween",
		Name = "Tween",
		_engine = self,
		_info = readInfo(tweenInfo),
		_goals = goals,
		_startValues = {},
		_elapsed = 0,
		_destroyed = false,
	}, Tween)
	return tween
end

function TweenEngine:_activate(tween: any)
	if not table.find(self._active, tween) then
		table.insert(self._active, tween)
	end
end

function TweenEngine:_deactivate(tween: any)
	local idx = table.find(self._active, tween)
	if idx then
		table.remove(self._active, idx)
	end
end

-- Cancel any other running tween on the same (instance, property) pair.
function TweenEngine:_claimProperties(tween: any)
	local owners = self._owners[tween.Instance]
	if owners == nil then
		owners = {}
		self._owners[tween.Instance] = owners
	end
	local toCancel = {}
	for key in tween._goals do
		local other = owners[key]
		if other and other ~= tween then
			toCancel[other] = true
		end
	end
	for other in toCancel do
		other:Cancel()
	end
	for key in tween._goals do
		owners[key] = tween
	end
end

function TweenEngine:_releaseProperties(tween: any)
	local owners = self._owners[tween.Instance]
	if owners == nil then
		return
	end
	for key in tween._goals do
		if owners[key] == tween then
			owners[key] = nil
		end
	end
end

function TweenEngine:step(dt: number)
	if dt < 0 then
		dt = 0
	end
	for _, tween in table.clone(self._active) do
		local s = tween.PlaybackState
		if s == Enum.PlaybackState.Playing or s == Enum.PlaybackState.Delayed then
			tween:_advance(dt)
		end
	end
end

function TweenEngine:activeCount(): number
	return #self._active
end

return TweenEngine
