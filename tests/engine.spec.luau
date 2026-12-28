--!nonstrict
local fs = require("@lune/fs")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")

local Datatypes = require("../src/core/Datatypes")
local Instance = require("../src/core/Instance")
local Physics = require("../src/engine/Physics")
local Loader = require("../src/engine/ProjectLoader")
local Scheduler = require("../src/core/Scheduler")
local SimWorld = require("../src/engine/SimWorld")
local TweenEngine = require("../src/engine/TweenEngine")
local GeomAudit = require("../src/engine/GeomAudit")

local Vector2, Vector3, Color3 = Datatypes.Vector2, Datatypes.Vector3, roblox.Color3
local CFrame = Datatypes.CFrame
local Enum = Datatypes.Enum

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function makeEnv()
	local physics = Physics.new()
	local ctx = { scheduler = Scheduler.new(), profiler = {}, physicsProvider = physics, vmId = "engine-test" }
	local ws = Instance.new("Workspace", ctx)
	ctx.workspace = ws
	return ctx, ws, physics
end

local function part(ctx, ws, name, pos, size, anchored)
	local p = Instance.new("Part", ctx)
	p.Name = name
	p.Size = size or Vector3.new(2, 2, 2)
	p.Position = pos or Vector3.zero
	p.Anchored = if anchored == nil then true else anchored
	p.Parent = ws
	return p
end

local function names(list)
	local out = {}
	for _, p in list do
		table.insert(out, p.Name)
	end
	table.sort(out)
	return out
end

local function tempDir(label: string): string
	local base = string.gsub(process.env.TEMP or process.env.TMP or ".", "\\", "/")
	return string.format("%s/rbxsim_%s_%d_%d", base, label, os.time(), math.random(1, 1e6))
end

local function writeFiles(root: string, files: { [string]: string })
	for rel, content in files do
		local full = root .. "/" .. rel
		local dir = string.match(full, "^(.*)/[^/]+$")
		fs.writeDir(dir)
		fs.writeFile(full, content)
	end
end

local ROJO_PROJECT = [[{
  "name": "EngineSpec",
  "tree": {
    "$className": "DataModel",
    "ServerScriptService": { "$className": "ServerScriptService", "$path": "src/server" },
    "ReplicatedStorage": { "$className": "ReplicatedStorage", "$path": "src/shared" },
    "Workspace": {
      "$className": "Workspace",
      "Beacon": { "$className": "Part", "$properties": { "Anchored": true }, "$attributes": { "Kind": "static" } }
    }
  }
}]]

local function withProject(files: { [string]: string }, fn: (string) -> ())
	local root = tempDir("proj")
	writeFiles(root, files)
	local ok, err = pcall(fn, root)
	pcall(fs.removeDir, root)
	if not ok then
		error(err, 0)
	end
end

local ALL_SERVICES = {
	"Workspace", "ReplicatedStorage", "ServerScriptService", "ServerStorage", "StarterGui", "StarterPack",
	"StarterPlayer", "Lighting", "SoundService", "RunService", "Players", "CollectionService", "TweenService",
	"UserInputService", "ContextActionService", "GuiService", "Debris", "PhysicsService", "HttpService",
	"TextService", "DataStoreService", "MemoryStoreService", "MarketplaceService", "TeleportService",
	"AssetService", "InsertService", "ContentProvider", "GroupService", "PolicyService", "BadgeService",
	"AnalyticsService", "UserService", "Stats", "ScriptContext",
	"AvatarEditorService", "MessagingService",
}

return function(t)
	-----------------------------------------------------------------------
	-- Physics: queries
	-----------------------------------------------------------------------
	t.test("Physics raycast: block hit position, normal and distance", function()
		local ctx, ws, physics = makeEnv()
		part(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		local hit = physics:raycast(ws, Vector3.new(0, 10, 0), Vector3.new(0, -20, 0))
		t.ok(hit ~= nil, "ray should hit the floor")
		t.eq(hit.Instance.Name, "Floor")
		t.vec(hit.Position, 0, 0, 0)
		t.vec(hit.Normal, 0, 1, 0)
		t.near(hit.Distance, 10, 1e-3)
		t.eq(physics:raycast(ws, Vector3.new(0, 10, 0), Vector3.new(0, 20, 0)), nil, "ray pointing away misses")
		t.eq(physics:raycast(ws, Vector3.new(200, 10, 0), Vector3.new(0, -20, 0)), nil, "ray beside the floor misses")
	end)

	t.test("Physics raycast: rotated OBB uses the oriented faces", function()
		local ctx, ws, physics = makeEnv()
		local box = part(ctx, ws, "Rot", Vector3.zero, Vector3.new(4, 4, 4))
		box.CFrame = CFrame.Angles(0, math.rad(45), 0)
		-- head-on at a corner: reaches half the face diagonal 2*sqrt(2)
		local corner = physics:raycast(ws, Vector3.new(-10, 0, 0), Vector3.new(20, 0, 0))
		t.ok(corner ~= nil)
		t.near(corner.Distance, 10 - 2 * math.sqrt(2), 1e-2)
		-- off-centre ray enters through a slanted face
		local hit = physics:raycast(ws, Vector3.new(-10, 0, 1), Vector3.new(20, 0, 0))
		t.ok(hit ~= nil)
		local localPos = box.CFrame:PointToObjectSpace(hit.Position)
		t.near(math.abs(localPos.X), 2, 1e-2, "hit lies on a local X face")
		t.vec(hit.Normal, -math.sqrt(0.5), 0, math.sqrt(0.5), 1e-2)
		-- an axis-aligned AABB test would have hit at x=-2; the true hit is further in
		t.ok(hit.Position.X > -2 + 0.1, "not an AABB hit")
	end)

	t.test("Physics raycast: ball and cylinder shapes", function()
		local ctx, ws, physics = makeEnv()
		local ball = part(ctx, ws, "Ball", Vector3.zero, Vector3.new(4, 4, 4))
		ball.Shape = roblox.Enum.PartType.Ball
		local hit = physics:raycast(ws, Vector3.new(-10, 0, 0), Vector3.new(20, 0, 0))
		t.vec(hit.Position, -2, 0, 0, 1e-3)
		t.vec(hit.Normal, -1, 0, 0, 1e-3)
		-- a corner-grazing ray hits the AABB but misses the sphere
		t.eq(physics:raycast(ws, Vector3.new(-10, 1.9, 1.9), Vector3.new(20, 0, 0)), nil, "sphere misses AABB corner")
		ball:Destroy()

		local cyl = part(ctx, ws, "Cyl", Vector3.zero, Vector3.new(4, 4, 4))
		cyl.Shape = roblox.Enum.PartType.Cylinder
		local top = physics:raycast(ws, Vector3.new(0, 10, 0), Vector3.new(0, -20, 0))
		t.vec(top.Position, 0, 2, 0, 1e-3)
		t.vec(top.Normal, 0, 1, 0, 1e-3)
		local cap = physics:raycast(ws, Vector3.new(-10, 0, 0), Vector3.new(20, 0, 0))
		t.vec(cap.Position, -2, 0, 0, 1e-3)
		t.vec(cap.Normal, -1, 0, 0, 1e-3)
		local graze = physics:raycast(ws, Vector3.new(0, 10, 1.9), Vector3.new(0, -20, 0))
		t.near(graze.Position.Y, math.sqrt(4 - 1.9 * 1.9), 1e-3, "height follows the circular profile")
		t.eq(physics:raycast(ws, Vector3.new(0, 10, 2.5), Vector3.new(0, -20, 0)), nil)
	end)

	t.test("Physics raycast: filters, CanQuery and collision groups", function()
		local ctx, ws, physics = makeEnv()
		local upper = part(ctx, ws, "Upper", Vector3.new(0, 5, 0))
		local lower = part(ctx, ws, "Lower", Vector3.new(0, 0, 0))
		local origin, dir = Vector3.new(0, 20, 0), Vector3.new(0, -40, 0)
		t.eq(physics:raycast(ws, origin, dir).Instance, upper)
		local exclude = Datatypes.RaycastParams.new()
		exclude.FilterDescendantsInstances = { upper }
		t.eq(physics:raycast(ws, origin, dir, exclude).Instance, lower)
		local include = Datatypes.RaycastParams.new()
		include.FilterType = roblox.Enum.RaycastFilterType.Include
		include.FilterDescendantsInstances = { lower }
		t.eq(physics:raycast(ws, origin, dir, include).Instance, lower)
		upper.CanQuery = false
		t.eq(physics:raycast(ws, origin, dir).Instance, lower, "CanQuery=false is invisible to queries")
		upper.CanQuery = true
		upper.CanCollide = false
		local respect = Datatypes.RaycastParams.new()
		respect.RespectCanCollide = true
		t.eq(physics:raycast(ws, origin, dir, respect).Instance, lower, "RespectCanCollide skips non-colliding parts")

		physics:registerCollisionGroup("Ghosts")
		physics:collisionGroupSetCollidable("Ghosts", "Default", false)
		upper.CanCollide = true
		upper.CollisionGroup = "Ghosts"
		local ghostParams = Datatypes.RaycastParams.new()
		ghostParams.CollisionGroup = "Default"
		t.eq(physics:raycast(ws, origin, dir, ghostParams).Instance, lower, "non-collidable group is skipped")
		ghostParams.CollisionGroup = "Ghosts"
		t.eq(physics:raycast(ws, origin, dir, ghostParams).Instance, upper, "same group still collides")
	end)

	t.test("GetPartBoundsInBox / InRadius / GetPartsInPart", function()
		local ctx, ws, physics = makeEnv()
		part(ctx, ws, "A", Vector3.new(0, 0, 0))
		part(ctx, ws, "B", Vector3.new(10, 0, 0))
		part(ctx, ws, "C", Vector3.new(20, 0, 0))
		t.eq(names(physics:getPartBoundsInBox(ws, CFrame.new(0, 0, 0), Vector3.new(4, 4, 4))), { "A" })
		t.eq(names(physics:getPartBoundsInBox(ws, CFrame.new(10, 0, 0), Vector3.new(24, 4, 4))), { "A", "B", "C" })
		t.eq(#physics:getPartBoundsInBox(ws, CFrame.new(0, 50, 0), Vector3.new(4, 4, 4)), 0)
		t.eq(names(physics:getPartBoundsInRadius(ws, Vector3.zero, 5)), { "A" })
		t.eq(names(physics:getPartBoundsInRadius(ws, Vector3.zero, 11)), { "A", "B" })
		local limited = Datatypes.OverlapParams.new()
		limited.MaxParts = 1
		t.eq(#physics:getPartBoundsInRadius(ws, Vector3.zero, 100, limited), 1)
		local probe = part(ctx, ws, "Probe", Vector3.new(10, 0, 0), Vector3.new(3, 3, 3))
		t.eq(names(physics:getPartsInPart(ws, probe)), { "B" }, "probe excludes itself")
		local excluding = Datatypes.OverlapParams.new()
		excluding.FilterDescendantsInstances = { ws:FindFirstChild("B") }
		t.eq(#physics:getPartsInPart(ws, probe, excluding), 0)
		-- the Instance-level API routes through the same provider
		t.eq(names(ws:GetPartBoundsInRadius(Vector3.zero, 5)), { "A" })
	end)

	t.test("Collision group registry", function()
		local _, _, physics = makeEnv()
		t.ok(physics:isCollisionGroupRegistered("Default"))
		physics:registerCollisionGroup("Players")
		physics:registerCollisionGroup("Enemies")
		t.ok(physics:collisionGroupsAreCollidable("Players", "Enemies"), "collidable by default")
		physics:collisionGroupSetCollidable("Players", "Enemies", false)
		t.ok(not physics:collisionGroupsAreCollidable("Players", "Enemies"))
		t.ok(not physics:collisionGroupsAreCollidable("Enemies", "Players"), "symmetric")
		t.ok(physics:collisionGroupsAreCollidable("Players", "Default"))
		local groups = {}
		for _, g in physics:getRegisteredCollisionGroups() do
			groups[g.name] = true
		end
		t.ok(groups.Default and groups.Players and groups.Enemies)
		physics:unregisterCollisionGroup("Enemies")
		t.ok(not physics:isCollisionGroupRegistered("Enemies"))
		t.throws(function()
			physics:registerCollisionGroup("")
		end)
	end)

	-----------------------------------------------------------------------
	-- Physics: simulation
	-----------------------------------------------------------------------
	t.test("Gravity pulls unanchored parts onto the floor and stops there", function()
		local ctx, ws, physics = makeEnv()
		part(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		local ball = part(ctx, ws, "Falling", Vector3.new(0, 10, 0), Vector3.new(2, 2, 2), false)
		physics:step(ws, 1 / 60)
		t.ok(ball.Position.Y < 10, "moved downwards on the first step")
		for _ = 1, 119 do
			physics:step(ws, 1 / 60)
		end
		t.ok(ball.Position.Y >= 0.99 and ball.Position.Y <= 1.06, "rests on the floor, got " .. ball.Position.Y)
		t.ok(ball.AssemblyLinearVelocity.Y <= 1e-3, "no residual downward velocity")
		local rest = ball.Position.Y
		for _ = 1, 30 do
			physics:step(ws, 1 / 60)
		end
		t.near(ball.Position.Y, rest, 1e-3, "stays at rest")
		-- anchored parts never move
		local anchored = part(ctx, ws, "Anchored", Vector3.new(30, 10, 0))
		physics:step(ws, 1 / 60)
		t.near(anchored.Position.Y, 10, 1e-6)
	end)

	t.test("WeldConstraint keeps relative offset while falling", function()
		local ctx, ws, physics = makeEnv()
		part(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		local a = part(ctx, ws, "A", Vector3.new(0, 10, 0), Vector3.new(2, 2, 2), false)
		local b = part(ctx, ws, "B", Vector3.new(0, 13, 0), Vector3.new(2, 2, 2), false)
		local weld = Instance.new("WeldConstraint", ctx)
		weld.Part0, weld.Part1 = a, b
		weld.Parent = a
		for _ = 1, 150 do
			physics:step(ws, 1 / 60)
			t.near((b.Position - a.Position).Magnitude, 3, 1e-2, "weld offset every frame")
		end
		t.near(a.Position.Y, 1, 0.07)
		t.near(b.Position.Y, 4, 0.07)
	end)

	t.test("Motor6D drives Part1 from Part0 with C0 / Transform / C1", function()
		local ctx, ws, physics = makeEnv()
		local root = part(ctx, ws, "Root", Vector3.zero)
		local arm = part(ctx, ws, "Arm", Vector3.new(0, 50, 0), Vector3.new(1, 2, 1), false)
		local motor = Instance.new("Motor6D", ctx)
		motor.Part0, motor.Part1 = root, arm
		motor.C0 = CFrame.new(0, 2, 0)
		motor.Parent = root
		physics:step(ws, 1 / 60)
		t.vec(arm.Position, 0, 2, 0)
		motor.Transform = CFrame.Angles(0, math.rad(90), 0)
		physics:step(ws, 1 / 60)
		t.vec(arm.CFrame.LookVector, -1, 0, 0, 1e-3)
		root.Position = Vector3.new(5, 0, 0)
		physics:step(ws, 1 / 60)
		t.vec(arm.Position, 5, 2, 0)
	end)

	-----------------------------------------------------------------------
	-- TweenService
	-----------------------------------------------------------------------
	t.test("Easing styles: endpoints, midpoints and directions", function()
		local ease = TweenEngine.ease
		for _, style in { "Linear", "Sine", "Quad", "Cubic", "Quart", "Quint", "Exponential", "Circular", "Back", "Elastic", "Bounce" } do
			for _, dir in { "In", "Out", "InOut" } do
				t.near(ease(style, dir, 0), 0, 1e-6, style .. dir .. " at 0")
				t.near(ease(style, dir, 1), 1, 1e-6, style .. dir .. " at 1")
			end
		end
		t.near(ease("Linear", "In", 0.3), 0.3)
		t.near(ease("Quad", "In", 0.5), 0.25)
		t.near(ease("Quad", "Out", 0.5), 0.75)
		t.near(ease("Quad", "InOut", 0.5), 0.5)
		t.near(ease("Cubic", "In", 0.5), 0.125)
		t.near(ease("Sine", "InOut", 0.5), 0.5)
		t.ok(ease("Back", "In", 0.2) < 0, "Back undershoots")
		t.ok(ease("Back", "Out", 0.8) > 1, "Back overshoots")
		t.near(ease("Bounce", "Out", 0.5), 0.765625, 1e-6)
		t.near(ease("Quad", "Out", 2), 1, 1e-6, "clamped above 1")
		t.near(ease("Quad", "Out", -1), 0, 1e-6, "clamped below 0")
	end)

	local function tweenEnv()
		local ctx, ws = makeEnv()
		local engine = TweenEngine.new(ctx.scheduler)
		local p = part(ctx, ws, "Mover", Vector3.zero)
		return engine, p, ctx
	end

	t.test("Tween interpolates, completes and fires Completed", function()
		local engine, p = tweenEnv()
		local info = Datatypes.TweenInfo.new(1, Enum.EasingStyle.Linear, Enum.EasingDirection.In)
		local tween = engine:create(p, info, { Position = Vector3.new(10, 0, 0), Transparency = 0.5 })
		t.eq(tween.PlaybackState.Name, "Begin")
		local completedWith
		tween.Completed:Connect(function(state)
			completedWith = state
		end)
		tween:Play()
		engine:step(0.5)
		t.near(p.Position.X, 5, 1e-6)
		t.near(p.Transparency, 0.25, 1e-6)
		t.eq(tween.PlaybackState.Name, "Playing")
		engine:step(0.5)
		t.near(p.Position.X, 10, 1e-6)
		t.eq(tween.PlaybackState.Name, "Completed")
		t.eq(completedWith.Name, "Completed")
		t.eq(engine:activeCount(), 0)
		-- easing style is honoured: Quad Out is ahead of linear at the midpoint
		local quad = engine:create(p, Datatypes.TweenInfo.new(1, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Position = Vector3.new(0, 0, 0) })
		quad:Play()
		engine:step(0.5)
		t.near(p.Position.X, 10 - 7.5, 1e-6, "quad out midpoint")
		t.throws(function()
			engine:create(p, info, { Position = 5 })
		end, "type mismatch")
	end)

	t.test("Fidelity: a zero-length tween completes on the next step; bad goals error at Create", function()
		local ctx, ws = makeEnv()
		local engine = TweenEngine.new(ctx.scheduler)
		local p = part(ctx, ws, "Zero")
		local done = 0
		local tween = engine:create(p, Datatypes.TweenInfo.new(0), { Transparency = 1 })
		tween:Play()
		tween.Completed:Connect(function() done += 1 end)
		engine:step(1 / 60)
		t.eq({ done, p.Transparency }, { 1, 1 })
		t.throws(function() engine:create(p, Datatypes.TweenInfo.new(1), { Foo = 1 }) end, "no property named")
		t.throws(function() engine:create(p, Datatypes.TweenInfo.new(1), { Name = "x" }) end, "cannot be tweened")
	end)

	t.test("Tween repeat + reverse follows the mirrored curve", function()
		local engine, p = tweenEnv()
		local info = Datatypes.TweenInfo.new(1, Enum.EasingStyle.Linear, Enum.EasingDirection.In, 1, true)
		local tween = engine:create(p, info, { Position = Vector3.new(10, 0, 0) })
		tween:Play()
		local expected = { { 0.5, 5 }, { 0.5, 10 }, { 0.5, 5 }, { 0.5, 0 }, { 0.5, 5 }, { 0.5, 10 }, { 0.5, 5 } }
		for i, step in expected do
			engine:step(step[1])
			t.near(p.Position.X, step[2], 1e-6, "step " .. i)
			t.eq(tween.PlaybackState.Name, "Playing", "still playing at step " .. i)
		end
		engine:step(0.5) -- t = 4.0: both cycles complete, reverses ends back at the start
		t.eq(tween.PlaybackState.Name, "Completed")
		t.near(p.Position.X, 0, 1e-6)
	end)

	t.test("Tween delay, pause/resume, cancel and property ownership", function()
		local engine, p = tweenEnv()
		local delayed = engine:create(p, Datatypes.TweenInfo.new(1, Enum.EasingStyle.Linear, Enum.EasingDirection.In, 0, false, 1), { Position = Vector3.new(10, 0, 0) })
		delayed:Play()
		engine:step(0.5)
		t.eq(delayed.PlaybackState.Name, "Delayed")
		t.near(p.Position.X, 0, 1e-9, "no movement during delay")
		engine:step(1.0)
		t.near(p.Position.X, 5, 1e-6)
		delayed:Pause()
		engine:step(1)
		t.near(p.Position.X, 5, 1e-6, "paused tween does not advance")
		delayed:Play()
		engine:step(0.5)
		t.near(p.Position.X, 10, 1e-6)
		t.eq(delayed.PlaybackState.Name, "Completed")

		local first = engine:create(p, Datatypes.TweenInfo.new(1, Enum.EasingStyle.Linear, Enum.EasingDirection.In), { Position = Vector3.new(20, 0, 0) })
		local cancelState
		first.Completed:Connect(function(state)
			cancelState = state
		end)
		first:Play()
		engine:step(0.5)
		local mid = p.Position.X
		first:Cancel()
		t.eq(first.PlaybackState.Name, "Cancelled")
		t.eq(cancelState.Name, "Cancelled")
		engine:step(1)
		t.near(p.Position.X, mid, 1e-9, "cancelled tween leaves the property where it was")

		local a = engine:create(p, Datatypes.TweenInfo.new(1), { Position = Vector3.new(1, 0, 0) })
		local b = engine:create(p, Datatypes.TweenInfo.new(1), { Position = Vector3.new(-1, 0, 0) })
		a:Play()
		b:Play()
		t.eq(a.PlaybackState.Name, "Cancelled", "a newer tween takes over the property")
		t.eq(b.PlaybackState.Name, "Playing")
	end)

	-----------------------------------------------------------------------
	-- ProjectLoader
	-----------------------------------------------------------------------
	t.test("Content assets, pathfinding, production mode and guarded datastore faults", function()
		withProject({
			["default.project.json"] = ROJO_PROJECT,
			["src/server/Main.server.luau"] = "warn('ready')",
			["src/shared/Util.luau"] = "return true",
		}, function(root)
			local sim = SimWorld.boot(root, { isStudio=false, seed=77, failAssets={"999"}, failDataStore={"Broken"} })
			for _,vm in {sim.server, sim.clients[1]} do
				t.eq(vm.services.RunService:IsStudio(), false)
				t.eq(vm:eval("return typeof(Content.none)"), "Content")
				t.eq(vm:eval("return Instance.fromExisting(Instance.new('Part')).ClassName"), "Part")
			end
			t.eq(sim:evalServer("return math.random()"), sim.clients[1]:eval("return math.random()"))
			t.eq(sim:getWarnings()[1].text, "ready")
			local assets = sim.server.services.AssetService
			local content = Datatypes.Content.fromAssetId(42)
			t.eq(assets:CreateMeshPartAsync(content).MeshId, content.Uri)
			local em = assets:CreateEditableMeshAsync(content)
			t.eq(#em:GetVertices(), 0)
			local objMesh = assets:CreateMeshPartAsync(Datatypes.Content.fromObject(em))
			t.eq(objMesh.MeshId, "rbxsim://object/EditableMesh")
			t.eq(objMesh.__contentObject, em)
			t.eq(assets:CreateSurfaceAppearance().ClassName, "SurfaceAppearance")
			local r6 = sim.server.services.Players:CreateHumanoidModelFromDescription()
			t.ok(r6:FindFirstChild("Head"):FindFirstChild("HairAttachment") ~= nil, "R6 Head.HairAttachment")
			t.ok(r6:FindFirstChild("Right Arm"):FindFirstChild("RightGripAttachment") ~= nil, "R6 RightGripAttachment")
			t.ok(r6:FindFirstChild("Left Leg"):FindFirstChild("LeftFootAttachment") ~= nil, "R6 LeftFootAttachment")
			t.ok(r6:FindFirstChild("Torso"):FindFirstChild("WaistCenterAttachment") ~= nil, "R6 WaistCenterAttachment")
			t.throws(function() assets:CreateMeshPartAsync(Datatypes.Content.fromAssetId(999)) end, "403")
			local path = sim.server.services.PathfindingService:CreatePath({})
			t.ok(path.Blocked.Connect ~= nil)
			path:ComputeAsync(Vector3.zero, Vector3.one)
			t.eq(path.Status, Enum.PathStatus.Success)
			t.eq(path:GetWaypoints()[1].Action, Enum.PathWaypointAction.Walk)
			t.eq(path:GetWaypoints()[2].Position, Vector3.one)
			t.eq(sim:evalServer([[return pcall(function() game:GetService("DataStoreService"):GetDataStore("Broken"):GetAsync("key") end)]]), false)
			local store = sim.server.services.DataStoreService:GetDataStore("Good")
			store:IncrementAsync("key")
			t.eq(#sim:getDatastoreLog(), 2)
			t.eq(sim:getDatastoreLog()[2].op, "IncrementAsync")
			t.eq(#sim:getDatastoreFailed(), 1)
			local failure = sim:getDatastoreFailed()[1]
			t.eq(failure.store, "Broken")
			t.eq(failure.key, "key")
			t.ok(failure.error ~= nil)
			sim:destroy()
		end)
	end)

	t.test("Overlay winners, chunk warnings and yielding module breadcrumbs", function()
		withProject({
			["default.project.json"] = ROJO_PROJECT,
			["src/server/Main.server.luau"] = "return",
			["src/shared/A.luau"] = "task.wait() return require(script.Parent.B)",
			["patch/shared/B.luau"] = "error('shadowed')",
			["patch/src/shared/B.luau"] = "return {1,2}",
			["patch/notes.txt"] = "ignore",
			["last/shared/B.luau"] = "return {3}",
			["case/SRC/SHARED/b.luau"] = "return {4}",
		}, function(root)
			local patch = root.."/patch"
			t.throws(function() SimWorld.boot(root, {overlays={patch,root.."/missing"}}) end, "overlay path does not exist")
			local resolved = Loader.resolveOverlays(root, {patch,root.."/last"})
			t.eq(#resolved.conflicts, 2)
			t.eq(resolved.skippedNonProject[1], "notes.txt")
			t.eq(resolved.files[2].logicalPath, "src/shared/B.luau")
			t.eq(resolved.files[2].physicalPath, root.."/last/shared/B.luau")
			if process.os == "windows" then
				local folded = Loader.resolveOverlays(root, {patch,root.."/case"})
				t.eq(#folded.files, 2)
				t.eq(#folded.conflicts, 2)
				t.eq(folded.files[2].physicalPath, root.."/case/SRC/SHARED/b.luau")
				t.ok(folded.files[2].inProject)
				local upperManifest = Loader.resolveOverlays(root.."/DEFAULT.PROJECT.JSON", {patch.."/shared/B.luau"})
				t.eq(#upperManifest.files, 1)
				t.ok(upperManifest.files[1].inProject, "uppercase manifest still maps project roots")
			end
			local single = Loader.resolveOverlays(root, {patch.."/shared/B.luau"})
			t.eq(single.files[1].logicalPath, "src/shared/B.luau")
			local crumb = root.."/last.json"
			local sim = SimWorld.boot(root, {players=0, overlays={patch}, autoStartScripts=false,
				breadcrumbPath=crumb, traceLoads=true, chunkByteThreshold=8})
			t.eq(sim.server.services.RunService:IsStudio(), true)
			t.eq(#Loader.getChunkMetrics(), 3)
			local metric
			for _,candidate in sim.project.chunkMetrics do
				if candidate.logicalPath == root.."/src/shared/B.luau" then metric = candidate end
			end
			t.ok(metric.largeTopLevelTable and metric.warning ~= nil)
			t.eq(metric.lines, 1)
			t.eq(metric.bytes, 12)
			local probe = sim:probeModule("src/shared/A.luau")
			t.ok(probe.ok, tostring(probe.error))
			t.ok(probe.elapsedMs >= 0)
			local entry = serde.decode("json",fs.readFile(crumb))
			t.eq(entry.phase, "execute")
			t.eq(entry.vm, "server")
			t.eq(entry.physicalPath, patch.."/src/shared/B.luau")
			t.eq(entry.requireChain[1], root.."/src/shared/A.luau")
			t.eq(entry.requireChain[2], entry.logicalPath)
			t.eq(sim:evalServer([[local done=false
				task.spawn(function() done=require(game.ReplicatedStorage.B) ~= nil end)
				return done]]), true)
			t.eq(#sim:getErrors(), 0)
			t.eq(sim:probeModule("unknown").ok, false)
			sim:destroy()
		end)
	end)

	t.test("Measured window excludes boot and freezes on end", function()
		withProject({
			["default.project.json"] = ROJO_PROJECT,
			["src/server/Main.server.luau"] = [[game:GetService("RunService").Heartbeat:Connect(function(dt)
				for i=1,if dt==0 then 8 else 1 do workspace:GetDescendants() end
			end)]],
			["src/shared/Util.luau"] = "return true",
		}, function(root)
			local sim = SimWorld.boot(root, {players=0})
			sim:stepFrames(2)
			sim:beginMeasuredWindow()
			sim:stepFrames(3)
			local window = sim:endMeasuredWindow()
			sim:stepFrames(1)
			local profile = sim:getProfile()
			t.ok(profile.bootMaxGetDescendants >= 8)
			t.eq(window.maxFrameGetDescendants, 1)
			t.eq(#window.stepSamplesMs, 3)
			t.eq(#profile.stepSamplesMs, 6)
			t.ok(window.avgStepMs >= 0 and window.maxStepMs >= window.p95StepMs)
			sim:destroy()
		end)
	end)

	t.test("Fingerprint.geom is deterministic, order independent and resolution aware", function()
		local Fingerprint = require("../src/engine/Fingerprint")
		local issue = { kind = "z_fight_coplanar", severity = "error", target = " Server.Workspace ",
			nameA = "Workspace.Model.PartB", nameB = "Workspace.Model.PartA", detail = "area=1.000", idA = "7" }
		local fp = Fingerprint.geom(issue)
		t.eq(fp, "geom|Server.Workspace|z_fight_coplanar|Workspace.Model.PartA&Workspace.Model.PartB")
		local swapped = table.clone(issue)
		swapped.nameA, swapped.nameB, swapped.idA, swapped.detail = issue.nameB, issue.nameA, "99", "area=2.500"
		t.eq(Fingerprint.geom(swapped), fp)

		local wide, narrow = table.clone(issue), table.clone(issue)
		wide.resolution, narrow.resolution = "1280x720", "667x375"
		t.eq(Fingerprint.geom(wide), fp .. "|1280x720")
		t.ok(Fingerprint.geom(wide) ~= Fingerprint.geom(narrow))

		local warn = table.clone(issue)
		warn.severity = "warning"
		t.eq(Fingerprint.geom(warn), fp .. "|warning")

		local span = { kind = "viewport_precision", severity = "error", scope = "viewport", detail = "span 0.300 < 0.40 studs" }
		local drifted = table.clone(span)
		drifted.detail = "span 0.310 < 0.40 studs"
		t.eq(Fingerprint.geom(span), Fingerprint.geom(drifted))
		t.eq(Fingerprint.geom({ part = "Model.Egg" }), "geom|Workspace|geom|Model.Egg")

		local tagged = Fingerprint.tagGeomIssues({ table.clone(issue), table.clone(swapped) })
		t.eq(tagged[1].fingerprint, fp)
		t.eq(tagged[2].fingerprint, fp .. "#2")
	end)

	t.test("Fingerprint baselines round-trip geom and keep older files untracked", function()
		local Fingerprint = require("../src/engine/Fingerprint")
		local text = Fingerprint.serializeBaseline({}, {}, {}, { "geom|b", { fingerprint = "geom|a" }, "geom|b" })
		local tracked = Fingerprint.parseBaseline(text)
		t.eq(#tracked.geomEntries, 2)
		t.eq(tracked.geomEntries[1].fingerprint, "geom|a")
		t.ok(tracked.geom["geom|a"] ~= nil and tracked.geom["geom|b"] ~= nil)

		local empty = Fingerprint.parseBaseline(Fingerprint.serializeBaseline({}, {}, {}, {}))
		t.ok(empty.geom ~= nil and next(empty.geom) == nil)

		t.ok(not Fingerprint.serializeBaseline({}, {}, {}):find('"geom"', 1, true))
		local legacy = Fingerprint.parseBaseline('{"version":1,"ui":[],"waits":[]}')
		t.eq(legacy.geom, nil)

		local bad, err = Fingerprint.parseBaseline('{"version":1,"ui":[],"waits":[],"geom":{"a":"b"}}')
		t.eq(bad, nil)
		t.contains(err, "'geom' must be an array")
	end)

	t.test("Fingerprint rejects non-array baselines and avoids #n collisions", function()
		local Fingerprint = require("../src/engine/Fingerprint")
		local waits = Fingerprint.tagWaits({
			{ vmId = "client:Player1", parent = "Workspace", name = "Missing" },
			{ vmId = "client:Player2", parent = "Workspace", name = "Missing" },
		})
		t.eq(waits[2].fingerprint, "wait|client:Player2|Workspace|Missing")
		local moved = Fingerprint.partition({ waits[2] }, Fingerprint.index({ waits[1] }), nil,
			{ clients = { ["client:Player2"] = true } })
		t.eq({ #moved.new, #moved.unexamined }, { 1, 1 })
		local badBase, badErr = Fingerprint.parseBaseline('{"version":1,"ui":{"a":"b"},"waits":[]}')
		t.eq(badBase, nil)
		t.contains(tostring(badErr), "array")
		local stamped = Fingerprint.stamp({
			{ p = "A" }, { p = "A" }, { p = "A#2" },
		}, function(r) return r.p end)
		t.ok(stamped[1].fingerprint ~= stamped[2].fingerprint and stamped[2].fingerprint ~= stamped[3].fingerprint, "stamp avoids #2 collision")
		local partRes = Fingerprint.partition({ { fingerprint = nil } }, {})
		t.eq(#partRes.new, 1)
	end)

	t.test("ProjectLoader builds the Rojo tree, scripts, properties and attributes", function()
		withProject({
			["default.project.json"] = ROJO_PROJECT,
			["src/server/Main.server.luau"] = 'workspace:SetAttribute("Ran", true)',
			["src/shared/Util.luau"] = "return { answer = 42 }",
		}, function(root)
			local sim = SimWorld.boot(root, { players = 0 })
			sim:step(1 / 30)
			local game = sim.server.game
			t.eq(sim.projectName ~= nil, true)
			local main = game.ServerScriptService:FindFirstChild("Main")
			t.ok(main ~= nil and main.ClassName == "Script", "Main.server.luau becomes a Script")
			local util = game.ReplicatedStorage:FindFirstChild("Util")
			t.ok(util ~= nil and util.ClassName == "ModuleScript", "plain .luau becomes a ModuleScript")
			local beacon = game.Workspace:FindFirstChild("Beacon")
			t.ok(beacon ~= nil and beacon.Anchored == true, "$properties applied")
			t.eq(beacon:GetAttribute("Kind"), "static", "$attributes applied")
			t.eq(game.Workspace:GetAttribute("Ran"), true, "server script executed")
			t.eq(sim.server.game.Workspace.CurrentCamera.ClassName, "Camera")
			t.eq(sim:evalServer("return require(game.ReplicatedStorage.Util).answer"), 42)
			t.eq(#sim:getErrors(), 0)
			sim:destroy()
		end)
	end)

	t.test("--overlay patches scripts virtually; the project on disk is never modified", function()
		local original = 'workspace:SetAttribute("Marker", "original")'
		local files = {
			["default.project.json"] = ROJO_PROJECT,
			["src/server/Main.server.luau"] = original,
			["src/shared/Placeholder.luau"] = "return {}",
		}
		withProject(files, function(root)
			local overlay = tempDir("overlay")
			writeFiles(overlay, {
				["src/server/Main.server.luau"] = 'workspace:SetAttribute("Marker", "patched")',
				["src/server/Extra.server.luau"] = 'workspace:SetAttribute("Extra", "added")',
			})
			local ok, err = pcall(function()
				local plain = SimWorld.boot(root, { players = 0 })
				t.eq(plain.server.game.Workspace:GetAttribute("Marker"), "original")
				t.eq(plain.server.game.Workspace:GetAttribute("Extra"), nil)
				plain:destroy()

				local patched = SimWorld.boot(root, { players = 0, overlays = { overlay } })
				patched:step(1 / 30)
				t.eq(patched.server.game.Workspace:GetAttribute("Marker"), "patched", "simulation runs the overlay code")
				t.eq(patched.server.game.Workspace:GetAttribute("Extra"), "added", "overlay can add new scripts")
				-- on disk nothing changed while the patched simulation is alive
				t.eq(fs.readFile(root .. "/src/server/Main.server.luau"), original)
				t.ok(not fs.isFile(root .. "/src/server/Extra.server.luau"), "overlay files are not copied into the project")
				patched:destroy()
			end)
			pcall(fs.removeDir, overlay)
			t.ok(not fs.isDir(overlay), "overlay temp folder removed")
			if not ok then
				error(err, 0)
			end
		end)
	end)

	t.test("ProjectLoader reports a missing project clearly", function()
		t.throws(function()
			SimWorld.boot(tempDir("missing"), { players = 0 })
		end, "Missing project")
	end)

	t.slow("ProjectLoader resolves dot paths and overlays from the working directory", function()
		t.eq(Loader.normalize("."), ".")
		t.eq(Loader.normalize("foo/.."), ".")
		t.eq(Loader.normalize("/"), "/")
		t.eq(Loader.normalize("C:\\"), "C:/")
		local specPath = Loader.normalize(debug.info(1, "s"))
		if not specPath:match("^/") and not specPath:match("^%a:/") then
			specPath = Loader.normalize(process.cwd .. "/" .. specPath)
		end
		local sourceDir = assert(specPath:match("^(.*)/tests/[^/]+$"), specPath) .. "/src"
		withProject({
			[".luaurc"] = serde.encode("json", { aliases = { src = sourceDir } }),
			["project/default.project.json"] = ROJO_PROJECT,
			["project/src/server/Main.server.luau"] = 'workspace:SetAttribute("Marker", "base")',
			["project/src/shared/Placeholder.luau"] = "return {}",
			["project/nested/.keep"] = "",
			["project/traversal.project.json"] = [[{"tree":{"$className":"DataModel","Shared":{"$path":"../outside.luau"}}}]],
			["project/case.project.json"] = ROJO_PROJECT:gsub("src/server", "SRC/server"),
			["outside.luau"] = "return true",
			["overlay/src/server/Main.server.luau"] = 'workspace:SetAttribute("Marker", "overlay")',
			["overlay/nested/.keep"] = "",
			["flat/server/Main.server.luau"] = 'workspace:SetAttribute("Marker", "flat")',
			["probe.luau"] = [[
local process = require("@lune/process")
local World = require("@src/engine/SimWorld")
local function check(path, overlays, expected)
	local world = World.boot(path, { players = 0, overlays = overlays })
	assert(world.server.workspace:GetAttribute("Marker") == expected)
	world:assertNoErrors()
	world:destroy()
end
local location = process.args[1]
if location == "project/nested" then
	check("..", { "../../overlay" }, "overlay")
elseif location == "overlay" then
	check("../project", { "." }, "overlay")
elseif location == "overlay/nested" then
	check("../../project", { ".." }, "overlay")
else
	check(".", nil, "base")
	check("./default.project.json", { "../overlay" }, "overlay")
	if process.os == "windows" then
		check("./case.project.json", { "../flat" }, "flat")
	end
	local ok, err = pcall(World.boot, "./traversal.project.json", { players = 0, overlays = { "../overlay" } })
	assert(not ok and tostring(err):find("Path escapes project root:", 1, true), tostring(err))
end
]],
		}, function(root)
			for _, name in { "project", "project/nested", "overlay", "overlay/nested" } do
				local result = process.exec("lune", { "run", root .. "/probe.luau", name },
					{ cwd = root .. "/" .. name })
				t.eq(result.code, 0, result.stderr)
			end
		end)
	end)

	-----------------------------------------------------------------------
	-- Services
	-----------------------------------------------------------------------
	local function bootEmpty(opts)
		local root = tempDir("svc")
		writeFiles(root, { ["default.project.json"] = '{"name":"Svc","tree":{"$className":"DataModel"}}' })
		opts = opts or {}
		opts.players = opts.players or 0
		local sim = SimWorld.boot(root, opts)
		return sim, function()
			sim:destroy()
			pcall(fs.removeDir, root)
		end
	end

	t.test("absolute Rojo mappings resolve with native separators and overlays", function()
		withProject({ ["src/server/Main.server.luau"] = 'workspace:SetAttribute("Loaded", true)',
			["overlay/src/server/Main.server.luau"] = 'workspace:SetAttribute("Loaded", "overlay")' }, function(root)
			local path = Loader.normalize(root .. "/src/server")
			if process.os == "windows" then path = path:gsub("/", "\\") end
			writeFiles(root, { ["default.project.json"] = serde.encode("json", { tree = {
				["$className"] = "DataModel", ServerScriptService = { ["$className"] = "ServerScriptService", ["$path"] = path },
			} }) })
			for _, overlays in { {}, { root .. "/overlay" } } do
				local sim = SimWorld.boot(root, { players = 0, overlays = overlays })
				t.eq(sim.server.workspace:GetAttribute("Loaded"), if #overlays == 0 then true else "overlay")
				sim:destroy()
			end
		end)
	end)

	t.test("auditDevice restores desktop silently and preserves connected gamepad state", function()
		local sim, cleanup = bootEmpty({ players = 1 })
		local client = sim.clients[1]
		local input = client.services.UserInputService
		local disconnected = 0
		input.GamepadDisconnected:Connect(function() disconnected += 1 end)
		local viewport = client.viewport
		sim:auditDevice(1, "ps5_1080")
		t.eq(disconnected, 0)
		t.eq(client.viewport, viewport)
		t.eq(input.GamepadEnabled, false)
		t.eq(input.PreferredInput, Enum.PreferredInput.KeyboardAndMouse)
		client:connectGamepad(2)
		client:setGamepadStick("L", 0.25, 0.5, 2)
		sim:auditDevice(1, "xbox_720")
		t.eq(client.ctx.padState[2].sticks.Thumbstick1, Vector2.new(0.25, 0.5))
		t.eq(disconnected, 0)
		client:disconnectGamepad(2)
		t.eq(disconnected, 1)
		cleanup()
	end)

	t.test("Supported services resolve on server and client", function()
		local sim, cleanup = bootEmpty({ players = 1 })
		local ok, err = pcall(function()
			t.ok(#ALL_SERVICES >= 31)
			for _, name in ALL_SERVICES do
				local server = sim.server.game:GetService(name)
				t.ok(server ~= nil, name .. " missing on server")
				t.eq(server.ClassName, name)
				t.ok(sim.clients[1].game:GetService(name) ~= nil, name .. " missing on client")
			end
			t.throws(function()
				sim.server.game:GetService("NotARealService")
			end, "Unknown service")
		end)
		cleanup()
		if not ok then
			error(err, 0)
		end
	end)

	t.test("Terrain supplies bounded empty voxel grids for regions", function()
		local sim, cleanup = bootEmpty()
		local terrain = sim.server.workspace.Terrain
		local region = Datatypes.Region3.new(Vector3.zero, Vector3.new(10, 4, 8))
		terrain:FillCylinder(CFrame.identity, 8, 2, Enum.Material.Grass)
		terrain:FillWedge(CFrame.identity, Vector3.one, Enum.Material.Grass)
		local materials, occupancy = terrain:ReadVoxels(region, 4)
		t.vec(materials.Size, 3, 1, 2)
		t.eq(occupancy.Size, materials.Size)
		for x = 1, 3 do
			for z = 1, 2 do
				t.eq(materials[x][1][z], Enum.Material.Air)
				t.eq(occupancy[x][1][z], 0)
			end
		end
		terrain:WriteVoxels(region, 4, materials, occupancy)
		terrain:WriteVoxels(nil, 0, false, nil)
		local clamped = terrain:ReadVoxels({ Size = Vector3.new(1000, 0, 0.02) }, 0)
		t.vec(clamped.Size, 64, 1, 2)
		t.eq(clamped[64][1][2], Enum.Material.Air)
		local defaults = terrain:ReadVoxels({ Size = Vector3.new(4, 8, 12) })
		t.vec(defaults.Size, 1, 2, 3)
		cleanup()
	end)

	t.test("Lighting follows the virtual time of day", function()
		local sim, cleanup = bootEmpty()
		local light = sim.server.services.Lighting
		t.eq(light:GetMinutesAfterMidnight(), 840)
		light:SetMinutesAfterMidnight(30 * 60)
		t.eq(light.ClockTime, 6)
		local tilt = math.rad(41.73 - 23.5)
		t.vec(light:GetSunDirection(), math.cos(tilt), 0, math.sin(tilt))
		t.eq(light:GetMoonDirection(), -light:GetSunDirection())
		light:SetMinutesAfterMidnight("720")
		t.vec(light:GetSunDirection(), 0, math.cos(tilt), math.sin(tilt))
		light:SetMinutesAfterMidnight(-360)
		t.eq(light:GetMinutesAfterMidnight(), 1080)
		light:SetMinutesAfterMidnight("invalid")
		t.eq(light.ClockTime, 0)
		t.vec(light:GetSunDirection(), 0, -math.cos(tilt), math.sin(tilt))
		cleanup()
	end)

	t.test("Input, avatar, marketplace, players and teleport API stubs", function()
		local sim, cleanup = bootEmpty({ players = 1 })
		local client = sim:getClient(1)
		local services = client.services
		local input = services.UserInputService
		t.eq(input.OnScreenKeyboardSize, Vector2.zero)
		t.eq(input.OnScreenKeyboardVisible, false)
		t.eq(services.GuiService.ReducedMotionEnabled, false)
		t.eq(services.GuiService:IsTenFootInterface(), false)
		client:setInputMode("gamepad")
		t.eq(services.GuiService:IsTenFootInterface(), true)
		client:setInputMode("touch")
		t.eq(services.GuiService:IsTenFootInterface(), false)
		for i, name in { "Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine" } do
			t.eq(input:GetStringForKeyCode(Enum.KeyCode[name]), tostring(i - 1))
		end
		for name, expected in { Space = " ", A = "A", Z = "Z", Return = "\n", Tab = "\t", LeftShift = "LeftShift", Unknown = "" } do
			t.eq(input:GetStringForKeyCode(Enum.KeyCode[name]), expected)
		end
		t.eq(input:GetStringForKeyCode(nil), "")
		t.eq(input:GetImageForKeyCode(Enum.KeyCode.ButtonA), "rbxasset://textures/ui/Controls/xbox/ButtonA.png")
		t.eq(input:GetImageForKeyCode(Enum.KeyCode.Space), "")
		client:setControllerProfile("generic")
		t.eq(input:GetImageForKeyCode(Enum.KeyCode.ButtonA), "")
		t.eq(services.MarketplaceService:GetProductInfoAsync(123), services.MarketplaceService:GetProductInfo(123))
		local thumbnail, ready = services.Players:GetUserThumbnailAsync(1, Enum.ThumbnailType.HeadShot, Enum.ThumbnailSize.Size48x48)
		t.eq(thumbnail, "")
		t.eq(ready, true)
		local avatar = services.AvatarEditorService
		local status
		avatar.PromptSetFavoriteCompleted:Once(function(result) status = result end)
		avatar:PromptSetFavorite(123, Enum.AvatarItemType.Asset, true)
		t.eq(status, Enum.AvatarPromptResult.Success)
		t.ok(services.TeleportService.TeleportInitFailed.Connect)
		local code, id = sim.server.services.TeleportService:ReserveServer(25)
		local nextCode, nextId = services.TeleportService:ReserveServer(25)
		t.ok(code ~= "" and id ~= "" and code ~= id)
		t.ok(code ~= nextCode and id ~= nextId)
		local other, cleanupOther = bootEmpty()
		t.eq(table.pack(other.server.services.TeleportService:ReserveServer(25)), table.pack(code, id))
		sim:assertNoErrors()
		cleanupOther()
		cleanup()
	end)

	t.test("MessagingService shares topics across VMs and isolates payloads", function()
		local sim, cleanup = bootEmpty({ players = 1 })
		local server = sim.server.services.MessagingService
		local client = sim:getClient(1).services.MessagingService
		local received, clientReceived, calls
		calls = 0
		server:SubscribeAsync("news", function(message)
			calls += 1
			received = message
			message.Data.nested.value = 2
		end)
		local connection = client:SubscribeAsync("news", function(message) clientReceived = message end)
		client:SubscribeAsync("other", function() error("wrong topic") end)
		sim:step(0.25)
		local payload = { nested = { value = 1 } }
		client:PublishAsync("news", payload)
		t.eq(payload.nested.value, 1)
		t.eq(received.Data.nested.value, 2)
		t.eq(clientReceived.Data.nested.value, 1)
		t.eq(clientReceived.Sent, sim.scheduler.now)
		clientReceived = nil
		connection:Disconnect()
		connection:Disconnect()
		t.eq(connection.Connected, false)
		server:PublishAsync("news", payload)
		t.eq(calls, 2)
		t.eq(clientReceived, nil)
		sim:assertNoErrors()
		cleanup()
	end)

	t.test("PlayerModule supplies controls and cameras and preserves a custom module", function()
		local sim, cleanup = bootEmpty({ players = 1 })
		local result = sim:getClient(1):eval([[
local pm = game.Players.LocalPlayer.PlayerScripts:WaitForChild("PlayerModule")
local module = require(pm)
local controls = module:GetControls()
controls:Enable()
controls:Disable()
local camMod = pm:FindFirstChild("CameraModule")
local camIn = camMod and camMod:FindFirstChild("CameraInput")
local ctrlMod = pm:FindFirstChild("ControlModule")
return camMod ~= nil and camIn ~= nil and type(require(camIn).getRotation) == "function"
	and ctrlMod ~= nil and type(require(ctrlMod).GetMoveVector) == "function"
	and controls:GetMoveVector() == Vector3.zero and module:GetCameras():GetActiveCameraController() == nil
]])
		t.eq(result, true)
		local custom = Instance.new("ModuleScript", sim.server.ctx)
		custom.Name = "PlayerModule"
		custom.Source = "return { custom = true }"
		custom.Parent = sim.server.services.StarterPlayer.StarterPlayerScripts
		local client = sim:addPlayer("WithCustomModule")
		t.eq(client:eval("return require(game.Players.LocalPlayer.PlayerScripts.PlayerModule).custom"), true)
		t.eq(#client.player.PlayerScripts:GetChildren(), 1)
		sim:assertNoErrors()
		cleanup()
	end)

	t.test("Viewport changes settle responsive GUI listeners and audit restores the viewport", function()
		local sim, cleanup = bootEmpty({ players = 1, viewport = Vector2.new(800, 600) })
		local client = sim:getClient(1)
		local screen = Instance.new("ScreenGui", client.ctx)
		screen.IgnoreGuiInset = true
		screen.Parent = client.playerGui
		local frame = Instance.new("Frame", client.ctx)
		frame.Size = roblox.UDim2.fromScale(1, 1)
		frame.Parent = screen
		local wrapper = Instance.new("Frame", client.ctx)
		wrapper.Position = roblox.UDim2.fromScale(0.5, 0.5)
		wrapper.Size = roblox.UDim2.fromOffset(100, 100)
		wrapper.Parent = frame
		local scale = Instance.new("UIScale", client.ctx)
		scale.Parent = wrapper
		local listFrame = Instance.new("Frame", client.ctx)
		listFrame.Size = roblox.UDim2.fromScale(1, 1)
		listFrame.Parent = screen
		local list = Instance.new("UIListLayout", client.ctx)
		list.Parent = listFrame
		local listItem = Instance.new("Frame", client.ctx)
		listItem.Size = roblox.UDim2.fromScale(0.5, 0.5)
		listItem.Parent = listFrame
		local resized, repositioned, settled, contentChanged, newChildChanged = 0, 0, 0, 0, 0
		local newChild
		frame:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
			resized += 1
			client.scheduler:defer(function() scale.Scale = frame.AbsoluteSize.X / 800 end)
			if not newChild then
				newChild = Instance.new("Frame", client.ctx)
				newChild.Size = roblox.UDim2.fromOffset(10, 10)
				newChild.Parent = screen
				newChild:GetPropertyChangedSignal("AbsoluteSize"):Connect(function() newChildChanged += 1 end)
				client.scheduler:defer(function() newChild.Size = roblox.UDim2.fromOffset(20, 20) end)
			end
		end)
		wrapper:GetPropertyChangedSignal("AbsolutePosition"):Connect(function() repositioned += 1 end)
		wrapper:GetPropertyChangedSignal("AbsoluteSize"):Connect(function() settled += 1 end)
		list:GetPropertyChangedSignal("AbsoluteContentSize"):Connect(function() contentChanged += 1 end)
		local time = sim.scheduler.now
		local small, original = Vector2.new(400, 300), client.viewport
		client:setViewport(small)
		t.eq(scale.Scale, 0.5)
		t.eq(resized, 1)
		t.eq(repositioned, 1)
		t.eq(settled, 1)
		t.eq(contentChanged, 1)
		t.eq(newChildChanged, 1)
		t.eq(client.workspace.CurrentCamera.ViewportSize, small)
		client:setViewport(original)
		t.eq(scale.Scale, 1)

		local audit = client.layout.audit
		local observed
		client.layout.audit = function(layout, ...)
			observed = scale.Scale
			return audit(layout, ...)
		end
		sim:auditUI(1, { viewport = small, responsive = false })
		t.eq(observed, 1)
		sim:auditUI(1, { viewport = small })
		t.eq(observed, 0.5)
		t.eq(scale.Scale, 1)
		t.eq(client.viewport, original)
		sim:auditDevice(1, "ps5_1080", { stepFrame = false })
		t.near(observed, 1920 / 800)
		t.eq(scale.Scale, 1, "device restoration settles AbsoluteSize listeners")
		client.layout.audit = function() error("audit failed") end
		t.throws(function() sim:auditUI(1, { viewport = small }) end, "audit failed")
		t.eq(client.viewport, original)
		t.eq(client.workspace.CurrentCamera.ViewportSize, original)
		t.eq(scale.Scale, 1)
		t.eq(sim.scheduler.now, time)
		sim:assertNoErrors()
		cleanup()
	end)

	t.test("setTextBox changes text between focus events and submits it", function()
		local sim, cleanup = bootEmpty({ players = 1 })
		local client = sim:getClient(1)
		local screen = Instance.new("ScreenGui", client.ctx)
		screen.Parent = client.playerGui
		local box = Instance.new("TextBox", client.ctx)
		box.Name, box.Text, box.Parent = "Amount", "old", screen
		local events = {}
		local input = client.services.UserInputService
		box.Focused:Connect(function()
			table.insert(events, { "Focused", box.Text, input:GetFocusedTextBox() == box })
		end)
		box:GetPropertyChangedSignal("Text"):Connect(function()
			table.insert(events, { "Text", box.Text, input:GetFocusedTextBox() == box })
		end)
		box.FocusLost:Connect(function(enterPressed, inputObject)
			table.insert(events, { "FocusLost", box.Text, input:GetFocusedTextBox() == nil, enterPressed, inputObject })
		end)
		t.eq(client:setTextBox("ScreenGui/Amount", 75), box)
		t.eq(events, { { "Focused", "old", true }, { "Text", "75", true }, { "FocusLost", "75", true, true } })
		box.TextEditable = false
		t.throws(function() client:setTextBox("ScreenGui/Amount", "nope") end, "TextBox is not editable")
		box.TextEditable = true
		box.Visible = false
		t.throws(function() client:setTextBox("ScreenGui/Amount", "hidden") end, "Invisible TextBox")
		t.throws(function() client:setTextBox("Missing", "") end, "TextBox not found")
		sim:assertNoErrors()
		cleanup()
	end)

	t.test("TextBox:CaptureFocus moves focus; TeleportOptions keeps its data", function()
		local sim, cleanup = bootEmpty()
		local ok, err = pcall(function()
			t.eq(sim:evalServer([[
				local log = {}
				local function box(name)
					local b = Instance.new("TextBox")
					b.Focused:Connect(function() table.insert(log, name .. "+") end)
					b.FocusLost:Connect(function(enter) table.insert(log, name .. "-" .. tostring(enter)) end)
					return b
				end
				local a, b = box("a"), box("b")
				a:CaptureFocus() a:CaptureFocus() b:CaptureFocus()
				table.insert(log, tostring(a:IsFocused()) .. tostring(b:IsFocused()))
				b:ReleaseFocus(true) b:ReleaseFocus(true)
				local options = Instance.new("TeleportOptions")
				options:SetTeleportData({ room = 5 })
				table.insert(log, tostring(options:GetTeleportData().room))
				return table.concat(log, " ")
			]]), "a+ a-false b+ falsetrue b-true 5")
			sim:assertNoErrors()
		end)
		cleanup()
		if not ok then error(err, 0) end
	end)

	t.test("Service behaviour: HttpService, CollectionService, Debris, TweenService", function()
		local sim, cleanup = bootEmpty()
		local ok, err = pcall(function()
			local code = [[
				local http = game:GetService("HttpService")
				local decoded = http:JSONDecode(http:JSONEncode({ n = 3, s = "x" }))
				local cs = game:GetService("CollectionService")
				local p = Instance.new("Part", workspace)
				cs:AddTag(p, "Mark")
				local tagged = #cs:GetTagged("Mark")
				local d = Instance.new("Part", workspace)
				game:GetService("Debris"):AddItem(d, 1)
				local tw = game:GetService("TweenService"):Create(p, TweenInfo.new(0.5), { Transparency = 1 })
				tw:Play()
				return decoded.n, decoded.s, tagged, #http:GenerateGUID(false), typeof(tw)
			]]
			local n, s, tagged, guidLen = sim:evalServer(code)
			t.eq(n, 3)
			t.eq(s, "x")
			t.eq(tagged, 1)
			t.eq(guidLen, 36)
			sim:advance(1.2, 30)
			local ws = sim.server.workspace
			t.eq(#ws:GetChildren(), 3, "Camera + Terrain + tagged part remain, debris item is gone")
			local tagPart = ws:FindFirstChildOfClass("Part")
			t.near(tagPart.Transparency, 1, 1e-6, "TweenService ran through SimWorld:step")
			t.eq(#sim:getErrors(), 0)
		end)
		cleanup()
		if not ok then
			error(err, 0)
		end
	end)

	t.test("DataStoreService works and supports fault injection", function()
		local sim, cleanup = bootEmpty()
		local ok, err = pcall(function()
			t.eq(
				sim:evalServer([[
					local ds = game:GetService("DataStoreService"):GetDataStore("PlayerData")
					ds:SetAsync("u1", { coins = 5 })
					return ds:GetAsync("u1").coins
				]]),
				5
			)
			sim:setDataStoreFault("PlayerData", "503: request throttled")
			local good, message = sim:evalServer([[
				local ds = game:GetService("DataStoreService"):GetDataStore("PlayerData")
				return pcall(function() return ds:GetAsync("u1") end)
			]])
			t.eq(good, false, "faulted store raises")
			t.contains(tostring(message), "throttled")
			-- other stores are unaffected
			t.eq(
				sim:evalServer([[
					local other = game:GetService("DataStoreService"):GetDataStore("Settings")
					other:SetAsync("k", "v")
					return other:GetAsync("k")
				]]),
				"v"
			)
			sim:setDataStoreFault("PlayerData", nil)
			t.eq(sim:evalServer([[return game:GetService("DataStoreService"):GetDataStore("PlayerData"):GetAsync("u1").coins]]), 5, "fault cleared")
		end)
		cleanup()
		if not ok then
			error(err, 0)
		end
	end)

	t.test("AssetService 403 fault injection is raised and recorded in assetLog", function()
		local sim, cleanup = bootEmpty({ failAssets = { "rbxassetid://666" } })
		local ok, err = pcall(function()
			local good, message = sim:evalServer([[
				local svc = game:GetService("AssetService")
				return pcall(function() return svc:CreateMeshPartAsync("rbxassetid://666") end)
			]])
			t.eq(good, false)
			t.contains(tostring(message), "AssetDelivery403InvalidPermission")
			local fine = sim:evalServer([[
				return pcall(function() return game:GetService("AssetService"):CreateMeshPartAsync("rbxassetid://1") end)
			]])
			t.eq(fine, true, "unlisted assets load")
			sim:setAssetFault("777", "creator blocked")
			local insertOk, insertErr = sim:evalServer([[
				return pcall(function() return game:GetService("InsertService"):LoadAsset(777) end)
			]])
			t.eq(insertOk, false)
			t.contains(tostring(insertErr), "creator blocked")

			local log = sim:getAssetLog()
			t.eq(#log, 3)
			t.eq(log[1].api, "CreateMeshPartAsync")
			t.eq(log[1].ok, false)
			t.contains(log[1].error, "AssetDelivery403InvalidPermission")
			t.eq(log[2].ok, true)
			t.eq(log[3].api, "LoadAsset")
			t.eq(sim:getProfile().assetCalls, 3)
		end)
		cleanup()
		if not ok then
			error(err, 0)
		end
	end)

	t.test("Assigning a failing rbxassetid property surfaces the 403", function()
		local sim, cleanup = bootEmpty({ failAssets = { "424242" } })
		local ok, err = pcall(function()
			local good, message = sim:evalServer([[
				local s = Instance.new("Sound")
				return pcall(function() s.SoundId = "rbxassetid://424242" end)
			]])
			t.eq(good, false)
			t.contains(tostring(message), "AssetDelivery403InvalidPermission")
			local entry = sim:getAssetLog()[1]
			t.eq(entry.api, "Sound.SoundId")
			t.eq(entry.ok, false)
			t.eq(entry.assetId, "rbxassetid://424242")
		end)
		cleanup()
		if not ok then
			error(err, 0)
		end
	end)

	-----------------------------------------------------------------------
	-- Physics: bounce, spin, movers, joint chains, cache reuse
	-----------------------------------------------------------------------
	t.test("Physics: Elasticity bounces and angular impulses spin an assembly", function()
		local ctx, ws, physics = makeEnv()
		part(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(40, 2, 40))
		local ball = part(ctx, ws, "Ball", Vector3.new(0, 10, 0), Vector3.new(2, 2, 2), false)
		ball.CustomPhysicalProperties = roblox.PhysicalProperties.new(1, 0, 1, 1, 1)
		local rebound = 0
		for _ = 1, 90 do
			physics:step(ws, 1 / 60)
			rebound = math.max(rebound, ball.AssemblyLinearVelocity.Y)
		end
		t.ok(rebound > 20, "elastic floor hit sends the ball back up, got " .. rebound)

		local top = part(ctx, ws, "Top", Vector3.new(10, 50, 0), Vector3.new(2, 2, 2), false)
		top:ApplyAngularImpulse(Vector3.new(0, top:GetMass() * 4, 0))
		t.near(top.AssemblyAngularVelocity.Y, 4, 1e-4)
		physics:step(ws, 0.25)
		t.ok(math.abs(top.CFrame.LookVector.X) > 0.5, "angular velocity rotates the part")
	end)

	t.test("Physics: a speed that is not a number sideways still lets a part rise", function()
		local ctx, ws, physics = makeEnv()
		part(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(200, 2, 200))
		local target = part(ctx, ws, "Target", Vector3.new(40, 1, 40), Vector3.new(2, 2, 2), false)
		target.AssemblyLinearVelocity = Vector3.new(0 / 0, 30, 0 / 0)
		local heights = {}
		for i = 1, 3 do
			physics:step(ws, 1 / 60)
			heights[i] = string.format("%.4f", target.Position.Y)
		end
		t.eq(heights, { "1.3861", "1.7177", "1.9948" })
	end)

	t.test("Physics preserves angular and linear impulses applied to a welded child", function()
		local ctx, ws, physics = makeEnv()
		ws.Gravity = 0
		local root = part(ctx, ws, "Root", Vector3.zero, nil, false)
		local child = part(ctx, ws, "Child", Vector3.new(3, 0, 0), nil, false)
		local weld = Instance.new("WeldConstraint", ctx)
		weld.Part0, weld.Part1, weld.Parent = root, child, root
		child:ApplyImpulse(Vector3.xAxis * root:GetMass())
		child:ApplyAngularImpulse(Vector3.yAxis * root:GetMass())
		physics:step(ws, 0.1)
		t.ok(root.Position.X > 0 and math.abs(root.CFrame.LookVector.X) > 0.05)
		t.ok(child.AssemblyAngularVelocity.Y > 0 and child.AssemblyLinearVelocity.X > 0)
	end)

	t.test("Physics movers: VectorForce, BodyVelocity and BodyPosition", function()
		local ctx, ws, physics = makeEnv()
		ws.Gravity = 0
		local function body(name, x)
			return part(ctx, ws, name, Vector3.new(x, 20, 0), Vector3.new(2, 2, 2), false)
		end
		local forced, driven, held = body("Forced", 0), body("Driven", 10), body("Held", 20)
		local attachment = Instance.new("Attachment", ctx)
		attachment.Parent = forced
		local force = Instance.new("VectorForce", ctx)
		force.Attachment0, force.Force, force.Parent = attachment, Vector3.new(forced:GetMass() * 10, 0, 0), forced
		force.RelativeTo = Enum.ActuatorRelativeTo.World
		local velocity = Instance.new("BodyVelocity", ctx)
		velocity.Velocity, velocity.MaxForce, velocity.P = Vector3.new(0, 0, 8), Vector3.one * 1e6, 1e6
		velocity.Parent = driven
		local goal = Instance.new("BodyPosition", ctx)
		goal.Position, goal.MaxForce, goal.P, goal.D = Vector3.new(20, 26, 0), Vector3.one * 1e6, 1e4, 500
		goal.Parent = held
		for _ = 1, 120 do
			physics:step(ws, 1 / 60)
		end
		t.near(forced.AssemblyLinearVelocity.X, 20, 0.2, "F/m over 2s")
		t.near(driven.AssemblyLinearVelocity.Z, 8, 0.1)
		t.near(held.Position.Y, 26, 0.2)
	end)

	t.test("Physics: a Root-Torso-Arm-Weapon Motor6D chain follows the root; unrelated reparents keep the cache", function()
		local ctx, ws, physics = makeEnv()
		local model = Instance.new("Model", ctx)
		model.Parent = ws
		local previous = part(ctx, ws, "Root", Vector3.new(0, 5, 0))
		previous.Parent = model
		local root = previous
		for _, name in { "Torso", "Arm", "Weapon" } do
			local limb = part(ctx, ws, name, Vector3.zero, nil, false)
			limb.Parent = model
			local motor = Instance.new("Motor6D", ctx)
			motor.Part0, motor.Part1, motor.C0, motor.Parent = previous, limb, CFrame.new(0, 2, 0), model
			previous = limb
		end
		physics:step(ws, 1 / 60)
		t.vec(previous.Position, 0, 11, 0)
		local index = physics:_index(ws)
		local sound = Instance.new("Sound", ctx)
		sound.Parent = ws
		t.ok(physics:_index(ws) == index, "a non-physics reparent reuses the assembly index")
		root.CFrame = CFrame.new(5, 5, 0)
		physics:step(ws, 1 / 60)
		t.vec(previous.Position, 5, 11, 0)
		local cells = index.static
		part(ctx, ws, "Extra", Vector3.new(30, 0, 0))
		t.eq(#physics:getPartBoundsInBox(ws, CFrame.new(30, 0, 0), Vector3.one), 1)
		t.ok(rawget(ws, "__physicsIndex") == index and index.static == cells, "a new part updates the index in place")
	end)

	t.test("Physics: parts added by a listener mid-removal or mid-step do not go missing, linger or drop an NPC", function()
		local ctx, ws, physics = makeEnv()
		local store = Instance.new("Folder", ctx)
		local folder = Instance.new("Folder", ctx)
		folder.Parent = ws
		physics:_index(ws)
		local extra
		local link = ws.DescendantRemoving:Connect(function(gone)
			if gone ~= folder then return end
			extra = part(ctx, ws, "Extra", Vector3.new(0, 5, 0))
			extra.Parent = folder
			physics:_index(ws)
		end)
		local down = function() local hit = physics:raycast(ws, Vector3.new(0, 20, 0), Vector3.new(0, -30, 0)) return hit and hit.Instance end
		folder.Parent = store
		t.eq(down(), nil, "left with its folder")
		link:Disconnect()
		folder.Parent = ws
		t.eq(down(), extra, "came back with its folder")

		part(ctx, ws, "Floor", Vector3.new(100, -1, 0), Vector3.new(80, 2, 80))
		local roots = {}
		for i = 1, 2 do
			local model = Instance.new("Model", ctx)
			local root = part(ctx, ws, "HumanoidRootPart", Vector3.new(90 + i * 8, 3, 0), Vector3.new(2, 2, 1), false)
			root.Parent, model.PrimaryPart = model, root
			root.CanCollide = false
			Instance.new("Humanoid", ctx).Parent = model
			model.Parent = ws
			roots[i] = root
		end
		for _ = 1, 30 do physics:step(ws, 1 / 60) end
		local height = roots[2].Position.Y
		roots[1]:GetPropertyChangedSignal("CFrame"):Connect(function()
			part(ctx, ws, "Debris", Vector3.new(110, 30, 30), Vector3.one, false)
			physics:_index(ws)
		end)
		for i = 1, 30 do
			roots[1].AssemblyLinearVelocity = Vector3.new(4, 0, 0)
			physics:step(ws, 1 / 60)
		end
		t.near(roots[2].Position.Y, height, 0.01)
	end)

	t.test("Physics: after any mix of edits the updated index answers exactly like a rebuilt one", function()
		for seed = 1, 12 do
			local ctx, ws, physics = makeEnv()
			local rng = Datatypes.Random.new(seed)
			local live, joints, step = {}, {}, 0
			local function at() return Vector3.new(rng:NextInteger(-60, 60), rng:NextInteger(0, 30), rng:NextInteger(-60, 60)) end
			local function pick(list) return list[rng:NextInteger(1, math.max(1, #list))] end
			local function parent() return if rng:NextNumber() < 0.5 then ws else pick(live) or ws end
			local function move(obj, to) pcall(function() obj.Parent = to end) end -- a cyclic parent is refused
			local edits = {
				function()
					local p = part(ctx, ws, "P" .. step, at(), Vector3.one * rng:NextInteger(1, 12), rng:NextNumber() < 0.7)
					if rng:NextNumber() < 0.05 then p.Size = Vector3.one * 900 end
					move(p, parent())
					table.insert(live, p)
				end,
				function() local p = pick(live) if p then p.CFrame = CFrame.new(at()) end end,
				function() local p = pick(live) if p then p.Size = Vector3.one * rng:NextInteger(1, 12) end end,
				function() local p = pick(live) if p then p.Anchored = not p.Anchored end end,
				function() local p = pick(live) if p then move(p, parent()) end end,
				function() local p = pick(live) if p then move(p, nil) end end,
				function() local p = pick(live) if p and rng:NextNumber() < 0.4 then p:Destroy() end end,
				function() local p = pick(live) if p then ws:BulkMoveTo({ p }, { CFrame.new(at()) }, Enum.BulkMoveMode.FireCFrameChanged) end end,
				function()
					local j = Instance.new(pick({ "Weld", "WeldConstraint", "Motor6D", "AlignPosition", "BodyVelocity" }), ctx)
					if j:IsA("JointInstance") or j.ClassName == "WeldConstraint" then
						j.Part0, j.Part1 = pick(live), pick(live)
						table.insert(joints, j)
					end
					j.Parent = parent()
				end,
				function() local j = pick(joints) if j then j.Part1 = pick(live) end end,
				function() local j = pick(joints) if j and j.ClassName ~= "WeldConstraint" then j.Enabled = not j.Enabled end end,
				function() local j = pick(joints) if j then move(j, if rng:NextNumber() < 0.5 then nil else parent()) end end,
			}
			for _ = 1, 100 do
				for _ = 1, math.max(1, rng:NextInteger(-4, 6)) do
					step += 1
					pick(edits)()
				end
				for i = #live, 1, -1 do if live[i].__destroyed then table.remove(live, i) end end
				local updated = physics:_index(ws)
				local rebuilt = physics:_build(ws)
				local function names(list) local out = {} for i, x in list do out[i] = x.__simId end return table.concat(out, ",") end
				local function show(index)
					local out = { names(index.assemblyParts), names(index.aligns), names(index.forces) }
					for _, edge in index.jointOrder do
						table.insert(out, edge.joint.inst.__simId .. ":" .. edge.parent.__simId .. ">" .. edge.child.__simId)
					end
					for _, p in index.assemblyParts do table.insert(out, "root" .. index.partToAsm[p].root.__simId) end
					local fixed = {}
					for p in index.anchored do table.insert(fixed, p.__simId) end
					table.sort(fixed)
					table.insert(out, "fixed" .. table.concat(fixed, ","))
					rawset(ws, "__physicsIndex", index)
					local params = { MaxParts = 5 }
					for i = 1, 6 do
						local centre = Vector3.new(i * 20 - 70, 10, i * 15 - 50)
						table.insert(out, "box" .. names(physics:getPartBoundsInBox(ws, CFrame.new(centre), Vector3.one * 30, params)))
						local hit = physics:raycast(ws, centre + Vector3.yAxis * 80, Vector3.new(i, -160, 3))
						table.insert(out, "ray" .. if hit then hit.Instance.__simId .. "@" .. hit.Distance else "-")
					end
					table.insert(out, "all" .. names(physics:getPartBoundsInRadius(ws, Vector3.zero, 5000)))
					return table.concat(out, "|")
				end
				local expected, actual = show(rebuilt), show(updated)
				t.eq(actual, expected, "seed " .. seed .. " edit " .. step)
				local total = 0
				for _, list in updated.grid do total += #list end
				for _, keys in updated.static do total -= #keys end
				t.eq(total, 0, "no removed part stays in the grid")
			end
		end
	end)

	-----------------------------------------------------------------------
	-- ParticleEngine
	-----------------------------------------------------------------------
	local ParticleEngine = require("../src/engine/ParticleEngine")

	local function emitterRig(ctx, ws)
		local host = part(ctx, ws, "Host", Vector3.new(0, 5, 0))
		local emitter = Instance.new("ParticleEmitter", ctx)
		emitter.Rate, emitter.Lifetime, emitter.Speed = 30, roblox.NumberRange.new(5), roblox.NumberRange.new(10)
		emitter.Drag, emitter.Parent = 1, host
		return host, emitter
	end

	t.test("ParticleEngine halves speed for Drag 1 and recovers after non-finite Rate", function()
		local ctx, ws = makeEnv()
		local _, emitter = emitterRig(ctx, ws)
		local engine = ParticleEngine.new({})
		engine:emit(emitter, 1)
		emitter.Rate = math.huge
		engine:step(ws, 1)
		t.near(engine.buffer[engine.head].v.Magnitude, 5, 1e-4)
		emitter.Rate = 0/0
		engine:step(ws, 0.1)
		emitter.Rate = 4
		engine:step(ws, 0.5)
		t.eq(engine:getStats().totalSpawned, 3)
	end)

	t.slow("ParticleEngine: deterministic Rate, Emit, drag, Clear and max-cap eviction", function()
		local function run()
			local ctx, ws = makeEnv()
			local _, emitter = emitterRig(ctx, ws)
			local engine = ParticleEngine.new({ seed = 7, maxActiveParticles = 100 })
			for _ = 1, 60 do
				engine:step(ws, 1 / 60)
			end
			t.eq(engine:getStats().activeParticles, 30, "Rate 30 over one second")
			engine:emit(emitter, 20)
			t.eq(engine:getStats().activeParticles, 50)
			return engine, ws, emitter
		end
		local a, ws, emitter = run()
		local b = run()
		t.eq(a:getSnapshotData().particles[50].pos, b:getSnapshotData().particles[50].pos, "same seed, same stream")
		emitter.Enabled = false
		local y0 = a:getSnapshotData().particles[50].pos[2]
		a:step(ws, 0.5)
		local y1 = a:getSnapshotData().particles[50].pos[2]
		a:step(ws, 0.5)
		local y2 = a:getSnapshotData().particles[50].pos[2]
		t.ok(y1 - y0 > y2 - y1 and y2 > y1, "drag slows particles down")
		a:emit(emitter, 500)
		t.eq(a:getStats().activeParticles, 100, "cap evicts the oldest")
		t.eq(a:getStats().peakParticles, 100)
		a:clear(emitter)
		t.eq(a:getStats().activeParticles, 0)
	end)

	t.test("ParticleEngine: Trail ribbons, Fire/Smoke/Sparkles and Explosion impulse with Hit", function()
		local ctx, ws = makeEnv()
		local host = part(ctx, ws, "Host", Vector3.new(0, 5, 0))
		local a0, a1 = Instance.new("Attachment", ctx), Instance.new("Attachment", ctx)
		a0.Parent, a1.Parent = host, host
		a1.Position = Vector3.new(0, 1, 0)
		local trail = Instance.new("Trail", ctx)
		trail.Attachment0, trail.Attachment1, trail.Lifetime, trail.Parent = a0, a1, 1, host
		for _, class in { "Fire", "Smoke", "Sparkles" } do
			Instance.new(class, ctx).Parent = host
		end
		local engine = ParticleEngine.new({ seed = 1 })
		for i = 1, 10 do
			host.Position = Vector3.new(i, 5, 0)
			engine:step(ws, 0.05)
		end
		local stats = engine:getStats()
		t.eq(stats.activeTrails, 1)
		t.ok(stats.trailPoints >= 5, "ribbon samples accumulate")
		t.eq(stats.activeEmitters, 3)
		t.ok(stats.activeParticles > 0)
		t.ok(#engine:getSnapshotData().trails[1].points == stats.trailPoints)

		local crate = part(ctx, ws, "Crate", Vector3.new(30, 5, 0), nil, false)
		local explosion = Instance.new("Explosion", ctx)
		explosion.Position, explosion.BlastRadius, explosion.BlastPressure = Vector3.new(28, 5, 0), 8, 500000
		explosion.DestroyJointRadiusPercent = 0
		local hits = {}
		explosion.Hit:Connect(function(hit, distance)
			table.insert(hits, { hit.Name, distance })
		end)
		explosion.Parent = ws
		engine:step(ws, 0.05)
		t.eq(hits[1], { "Crate", 2 })
		t.ok(crate.AssemblyLinearVelocity.X > 0, "radial impulse pushes away from the blast")
		t.eq(engine:getStats().activeBlasts, 1)
	end)

	-----------------------------------------------------------------------
	-- SceneAudits
	-----------------------------------------------------------------------
	local SceneAudits = require("../src/engine/SceneAudits")

	local function kindSet(result)
		local out = {}
		for _, entry in result.issues do
			out[entry.kind] = (out[entry.kind] or 0) + 1
		end
		return out
	end

	t.test("Procedural: sphere and oriented block sweeps return the first surface and skip overlaps", function()
		local ctx, ws = makeEnv()
		local floor = part(ctx,ws,"Ground",Vector3.new(0,-1,0),Vector3.new(20,2,20))
		local origin, down = Vector3.new(2,5,1), Vector3.new(0,-9,0)
		local initial = part(ctx,ws,"Inside",origin)
		local sphere = ws:Spherecast(origin,1,down)
		t.eq(sphere.Instance,floor)
		t.near(sphere.Distance,4,1e-4)
		t.vec(sphere.Normal,0,1,0,1e-4)
		t.vec(sphere.Position,2,0,1,1e-4)
		local box = ws:Blockcast(CFrame.new(origin)*CFrame.Angles(0,0,math.pi/4),Vector3.one*2,down)
		t.eq(box.Instance,floor)
		t.near(box.Distance,5-math.sqrt(2),1e-4)
		t.near(box.Position.Y,0,1e-4)
		t.eq(ws:Spherecast(origin,1,down,{FilterDescendantsInstances={floor}}),nil)
		t.eq(ws:Blockcast(CFrame.new(origin),Vector3.one,Vector3.zero),nil)
		initial:Destroy()
		local edge = ws:Spherecast(Vector3.new(10.6,5,0),1,down)
		t.near(edge.Distance,4.2,1e-4)
		t.vec(edge.Normal,.6,.8,0,1e-4)
		t.eq(ws:Spherecast(Vector3.new(10.8,5,10.8),1,down),nil)
		floor.Size = Vector3.new(2000,2,2000)
		floor.CFrame = CFrame.Angles(0,0,.4)
		local from = floor.CFrame*CFrame.new(147.454,6,-115.944)
		local cast = -20*floor.CFrame.UpVector
		t.near(ws:Spherecast(from.Position,1,cast).Distance,4,1e-4)
		t.near(ws:Blockcast(from,Vector3.one*2,cast).Distance,4,1e-4)
		floor.CanQuery = false
		t.eq(ws:Blockcast(CFrame.new(origin),Vector3.one,down),nil)
		local ball = part(ctx,ws,"Ball",Vector3.new(2,0,1))
		ball.Shape = Enum.PartType.Ball
		t.near(ws:Spherecast(origin,.5,down).Distance,3.5,1e-4)
		t.near(ws:Blockcast(CFrame.new(origin),Vector3.one,down).Distance,3.5,1e-4)
		ball.Shape = Enum.PartType.Cylinder
		t.near(ws:Spherecast(origin,.5,down).Distance,3.5,1e-4)
		ball.Shape,ball.CFrame = Enum.PartType.Block,CFrame.new(2,0,1)*CFrame.Angles(0,0,math.pi/4)
		t.near(ws:Blockcast(CFrame.new(origin),Vector3.one,down).Distance,4.5-math.sqrt(2),1e-4)
	end)

	t.test("Procedural: assembly queries and ownership follow active joint topology", function()
		local ctx, ws = makeEnv()
		local a,b,c = part(ctx,ws,"A"),part(ctx,ws,"B"),part(ctx,ws,"C")
		b.Anchored,c.Anchored = false,false
		local m,w = Instance.new("Motor6D",ctx),Instance.new("WeldConstraint",ctx)
		m.Part0,m.Part1,m.Parent = a,b,a
		w.Part0,w.Part1,w.Parent = b,c,c
		t.eq(names(b:GetJoints()),{"Motor6D","WeldConstraint"})
		t.eq(names(a:GetConnectedParts()),{"B"})
		t.eq(names(a:GetConnectedParts(true)),{"B","C"})
		t.eq({c:CanSetNetworkOwnership()},{false,"Anchored"})
		m.Enabled = false
		t.eq({c:CanSetNetworkOwnership()},{true,""})
		t.eq(a:GetConnectedParts(true),{})
		m.Enabled,a.Anchored = true,false
		t.eq({a:CanSetNetworkOwnership()},{true,""})
		t.eq(names(c:GetConnectedParts(true)),{"A","B"})
	end)

	t.test("Procedural: disabled states suppress ChangeState except Dead", function()
		local ctx = makeEnv()
		local h = Instance.new("Humanoid",ctx)
		local states, events = Enum.HumanoidStateType, {}
		h.StateEnabledChanged:Connect(function(state,on) table.insert(events,{state,on}) end)
		t.eq(h:GetStateEnabled(states.Jumping),true)
		h:SetStateEnabled(states.Jumping,false)
		h:SetStateEnabled(states.Jumping,false)
		h:ChangeState(states.Jumping)
		t.eq(h:GetState(),states.Running)
		h:SetStateEnabled(states.Jumping,true)
		h:ChangeState(states.Jumping)
		t.eq(h:GetState(),states.Jumping)
		t.eq(events,{{states.Jumping,false},{states.Jumping,true}})
		h:SetStateEnabled(states.Dead,false)
		h:ChangeState(states.Dead)
		t.eq(h:GetState(),states.Dead)
	end)

	t.test("EncodingService encodes and decodes Base64 buffers and rejects invalid input", function()
		local sim, clean = bootEmpty({players=1})
		for _, vm in {sim.server, sim:getClient(1)} do
			local service = vm.game:GetService("EncodingService")
			for _, pair in {{"", ""}, {"f", "Zg=="}, {"fo", "Zm8="}, {"foo", "Zm9v"},
				{"foobar", "Zm9vYmFy"}, {"\0\255\128", "AP+A"}, {"\251\255\255", "+///"}} do
				local raw, encoded = buffer.fromstring(pair[1]), buffer.fromstring(pair[2])
				local result = service:Base64Encode(raw)
				t.eq(typeof(result), "buffer")
				t.eq(buffer.tostring(result), pair[2])
				local decoded = service:Base64Decode(encoded)
				t.eq(typeof(decoded), "buffer")
				t.eq(buffer.tostring(decoded), pair[1])
			end
			local bytes = buffer.create(256)
			for i = 0, 255 do buffer.writeu8(bytes, i, i) end
			t.eq(buffer.tostring(service:Base64Decode(service:Base64Encode(bytes))), buffer.tostring(bytes))
			for _, input in {"Zg=", "=m9v", "Zg==Zm9v", "Zm v", "====", "Zh==", "Zm9="} do
				t.throws(function() service:Base64Decode(buffer.fromstring(input)) end, "Invalid Base64 data")
			end
			t.eq(pcall(service.Base64Decode, service, "Zg=="), false)
			t.eq(pcall(service.Base64Encode, service, "f"), false)
		end
		t.eq(sim:getSimGaps(), {})
		sim:assertNoErrors()
		clean()
	end)

	t.test("UserInputService.JumpRequest fires on unconsumed jump inputs with a character", function()
		local sim, clean = bootEmpty({players=1})
		local client = sim:getClient(1)
		local count, serverCount, argc = 0, 0, nil
		client.services.UserInputService.JumpRequest:Connect(function(...)
			count += 1
			argc = select("#", ...)
		end)
		sim.server.services.UserInputService.JumpRequest:Connect(function() serverCount += 1 end)
		client:pressKey("F")
		client:pressKey("Space")
		client:connectGamepad(1)
		client:pressGamepad("ButtonA")
		t.eq({count, serverCount, argc}, {2, 0, 0})
		client:setInputMode("touch")
		local button = client.playerGui.TouchGui.TouchControlFrame.JumpButton
		local record = client.layout:getRecord(button,client.playerGui,client.viewport,client.guiInset)
		local center = client.layout:drawnCenter(record)
		t.eq(client:tapScreen(center.X, center.Y), button)
		t.eq(count, 3)
		client:setInputMode("desktop")
		local actions = client.services.ContextActionService
		actions:BindAction("ConsumeJump", function() return Enum.ContextActionResult.Sink end, false, Enum.KeyCode.Space)
		client:pressKey("Space")
		actions:UnbindAction("ConsumeJump")
		local box = Instance.new("TextBox", client.ctx)
		box:CaptureFocus()
		client:pressKey("Space")
		box:ReleaseFocus()
		client.player.Character = nil
		client:pressKey("Space")
		t.eq(count, 3)
		t.eq(sim:getSimGaps(), {})
		sim:assertNoErrors()
		clean()
	end)

	t.test("Players:GetHumanoidDescriptionFromUserIdAsync returns a detached description", function()
		local sim, clean = bootEmpty({players=1})
		local ctx = sim.server.ctx
		local players = sim.server.services.Players
		local player = players:GetPlayers()[1]
		local description = Instance.new("HumanoidDescription", ctx)
		description.Shirt = 123
		player.Character = players:CreateHumanoidModelFromDescriptionAsync(description, Enum.HumanoidRigType.R15)
		description.Shirt = 456
		local result = players:GetHumanoidDescriptionFromUserIdAsync(player.UserId)
		t.eq(result.ClassName, "HumanoidDescription")
		t.eq(result.Parent, nil)
		t.eq(result.Shirt, 123)
		result.Shirt = 789
		t.eq(players:GetHumanoidDescriptionFromUserIdAsync(player.UserId).Shirt, 123)
		local offline = players:GetHumanoidDescriptionFromUserIdAsync(123456)
		t.eq(offline.ClassName, "HumanoidDescription")
		t.eq(offline.Parent, nil)
		t.eq(sim:getSimGaps(), {})
		sim:assertNoErrors()
		clean()
	end)

	t.test("Procedural: kinematic AnimationConstraint solves, rebinds, reports dynamics once and disables on death", function()
		local ctx,ws,physics = makeEnv()
		local model = Instance.new("Model",ctx)
		model.Parent = ws
		local a,b,c = part(ctx,model,"A"),part(ctx,model,"B",nil,nil,false),part(ctx,model,"C",nil,nil,false)
		local h = Instance.new("Humanoid",ctx)
		h.Parent = model
		local x,y = Instance.new("Attachment",ctx),Instance.new("Attachment",ctx)
		x.Parent,y.Parent,x.Position,y.Position = a,b,Vector3.yAxis,-Vector3.yAxis
		local j = Instance.new("AnimationConstraint",ctx)
		t.ok(j.IsKinematic and j.Enabled and j.MaxForce > 0 and j.MaxTorque > 0)
		t.eq(j.Transform,CFrame.identity)
		t.ok(j.Attachment0 == nil and j.Attachment1 == nil)
		j.Parent,j.Attachment0,j.Attachment1 = model,x,y
		physics:step(ws,1/60)
		t.vec(b.Position,0,2,0)
		j.Transform = CFrame.Angles(0,0,math.pi/2)
		physics:step(ws,1/60)
		t.vec(b.Position,-1,1,0)
		x.Position = Vector3.yAxis*3
		physics:step(ws,1/60)
		t.vec(b.Position,-1,3,0)
		t.eq(names(a:GetJoints()),{"AnimationConstraint"})
		y.Parent = c
		physics:step(ws,1/60)
		t.vec(c.Position,-1,3,0)
		x.CFrame = CFrame.new(0,4,0)*CFrame.Angles(0,0,-math.pi/2)
		y.CFrame = CFrame.new(0,-2,0)*CFrame.Angles(0,math.pi/2,0)
		physics:step(ws,1/60)
		local expected = a.CFrame*x.CFrame*j.Transform*y.CFrame:Inverse()
		t.vec(c.Position,0,6,0)
		t.near(c.CFrame.RightVector:Dot(expected.RightVector),1,1e-5)
		t.eq(names(a:GetConnectedParts()),{"C"})
		local report = SceneAudits.auditAnimation(model,nil,{samples={{[j]=CFrame.identity},{[j]=j.Transform}}})
		t.eq(report.jointsTracked,1)
		t.eq(kindSet(report).joint_snap,1)
		j.IsKinematic = false
		t.eq(ctx.simGaps["AnimationConstraint:IsKinematic"].count,1)
		c.Anchored = true
		j.Transform = CFrame.new(20,0,0)
		physics:step(ws,1/60)
		t.vec(c.Position,0,6,0)
		t.eq(a:GetJoints(),{})
		j.Enabled = false
		physics:step(ws,1/60)
		t.eq(ctx.simGaps["AnimationConstraint:IsKinematic"].count,1)
		j.IsKinematic,j.Enabled = true,true
		local enabled = {}
		j:GetPropertyChangedSignal("Enabled"):Connect(function() table.insert(enabled,j.Enabled) end)
		h.Health = 0
		t.eq(j.Enabled,false)
		t.eq(enabled,{false})
	end)

	t.test("Procedural: R15 anatomy, spawn paths and two-foot terrain audit", function()
		local sim,clean = bootEmpty({players=1,rigType="R15"})
		local server = sim.server
		local rig = server.workspace.Player1
		local hum = rig.Humanoid
		t.eq(hum.RigType,Enum.HumanoidRigType.R15)
		t.eq(hum.HipHeight,2)
		t.eq(hum.RootPart,rig.PrimaryPart)
		t.ok(hum.Animator)
		t.near(Physics.standHeight(hum,rig.PrimaryPart),3,1e-5)
		local motors,parts = 0,0
		for _,node in rig:GetDescendants() do
			if node:IsA("BasePart") then parts += 1 end
			if not node:IsA("Motor6D") then continue end
			motors += 1
			t.eq(node.Part0[node.Name.."RigAttachment"].CFrame,node.C0)
			t.eq(node.Part1[node.Name.."RigAttachment"].CFrame,node.C1)
		end
		t.eq({parts,motors},{16,15})
		t.near(rig.LeftFoot.LeftAnkle.C0.Y,-.5472,1e-4)
		part(server.ctx,server.workspace,"Ground",Vector3.new(0,-1,0),Vector3.new(50,2,50))
		local rest = sim:auditAnimation("Workspace.Player1",{frames=2,terrain=true,preset="locomotion"})
		t.ok(rest.ok,rest.summary)
		t.near(rest.metrics.maxFootPenetration,0,1e-5)
		t.near(rest.metrics.maxFootFloat,0,1e-5)
		t.eq(rest.metrics.ikReachViolations,0)
		for _,foot in {rig.LeftFoot,rig.RightFoot} do t.near(foot.Position.Y-foot.Size.Y/2,0,1e-5) end
		local report = sim:auditAnimation(rig,{terrain=true,maxFootFloat=.1,maxFootPenetration=.1,
			maxFootSkate=.1,maxPelvisDropRange=.1,maxIkReachViolations=0,samples={
				{}, {LeftAnkle=CFrame.new(.2,0,0)},
				{Root=CFrame.new(0,-.2,0),RightAnkle=CFrame.new(0,.6,0),LeftAnkle=CFrame.new(0,-.3,0)},
			}})
		local m,issues = report.metrics,kindSet(report)
		t.near(m.maxFootFloat,.4,1e-4)
		t.near(m.maxFootSkate,.2,1e-4)
		t.near(m.maxFootPenetration,.5,1e-4)
		t.near(m.p95FootPenetration,.5,1e-4)
		t.near(m.meanSkateSpeed,6,1e-4)
		t.near(m.p95SkateSpeed,12,1e-4)
		t.near(m.maxNormalErrorDeg,0,1e-4)
		t.ok(m.maxIkOverstretch > .125)
		t.near(m.maxJointTranslation,.6,1e-4)
		t.near(m.pelvisDropRange,.2,1e-4)
		t.eq(m.ikReachViolations,1)
		t.ok(issues.foot_float and issues.foot_skate and issues.foot_penetration and issues.ik_reach and issues.pelvis_drop)
		local players = server.services.Players
		local desc = Instance.new("HumanoidDescription",server.ctx)
		t.ok(players:CreateHumanoidModelFromDescription(desc,Enum.HumanoidRigType.R15).LeftFoot)
		t.ok(players:CreateHumanoidModelFromDescriptionAsync(desc,Enum.HumanoidRigType.R6).Torso)
		clean()
		local other,finish = bootEmpty({players=1})
		local starter = other.server.services.StarterPlayer
		t.ok(other.server.workspace.Player1.Torso)
		starter.HumanoidRigType = Enum.HumanoidRigType.R15
		other:addPlayer("Second")
		t.ok(other.server.workspace.Second.UpperTorso)
		starter.HumanoidRigType = Enum.HumanoidRigType.R6
		local template = other.server.workspace.Second:Clone()
		template.Name,template.Parent = "StarterCharacter",starter
		other:addPlayer("Third")
		t.ok(other.server.workspace.Third.LowerTorso)
		finish()
	end)

	t.test("Procedural: terrain audit measures contact in the moving ramp frame and skips the fixed foot plane", function()
		local ctx, ws = makeEnv()
		local rig = Instance.new("Model", ctx)
		rig.Parent = ws
		local ramp = part(ctx, ws, "Ramp", nil, Vector3.new(10,2,10))
		local torso = part(ctx, rig, "Torso")
		local foot = part(ctx, rig, "Left Leg")
		local joint = Instance.new("Motor6D", ctx)
		joint.Part0, joint.Part1, joint.Parent = torso, foot, torso
		joint.C0 = CFrame.new(0,-6,0)
		local frames = 0
		local live = {step = function()
			frames += 1
			ramp.CFrame = CFrame.new(frames,-2-frames,0) * CFrame.Angles(0,frames*.2,0) * CFrame.Angles(0,0,math.rad(20))
			local sole = ramp.CFrame * Vector3.new(if frames == 3 then .25 else 0,1,0)
			foot.Position = sole + Vector3.yAxis
			torso.Position = foot.Position + Vector3.yAxis*6
		end}
		local audit = SceneAudits.auditAnimation(rig,live,{frames=3,dt=.25,terrain=true,floorY=0,maxFootSkate=.1})
		local m = audit.metrics
		t.eq(kindSet(audit).floor_clip,nil)
		t.eq(kindSet(audit).foot_skate,1)
		t.near(m.maxFootSkate,.25,1e-4)
		t.near(m.p95SkateSpeed,1,1e-4)
		t.near(m.meanSkateSpeed,.5,1e-4)
		t.near(m.maxNormalErrorDeg,20,1e-3)
		t.near(m.p95FootPenetration,0,1e-4)
		t.eq(kindSet(SceneAudits.auditAnimation(rig,nil,{frames=1,floorY=0})).floor_clip,1)
	end)

	t.test("Procedural: terrain presets and joint translation distinguish R6 hips from detached limbs", function()
		local sim, clean = bootEmpty({players=1})
		local rig = sim.server.workspace.Player1
		part(sim.server.ctx, sim.server.workspace, "Ground", Vector3.new(0,-.9,0), Vector3.new(50,2,50))
		local samples = {{["Left Hip"]=CFrame.new(0,-.4,0)}}
		local combat = sim:auditAnimation(rig,{terrain=true,frames=1,preset="combat"})
		local locomotion = sim:auditAnimation(rig,{terrain=true,frames=1,preset="locomotion"})
		t.near(combat.metrics.maxFootPenetration,.1,1e-4)
		t.eq(kindSet(combat).foot_penetration,nil)
		t.eq(kindSet(locomotion).foot_penetration,2)
		local report = sim:auditAnimation(rig,{terrain=true,samples=samples,maxJointTranslation=.2})
		t.near(report.metrics.maxJointTranslation,.4,1e-4)
		t.eq(kindSet(report).joint_translation,1)
		t.eq(kindSet(report).detached_limb,nil)
		local hip = rig.Torso["Left Hip"]
		local combined = sim:auditAnimation(rig,{samples={{[hip]={C0=hip.C0+Vector3.xAxis*.15,
			Transform=CFrame.new(0,.15,0)}}}})
		t.near(combined.metrics.maxJointTranslation,math.sqrt(.15^2+.15^2),1e-4)
		local rotation = sim:auditAnimation(rig,{samples={{[hip]=CFrame.Angles(0,0,1)}}})
		t.near(rotation.metrics.maxJointTranslation,0,1e-4)
		clean()
	end)

	t.test("Procedural: client animation updates in the same step across all late callbacks", function()
		for _,behavior in {"Immediate","Deferred"} do
			local sim,clean = bootEmpty({players=1,signalBehavior=behavior})
			local client = sim:getClient(1)
			local rig = client.workspace.Player1
			local run = client.services.RunService
			local root = rig.HumanoidRootPart.RootJoint
			local base0,base1 = root.C0,root.C1
			run.RenderStepped:Once(function() root.Transform = CFrame.new(1,0,0) end)
			sim:step()
			t.near(rig.Torso.Position.X,1,1e-4)
			run:BindToRenderStep("test",100,function() root.C0 = base0+CFrame.identity.RightVector end)
			sim:step()
			t.near(rig.Torso.Position.X,2,1e-4)
			run:UnbindFromRenderStep("test")
			run.PostSimulation:Once(function() root.C1 = base1-Vector3.xAxis end)
			sim:step()
			t.near(rig.Torso.Position.X,3,1e-4)
			run.Heartbeat:Once(function() root.Transform = CFrame.new(2,0,0) end)
			sim:step()
			t.near(rig.Torso.Position.X,4,1e-4)
			local j = Instance.new("AnimationConstraint",client.ctx)
			local x,y = Instance.new("Attachment",client.ctx),Instance.new("Attachment",client.ctx)
			x.Parent,y.Parent = rig.Torso,rig.Head
			rig.Torso.Neck.Enabled = false
			j.Attachment0,j.Attachment1,j.Parent = x,y,rig
			run.RenderStepped:Once(function() j.Transform = CFrame.new(0,4,0) end)
			sim:step()
			t.vec(rig.Head.Position,4,7,0)
			run.Heartbeat:Once(function() x.Position = Vector3.yAxis end)
			sim:step()
			t.vec(rig.Head.Position,4,8,0)
			run.PreSimulation:Once(function() y.CFrame = CFrame.new(0,-1,0) end)
			sim:step()
			t.vec(rig.Head.Position,4,9,0)
			t.near(sim.server.workspace.Player1.Torso.Position.X,0,1e-5)
			local solves,solve = 0,client.physics._solveJoints
			client.physics._solveJoints = function(self,index)
				if index.vm == client then solves += 1 end
				return solve(self,index)
			end
			sim:step()
			t.eq(solves,0)
			sim:assertNoErrors()
			clean()
		end
	end)

	t.test("Procedural: auditAnim resolves client-only rigs, measures offsets and honors presets", function()
		local AgentTools = require("../src/engine/AgentTools")
		local sim,clean = bootEmpty({players=1})
		local client = sim:getClient(1)
		local rig = client.workspace.Player1
		rig.Name = "Pilot"
		local motor = rig.HumanoidRootPart.RootJoint
		local count = 0
		local animation = client.services.RunService.Heartbeat:Connect(function()
			count += 1
			motor.C0 = CFrame.new(0,0,.2*count)*CFrame.Angles(math.rad(90*count),0,0)
		end)
		local a = AgentTools.runActions(sim,"auditAnim:game.Workspace.Pilot:3:client:1")
		t.ok(a.ok,a.error)
		t.eq(count,3)
		t.near(a.log[1].result.maxJointStepDeg,90,.01)
		t.ok(AgentTools.runActions(sim,"auditAnim:Pilot:2",{view="client:1"}).ok)
		t.ok(AgentTools.runActions(sim,"auditAnim:Pilot:client:1").ok)
		t.eq(AgentTools.runActions(sim,"auditAnim:Pilot:1").ok,false)
		t.ok(AgentTools.runActions(sim,"auditAnim:Player1:1:server",{view="client:1"}).ok)
		t.eq(AgentTools.runActions(sim,"auditAnim:Pilot:1:client:9").ok,false)
		local combat = sim:auditAnimation("Pilot",{view="client:1",frames=2,preset="combat"})
		t.ok(combat.ok,combat.summary)
		t.near(combat.metrics.maxJointStepStuds,.2,1e-4)
		local run = sim:auditAnimation(rig,{frames=2,preset="locomotion",maxJointStepStuds=.1})
		t.ok(kindSet(run).joint_snap and kindSet(run).joint_shift)
		local sample = sim:auditAnimation(rig,{samples={{},{RootJoint={C1=CFrame.Angles(0,1,0)}}}})
		t.near(sample.maxJointStepDeg,math.deg(1),.01)
		local bad = sim:auditAnimation(rig,{samples={{RootJoint={C0=CFrame.new(0/0,0,0)}}}})
		t.ok(kindSet(bad).nan_transform)
		animation:Disconnect()
		motor.C0 = CFrame.identity
		part(client.ctx,client.workspace,"Ground",Vector3.new(0,-.8,0),Vector3.new(100,2,100))
		local r6 = sim:auditAnimation(rig,{terrain=true,frames=1,maxFootPenetration=.1})
		t.near(r6.metrics.maxFootPenetration,.2,1e-4)
		t.eq(kindSet(r6).foot_penetration,2)
		sim:assertNoErrors()
		clean()
	end)

	t.test("Procedural: unimplemented methods report sim gaps and callback errors", function()
		local sim,clean = bootEmpty({players=1})
		sim:getClient(1):eval([[
			local run = game:GetService("RunService")
			local h = workspace.Player1.Humanoid
			run.Heartbeat:Once(function() h:GetBodyPartR15() end)
			run.PreSimulation:Once(function() h:GetLimb() end)
			task.delay(.01,function() h:BuildRigFromAttachments() end)
		]])
		sim:stepFrames(2,60)
		local errors, gaps = sim:getErrors(), sim:getSimGaps()
		t.eq(#errors,3)
		t.eq(#gaps,3)
		for _,gap in gaps do
			t.eq(gap.count,1)
			local matching = 0
			for _,entry in errors do
				if entry.message:find(gap.member,1,true) then
					t.contains(entry.message,"[rbxsim-gap]")
					matching += 1
				end
			end
			t.eq(matching,1)
		end
		clean()
	end)

	t.slow("Procedural: capture --follow tracks a moving client rig and a server rig", function()
		withProject({
			["default.project.json"] = '{"name":"Camera","tree":{"$className":"DataModel"}}',
			["move.luau"] = [[
				local ctx = ...
				local sim = ctx.sim
				local client = sim:getClient(1)
				local rig = client.workspace.Player1
				rig.Name = "Pilot"
				local setCamera,targets = sim.setCamera,{}
				function sim:setCamera(eye,target,fov)
					table.insert(targets,target.X)
					require("@lune/fs").writeFile(ctx.projectPath.."/camera.json",require("@lune/serde").encode("json",targets))
					setCamera(self,eye,target,fov)
				end
				client.services.RunService.Heartbeat:Connect(function()
					rig:PivotTo(rig:GetPivot()+rig:GetPivot().RightVector*10)
				end)
			]],
		},function(root)
			for _,view in {"client:1","server"} do
				local out = root.."/sheet.png"
				local result = process.exec("lune",{"run","src/cli.luau","--","capture",root,"--script",root.."/move.luau",
					"--view",view,"--follow",if view=="server" then "Player1" else "workspace/Pilot",
					"--anim-sheet",out,"--frames","3","--step",".1","--resolution","320x180","--no-telemetry","--json"})
				t.eq(result.code,0,result.stderr..result.stdout)
				t.eq(serde.decode("json",result.stdout).errors,{})
				t.eq(fs.readFile(out):sub(2,4),"PNG")
				local targets = serde.decode("json",fs.readFile(root.."/camera.json"))
				t.eq(#targets,3)
				if view == "server" then t.eq(targets,{0,0,0})
				else t.ok(targets[3] > targets[2] and targets[2] > targets[1]) end
			end
		end)
	end)

	t.test("auditAnimation passes a smooth clip and flags joint_snap and floor_clip", function()
		local ctx, ws = makeEnv()
		local rig = Instance.new("Model", ctx)
		rig.Parent = ws
		local root = part(ctx, ws, "HumanoidRootPart", Vector3.new(0, 3, 0))
		local arm = part(ctx, ws, "Arm", Vector3.new(0, 3, 0), nil, false)
		root.Parent, arm.Parent = rig, rig
		local motor = Instance.new("Motor6D", ctx)
		motor.Part0, motor.Part1, motor.Parent = root, arm, rig
		local function audit(angles, floorY)
			local samples = {}
			for _, deg in angles do
				table.insert(samples, { joints = { [motor] = CFrame.Angles(math.rad(deg), 0, 0) } })
			end
			return SceneAudits.auditAnimation(rig, nil, { samples = samples, floorY = floorY })
		end
		motor.Name = arm.Name
		local flat = SceneAudits.auditAnimation(rig, nil, { samples = { { Arm = CFrame.identity } }, floorY = 0 })
		t.eq(flat.issues, {}, "flat joint transforms are not part world positions")
		local clean = audit({ 0, 10, 20 }, 0)
		t.eq(clean.ok, true)
		t.eq(#clean.issues, 0)
		t.near(clean.metrics.maxJointStepDeg, 10, 0.01)
		t.near(audit({ 0, -90 }, 0).metrics.maxJointStepDeg, 90, 0.01)
		t.near(audit({ 170, -170 }, 0).metrics.maxJointStepDeg, 20, 0.01)
		t.eq(kindSet(audit({ 0, 60 }, 0)).joint_snap, 1)
		local clipped = audit({ 0 }, 2.9)
		t.ok(kindSet(clipped).floor_clip, "part bottom under the floor")
		t.eq(clipped.ok, false)
	end)

	t.test("auditMap catches floating props, z-fighting, blocked spawns and loose parts", function()
		local ctx, ws, physics = makeEnv()
		local terrain = Instance.new("Terrain", ctx)
		terrain.Anchored, terrain.Size, terrain.Parent = true, Vector3.one * 1000, ws
		local floor = part(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		local last = floor
		for i, class in { "WeldConstraint", "Weld", "Motor6D", "Snap", "RigidConstraint" } do
			local child = part(ctx, ws, class, Vector3.new(4*i, 1, -20), nil, false)
			local joint = Instance.new(class, ctx)
			if class == "RigidConstraint" then
				local a, b = Instance.new("Attachment", ctx), Instance.new("Attachment", ctx)
				a.Parent, b.Parent = last, child
				joint.Attachment0, joint.Attachment1 = a, b
			else
				joint.Part0, joint.Part1 = last, child
			end
			joint.Parent, last = child, child
		end
		local center = Vector3.new(0, 1, -10)
		part(ctx, ws, "Column", center).Shape = Enum.PartType.Cylinder
		part(ctx, ws, "Globe", center).Shape = Enum.PartType.Ball
		local mesh = Instance.new("SpecialMesh", ctx)
		mesh.MeshType, mesh.Parent = Enum.MeshType.Sphere, part(ctx, ws, "LampMesh", center)
		local spawn = Instance.new("SpawnLocation", ctx)
		spawn.Anchored, spawn.Size, spawn.Position, spawn.Parent = true, Vector3.new(6, 1, 6), Vector3.new(0, 0.5, 30), ws
		t.eq(#SceneAudits.auditMap(ws, physics).issues, 0)
		part(ctx, ws, "Lamp", Vector3.new(20, 4, 0))
		part(ctx, ws, "DecoA", Vector3.new(-20, 1, 0), Vector3.new(4, 2, 4))
		part(ctx, ws, "DecoB", Vector3.new(-19, 1, 0), Vector3.new(4, 2, 4))
		part(ctx, ws, "Blocker", Vector3.new(0, 2, 30), Vector3.new(2, 2, 2))
		part(ctx, ws, "Loose", Vector3.new(40, 1, 40), nil, false)
		local result = SceneAudits.auditMap(ws, physics)
		local kinds = kindSet(result)
		for _, kind in { "floating_prop", "z_fighting", "blocked_spawn", "loose_unanchored" } do
			t.eq(kinds[kind], 1, "expected one " .. kind)
		end
		t.eq(result.ok, false, "blocked_spawn is an error")
		t.eq(result.metrics.spawns, 1)
	end)

	-----------------------------------------------------------------------
	-- Fidelity: each case below passed or failed differently in Roblox
	-----------------------------------------------------------------------

	local function sandbox(opts, fn)
		opts.seed, opts.epoch = 1, 1700000000
		local sim, cleanup = bootEmpty(opts)
		local ok, err = pcall(fn, sim)
		cleanup()
		if not ok then error(err, 0) end
	end
	-- Runs code in a server (or client) script thread, steps, returns the values it stored with out(...).
	local function run(sim, code, frames, client)
		local source = "_G.out = nil local function out(...) _G.out = {...} end " .. code
		if client then client:eval(source) else sim:evalServer(source) end
		sim:stepFrames(frames or 3)
		sim:assertNoErrors()
		return (if client then client else sim.server).globals.out or {}
	end

	t.test("Fidelity: engine values work as table keys and are not tables", function()
		sandbox({ players = 1 }, function(sim)
			t.eq(run(sim, [[
				local t = {[Vector3.new(1, 2, 3)] = "v", [Enum.Material.Plastic] = "m"}
				out(t[Vector3.new(1, 2, 3)], t[Instance.new("Part").Material], type(Vector3.one), type(workspace),
					type(CFrame.identity), type({}), typeof(setmetatable({}, {__type = "Instance"})), Vector3.new(0.1).X == 0.1)
			]]), { "v", "m", "vector", "userdata", "userdata", "table", "table", false })
			local client = sim:getClient(1)
			run(sim, [[
				local keys = {[Enum.KeyCode.E] = "E"}
				game:GetService("UserInputService").InputBegan:Connect(function(input)
					if input.UserInputType == Enum.UserInputType.Keyboard then _G.key = keys[input.KeyCode] end
					input.Changed:Connect(function() _G.state = input.UserInputState.Name end)
				end)
			]], 1, client)
			client:pressKey("E")
			sim:step()
			t.eq({ client.globals.key, client.globals.state }, { "E", "End" })
		end)
	end)

	t.test("Fidelity: Touched fires for characters, falling parts and fast projectiles, then TouchEnded", function()
		sandbox({ players = 1 }, function(sim)
			local got = run(sim, [[
				local log = {}
				local function make(name, pos, size, anchored)
					local p = Instance.new("Part")
					p.Name, p.Position, p.Size, p.Anchored, p.CanCollide = name, pos, size, anchored, false
					p.Parent = workspace
					return p
				end
				local coin = make("Coin", Vector3.new(6, 3, 0), Vector3.one, true)
				coin.Touched:Once(function(hit)
					local player = game.Players:GetPlayerFromCharacter(hit.Parent)
					table.insert(log, "coin:" .. (player and player.Name or "?"))
				end)
				coin.TouchEnded:Once(function() table.insert(log, "ended") end)
				make("Decor", Vector3.new(6, 3, 0), Vector3.one, true).Name = "Decor"
				local target = make("Target", Vector3.new(0, 200, 50), Vector3.new(1, 9, 9), true)
				target.Touched:Connect(function(hit) table.insert(log, "target:" .. hit.Name) end)
				local bullet = make("Bullet", Vector3.new(-50.3, 200, 50), Vector3.one * 0.5, false)
				bullet.AssemblyLinearVelocity = Vector3.new(300, 0, 0)
				game.Players:GetPlayers()[1].Character.Humanoid:MoveTo(Vector3.new(12, 0, 0))
				task.wait(1.5)
				table.sort(log)
				out(table.unpack(log))
			]], 95)
			t.eq(got, { "coin:Player1", "ended", "target:Bullet" })
		end)
	end)

	t.test("Fidelity: Humanoid MoveTo walks, MoveToFinished can be awaited, ForceField blocks damage, death respawns", function()
		sandbox({ players = 1 }, function(sim)
			local got = run(sim, [[
				local player = game.Players:GetPlayers()[1]
				local char = player.Character
				local hum = char.Humanoid
				local start = os.clock()
				hum:MoveTo(Vector3.new(32, 0, 0))
				local early = char.HumanoidRootPart.Position.X
				local reached = hum.MoveToFinished:Wait()
				local took = os.clock() - start
				local shield = Instance.new("ForceField", char)
				hum:TakeDamage(50)
				local shielded = hum.Health
				shield:Destroy()
				hum.Health = 500
				local clamped = hum.Health
				hum:TakeDamage(1000)
				local dead = hum.Health
				task.wait(5.2)
				out(early, reached, took > 1.8 and took < 2.3, shielded, clamped, dead, player.Character ~= char, player.Character.Humanoid.Health)
			]], 460)
			t.eq(got, { 0, true, true, 100, 100, 0, true, 100 })
		end)
	end)

	t.test("Fidelity: property writes are type checked and coerced; classes, attributes and params are validated", function()
		sandbox({ players = 0 }, function(sim)
			local got = run(sim, [[
				local p, label = Instance.new("Part"), Instance.new("TextLabel")
				local function fails(fn) return not pcall(fn) end
				label.Text = 5
				p.Material = "Neon"
				p.Name = 12
				local folder = Instance.new("Folder")
				p.Parent = folder
				local bad = 0
				for _, fn in {
					function() p.Size = 5 end, function() p.Anchored = nil end, function() p.Foo = 1 end,
					function() Instance.new("Blorp") end, function() Instance.new("BasePart") end,
					function() p:SetAttribute("a", {}) end, function() p:SetAttribute("a b", 1) end,
					function() p:GetPropertyChangedSignal("Foo") end, function() folder:FindFirstChild(nil) end,
					function() RaycastParams.new().FilterDescendantInstances = {} end, function() folder:FireServer() end,
				} do bad += if fails(fn) then 1 else 0 end
				local menu = Instance.new("ScreenGui")
				Instance.new("TextButton", menu).Name = "Play"
				local dead = Instance.new("Folder")
				dead:Destroy()
				out(label.Text, p.Material == Enum.Material.Neon, folder:FindFirstChild(12) == p, bad, typeof(menu.Play),
					pcall(function() Instance.new("Part").Parent = dead end))
			]])
			t.eq(got, { "5", true, true, 11, "Instance", true })
		end)
	end)

	t.test("Fidelity: DataStore and JSON reject or reshape what Roblox cannot store", function()
		sandbox({ players = 1 }, function(sim)
			local got = run(sim, [[
				local ds = game:GetService("DataStoreService"):GetDataStore("Fidelity")
				local ordered = game:GetService("DataStoreService"):GetOrderedDataStore("Fidelity")
				local http = game:GetService("HttpService")
				local cycle = {}
				cycle.self = cycle
				local bad = 0
				for _, value in {{p = Vector3.one}, {p = workspace}, {p = Enum.Material.Neon}, function() end, cycle, "\255"} do
					if not pcall(ds.SetAsync, ds, "k", value) then bad += 1 end
				end
				if not pcall(ds.SetAsync, ds, "k", nil) then bad += 1 end
				if not pcall(ds.SetAsync, ds, string.rep("k", 51), 1) then bad += 1 end
				if not pcall(ordered.SetAsync, ordered, "k", 1.5) then bad += 1 end
				if not pcall(ds.UpdateAsync, ds, "k", function() task.wait() return 1 end) then bad += 1 end
				ds:SetAsync(55, {[101] = true})
				local value, info = ds:GetAsync("55")
				out(bad, value["101"], #info:GetUserIds(), http:JSONEncode({}), http:JSONEncode({a = Vector3.one}))
			]])
			t.eq(got, { 10, true, 0, "[]", '{"a":null}' })
			t.eq(run(sim, [[out(pcall(function() game:GetService("DataStoreService"):GetDataStore("x") end))]], 1, sim:getClient(1))[1], false)
		end)
	end)

	t.test("Fidelity: frame events reach clients, empty terrain is not solid, fallen parts are destroyed, assemblies share velocity", function()
		sandbox({ players = 1 }, function(sim)
			local got = run(sim, [[
				local n = {}
				for _, name in {"Stepped", "PreSimulation", "PostSimulation"} do
					game:GetService("RunService")[name]:Connect(function() n[name] = (n[name] or 0) + 1 end)
				end
				task.wait(0.1)
				out((n.Stepped or 0) > 3, (n.PreSimulation or 0) > 3, (n.PostSimulation or 0) > 3)
			]], 8, sim:getClient(1))
			t.eq(got, { true, true, true })
			got = run(sim, [[
				local function drop(pos)
					local p = Instance.new("Part")
					p.Position = pos
					p.Parent = workspace
					return p
				end
				local low = drop(Vector3.new(300, -480, 0))
				local a, b = drop(Vector3.new(0, 900, 300)), drop(Vector3.new(3, 900, 300))
				local weld = Instance.new("WeldConstraint", a)
				weld.Part0, weld.Part1 = a, b
				task.wait()
				b.AssemblyLinearVelocity = Vector3.new(60, 0, 0)
				task.wait(0.6)
				out(workspace:Raycast(Vector3.new(500, 900, 500), Vector3.new(0, -2000, 0)) == nil, low.Parent == nil,
					a.Position.X > 30, a.AssemblyMass > a.Mass, b.AssemblyRootPart == a, workspace:GetServerTimeNow() > 1.6e9)
			]], 45)
			t.eq(got, { true, true, true, true, true, true })
		end)
	end)

	t.test("Fidelity: a module must return exactly one value and unknown enum items are reported", function()
		sandbox({ players = 0 }, function(sim)
			t.eq(run(sim, [[
				local m = Instance.new("ModuleScript")
				m.Source = "local x = 1"
				out((pcall(require, m)), Enum.KeyCode.Spacebarr == nil)
			]]), { false, false })
			t.ok(sim:getWarnings()[1].text:find("Enum.KeyCode.Spacebarr", 1, true))
		end)
	end)

	t.test("Fidelity: scripts start at runtime, in ReplicatedFirst and by RunContext; .model.json builds instances", function()
		withProject({
			["default.project.json"] = [[{"name":"Scripts","tree":{"$className":"DataModel",
				"ReplicatedFirst":{"$className":"ReplicatedFirst","$path":"first"},
				"ReplicatedStorage":{"$className":"ReplicatedStorage","$path":"shared"},
				"ServerStorage":{"$className":"ServerStorage","$path":"storage"}}}]],
			["first/Loading.client.luau"] = "_G.loading = true",
			["shared/Glow.model.json"] = [[{"className":"Folder","children":[{"name":"Lamp","className":"PointLight","properties":{"Brightness":3}}]}]],
			["shared/Both.server.luau"] = "_G.context = true",
			["shared/Both.meta.json"] = [[{"properties":{"RunContext":"Client"}}]],
			["storage/Npc/Brain.server.luau"] = "_G.brain = (_G.brain or 0) + 1",
		}, function(root)
			local sim = SimWorld.boot(root, { players = 1 })
			local ok, err = pcall(function()
				local client = sim:getClient(1)
				t.eq({ client.globals.loading, client.globals.context, sim.server.globals.context, sim.server.globals.brain }, { true, true, nil, nil })
				t.eq(client.game.ReplicatedStorage.Glow.Lamp.Brightness, 3)
				sim:evalServer("for _ = 1, 2 do game.ServerStorage.Npc:Clone().Parent = workspace end")
				sim:step()
				t.eq(sim.server.globals.brain, 2)
				sim:assertNoErrors()
			end)
			sim:destroy()
			if not ok then error(err, 0) end
		end)
	end)

	t.test("Coverage: humanoids stand at HipHeight, climb steps and ramps, ignore passable things and stop at a wall", function()
		sandbox({ players = 0 }, function(sim)
			local got = run(sim, [[
				local function block(class, size, cf, group)
					local p = Instance.new(class)
					p.Size, p.CFrame, p.Anchored = size, cf, true
					if group then p.CollisionGroup = group end
					p.Parent = workspace
					return p
				end
				block("Part", Vector3.new(400, 1, 400), CFrame.new(0, -0.5, 0))
				local function npc(x, z, group)
					local model = Instance.new("Model")
					local root = Instance.new("Part")
					root.Name, root.Size, root.Position = "HumanoidRootPart", Vector3.new(2, 2, 1), Vector3.new(x, 3, z)
					if group then root.CollisionGroup = group end
					root.Parent = model
					local hum = Instance.new("Humanoid")
					hum.RigType, hum.HipHeight, hum.Parent = Enum.HumanoidRigType.R15, 2, model
					model.PrimaryPart = root
					model.Parent = workspace
					return hum, root
				end
				local physics = game:GetService("PhysicsService")
				physics:RegisterCollisionGroup("Npc")
				physics:CollisionGroupSetCollidable("Npc", "Npc", false)
				local idle, idleRoot = npc(-40, 0)
				block("Part", Vector3.new(4, 1.5, 10), CFrame.new(6, 0.75, 0)) -- step
				block("WedgePart", Vector3.new(10, 6, 12), CFrame.new(10, 3, 40) * CFrame.Angles(0, math.pi / 2, 0)) -- ramp up to x=16
				block("Part", Vector3.new(10, 6, 10), CFrame.new(21, 3, 40))
				block("Part", Vector3.new(1, 10, 10), CFrame.new(6, 5, 80)) -- wall
				block("MeshPart", Vector3.new(4, 10, 10), CFrame.new(6, 5, 120)) -- could be an arch: the shape is unknown
				local lanes = { step = { npc(0, 0) }, ramp = { npc(0, 40) }, wall = { npc(0, 80) }, mesh = { npc(0, 120) }, group = { npc(0, 160, "Npc") } }
				local _, other = npc(8, 160, "Npc")
				other.Anchored = true
				local reached, top = {}, {}
				for name, lane in lanes do
					top[name] = 0
					lane[1].MoveToFinished:Connect(function(ok) reached[name] = ok end)
					lane[1]:MoveTo(Vector3.new(20, 0, lane[2].Position.Z))
				end
				for _ = 1, 540 do
					task.wait()
					for name, lane in lanes do top[name] = math.max(top[name], lane[2].Position.Y) end
				end
				idle.PlatformStand = true
				local stood = idleRoot.Position.Y
				task.wait(1)
				out(math.round(stood * 10), math.round(idleRoot.Position.Y), reached.step, math.round(top.step * 10), reached.ramp,
					math.round(lanes.ramp[2].Position.Y * 10), reached.wall, reached.mesh, reached.group)
			]], 620)
			t.eq(got, { 30, 1, true, 45, true, 90, false, true, true })
		end)
	end)

	t.test("Coverage: rays hit the slope of a wedge, not its bounding box", function()
		local ctx, ws, physics = makeEnv()
		local wedge = Instance.new("WedgePart", ctx)
		wedge.Size, wedge.Position, wedge.Anchored, wedge.Parent = Vector3.new(4, 4, 4), Vector3.new(0, 2, 0), true, ws
		local hit = physics:raycast(ws, Vector3.new(0, 10, 0), Vector3.new(0, -20, 0))
		t.vec(hit.Position, 0, 2, 0)
		t.vec(hit.Normal, 0, math.sqrt(0.5), -math.sqrt(0.5))
		t.vec(physics:raycast(ws, Vector3.new(0, 3, -10), Vector3.new(0, 0, 20)).Position, 0, 3, 1)
		t.vec(physics:raycast(ws, Vector3.new(0, 3, 10), Vector3.new(0, 0, -20)).Position, 0, 3, 2)
		t.eq(physics:raycast(ws, Vector3.new(0, 3.5, -10), Vector3.new(0, 0, 10.5)), nil, "above the low front")
	end)

	t.test("Coverage: API newer than Lune's database is accepted and reported as a gap; typos and wrong types still fail", function()
		sandbox({ players = 0 }, function(sim)
			local got = run(sim, [[
				local corner, emitter, frame = Instance.new("UICorner"), Instance.new("ParticleEmitter"), Instance.new("Frame")
				local unset = corner.TopLeftRadius
				corner.TopLeftRadius = UDim.new(0, 8)
				emitter.FlipbookBlendFrames = true
				frame.InputSink = Enum.InputSink.All
				local decal = Instance.new("Decal")
				local tween = game:GetService("TweenService"):Create(decal, TweenInfo.new(0.1), {Rotation = 90})
				tween:Play()
				tween.Completed:Wait()
				game:GetService("LogService").MessageOut:Connect(function() end)
				game:GetService("TextChatService").OnIncomingMessage = nil
				game:GetService("DataStoreService"):GetDataStore("b"):SetAsync("k", buffer.create(4))
				debug.profilebegin("x")
				debug.profileend()
				out(unset == UDim.new(), corner.TopLeftRadius.Offset, emitter.FlipbookBlendFrames, frame.InputSink.Name, decal.Rotation,
					Enum.PreferredInput.MicroGamepad.Value, Enum.InputSink:FromName("Activate").Value,
					Instance.new("AudioWindSynthesizer").ClassName, game:GetService("EncodingService").ClassName,
					(pcall(function() corner.TopLeftRadius = 8 end)), select(2, pcall(function() corner.TopLeftRadius = 8 end)), (pcall(function() corner.TopLeftRadios = UDim.new() end)))
			]], 20)
			t.eq({ table.unpack(got, 1, 10) }, { true, 8, true, "All", 90, 3, 1, "AudioWindSynthesizer", "EncodingService", false })
			t.ok(tostring(got[11]):find("UDim expected, got number", 1, true), tostring(got[11]))
			t.eq(got[12], false)
			local gaps = {}
			for _, gap in sim:getSimGaps() do gaps[gap.className .. "." .. gap.member] = true end
			for _, name in { "UICorner.TopLeftRadius", "LogService.MessageOut", "AudioWindSynthesizer.Instance.new" } do
				t.ok(gaps[name], name .. " is reported")
			end
			-- Stored and read back like any other property rbxsim does not simulate: nothing to report.
			for _, name in { "ParticleEmitter.FlipbookBlendFrames", "Frame.InputSink" } do
				t.eq(gaps[name], nil, name)
			end
			t.eq(gaps["UICorner.TopLeftRadios"], nil)
			t.eq(#sim:getWarnings(), 0)
		end)
	end)

	t.test("Coverage: VideoFrame and AudioPlayer play, pause and stop with their own properties", function()
		sandbox({ players = 0 }, function(sim)
			t.eq(run(sim, [[
				local video, audio, log = Instance.new("VideoFrame"), Instance.new("AudioPlayer"), {}
				video.Played:Connect(function() table.insert(log, "played") end)
				video.Paused:Connect(function() table.insert(log, "paused") end)
				audio:GetPropertyChangedSignal("IsPlaying"):Connect(function() table.insert(log, audio.IsPlaying) end)
				audio.TimePosition = 2
				video:Play()
				local playing = video.Playing
				video:Pause()
				audio:Play()
				audio:Stop()
				out(playing, video.Playing, audio.IsPlaying, audio.TimePosition, table.unpack(log))
			]]), { true, false, false, 2, "played", "paused", true, false })
			t.eq(sim:getSimGaps(), {})
		end)
	end)

	t.test("Coverage: ProximityPromptService.PromptTriggered fires on both sides", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			sim:evalServer("local p = Instance.new('ProximityPrompt') p.Name = 'Talk' p.Parent = Instance.new('Part', workspace)")
			sim:step()
			local listen = "game:GetService('ProximityPromptService').PromptTriggered:Connect(function(p, who) _G.hit = {p.Name, who.Name} end)"
			sim:evalServer(listen)
			client:eval(listen)
			client:triggerPrompt("Talk")
			t.eq({ sim.server.globals.hit, client.globals.hit }, { { "Talk", client.name or client.Name }, { "Talk", client.name or client.Name } })
			t.eq(sim:getSimGaps(), {})
		end)
	end)

	t.test("Coverage: prompts answer their key in reach, honour HoldDuration, and work when a client made them", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			sim:advance(0.2, 30)
			sim:evalServer([[
				local root = game.Players:GetPlayers()[1].Character.HumanoidRootPart
				_G.log = {}
				for name, at in { Tap = Vector3.new(3, 0, -4), Hold = Vector3.new(-3, 0, -4), Hidden = Vector3.new(0, 0, -8) } do
					local part = Instance.new("Part")
					part.Name, part.Anchored, part.Size, part.Position = name, true, Vector3.one, root.Position + at
					part.Parent = workspace
					local prompt = Instance.new("ProximityPrompt")
					prompt.Name, prompt.Parent = name .. "Prompt", part
					for _, event in { "Triggered", "TriggerEnded" } do
						prompt[event]:Connect(function() table.insert(_G.log, name .. event) end)
					end
				end
				workspace.Hold.HoldPrompt.HoldDuration, workspace.Hold.HoldPrompt.KeyboardKeyCode = 0.5, Enum.KeyCode.F
				workspace.Hidden.HiddenPrompt.KeyboardKeyCode = Enum.KeyCode.G
				local wall = Instance.new("Part")
				wall.Anchored, wall.Size, wall.Position, wall.Parent = true, Vector3.new(40, 40, 1), root.Position + Vector3.new(0, 0, -6), workspace
			]])
			client:eval([[
				_G.shown = {}
				local service = game:GetService("ProximityPromptService")
				service.PromptShown:Connect(function(p) table.insert(_G.shown, "+" .. p.Name) end)
				service.PromptHidden:Connect(function(p) table.insert(_G.shown, "-" .. p.Name) end)
			]])
			sim:advance(0.1, 30)
			local function log() return sim:evalServer("local out = table.concat(_G.log, ' ') table.clear(_G.log) return out") end
			client:pressKey("E")
			t.eq(log(), "TapTriggered TapTriggerEnded")
			client:pressKey("F")
			sim:advance(0.6, 30)
			t.eq(log(), "", "let go before HoldDuration")
			client:pressKey("F", 0.6)
			sim:advance(1, 30)
			t.eq(log(), "HoldTriggered HoldTriggerEnded")
			client:keyDown("F")
			client:eval("workspace.Hold.HoldPrompt.Enabled = false")
			sim:step(0.6)
			client:keyUp("F")
			client:eval("workspace.Hold.HoldPrompt.Enabled = true")
			t.eq(log(), "", "disabled during the hold")
			client:pressKey("G")
			t.eq(log(), "", "a wall blocks the line of sight")
			sim:evalServer("workspace.Tap.Position += Vector3.new(50, 0, 0)")
			sim:advance(0.1, 30)
			client:pressKey("E")
			t.eq(log(), "", "out of MaxActivationDistance")
			t.eq(table.concat(client.globals.shown, " "):gsub("+HoldPrompt ", ""), "+TapPrompt -HoldPrompt -TapPrompt +HoldPrompt")
			client:eval([[
				local mine = Instance.new("ProximityPrompt")
				mine.Name, mine.Parent = "Mine", workspace.Hold
				mine.Triggered:Connect(function(who) _G.mine = who.Name end)
			]])
			client:triggerPrompt("Mine")
			t.eq(client.globals.mine, client.name or client.Name)
			t.eq(sim:getSimGaps(), {})
		end)
	end)

	t.test("Coverage: the default camera takes over again after a cutscene and keeps to the zoom limits", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			client:eval([==[
				local script = Instance.new("LocalScript")
				script.Source = [[
					local camera = workspace.CurrentCamera
					camera.CameraType = Enum.CameraType.Scriptable
					camera.CFrame = CFrame.new(100, 50, 0) * CFrame.Angles(0, 1, 0)
					task.wait(1)
					camera.CameraType = Enum.CameraType.Custom
					task.wait(1)
					game:GetService("RunService"):BindToRenderStep("Jump", 100, function()
						camera.CFrame = CFrame.new(500, 0, 0)
						game:GetService("RunService"):UnbindFromRenderStep("Jump")
					end)
					task.wait(0.2)
					game:GetService("TweenService"):Create(camera, TweenInfo.new(0.1), { CFrame = CFrame.new(500, 0, 0) }):Play()
				]]
				script.Parent = game.Players.LocalPlayer.PlayerGui
			]==])
			local function away() return client:eval("return (workspace.CurrentCamera.CFrame.Position - game.Players.LocalPlayer.Character.HumanoidRootPart.Position).Magnitude") end
			sim:advance(0.5, 30)
			t.near(client:eval("return workspace.CurrentCamera.CFrame.Position.X"), 100, 1e-3)
			sim:advance(1, 30)
			t.near(away(), 14.56, 0.01)
			t.near(client:eval("return workspace.CurrentCamera.CFrame.LookVector.X"), -math.sin(1), 1e-3, "looks where the cutscene looked")
			sim:advance(1, 30)
			t.near(away(), 14.56, 0.01, "a script's CFrame under Custom lasts one frame")
			client:eval("game.Players.LocalPlayer.CameraMaxZoomDistance = 6")
			sim:step()
			t.near(away(), 6, 0.01)
			client:eval("game.Players.LocalPlayer.CameraMaxZoomDistance = 100")
			sim:step()
			t.near(away(), 6, 0.01, "a looser limit does not zoom back out")
			client:eval([==[
				workspace.CurrentCamera.CFrame = CFrame.new(1, 2, 3)
				local shake = Instance.new("LocalScript")
				shake.Source = "game:GetService('RunService').RenderStepped:Connect(function() workspace.CurrentCamera.CFrame *= CFrame.new(0, 1e-5, 0) end)"
				shake.Parent = game.Players.LocalPlayer.PlayerGui
			]==])
			sim:advance(0.2, 30)
			t.near(client:eval("return workspace.CurrentCamera.CFrame.Position.X"), 1, 1e-3, "a scenario's camera holds while the game shakes it")
			client:eval("workspace.CurrentCamera.CameraType = Enum.CameraType.Custom")
			sim:advance(0.1, 30)
			t.near(away(), 6, 0.01, "until the scenario hands it back")
		end)
	end)

	t.test("Coverage: joints made or changed on a client move their parts; eval passes arguments and returns its error", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			sim:evalServer([[
				local a = Instance.new("Part")
				a.Name, a.Anchored, a.Position, a.Parent = "A", true, Vector3.new(0, 20, 0), workspace
				local b = Instance.new("Part")
				b.Name, b.Parent = "B", workspace
				local joint = Instance.new("Motor6D")
				joint.Part0, joint.Part1, joint.C0, joint.Parent = a, b, CFrame.new(0, 3, 0), a
			]])
			sim:advance(0.1, 30)
			client:eval("workspace.A.Motor6D.C0 = CFrame.new(0, 6, 0)")
			sim:step()
			t.near(client:eval("return workspace.B.Position.Y"), 26, 1e-3, "a local C0 change")
			client:eval([[
				local hat = Instance.new("Part")
				hat.Name, hat.Parent = "Hat", workspace
				local joint = Instance.new("Motor6D")
				joint.Part0, joint.Part1, joint.C0, joint.Parent = workspace.A, hat, CFrame.new(0, -2, 0), hat
			]])
			sim:step()
			t.near(client:eval("return workspace.Hat.Position.Y"), 18, 1e-3, "a client-made joint")
			sim:evalServer("workspace.A.Position = Vector3.new(0, 40, 0)")
			sim:advance(0.1, 30)
			t.near(client:eval("return workspace.Hat.Position.Y"), 38, 1e-3, "follows a replicated part")
			sim:evalServer([[
				for i, name in { "Frame", "Door" } do
					local p = Instance.new("Part")
					p.Name, p.Anchored, p.Position, p.Parent = name, true, Vector3.new(50 + i * 5, 5, 0), workspace
				end
				local weld = Instance.new("WeldConstraint")
				weld.Part0, weld.Part1, weld.Parent = workspace.Frame, workspace.Door, workspace.Frame
				local npc = Instance.new("Part")
				npc.Name, npc.Position, npc.Parent = "Npc", Vector3.new(200, 500, 0), workspace
			]])
			sim:advance(0.1, 30)
			client:eval([[
				workspace.Door.Position += Vector3.yAxis * 10
				local cap = Instance.new("Part")
				cap.Name, cap.Parent = "Cap", workspace
				local weld = Instance.new("Weld")
				weld.Part0, weld.Part1, weld.C0, weld.Parent = cap, workspace.Npc, CFrame.new(0, -3, 0), cap
			]])
			sim:advance(0.1, 30)
			t.near(client:eval("return workspace.Door.Position.Y"), 15, 1e-3, "a joint does not move an anchored part")
			t.near(client:eval("return workspace.Npc.Position.X"), 200, 1e-3, "a client's weld does not lead the server's part")
			t.near(client:eval("return workspace.Cap.Position.Y - workspace.Npc.Position.Y"), 3, 1e-3)
			t.eq(client:eval("local a, b = ... return a + b", 2, 3), 5)
			sim:evalServer("game:GetService('ScriptContext').Error:Connect(function(m) if m:find('boom') then error('listener') end end)")
			local value, problem = sim:evalServer("error('boom')")
			t.eq(value, nil)
			t.contains(problem, "boom")
			t.eq(select("#", sim:evalServer("error(nil)")), 2, "an error without a message is still reported")
		end)
	end)

	t.test("Coverage: a client leaves a rig the server moves alone until a local script changes a joint", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			sim:evalServer([[
				local a = Instance.new("Part")
				a.Name, a.Anchored, a.Position, a.Parent = "A", true, Vector3.new(0, 20, 0), workspace
				local b = Instance.new("Part")
				b.Name, b.Parent = "B", workspace
				local joint = Instance.new("Motor6D")
				joint.Part0, joint.Part1, joint.C0, joint.Parent = a, b, CFrame.new(0, 3, 0), a
				Instance.new("ParticleEmitter", a)
				game:GetService("RunService").Heartbeat:Connect(function() a.Position += Vector3.new(0.1, 0, 0) end)
			]])
			sim:advance(0.5, 30)
			local solves, solve = 0, client.physics._solveJoints
			client.physics._solveJoints = function(self, index)
				if index.vm == client then solves += 1 end
				return solve(self, index)
			end
			client:eval("workspace.A.ParticleEmitter.Enabled = false")
			sim:advance(0.5, 30)
			t.eq(solves, 0, "frames solved for parts only the server moves")
			t.near(client:eval("return workspace.B.Position.Y"), 23, 1e-3)
			client:eval("workspace.A.Motor6D.C0 = CFrame.new(0, 6, 0)")
			sim:advance(0.5, 30)
			client.physics._solveJoints = solve
			t.near(client:eval("return workspace.B.Position.Y"), 26, 1e-3, "a local change outlasts later server updates")
			t.near(client:eval("return workspace.B.Position.X - workspace.A.Position.X"), 0, 1e-3)
		end)
	end)

	t.test("Coverage: a client's own joints do not disturb server animation, and its own rigs follow Part0", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			sim:evalServer([[
				local model = Instance.new("Model")
				model.Name = "Npc"
				for i, name in { "Root", "Arm", "Head" } do
					local p = Instance.new("Part")
					p.Name, p.Anchored, p.Position, p.Parent = name, i == 1, Vector3.new(50, 5, 0), model
				end
				for _, name in { "Arm", "Head" } do
					local joint = Instance.new("Motor6D")
					joint.Name, joint.Part0, joint.Part1, joint.Parent = name, model.Root, model[name], model.Root
				end
				model.PrimaryPart, model.Parent = model.Root, workspace
				local clip = Instance.new("KeyframeSequence")
				for _, time in { 0, 1 } do
					local frame, root, arm = Instance.new("Keyframe"), Instance.new("Pose"), Instance.new("Pose")
					frame.Time, root.Name, arm.Name, arm.CFrame = time, "Root", "Arm", CFrame.new(5, 0, 0)
					arm.Parent, root.Parent, frame.Parent = root, frame, clip
				end
				local track = Instance.new("AnimationController", model):LoadAnimation(clip)
				track.Looped = true
				track:Play(0)
				track:AdjustSpeed(0) -- a constant pose is sent only once
				game:GetService("RunService").Heartbeat:Connect(function() model.Root.Position += Vector3.new(0, 0, 0.1) end)
			]])
			sim:advance(0.3, 30)
			client:eval([[
				workspace.Npc.Root.Head.C0 = CFrame.new(0, 3, 0)
				local model = Instance.new("Model")
				model.Name = "Pet"
				for _, name in { "Tail", "Body" } do
					local p = Instance.new("Part")
					p.Name, p.CanCollide, p.Position, p.Parent = name, false, Vector3.new(0, 50, 0), model
				end
				local weld = Instance.new("Weld")
				weld.Part0, weld.Part1, weld.C0, weld.Parent = model.Body, model.Tail, CFrame.new(0, 0, 2), model.Body
				model.Parent = workspace
			]])
			sim:advance(0.3, 30)
			t.near(client:eval("return workspace.Npc.Arm.Position.X"), 55, 1e-3, "the server's pose")
			t.near(client:eval("return workspace.Npc.Head.Position.Y"), 8, 1e-3, "the client's C0")
			client:eval("workspace.Pet.Body.CFrame = CFrame.new(70, 70, 0)")
			sim:step()
			t.vec(client:eval("return workspace.Pet.Body.Position"), 70, 70, 0)
			t.vec(client:eval("return workspace.Pet.Tail.Position"), 70, 70, 2)
			-- The server's pose returns when a track this client played on the joint stops.
			client:eval([[
				local clip = Instance.new("KeyframeSequence")
				for _, time in { 0, 1 } do
					local frame, root, arm = Instance.new("Keyframe"), Instance.new("Pose"), Instance.new("Pose")
					frame.Time, root.Name, arm.Name, arm.CFrame = time, "Root", "Arm", CFrame.new(9, 0, 0)
					arm.Parent, root.Parent, frame.Parent = root, frame, clip
				end
				_G.wave = workspace.Npc.AnimationController:LoadAnimation(clip)
				_G.wave.Looped = true
				_G.wave:Play(0)
			]])
			sim:advance(0.2, 30)
			t.near(client:eval("return workspace.Npc.Arm.Position.X"), 59, 1e-3, "the client's own track")
			client:eval("_G.wave:Stop(0)")
			sim:advance(0.2, 30)
			t.near(client:eval("return workspace.Npc.Arm.Position.X"), 55, 1e-3, "the server's pose again")
			-- A listener that answers the server's write makes a local change.
			client:eval([[
				local joint = workspace.Npc.Root.Head
				joint:GetPropertyChangedSignal("C0"):Connect(function() joint.C0 = CFrame.new(0, 9, 0) end)
			]])
			client.ctx.jointsChanged = nil
			sim:evalServer("workspace.Npc.Root.Head.C0 = CFrame.new(0, 4, 0)")
			sim:advance(0.1, 30)
			t.near(client:eval("return workspace.Npc.Head.Position.Y"), 14, 1e-3)
		end)
	end)

	t.test("Coverage: a client indexes its map only when a script moves a jointed part", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			client:eval([[
				local spark = Instance.new("Part")
				spark.Name, spark.Anchored, spark.Parent = "Spark", true, workspace
				workspace.ChildAdded:Connect(function(child)
					if child.Name == "Lead" then child.CFrame = CFrame.new(100, 20, 0) end
				end)
			]])
			sim:advance(0.1, 30)
			client:eval("workspace.Spark.CFrame = CFrame.new(0, 90, 0)")
			sim:step()
			t.eq(rawget(client.workspace, "__physicsIndex"), nil, "an effect without joints needs no index")
			sim:evalServer([[
				local lead, tail = Instance.new("Part"), Instance.new("Part")
				lead.Name, lead.Anchored, tail.Name, tail.Parent = "Lead", true, "Tail", lead
				local weld = Instance.new("Weld")
				weld.Part0, weld.Part1, weld.C0, weld.Parent = lead, tail, CFrame.new(0, 2, 0), lead
				lead.Parent = workspace
			]])
			sim:step()
			t.vec(client:eval("return workspace.Lead.Tail.Position"), 100, 22, 0)
			-- A server's WeldConstraint keeps the server's offset, even when this client moves the part first.
			sim:evalServer([[
				local door, knob, weld = Instance.new("Part"), Instance.new("Part"), Instance.new("WeldConstraint")
				door.Name, door.Anchored, door.Position = "Door", true, Vector3.new(0, 10, 0)
				knob.Name, knob.Position, knob.Parent = "Knob", Vector3.new(2, 10, 0), door
				weld.Part0, weld.Part1, weld.Parent, door.Parent = door, knob, door, workspace
			]])
			sim:advance(0.1, 30)
			client:eval("workspace.Door.Position = Vector3.new(0, 30, 0)")
			sim:step()
			t.vec(client:eval("return workspace.Door.Knob.Position"), 2, 30, 0)
			-- The server ties the same weld elsewhere and back with a new offset before the client looks again.
			sim:evalServer([[
				local weld, knob = workspace.Door.WeldConstraint, workspace.Door.Knob
				weld.Part1 = nil
				task.wait()
				knob.Position = workspace.Door.Position + Vector3.new(5, 0, 0)
				weld.Part1 = knob
			]])
			sim:advance(0.2, 30)
			client:eval("workspace.Door.Position = Vector3.new(0, 40, 0)")
			sim:step()
			t.vec(client:eval("return workspace.Door.Knob.Position"), 5, 40, 0)
		end)
	end)

	t.test("Coverage: joints look once per model for a Humanoid, and a weld tied again takes a new offset", function()
		sandbox({ players = 1 }, function(sim)
			sim:evalServer([[
				local map = Instance.new("Model")
				map.Name = "Map"
				for i = 1, 20 do
					local a, b, weld = Instance.new("Part"), Instance.new("Part"), Instance.new("WeldConstraint")
					a.Anchored, b.Anchored, a.Position, b.Position = true, true, Vector3.new(i * 9, 5, 0), Vector3.new(i * 9, 9, 0)
					a.Name, a.Parent, b.Parent, weld.Part0, weld.Part1, weld.Parent = "A" .. i, map, map, a, b, a
				end
				map.Parent = workspace
			]])
			sim:step()
			local looks, map = 0, sim.server.workspace.Map
			rawset(map, "FindFirstChildOfClass", function(self, class)
				looks += 1
				return sim.server.workspace.FindFirstChildOfClass(self, class)
			end)
			sim:evalServer("Instance.new('Part').Parent = workspace")
			sim:step()
			t.eq(looks, 1)
			sim:evalServer([[
				local weld = workspace.Map.A1.WeldConstraint
				local b = weld.Part1
				b.Anchored = false
				weld.Part1 = nil
				b.Position = workspace.Map.A1.Position + Vector3.new(0, 7, 0)
				b.Name, weld.Part1 = "B1", b
			]])
			sim:step()
			sim:evalServer("workspace.Map.A1.Position = Vector3.new(0, 50, 0)")
			sim:step()
			t.vec(sim:evalServer("return workspace.Map.B1.Position"), 0, 57, 0)
		end)
	end)

	t.test("Coverage: a Humanoid coming or going changes whether joints move anchored parts", function()
		sandbox({ players = 1 }, function(sim)
			sim:evalServer([[
				local model = Instance.new("Model")
				model.Name = "Rig"
				for i, name in { "Base", "Limb" } do
					local p = Instance.new("Part")
					p.Name, p.Anchored, p.Position, p.Parent = name, true, Vector3.new(50, 3 + i, 0), model
				end
				local joint = Instance.new("Motor6D")
				joint.Part0, joint.Part1, joint.C0, joint.Parent = model.Base, model.Limb, CFrame.new(0, 2, 0), model.Base
				model.Parent = workspace
			]])
			sim:step()
			sim:evalServer("Instance.new('Humanoid').Parent = workspace.Rig workspace.Rig.Base.Position = Vector3.new(90, 5, 0)")
			sim:step()
			t.near(sim:evalServer("return workspace.Rig.Limb.Position.Y"), 7, 1e-3)
			sim:evalServer("workspace.Rig.Humanoid:Destroy() workspace.Rig.Limb.Position = Vector3.new(90, 37, 0)")
			sim:step()
			t.near(sim:evalServer("return workspace.Rig.Limb.Position.Y"), 37, 1e-3)
		end)
	end)

	t.test("Coverage: a prompt takes its key from an action, holds end one by one, and the server checks reach", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			sim:advance(0.2, 30)
			sim:evalServer([[
				local root = game.Players:GetPlayers()[1].Character.HumanoidRootPart
				_G.log = {}
				for name, hold in { Tap = 0, Long = 0.2 } do
					local part = Instance.new("Part")
					part.Name, part.Anchored, part.CanCollide, part.Size = name, true, false, Vector3.one
					part.Position, part.Parent = root.Position + Vector3.new(if name == "Tap" then -2 else 2, 0, -5), workspace
					local prompt = Instance.new("ProximityPrompt")
					prompt.Exclusivity, prompt.HoldDuration = Enum.ProximityPromptExclusivity.AlwaysShow, hold
					prompt.Parent = part
					prompt.Triggered:Connect(function() table.insert(_G.log, name) prompt.Enabled = name ~= "Tap" end)
				end
			]])
			client:eval([[
				_G.dash, _G.keys = 0, {}
				game:GetService("ContextActionService"):BindAction("Dash", function(_, state)
					if state == Enum.UserInputState.Begin then _G.dash += 1 end
				end, false, Enum.KeyCode.E)
				game:GetService("UserInputService").InputBegan:Connect(function(_, processed) table.insert(_G.keys, processed) end)
			]])
			sim:step()
			local function log() return sim:evalServer("local s = table.concat(_G.log, ',') table.clear(_G.log) return s") end
			client:pressKey("E", 0.3)
			sim:advance(0.4, 60)
			t.eq(log(), "Tap,Long", "one prompt hiding leaves the other's hold alone")
			t.eq(client:eval("return _G.dash"), 0, "the prompt took the key")
			t.eq(client:eval("return _G.keys[1]"), true, "UserInputService hears it as processed")
			client:keyDown("E")
			sim:stepFrames(11, 60)
			sim:evalServer("workspace.Long.Position += Vector3.new(100, 0, 0)")
			sim:stepFrames(4, 60)
			client:keyUp("E")
			t.eq(log(), "", "moved away on the server just before the hold ended")
			client:pressKey("E")
			t.eq(client:eval("return _G.dash"), 1, "out of reach, the action has the key")
			local function move(eval, vm, x)
				eval(vm, "game.Players:GetPlayers()[1].Character.HumanoidRootPart.CFrame += Vector3.new(" .. x .. ", 0, 0)")
			end
			client:keyDown("E")
			client:keyUp("E")
			sim:evalServer("workspace.Long.Position -= Vector3.new(100, 0, 0)")
			sim:step()
			client:keyDown("E")
			sim:stepFrames(11, 60)
			move(sim.evalServer, sim, 100)
			sim:stepFrames(4, 60)
			client:keyUp("E")
			t.eq(log(), "", "the server moved the player away just before the hold ended")
			move(client.eval, client, -100)
			client:pressKey("E", 0.3)
			sim:advance(0.4, 60)
			t.eq(log(), "Long", "a client owns its character, so its own move counts")
			move(sim.evalServer, sim, -100)
			sim:step()
			client:eval([[
				_G.spin = game:GetService("RunService").Stepped:Connect(function()
					game.Players.LocalPlayer.Character.HumanoidRootPart.CFrame *= CFrame.Angles(0, 0.1, 0)
				end)
			]])
			client:keyDown("E")
			sim:stepFrames(11, 60)
			move(sim.evalServer, sim, 100)
			sim:stepFrames(4, 60)
			client:keyUp("E")
			t.eq(log(), "", "turning is not moving")
			client:eval("_G.spin:Disconnect()")
			move(client.eval, client, -100)
			move(sim.evalServer, sim, -100)
			sim:step()
			client:keyDown("E")
			sim:stepFrames(11, 60)
			move(sim.evalServer, sim, 100)
			sim:stepFrames(4, 60)
			client:keyUp("E")
			t.eq(log(), "", "a local move ends with the server's next one, even back to where it was")
			move(sim.evalServer, sim, -100)
			sim:evalServer("game:GetService('ProximityPromptService').Enabled = false")
			sim:step()
			client:pressKey("E", 0.3)
			sim:advance(0.4, 60)
			t.eq(log(), "", "the server turned prompts off")
			sim:evalServer("game:GetService('ProximityPromptService').Enabled = true")
			sim:step()
			client:keyDown("E")
			sim:stepFrames(11, 60)
			sim:evalServer("game.Players:GetPlayers()[1]:LoadCharacter()")
			sim:stepFrames(4, 60)
			client:keyUp("E")
			t.eq(log(), "", "a new character does not finish the old one's hold")
			client:eval([[
				local prompt = workspace.Long.ProximityPrompt
				prompt.PromptButtonHoldEnded:Once(function()
					prompt.Enabled = true
					prompt:InputHoldBegin()
				end)
				prompt:InputHoldBegin()
			]])
			sim:step()
			client:eval("workspace.Long.ProximityPrompt.Enabled = false")
			sim:advance(0.3, 60)
			t.eq(log(), "Long", "a hold begun when another is cancelled goes on")
			client:eval("workspace.Long.ProximityPrompt:InputHoldEnd()")
			-- A trigger pull that a prompt takes stays hidden from actions, press to release.
			sim:evalServer("workspace.Long.ProximityPrompt.GamepadKeyCode = Enum.KeyCode.ButtonR2")
			client:connectGamepad(1)
			client:eval([[
				_G.pulls = 0
				game:GetService("ContextActionService"):BindAction("Shoot", function() _G.pulls += 1 end, false, Enum.KeyCode.ButtonR2)
			]])
			sim:step()
			client:setGamepadTrigger("R2", 1)
			sim:advance(0.3, 60)
			client:setGamepadTrigger("R2", 0)
			t.eq(log(), "Long")
			t.eq(client:eval("return _G.pulls"), 0)
			-- A pickup that destroys itself keeps the key until its release.
			client:eval([[
				_G.states = {}
				game:GetService("ContextActionService"):BindAction("Charge", function(_, state)
					table.insert(_G.states, state.Name)
				end, false, Enum.KeyCode.E)
			]])
			sim:evalServer([[
				workspace.Tap:Destroy()
				workspace.Long.ProximityPrompt.HoldDuration = 0
				workspace.Long.ProximityPrompt.Triggered:Connect(function() workspace.Long:Destroy() end)
			]])
			sim:step()
			client:pressKey("E", 0.2)
			sim:advance(0.3, 60)
			t.eq(client:eval("return #_G.states"), 0, "no release without its press")
			client:pressKey("E")
			t.eq(client:eval("return table.concat(_G.states, ',')"), "Begin,End")
			client:eval("workspace.CurrentCamera = nil")
			sim:step()
		end)
	end)

	t.test("Coverage: a prompt does not fire when the server took it away and the client has not heard yet", function()
		sandbox({ players = 1, latency = 0.1 }, function(sim)
			local client = sim:getClient(1)
			sim:advance(0.4, 60)
			sim:evalServer([[
				local part = Instance.new("Part")
				part.Name, part.Anchored, part.CanCollide = "Prize", true, false
				part.Position = game.Players:GetPlayers()[1].Character.HumanoidRootPart.Position + Vector3.new(0, 0, -6)
				part.Parent = workspace
				local prompt = Instance.new("ProximityPrompt")
				prompt.HoldDuration, prompt.Parent = 0.2, part
				_G.fired = 0
				prompt.Triggered:Connect(function() _G.fired += 1 end)
			]])
			local function fires(source)
				sim:advance(0.3, 60)
				client:keyDown("E")
				sim:stepFrames(11, 60)
				sim:evalServer(source)
				sim:stepFrames(4, 60)
				client:keyUp("E")
				return sim:evalServer("local n = _G.fired _G.fired = 0 return n")
			end
			t.eq(fires(""), 1, "nothing changed")
			t.eq(fires("game:GetService('ProximityPromptService').Enabled = false"), 0, "all prompts turned off")
			sim:evalServer("game:GetService('ProximityPromptService').Enabled = true")
			t.eq(fires([[
				local player = game.Players:GetPlayers()[1]
				local morph = Instance.new("Model")
				morph.Parent = workspace
				for _, child in player.Character:GetChildren() do child.Parent = morph end
				player.Character = morph
			]]), 0, "another character with the same root")
			t.eq(fires([[
				local char = game.Players:GetPlayers()[1].Character
				local old = char.HumanoidRootPart
				local new = Instance.new("Part")
				new.Name, new.Anchored, new.Position = old.Name, true, old.Position + Vector3.new(100, 0, 0)
				old.Parent, new.Parent = game:GetService("ReplicatedStorage"), char
			]]), 0, "the root replaced")
		end)
	end)
	t.test("Coverage: a value a server listener corrects reaches clients corrected", function()
		sandbox({ players = 1 }, function(sim)
			sim:advance(0.2, 30)
			sim:evalServer([[
				for _, name in { "First", "Second" } do
					local folder = Instance.new("Folder")
					folder.Name, folder.Parent = name, workspace
				end
				local part = Instance.new("Part")
				part.Name, part.Anchored, part.Parent = "Fixed", true, workspace
				local ref = Instance.new("ObjectValue")
				ref.Name, ref.Parent = "Ref", workspace
				Instance.new("Humanoid", workspace.Second)
				local crate = Instance.new("Folder", workspace)
				crate.Name = "Crate"
				Instance.new("IntValue", crate).Name = "Gem"
			]])
			sim:step()
			sim:evalServer([[
				local part, ref = workspace.Fixed, workspace.Ref
				part:GetPropertyChangedSignal("Position"):Once(function() part.Position = Vector3.new(0, 5, 0) end)
				part.Position = Vector3.new(0, 50, 0)
				part:GetPropertyChangedSignal("Orientation"):Once(function() part.Orientation = Vector3.zero end)
				part.Orientation = Vector3.new(0, 90, 0)
				part:GetAttributeChangedSignal("Coins"):Once(function() part:SetAttribute("Coins", 5) end)
				part:SetAttribute("Coins", 9)
				game:GetService("CollectionService"):GetInstanceAddedSignal("Hot"):Once(function() part:RemoveTag("Hot") end)
				part:AddTag("Hot")
				ref.Changed:Once(function() ref.Value = nil end)
				ref.Value = part
				workspace.First.ChildAdded:Connect(function(child) task.defer(function() child.Parent = workspace.Second end) end)
				Instance.new("IntValue", workspace.First).Name = "New"
				ref.Parent = workspace.First
				local human, crate = workspace.Second.Humanoid, workspace.Crate
				human:GetPropertyChangedSignal("MaxHealth"):Once(function() human.Health = human.MaxHealth end)
				human.MaxHealth = 5000
				crate.ChildRemoved:Once(function() crate:Destroy() end)
				crate.Gem.Parent = workspace
			]])
			sim:step()
			local read = [[
				local part, second = workspace.Fixed, workspace.Second
				return table.concat({ part.Position.Y, part.Orientation.Y, part:GetAttribute("Coins"), tostring(part:HasTag("Hot")),
					tostring(second.Ref.Value), second.New.Parent.Name, #workspace.First:GetChildren(), second.Humanoid.Health,
					tostring(workspace:FindFirstChild("Gem")), tostring(workspace:FindFirstChild("Crate")) }, " ")
			]]
			t.eq(sim:evalServer(read), "5 0 5 false nil Second 0 5000 Gem nil")
			t.eq(sim:getClient(1):eval(read), "5 0 5 false nil Second 0 5000 Gem nil")
			-- Close to 90 degrees, a rotation read back from the part is no longer the one written.
			sim:evalServer("workspace.Fixed.Orientation = Vector3.new(89.9999, 15, 45)")
			sim:step()
			local cf = "return table.concat({ workspace.Fixed.CFrame:GetComponents() }, ' ')"
			t.eq(sim:getClient(1):eval(cf), sim:evalServer(cf))
		end)
	end)
	t.test("Coverage: a character destroyed or replaced inside CharacterAdded", function()
		for _, case in {
			{ 'player:LoadCharacter()', "true true 1" },
			{ 'local m = Instance.new("Model") Instance.new("Humanoid", m) m.Name = "Morph" player.Character = m m.Parent = workspace', "Morph true 0" },
			{ 'char:Destroy()', "gone" },
		} do
			sandbox({ players = 0 }, function(sim)
				sim:evalServer((string.gsub([[
					shared.on = true
					local function watch(player)
						player.CharacterAdded:Connect(function(char)
							if not shared.on then return end
							shared.on = false
							CASE
						end)
					end
					game.Players.PlayerAdded:Connect(watch)
				]], "CASE", case[1])))
				local read = [[
					local player = game.Players:GetPlayers()[1]
					local char = player.Character
					if not char or not char.Parent then return "gone" end
					local bodies = 0
					for _, child in workspace:GetChildren() do if child.Name == player.Name then bodies += 1 end end
					return `{if char.Name == player.Name then "true" else char.Name} {char.Parent == workspace} {bodies}`
				]]
				sim:addPlayer()
				sim:advance(0.2, 30)
				t.eq(sim:evalServer(read), case[2], "first spawn: " .. case[1])
				sim:evalServer("shared.on = false game.Players:GetPlayers()[1]:LoadCharacter()")
				t.eq(sim:evalServer(read), "true true 1", "an ordinary respawn after: " .. case[1])
				sim:evalServer("shared.on = true pcall(function() game.Players:GetPlayers()[1]:LoadCharacter() end)")
				sim:advance(0.2, 30)
				t.eq(sim:evalServer(read), case[2], "respawn: " .. case[1])
				sim:assertNoErrors()
			end)
		end
	end)
	t.test("Coverage: what a late client sees belongs to the moment it was sent", function()
		sandbox({ players = 1, latencySeconds = 0.2 }, function(sim)
			sim:advance(0.5, 30)
			sim:evalServer([[
				local ref = Instance.new("ObjectValue")
				ref.Name, ref.Parent = "Ref", workspace
				local part = Instance.new("Part")
				part.Name, part.Anchored, part.Parent = "Named", true, workspace
				shared.made = Instance.new("Folder")
				shared.made.Name = "Made"
			]])
			sim:advance(0.5, 30)
			sim:getClient(1):eval([[
				shared.seen = {}
				workspace.Ref.Changed:Connect(function(value) table.insert(shared.seen, tostring(value)) end)
			]])
			sim:evalServer("workspace.Ref.Value = shared.made shared.made.Parent = workspace")
			sim:advance(0.1, 30)
			sim:evalServer("workspace.Ref.Value = nil")
			sim:advance(0.5, 30)
			t.eq(sim:getClient(1):eval("return table.concat(shared.seen, ' ')"), "Made nil")
			sim:evalServer([[
				local part = workspace.Named
				part:SetAttribute("Position", 5)
				part:SetAttribute("Rotation", 6)
				part:AddTag("Orientation")
			]])
			sim:advance(0.5, 30)
			t.eq(sim:getClient(1):eval([[
				local part = workspace.Named
				return `{part:GetAttribute("Position")} {part:GetAttribute("Rotation")} {part:GetAttribute("CFrame")} {part:HasTag("Orientation")}`
			]]), "5 6 nil true")
		end)
	end)
	t.test("Coverage: equipping a tool the server destroyed meanwhile leaves both sides with an empty hand", function()
		sandbox({ players = 1, latencySeconds = 0.2 }, function(sim)
			sim:advance(0.5, 30)
			sim:evalServer([[
				local player = game.Players:GetPlayers()[1]
				for _, name in { "A", "B" } do
					local tool = Instance.new("Tool")
					tool.Name, tool.RequiresHandle, tool.Parent = name, false, player.Backpack
				end
				player.Character.Humanoid:EquipTool(player.Backpack.A)
			]])
			sim:advance(0.5, 30)
			sim:getClient(1):eval("local me = game.Players.LocalPlayer me.Character.Humanoid:EquipTool(me.Backpack.B)")
			sim:evalServer("game.Players:GetPlayers()[1].Backpack.B:Destroy()")
			sim:advance(1, 30)
			local read = [[
				local me = game.Players:GetPlayers()[1]
				return `{me.Character:FindFirstChildOfClass("Tool")} {#me.Backpack:GetChildren()} {me.Backpack:FindFirstChild("A")}`
			]]
			t.eq(sim:evalServer(read), "nil 1 A")
			t.eq(sim:getClient(1):eval(read), "nil 1 A")
			sim:assertNoErrors()
		end)
	end)
	t.test("Coverage: a tag listener hears a tree enter or leave the game once", function()
		sandbox({ players = 0 }, function(sim)
			t.eq(sim:evalServer([[
				local tags, seen = game:GetService("CollectionService"), {}
				tags:GetInstanceAddedSignal("T"):Connect(function() table.insert(seen, "+") end)
				tags:GetInstanceRemovedSignal("T"):Connect(function() table.insert(seen, "-") end)
				local loose, part = Instance.new("Folder"), Instance.new("Part")
				part:AddTag("T")
				part.Parent = loose
				part.Parent = workspace
				part.Parent = game:GetService("ServerStorage")
				part.Parent = loose
				part.Parent = nil
				return table.concat(seen)
			]]), "+-")
		end)
	end)
	t.test("Coverage: a tool on the ground is picked up by the handle it has now", function()
		sandbox({ players = 1 }, function(sim)
			sim:advance(0.5, 30)
			sim:evalServer([[
				local tool, old = Instance.new("Tool"), Instance.new("Part")
				tool.Name, old.Name, old.Anchored, old.Position = "Found", "Handle", true, Vector3.new(500, 5, 0)
				old.Parent, tool.Parent = tool, workspace
				old:Destroy()
				local new = Instance.new("Part")
				new.Name, new.Anchored, new.Size = "Handle", true, Vector3.new(4, 4, 4)
				new.Position = game.Players:GetPlayers()[1].Character.HumanoidRootPart.Position
				new.Parent = tool
			]])
			sim:advance(0.5, 30)
			t.eq(sim:evalServer("return game.Players:GetPlayers()[1].Character:FindFirstChild('Found') ~= nil"), true)
		end)
	end)
	t.test("Coverage: calling the server while an object arrives waits until it is in place", function()
		for _, latency in { 0, 0.1 } do
			sandbox({ players = 1, latencySeconds = latency }, function(sim)
				sim:advance(0.5, 30)
				sim:evalServer([[
					local call = Instance.new("RemoteFunction")
					call.Name, call.Parent = "Call", game:GetService("ReplicatedStorage")
					call.OnServerInvoke = function(_, item)
						item:SetAttribute("Asked", true)
						item.Parent = workspace.Second
						local reply = Instance.new("Folder")
						reply.Name, reply.Parent = "Reply", item
						return reply
					end
					Instance.new("Folder", workspace).Name = "First"
					Instance.new("Folder", workspace).Name = "Second"
				]])
				sim:advance(0.5, 30)
				sim:getClient(1):eval([[
					workspace.First.ChildAdded:Connect(function(item)
						local reply = game:GetService("ReplicatedStorage").Call:InvokeServer(item)
						shared.got = `{reply:GetFullName()} {item:GetAttribute("Asked")}`
					end)
				]])
				sim:evalServer("local item = Instance.new('Folder') item.Name = 'Item' item.Parent = workspace.First")
				sim:advance(1, 30)
				t.eq(sim:getClient(1):eval("return shared.got"), "Workspace.Second.Item.Reply true", latency .. " s")
				t.eq(sim:getClient(1):eval("return #workspace.First:GetChildren()"), 0)
				t.eq(#sim.logs, 0, "no warnings")
			end)
		end
	end)
	t.test("Coverage: a call to a player who leaves fails, and a player's call finishes on the server", function()
		for _, latency in { 0, 0.1 } do
			for _, body in { "game:GetService('ReplicatedStorage').ChildAdded:Wait()", "task.wait(0.4)" } do
				sandbox({ players = 1, latencySeconds = latency }, function(sim)
					sim:evalServer([[
						for _, name in { "Down", "Up" } do
							local call = Instance.new("RemoteFunction")
							call.Name, call.Parent = name, game:GetService("ReplicatedStorage")
						end
						game:GetService("ReplicatedStorage").Up.OnServerInvoke = function() task.wait(0.4) shared.saved = true end
					]])
					sim:advance(0.5, 30)
					sim:getClient(1):eval("local s = game:GetService('ReplicatedStorage') s.Down.OnClientInvoke = function() " .. body .. " return 'late' end task.spawn(function() s.Up:InvokeServer() end)")
					sim:evalServer([[task.spawn(function()
						local ok, err = pcall(function() return game:GetService("ReplicatedStorage").Down:InvokeClient(game.Players:GetPlayers()[1]) end)
						shared.result = `{ok} {string.find(tostring(err), "disconnected") ~= nil}`
					end)]])
					sim:advance(0.25, 30)
					sim:removePlayer(1)
					sim:advance(1, 30)
					t.eq(sim:evalServer("return shared.result"), "false true", latency .. " s, " .. body)
					t.eq(sim:evalServer("return shared.saved"), true, "the server's callback finished")
					sim:assertNoErrors()
				end)
			end
		end
	end)
	t.test("Coverage: calls made early in a step carry what was made just before them", function()
		for _, latency in { 0, 0.03, 0.05, 0.08, 0.1 } do
			sandbox({ players = 1, latencySeconds = latency }, function(sim)
				sim:evalServer([[
					for _, name in { "Down", "Up" } do
						local call = Instance.new("RemoteFunction")
						call.Name, call.Parent = name, game:GetService("ReplicatedStorage")
					end
					game:GetService("ReplicatedStorage").Up.OnServerInvoke = function()
						local made = Instance.new("Folder")
						made.Name, made.Parent = "Up", workspace
						return made
					end
				]])
				sim:advance(0.5, 30)
				for _, event in { "PreAnimation", "PreSimulation", "Stepped", "Heartbeat" } do
					sim:getClient(1):eval([[
						local event = ...
						local s = game:GetService("ReplicatedStorage")
						s.Down.OnClientInvoke = function(item) return tostring(item) .. " " .. tostring(workspace:FindFirstChild("Down")) end
						shared.up = nil
						game:GetService("RunService")[event]:Once(function() shared.up = tostring(s.Up:InvokeServer()) end)
					]], event)
					sim:evalServer([[
						local event = ...
						shared.down = nil
						game:GetService("RunService")[event]:Once(function()
							local item = Instance.new("Folder")
							item.Name, item.Parent = "Down", workspace
							shared.down = game:GetService("ReplicatedStorage").Down:InvokeClient(game.Players:GetPlayers()[1], item)
							item:Destroy()
						end)
					]], event)
					sim:advance(0.5, 30)
					t.eq(sim:getClient(1):eval("return shared.up"), "Up", event .. " to the server at " .. latency)
					t.eq(sim:evalServer("return shared.down"), "Down Down", event .. " to the client at " .. latency)
				end
			end)
		end
	end)
	t.test("Coverage: a value written twice in a step does not arrive a frame before what was made in between", function()
		for _, case in { { 0, true }, { 0.03, true }, { 0.05, true }, { 0.1, true }, { 0, false }, { 0.03, false }, { 0.05, false }, { 0.08, false }, { 0.1, false } } do
			local latency, calls = case[1], case[2]
			sandbox({ players = 1, latencySeconds = latency }, function(sim)
				sim:evalServer([[
					local round, call = Instance.new("StringValue"), Instance.new("RemoteFunction")
					round.Name, round.Parent, call.Name, call.Parent = "Round", workspace, "Call", game:GetService("ReplicatedStorage")
				]])
				sim:advance(0.5, 30)
				sim:getClient(1):eval([[
					game:GetService("RunService").Heartbeat:Connect(function()
						if workspace.Round.Value == "Ready" and not shared.start then shared.start = workspace:GetAttribute("Start") or "missing" end
					end)
					game:GetService("ReplicatedStorage").Call.OnClientInvoke = function(item) return tostring(item) end
				]])
				sim:evalServer([[
					local calls = ...
					local run = game:GetService("RunService")
					run.PreSimulation:Once(function()
						workspace.Round.Value = "Loading"
						local item = Instance.new("Folder")
						item.Name, item.Parent = "Item", workspace
						shared.item = calls and game:GetService("ReplicatedStorage").Call:InvokeClient(game.Players:GetPlayers()[1], item)
					end)
					run.Heartbeat:Once(function()
						workspace:SetAttribute("Start", 42)
						workspace.Round.Value = "Ready"
					end)
				]], calls)
				sim:advance(0.5, 30)
				t.eq(sim:getClient(1):eval("return shared.start"), 42, latency .. " s")
				t.eq(sim:evalServer("return shared.item"), calls and "Item", latency .. " s")
			end)
		end
	end)
	t.test("Coverage: with latency a client never sees a later write without the earlier ones", function()
		for _, latency in { 0, 0.03, 0.05, 0.08, 0.1 } do
			local function check(setup, early, late, watch, expected)
				sandbox({ players = 1, latencySeconds = latency }, function(sim)
					sim:evalServer(setup)
					sim:advance(0.5, 30)
					sim:getClient(1):eval("shared.seen = {} local function add(text) table.insert(shared.seen, text) end " .. watch)
					sim:evalServer("local run, calls = game:GetService('RunService'), game:GetService('ReplicatedStorage') run.PreSimulation:Once(function() "
						.. early .. " end) run.Heartbeat:Once(function() " .. late .. " end)")
					sim:advance(0.6, 30)
					t.eq(sim:getClient(1):eval("return table.concat(shared.seen, ', ')"), expected, latency .. " s: " .. early)
				end)
			end
			local poll = "local function read() return %s end local last = read() game:GetService('RunService').Heartbeat:Connect(function() local text = read() if text ~= last then last = text add(text) end end)"
			check("", "local round = Instance.new('StringValue') round.Name, round.Value, round.Parent = 'Round', 'Loading', workspace",
				"workspace:SetAttribute('Start', 42) workspace.Round.Value = 'Ready'",
				string.format(poll, "workspace:FindFirstChild('Round') and workspace.Round.Value .. ' ' .. tostring(workspace:GetAttribute('Start')) or 'none'"), "Ready 42")
			check("", "workspace:SetAttribute('Round', 'Loading') workspace:SetAttribute('Left', 60) workspace:SetAttribute('Round', 'Ready')",
				"workspace:SetAttribute('Left', 59)",
				string.format(poll, "tostring(workspace:GetAttribute('Round')) .. ' ' .. tostring(workspace:GetAttribute('Left'))"), "Ready 59")
			check("local value = Instance.new('IntValue') value.Name, value.Parent = 'Away', workspace",
				"workspace.Away.Value = 1",
				"local value = workspace.Away workspace:SetAttribute('Start', 42) value.Parent = game:GetService('ServerStorage') value.Value = 2 value.Parent = workspace",
				string.format(poll, "tostring(workspace:FindFirstChild('Away') and workspace.Away.Value) .. ' ' .. tostring(workspace:GetAttribute('Start'))"), "2 42")
			check("local part = Instance.new('Part') part.Name, part.Anchored, part.Color, part.Parent = 'Paint', true, Color3.new(0, 1, 0), workspace",
				"workspace.Paint.Color = Color3.new(1, 0, 0)",
				"workspace:SetAttribute('Start', 42) workspace.Paint.BrickColor = BrickColor.new('Really blue')",
				string.format(poll, "workspace.Paint.BrickColor.Name .. ' ' .. tostring(workspace:GetAttribute('Start'))"), "Really blue 42")
			check([[
				local npc, root, human = Instance.new("Model"), Instance.new("Part"), Instance.new("Humanoid")
				npc.Name, root.Name, root.Anchored, root.Parent, human.Parent, npc.Parent = "Npc", "HumanoidRootPart", true, npc, npc, workspace
				local event, call = Instance.new("RemoteEvent"), Instance.new("RemoteFunction")
				event.Name, call.Name, event.Parent, call.Parent = "Notice", "Call", game:GetService("ReplicatedStorage"), game:GetService("ReplicatedStorage")
			]], [[workspace:SetAttribute("Round", 1) workspace.Npc.Humanoid.Health = 0
				local drop = Instance.new("Folder") drop.Name, drop.Parent = "Drop", workspace
				calls.Notice:FireAllClients(drop) calls.Call:InvokeClient(game.Players:GetPlayers()[1], drop)]], "workspace:SetAttribute('Round', 2)",
				[[local s = game:GetService("ReplicatedStorage") s.Notice.OnClientEvent:Connect(function(item) add("notice " .. tostring(item)) end)
				s.Call.OnClientInvoke = function(item) add("call " .. tostring(item)) end]], "notice Drop, call Drop")
		end
	end)
	t.test("Coverage: random writes, new objects and remotes never overtake each other", function()
		for _, seed in { 1, 2, 3, 4, 5, 6 } do
			sandbox({ players = 1, latencySeconds = ({ 0.03, 0.05, 0.08 })[seed % 3 + 1] }, function(sim)
				sim:evalServer([[
					local storage = game:GetService("ReplicatedStorage")
					local event, call = Instance.new("RemoteEvent"), Instance.new("RemoteFunction")
					event.Name, call.Name, event.Parent, call.Parent = "Event", "Call", storage, storage
				]])
				sim:advance(0.3, 30)
				sim:getClient(1):eval([[
					shared.bad, shared.checks = 0, 0
					shared.log = {}
					local storage = game:GetService("ReplicatedStorage")
					local function look(least)
						local seen, newest = {}, least or 0
						for _, holder in { workspace, table.unpack(workspace:GetChildren()) } do
							for key, value in holder:GetAttributes() do
								if string.sub(key, 1, 1) == "K" then
									seen[holder.Name .. key] = value
									if not least then newest = math.max(newest, value) end
								end
							end
						end
						table.insert(shared.log, { newest = newest, seen = seen })
					end
					game:GetService("RunService").Heartbeat:Connect(function() look() end)
					storage.Event.OnClientEvent:Connect(look)
					storage.Call.OnClientInvoke = function(count) look(count) return count end
				]])
				sim:evalServer([[
					local rng, run, count = Random.new((...)), game:GetService("RunService"), 0
					local storage, player = game:GetService("ReplicatedStorage"), game.Players:GetPlayers()[1]
					shared.writes = {}
					local holders = { workspace }
					local function act()
						for _ = 1, rng:NextInteger(0, 3) do
							local kind = rng:NextInteger(1, 10)
							if kind <= 6 then
								count += 1
								local holder, key = holders[rng:NextInteger(1, #holders)], "K" .. rng:NextInteger(1, 3)
								holder:SetAttribute(key, count)
								table.insert(shared.writes, { count, holder.Name .. key })
							elseif kind <= 8 and #holders < 12 then
								local made = Instance.new("Folder")
								made.Name, made.Parent = "New" .. #holders, workspace
								table.insert(holders, made)
							elseif kind == 9 then storage.Event:FireAllClients(count)
							else
								local sent = count
								task.spawn(function() storage.Call:InvokeClient(player, sent) end)
							end
						end
					end
					for _, name in { "PreAnimation", "PreSimulation", "Stepped", "Heartbeat" } do run[name]:Connect(act) end
					task.spawn(function() while true do task.wait() act() end end)
				]], seed)
				sim:advance(1.5, 30)
				local writes, checks = sim:evalServer("return shared.writes"), 0
				for _, entry in sim:getClient(1):eval("return shared.log") do
					local want = {}
					for _, write in writes do
						if write[1] <= entry.newest then want[write[2]] = write[1] end
					end
					for key, value in want do
						checks += 1
						t.ok((entry.seen[key] or 0) >= value, string.format("seed %d: %s is %s after write %d, expected %d", seed, key, tostring(entry.seen[key]), entry.newest, value))
					end
				end
				t.ok(checks > 500, "the client compared " .. checks .. " values")
			end)
		end
	end)
	t.test("Coverage: a call to a joining player takes its latency", function()
		sandbox({ players = 0, latencySeconds = 0.1 }, function(sim)
			sim:evalServer([[
				local call = Instance.new("RemoteFunction")
				call.Name, call.Parent = "Call", game:GetService("ReplicatedStorage")
				game.Players.PlayerAdded:Connect(function(player)
					local start = time()
					shared.result = call:InvokeClient(player)
					shared.took = time() - start
				end)
			]])
			sim:addPlayer()
			sim:getClient(1):eval("task.delay(0.05, function() shared.ready = true end) game:GetService('ReplicatedStorage').Call.OnClientInvoke = function() return shared.ready == true end")
			sim:advance(1, 30)
			t.eq(sim:evalServer("return shared.result"), true)
			t.ok(sim:evalServer("return shared.took") >= 0.2, "both ways take the latency")
		end)
	end)
	t.test("Coverage: with deferred signals and latency a call still comes after the remotes before it", function()
		for _, latency in { 0.05, 0.1 } do
			sandbox({ players = 1, latencySeconds = latency, signalBehavior = "Deferred" }, function(sim)
				sim:evalServer([[
					local storage = game:GetService("ReplicatedStorage")
					for name, class in { Event = "RemoteEvent", Down = "RemoteFunction", Up = "RemoteFunction" } do
						local remote = Instance.new(class)
						remote.Name, remote.Parent = name, storage
					end
					storage.Up.OnServerInvoke = function() storage.Event:FireAllClients("up") return true end
				]])
				sim:advance(0.5, 30)
				sim:getClient(1):eval([[
					local storage = game:GetService("ReplicatedStorage")
					storage.Event.OnClientEvent:Connect(function(text) shared.last = text end)
					storage.Down.OnClientInvoke = function() return shared.last end
				]])
				sim:evalServer("task.spawn(function() local s = game:GetService('ReplicatedStorage') s.Event:FireAllClients('down') shared.got = s.Down:InvokeClient(game.Players:GetPlayers()[1]) end)")
				sim:advance(0.5, 30)
				t.eq(sim:evalServer("return shared.got"), "down")
				sim:getClient(1):eval("task.spawn(function() game:GetService('ReplicatedStorage').Up:InvokeServer() shared.got = shared.last end)")
				sim:advance(0.5, 30)
				t.eq(sim:getClient(1):eval("return shared.got"), "up")
			end)
		end
	end)
	t.test("Coverage: a call carries the objects it was given, whatever happens to them next", function()
		for _, behavior in { "Immediate", "Deferred" } do
			sandbox({ players = 1, latencySeconds = 0.1, signalBehavior = behavior }, function(sim)
				sim:evalServer([[
					local storage = game:GetService("ReplicatedStorage")
					for _, name in { "Down", "Up" } do
						local call = Instance.new("RemoteFunction")
						call.Name, call.Parent = name, storage
					end
					for _, name in { "Old", "Item" } do
						local folder = Instance.new("Folder")
						folder.Name, folder.Parent = name, workspace
					end
					storage.Up.OnServerInvoke = function()
						local old, new = workspace.Old, Instance.new("Folder")
						new.Name = "New"
						task.defer(function() old:Destroy() new.Parent = workspace end)
						return old, new
					end
				]])
				sim:advance(0.5, 30)
				sim:getClient(1):eval([[
					local storage = game:GetService("ReplicatedStorage")
					storage.Down.OnClientInvoke = function(item) return typeof(item) end
					task.spawn(function() local old, new = storage.Up:InvokeServer() shared.got = typeof(old) .. " " .. typeof(new) end)
				]])
				sim:evalServer("task.spawn(function() shared.got = game:GetService('ReplicatedStorage').Down:InvokeClient(game.Players:GetPlayers()[1], workspace.Item) end) workspace.Item:Destroy()")
				sim:advance(0.6, 30)
				t.eq(sim:getClient(1):eval("return shared.got"), "Instance nil", behavior)
				t.eq(sim:evalServer("return shared.got"), "Instance", behavior)
			end)
		end
	end)
	local function collectUntil(done)
		for _ = 1, 100 do
			if done() then return end
			for _ = 1, 100 do
				local junk = table.create(20000, 0)
				junk[1] = 1
			end
		end
	end
	t.test("Coverage: a player who leaves takes calls that never return along", function()
		sandbox({ players = 0 }, function(sim)
			sim:evalServer("local call = Instance.new('RemoteFunction') call.Name, call.Parent = 'Hang', game:GetService('ReplicatedStorage') call.OnServerInvoke = function() coroutine.yield() end")
			for _ = 1, 12 do
				sim:addPlayer()
				sim:getClient(1):eval("task.spawn(function() game:GetService('ReplicatedStorage').Hang:InvokeServer() end)")
				sim:advance(0.1, 30)
				sim:removePlayer(1)
			end
			local function count()
				local kept = 0
				for _ in sim.replication.parked do kept += 1 end
				return kept
			end
			collectUntil(function() return count() < 8 end)
			t.ok(count() < 8, count() .. " of 12 calls are still held")
		end)
	end)
	t.test("Coverage: a server callback that fails after the player left is reported once", function()
		for _, leave in { true, false } do
			sandbox({ players = 1 }, function(sim)
				sim:evalServer([[
					local call = Instance.new("RemoteFunction")
					call.Name, call.Parent = "Save", game:GetService("ReplicatedStorage")
					call.OnServerInvoke = function() task.wait(0.3) error("save failed") end
				]])
				sim:advance(0.2, 30)
				sim:getClient(1):eval("shared.call = task.spawn(function() game:GetService('ReplicatedStorage').Save:InvokeServer() end)")
				sim:advance(0.1, 30)
				if leave then sim:removePlayer(1) else sim:getClient(1):eval("task.cancel(shared.call)") end
				sim:advance(0.5, 30)
				t.eq(#sim.errors, 1)
				t.ok(string.find(sim.errors[1].message, "save failed", 1, true), sim.errors[1].message)
			end)
		end
	end)
	t.test("Coverage: a client callback is that script's code", function()
		withProject({
			["default.project.json"] = [[{"name": "Camera", "tree": {"$className": "DataModel",
				"StarterPlayer": {"StarterPlayerScripts": {"Client": {"$path": "client.client.luau"}}},
				"ReplicatedStorage": {"Look": {"$className": "RemoteFunction"}}}}]],
			["client.client.luau"] = "game:GetService('ReplicatedStorage'):WaitForChild('Look').OnClientInvoke = function() workspace.CurrentCamera.CFrame = CFrame.new(0, 500, 0) return true end",
		}, function(root)
			local sim = SimWorld.boot(root, { players = 1, seed = 1, epoch = 1700000000 })
			sim:advance(0.5, 30)
			t.eq(sim:evalServer("return game:GetService('ReplicatedStorage').Look:InvokeClient(game.Players:GetPlayers()[1])"), true)
			sim:advance(0.5, 30)
			t.ok(sim:getClient(1):eval("return workspace.CurrentCamera.CFrame.Y") < 100, "the camera went back to the character")
			sim:destroy()
		end)
	end)
	t.test("Coverage: a player who leaves between Died and the respawn it asked for", function()
		sandbox({ players = 1 }, function(sim)
			sim:advance(0.2, 30)
			sim:evalServer("local p = game.Players:GetPlayers()[1] p.Character.Humanoid.Died:Connect(function() p:LoadCharacter() end) p.Character.Humanoid.Health = 0")
			sim:step(1 / 30)
			sim:removePlayer(1)
			sim:advance(0.5, 30)
			sim:assertNoErrors()
		end)
	end)
	t.test("Coverage: what the server destroys goes even when the client destroyed the folder it was in", function()
		sandbox({ players = 1 }, function(sim)
			sim:evalServer("local f = Instance.new('Folder') f.Name = 'F' local p = Instance.new('Part') p.Name, p.Anchored, p.Parent = 'P', true, f f.Parent = workspace")
			sim:advance(0.2, 30)
			sim:getClient(1):eval("local f = workspace.F f.P.Parent = workspace f:Destroy()")
			t.eq(sim:getClient(1):eval("return tostring(workspace:FindFirstChild('P'))"), "P")
			sim:evalServer("workspace.F:Destroy()")
			sim:advance(0.2, 30)
			t.eq(sim:getClient(1):eval("return tostring(workspace:FindFirstChild('P'))"), "nil")
		end)
	end)
	t.test("Coverage: deferred signals see the same deaths", function()
		sandbox({ players = 1, signalBehavior = "Deferred" }, function(sim)
			sim:evalServer([[
				local m, p, h = Instance.new("Model"), Instance.new("Part"), Instance.new("Humanoid")
				m.Name, p.Name, p.Anchored, p.Parent, h.Parent, m.Parent = "N", "HumanoidRootPart", true, m, m, workspace
				h.Died:Connect(function() m:Destroy() end)
			]])
			sim:advance(0.2, 30)
			sim:getClient(1):eval("shared.died = 0 workspace.N.Humanoid.Died:Connect(function() shared.died += 1 end)")
			sim:evalServer("workspace.N.Humanoid.Health = 0")
			sim:advance(0.3, 30)
			t.eq(sim:getClient(1):eval("return shared.died"), 0)
			t.eq(sim:getClient(1):eval("return tostring(workspace:FindFirstChild('N'))"), "nil")
		end)
	end)
	t.test("Coverage: an object destroyed soon after still arrives complete on a late client", function()
		sandbox({ players = 1, latencySeconds = 0.2 }, function(sim)
			sim:advance(0.5, 30)
			sim:getClient(1):eval([[
				shared.seen = {}
				workspace.ChildAdded:Connect(function(model)
					task.defer(function() table.insert(shared.seen, `{model.Name} {model:IsA("Model") and model.PrimaryPart}`) end)
				end)
				game.Players.LocalPlayer.CharacterAdded:Connect(function() table.insert(shared.seen, "CharacterAdded") end)
			]])
			sim:evalServer([[
				local model, root = Instance.new("Model"), Instance.new("Part")
				model.Name, root.Name, root.Anchored, root.Parent, model.PrimaryPart, model.Parent = "Brief", "Root", true, model, root, workspace
				task.delay(0.08, function() model:Destroy() end)
			]])
			sim:advance(0.5, 30)
			sim:evalServer("local p = game.Players:GetPlayers()[1] p:LoadCharacter() task.delay(0.08, function() p:LoadCharacter() end)")
			sim:advance(1, 30)
			local seen = sim:getClient(1):eval("return table.concat(shared.seen, ', ')")
			t.ok(string.find(seen, "Brief Root", 1, true), seen)
			t.eq(select(2, string.gsub(seen, "CharacterAdded", "")), 2, seen)
			t.eq(sim:getClient(1):eval("return game.Players.LocalPlayer.Character.Parent == workspace"), true)
		end)
	end)
	t.test("Coverage: a reference that waits is forgotten when its holder leaves", function()
		sandbox({ players = 1 }, function(sim)
			sim:evalServer([[
				local ref, target = Instance.new("ObjectValue"), Instance.new("Folder")
				ref.Name, target.Name, ref.Value, ref.Parent = "Ref", "Target", target, workspace
				shared.ref, shared.target = ref, target
			]])
			sim:advance(0.2, 30)
			sim:getClient(1):eval("shared.ref = workspace.Ref")
			sim:evalServer("shared.ref.Parent = nil shared.ref.Value = nil")
			sim:advance(0.2, 30)
			sim:evalServer("shared.target.Parent = workspace")
			sim:advance(0.2, 30)
			t.eq(sim:getClient(1):eval("return tostring(shared.ref.Value)"), "nil")
		end)
	end)
	t.test("Coverage: a client keeps nothing for objects the server dropped without destroying", function()
		sandbox({ players = 1 }, function(sim)
			sim:advance(0.2, 30)
			local client = sim:getClient(1)
			local function count()
				local kept = 0
				for _ in client.serverToClient do kept += 1 end
				return kept
			end
			local before = count()
			for _ = 1, 20 do
				sim:evalServer("for i = 1, 100 do local f = Instance.new('Folder', workspace) task.delay(0.05, function() f.Parent = nil end) end")
				sim:advance(0.2, 30)
			end
			collectUntil(function() return count() < before + 1500 end)
			t.ok(count() < before + 1500, `{count() - before} of 2000 dropped objects are still held`)
		end)
	end)
	t.test("Coverage: random server changes leave every client with the server's tree and no leftovers", function()
		local largest = 0
		for _, seed in { 1, 2, 3, 4, 5, 6, 28, 35, 159, 314, 463, 906 } do
			sandbox({ players = 2, latencySeconds = if seed % 2 == 0 then 0.1 else 0 }, function(sim)
				sim:advance(0.3, 30)
				sim:evalServer([[
					local seed = ...
					local rng = Random.new(seed)
					local storage = game:GetService("ServerStorage")
					local root = Instance.new("Folder")
					root.Name, root.Parent = "Root", workspace
					local all, count = { root }, 0
					local function pick() return all[rng:NextInteger(1, #all)] end
					local function act()
						local kind, item = rng:NextInteger(1, 24), pick()
						if kind <= 7 then
							count += 1
							local made = Instance.new(if kind <= 2 then "ObjectValue" else "Folder")
							made.Name = "n" .. count
							table.insert(all, made)
							if kind == 3 then Instance.new("Folder", made).Name = "in" .. count end
							made.Parent = item
						elseif item == root then return
						elseif kind <= 14 then
							local home = if kind <= 9 then root else pick()
							if home ~= item and not home:IsDescendantOf(item) then item.Parent = home end
						elseif kind <= 16 then item.Parent = if rng:NextInteger(1, 2) == 1 then storage else nil
						elseif kind <= 18 then item:SetAttribute("V", rng:NextInteger(1, 3))
						elseif kind <= 20 then if item:HasTag("T") then item:RemoveTag("T") else item:AddTag("T") end
						elseif kind <= 23 then if item:IsA("ObjectValue") then item.Value = pick() end
						else
							item:Destroy()
							for i = #all, 1, -1 do
								if not pcall(function() all[i].Parent = all[i].Parent or storage end) then table.remove(all, i) end
							end
						end
					end
					local busy = false
					local function react()
						if busy or rng:NextInteger(1, 3) > 1 then return end
						busy = true
						pcall(act)
						busy = false
					end
					root.DescendantAdded:Connect(react)
					if seed % 3 == 0 then root.DescendantRemoving:Connect(react) end
					if seed % 3 == 1 then root.ChildRemoved:Connect(react) end
					task.spawn(function()
						for _ = 1, 25 do
							for _ = 1, 6 do
								local ok, err = pcall(act)
								if not ok and not tostring(err):find("cyclic") and not tostring(err):find("locked") then error(err) end
							end
							task.wait()
						end
						for _, item in all do
							if item ~= root and not item:IsDescendantOf(workspace) then item:Destroy() end
						end
					end)
				]], seed)
				sim:advance(2, 30)
				local dump = [[
					local show
					show = function(item)
						local kids = {}
						for _, child in item:GetChildren() do table.insert(kids, show(child)) end
						table.sort(kids)
						local value = item:IsA("ObjectValue") and item.Value
						return item.Name .. tostring(item:GetAttribute("V")) .. tostring(item:HasTag("T")) .. (if value and value:IsDescendantOf(workspace) then value.Name else "") .. "(" .. table.concat(kids, " ") .. ")"
					end
					return show(workspace.Root)
				]]
				local want = sim:evalServer(dump)
				sim:assertNoErrors()
				largest = math.max(largest, #want)
				for _, client in sim:getClients() do
					t.eq(client:eval(dump), want, "seed " .. seed)
					for original in client.serverToClient do t.ok(not original.__destroyed, "a destroyed object is let go, seed " .. seed) end
				end
			end)
		end
		t.ok(largest > 500, "the trees were too small to prove anything")
	end)
	t.test("Coverage: a server move wins over where a client put things, even one inside the other", function()
		sandbox({ players = 1 }, function(sim)
			sim:advance(0.2, 30)
			sim:evalServer([[ for _, name in { "Box", "Lid" } do Instance.new("Folder", workspace).Name = name end ]])
			sim:step()
			local client = sim:getClient(1)
			client:eval("workspace.Box.Parent = workspace.Lid")
			sim:evalServer("workspace.Lid.Parent = workspace.Box")
			sim:step()
			sim:assertNoErrors()
			t.eq(client:eval("return tostring(workspace:FindFirstChild('Lid')) .. tostring(workspace:FindFirstChild('Box'))"), "nilnil")
			sim:evalServer("workspace.Box.Lid.Parent = workspace")
			sim:step()
			t.eq(client:eval("return workspace.Lid.Parent.Name"), "Workspace")
		end)
	end)
	t.test("Coverage: clicking and tapping the world uses the equipped tool, and scripts inside it run", function()
		sandbox({ players = 1 }, function(sim)
			sim:advance(0.3, 30)
			sim:evalServer([[
				_G.uses, _G.ran = {}, 0
				local tool = Instance.new("Tool")
				tool.Name, tool.RequiresHandle = "Wand", false
				tool.Activated:Connect(function() table.insert(_G.uses, "on") end)
				tool.Deactivated:Connect(function() table.insert(_G.uses, "off") end)
				local code = Instance.new("Script")
				code.Source = "_G.ran += 1"
				code.Parent = tool
				tool.Parent = game.Players:GetPlayers()[1].Backpack
			]])
			sim:advance(0.2, 30)
			local client = sim:getClient(1)
			client:clickScreen(640, 300)
			sim:advance(0.2, 30)
			t.eq(sim:evalServer("return #_G.uses .. ' ' .. _G.ran"), "0 1", "nothing in hand yet, but its script runs in the Backpack")
			client:eval("local me = game.Players.LocalPlayer me.Character.Humanoid:EquipTool(me.Backpack.Wand)")
			sim:advance(0.2, 30)
			client:clickScreen(640, 300)
			client:tapScreen(640, 300)
			sim:advance(0.2, 30)
			t.eq(sim:evalServer("return table.concat(_G.uses, ' ') .. ' ' .. _G.ran"), "on off on off 1")
			sim:assertNoErrors()
		end)
	end)
	t.test("Coverage: reading the size of UI outside the screen does not redo the layout", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			sim:advance(0.2, 30)
			client:eval([[
				local gui = Instance.new("ScreenGui", game.Players.LocalPlayer.PlayerGui)
				local shown = Instance.new("Frame", gui)
				shown.Name, shown.Size = "Shown", UDim2.fromOffset(120, 40)
				local board = Instance.new("BillboardGui", workspace)
				board.Size = UDim2.fromOffset(50, 50)
				Instance.new("Frame", board).Size = UDim2.fromScale(1, 1)
				_G.shown, _G.frame = shown, board.Frame
				local _ = shown.AbsoluteSize
			]])
			local layout, passes = client.layout, 0
			local original = layout.invalidate
			layout.invalidate = function(...)
				passes += 1
				return original(...)
			end
			client:eval("for _ = 1, 20 do local _ = _G.frame.AbsoluteSize end")
			t.eq(passes, 0)
			t.eq(client:eval("return _G.shown.AbsoluteSize.X"), 120)
		end)
	end)
	t.test("Coverage: enabling a script starts a fresh run and disabling it stops its threads and handlers", function()
		withProject({
			["default.project.json"] = ROJO_PROJECT,
			["src/shared/Local.client.luau"] = "",
			["src/server/Late.server.luau"] = [[
				_G.runs = (_G.runs or 0) + 1
				workspace.Beacon:GetAttributeChangedSignal("Ping"):Connect(function() _G.pings = (_G.pings or 0) + 1 end)
				task.spawn(function() while true do task.wait() _G.ticks = (_G.ticks or 0) + 1 end end)
				workspace:WaitForChild("Never")
			]],
			["src/server/Late.meta.json"] = [[{"properties":{"Disabled":true}}]],
		}, function(root)
			local sim = SimWorld.boot(root, { players = 0 })
			local ok, err = pcall(function()
				local g = sim.server.globals
				sim:stepFrames(3)
				t.eq(g.runs, nil)
				sim:evalServer("game.ServerScriptService.Late.Disabled = false")
				sim:stepFrames(5)
				t.eq(g.runs, 1)
				t.ok(g.ticks >= 3)
				sim:evalServer("game.ServerScriptService.Late.Enabled = false workspace.Beacon:SetAttribute('Ping', 1)")
				local ticks = g.ticks
				sim:stepFrames(5)
				t.eq({ g.ticks, g.pings or 0, #sim:getHangingWaits() }, { ticks, 0, 0 })
				sim:evalServer("game.ServerScriptService.Late.Enabled = true")
				sim:stepFrames(2)
				sim:evalServer("workspace.Beacon:SetAttribute('Ping', 2)")
				t.eq({ g.runs, g.pings }, { 2, 1 })
				ticks = g.ticks
				sim:stepFrames(4)
				t.eq(g.ticks, ticks + 4, "only the new run's loop is alive")
				sim:assertNoErrors()
			end)
			sim:destroy()
			if not ok then error(err, 0) end
		end)
	end)

	t.test("Fidelity: context actions sink by default and the newest binding wins a priority tie", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			run(sim, [[
				_G.log = {}
				local cas = game:GetService("ContextActionService")
				cas:BindAction("Old", function() table.insert(_G.log, "old") end, false, Enum.KeyCode.F)
				cas:BindAction("Sink", function() table.insert(_G.log, "sink") end, false, Enum.KeyCode.F)
				cas:BindAction("Pass", function() table.insert(_G.log, "pass") return Enum.ContextActionResult.Pass end, false, Enum.KeyCode.F)
			]], 1, client)
			client:keyDown("F")
			t.eq(client.globals.log, { "pass", "sink" })
		end)
	end)

	t.test("auditVfx enforces maxFrameInstances and the 31 warn / 255 cap Highlight budget", function()
		local function audit(highlights, maxFrameInstances)
			local ctx, ws = makeEnv()
			for _ = 1, highlights do
				Instance.new("Highlight", ctx).Parent = ws
			end
			local world = {
				workspace = ws,
				getProfile = function()
					return { maxFrameInstances = maxFrameInstances }
				end,
			}
			return SceneAudits.auditVfx(world)
		end
		t.eq(#audit(31, 250).issues, 0)
		local warned = audit(32, 0)
		t.eq(warned.ok, true)
		t.eq(warned.issues[1].kind, "highlight_budget")
		t.eq(warned.issues[1].severity, "warning")
		local failed = audit(256, 251)
		t.eq(failed.ok, false)
		t.ok(kindSet(failed).highlight_cap and kindSet(failed).frame_instances)
	end)

	t.test("GeomAudit: coplanar z-fighting, glass rules, duplicates, occlusion, SAT/MTV, cylinder/ball, meshes and parked budget", function()
		local fight = GeomAudit.audit({
			{ name = "A", x = 0, y = 0, z = 0, w = 4, h = 4, d = 4, color = "#FF0000" },
			{ name = "B", x = 1, y = 0, z = 0, w = 4, h = 2, d = 4, color = "#00FF00" },
		}, { mode = "world", gap = 0.04, detectUntaggedClips = false })
		t.eq(fight.ok, false)
		t.eq(fight.counts.z_fight_coplanar, 1)

		local sameLook = GeomAudit.audit({
			{ name = "A", x = 0, y = 0, z = 0, w = 4, h = 4, d = 4, color = "#FF0000" },
			{ name = "B", x = 1, y = 0, z = 0, w = 4, h = 2, d = 4, color = "#FF0000" },
		}, { mode = "world", gap = 0.04, detectUntaggedClips = false })
		t.eq(sameLook.ok, true)
		t.eq(sameLook.warnings, 1)

		local flush = GeomAudit.audit({
			{ name = "L", x = 0, y = 0, z = 0, w = 2, h = 2, d = 2, color = "#FF0000" },
			{ name = "R", x = 2, y = 0, z = 0, w = 2, h = 1.8, d = 1.8, color = "#00FF00" },
		}, { mode = "world", gap = 0.04 })
		t.eq(flush.ok, true)
		t.eq(flush.counts.z_fight_coplanar, 0)

		local glassOnFloor = GeomAudit.audit({
			{ name = "Floor", x = 0, y = 0, z = 0, w = 10, h = 1, d = 10, color = "#444444" },
			{ name = "Win", x = 0, y = 2.5, z = 0, w = 4, h = 4, d = 0.4, alpha = 0.5, material = "Glass", color = "#88EEFF" },
		}, { mode = "world", gap = 0.04 })
		t.eq(glassOnFloor.counts.z_fight_transparent, 0)

		local glassPair = GeomAudit.audit({
			{ name = "P1", component = "A", x = 0, y = 0, z = 0, w = 2, h = 2, d = 2, alpha = 0.5, material = "Glass", color = "#88EEFF" },
			{ name = "P2", component = "B", x = 2, y = 0, z = 0, w = 2, h = 1.6, d = 1.6, alpha = 0.5, material = "Glass", color = "#88EEFF" },
		}, { mode = "world", gap = 0.04 })
		t.eq(glassPair.ok, false)
		t.eq(glassPair.counts.z_fight_transparent, 1)

		local wedges = GeomAudit.audit({
			{ name = "W1", shape = "wedge", x = 0, y = 0, z = 0, w = 4, h = 4, d = 4, yaw = 0, color = "#AA4444" },
			{ name = "W2", shape = "wedge", x = 0, y = 0, z = 0, w = 4, h = 4, d = 4, yaw = 180, roll = 180, color = "#44AA44" },
		}, { mode = "world", detectUntaggedClips = false })
		t.eq(wedges.counts.duplicate_part, 0)

		local partialOcc = GeomAudit.audit({
			{ name = "Floor", x = 0, y = 0, z = 0, w = 20, h = 2, d = 20, color = "#444444" },
			{ name = "Inlay", x = 0, y = 0, z = 0, w = 8, h = 2, d = 8, color = "#DD2222" },
			{ name = "Post", x = 0, y = 1.5, z = 0, w = 0.4, h = 1.1, d = 0.4, color = "#2222DD" },
		}, { mode = "world", gap = 0.03, detectUntaggedClips = false })
		t.eq(partialOcc.ok, false)
		t.ok(partialOcc.counts.z_fight_coplanar >= 1)
		t.eq(partialOcc.counts.buried_dead, 0)

		local egg = { name = "Egg", component = "Egg", x = 0, y = 5, z = 0, w = 4, h = 6, d = 4, color = "#FFFFFF" }
		local coin = { name = "Coin", component = "Coin", x = 1.5, y = 5, z = 0, w = 2, h = 4, d = 0.6, yaw = -14, color = "#FFC414" }
		local clipRep = GeomAudit.audit({ egg, coin }, { mode = "viewport" })
		t.eq(clipRep.counts.component_clip, 1)
		local mtv = clipRep.findings[1].mtv
		coin.x += mtv[1] * 1.02
		coin.y += mtv[2] * 1.02
		coin.z += mtv[3] * 1.02
		t.eq(GeomAudit.audit({ egg, coin }, { mode = "viewport" }).counts.component_clip, 0)

		local cylClean = GeomAudit.audit({
			{ name = "Floor", component = "Floor", x = 0, y = -0.5, z = 0, w = 20, h = 1, d = 20, color = "#444444" },
			{ name = "Barrel", component = "Barrel", shape = "cylinder", x = 0, y = 4.0, z = 0, w = 6, h = 8, d = 8, pitch = 22.5, color = "#885522" },
		}, { mode = "world" })
		t.eq(cylClean.counts.component_clip, 0)

		local ballCyl = GeomAudit.audit({
			{ name = "Cyl", component = "C", shape = "cylinder", x = 0, y = 0, z = 0, w = 4, h = 4, d = 4, color = "#AA4444" },
			{ name = "Ball", component = "B", shape = "ball", x = 0, y = 3.0, z = 3.0, w = 4, h = 4, d = 4, color = "#44AA44" },
		}, { mode = "world" })
		t.eq(ballCyl.counts.component_clip, 0)

		local camCf = CFrame.new(0, 0, 0)
		local offFrustum = GeomAudit.audit({
			{ name = "Off", x = 2.0, y = 0, z = -0.15, w = 0.2, h = 2, d = 0.1, color = "#FFFFFF" },
		}, { mode = "viewport", cameraCf = camCf, nearPlaneZ = 0.1, cameraFov = 70 })
		t.eq(offFrustum.counts.viewport_precision, 0)
		local inView = GeomAudit.audit({
			{ name = "Near", x = 0.08, y = 0, z = -0.15, w = 0.2, h = 2, d = 0.1, color = "#FFFFFF" },
		}, { mode = "viewport", cameraCf = camCf, nearPlaneZ = 0.1, cameraFov = 70 })
		t.eq(inView.ok, false)
		t.ok(inView.counts.viewport_precision >= 1)

		local barSweep = GeomAudit.auditTurntable(
			{ { name = "ThinBar", x = 0, y = 2, z = 0, w = 8.0, h = 0.5, d = 0.2 } },
			{ { name = "Post", x = 3.8, y = 2, z = 0.5, w = 0.25, h = 0.5, d = 0.25 } }
		)
		t.eq(barSweep.ok, false)
		t.eq(barSweep.findings[1].kind, "turntable_clip")

		local ctx, ws = makeEnv()
		for k = 1, 5 do
			local parked = Instance.new("Part", ctx)
			parked.Name, parked.Size, parked.CFrame, parked.Parent = "Pool_" .. k, Vector3.new(2, 2, 2), CFrame.new(0, -2000, 0), ws
		end
		local smPart = Instance.new("Part", ctx)
		smPart.Name, smPart.Size, smPart.CFrame, smPart.Parent = "SpecialCyl", Vector3.new(1, 2, 1), CFrame.new(10, 2, 0), ws
		local sm = Instance.new("SpecialMesh", ctx)
		sm.MeshType, sm.Scale, sm.Offset, sm.Parent = Enum.MeshType.Cylinder, Vector3.new(2, 3, 2), Vector3.new(0, 1, 0), smPart
		local cmPart = Instance.new("Part", ctx)
		cmPart.Name, cmPart.Size, cmPart.CFrame, cmPart.Parent = "UprightCyl", Vector3.new(1, 2, 1), CFrame.new(20, 2, 0), ws
		local cm = Instance.new("CylinderMesh", ctx)
		cm.Scale, cm.Offset, cm.Parent = Vector3.new(2, 3, 2), Vector3.new(0, 1, 0), cmPart
		local extraA = Instance.new("Part", ctx)
		extraA.Name, extraA.CFrame, extraA.Parent = "ExtraA", CFrame.new(30, 2, 0), ws
		local extraB = Instance.new("Part", ctx)
		extraB.Name, extraB.CFrame, extraB.Parent = "ExtraB", CFrame.new(40, 2, 0), ws

		local solids, stats = GeomAudit.fromInstances(ws, { mode = "world", maxParts = 3 })
		t.eq(stats.skippedParked, 5)
		t.eq(#solids, 3)
		t.eq(stats.skippedBudget, 1)
		t.eq(stats.truncated, true)
		t.eq(solids[1].shape, "cylinder")
		t.near(solids[1].w, 2)
		t.near(solids[1].h, 6)
		t.near(solids[1].y, 3)
		t.eq(solids[1].nonUniform, true)
		t.eq(solids[2].shape, "cylinder")
		t.near(solids[2].w, 6)
		t.near(solids[2].h, 2)
		t.near(solids[2].y, 3)
		t.eq(stats.unsupported, 1)
	end)

	t.test("SceneAudits.hasBoxFaces rejects MeshPart/PartOperation/CylinderMesh and auditMap catches small inlays without false MeshPart hits", function()
		local ctx, ws, physics = makeEnv()
		local floor = part(ctx, ws, "Floor", Vector3.new(0, -1, 0), Vector3.new(100, 2, 100))
		local _ = floor
		local mp1 = Instance.new("MeshPart", ctx)
		mp1.Anchored, mp1.Size, mp1.Position, mp1.Parent = true, Vector3.new(4, 4, 4), Vector3.new(0, 2, 0), ws
		local mp2 = Instance.new("MeshPart", ctx)
		mp2.Anchored, mp2.Size, mp2.Position, mp2.Parent = true, Vector3.new(4, 4, 4), Vector3.new(1, 2, 0), ws
		local u1 = Instance.new("UnionOperation", ctx)
		u1.Anchored, u1.Size, u1.Position, u1.Parent = true, Vector3.new(4, 4, 4), Vector3.new(15, 2, 0), ws
		local u2 = Instance.new("UnionOperation", ctx)
		u2.Anchored, u2.Size, u2.Position, u2.Parent = true, Vector3.new(4, 4, 4), Vector3.new(16, 2, 0), ws
		local cylMeshPart = part(ctx, ws, "CylM", Vector3.new(30, 2, 0), Vector3.new(2, 4, 2))
		Instance.new("CylinderMesh", ctx).Parent = cylMeshPart
		local blockMeshPart = part(ctx, ws, "BlkM", Vector3.new(35, 2, 0), Vector3.new(2, 4, 2))
		Instance.new("BlockMesh", ctx).Parent = blockMeshPart

		t.eq(SceneAudits.hasBoxFaces(mp1), false)
		t.eq(SceneAudits.hasBoxFaces(u1), false)
		t.eq(SceneAudits.hasBoxFaces(cylMeshPart), false)
		t.eq(SceneAudits.hasBoxFaces(blockMeshPart), true)

		local clean = SceneAudits.auditMap(ws, physics)
		t.eq(kindSet(clean).z_fighting, nil)
		t.ok((clean.metrics.unsupportedGeometry or 0) >= 4)

		local inlay = part(ctx, ws, "TrimStrip", Vector3.new(-20, -0.5, 0), Vector3.new(1, 1, 1))
		inlay.Color = Color3.fromRGB(255, 40, 40)
		local withInlay = SceneAudits.auditMap(ws, physics)
		t.eq(kindSet(withInlay).z_fighting, 1)
	end)

	t.test("SimWorld:auditGeometry covers Server/Client/PlayerGui/Workspace ViewportFrames without truncation and runs responsively", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			run(sim, [[
				local a = Instance.new("Part")
				a.Name, a.Anchored, a.Size, a.CFrame, a.Color = "FloorA", true, Vector3.new(8, 2, 8), CFrame.new(0, 1, 0), Color3.fromRGB(220, 40, 40)
				a.Parent = workspace
				local b = Instance.new("Part")
				b.Name, b.Anchored, b.Size, b.CFrame, b.Color = "InlayB", true, Vector3.new(2, 2, 2), CFrame.new(0, 1, 0), Color3.fromRGB(40, 220, 40)
				b.Parent = workspace
				local parked = Instance.new("Part")
				parked.Name, parked.Anchored, parked.Size, parked.CFrame = "PoolPart", true, Vector3.new(2, 2, 2), CFrame.new(0, -1500, 0)
				parked.Parent = workspace
				local board = Instance.new("Part")
				board.Name, board.Anchored, board.Size, board.CFrame = "Board", true, Vector3.new(6, 4, 1), CFrame.new(20, 3, 0)
				board.Parent = workspace
				local sg = Instance.new("SurfaceGui")
				sg.Parent = board
				local wvp = Instance.new("ViewportFrame")
				wvp.Name = "WorldSurfaceVP"
				wvp.Parent = sg
				local wp = Instance.new("Part")
				wp.Name, wp.Anchored, wp.Size, wp.CFrame = "SurfaceItem", true, Vector3.new(2, 2, 2), CFrame.new(0, 1, 0)
				wp.Parent = wvp
			]], 2)
			run(sim, [[
				local gui = Instance.new("ScreenGui")
				gui.Name = "ShopGui"
				gui.Parent = game.Players.LocalPlayer.PlayerGui
				local bigVp = Instance.new("ViewportFrame")
				bigVp.Name = "BigCatalogVP"
				bigVp.Size = UDim2.fromOffset(300, 300)
				local cam = Instance.new("Camera")
				cam.FieldOfView = 60
				cam.CFrame = CFrame.lookAt(Vector3.new(0, 2, 12), Vector3.new(0, 2, 0))
				cam.Parent = bigVp
				bigVp.CurrentCamera = cam
				bigVp.Parent = gui
				for i = 1, 270 do
					local p = Instance.new("Part")
					p.Name, p.Anchored, p.Size, p.CFrame = "Tile_" .. i, true, Vector3.new(0.4, 0.4, 0.4), CFrame.new((i % 20) * 1.2 - 10, 2 + math.floor(i / 20) * 1.2, 0)
					p.Parent = bigVp
				end
				local z1 = Instance.new("Part")
				z1.Name, z1.Anchored, z1.Size, z1.CFrame, z1.Color = "TailFightA", true, Vector3.new(2, 2, 2), CFrame.new(0, 2, 0), Color3.fromRGB(255, 0, 0)
				z1.Parent = bigVp
				local z2 = Instance.new("Part")
				z2.Name, z2.Anchored, z2.Size, z2.CFrame, z2.Color = "TailFightB", true, Vector3.new(1, 2, 1), CFrame.new(0, 2, 0), Color3.fromRGB(0, 0, 255)
				z2.Parent = bigVp

				local respVp = Instance.new("ViewportFrame")
				respVp.Name = "ResponsiveVP"
				respVp.Size = UDim2.fromOffset(300, 300)
				local rCam = Instance.new("Camera")
				rCam.FieldOfView = 70
				rCam.CFrame = CFrame.new(0, 0, 0)
				rCam.Parent = respVp
				respVp.CurrentCamera = rCam
				respVp.Parent = gui
				local rPart = Instance.new("Part")
				rPart.Name, rPart.Anchored, rPart.Size, rPart.CFrame = "SidePanel", true, Vector3.new(0.2, 1, 0.1), CFrame.new(0.55, 0, -0.3)
				rPart.Parent = respVp
				local function syncSize()
					if workspace.CurrentCamera.ViewportSize.X < 700 then
						respVp.Size = UDim2.fromOffset(600, 120)
					else
						respVp.Size = UDim2.fromOffset(200, 300)
					end
				end
				workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(syncSize)
				syncSize()
			]], 2, client)

			local beforeDesc = sim:getProfile().getDescendants
			local rep = sim:auditGeometry()
			t.eq(sim:getProfile().getDescendants, beforeDesc, "auditGeometry must never increment profiler getDescendants")
			t.eq(rep.ok, false)
			t.eq(rep.viewportsPopulated, 3)
			t.eq(rep.cameraUnavailable, 1)
			t.ok(rep.skippedParked >= 2)
			t.ok(rep.skippedViewport >= 2)
			local bigTarget = nil
			for _, tgt in rep.targets do
				if string.find(tgt.title, "BigCatalogVP", 1, true) then
					bigTarget = tgt
				end
			end
			t.ok(bigTarget ~= nil)
			t.eq(bigTarget.checked, 272, "must not truncate ViewportFrame at 256 parts")
			t.ok(bigTarget.counts.z_fight_coplanar >= 1)

			local _, desktopGeom = sim:auditUI(1, { viewport = Vector2.new(1280, 720), auditGeometry = true })
			local _, phoneGeom = sim:auditUI(1, { viewport = Vector2.new(667, 375), auditGeometry = true })
			local function hasNearPlane(g)
				for _, f in g.issues do
					if f.kind == "viewport_precision" and string.find(f.target or "", "ResponsiveVP", 1, true) then
						return true
					end
				end
				return false
			end
			t.eq(hasNearPlane(desktopGeom), false)
			t.eq(hasNearPlane(phoneGeom), true, "wide aspect phone ViewportFrame must catch responsive near-plane clip before restore")
			t.eq(client.viewport.X, 1280)

			local _, devState, devGeom = sim:auditDevice(1, "phone_se", { auditGeometry = true })
			t.eq(devState.viewport.X, 667)
			t.eq(hasNearPlane(devGeom), true)
			t.eq(client.viewport.X, 1280)
		end)
	end)

	t.test("Studio GeomOverlay marks Workspace and ViewportFrame findings with Archivable=false, sanitizes stage clones, and clears cleanly", function()
		sandbox({ players = 1 }, function(sim)
			local client = sim:getClient(1)
			run(sim, [[
				local a = Instance.new("Part")
				a.Name, a.Anchored, a.Size, a.CFrame, a.Color = "BoxA", true, Vector3.new(4, 2, 4), CFrame.new(0, 1, 0), Color3.fromRGB(255, 0, 0)
				a.Parent = workspace
				local b = Instance.new("Part")
				b.Name, b.Anchored, b.Size, b.CFrame, b.Color = "BoxB", true, Vector3.new(2, 2, 2), CFrame.new(0, 1, 0), Color3.fromRGB(0, 255, 0)
				b.Parent = workspace
			]], 2)
			run(sim, [[
				local gui = Instance.new("ScreenGui")
				gui.Parent = game.Players.LocalPlayer.PlayerGui
				local vp = Instance.new("ViewportFrame")
				vp.Name = "ShopPreview"
				vp.Size = UDim2.fromOffset(240, 240)
				local cam = Instance.new("Camera")
				cam.CFrame = CFrame.lookAt(Vector3.new(0, 2, 8), Vector3.new(0, 1, 0))
				cam.Parent = vp
				vp.CurrentCamera = cam
				vp.Parent = gui
				local p1 = Instance.new("Part")
				p1.Name, p1.Anchored, p1.CanCollide, p1.Size, p1.CFrame, p1.Color = "Base", false, true, Vector3.new(4, 2, 4), CFrame.new(0, 1, 0), Color3.fromRGB(255, 0, 0)
				p1.Parent = vp
				local s = Instance.new("Script")
				s.Name = "ShouldStrip"
				s.Parent = p1
				local snd = Instance.new("Sound")
				snd.Name = "StripSound"
				snd.Parent = p1
				local dec = Instance.new("Decal")
				dec.Name = "KeepDecal"
				dec.Parent = p1
				local p2 = Instance.new("Part")
				p2.Name, p2.Anchored, p2.Size, p2.CFrame, p2.Color = "Top", true, Vector3.new(2, 2, 2), CFrame.new(0, 1, 0), Color3.fromRGB(0, 0, 255)
				p2.Parent = vp
			]], 2, client)

			local prevG = _G.__GeomAuditModule
			_G.__GeomAuditModule = GeomAudit
			local origEnv = {
				workspace = client.workspace,
				guiRoots = { client.services.StarterGui, client.playerGui, client.workspace },
			}
			local okRun, res = pcall(function()
				local env = setmetatable({
					Instance = { new = function(cls) return Instance.new(cls, client.ctx) end },
					Vector3 = Vector3,
					Vector2 = Vector2,
					CFrame = CFrame,
					Color3 = Color3,
					UDim2 = roblox.UDim2,
					Enum = Enum,
					workspace = client.workspace,
					game = client.game,
				}, { __index = _G })
				local overlayChunk = require("@lune/luau").load(fs.readFile("src/studio/GeomOverlay.luau"), {
					debugName = "GeomOverlay.luau",
					environment = env,
				})()
				local out = overlayChunk.runPlaySoloAudit(origEnv)
				local folder = client.workspace:FindFirstChild("_GeomGuardOverlay")
				t.ok(folder ~= nil and folder.Archivable == false)
				local selBoxes, spherePins = 0, 0
				for _, d in folder:_rawDescendants() do
					t.eq(d.Archivable, false, "every overlay instance must be Archivable=false")
					if d.ClassName == "SelectionBox" then selBoxes += 1 end
					if d.ClassName == "SphereHandleAdornment" then
						t.eq(d.AlwaysOnTop, true)
						spherePins += 1
					end
				end
				t.ok(selBoxes >= 2 and spherePins >= 1)
				t.eq(#out.stages, 1)
				t.eq(#out.stages[1].cameras, 4)
				t.ok(out.stages[1].pivot ~= nil)
				local stageModel = folder:FindFirstChild(out.stages[1].name)
				t.ok(stageModel ~= nil)
				local clonedBase = stageModel:FindFirstChild("Base")
				t.ok(clonedBase ~= nil)
				t.eq(clonedBase.Anchored, true)
				t.eq(clonedBase.CanCollide, false)
				t.eq(clonedBase.CanQuery, false)
				t.eq(clonedBase.CanTouch, false)
				t.eq(clonedBase:FindFirstChild("ShouldStrip"), nil)
				t.eq(clonedBase:FindFirstChild("StripSound"), nil)
				t.ok(clonedBase:FindFirstChild("KeepDecal") ~= nil)

				local vp = client.playerGui:FindFirstChild("ShopPreview", true)
				local neonMarkers, labels = 0, 0
				for _, d in vp:_rawDescendants() do
					if d.Name == "_GeomGuardMarker" then
						t.eq(d.Archivable, false)
						if d:IsA("BasePart") then neonMarkers += 1 end
						if d:IsA("TextLabel") then labels += 1 end
					end
				end
				t.ok(neonMarkers >= 1 and labels >= 1)

				local origCf = client.workspace.CurrentCamera.CFrame
				local cfA = overlayChunk.cameraNudgeFrame({ 0, 5, 10 }, { 0, 0, 0 }, 0, 50, origEnv)
				local cfB = overlayChunk.cameraNudgeFrame({ 0, 5, 10 }, { 0, 0, 0 }, 0.005, 50, origEnv)
				t.near((cfB.Position - cfA.Position).Magnitude, 0.005, 1e-4)
				local rotCount = overlayChunk.rotateStageDeg(stageModel, out.stages[1].center, 0.5)
				t.ok(rotCount >= 2)

				overlayChunk.clearMarkers(origEnv)
				t.eq(client.workspace:FindFirstChild("_GeomGuardOverlay"), nil)
				t.eq(client.workspace.CurrentCamera.CFrame, origCf)
				for _, root in origEnv.guiRoots do
					for _, d in root:_rawDescendants() do
						t.ok(d.Name ~= "_GeomGuardMarker", "clearMarkers must remove all _GeomGuardMarker instances")
					end
				end
				return out
			end)
			_G.__GeomAuditModule = prevG
			if not okRun then error(res, 0) end
		end)
	end)

	t.test("GeomAudit review regressions: curved SAT, orbit envelope, SpawnLocation, Humanoid viewport, auditMap duplicates, dedup and budget", function()
			local wb = GeomAudit.fromSolids({
				{ name = "W", shape = "wedge", x = 0, y = 0, z = 0, w = 100, h = 2, d = 2 },
				{ name = "B", shape = "ball", x = 0, y = 1.9, z = 1.48, w = 2, h = 2, d = 2 },
			})
			local gWB = GeomAudit.sat(wb[1], wb[2])
			t.near(gWB, 0.02, 0.005)

			local cb = GeomAudit.fromSolids({
				{ name = "C", shape = "cylinder", x = 0, y = 0, z = 0, w = 4, h = 20, d = 20 },
				{ name = "X", shape = "box", x = 0, y = 10.85, z = 5.96, w = 4, h = 2, d = 8 },
			})
			local gCB = GeomAudit.sat(cb[1], cb[2])
			t.near(gCB, 0.0431, 0.005)

			local bf = GeomAudit.fromSolids({
				{ name = "B", shape = "ball", x = 0.207389582, y = 0, z = -0.42, w = 0.2, h = 0.2, d = 0.2 },
			})
			local rBF = GeomAudit.audit(bf, {
				mode = "viewport",
				cameraPos = { 0, 0, 0 },
				cameraLook = { 0, 0, -1 },
				cameraFov = 40,
				cameraAspect = 1,
				nearPlaneMin = 0.35,
				nearPlaneZ = 0.1,
			})
			t.eq(rBF.errors, 0)

			local rOrbit = GeomAudit.auditTurntable(
				{
					{ name = "Left", shape = "box", x = -5, y = 0, z = 0, w = 1, h = 1, d = 1 },
					{ name = "Right", shape = "box", x = 5, y = 0, z = 0, w = 1, h = 1, d = 1 },
				},
				{
					{ name = "OrbitMote", shape = "box", x = 1, y = 0, z = 0, w = 0.5, h = 0.5, d = 0.5, turntableStage = true, turntableOrbit = true },
				}
			)
			t.eq(#rOrbit.findings, 0)

			local ocStage, ocOrbit = GeomAudit.isStagePartName("OrbitalCannon")
			t.eq(ocStage, false)
			t.eq(ocOrbit, false)

			local ctx, ws, physics = makeEnv()
			local floor = part(ctx, ws, "Floor", Vector3.new(0, 0, 0), Vector3.new(30, 1, 30))
			floor.Color = Color3.fromRGB(40, 40, 40)
			local spawn = Instance.new("SpawnLocation", ctx)
			spawn.Anchored, spawn.Size, spawn.CFrame, spawn.Color, spawn.Parent = true, Vector3.new(6, 1, 6), CFrame.new(0, 0, 0), Color3.fromRGB(220, 40, 40), ws
			local dupA = part(ctx, ws, "DupA", Vector3.new(12, 4, 0), Vector3.new(4, 4, 4))
			dupA.Color = Color3.fromRGB(255, 0, 0)
			local dupB = part(ctx, ws, "DupB", Vector3.new(12, 4, 0), Vector3.new(4, 4, 4))
			dupB.Color = Color3.fromRGB(0, 0, 255)
			local mapRes = SceneAudits.auditMap(ws, physics)
			local zfCount = 0
			for _, iss in mapRes.issues do
				if iss.kind == "z_fighting" then zfCount += 1 end
			end
			t.ok(zfCount >= 2, "auditMap must flag both flush SpawnLocation and duplicate box parts")

			local sim, cleanup = bootEmpty({ players = 1 })
			local okRun, errRun = pcall(function()
				sim:evalServer([[
					local a = Instance.new("Part")
					a.Name, a.Anchored, a.Size, a.CFrame, a.Color = "RepA", true, Vector3.new(4, 4, 1), CFrame.new(0, 5, 0), Color3.fromRGB(220, 40, 40)
					a.Parent = workspace
					local b = Instance.new("Part")
					b.Name, b.Anchored, b.Size, b.CFrame, b.Color = "RepB", true, Vector3.new(3, 3, 1), CFrame.new(0, 5, 0.005), Color3.fromRGB(40, 80, 220)
					b.Parent = workspace
				]])
				sim:stepFrames(2)
				local client = sim:getClient(1)
				client:eval([[
					local pg = game:GetService("Players").LocalPlayer.PlayerGui
					local gui = Instance.new("ScreenGui")
					gui.Name = "RigCardGui"
					gui.Parent = pg
					local vp = Instance.new("ViewportFrame")
					vp.Name = "RigVP"
					vp.Size = UDim2.fromOffset(200, 200)
					vp.Parent = gui
					local cam = Instance.new("Camera")
					cam.CFrame = CFrame.lookAt(Vector3.new(0, 2, 8), Vector3.new(0, 1, 0))
					cam.FieldOfView = 50
					cam.Parent = vp
					vp.CurrentCamera = cam
					local wm = Instance.new("WorldModel")
					wm.Parent = vp
					local rig = Instance.new("Model")
					rig.Name = "HeroRig"
					rig.Parent = wm
					Instance.new("Humanoid").Parent = rig
					local torso = Instance.new("Part")
					torso.Name, torso.Anchored, torso.Size, torso.CFrame, torso.Color = "Torso", true, Vector3.new(2, 2, 1), CFrame.new(0, 1, 0), Color3.fromRGB(200, 100, 30)
					torso.Parent = rig
					local arm = Instance.new("Part")
					arm.Name, arm.Anchored, arm.Size, arm.CFrame, arm.Color = "RightArm", true, Vector3.new(1, 2, 1), CFrame.new(1.2, 1, 0), Color3.fromRGB(40, 160, 220)
					arm.Parent = rig
					local joint = Instance.new("Motor6D")
					joint.Part0, joint.Part1, joint.Parent = torso, arm, torso
					local stageNear = Instance.new("Part")
					stageNear.Name, stageNear.Anchored, stageNear.Size, stageNear.CFrame = "StagePedestal", true, Vector3.new(2, 2, 2), CFrame.new(0, 2, 7.8)
					stageNear.Parent = wm
				]])
				local rep = sim:auditGeometry()
				t.eq(rep.viewportsPopulated, 1, "Humanoid rig inside ViewportFrame must be audited")
				local repZfCount = 0
				local hasStageNear = false
				for _, iss in rep.issues do
					if iss.kind == "z_fight_coplanar" and (iss.nameA == "Workspace.RepA" or iss.nameB == "Workspace.RepA") then
						repZfCount += 1
					end
					if iss.kind == "viewport_precision" then
						hasStageNear = true
					end
				end
				t.eq(repZfCount, 1, "replicated Workspace defect must not be double-counted across Server and Client")
				t.eq(hasStageNear, true, "single stage solid inside ViewportFrame must receive near-plane audit")

				local truncRep = sim:auditGeometry({ maxParts = 1 })
				t.eq(truncRep.truncated, true)
				t.eq(truncRep.ok, false)
				t.ok(truncRep.skippedBudget >= 1)
			end)
			cleanup()
			if not okRun then error(errRun, 0) end
		end)

	t.test("stopping a client animation track restores joined server AnimationConstraint pose", function()
		sandbox({ players = 0 }, function(sim)
			sim:evalServer([[
				local rig = Instance.new("Model")
				rig.Name = "AcRig"
				local root = Instance.new("Part")
				root.Name, root.Anchored, root.Size = "Root", true, Vector3.new(2, 2, 2)
				root.Parent = rig
				local limb = Instance.new("Part")
				limb.Name, limb.Anchored, limb.Size = "Limb", false, Vector3.new(1, 2, 1)
				limb.Parent = rig
				local a0 = Instance.new("Attachment")
				a0.Parent = root
				local a1 = Instance.new("Attachment")
				a1.Parent = limb
				local ac = Instance.new("AnimationConstraint")
				ac.Name, ac.Attachment0, ac.Attachment1, ac.IsKinematic = "Joint", a0, a1, true
				ac.Transform = CFrame.new(5, 0, 0)
				ac.Parent = root
				local hum = Instance.new("Humanoid")
				hum.Parent = rig
				Instance.new("Animator").Parent = hum
				rig.Parent = workspace
			]])
			sim:step(1 / 60)
			local client = sim:addPlayer("Joiner")
			sim:step(1 / 60)
			t.eq(client:eval("return workspace.AcRig.Root.Joint.Transform.Position.X"), 5)
			client:eval([[
				local kfs = Instance.new("KeyframeSequence")
				local kf = Instance.new("Keyframe")
				kf.Time = 0
				local pose = Instance.new("Pose")
				pose.Name = "Limb"
				pose.CFrame = CFrame.new(9, 0, 0)
				pose.Parent = kf
				kf.Parent = kfs
				local kf2 = Instance.new("Keyframe")
				kf2.Time = 1
				local pose2 = Instance.new("Pose")
				pose2.Name = "Limb"
				pose2.CFrame = CFrame.new(9, 0, 0)
				pose2.Parent = kf2
				kf2.Parent = kfs
				_G.acTrack = workspace.AcRig.Humanoid.Animator:LoadAnimation(kfs)
				_G.acTrack:Play(0)
			]])
			sim:step(1 / 60)
			t.eq(client:eval("return workspace.AcRig.Root.Joint.Transform.Position.X"), 9)
			client:eval("_G.acTrack:Stop(0)")
			sim:step(1 / 60)
			t.eq(client:eval("return workspace.AcRig.Root.Joint.Transform.Position.X"), 5)
		end)
	end)

	t.test("physics query compiled filter skips NaN entries and honors truthy __auditGeometry", function()
		local ws = Instance.new("Workspace")
		local p = Instance.new("Part")
		p.Name, p.Anchored, p.CanQuery = "Hidden", true, false
		p.Size = Vector3.new(4, 4, 4)
		p.CFrame = CFrame.new(0, 0, -10)
		p.Parent = ws
		local phys = Physics.new()
		local nanParams = { FilterDescendantsInstances = { 0 / 0 }, FilterType = Enum.RaycastFilterType.Exclude }
		t.eq(phys:raycast(ws, Vector3.new(0, 0, 0), Vector3.new(0, 0, -20), nanParams), nil)
		local auditParams = { FilterDescendantsInstances = { 0 / 0 }, __auditGeometry = 1 }
		local hit = phys:raycast(ws, Vector3.new(0, 0, 0), Vector3.new(0, 0, -20), auditParams)
		t.ok(hit ~= nil and hit.Instance == p)
		local hits = phys:getPartBoundsInBox(ws, CFrame.new(0, 0, -10), Vector3.new(2, 2, 2), auditParams)
		t.eq(#hits, 1)
		t.eq(hits[1], p)
	end)

	t.test("StarterPlayer.StarterCharacter model is cloned on spawn with Animator and placed at spawn", function()
		sandbox({ players = 0 }, function(sim)
			sim:evalServer([[
				local sp = Instance.new("SpawnLocation")
				sp.Anchored = true
				sp.Size = Vector3.new(6, 2, 6)
				sp.CFrame = CFrame.new(12, 0, -8)
				sp.Parent = workspace
				local starter = Instance.new("Model")
				starter.Name = "StarterCharacter"
				local hrp = Instance.new("Part")
				hrp.Name, hrp.Anchored, hrp.Size = "HumanoidRootPart", true, Vector3.new(2, 2, 1)
				hrp.CFrame = CFrame.new(0, 5, 0)
				hrp.Parent = starter
				local crest = Instance.new("Part")
				crest.Name, crest.Anchored, crest.Size = "CustomCrest", true, Vector3.new(1, 1, 1)
				crest.CFrame = CFrame.new(0, 7, 0)
				crest.Parent = starter
				starter.PrimaryPart = hrp
				local hum = Instance.new("Humanoid")
				hum.Parent = starter
				starter.Parent = game:GetService("StarterPlayer")
			]])
			sim:addPlayer("Knight")
			sim:step(1 / 60)
			local hasCrest = sim:evalServer("return game.Players.Knight.Character:FindFirstChild('CustomCrest') ~= nil")
			local hasAnim = sim:evalServer("return game.Players.Knight.Character.Humanoid:FindFirstChildOfClass('Animator') ~= nil")
			local pos = sim:evalServer("local p = game.Players.Knight.Character.HumanoidRootPart.Position return { p.X, p.Y, p.Z }")
			t.eq(hasCrest, true)
			t.eq(hasAnim, true)
			t.eq(pos, { 12, 4, -8 })
		end)
	end)
end
