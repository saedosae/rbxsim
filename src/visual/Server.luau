--!nonstrict
-- Server: embedded HTTP server (Contract C) exposing a SimWorld to viewer/index.html and scripts.
--
--   local handle = Server.start(sim, { port = 0, fps = 30, viewerPath = nil, reboot = function() return newSim end })
--   handle.port / handle.url / handle.stop() / handle.state
--
-- Lune's net.serve cannot bind port 0 (it reports 0 back), so "ephemeral" mode probes random ports from the
-- dynamic range until a bind succeeds.
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local net = require("@lune/net")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")
local task = require("@lune/task")

local Datatypes = require("../core/Datatypes")
local Instance = require("../core/Instance")
local Json = require("../core/Json")
local MeshLoader = require("../engine/MeshLoader")
local Physics = require("../engine/Physics")
local SceneAudits = require("../engine/SceneAudits")
local Snapshot = require("./Snapshot")

local Vector3 = Datatypes.Vector3

local Server = {}

local JSON_HEADERS = {
	["Content-Type"] = "application/json; charset=utf-8",
	["Cache-Control"] = "no-store",
}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function sourceDir(): string
	local source = debug.info(1, "s") or ""
	source = string.gsub(source, "\\", "/")
	return (string.match(source, "^(.*)/[^/]*$")) or "."
end

local function defaultViewerPath(): string
	local env = process.env.RBXSIM_ROOT
	if env and env ~= "" then
		return env .. "/viewer/index.html"
	end
	return sourceDir() .. "/../../viewer/index.html"
end

local function json(status: number, value: any)
	local ok, body = pcall(serde.encode, "json", value)
	if not ok then
		status, body = 500, serde.encode("json", { error = "json encode failed: " .. tostring(body) })
	end
	return { status = status, headers = JSON_HEADERS, body = body }
end

-- The API reads game source and runs Luau, so only the viewer's own page may use it. A foreign Origin is another
-- website calling localhost; a non-loopback Host is that site after DNS rebinding.
local function isTrusted(headers: any): boolean
	local host, origin
	for name, value in headers or {} do
		local key = string.lower(tostring(name))
		local text = string.lower(if type(value) == "table" then tostring(value[1]) else tostring(value))
		if key == "host" then host = text elseif key == "origin" then origin = text end
	end
	local name = if host then string.match(host, "^(%[::1%])") or string.match(host, "^([^:]+)") else nil
	if name and name ~= "127.0.0.1" and name ~= "localhost" and name ~= "[::1]" then
		return false
	end
	return origin == nil or (host ~= nil and origin == "http://" .. host)
end
Server.isTrusted = isTrusted

local function finite(value: any, default: number): number
	local n = tonumber(value)
	return if n and n == n and math.abs(n) < math.huge then n else default
end

local function geomRequested(query: any): boolean
	return query.geom == "1" or query.geom == "true"
end

local function safe(value: any): any
	return Snapshot.jsonValue(value, 0)
end

local function field(obj: any, key: string): any
	if obj == nil then
		return nil
	end
	local ok, v = pcall(function()
		return obj[key]
	end)
	return if ok then v else nil
end

local function logsOf(sim: any): { any }
	local list
	local fn = field(sim, "getLogs")
	if type(fn) == "function" then
		local ok, res = pcall(fn, sim)
		if ok then
			list = res
		end
	end
	list = list or field(sim, "logs")
	return if type(list) == "table" then list else {}
end

local function remotesOf(sim: any): { any }
	local list
	local fn = field(sim, "getRemoteTraffic")
	if type(fn) == "function" then
		local ok, res = pcall(fn, sim)
		if ok then
			list = res
		end
	end
	list = list or field(sim, "remoteLog")
	return if type(list) == "table" then list else {}
end

local function normalizeLog(entry: any): any
	if type(entry) ~= "table" then
		return { severity = "print", text = tostring(entry) }
	end
	return safe(entry)
end

local CURSOR_BASE = 1e6

-- Calls an input method on the client object, falling back to sim:method(clientIdx, ...).
local function clientCall(sim: any, idx: number, name: string, ...): any
	local client = (sim.clients or {})[idx]
	if client == nil then
		error("no such client: client:" .. tostring(idx))
	end
	local fn = field(client, name)
	if type(fn) == "function" then
		return fn(client, ...)
	end
	local simFn = field(sim, name)
	if type(simFn) == "function" then
		return simFn(sim, idx, ...)
	end
	error("SimWorld does not support input '" .. name .. "'")
end

---------------------------------------------------------------------------
-- Server
---------------------------------------------------------------------------

-- Finds a GuiObject of `class` in a client's PlayerGui by name or (suffix of) full path.
local function findGui(client: any, key: string, class: string): any
	local gui = client and field(client, "playerGui")
	if gui == nil then
		return nil
	end
	local path = string.gsub(string.gsub(key, "/", "."), "^game%.", "")
	for _, obj in gui:_rawDescendants() do
		if obj:IsA(class) then
			local full = obj:GetFullName()
			if obj.Name == key or full == path or string.sub(full, -#path - 1) == "." .. path then
				return obj
			end
		end
	end
	return nil
end

-- Wraps expressions as `return <expr>` when that parses; statement chunks run verbatim.
function Server.prepareEval(code: string): string
	if pcall(luau.compile, "return " .. code) then
		return "return " .. code
	end
	return code
end

local function problem(status, message)
	return json(status, { ok = false, error = message })
end

local function report(value)
	return { status = 200, headers = JSON_HEADERS, body = Json.encode(value) }
end

local function between(value, low, high)
	return type(value) == "number" and value >= low and value <= high
end

local function triple(value, low, high)
	return type(value) == "table" and #value == 3 and between(value[1], low, high)
		and between(value[2], low, high) and between(value[3], low, high)
end

local function nonempty(value)
	return type(value) == "string" and string.find(value, "%S") ~= nil and not string.find(value, "%c")
end

local LIGHT = {
	ClockTime = { 0, 24 }, Brightness = { 0, 10 }, GlobalShadows = "bool", ShadowSoftness = { 0, 1 },
	ExposureCompensation = { -5, 5 }, GeographicLatitude = { -90, 90 }, Ambient = "rgb", OutdoorAmbient = "rgb",
	FogStart = { 0, 1e9 }, FogEnd = { 0, 1e9 }, FogColor = "rgb",
}
local EFFECTS = {
	Atmosphere = { Density = { 0, 1 }, Offset = { -1, 1 }, Haze = { 0, 10 }, Glare = { 0, 10 }, Color = "rgb", Decay = "rgb" },
	BloomEffect = { Enabled = "bool", Intensity = { 0, 10 }, Size = { 0, 56 }, Threshold = { 0, 10 } },
	ColorCorrectionEffect = { Enabled = "bool", Brightness = { -1, 1 }, Contrast = { -1, 1 }, Saturation = { -1, 1 }, TintColor = "rgb" },
	SunRaysEffect = { Enabled = "bool", Intensity = { 0, 1 }, Spread = { 0, 1 } },
	Sky = { CelestialBodiesShown = "bool", StarCount = { 0, 100000 } },
}

local function lightingValue(rule, value)
	if rule == "bool" and type(value) == "boolean" then return value end
	if rule == "rgb" and triple(value, 0, 1) then return roblox.Color3.new(table.unpack(value)) end
	if type(rule) == "table" and between(value, rule[1], rule[2]) then return value end
	return nil
end

local function routeLighting(sim, body)
	if not next(body) then return problem(400, "Expected Lighting properties") end
	local changes = { Lighting = {} }
	for key, value in body do
		local effect = EFFECTS[key]
		if effect then
			if type(value) ~= "table" or not next(value) then return problem(400, "Expected properties for " .. key) end
			changes[key] = {}
			for prop, input in value do
				local valid = lightingValue(effect[prop], input)
				if valid == nil or (prop == "StarCount" and valid % 1 ~= 0) then
					return problem(400, "Invalid " .. key .. "." .. tostring(prop))
				end
				changes[key][prop] = valid
			end
		else
			local valid = lightingValue(LIGHT[key], value)
			if valid == nil then return problem(400, "Invalid Lighting." .. tostring(key)) end
			changes.Lighting[key] = valid
		end
	end
	local lighting = sim.server.services.Lighting
	for class, props in changes do
		local target = if class == "Lighting" then lighting else lighting:FindFirstChildOfClass(class)
		if not target then target = Instance.new(class, sim.server.ctx) end
		for prop, value in props do target[prop] = value end
		if target ~= lighting and not target.Parent then target.Parent = lighting end
	end
	sim:step(0)
	return json(200, { ok = true })
end

local function xyz(v)
	return { v.X, v.Y, v.Z }
end

local function jointInfo(joint)
	local a, b
	if joint.ClassName == "Bone" then
		a, b = joint.Parent, joint
	else
		a, b = Physics.jointEndpoints(joint)
	end
	local transform = joint:_rawGet("Transform") or Datatypes.CFrame.identity
	local x, y, z = transform:ToEulerAnglesXYZ()
	local _, angle = transform:ToAxisAngle()
	return {
		name = joint.Name, className = joint.ClassName, enabled = joint:_rawGet("Enabled") ~= false,
		part0 = if a then a.Name else "", part1 = if b then b.Name else "",
		angle = math.deg(angle), euler = { math.deg(x), math.deg(y), math.deg(z) }, offset = xyz(transform.Position),
	}
end

local function routeAnimations(vm, view)
	local rigs, byModel = Json.array(), {}
	for _, obj in vm.workspace:_rawDescendants() do
		local class = obj.ClassName
		local joint = class == "Motor6D" or class == "AnimationConstraint" or class == "Bone"
		local owner = rawget(obj, "__animTracks") ~= nil
		if not joint and not owner and class ~= "Humanoid" and class ~= "AnimationController" then continue end
		local model = if obj:IsA("Model") then obj else obj:FindFirstAncestorWhichIsA("Model")
		if not model then continue end
		local rig = byModel[model]
		if not rig then
			rig = {
				name = model.Name, path = model:GetFullName(), position = xyz(model:GetPivot().Position),
				joints = Json.array(), tracks = Json.array(),
			}
			byModel[model] = rig
			table.insert(rigs, rig)
		end
		if joint then table.insert(rig.joints, jointInfo(obj)) end
		if owner then
			for _, track in obj:GetPlayingAnimationTracks() do
				table.insert(rig.tracks, {
					name = track.Name, priority = track.Priority.Name, weight = track.WeightCurrent,
					speed = track.Speed, timePosition = track.TimePosition, isPlaying = track.IsPlaying,
				})
			end
		end
	end
	return report({ view = view, rigs = rigs })
end

local function routeAnimAudit(sim, body)
	if not nonempty(body.rigPath) then return problem(400, "Expected rigPath") end
	if body.frames ~= nil and (not between(body.frames, 1, 600) or body.frames % 1 ~= 0) then
		return problem(400, "Expected 1 to 600 frames")
	end
	if body.terrain ~= nil and type(body.terrain) ~= "boolean" then return problem(400, "Invalid terrain flag") end
	if body.preset ~= nil and body.preset ~= "combat" and body.preset ~= "locomotion" then
		return problem(400, "Expected combat or locomotion preset")
	end
	local found, rig = pcall(SceneAudits.resolveRig, sim, body.rigPath, body.view)
	if not found then return problem(404, "Rig not found in " .. body.view .. " - " .. body.rigPath) end
	local audit = SceneAudits.auditAnimation(rig, sim, {
		view = body.view, frames = body.frames, terrain = body.terrain, preset = body.preset,
	})
	Json.array(audit.issues)
	return report(audit)
end

local MESH_TYPES = { blend = true, fbx = true, glb = true, gltf = true, obj = true }
local EXPORT_KINDS = { png = true, ["map-sheet"] = true, ["anim-sheet"] = true, ["vfx-sheet"] = true, ["viewport-sheet"] = true, mp4 = true }
local JOB_FIELDS = {
	["/api/import-mesh"] = { path = true, scale = true, position = true, anchored = true },
	["/api/anim-audit"] = { rigPath = true, frames = true, view = true, terrain = true, preset = true },
	["/api/export"] = { kind = true, view = true, seconds = true, fps = true, rigPath = true, follow = true, camera = true },
}

local function validateImport(body)
	if not nonempty(body.path) or body.path:match("^[/\\][/\\]") or body.path:find("://", 1, true)
		or not MESH_TYPES[string.lower(body.path):match("%.(%w+)$")] then
		return problem(400, "Expected a local .blend, .fbx, .glb, .gltf or .obj file")
	end
	if body.anchored ~= nil and type(body.anchored) ~= "boolean" then return problem(400, "Invalid anchored flag") end
	if body.scale ~= nil and not between(body.scale, 1e-8, 1e8) then return problem(400, "Invalid mesh scale") end
	if body.position ~= nil and not triple(body.position, -1e9, 1e9) then return problem(400, "Expected position [x, y, z]") end
	if not fs.isFile(body.path) then return problem(404, "Mesh file not found - " .. body.path) end
	body.position = body.position or { 0, 0, 0 }
	body.scale = body.scale or 1
	body.anchored = body.anchored ~= false
end

local function previewFile(dir, name)
	if type(name) ~= "string" or not name:lower():match("^[%w_%-][%w_%. %-]*%.png$") or name:find("..", 1, true) then
		return problem(400, "Expected a PNG filename without directories")
	end
	if not dir or fs.metadata(dir).kind ~= "dir" then return problem(404, "Preview folder not found") end
	local filename = dir .. "/" .. name
	if fs.metadata(filename).kind ~= "file" then return problem(404, "Preview not found") end
	return { status = 200, headers = {
		["Content-Type"] = "image/png", ["Cache-Control"] = "no-store", ["X-Content-Type-Options"] = "nosniff",
	}, body = fs.readFile(filename) }
end

local function previewMesh(vm, id, callback)
	if type(callback) ~= "function" then return problem(400, "Mesh geometry requires rbxsim studio") end
	if type(id) ~= "string" or not id:match("^%d+$") then return problem(400, "Expected a part id") end
	for _, part in vm.workspace:_rawDescendants() do
		if tostring(part.__simId) ~= id or not part:IsA("BasePart") then continue end
		local mesh = MeshLoader.snapshotMesh(part, part.Size, nil, part:FindFirstChildOfClass("SpecialMesh"))
		if not mesh or mesh.kind ~= "FileMesh" or not mesh.file then break end
		return { status = 200, headers = JSON_HEADERS, body = callback(mesh.file) }
	end
	return problem(404, "File mesh not found in this view")
end

function Server.start(sim: any, opts: any?)
	opts = opts or {}
	local fps = opts.fps or 30
	local viewerPath = opts.viewerPath or defaultViewerPath()
	local projectRoot = opts.projectPath or (sim.project and sim.project.root)
	if projectRoot and fs.isFile(projectRoot) then projectRoot = projectRoot:match("^(.*)[/\\]") or "." end
	local previewDir = opts.previewDir or (projectRoot and projectRoot .. "/_preview")
	local studio = opts.mode == "studio" or (opts.mode == nil and (opts.onExport or opts.onImportMesh))
	local activeJob

	local state = {
		sim = sim,
		running = false,
		speed = 1,
		fps = fps,
		view = opts.view or Snapshot.defaultView(sim),
		stopped = false,
		reloadCount = 0,
		lastReloadAt = nil,
		lastReloadError = nil,
		watching = false,
		viewport = { 1280, 720 },
		inputMode = "desktop",
		controllerProfile = "xbox",
		devicePreset = nil,
	}
	local generation = 0
	local function applyManualDevice(c: any)
		c.devicePreset = nil
		c:setConsole(false)
		c:setSafeInsets(36, 0, 0, 0)
		c:setInputMode(state.inputMode)
	end

	local function applyClientDevice(c: any)
		pcall(function()
			if state.devicePreset then
				c:setDevicePreset(state.devicePreset)
			else
				applyManualDevice(c)
			end
			c:setControllerProfile(state.controllerProfile)
		end)
	end
	local function applyViewportAndMode(targetSim: any)
		for _, c in (targetSim.clients or {}) do
			applyClientDevice(c)
		end
		pcall(function()
			targetSim:setViewport(state.viewport[1], state.viewport[2])
		end)
	end

	local function viewFromQuery(query: any): string
		local v = query and query.view
		if type(v) == "string" and v ~= "" then
			return v
		end
		return state.view
	end

	local function clientIndex(view: string): number?
		local kind, idx = Snapshot.parseView(view)
		if kind == "client" then
			return idx
		end
		return nil
	end

	local function syncView(targetSim: any)
		local idx = clientIndex(state.view)
		if idx ~= nil and (targetSim.clients or {})[idx] == nil then
			state.view = Snapshot.defaultView(targetSim)
		end
	end

	local function vec3FromTable(v: any): any?
		if type(v) ~= "table" then
			return nil
		end
		local x = tonumber(v[1] or v.x or v.X)
		local y = tonumber(v[2] or v.y or v.Y)
		local z = tonumber(v[3] or v.z or v.Z)
		if x and y and z and x == x and y == y and z == z and math.abs(x) < math.huge and math.abs(y) < math.huge and math.abs(z) < math.huge then
			return Vector3.new(x, y, z)
		end
		return nil
	end

	local function resolveCameraSpec(targetSim: any, spec: any, view: string): (any?, any?, number?)
		if type(spec) ~= "table" then
			return nil, nil, nil
		end
		if spec.overview == true then
			local eye, target = Snapshot.computeOverviewCamera(targetSim, view)
			local fov = if spec.fov ~= nil then math.clamp(finite(spec.fov, 70), 5, 140) else nil
			return eye, target, fov
		end
		local pos = vec3FromTable(spec.pos)
		if not pos then
			return nil, nil, nil
		end
		local lookAt = vec3FromTable(spec.lookAt)
		if not lookAt then
			local look = vec3FromTable(spec.look)
			if look and look.Magnitude > 1e-6 then
				lookAt = pos + look
			end
		end
		if not lookAt or (lookAt - pos).Magnitude <= 1e-6 then
			return nil, nil, nil
		end
		local fov = if spec.fov ~= nil then math.clamp(finite(spec.fov, 70), 5, 140) else nil
		return pos, lookAt, fov
	end

	local function studioView(view)
		if view == nil then view = state.view end
		if type(view) ~= "string" or (view ~= "server" and not view:match("^client:%d+$")) then
			return nil, problem(400, "Expected server or client:N view")
		end
		local vm = Snapshot.resolveVM(state.sim, view)
		if not vm then return nil, problem(404, "View not found - " .. view) end
		return vm, nil, view
	end

	local function validateExport(body)
		if not EXPORT_KINDS[body.kind] then return problem(400, "Invalid export kind") end
		if body.seconds ~= nil and not between(body.seconds, 0.01, 60) then return problem(400, "Expected 0.01 to 60 seconds") end
		if body.fps ~= nil and (not between(body.fps, 1, 120) or body.fps % 1 ~= 0) then
			return problem(400, "Expected integer fps from 1 to 120")
		end
		if body.rigPath ~= nil and not nonempty(body.rigPath) then return problem(400, "Invalid rigPath") end
		if body.follow ~= nil and type(body.follow) ~= "boolean" and not nonempty(body.follow) then
			return problem(400, "Expected a follow flag or rig path")
		end
		if body.follow == true and not body.rigPath then return problem(400, "Follow requires rigPath") end
		local follow = if type(body.follow) == "string" then body.follow else body.follow ~= false and body.rigPath
		if follow and not pcall(SceneAudits.resolveRig, state.sim, follow, body.view) then
			return problem(404, "Rig not found in " .. body.view .. " - " .. follow)
		end
		if body.kind == "viewport-sheet" and body.view == "server" then
			return problem(400, "Select a client view for a viewport turntable")
		end
		local spec = body.camera
		if spec ~= nil then
			if type(spec) ~= "table" or (spec.fov ~= nil and not between(spec.fov, 5, 140)) then
				return problem(400, "Invalid camera or field of view")
			end
			if spec.overview ~= true and (not triple(spec.pos, -1e9, 1e9) or not triple(spec.lookAt or spec.look, -1e9, 1e9)) then
				return problem(400, "Expected camera pos and lookAt or look as XYZ arrays")
			end
			local pos, lookAt, fov = resolveCameraSpec(state.sim, spec, body.view)
			if not pos then return problem(400, "Expected camera pos and lookAt or look") end
			body.camera = { pos = pos, lookAt = lookAt, fov = fov }
		end
	end

	local function runJob(name, callback, body)
		if type(callback) ~= "function" then return problem(400, name .. " requires rbxsim studio") end
		if activeJob then return problem(409, activeJob .. " in progress") end
		local live = state.sim
		activeJob = name
		local ok, result = pcall(callback, live, body)
		activeJob = nil
		if not ok then return problem(500, tostring(result)) end
		if type(result) == "string" and body.kind then result = { path = result } end
		if type(result) ~= "table" then return problem(500, name .. " returned no result") end
		if result.ok == false then return problem(500, result.error or name .. " failed") end
		if body.kind then
			if not nonempty(result.path) then return problem(500, "Export returned no path") end
			result.kind = body.kind
		else
			result.path = result.path or body.path
			live:step(0)
		end
		result.ok = true
		return json(200, result)
	end

	local function stepSim(dt: number)
		local ok, err = pcall(function()
			state.sim:step(dt)
		end)
		if not ok then
			warn("[rbxsim] step error: " .. tostring(err))
		end
	end

	local function startLoop()
		generation += 1
		local mine = generation
		task.spawn(function()
			while state.running and not state.stopped and generation == mine do
				stepSim((1 / state.fps) * state.speed)
				task.wait(1 / state.fps)
			end
		end)
	end

	---------------------------------------------------------------- routes
	local function routeState()
		local s = state.sim
		local scheduler = field(s, "scheduler")
		local connectedPads = {}
		for i, client in (s.clients or {}) do
			connectedPads["client:" .. i] = Json.array(client:getDeviceState().connectedPads)
		end
		local response = {
			running = state.running,
			speed = state.speed,
			view = state.view,
			views = Snapshot.listViews(s),
			simTime = scheduler and field(scheduler, "now") or 0,
			frame = scheduler and field(scheduler, "frame") or 0,
			fps = state.fps,
			playerCount = #(s.clients or {}),
			errorCount = Snapshot.errorCount(s),
			reloadCount = state.reloadCount,
			lastReloadAt = state.lastReloadAt,
			lastReloadMs = state.lastReloadMs,
			lastChangedPath = state.lastChangedPath,
			lastReloadError = state.lastReloadError,
			watching = state.watching,
			viewport = state.viewport,
			inputMode = state.inputMode,
			controllerProfile = state.controllerProfile,
			devicePreset = state.devicePreset,
			connectedPads = connectedPads,
			particleStats = Snapshot.particleStats(s, state.view),
		}
		return { status = 200, headers = JSON_HEADERS, body = Json.encode(response) }
	end

	local function routeLogs(query: any)
		local since = tonumber(query and query.since) or 0
		local logSince = since % CURSOR_BASE
		local remoteSince = math.floor(since / CURSOR_BASE)
		local logs, remotes = logsOf(state.sim), remotesOf(state.sim)
		local outLogs, outRemotes = {}, {}
		for i = logSince + 1, #logs do
			table.insert(outLogs, normalizeLog(logs[i]))
		end
		for i = remoteSince + 1, #remotes do
			table.insert(outRemotes, normalizeLog(remotes[i]))
		end
		return json(200, { cursor = #logs + #remotes * CURSOR_BASE, logs = outLogs, remotes = outRemotes })
	end

	local function routeControl(body: any, query: any)
		local action = body.action
		local s = state.sim
		if action == "capture" then
			if type(opts.onCapture) ~= "function" then
				return json(400, {ok=false,error="capture handler unavailable"})
			end
			local view = if type(body.view) == "string" and body.view ~= "" then body.view else viewFromQuery(query)
			local tempCam = nil
			if type(body.camera) == "table" then
				local pos, lookAt, fov = resolveCameraSpec(s, body.camera, view)
				if pos and lookAt then
					tempCam = { pos = pos, lookAt = lookAt, fov = fov }
				end
			end
			local highlightGeom = body.highlightGeom == true or geomRequested(query)
			local ok, path
			if highlightGeom or tempCam ~= nil then
				local snapOk, snapshot = pcall(function()
					local snap = Snapshot.capture(s, view, tempCam)
					if highlightGeom then
						return Snapshot.attachGeomOverlay(snap, s, view)
					end
					return snap
				end)
				if snapOk then
					local capOpts: any = { snapshot = snapshot }
					if highlightGeom then
						capOpts.highlightGeom = true
					end
					if tempCam ~= nil then
						capOpts.camera = tempCam
					end
					ok, path = pcall(opts.onCapture, s, view, capOpts)
				else
					ok, path = false, snapshot
				end
			else
				ok, path = pcall(opts.onCapture, s, view)
			end
			if not ok or type(path) ~= "string" then
				return json(500, {ok=false,error=tostring(path)})
			end
			return json(200, {ok=true,path=path})
		elseif action == "setCamera" then
			local view = if type(body.view) == "string" and body.view ~= "" then body.view else state.view
			local pos, lookAt, fov = resolveCameraSpec(s, body, view)
			if not pos or not lookAt or type(field(s, "setCamera")) ~= "function" then
				return json(400, { ok = false, error = "invalid camera specification" })
			end
			s:setCamera(pos, lookAt, fov)
		elseif action == "clearCamera" then
			if type(field(s, "clearCameraOverride")) == "function" then
				s:clearCameraOverride()
			else
				s._cameraOverride = nil
			end
		elseif action == "play" then
			if not state.running then
				state.running = true
				startLoop()
			end
		elseif action == "pause" then
			state.running = false
			generation += 1
		elseif action == "step" then
			if type(body.dt) == "number" then
				stepSim(math.clamp(finite(body.dt, 0), 0, 10))
			else
				for _ = 1, math.clamp(math.floor(tonumber(body.frames) or 1), 1, 600) do
					stepSim(1 / state.fps)
				end
			end
		elseif action == "speed" then
			state.speed = math.clamp(finite(body.speed, 1), 0.05, 20)
		elseif action == "reset" then
			if activeJob then return problem(409, activeJob .. " in progress") end
			local wasRunning = state.running
			state.running = false
			generation += 1
			if type(opts.reboot) == "function" then
				local old = state.sim
				state.sim = opts.reboot()
				pcall(function()
					old:destroy()
				end)
			elseif type(field(s, "reset")) == "function" then
				s:reset()
			else
				return json(400, { error = "reset unsupported: no opts.reboot and sim:reset() missing" })
			end
			applyViewportAndMode(state.sim)
			syncView(state.sim)
			if wasRunning then
				state.running = true
				startLoop()
			end
		elseif action == "addPlayer" then
			local client = s:addPlayer(body.name, body.userId)
			if client then
				applyClientDevice(client)
			end
		elseif action == "removePlayer" then
			local clients = s.clients or {}
			local idx = tonumber(body.index) or #clients
			if idx < 1 or clients[idx] == nil then
				return json(400, { ok = false, error = "no player to remove" })
			end
			s:removePlayer(idx)
			syncView(s)
		elseif action == "setView" then
			state.view = tostring(body.view or state.view)
		elseif action == "setViewport" then
			local w = math.clamp(math.floor(tonumber(body.width) or 1280), 240, 3840)
			local h = math.clamp(math.floor(tonumber(body.height) or 720), 200, 2160)
			state.viewport = { w, h }
			state.devicePreset = nil
			applyViewportAndMode(s)
		elseif action == "setDevicePreset" then
			local presets = field(s, "DEVICE_PRESETS") or {}
			local name = type(body.preset) == "string" and string.lower(body.preset) or ""
			local preset = presets[name]
			if not preset then
				return json(400, { ok = false, error = "unknown device preset: " .. tostring(body.preset) })
			end
			state.devicePreset = name
			state.viewport = { preset.viewport[1], preset.viewport[2] }
			state.inputMode = preset.mode
			if preset.controller then
				state.controllerProfile = preset.controller
			end
			for _, c in (s.clients or {}) do
				applyClientDevice(c)
			end
		elseif action == "setControllerProfile" then
			local profile = type(body.profile) == "string" and string.lower(body.profile) or ""
			if not ({ xbox = true, ps5 = true, ps4 = true, switch = true, generic = true })[profile] then
				return json(400, { ok = false, error = "invalid controller profile" })
			end
			state.controllerProfile = profile
			for _, c in (s.clients or {}) do
				pcall(function()
					c:setControllerProfile(profile)
				end)
			end
		elseif action == "setInputMode" then
			local mode = body.mode
			if type(mode) ~= "string" or not ({desktop=true,touch=true,gamepad=true})[mode] then
				return json(400, {ok=false,error="invalid input mode"})
			end
			state.inputMode = mode
			state.devicePreset = nil
			for _, c in (s.clients or {}) do
				pcall(function()
					applyManualDevice(c)
				end)
			end
		else
			return json(400, { error = "unknown control action: " .. tostring(action) })
		end
		return json(200, { ok = true, running = state.running, speed = state.speed, view = state.view, viewport = state.viewport,
			inputMode = state.inputMode, controllerProfile = state.controllerProfile, devicePreset = state.devicePreset })
	end

	local function routeInput(body: any)
		local view = tostring(body.view or state.view)
		local idx = clientIndex(view)
		if idx == nil then
			return json(400, { error = "input requires a client view, got " .. view })
		end
		local s = state.sim
		if (s.clients or {})[idx] == nil then
			return json(404, { error = "no such view: " .. view })
		end
		local kind = body.kind or body.type
		local result
		if kind == "click" then
			result = clientCall(s, idx, "clickScreen", tonumber(body.x) or 0, tonumber(body.y) or 0)
		elseif kind == "tap" then
			result = clientCall(s, idx, "tapScreen", tonumber(body.x) or 0, tonumber(body.y) or 0)
		elseif kind == "gamepad" then
			result = clientCall(s, idx, "pressGamepad", tostring(body.button or "ButtonA"), tonumber(body.hold), tonumber(body.pad))
			if type(result) == "table" and result.KeyCode then
				result = result.KeyCode.Name
			end
		elseif kind == "stick" then
			clientCall(s, idx, "setGamepadStick", tostring(body.stick or "L"), tonumber(body.x) or 0, tonumber(body.y) or 0, tonumber(body.pad))
			result = { x = tonumber(body.x) or 0, y = tonumber(body.y) or 0 }
		elseif kind == "trigger" then
			clientCall(s, idx, "setGamepadTrigger", tostring(body.trigger or "R2"), tonumber(body.z) or 0, tonumber(body.pad))
			result = { z = tonumber(body.z) or 0 }
		elseif kind == "padConnect" then
			result = clientCall(s, idx, "connectGamepad", tonumber(body.pad))
		elseif kind == "padDisconnect" then
			result = clientCall(s, idx, "disconnectGamepad", tonumber(body.pad))
		elseif kind == "touchDrag" then
			clientCall(s, idx, "touchDrag", tonumber(body.x1) or 0, tonumber(body.y1) or 0, tonumber(body.x2) or 0, tonumber(body.y2) or 0, tonumber(body.duration))
			result = "touchDrag"
		elseif kind == "touchPinch" then
			clientCall(s, idx, "touchPinch", tonumber(body.x) or 0, tonumber(body.y) or 0, tonumber(body.span1) or 100, tonumber(body.span2) or 200, tonumber(body.duration))
			result = "touchPinch"
		elseif kind == "touchHold" then
			clientCall(s, idx, "touchHold", tonumber(body.x) or 0, tonumber(body.y) or 0, tonumber(body.duration))
			result = "touchHold"
		elseif kind == "touchMove" then
			result = clientCall(s, idx, "setTouchMoveVector", tonumber(body.x) or 0, tonumber(body.z) or 0)
		elseif kind == "keyDown" then
			result = clientCall(s, idx, "keyDown", tostring(body.key))
		elseif kind == "keyUp" then
			result = clientCall(s, idx, "keyUp", tostring(body.key))
		elseif kind == "mouseMove" then
			result = clientCall(s, idx, "moveMouse", tonumber(body.x) or 0, tonumber(body.y) or 0)
		elseif kind == "clickGui" then
			result = clientCall(s, idx, "clickGui", tostring(body.guiPath))
		elseif kind == "textBox" then
			local client = (s.clients or {})[idx]
			local box = findGui(client, tostring(body.guiPath), "TextBox")
			if box == nil then
				return json(404, { error = "TextBox not found: " .. tostring(body.guiPath) })
			end
			box.Text = tostring(body.text or "")
			box.FocusLost:Fire(true)
			result = box.Text
		else
			return json(400, { error = "unknown input kind: " .. tostring(kind) })
		end
		return json(200, { ok = true, result = safe(result) })
	end

	local function routeEval(body: any)
		local view = tostring(body.view or state.view)
		local idx = clientIndex(view)
		if view ~= "" and view ~= "server" and idx == nil then
			return json(404, { ok = false, error = "no such view: " .. view, logs = {} })
		end
		local code = Server.prepareEval(tostring(body.code or ""))
		local s = state.sim
		local before, errorsBefore = #logsOf(s), #(field(s, "errors") or {})
		local packed, thrown
		if idx == nil then
			local ok, res = pcall(function()
				return table.pack(s:evalServer(code))
			end)
			if ok then
				packed = res
			else
				thrown = tostring(res)
			end
		else
			local client = (s.clients or {})[idx]
			if client == nil then
				return json(404, { ok = false, error = "no such view: " .. view, logs = {} })
			end
			local ok, res = pcall(function()
				return table.pack(client:eval(code))
			end)
			if ok then
				packed = res
			else
				thrown = tostring(res)
			end
		end
		local errors = field(s, "errors") or {}
		local errorText = thrown
		if errorText == nil and #errors > errorsBefore then
			errorText = tostring(errors[#errors].message or errors[#errors])
		end
		local parts = {}
		if packed and errorText == nil then
			for i = 1, packed.n do
				table.insert(parts, tostring(packed[i]))
			end
		end
		local logs = {}
		local all = logsOf(s)
		for i = before + 1, #all do
			table.insert(logs, normalizeLog(all[i]))
		end
		return json(200, {
			ok = errorText == nil,
			result = if #parts > 0 then table.concat(parts, "\t") else nil,
			error = errorText,
			logs = logs,
		})
	end

	local function handle(request: any)
		local method, path, query = request.method, request.path, request.query or {}
		if not isTrusted(request.headers) then
			return json(403, { error = "forbidden: the rbxsim API only accepts requests from its own page on localhost" })
		end
		if method == "OPTIONS" then
			return { status = 204, headers = JSON_HEADERS, body = "" }
		end

		if path == "/" or path == "/index.html" then
			local ok, html = pcall(fs.readFile, viewerPath)
			if not ok then
				return {
					status = 503,
					headers = { ["Content-Type"] = "text/plain; charset=utf-8" },
					body = "rbxsim viewer unavailable: could not read " .. viewerPath .. "\nREST API is still available under /api/*.",
				}
			end
			return {
				status = 200,
				headers = { ["Content-Type"] = "text/html; charset=utf-8", ["Cache-Control"] = "no-store" },
				body = html,
			}
		end

		local s = state.sim
		if method == "GET" then
			if path == "/api/capabilities" then
				return json(200, {
					version = opts.version or "0.9.0", mode = if studio then "studio" else "serve",
					project = s.projectName or projectRoot or "",
					features = {
						lighting = true, animations = true, pbr = true,
						importMesh = type(opts.onImportMesh) == "function", export = type(opts.onExport) == "function",
					},
				})
			elseif path == "/api/animations" or path == "/api/mesh-preview" then
				local vm, err, view = studioView(query.view)
				if err then return err end
				if path == "/api/mesh-preview" then return previewMesh(vm, query.id, opts.onMeshPreview) end
				return routeAnimations(vm, view)
			elseif path == "/api/preview-file" then
				return previewFile(previewDir, query.name)
			elseif path == "/api/state" then
				return routeState()
			elseif path == "/api/snapshot" then
				local view = viewFromQuery(query)
				if geomRequested(query) then
					local snap = Snapshot.attachGeomOverlay(Snapshot.capture(s, view), s, view)
					snap.parts = Json.array(snap.parts)
					return { status = 200, headers = JSON_HEADERS, body = Json.encode(snap) }
				end
				return { status = 200, headers = JSON_HEADERS, body = Snapshot.captureJson(s, view) }
			elseif path == "/api/tree" then
				return json(200, Snapshot.serializeTree(s, viewFromQuery(query), query.root, tonumber(query.depth)))
			elseif path == "/api/inspect" then
				return json(200, Snapshot.inspectInstance(s, viewFromQuery(query), tostring(query.id or "")))
			elseif path == "/api/logs" then
				return routeLogs(query)
			elseif path == "/api/audit" then
				local idx = clientIndex(viewFromQuery(query))
				if idx == nil then
					return json(200, {})
				end
				return json(200, safe(s:auditUI(idx)) or {})
			end
		elseif method == "POST" then
			local body = {}
			if request.body and #request.body > 0 then
				local ok, decoded = pcall(serde.decode, "json", request.body)
				if not ok or type(decoded) ~= "table" then
					return json(400, { error = "invalid JSON body" })
				end
				body = decoded
			end
			local allowed = JOB_FIELDS[path]
			if allowed then
				for key in body do
					if not allowed[key] then return problem(400, "Unknown property - " .. tostring(key)) end
				end
			end
			if path == "/api/lighting" then
				return routeLighting(s, body)
			elseif path == "/api/import-mesh" then
				local err = validateImport(body)
				if err then return err end
				return runJob("Mesh import", opts.onImportMesh, body)
			elseif path == "/api/anim-audit" or path == "/api/export" then
				local _, err, view = studioView(body.view)
				if err then return err end
				body.view = view
				if path == "/api/anim-audit" then return routeAnimAudit(s, body) end
				local invalid = validateExport(body)
				if invalid then return invalid end
				return runJob("Export", opts.onExport, body)
			elseif path == "/api/control" then
				return routeControl(body, query)
			elseif path == "/api/input" then
				return routeInput(body)
			elseif path == "/api/eval" then
				return routeEval(body)
			end
		end
		return json(404, { error = "not found: " .. tostring(method) .. " " .. tostring(path) })
	end

	local function guarded(request: any)
		local ok, res = pcall(handle, request)
		if ok then
			return res
		end
		return json(500, { error = tostring(res) })
	end

	---------------------------------------------------------------- bind
	local requested = opts.port or 0
	local serveHandle, port
	if requested ~= 0 then
		serveHandle = net.serve(requested, guarded)
		port = requested
	else
		local lastErr
		for _ = 1, 64 do
			local candidate = math.random(49152, 65000)
			local ok, res = pcall(net.serve, candidate, guarded)
			if ok then
				serveHandle, port = res, candidate
				break
			end
			lastErr = res
		end
		if serveHandle == nil then
			error("rbxsim server could not bind an ephemeral port: " .. tostring(lastErr))
		end
	end

	local url = string.format("http://127.0.0.1:%d", port)
	print("[rbxsim] viewer listening at " .. url)

	if type(opts.watchPaths) == "table" and #opts.watchPaths > 0 and type(opts.reboot) == "function" then
		state.watching = true
		local SKIP_DIR = { [".git"] = true, artifacts = true, node_modules = true, _preview = true }
		local function trackedFile(name: string): boolean
			if name == "sourcemap.json" then return false end
			return name:match("%.lua[u]?$") ~= nil
				or name:match("%.json$") ~= nil
				or name:match("%.rbxmx?$") ~= nil
				or name:match("%.obj$") ~= nil
				or name:match("%.mtl$") ~= nil
				or name:match("%.gltf$") ~= nil
				or name:match("%.glb$") ~= nil
		end
		local function walkFp(path: string, acc: { [string]: number })
			local okFile, isFile = pcall(fs.isFile, path)
			if okFile and isFile then
				local okMeta, meta = pcall(fs.metadata, path)
				if okMeta and meta then
					acc[path] = if meta.modifiedAt then meta.modifiedAt.unixTimestampMillis else 0
				end
				return
			end
			local okDir, isDir = pcall(fs.isDir, path)
			if not okDir or not isDir then return end
			local okList, entries = pcall(fs.readDir, path)
			if not okList or type(entries) ~= "table" then return end
			for _, name in entries do
				if SKIP_DIR[name] or name:sub(1, 1) == "." then continue end
				local child = path .. "/" .. name
				local okChildDir, isChildDir = pcall(fs.isDir, child)
				if trackedFile(name) or (okChildDir and isChildDir) then walkFp(child, acc) end
			end
		end
		local function scanFp()
			local acc = {}
			for _, p in opts.watchPaths do walkFp(p, acc) end
			return acc
		end
		local function changedPath(before, after)
			local first
			for _, files in {before,after} do
				for path in files do
					if before[path] ~= after[path] and (not first or path < first) then first = path end
				end
			end
			return first
		end
		local ready, initial = pcall(scanFp)
		if not ready then warn("[rbxsim] watch: " .. tostring(initial)) end
		local lastFp = if ready then initial else nil
		local function bootSyntaxError(sim: any): string?
			if type(sim) ~= "table" or type(sim.getErrors) ~= "function" then
				return nil
			end
			local okErrs, errs = pcall(function()
				return sim:getErrors()
			end)
			if not okErrs or type(errs) ~= "table" then
				return nil
			end
			for _, e in errs do
				local msg = if type(e) == "table" then tostring(e.message or "") else tostring(e or "")
				local trace = if type(e) == "table" then tostring(e.trace or "") else ""
				local lower = string.lower(msg)
				if
					string.find(lower, "syntax error", 1, true)
					or string.find(msg, "Expected ", 1, true)
					or string.find(msg, "Incomplete ", 1, true)
					or (msg ~= "" and trace == msg)
				then
					return msg
				end
			end
			return nil
		end
		local function poll()
			if activeJob then return end
			local nextFp = scanFp()
			local changed = lastFp and changedPath(lastFp,nextFp)
			lastFp = nextFp
			if not changed or state.stopped then return end
			state.lastChangedPath = changed:match("[^/\\]+$") or changed
			local t0 = os.clock()
			local ok, newSim = pcall(opts.reboot)
			state.lastReloadMs = (os.clock()-t0)*1000
			local synErr = if ok and newSim ~= nil then bootSyntaxError(newSim) else nil
			if ok and newSim ~= nil and synErr == nil then
				local old = state.sim
				local wasRunning = state.running
				generation += 1
				if old and field(old, "_cameraOverride") ~= nil and field(newSim, "_cameraOverride") == nil then
					newSim._cameraOverride = old._cameraOverride
				end
				state.sim = newSim
				applyViewportAndMode(newSim)
				syncView(newSim)
				pcall(function() old:destroy() end)
				state.reloadCount += 1
				state.lastReloadAt = os.time()
				state.lastReloadError = nil
				print(string.format("[rbxsim] reloaded (#%d)", state.reloadCount))
				if wasRunning then startLoop() end
			else
				if ok and newSim ~= nil and synErr ~= nil then
					pcall(function()
						newSim:destroy()
					end)
				end
				state.lastReloadError = synErr or tostring(newSim or "reload failed")
				warn("[rbxsim] reload failed: " .. state.lastReloadError)
			end
		end
		task.spawn(function()
			while not state.stopped do
				task.wait(opts.watchInterval or 0.6)
				if state.stopped then break end
				local ok, err = pcall(poll)
				if not ok then warn("[rbxsim] watch: " .. tostring(err)) end
			end
		end)
	end

	local result = { port = port, url = url, state = state }
	function result.play()
		if not state.running then
			state.running = true
			startLoop()
		end
	end
	function result.pause()
		state.running = false
		generation += 1
	end
	function result.stop()
		if state.stopped then
			return
		end
		state.stopped = true
		state.running = false
		generation += 1
		serveHandle.stop()
	end
	return result
end

return Server
