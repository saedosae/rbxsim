--!nonstrict
local roblox = require("@lune/roblox")

local Datatypes = require("../src/core/Datatypes")
local Instance = require("../src/core/Instance")
local GuiLayout = require("../src/engine/GuiLayout")
local Physics = require("../src/engine/Physics")
local Scheduler = require("../src/core/Scheduler")
local Signal = require("../src/core/Signal")
local Types = require("../src/core/Types")

local Vector3, Vector2, Color3 = Datatypes.Vector3, Datatypes.Vector2, roblox.Color3
local CFrame = Datatypes.CFrame
local Enum = Datatypes.Enum

local function makeCtx(extra: any?)
	local ctx = { scheduler = Scheduler.new(), profiler = {}, vmId = "core-test" }
	if extra then
		for k, v in extra do
			ctx[k] = v
		end
	end
	return ctx
end

local function newPart(ctx, parent, name, pos, size)
	local part = Instance.new("Part", ctx)
	part.Name = name
	part.Size = size or Vector3.new(2, 2, 2)
	part.Position = pos or Vector3.zero
	part.Anchored = true
	part.Parent = parent
	return part
end

return function(t)
	t.test("Content values and Instance.fromExisting preserve object identity and properties", function()
		local Content = Datatypes.Content
		t.eq(Content.none.SourceType, Enum.ContentSourceType.None)
		local uri = Content.fromAssetId(123)
		t.eq(Datatypes.typeof(uri), "Content")
		t.eq(uri.SourceType, Enum.ContentSourceType.Uri)
		t.eq(uri.Uri, "rbxassetid://123")
		t.eq(tostring(uri), uri.Uri)
		t.ok(uri == Content.fromUri(uri.Uri))
		local part = Instance.new("Part", makeCtx())
		part.Name = "Original"
		part.Parent = Instance.new("Folder", part.__ctx)
		part:SetAttribute("Count", 4)
		Instance.new("Folder", part.__ctx).Parent = part
		local object = Content.fromObject(part)
		t.eq(object.Object, part)
		t.eq(object.SourceType, Enum.ContentSourceType.Object)
		t.eq(tostring(object), "rbxsim://object/Part")
		local copy = Instance.fromExisting(part)
		t.ok(copy ~= part)
		t.eq(copy.Name, part.Name)
		t.eq(copy.Parent, nil)
		t.eq(#copy:GetChildren(), 0)
		t.eq(copy:GetAttribute("Count"), 4)
		t.throws(function() Instance.fromExisting({}) end, "live Instance")
	end)

	t.test("Json encodes sparse arrays, invalid UTF-8 and rejects duplicate object keys", function()
		local Json = require("../src/core/Json")
		t.eq(Json.encode(Json.array({})), "[]")
		t.eq(Json.encode(Json.array({ [1] = "a", [3] = "c" })), '["a",null,"c"]')
		t.eq(Json.encode("caf\233 \226\130\172"), '"café €"')
		t.throws(function() Json.encode({ [1] = "a", ["1"] = "b" }) end, "duplicate object key")
	end)

	-----------------------------------------------------------------------
	-- Types
	-----------------------------------------------------------------------
	t.test("Types.isA walks the class hierarchy", function()
		t.ok(Types.isA("Part", "BasePart"))
		t.ok(Types.isA("Part", "Instance"))
		t.ok(Types.isA("TextButton", "GuiButton"))
		t.ok(Types.isA("TextButton", "GuiObject"))
		t.ok(Types.isA("Humanoid", "Instance"))
		t.ok(not Types.isA("Part", "GuiObject"))
		t.ok(not Types.isA("Frame", "BasePart"))
		t.ok(Types.isA("MeshPart", "FormFactorPart"))
	end)

	t.test("Trail:Clear works, and restoring a property rbxsim has no default for is harmless", function()
		local trail = Instance.new("Trail", {})
		trail:Clear()
		local player = Instance.new("Player", {})
		t.eq(player.CameraMinZoomDistance, 0.5)
		t.throws(function() player.CameraMinZoomDistance = nil end, "number expected, got nil")
		local label = Instance.new("TextLabel", {})
		local missing = label.MaxVisibleGraphemes
		if missing == nil then label.MaxVisibleGraphemes = missing end
		t.throws(function() label.TextSize = nil end, "number expected, got nil")
	end)

	t.test("Types.defaultsFor returns independent copies with runtime defaults", function()
		local a = Types.defaultsFor("Humanoid")
		t.eq(a.Health, 100)
		t.eq(a.MaxHealth, 100)
		a.Health = 1
		t.eq(Types.defaultsFor("Humanoid").Health, 100, "mutation must not leak into the template")
		local part = Types.defaultsFor("Part")
		t.eq(part.Name, "Part")
		t.eq(Datatypes.typeof(part.Size), "Vector3")
		t.eq(part.Anchored, false)
		t.eq(Datatypes.typeof(Types.defaultsFor("Workspace").Gravity), "number")
		t.ok(Types.hasProperty("Part", "Transparency"))
		t.ok(not Types.hasProperty("Part", "NotAProperty"))
	end)

	t.test("UI classes expose simulator runtime defaults", function()
		t.eq(Types.defaultsFor("GuiService").ReducedMotionEnabled, false)
		local input = Types.defaultsFor("UserInputService")
		t.eq(input.OnScreenKeyboardSize, Vector2.zero)
		t.eq(input.OnScreenKeyboardVisible, false)
		local surface = Types.defaultsFor("SurfaceGui")
		t.eq(surface.CanvasSize, Vector2.new(800, 600))
		t.eq(surface.SizingMode, Enum.SurfaceGuiSizingMode.FixedSize)
		t.eq(surface.PixelsPerStud, 50)
		t.eq(surface.Enabled, true)
		t.eq(surface.AlwaysOnTop, false)
		t.eq(surface.Adornee, nil)
		t.eq(surface.Face, Enum.NormalId.Front)
		t.ok(Types.hasProperty("SurfaceGui", "Adornee"))
	end)

	-----------------------------------------------------------------------
	-- Datatypes
	-----------------------------------------------------------------------
	t.test("CFrame.lookAt forward vector has no 180 degree flip", function()
		local cases = {
			{ Vector3.new(0, 0, 0), Vector3.new(0, 0, -10), 0, 0, -1 },
			{ Vector3.new(0, 0, 0), Vector3.new(10, 0, 0), 1, 0, 0 },
			{ Vector3.new(0, 0, 10), Vector3.new(0, 0, 0), 0, 0, -1 },
			{ Vector3.new(5, 5, 5), Vector3.new(5, 5, 15), 0, 0, 1 },
			{ Vector3.new(0, 10, 0), Vector3.new(0, 0, 0), 0, -1, 0 },
		}
		for i, c in cases do
			local cf = CFrame.lookAt(c[1], c[2])
			t.vec(cf.LookVector, c[3], c[4], c[5], 1e-3, "case " .. i)
			t.near(cf.RightVector:Dot(cf.UpVector), 0, 1e-3, "orthogonal case " .. i)
			t.near(cf.UpVector.Magnitude, 1, 1e-3, "unit case " .. i)
		end
		-- two-Vector3 CFrame.new is lookAt
		t.vec(CFrame.new(Vector3.new(0, 0, 0), Vector3.new(10, 0, 0)).LookVector, 1, 0, 0)
		-- degenerate: target == position stays finite
		local same = CFrame.lookAt(Vector3.new(1, 2, 3), Vector3.new(1, 2, 3))
		t.vec(same.Position, 1, 2, 3)
		t.vec(CFrame.lookAlong(Vector3.zero, Vector3.new(0, 0, 1)).LookVector, 0, 0, 1)
	end)

	t.test("CFrame maths equals Lune's native CFrame bit for bit", function()
		local Native = roblox.CFrame
		local random = Datatypes.Random.new(7)
		local special = { 0, -0, 1, -1, 0.5, 1 / 3, 1e-20, -1e-40, 3e38, -3e38, math.huge, 0 / 0 }
		local function number()
			if random:NextNumber() < 0.15 then return special[random:NextInteger(1, #special)] end
			return random:NextNumber(-20, 20)
		end
		local function make()
			local n = {}
			for i = 1, 12 do n[i] = number() end
			local kind = random:NextInteger(1, 4)
			if kind == 1 then return CFrame.new(table.unpack(n)), Native.new(table.unpack(n)) end
			if kind == 2 then return CFrame.new(n[1], n[2], n[3]), Native.new(n[1], n[2], n[3]) end
			local v = Vector3.new(n[1], n[2], n[3])
			local x, y, z = random:NextNumber(-4, 4), random:NextNumber(-4, 4), random:NextNumber(-4, 4)
			return CFrame.Angles(x, y, z) + v, Native.Angles(x, y, z) + Datatypes.toRoblox(v)
		end
		local function check(what, value, native)
			local a, b, small = { value:GetComponents() }, { native:GetComponents() }, true
			for i = 1, 12 do
				local x, y = a[i], b[i]
				if not ((x == y and (x ~= 0 or 1 / x == 1 / y)) or (x ~= x and y ~= y)) then
					error(string.format("%s, component %d: expected %.9g, got %.9g", what, i, y, x), 2)
				end
				small = small and math.abs(x) < 1e6
			end
			return small
		end
		local values, natives = {}, {}
		for i = 1, 8 do values[i], natives[i] = make() end
		for step = 1, 12000 do
			local i, j, k = random:NextInteger(1, 8), random:NextInteger(1, 8), random:NextInteger(1, 8)
			local a, b, x, y = values[i], values[j], natives[i], natives[j]
			local v, alpha = Vector3.new(number(), number(), number()), random:NextNumber()
			local what, value, native = "a * b", a * b, x * y
			local op = step % 10
			if op == 1 or op == 2 then what, value, native = "Inverse", a:Inverse(), x:Inverse()
			elseif op == 3 then what, value, native = "ToObjectSpace", a:ToObjectSpace(b), x:ToObjectSpace(y)
			elseif op == 4 then what, value, native = "ToWorldSpace", a:ToWorldSpace(b), x:ToWorldSpace(y)
			elseif op == 5 then what, value, native = "a + v", a + v, x + Datatypes.toRoblox(v)
			elseif op == 6 then what, value, native = "a - v", a - v, x - Datatypes.toRoblox(v)
			elseif op == 7 then what, value, native = "Lerp", a:Lerp(b, alpha), x:Lerp(y, alpha)
			elseif op == 8 then what, value, native = "Rotation", a.Rotation, x.Rotation end
			local small = check(what, value, native)
			t.eq(value == CFrame.new(value:GetComponents()), native == Native.new(native:GetComponents()), what .. " ==")
			if small and value.X == value.X then
				t.eq(value.Position, Datatypes.fromRoblox(native.Position), what .. " Position")
				t.eq(value.LookVector, Datatypes.fromRoblox(native.LookVector), what .. " LookVector")
			end
			if not small or step % 50 == 0 then value, native = make() end
			values[k], natives[k] = value, native
			t.ok(table.isfrozen(value))
			for key, item in value do t.eq(key .. typeof(item), "__rawCFrame") end
		end
		for _ = 1, 500 do
			local at = Vector3.new(random:NextNumber(-9, 9), random:NextNumber(-9, 9), random:NextNumber(-9, 9))
			local look = random:NextUnitVector()
			local target = at + look * random:NextNumber(1, 50)
			look = (target - at).Unit
			if math.abs(look.Y) < 0.999 then
				local right = look:Cross(Vector3.yAxis).Unit
				t.eq(CFrame.lookAt(at, target), CFrame.fromMatrix(at, right, right:Cross(look).Unit, -look))
			end
		end
	end)

	t.test("TweenInfo defaults and explicit values", function()
		local d = Datatypes.TweenInfo.new(2)
		t.eq(d.Time, 2)
		t.eq(d.RepeatCount, 0)
		t.eq(d.Reverses, false)
		t.eq(d.DelayTime, 0)
		t.eq(d.EasingStyle.Name, "Quad")
		t.eq(d.EasingDirection.Name, "Out")
		local info = Datatypes.TweenInfo.new(1, Enum.EasingStyle.Bounce, Enum.EasingDirection.In, 3, true, 0.5)
		t.eq(info.EasingStyle.Name, "Bounce")
		t.eq(info.RepeatCount, 3)
		t.eq(info.Reverses, true)
		t.eq(info.DelayTime, 0.5)
		t.eq(Datatypes.typeof(info), "TweenInfo")
	end)

	t.test("Enum lists have one order in every process", function()
		local names = {}
		for i, item in Enum.NormalId:GetEnumItems() do names[i] = item.Name end
		t.eq(names, { "Right", "Top", "Back", "Left", "Bottom", "Front" })
		local keys = Enum.KeyCode:GetEnumItems()
		t.ok(#keys > 200)
		for i = 2, #keys do t.ok(keys[i - 1].Value <= keys[i].Value, keys[i].Name) end
		table.clear(keys)
		t.eq(Enum.KeyCode:FromValue(0).Name, "Unknown")
		t.eq(Enum.KeyCode:FromName("A"), Enum.KeyCode.A)
		t.eq(Enum.KeyCode:FromName("NoSuchKey"), nil)
		local enums = Enum:GetEnums()
		t.ok(#enums > 400)
		for i = 2, #enums do t.ok(tostring(enums[i - 1]) < tostring(enums[i]), tostring(enums[i])) end
	end)

	t.test("RaycastParams / OverlapParams", function()
		local rp = Datatypes.RaycastParams.new()
		t.eq(rp.FilterType.Name, "Exclude")
		t.eq(#rp.FilterDescendantsInstances, 0)
		local ctx = makeCtx()
		local p = Instance.new("Part", ctx)
		rp:AddToFilter(p)
		t.eq(#rp.FilterDescendantsInstances, 1)
		rp:AddToFilter({ Instance.new("Part", ctx), Instance.new("Part", ctx) })
		t.eq(#rp.FilterDescendantsInstances, 3)
		t.eq(rp.IgnoreWater, false)
		local op = Datatypes.OverlapParams.new()
		t.eq(op.MaxParts, 0)
		t.eq(op.CollisionGroup, "Default")
		t.eq(Datatypes.typeof(rp), "RaycastParams")
		t.eq(Datatypes.typeof(op), "OverlapParams")
	end)

	t.test("Random is deterministic and bounded", function()
		local a, b = Datatypes.Random.new(1234), Datatypes.Random.new(1234)
		for _ = 1, 20 do
			t.eq(a:NextNumber(), b:NextNumber())
		end
		local r = Datatypes.Random.new(7)
		for _ = 1, 200 do
			local n = r:NextNumber(5, 10)
			t.ok(n >= 5 and n < 10, "NextNumber range")
			local i = r:NextInteger(3, 6)
			t.ok(i >= 3 and i <= 6 and i == math.floor(i), "NextInteger range")
		end
		t.near(r:NextUnitVector().Magnitude, 1, 1e-6)
		local list = { 1, 2, 3, 4, 5, 6 }
		r:Shuffle(list)
		table.sort(list)
		t.eq(list, { 1, 2, 3, 4, 5, 6 })
		t.eq(Datatypes.typeof(r), "Random")
		t.throws(function()
			r:NextInteger(5, 1)
		end, "empty integer range")
	end)

	t.test("DateTime and typeof", function()
		local dt = Datatypes.DateTime.fromUnixTimestamp(0)
		t.eq(dt.UnixTimestamp, 0)
		t.ok(string.find(dt:ToIsoDate(), "^1970%-01%-01T00:00:00") ~= nil, dt:ToIsoDate())
		local later = Datatypes.DateTime.fromUnixTimestampMillis(1700000000123)
		t.eq(later.UnixTimestampMillis, 1700000000123)
		t.eq(later:ToUniversalTime().Year, 2023)
		t.eq(Datatypes.typeof(dt), "DateTime")
		t.eq(Datatypes.typeof(Vector3.zero), "Vector3")
		t.eq(Datatypes.typeof(5), "number")
		t.eq(Datatypes.typeof(makeCtx() and Instance.new("Part", makeCtx())), "Instance")
		local scheduler = Scheduler.new()
		local env = Datatypes.buildEnvDatatypes(scheduler)
		t.eq(env.typeof(Datatypes.TweenInfo.new(1)), "TweenInfo")
		t.eq(env.time(), 0)
		scheduler:step(1.5)
		t.near(env.time(), 1.5)
	end)

	-----------------------------------------------------------------------
	-- Signal
	-----------------------------------------------------------------------
	t.test("Signal connect / once / disconnect", function()
		local sig = Signal.new("Test")
		local calls, onceCalls = {}, 0
		local c = sig:Connect(function(...)
			table.insert(calls, { ... })
		end)
		sig:Once(function()
			onceCalls += 1
		end)
		t.eq(sig:GetConnectionCount(), 2)
		sig:Fire(1, "a")
		sig:Fire(2, "b")
		t.eq(#calls, 2)
		t.eq(calls[1], { 1, "a" })
		t.eq(onceCalls, 1)
		t.eq(sig:GetConnectionCount(), 1)
		c:Disconnect()
		t.eq(c.Connected, false)
		sig:Fire(3)
		t.eq(#calls, 2)
	end)

	t.test("Signal re-entrancy: connect/disconnect during Fire", function()
		local sig = Signal.new("Reentrant")
		local order = {}
		local second = sig:Connect(function()
			table.insert(order, "second")
		end)
		sig:Connect(function()
			table.insert(order, "first")
			second:Disconnect()
			sig:Connect(function()
				table.insert(order, "late")
			end)
		end)
		sig:Fire()
		t.eq(order, { "first" })
		sig:Fire()
		t.eq(order, { "first", "late", "first" }, "the newest listener runs first")
		t.ok(table.find(order, "late") ~= nil, "late handler runs on the next fire")
		t.ok(table.find(order, "second") == nil)
		-- recursive Fire from inside a handler terminates
		local depth = 0
		local rec = Signal.new("Rec")
		rec:Connect(function()
			depth += 1
			if depth < 3 then
				rec:Fire()
			end
		end)
		rec:Fire()
		t.eq(depth, 3)
	end)

	t.test("Signal:Wait resumes through the scheduler", function()
		local scheduler = Scheduler.new()
		local sig = Signal.new("Waiter", scheduler)
		local got
		scheduler:spawn(function()
			got = table.pack(sig:Wait())
		end)
		t.eq(got, nil)
		sig:Fire(42, "x")
		t.eq(got[1], 42)
		t.eq(got[2], "x")
		sig:Destroy()
		t.throws(function()
			sig:Wait()
		end)
		t.eq(sig:Connect(function() end).Connected, false)
	end)

	-----------------------------------------------------------------------
	-- Scheduler
	-----------------------------------------------------------------------
	t.test("Fidelity: task.delay(0) crosses a frame, runaway defer is dropped, big batches run, self-cancel errors", function()
		local errors = {}
		local s = Scheduler.new({ onError = function(err) table.insert(errors, tostring(err)) end })
		local task = s:makeTaskLib("test")
		local loops, ran, chain = 0, 0, 0
		local function loop() loops += 1 task.delay(0, loop) end
		loop()
		s:step(1 / 60)
		s:step(1 / 60)
		t.eq(loops, 3, "one iteration per frame")
		for _ = 1, 12000 do
			task.delay(0.01, function() ran += 1 end)
			task.defer(function() ran += 1 end)
		end
		s:step(1 / 60)
		t.eq(ran, 24000)
		local function defer() chain += 1 task.defer(defer) end
		defer()
		s:step(1 / 60)
		t.ok(chain > 50 and chain < 200 and errors[1]:find("re-entrancy", 1, true) ~= nil)
		local ok = true
		task.spawn(function() ok = pcall(task.cancel, coroutine.running()) end)
		t.eq(ok, false)
		local order = {}
		local second
		task.delay(0.5, function() table.insert(order, 1) task.cancel(second) end)
		second = task.delay(0.5, function() table.insert(order, 2) end)
		task.delay(0.5, function() table.insert(order, 3) end)
		s:step(1)
		t.eq(order, { 1, 3 }, "cancelling a due timer from an earlier one")
	end)

	t.test("Fidelity: Disconnect drops pending deferred calls, Once still runs", function()
		local s = Scheduler.new()
		local sig = Signal.new("Deferred", s, true)
		local log = {}
		local conn = sig:Connect(function() table.insert(log, "dropped") end)
		sig:Once(function() table.insert(log, "once") end)
		sig:Fire()
		conn:Disconnect()
		s:flushDeferred()
		t.eq(log, { "once" })
	end)

	t.test("Fidelity: AncestryChanged reports the instance that moved and bindables copy tables", function()
		local ctx = { scheduler = Scheduler.new() }
		local outer, middle, leaf = Instance.new("Folder", ctx), Instance.new("Folder", ctx), Instance.new("Part", ctx)
		leaf.Parent = middle
		middle.Parent = outer
		local child, parent = nil, "unset"
		leaf.AncestryChanged:Connect(function(c, p) child, parent = c, p end)
		middle.Parent = nil
		t.ok(child == middle and parent == nil)
		local bindable = Instance.new("BindableEvent", ctx)
		local sent, got = setmetatable({ v = 1 }, { __index = { method = true } }), nil
		bindable.Event:Connect(function(x) got = x end)
		bindable:Fire(sent)
		t.ok(got ~= sent and got.v == 1 and got.method == nil)
	end)

	t.test("Fidelity: Random matches Luau's PCG32 and neighbouring seeds differ", function()
		for _, seed in { 0, 1, 42, 123456789 } do
			math.randomseed(seed)
			local r = Datatypes.Random.new(seed)
			for _ = 1, 50 do
				t.eq(r:NextInteger(-5, 100000), math.random(-5, 100000))
				t.near(r:NextNumber(), math.random(), 1e-15)
			end
		end
		math.randomseed(os.time())
		local a, b = Datatypes.Random.new(1):NextNumber(), Datatypes.Random.new(2):NextNumber()
		t.ok(math.abs(a - b) > 0.01)
	end)

	t.test("Scheduler spawn/defer ordering", function()
		local s = Scheduler.new()
		local log = {}
		s:spawn(function()
			table.insert(log, "spawn")
		end)
		s:defer(function()
			table.insert(log, "defer")
		end)
		table.insert(log, "main")
		t.eq(log, { "spawn", "main" })
		s:step(0.1)
		t.eq(log, { "spawn", "main", "defer" })
		t.eq(s.frame, 1)
		t.near(s:clock(), 0.1)
	end)

	t.test("Scheduler delay / wait use the virtual clock", function()
		local s = Scheduler.new()
		local fired, waited = false, nil
		s:delay(0.5, function()
			fired = true
		end)
		s:spawn(function()
			waited = s:wait(1)
		end)
		s:step(0.3)
		t.ok(not fired)
		s:step(0.3)
		t.ok(fired)
		t.eq(waited, nil)
		s:step(0.4)
		t.near(waited, 1.0, 1e-6)
		-- ordering of equal deadlines follows insertion order
		local order = {}
		for i = 1, 3 do
			s:delay(1, function()
				table.insert(order, i)
			end)
		end
		s:step(1)
		t.eq(order, { 1, 2, 3 })
	end)

	t.test("Scheduler wait(0) always crosses a frame boundary", function()
		local s = Scheduler.new()
		local resumed = 0
		s:spawn(function()
			s:wait(0)
			resumed += 1
			s:wait(0)
			resumed += 1
		end)
		t.eq(resumed, 0)
		s:step(0.016)
		t.eq(resumed, 1)
		s:step(0.016)
		t.eq(resumed, 2)
	end)

	t.test("Scheduler cancel removes timers and reports errors", function()
		local errors = {}
		local s = Scheduler.new({
			onError = function(err)
				table.insert(errors, tostring(err))
			end,
		})
		local hit = false
		local th = s:delay(1, function()
			hit = true
		end)
		s:cancel(th)
		s:step(2)
		t.ok(not hit, "cancelled delay must not fire")
		s:spawn(function()
			error("boom")
		end)
		t.eq(#errors, 1)
		t.contains(errors[1], "boom")
		local lib = s:makeTaskLib("test")
		local viaLib = false
		lib.spawn(function()
			viaLib = true
		end)
		t.ok(viaLib)
	end)

	-----------------------------------------------------------------------
	-- Instance
	-----------------------------------------------------------------------
	t.test("Instance basics: hierarchy, attributes, tags, clone", function()
		local ctx = makeCtx()
		local model = Instance.new("Model", ctx)
		model.Name = "Root"
		local part = newPart(ctx, model, "P")
		t.eq(part.Parent, model)
		t.eq(part:GetFullName(), "Root.P")
		t.ok(part:IsDescendantOf(model))
		t.eq((part.IsDescendantOf :: any)("not an instance", model), false)
		t.ok(part:IsA("BasePart"))
		t.eq(model:FindFirstChild("P"), part)
		part:SetAttribute("Level", 3)
		t.eq(part:GetAttribute("Level"), 3)
		part:AddTag("Enemy")
		t.ok(part:HasTag("Enemy"))
		t.eq(part:GetTags(), { "Enemy" })
		local copy = model:Clone()
		t.ok(copy ~= model)
		t.eq(copy:FindFirstChild("P"):GetAttribute("Level"), 3)
		t.ok(copy:FindFirstChild("P"):HasTag("Enemy"))
		part:RemoveTag("Enemy")
		part:AddTag(false)
		part:Destroy()
		t.eq(model:FindFirstChild("P"), nil)
		t.eq(#part:GetTags(), 0)
		t.throws(function()
			local _ = part.NotARealMember
		end, "is not a valid member")
	end)

	t.test("WaitForChild yields, resolves when the child appears", function()
		local ctx = makeCtx()
		local model = Instance.new("Model", ctx)
		local found
		ctx.scheduler:spawn(function()
			found = model:WaitForChild("Late")
		end)
		t.eq(found, nil)
		local pending = ctx.scheduler:getPendingWaits()
		t.eq(#pending, 1)
		t.eq(pending[1].name, "Late")
		local late = Instance.new("Part", ctx)
		late.Parent = model
		late.Name = "Late"
		t.eq(found, nil, "it wakes after the code that parents or renames the child")
		ctx.scheduler:flushDeferred()
		t.eq(found, late)
		t.eq(#ctx.scheduler:getPendingWaits(), 0)
	end)

	t.test("WaitForChild timeout returns nil and clears the pending wait", function()
		local ctx = makeCtx()
		local model = Instance.new("Model", ctx)
		local done, result = false, "unset"
		ctx.scheduler:spawn(function()
			result = model:WaitForChild("Never", 2)
			done = true
		end)
		t.eq(#ctx.scheduler:getPendingWaits(), 1)
		ctx.scheduler:step(1)
		t.ok(not done)
		t.eq(#ctx.scheduler:getPendingWaits(), 1)
		ctx.scheduler:step(1.5)
		t.ok(done)
		t.eq(result, nil)
		t.eq(#ctx.scheduler:getPendingWaits(), 0)
		-- an already-present child returns immediately
		local c = Instance.new("Folder", ctx)
		c.Name = "Now"
		c.Parent = model
		t.eq(model:WaitForChild("Now"), c)
		t.eq(model:WaitForChild("Missing", 0), nil)
	end)

	t.test("PivotTo moves every part and GetBoundingBox spans them", function()
		local ctx = makeCtx()
		local model = Instance.new("Model", ctx)
		local a = newPart(ctx, model, "A", Vector3.new(0, 0, 0))
		local b = newPart(ctx, model, "B", Vector3.new(10, 0, 0))
		model.PrimaryPart = a
		local _, size = model:GetBoundingBox()
		t.vec(size, 12, 2, 2)
		model:PivotTo(CFrame.new(0, 5, 0))
		t.vec(a.Position, 0, 5, 0)
		t.vec(b.Position, 10, 5, 0)
		local box, boxSize = model:GetBoundingBox()
		t.vec(boxSize, 12, 2, 2)
		t.vec(box.Position, 5, 5, 0)
		-- no PrimaryPart: pivot defaults to the bounding-box centre
		local free = Instance.new("Model", ctx)
		local p = newPart(ctx, free, "Only", Vector3.new(4, 1, 4))
		t.vec(free:GetPivot().Position, 4, 1, 4)
		free:PivotTo(CFrame.new(0, 10, 0))
		t.vec(p.Position, 0, 10, 0)
		-- rotation about the pivot
		model:PivotTo(CFrame.new(0, 5, 0) * CFrame.Angles(0, math.rad(90), 0))
		t.vec(a.Position, 0, 5, 0)
		t.near(math.abs(b.Position.Z), 10, 1e-3)
		t.near(b.Position.X, 0, 1e-3)
	end)

	t.test("Humanoid:TakeDamage and Died", function()
		local ctx = makeCtx()
		local hum = Instance.new("Humanoid", ctx)
		local died, healthEvents = 0, {}
		hum.Died:Connect(function()
			died += 1
		end)
		hum.HealthChanged:Connect(function(h)
			table.insert(healthEvents, h)
		end)
		hum:TakeDamage(30)
		t.eq(hum.Health, 70)
		t.eq(died, 0)
		hum:TakeDamage(500)
		t.eq(hum.Health, 0, "health clamps at zero")
		ctx.scheduler:flushDeferred()
		t.eq(died, 1)
		hum:TakeDamage(10)
		t.eq(died, 1, "Died fires once")
		t.eq(healthEvents[1], 70)
		t.eq(healthEvents[2], 0)
	end)

	t.test("Camera:WorldToViewportPoint and ViewportPointToRay", function()
		local ctx = makeCtx()
		local cam = Instance.new("Camera", ctx)
		cam.CFrame = CFrame.lookAt(Vector3.new(0, 0, 10), Vector3.zero)
		cam.ViewportSize = Vector2.new(1280, 720)
		cam.FieldOfView = 70
		local center, onScreen = cam:WorldToViewportPoint(Vector3.zero)
		t.near(center.X, 640, 1e-2)
		t.near(center.Y, 360, 1e-2)
		t.near(center.Z, 10, 1e-3)
		t.ok(onScreen)
		local right = cam:WorldToViewportPoint(Vector3.new(2, 0, 0))
		t.ok(right.X > 640, "world +X appears right of centre")
		local above = cam:WorldToViewportPoint(Vector3.new(0, 2, 0))
		t.ok(above.Y < 360, "world +Y appears above centre (smaller screen Y)")
		local _, farRight = cam:WorldToViewportPoint(Vector3.new(1000, 0, 0))
		t.ok(not farRight)
		local behind, behindOn = cam:WorldToViewportPoint(Vector3.new(0, 0, 20))
		t.ok(behind.Z < 0 and not behindOn, "points behind the camera are off screen")
		local ray = cam:ViewportPointToRay(640, 360)
		t.vec(ray.Direction.Unit, 0, 0, -1)
		t.vec(ray.Origin, 0, 0, 10)
		local target = Vector3.new(3, 2, 0)
		local vp = cam:WorldToViewportPoint(target)
		local back = cam:ViewportPointToRay(vp.X, vp.Y)
		local expected = (target - cam.CFrame.Position).Unit
		t.near(back.Direction.Unit:Dot(expected), 1, 1e-4, "round trip")
	end)

	t.test("Profiler counts script work, not engine sweeps", function()
		local physics = Physics.new()
		local ctx = makeCtx({ physicsProvider = physics })
		local ws = Instance.new("Workspace", ctx)
		for i = 1, 3 do
			newPart(ctx, ws, "P" .. i, Vector3.new(i * 5, 1, 0))
		end
		local floor = newPart(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		t.ok(floor ~= nil)
		t.eq(ctx.profiler.instancesCreated, 5)
		for _ = 1, 10 do
			physics:step(ws, 1 / 60)
		end
		physics:getPartBoundsInBox(ws, CFrame.new(0, 0, 0), Vector3.new(50, 50, 50))
		physics:raycast(ws, Vector3.new(0, 10, 0), Vector3.new(0, -20, 0))
		ws:_rawDescendants()
		t.eq(ctx.profiler.getDescendants or 0, 0, "engine sweeps must not count as GetDescendants")
		t.eq(ctx.profiler.raycasts or 0, 0, "direct physics queries must not count as script raycasts")
		t.eq(#ws:GetDescendants(), 4)
		t.eq(ctx.profiler.getDescendants, 1)
		local hit = ws:Raycast(Vector3.new(5, 10, 0), Vector3.new(0, -20, 0))
		t.ok(hit ~= nil)
		t.eq(hit.Instance.Name, "P1")
		t.eq(ctx.profiler.raycasts, 1)
		Instance.new("Part", ctx)
		t.eq(ctx.profiler.instancesCreated, 6)
	end)

	local function simEnv()
		local scheduler = Scheduler.new({ epoch = 1000000 })
		return Datatypes.buildEnvDatatypes(scheduler, {}), scheduler
	end

	t.test("env.vector: variadic min/max, zero-safe signed angle, lerp and Vector3 interop", function()
		local env = simEnv()
		local vector = env.vector
		local a, b, c = vector.create(1, 5, -2), vector.create(4, 2, 0), vector.create(-1, 9, 3)
		t.vec(vector.min(a), 1, 5, -2)
		t.vec(vector.min(a, b), 1, 2, -2)
		t.vec(vector.min(a, b, c), -1, 2, -2)
		t.vec(vector.max(a), 1, 5, -2)
		t.vec(vector.max(a, b, c), 4, 9, 3)
		t.eq(vector.angle(vector.zero, a), 0, "zero vector must not produce NaN")
		t.near(vector.angle(Vector3.xAxis, Vector3.yAxis), math.pi / 2)
		t.near(vector.angle(Vector3.xAxis, Vector3.yAxis, Vector3.zAxis), math.pi / 2)
		t.near(vector.angle(Vector3.xAxis, Vector3.yAxis, -Vector3.zAxis), -math.pi / 2)
		t.vec(vector.lerp(Vector3.zero, vector.create(2, 4, 6), 0.5), 1, 2, 3)
		t.vec(vector.create(1, 1, 1) + Vector3.new(1, 2, 3), 2, 3, 4)
		t.near(vector.dot(Vector3.new(1, 2, 3), vector.create(4, 5, 6)), 32)
	end)

	t.test("virtual epoch: os.time and DateTime.now advance with scheduler:step", function()
		local env, scheduler = simEnv()
		t.eq(env.os.time(), 1000000)
		local before = env.DateTime.now().UnixTimestampMillis
		scheduler:step(5.5)
		t.eq(env.os.time(), 1000005)
		t.eq(env.DateTime.now().UnixTimestampMillis - before, 5500)
	end)

	t.test("SignalBehavior Deferred queues listeners until flushDeferred", function()
		local scheduler = Scheduler.new()
		local signal = Signal.new("Deferred", scheduler, "Deferred")
		local got = {}
		signal:Connect(function(value)
			table.insert(got, value)
		end)
		signal:Fire(1)
		t.eq(#got, 0, "listener must not run inside Fire")
		scheduler:flushDeferred()
		t.eq(got, { 1 })
	end)

	t.test("unimplemented real members raise [rbxsim-gap] into simGaps; typos do not", function()
		local ctx = makeCtx()
		local part = newPart(ctx, nil, "P")
		t.throws(function()
			return part.SubtractAsync
		end, "[rbxsim-gap]")
		pcall(function()
			return part.SubtractAsync
		end)
		local gap = ctx.simGaps["Part:SubtractAsync"]
		t.ok(gap, "gap recorded")
		t.eq(gap.count, 2)
		t.eq(gap.member, "SubtractAsync")
		t.throws(function()
			return part.DefinitelyNotAMember
		end, "not a valid member")
		t.eq(ctx.simGaps["Part:DefinitelyNotAMember"], nil)
	end)

	t.test("NumberSequence and ColorSequence preserve both endpoints and native overloads", function()
		local env = Datatypes.buildEnvDatatypes(Scheduler.new())
		for _, spec in { { env.NumberSequence, 0, 1 }, { env.ColorSequence, Color3.new(1,0,0), Color3.new(0,0,1) } } do
			local sequence, a, b = table.unpack(spec)
			local points = sequence.new(a, b).Keypoints
			t.eq(#points, 2)
			t.eq({points[1].Time, points[1].Value, points[2].Time, points[2].Value}, {0, a, 1, b})
			t.eq(sequence.new(a).Keypoints[2].Value, a)
			t.eq(sequence.new(points).Keypoints[2].Value, b)
		end
	end)

	local function trackWithBoundaries(looped)
		local ctx = makeCtx()
		local rig = Instance.new("Model", ctx)
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local sequence = Instance.new("KeyframeSequence", ctx)
		sequence.Loop = looped
		for i, name in {"Start", "Mid", "End"} do
			local frame = Instance.new("Keyframe", ctx)
			frame.Time, frame.Name, frame.Parent = (i - 1) / 2, name, sequence
			local marker = Instance.new("KeyframeMarker", ctx)
			marker.Name, marker.Value, marker.Parent = "Boundary", name, frame
		end
		local track = controller:LoadAnimation(sequence)
		local frames, markers, loops = {}, {}, {}
		track.KeyframeReached:Connect(function(name) table.insert(frames, name) end)
		track:GetMarkerReachedSignal("Boundary"):Connect(function(name) table.insert(markers, name) end)
		track.DidLoop:Connect(function() table.insert(loops, track.TimePosition) end)
		return track, function(dt) Instance.stepAnimations(ctx, dt) end, frames, markers, loops
	end

	t.test("AnimationTrack fires the time-zero event once per forward wrap", function()
		for _, case in {
			{1, 0, 1, {"Start", "Mid", "End"}},
			{2, 0, 2, {"Start", "Mid", "End", "Mid", "End", "Start"}},
			{2.5, .5, 2, {"Start", "Mid", "End", "Mid", "End", "Start", "Mid"}},
			{.5, .5, 0, {"Start", "Mid"}},
		} do
			local track, step, frames, markers, loops = trackWithBoundaries(true)
			track:Play(0)
			step(case[1])
			t.eq(track.TimePosition, case[2])
			t.eq(#loops, case[3])
			t.eq(frames, case[4])
			t.eq(markers, frames)
			local split, stepHalf, splitFrames, splitMarkers, splitLoops = trackWithBoundaries(true)
			split:Play(0)
			for _ = 1, case[1]*2 do stepHalf(.5) end
			t.eq(split.TimePosition, track.TimePosition)
			t.eq(splitFrames, frames)
			t.eq(splitMarkers, markers)
			t.eq(splitLoops, loops)
		end
		local track, step, frames, markers, loops = trackWithBoundaries(true)
		track:Play(0)
		track.TimePosition = .75
		step(.25)
		step(.25)
		t.eq(loops, {0})
		t.eq(frames, {"End", "Start"})
		t.eq(markers, frames)
	end)

	t.test("AnimationTrack fires reverse keyframes and markers in order across exact and partial wraps", function()
		local track, step, frames, markers, loops = trackWithBoundaries(true)
		track:Play(0, 1, -1)
		track.TimePosition = 1
		step(2)
		t.eq(loops, {1, 1})
		t.eq(frames, {"Mid", "Start", "End", "Mid", "Start", "End"})
		t.eq(markers, frames)
		t.eq(track.TimePosition, 0)
		table.clear(frames)
		table.clear(markers)
		step(0)
		step(.75)
		t.eq(#loops, 2)
		t.eq(frames, {"Mid"})
		t.eq(markers, frames)
		t.eq(track.TimePosition, .25)
		step(.5)
		t.eq(#loops, 3)
		t.eq(markers, {"Mid", "Start", "End"})
		t.eq(track.TimePosition, .75)
		step(150.25)
		t.eq(#loops, 103)
		t.eq(track.TimePosition, .5)
		local once, advance, singleFrames, singleMarkers, singleLoops = trackWithBoundaries(false)
		once:Play(0, 1, -1)
		once.TimePosition = 1
		advance(1.5)
		t.eq(singleFrames, {"Mid", "Start"})
		t.eq(singleMarkers, singleFrames)
		t.eq(singleLoops, {})
		t.eq(once.IsPlaying, false)
		t.eq(once.TimePosition, 0)
		local seeking, tick = trackWithBoundaries(true)
		seeking:Play(0, 1, -1)
		seeking.TimePosition = 1
		tick(1)
		seeking:AdjustSpeed(0)
		seeking.TimePosition = .5
		tick(.1)
		t.eq(seeking.TimePosition, .5)
	end)

	t.test("Humanoid:GetAppliedDescription returns an independent description", function()
		local ctx = makeCtx()
		local humanoid = Instance.new("Humanoid", ctx)
		local default = humanoid:GetAppliedDescription()
		t.eq(default.ClassName, "HumanoidDescription")
		t.eq(default.Parent, nil)
		default.Shirt = 20
		t.ok(humanoid:GetAppliedDescription().Shirt ~= 20)
		default.Parent = humanoid
		local applied = humanoid:GetAppliedDescription()
		t.eq(applied.Parent, nil)
		t.eq(applied.Shirt, 20)
		applied.Shirt = 40
		t.eq(humanoid:GetAppliedDescription().Shirt, 20)
	end)

	t.test("AnimationTrack blends poses by priority, fires markers, loops and ends after its stop fade", function()
		local ctx = makeCtx()
		local rig = Instance.new("Model", ctx)
		local root = newPart(ctx, rig, "Root")
		local arm = newPart(ctx, rig, "Arm")
		local motor = Instance.new("Motor6D", ctx)
		motor.Part0, motor.Part1, motor.Parent = root, arm, rig
		local function clip(priority, loop, endY)
			local sequence = Instance.new("KeyframeSequence", ctx)
			sequence.Priority, sequence.Loop = priority, loop
			for _, spec in { { 0, "Keyframe", 0 }, { 1, "Hit", endY } } do
				local frame = Instance.new("Keyframe", ctx)
				frame.Time, frame.Name, frame.Parent = spec[1], spec[2], sequence
				local pose = Instance.new("Pose", ctx)
				pose.Name, pose.CFrame, pose.Parent = "Arm", CFrame.new(0, spec[3], 0), frame
			end
			local marker = Instance.new("KeyframeMarker", ctx)
			marker.Name, marker.Value, marker.Parent = "Swing", "go", sequence:FindFirstChild("Hit")
			return sequence
		end
		local controller = Instance.new("AnimationController", ctx)
		controller.Parent = rig
		local function load(sequence)
			return controller:LoadAnimation(sequence)
		end
		local track = load(clip(Enum.AnimationPriority.Movement, true, 4))
		local markers, reached, loops = {}, {}, 0
		track:GetMarkerReachedSignal("Swing"):Connect(function(v)
			table.insert(markers, v)
		end)
		track.KeyframeReached:Connect(function(name)
			table.insert(reached, name)
		end)
		track.DidLoop:Connect(function()
			loops += 1
		end)
		local function step(seconds)
			Instance.stepAnimations(ctx, seconds)
		end
		track:Play(0)
		step(0.5)
		t.near(motor.Transform.Position.Y, 2, 1e-4, "linear pose interpolation")
		step(0.75)
		t.eq(loops, 1)
		t.eq(markers, { "go" })
		t.eq(reached, { "Hit" })

		local action = load(clip(Enum.AnimationPriority.Action, true, 10))
		action:Play(0)
		step(0.25)
		t.near(motor.Transform.Position.Y, 2.5, 1e-4, "higher priority wins the joint")
		action:AdjustWeight(0.5, 0)
		step(0)
		t.near(motor.Transform.Position.Y, 1.25, 1e-4, "weight scales toward identity")

		action:Stop(0)
		t.near(motor.Transform.Position.Y, 2, 1e-4, "remaining movement track resumes immediately")
		local ended = 0
		track.Ended:Connect(function()
			ended += 1
		end)
		track:Stop(0.2)
		t.eq(ended, 0, "Ended waits for the fade")
		ctx.scheduler:step(0.25)
		t.eq(ended, 1)
		t.eq(motor.Transform, CFrame.identity)
		track.TimePosition = 0
		track:Play(0, 1, 32)
		step(0.1)
		t.near(track.TimePosition, 0.2, 1e-5)
		t.eq({ loops, #markers, #reached }, { 4, 4, 4 }, "three more cycles in one step")
		t.ok(motor.Transform.Position.Y > 0)
		track:Stop(0)
		t.eq(motor.Transform, CFrame.identity, "last track resets immediately")
		motor.Transform = CFrame.new(0, 3, 0)
		step(0)
		t.eq(motor.Transform.Position.Y, 3, "manual pose is no longer owned by animation")
	end)

	t.test("A moved part has its new Position however it is read", function()
		local ctx = makeCtx()
		local ws = Instance.new("Workspace", ctx)
		local part = newPart(ctx, ws, "Moved", Vector3.new(1, 2, 3))
		local function listed(inst)
			for key, value in inst.__props do
				if key == "Position" then return value end
			end
			return nil
		end
		ws:BulkMoveTo({ part }, { CFrame.new(4, 5, 6) }, Enum.BulkMoveMode.FireCFrameChanged)
		local copy = part:Clone()
		t.eq(listed(copy), Vector3.new(4, 5, 6))
		t.eq(part.Position, Vector3.new(4, 5, 6))
		part.CFrame = CFrame.new(7, 8, 9)
		part.Orientation = Vector3.new(0, 90, 0)
		t.eq(part.Position, Vector3.new(7, 8, 9))
		part.CFrame = CFrame.new(1, 1, 1)
		t.eq(listed(part), Vector3.new(1, 1, 1))
		part.CFrame = CFrame.new(3, 3, 3)
		part.Position += Vector3.new(1, 0, 0)
		t.eq(part.CFrame.Position, Vector3.new(4, 3, 3))
		t.eq(copy.Position, Vector3.new(4, 5, 6))
	end)

	t.test("A list forgets a row that moves to another ScreenGui", function()
		local ctx = makeCtx({ layoutProvider = GuiLayout.new(), vmRole = "client", viewport = Vector2.new(800, 600) })
		local function add(class, parent)
			local inst = Instance.new(class, ctx)
			inst.Parent = parent
			return inst
		end
		ctx.playerGui = add("PlayerGui")
		local first, second = add("ScreenGui", ctx.playerGui), add("ScreenGui", ctx.playerGui)
		local from, to = add("UIListLayout", first), add("UIListLayout", second)
		local row = add("Frame", first)
		row.Size = roblox.UDim2.fromOffset(50, 20)
		local function heights(a, b)
			t.eq(from.AbsoluteContentSize.Y, a)
			t.eq(to.AbsoluteContentSize.Y, b)
		end
		heights(20, 0)
		row.Parent = second
		heights(0, 20)
		local folder = add("Folder", first)
		row.Parent = folder
		heights(20, 0)
		folder.Parent = nil
		heights(0, 0)
	end)
end
