--!nonstrict
-- Snapshot: exports a SimWorld view (server / client:N) as the Contract B JSON structure
-- consumed by renderer/render.py and viewer/index.html. Capture never calls
-- GetDescendants() (only _rawDescendants()), so it cannot pollute sim:getProfile().
--
-- SimWorld surface assumed here (see src/cli.luau header for the full list):
--   sim.server / sim.clients[i]      view VMs: { game, workspace, playerGui?, guiLayout?, viewport?, guiInset?, player? }
--   sim:getVM(view)                  optional resolver (overrides the fields above)
--   sim._cameraOverride              { pos, lookAt, fov? } set by sim:setCamera
--   sim.scheduler                    Scheduler (clock()/frame)
--   sim:getLogs() / sim.logs         { t, severity, text }[]
--   sim:getErrors() / sim.errors     { t, text }[]
--   sim:getRemoteLog() / sim.remoteLog  { t, dir, player, remote, args }[]
--   sim:getHangingWaits()            pending waits
local serde = require("@lune/serde")
local roblox = require("@lune/roblox")
local Datatypes = require("../core/Datatypes")
local Json = require("../core/Json")
local Types = require("../core/Types")
local GuiLayout = require("../engine/GuiLayout")
local GeomAudit = require("../engine/GeomAudit")
local LightingSnapshot = require("./LightingSnapshot")
local MeshLoader = require("../engine/MeshLoader")

local Vector3, Vector2 = Datatypes.Vector3, Datatypes.Vector2
local CFrame = Datatypes.CFrame
local Snapshot = {}

local RECENT = 20

local basePartClassCache: { [string]: boolean } = {}
local highlightClassCache: { [string]: boolean } = {}
local beamClassCache: { [string]: boolean } = {}
local particleClassCache: { [string]: boolean } = {}
local billboardClassCache: { [string]: boolean } = {}
local wedgeClassCache: { [string]: boolean } = {}
local cornerWedgeClassCache: { [string]: boolean } = {}
local partClassCache: { [string]: boolean } = {}
local modelClassCache: { [string]: boolean } = {}
local guiObjectClassCache: { [string]: boolean } = {}
local surfaceGuiClassCache: { [string]: boolean } = {}
local surfaceLayout = GuiLayout.new() -- buildSurfaceDrawList is stateless

-- Cost bounds. Roblox itself displays at most 255 Highlights.
local MAX_BILLBOARDS, MAX_HIGHLIGHTS = 64, 255
local MAX_VIEWPORTS, MAX_VIEWPORT_PARTS, MAX_PARTS_IN_ALL_VIEWPORTS = 32, 256, 2048

local function cachedIsA(cache: { [string]: boolean }, className: string, target: string): boolean
	local v = cache[className]
	if v == nil then
		v = Types.isA(className, target)
		cache[className] = v
	end
	return v
end

---------------------------------------------------------------------------
-- Safe accessors
---------------------------------------------------------------------------

local function field(obj: any, key: string): any
	if obj == nil then
		return nil
	end
	local ok, value = pcall(function()
		return obj[key]
	end)
	if ok then
		return value
	end
	return nil
end

local function callMethod(obj: any, name: string, ...): any
	local fn = field(obj, name)
	if type(fn) == "function" then
		local ok, value = pcall(fn, obj, ...)
		if ok then
			return value
		end
	end
	return nil
end

local function arr3(v: any): { number }
	if v == nil then
		return { 0, 0, 0 }
	end
	return { v.X, v.Y, v.Z }
end

local function color3(c: any, default: { number }?): { number }
	if c ~= nil and Datatypes.typeof(c) == "Color3" then
		return { c.R, c.G, c.B }
	end
	return default or { 1, 1, 1 }
end

local function enumName(e: any, default: string): string
	if e == nil then
		return default
	end
	local n = field(e, "Name")
	if type(n) == "string" then
		return n
	end
	return default
end

-- First keypoint value of a NumberSequence/ColorSequence (or the raw value).
local function firstKeypoint(seq: any): any
	if seq == nil then
		return nil
	end
	local kps = field(seq, "Keypoints")
	if kps and kps[1] then
		return kps[1].Value
	end
	return seq
end

local function num(v: any, default: number): number
	if type(v) == "number" and v == v and v > -math.huge and v < math.huge then
		return v
	end
	return default
end

local function isA(inst: any, class: string): boolean
	local ok, res = pcall(function()
		return inst:IsA(class)
	end)
	return ok and res == true
end

local function fastIsA(inst: any, cache: { [string]: boolean }, target: string): boolean
	local cn = rawget(inst, "__className")
	if type(cn) == "string" then
		return cachedIsA(cache, cn, target)
	end
	return isA(inst, target)
end

local function simId(inst: any): string
	return tostring(rawget(inst, "__simId") or "")
end

local function rawDescendants(root: any): { any }
	if root == nil then
		return {}
	end
	local ok, list = pcall(function()
		return root:_rawDescendants()
	end)
	if ok and type(list) == "table" then
		return list
	end
	return {}
end

local function fullPath(inst: any): string
	local names = { tostring(inst.Name) }
	local node = inst.Parent
	while node and node.ClassName ~= "DataModel" do
		table.insert(names, 1, tostring(node.Name))
		node = node.Parent
	end
	return table.concat(names, ".")
end

local function cachedPath(inst: any, cache: { [any]: string }): string
	local hit = cache[inst]
	if hit ~= nil then
		return hit
	end
	local props = rawget(inst, "__props")
	local name = tostring(if props then props.Name else field(inst, "Name") or "")
	local parent = rawget(inst, "__parent")
	if parent == nil then
		parent = field(inst, "Parent")
	end
	local cn = parent and (rawget(parent, "__className") or field(parent, "ClassName"))
	local res = if parent and cn ~= "DataModel" then cachedPath(parent, cache) .. "." .. name else name
	cache[inst] = res
	return res
end

---------------------------------------------------------------------------
-- View resolution
---------------------------------------------------------------------------

function Snapshot.parseView(view: string?): (string, number?)
	if view == nil or view == "" or view == "server" then
		return "server", nil
	end
	local idx = string.match(view, "^client:(%d+)$")
	if idx then
		return "client", tonumber(idx)
	end
	return "server", nil
end

function Snapshot.defaultView(sim: any): string
	local clients = sim.clients
	if clients and #clients > 0 then
		return "client:1"
	end
	return "server"
end

function Snapshot.listViews(sim: any): { string }
	local views = { "server" }
	for i = 1, #(sim.clients or {}) do
		table.insert(views, "client:" .. i)
	end
	return views
end

function Snapshot.resolveVM(sim: any, view: string?): (any, string, number?)
	view = view or Snapshot.defaultView(sim)
	local kind, idx = Snapshot.parseView(view)
	local resolved = callMethod(sim, "getVM", view)
	if resolved then
		return resolved, kind, idx
	end
	if kind == "server" then
		return sim.server, kind, nil
	end
	return (sim.clients or {})[idx], kind, idx
end

local function gameOf(vm: any): any
	return field(vm, "game") or field(vm, "dataModel")
end

local function workspaceOf(vm: any): any
	local ws = field(vm, "workspace")
	if ws then
		return ws
	end
	local game = gameOf(vm)
	if game then
		local ok, found = pcall(function()
			return game:FindFirstChildOfClass("Workspace")
		end)
		if ok then
			return found
		end
	end
	return nil
end

local function playerGuiOf(vm: any): any
	local pg = field(vm, "playerGui")
	if pg then
		return pg
	end
	local player = field(vm, "player")
	if player then
		local ok, found = pcall(function()
			return player:FindFirstChildOfClass("PlayerGui")
		end)
		if ok then
			return found
		end
	end
	return nil
end

---------------------------------------------------------------------------
-- Logs
---------------------------------------------------------------------------

local function jsonString(v: any): string
	local ok, text = pcall(tostring, v)
	if not ok then
		return "<" .. type(v) .. ">"
	end
	-- Lune's JSON encoder rejects byte strings that aren't valid UTF-8.
	return if utf8.len(text) then text else "<non-UTF-8 string>"
end

local function jsonValue(v: any, level: number?): any
	level = level or 0
	local t = if type(v) == "table" and getmetatable(v) == nil then "table" else Datatypes.typeof(v)
	if v == nil or t == "boolean" then
		return v
	elseif t == "string" then
		return if utf8.len(v) then v else "<non-UTF-8 string>"
	elseif t == "number" then
		if v ~= v then
			return "nan"
		elseif v == math.huge then
			return "inf"
		elseif v == -math.huge then
			return "-inf"
		end
		return v
	elseif t == "Vector3" then
		return { x = v.X, y = v.Y, z = v.Z }
	elseif t == "Vector2" then
		return { x = v.X, y = v.Y }
	elseif t == "Color3" then
		return { r = v.R, g = v.G, b = v.B }
	elseif t == "UDim2" then
		return { v.X.Scale, v.X.Offset, v.Y.Scale, v.Y.Offset }
	elseif t == "UDim" then
		return { v.Scale, v.Offset }
	elseif t == "CFrame" then
		local p = v.Position
		return { pos = { p.X, p.Y, p.Z }, look = arr3(v.LookVector) }
	elseif t == "Instance" then
		return jsonString("<" .. v.ClassName .. "> " .. fullPath(v))
	elseif t == "table" then
		if level >= 4 or getmetatable(v) then
			return jsonString(v)
		end
		if #v > 0 then
			local list = {}
			for i = 1, math.min(#v, 64) do
				list[i] = jsonValue(v[i], level + 1)
			end
			return list
		end
		local out = {}
		local count = 0
		for k, val in v do
			count += 1
			if count > 32 then
				break
			end
			out[jsonString(k)] = jsonValue(val, level + 1)
		end
		return out
	end
	return jsonString(v)
end
Snapshot.jsonValue = jsonValue

local function listOf(sim: any, method: string, key: string): { any }
	local value = callMethod(sim, method)
	if type(value) ~= "table" then
		value = field(sim, key)
	end
	if type(value) ~= "table" then
		return {}
	end
	return value
end

local function recentJsonValues(list: { any }): { any }
	local out = {}
	for i = math.max(1, #list - RECENT + 1), #list do
		table.insert(out, jsonValue(list[i]))
	end
	return out
end

local function severityOf(entry: any): string
	if type(entry) ~= "table" then
		return "print"
	end
	return string.lower(tostring(entry.severity or entry.level or "print"))
end

function Snapshot.diagnostics(sim: any): any
	local errors, warns, prints = {}, {}, {}
	for _, entry in listOf(sim, "getLogs", "logs") do
		local sev = severityOf(entry)
		if sev == "error" then
			table.insert(errors, entry)
		elseif sev == "warn" or sev == "warning" then
			table.insert(warns, entry)
		else
			table.insert(prints, entry)
		end
	end
	local sessionErrors = listOf(sim, "getErrors", "errors")
	if #sessionErrors > 0 then
		errors = sessionErrors
	end
	local waiting = callMethod(sim, "getHangingWaits")
	if type(waiting) ~= "table" then
		waiting = {}
	end
	local safeWaiting = {}
	for _, w in recentJsonValues(waiting) do
		if type(w) == "table" then
			table.insert(safeWaiting, {
				parent = tostring(w.parent or ""),
				name = tostring(w.childName or w.name or ""),
				startedAt = w.startedAt,
				timeout = w.timeout,
				vmId = w.vmId and tostring(w.vmId) or nil,
			})
		else
			table.insert(safeWaiting, tostring(w))
		end
	end
	return {
		errors = recentJsonValues(errors),
		warns = recentJsonValues(warns),
		prints = recentJsonValues(prints),
		remotes = recentJsonValues(listOf(sim, "getRemoteTraffic", "remoteLog")),
		waiting = safeWaiting,
	}
end

function Snapshot.errorCount(sim: any): number
	local sessionErrors = listOf(sim, "getErrors", "errors")
	if #sessionErrors > 0 then
		return #sessionErrors
	end
	local n = 0
	for _, entry in listOf(sim, "getLogs", "logs") do
		if severityOf(entry) == "error" then
			n += 1
		end
	end
	return n
end

---------------------------------------------------------------------------
-- Capture
---------------------------------------------------------------------------

local function cameraFrom(cf: any, fov: any): any
	return {
		pos = arr3(cf.Position),
		right = arr3(cf.RightVector),
		up = arr3(cf.UpVector),
		look = arr3(cf.LookVector),
		fov = num(fov, 70),
	}
end

local function cameraInfo(sim: any, vm: any, ws: any, cameraOverride: any?): (any, any)
	local override = cameraOverride or field(sim, "_cameraOverride")
	if type(override) == "table" and override.pos and override.lookAt then
		return cameraFrom(CFrame.lookAt(override.pos, override.lookAt), override.fov), nil
	end
	local cam = ws and field(ws, "CurrentCamera")
	if cam then
		return cameraFrom(cam.CFrame, field(cam, "FieldOfView")), cam
	end
	return {
		pos = { 0, 10, 20 },
		right = { 1, 0, 0 },
		up = { 0, 1, 0 },
		look = { 0, 0, -1 },
		fov = 70,
	}, nil
end

local function lightingInfo(vm: any): any
	return LightingSnapshot.capture(vm)
end

local function shapeOf(inst: any): string
	if isA(inst, "WedgePart") then
		return "Wedge"
	elseif isA(inst, "CornerWedgePart") then
		return "CornerWedge"
	elseif isA(inst, "Part") then
		local name = enumName(field(inst, "Shape"), "Block")
		if name == "Ball" or name == "Cylinder" or name == "Wedge" or name == "CornerWedge" then
			return name
		end
	end
	return "Block"
end

local function shapeOfFast(inst: any, cn: string?, props: any): string
	if cn then
		if cachedIsA(wedgeClassCache, cn, "WedgePart") then
			return "Wedge"
		elseif cachedIsA(cornerWedgeClassCache, cn, "CornerWedgePart") then
			return "CornerWedge"
		elseif cachedIsA(partClassCache, cn, "Part") then
			local name = enumName(props and props.Shape, "Block")
			if name == "Ball" or name == "Cylinder" or name == "Wedge" or name == "CornerWedge" then
				return name
			end
		end
		return "Block"
	end
	return shapeOf(inst)
end

local function worldPosOf(inst: any): any?
	if inst == nil then
		return nil
	end
	if fastIsA(inst, basePartClassCache, "BasePart") then
		local props = rawget(inst, "__props")
		return if props and props.Position then props.Position else inst.Position
	elseif isA(inst, "Attachment") then
		return field(inst, "WorldPosition")
	end
	return nil
end

local function collectFx(descendants: { any }): any
	local beams, emitters = {}, {}
	local highlights = 0
	for _, inst in descendants do
		if fastIsA(inst, beamClassCache, "Beam") then
			if field(inst, "Enabled") ~= false then
				local a0, a1 = field(inst, "Attachment0"), field(inst, "Attachment1")
				if a0 and a1 then
					local pa, pb = worldPosOf(a0), worldPosOf(a1)
					if pa and pb then
						table.insert(beams, {
							from = arr3(pa),
							to = arr3(pb),
							width = num(field(inst, "Width0"), 1),
							color = color3(firstKeypoint(field(inst, "Color")), { 1, 1, 1 }),
							transparency = num(firstKeypoint(field(inst, "Transparency")), 0),
						})
					end
				end
			end
		elseif fastIsA(inst, particleClassCache, "ParticleEmitter") then
			local emitted = num(rawget(inst, "__emitted"), 0)
			if field(inst, "Enabled") == true or emitted > 0 then
				local parent = rawget(inst, "__parent") or inst.Parent
				local pos = worldPosOf(parent)
				if pos then
					local size = num(firstKeypoint(field(inst, "Size")), 1)
					local count = emitted
					if count <= 0 then
						count = math.max(1, math.ceil(num(field(inst, "Rate"), 20) * 0.1))
					end
					table.insert(emitters, {
						pos = arr3(pos),
						radius = math.max(0.5, size * 2),
						color = color3(firstKeypoint(field(inst, "Color")), { 1, 1, 1 }),
						transparency = num(firstKeypoint(field(inst, "Transparency")), 0),
						count = math.min(count, 64),
					})
				end
			end
		elseif fastIsA(inst, highlightClassCache, "Highlight") and field(inst, "Enabled") ~= false then
			highlights += 1
		end
	end
	-- Contract B used fx.particles for the static emitter proxies.
	return { beams = beams, emitters = emitters, particles = emitters }, highlights
end

local function liveParticleData(engine)
	local live = callMethod(engine, "getSnapshotData")
	return if type(live) == "table" then live else nil
end

-- Each VM owns its particles. The world pool belongs to the server only, so a
-- client view never shows server or sibling-client effects.
local function particleEngineOf(sim, vm)
	local engine = field(vm, "particles")
	if engine == nil and vm == field(sim, "server") then
		engine = field(sim, "particles")
	end
	return engine
end

local function countParticleData(live, emitters, highlights)
	return {
		particles = if live then #(live.particles or {}) else 0,
		trails = if live then #(live.trails or {}) else 0,
		blasts = if live then #(live.blasts or {}) else 0,
		emitters = emitters,
		highlights = highlights,
		simulated = live ~= nil,
	}
end

function Snapshot.particleStats(sim: any, view: string?): any
	local vm = Snapshot.resolveVM(sim, view)
	local highlights, emitters = 0, 0
	local engine = particleEngineOf(sim, vm)
	local stats = callMethod(engine, "getStats")
	for _, inst in rawDescendants(workspaceOf(vm)) do
		local class = rawget(inst, "__className")
		if class == "Highlight" and field(inst, "Enabled") ~= false then
			highlights += 1
		elseif not stats and class == "ParticleEmitter"
			and (field(inst, "Enabled") == true or num(rawget(inst, "__emitted"), 0) > 0)
			and worldPosOf(rawget(inst, "__parent")) then
			emitters += 1
		end
	end
	if type(stats) == "table" then
		return {
			particles = stats.activeParticles or 0, trails = stats.activeTrails or 0, blasts = stats.activeBlasts or 0,
			emitters = stats.activeEmitters or 0, highlights = highlights, simulated = true,
		}
	end
	return countParticleData(liveParticleData(engine), emitters, highlights)
end

-- Each billboard's descendants are laid out by the real GUI layout in a canvas of the
-- billboard's on-screen pixel size (Size scale = studs, offset = pixels).
local function collectBillboards(ws: any, descendants, playerDescendants, camera: any, viewportHeight: number)
	local out = {}
	local eye = Vector3.new(table.unpack(camera.pos))
	local look = Vector3.new(table.unpack(camera.look))
	local right = Vector3.new(table.unpack(camera.right))
	local up = Vector3.new(table.unpack(camera.up))
	local studPixels = viewportHeight / (2 * math.tan(math.rad(camera.fov) / 2)) -- at depth 1
	for _, list in { descendants, playerDescendants } do
		for _, inst in list do
			if not fastIsA(inst, billboardClassCache, "BillboardGui") or field(inst, "Enabled") == false then
				continue
			end
			local adornee = field(inst, "Adornee") or rawget(inst, "__parent")
			local pos = adornee and callMethod(adornee, "IsDescendantOf", ws) and worldPosOf(adornee)
			local size = field(inst, "Size")
			if not pos or not size then
				continue
			end
			pos += field(inst, "StudsOffsetWorldSpace") or Vector3.zero
			local studsOffset = field(inst, "StudsOffset") or Vector3.zero
			-- Where it is drawn: StudsOffset is relative to the camera. MaxDistance measures to here too.
			local drawn = pos + right * studsOffset.X + up * studsOffset.Y - look * studsOffset.Z - eye
			local depth = drawn:Dot(look)
			local maxDistance = num(field(inst, "MaxDistance"), 0)
			if depth < 0.1 or (maxDistance > 0 and drawn.Magnitude > maxDistance) then
				continue
			end
			local scale = studPixels / depth
			local width = math.min(2048, math.round(size.X.Offset + size.X.Scale * scale))
			local height = math.min(2048, math.round(size.Y.Offset + size.Y.Scale * scale))
			if width < 1 or height < 1 then
				continue
			end
			local items = surfaceLayout:buildSurfaceDrawList(inst, Vector2.new(width, height))
			if #items == 0 then
				continue
			end
			local sizeOffset = field(inst, "SizeOffset")
			table.insert(out, {
				pos = arr3(pos),
				studsOffset = arr3(studsOffset),
				sizeOffset = if sizeOffset then { sizeOffset.X, sizeOffset.Y } else nil,
				maxDistance = if maxDistance > 0 then maxDistance else nil,
				alwaysOnTop = field(inst, "AlwaysOnTop") == true,
				canvasSize = { width, height },
				items = items,
			})
			if #out == MAX_BILLBOARDS then
				return out
			end
		end
	end
	return out
end

local function collectLights(descendants, camera)
	local ranked = {}
	for _, inst in descendants do
		local kind = rawget(inst, "__className")
		if kind ~= "PointLight" and kind ~= "SpotLight" and kind ~= "SurfaceLight" then
			continue
		end
		local range, brightness = num(field(inst, "Range"), 0), num(field(inst, "Brightness"), 0)
		if field(inst, "Enabled") == false or range <= 0 or brightness <= 0 then
			continue
		end
		local parent = rawget(inst, "__parent")
		local pos = worldPosOf(parent)
		if not pos then
			continue
		end
		local dir
		if kind ~= "PointLight" then
			local cf = field(parent, "WorldCFrame") or field(parent, "CFrame")
			if cf then
				local face = enumName(field(inst, "Face"), "Front")
				local normal = if face == "Back" then -cf.LookVector
					elseif face == "Right" then cf.RightVector elseif face == "Left" then -cf.RightVector
					elseif face == "Top" then cf.UpVector elseif face == "Bottom" then -cf.UpVector
					else cf.LookVector
				dir = arr3(normal)
				if fastIsA(parent, basePartClassCache, "BasePart") then
					local size = parent.Size
					local extent = if face == "Right" or face == "Left" then size.X
						elseif face == "Top" or face == "Bottom" then size.Y else size.Z
					pos += normal * (extent * 0.5)
				end
			end
		end
		local px, py, pz = pos.X - camera.pos[1], pos.Y - camera.pos[2], pos.Z - camera.pos[3]
		table.insert(ranked, {
			score = brightness * range / (range + math.sqrt(px * px + py * py + pz * pz)),
			order = #ranked + 1,
			light = {
				kind = kind, pos = arr3(pos), dir = dir, color = color3(field(inst, "Color")),
				range = range, brightness = brightness,
				angle = if dir then num(field(inst, "Angle"), 90) else nil,
				shadows = field(inst, "Shadows") == true,
			},
		})
	end
	table.sort(ranked, function(a, b)
		return if a.score == b.score then a.order < b.order else a.score > b.score
	end)
	local out = {}
	for i = 1, math.min(64, #ranked) do
		out[i] = ranked[i].light
	end
	return out
end

-- World corners {tl, tr, br, bl} as seen from outside the face: (tr-tl) x (bl-tl) == -normal.
local function faceCorners(cf: any, size: any, face: string): { any }
	local r, u, l = cf.RightVector, cf.UpVector, cf.LookVector
	local hx, hy, hz = size.X * 0.5, size.Y * 0.5, size.Z * 0.5
	local n, right, down -- outward offset, canvas +U half-extent, canvas +V half-extent
	if face == "Back" then
		n, right, down = l * -hz, r * hx, u * -hy
	elseif face == "Right" then
		n, right, down = r * hx, l * hz, u * -hy
	elseif face == "Left" then
		n, right, down = r * -hx, l * -hz, u * -hy
	elseif face == "Top" then
		n, right, down = u * hy, r * hx, l * -hz
	elseif face == "Bottom" then
		n, right, down = u * -hy, r * hx, l * hz
	else -- Front
		n, right, down = l * hz, r * -hx, u * -hy
	end
	local c = cf.Position + n
	return { c - right - down, c + right - down, c + right + down, c - right + down }
end

local function surfaceCanvasSize(inst: any, size: any, face: string): any
	local mode = enumName(field(inst, "SizingMode"), "FixedSize")
	if mode == "PixelsPerStud" then
		local pps = math.max(1, num(field(inst, "PixelsPerStud"), 50))
		local sw, sh
		if face == "Right" or face == "Left" then
			sw, sh = size.Z, size.Y
		elseif face == "Top" or face == "Bottom" then
			sw, sh = size.X, size.Z
		else
			sw, sh = size.X, size.Y
		end
		return Vector2.new(math.max(1, math.round(sw * pps)), math.max(1, math.round(sh * pps)))
	end
	return field(inst, "CanvasSize") or Vector2.new(800, 600)
end

local function collectSurfaceGuis(ws: any, wsDescendants: { any }, guiDescendants: { any }): { any }
	local out, seen = {}, {}
	if ws == nil then
		return out
	end
	for _, list in { wsDescendants, guiDescendants } do
		for _, inst in list do
			if seen[inst] or not fastIsA(inst, surfaceGuiClassCache, "SurfaceGui") then
				continue
			end
			seen[inst] = true
			if field(inst, "Enabled") == false then
				continue
			end
			local adornee = field(inst, "Adornee") or rawget(inst, "__parent") or field(inst, "Parent")
			if not (adornee and fastIsA(adornee, basePartClassCache, "BasePart") and callMethod(adornee, "IsDescendantOf", ws)) then
				continue
			end
			local face = enumName(field(inst, "Face"), "Front")
			local canvas = surfaceCanvasSize(inst, adornee.Size, face)
			local corners = faceCorners(adornee.CFrame, adornee.Size, face)
			table.insert(out, {
				id = simId(inst),
				path = fullPath(inst),
				adorneePath = fullPath(adornee),
				face = face,
				canvasSize = { canvas.X, canvas.Y },
				alwaysOnTop = field(inst, "AlwaysOnTop") == true,
				zOffset = num(field(inst, "ZOffset"), 0),
				corners = { arr3(corners[1]), arr3(corners[2]), arr3(corners[3]), arr3(corners[4]) },
				items = surfaceLayout:buildSurfaceDrawList(inst, canvas),
			})
		end
	end
	return out
end

local notableMaterials = {
	Neon = true, Wood = true, WoodPlanks = true, Grass = true, LeafyGrass = true,
	Brick = true, Cobblestone = true, Slate = true, Metal = true, DiamondPlate = true,
	Glass = true, ForceField = true, Ice = true, Sand = true, Snow = true,
	Granite = true, Concrete = true, Pavement = true,
}
local primitiveMeshes = { Sphere = true, Cylinder = true, SpecialCylinder = true, Wedge = true, Head = true, Brick = true }

local function partPbr(inst, surface, texture)
	local attributes = rawget(inst, "__attributes")
	local metallic = attributes and num(attributes.rbxsim_metallic, nil)
	local roughness = attributes and num(attributes.rbxsim_roughness, nil)
	if rawget(inst, "__className") == "MeshPart" then
		texture = inst:_rawGet("TextureID")
	end
	if not surface and not metallic and not roughness and (not texture or texture == "") then return nil end
	local pbr = {}
	if surface then
		local props = rawget(surface, "__props")
		pbr.colorMap = MeshLoader.snapshotTexture(inst, props.ColorMap)
		pbr.normalMap = MeshLoader.snapshotTexture(inst, props.NormalMap)
		pbr.metalnessMap = MeshLoader.snapshotTexture(inst, props.MetalnessMap)
		pbr.roughnessMap = MeshLoader.snapshotTexture(inst, props.RoughnessMap)
		if props.Color then pbr.color = color3(props.Color) end
		if props.AlphaMode then
			pbr.alphaMode = if type(props.AlphaMode) == "string" then props.AlphaMode else enumName(props.AlphaMode, "Overlay")
		end
	end
	if not pbr.colorMap and texture then pbr.colorMap = MeshLoader.snapshotTexture(inst, texture) end
	if metallic then pbr.metallic = math.clamp(metallic, 0, 1) end
	if roughness then pbr.roughness = math.clamp(roughness, 0, 1) end
	return if next(pbr) then pbr else nil
end

local function partDetails(inst, size)
	local mesh, visualSize, meshOffset, decals, fileMesh, surface, texture
	for _, child in rawget(inst, "__children") or {} do
		local class = rawget(child, "__className")
		if (class == "SpecialMesh" or class == "CylinderMesh" or class == "BlockMesh") and not mesh then
			local scale = field(child, "Scale") or Vector3.one
			local offset = field(child, "Offset")
			local kind
			if class == "CylinderMesh" then
				kind = "Cylinder"
			elseif class == "BlockMesh" then
				kind = "Brick"
			else
				texture = child:_rawGet("TextureId")
				kind = enumName(field(child, "MeshType"), "Head")
				if kind == "Cylinder" then
					kind = "SpecialCylinder"
				elseif kind == "FileMesh" then
					fileMesh = child
				end
			end
			mesh = { kind = kind, scale = arr3(scale) }
			if offset and (offset.X ~= 0 or offset.Y ~= 0 or offset.Z ~= 0) then
				meshOffset = offset
			end
			if primitiveMeshes[kind] then
				visualSize = arr3(size * scale)
			end
		elseif class == "SurfaceAppearance" and not surface then
			surface = child
		elseif (class == "Decal" or class == "Texture") and (not decals or #decals < 6) then
			local transparency = num(field(child, "Transparency"), 0)
			if transparency < 0.95 then
				decals = decals or {}
				table.insert(decals, {
					face = enumName(field(child, "Face"), "Front"),
					color = color3(field(child, "Color3")),
					alpha = 1 - transparency,
				})
			end
		end
	end
	if fileMesh or not mesh then
		local loaded, box, offset = MeshLoader.snapshotMesh(inst, size, nil, fileMesh)
		if loaded then
			mesh, visualSize = loaded, box and arr3(box)
			meshOffset = if offset and (offset.X ~= 0 or offset.Y ~= 0 or offset.Z ~= 0) then offset else nil
		end
	end
	return mesh, visualSize, decals, meshOffset, partPbr(inst, surface, texture)
end

local function drawnPart(inst: any): (number?, any, any, any)
	local cn = rawget(inst, "__className")
	local isBasePart = if type(cn) == "string"
		then (cn ~= "Terrain" and cachedIsA(basePartClassCache, cn, "BasePart"))
		else (inst.ClassName ~= "Terrain" and isA(inst, "BasePart"))
	if not isBasePart then return nil end
	local props = rawget(inst, "__props")
	local transparency = num(if props then props.Transparency else field(inst, "Transparency"), 0)
	if transparency >= 1 then return nil end
	local cf = if props and props.CFrame then props.CFrame else inst.CFrame
	local size = if props and props.Size then props.Size else inst.Size
	if not cf or not size then return nil end
	local x, y, z, a, b, c, d, e, f, g, h, i = cf:GetComponents()
	local finite = x + y + z + a + b + c + d + e + f + g + h + i + size.X + size.Y + size.Z
	if finite - finite ~= 0 then return nil end
	return transparency, props, cf, size
end

local function castShadow(inst: any, props: any): boolean?
	local value
	if props then value = props.CastShadow else value = field(inst, "CastShadow") end
	return if value == false then false else nil
end

local function collectParts(wsDescendants: { any }): { any }
	local pathCache: { [any]: string } = {}
	local out = {}
	for _, inst in wsDescendants do
		local transparency, props, cf, size = drawnPart(inst)
		if transparency then
			local pos = cf.Position
			local rv = cf.RightVector
			local uv = cf.UpVector
			local lv = cf.LookVector
			local material = enumName(if props then props.Material else field(inst, "Material"), "Plastic")
			local mesh, visualSize, decals, meshOffset, pbr = partDetails(inst, size)
			if meshOffset then
				pos = pos + rv * meshOffset.X + uv * meshOffset.Y - lv * meshOffset.Z
			end
			table.insert(out, {
				id = simId(inst),
				name = tostring(if props then props.Name else inst.Name),
				path = cachedPath(inst, pathCache),
				shape = shapeOfFast(inst, rawget(inst, "__className"), props),
				pos = { pos.X, pos.Y, pos.Z },
				right = { rv.X, rv.Y, rv.Z },
				up = { uv.X, uv.Y, uv.Z },
				look = { lv.X, lv.Y, lv.Z },
				size = { size.X, size.Y, size.Z },
				color = color3(if props then props.Color else field(inst, "Color"), { 0.64, 0.64, 0.64 }),
				transparency = transparency,
				material = material,
				mat = if notableMaterials[material] then material else nil,
				mesh = mesh,
				pbr = pbr,
				visualSize = visualSize,
				decals = decals,
				castShadow = castShadow(inst, props),
			})
		end
	end
	return out
end

local PART_BYTES = 22 * 8
local shapeCodes = { Block = 0, Ball = 1, Cylinder = 2, Wedge = 3, CornerWedge = 4 }

local function packParts(descendants: { any }): (any, string?)
	local rows = buffer.create(#descendants * PART_BYTES)
	local materials, codes, details = {}, {}, {}
	local count, sum = 0, 0
	for _, inst in descendants do
		local transparency, props, cf, size = drawnPart(inst)
		if transparency then
			local x, y, z, a, b, c, d, e, f, g, h, i = cf:GetComponents()
			local mesh, visualSize, decals, meshOffset, pbr = partDetails(inst, size)
			if meshOffset then
				local pos = cf.Position + cf.RightVector * meshOffset.X + cf.UpVector * meshOffset.Y - cf.LookVector * meshOffset.Z
				x, y, z = pos.X, pos.Y, pos.Z
			end
			local sx, sy, sz = size.X, size.Y, size.Z
			local color = if props then props.Color else field(inst, "Color")
			local red, green, blue = 0.64, 0.64, 0.64
			if color ~= nil and Datatypes.typeof(color) == "Color3" then
				red, green, blue = color.R, color.G, color.B
			end
			local material = if props then props.Material else field(inst, "Material")
			local code = codes[material or 0]
			if not code then
				code = #materials
				codes[material or 0] = code
				table.insert(materials, enumName(material, "Plastic"))
			end
			local at = count * PART_BYTES
			buffer.writef64(rows, at, x)
			buffer.writef64(rows, at + 8, y)
			buffer.writef64(rows, at + 16, z)
			buffer.writef64(rows, at + 24, sx)
			buffer.writef64(rows, at + 32, sy)
			buffer.writef64(rows, at + 40, sz)
			buffer.writef64(rows, at + 48, a)
			buffer.writef64(rows, at + 56, d)
			buffer.writef64(rows, at + 64, g)
			buffer.writef64(rows, at + 72, b)
			buffer.writef64(rows, at + 80, e)
			buffer.writef64(rows, at + 88, h)
			buffer.writef64(rows, at + 96, -c)
			buffer.writef64(rows, at + 104, -f)
			buffer.writef64(rows, at + 112, -i)
			buffer.writef64(rows, at + 120, red)
			buffer.writef64(rows, at + 128, green)
			buffer.writef64(rows, at + 136, blue)
			buffer.writef64(rows, at + 144, transparency)
			buffer.writef64(rows, at + 152, shapeCodes[shapeOfFast(inst, rawget(inst, "__className"), props)])
			buffer.writef64(rows, at + 160, code)
			buffer.writef64(rows, at + 168, rawget(inst, "__simId") or -1)
			sum += x + y + z + a + b + c + d + e + f + g + h + i + sx + sy + sz + red + green + blue
			local casts = castShadow(inst, props)
			if mesh or pbr or decals or casts == false then
				details[tostring(count)] = { mesh = mesh, pbr = pbr, visualSize = visualSize, decals = decals, castShadow = casts }
			end
			count += 1
		end
	end
	if sum - sum ~= 0 then return nil end
	return { count = count, materials = materials, details = details }, buffer.readstring(rows, 0, count * PART_BYTES)
end

-- Each VM owns its cache. A parent or ancestor name change can affect several
-- paths.
local partFields = {CFrame=true, Position=true, Orientation=true, Rotation=true, Size=true,
	Shape=true, Color=true, BrickColor=true, Transparency=true, Material=true, CastShadow=true,
	MeshId=true, MeshSize=true, DoubleSided=true, TextureID=true}
local meshAttributes = {rbxsim_mesh=true, rbxsim_submesh=true, rbxsim_metallic=true, rbxsim_roughness=true}
local detailFields = {
	SpecialMesh = {MeshType=true, Scale=true, Offset=true, MeshId=true, TextureId=true},
	SurfaceAppearance = {ColorMap=true, NormalMap=true, MetalnessMap=true, RoughnessMap=true, Color=true, AlphaMode=true},
	Decal = {Face=true, Color3=true, Transparency=true},
	Texture = {Face=true, Color3=true, Transparency=true},
}

local function partChunks(ws, descendants)
	local ctx = ws and rawget(ws,"__ctx")
	if not ctx or not ctx.vm then return serde.encode("json",collectParts(descendants)) end
	local cache = ctx.snapshotChunks
	if not cache then
		cache = {chunks={}, byId={}}
		ctx.snapshotChunks = cache
		ctx.snapshotMutation = function(kind,obj,key,old)
			if kind=="parent" then
				if (key and (key==ws or key:IsDescendantOf(ws))) or (old and (old==ws or old:IsDescendantOf(ws))) then
					ctx.snapshotChunks = nil
					ctx.snapshotMutation = nil
				end
			elseif kind=="attr" then
				local chunk = meshAttributes[key] and cache.byId[obj.__simId]
				if chunk then chunk.json=nil end
			elseif kind=="prop" then
				if key=="Name" and (obj==ws or obj:IsDescendantOf(ws)) then
					for _,chunk in cache.chunks do chunk.json=nil end
				else
					local details = detailFields[obj.__className]
					local owner = if details and details[key] then rawget(obj, "__parent") elseif partFields[key] then obj else nil
					local chunk = owner and cache.byId[owner.__simId]
					if chunk then chunk.json=nil end
				end
			end
		end
		local chunk
		for _,inst in descendants do
			local cn = rawget(inst,"__className")
			if cn and cn~="Terrain" and cachedIsA(basePartClassCache,cn,"BasePart") then
				if not chunk or #chunk.parts==128 then
					chunk = {parts={},frames={}}
					table.insert(cache.chunks,chunk)
				end
				table.insert(chunk.parts,inst)
				cache.byId[inst.__simId] = chunk
			end
		end
	end
	local fragments = {}
	for _,chunk in cache.chunks do
		-- BulkMoveTo can silently update CFrame without a mutation notification.
		for i,part in chunk.parts do
			if rawget(part,"__contentObject") then chunk.json = nil end
			local cf = part.__props.CFrame
			if not rawequal(chunk.frames[i],cf) then
				chunk.frames[i] = cf
				chunk.json = nil
			end
		end
		if not chunk.json then
			local parts = collectParts(chunk.parts)
			chunk.json = if #parts>0 then serde.encode("json",parts):sub(2,-2) else ""
		end
		if chunk.json~="" then table.insert(fragments,chunk.json) end
	end
	if #fragments==0 then return serde.encode("json",{}) end
	return "[" .. table.concat(fragments,",") .. "]"
end

-- Enabled Highlights with the ids of the parts they cover; a part keeps its first Highlight.
local function collectHighlights(wsDescendants: { any }, guiDescendants: { any }): { any }
	local out, claimed = {}, {}
	for _, list in { wsDescendants, guiDescendants } do
		for _, inst in list do
			if not fastIsA(inst, highlightClassCache, "Highlight") or field(inst, "Enabled") == false then
				continue
			end
			local target = field(inst, "Adornee") or rawget(inst, "__parent")
			local fillTransparency = num(field(inst, "FillTransparency"), 0.5)
			local outlineTransparency = num(field(inst, "OutlineTransparency"), 0)
			if not target or (fillTransparency >= 1 and outlineTransparency >= 1)
				or not (fastIsA(target, modelClassCache, "Model") or fastIsA(target, basePartClassCache, "BasePart")) then
				continue
			end
			local covered = table.clone(rawDescendants(target))
			table.insert(covered, target)
			local parts = {}
			for _, part in covered do
				if not claimed[part] and fastIsA(part, basePartClassCache, "BasePart") then
					claimed[part] = true
					table.insert(parts, simId(part))
				end
			end
			if #parts > 0 then
				table.insert(out, {
					fill = color3(field(inst, "FillColor"), { 1, 0, 0 }),
					fillTransparency = fillTransparency,
					outline = color3(field(inst, "OutlineColor"), { 1, 1, 1 }),
					outlineTransparency = outlineTransparency,
					alwaysOnTop = enumName(field(inst, "DepthMode"), "AlwaysOnTop") ~= "Occluded",
					parts = parts,
				})
				if #out == MAX_HIGHLIGHTS then
					return out
				end
			end
		end
	end
	return out
end

-- The 3D scene inside a ViewportFrame, seen by its CurrentCamera (nil draws nothing).
local function viewportScene(frame: any, partLimit: number): any
	local camera = field(frame, "CurrentCamera")
	if not camera then
		return nil
	end
	local baseParts = {}
	for _, inst in rawDescendants(frame) do
		if #baseParts >= partLimit then
			break
		end
		if fastIsA(inst, basePartClassCache, "BasePart") then
			table.insert(baseParts, inst)
		end
	end
	local parts = collectParts(baseParts)
	if #parts == 0 then
		return nil
	end
	return {
		camera = cameraFrom(camera.CFrame, field(camera, "FieldOfView")),
		parts = parts,
		ambient = color3(field(frame, "Ambient"), { 0.78, 0.78, 0.78 }),
		lightColor = color3(field(frame, "LightColor"), { 0.55, 0.55, 0.55 }),
		lightDirection = arr3(field(frame, "LightDirection") or Vector3.new(-1, -1, -1)),
		imageColor = color3(field(frame, "ImageColor3")),
		imageTransparency = num(field(frame, "ImageTransparency"), 0),
	}
end

-- Adds `viewport3d` to the draw items that are ViewportFrames under one of `roots`.
local function attachViewports(lists: { { any } }, roots: { any })
	local wanted, count = {}, 0
	for _, items in lists do
		for _, item in items do
			if item.className == "ViewportFrame" and count < MAX_VIEWPORTS then
				wanted[item.id] = item
				count += 1
			end
		end
	end
	local budget = MAX_PARTS_IN_ALL_VIEWPORTS
	for _, root in roots do
		if count == 0 then
			return
		end
		for _, inst in rawDescendants(root) do
			local item = wanted[simId(inst)]
			if item and rawget(inst, "__className") == "ViewportFrame" then
				local scene = viewportScene(inst, math.min(MAX_VIEWPORT_PARTS, budget))
				if scene then
					budget -= #scene.parts
				end
				item.viewport3d = scene
				wanted[simId(inst)] = nil
				count -= 1
			end
		end
	end
end

local fxCache: { [string]: boolean } = {}
local function fxInstances(descendants: { any }): { any }
	local out = {}
	for _, inst in descendants do
		local cn = rawget(inst, "__className")
		local wanted = fxCache[cn]
		if wanted == nil then
			wanted = Types.isA(cn, "Beam") or Types.isA(cn, "ParticleEmitter") or Types.isA(cn, "Highlight")
				or Types.isA(cn, "BillboardGui") or Types.isA(cn, "SurfaceGui")
			fxCache[cn] = wanted
		end
		if wanted then
			table.insert(out, inst)
		end
	end
	return out
end

local function capture(sim: any, view: string?, partsOf: (any, { any }) -> any, cameraOverride: any?): any
	view = view or Snapshot.defaultView(sim)
	local vm, kind, idx = Snapshot.resolveVM(sim, view)
	local ws = workspaceOf(vm)
	local wsDescendants = rawDescendants(ws)
	local camera, camInst = cameraInfo(sim, vm, ws, cameraOverride)
	local scheduler = field(sim, "scheduler")

	local viewport = field(vm, "viewport") or (camInst and field(camInst, "ViewportSize"))
	local vw = viewport and num(viewport.X, 1280) or 1280
	local vh = viewport and num(viewport.Y, 720) or 720

	local gui = {}
	local playerGui = if kind == "client" then playerGuiOf(vm) else nil
	if kind == "client" and vm then
		local layout = field(vm, "layout") or field(vm, "guiLayout")
		if layout and playerGui then
			local ok, list = pcall(function()
				return layout:buildDrawList(playerGui, Vector2.new(vw, vh), field(vm, "guiInset"))
			end)
			if ok and type(list) == "table" then
				gui = list
			end
		end
	end

	local instanceCount
	local services = field(vm, "services")
	local stats = services and field(services, "Stats")
	local rawStats = stats and rawget(stats, "__props")
	if rawStats and type(rawStats.InstanceCount) == "number" then
		instanceCount = rawStats.InstanceCount
	else
		instanceCount = #rawDescendants(gameOf(vm))
	end
	local simTime = scheduler and field(scheduler, "now") or 0
	local frame = scheduler and field(scheduler, "frame") or 0
	local wsFx = fxInstances(wsDescendants)
	local guiFx = fxInstances(rawDescendants(playerGui))
	local fx, highlightCount = collectFx(wsFx)
	fx.billboards = collectBillboards(ws, wsFx, guiFx, camera, vh)
	fx.surfaceGuis = collectSurfaceGuis(ws, wsFx, guiFx)
	fx.highlights = collectHighlights(wsFx, guiFx)
	local itemLists = { gui }
	for _, list in { fx.billboards, fx.surfaceGuis } do
		for _, surface in list do
			table.insert(itemLists, surface.items)
		end
	end
	attachViewports(itemLists, { ws, playerGui })
	local live = liveParticleData(particleEngineOf(sim, vm))
	return {
		version = 2,
		meta = {
			project = tostring(field(sim, "projectName") or field(sim, "project") or "rbxsim"),
			view = view,
			simTime = num(simTime, 0),
			frame = num(frame, 0),
			fps = num(field(sim, "fps") or field(field(sim, "opts"), "fps"), 30),
			viewport = { vw, vh },
			playerCount = #(sim.clients or {}),
			instanceCount = instanceCount,
			errorCount = Snapshot.errorCount(sim),
		},
		camera = camera,
		lighting = lightingInfo(vm),
		lights = Json.array(collectLights(wsDescendants, camera)),
		parts = partsOf(ws, wsDescendants),
		particles = Json.array(live and live.particles),
		trails = Json.array(live and live.trails),
		blasts = Json.array(live and live.blasts),
		particleStats = countParticleData(live, #fx.emitters, highlightCount),
		fx = fx,
		gui = gui,
		diagnostics = Snapshot.diagnostics(sim),
	}
end

function Snapshot.capture(sim: any, view: string?, cameraOverride: any?): any
	return capture(sim, view, function(_, descendants) return collectParts(descendants) end, cameraOverride)
end

Snapshot.PACKED = "rbxsim packed snapshots\n"
function Snapshot.capturePacked(sim: any, view: string?, change: ((any) -> ())?): string
	local rows
	local frame = capture(sim, view, function(_, descendants)
		local parts
		parts, rows = packParts(descendants)
		return parts or collectParts(descendants)
	end)
	if change then change(frame) end
	return serde.encode("json", frame) .. "\n" .. (rows or "")
end

function Snapshot.captureJson(sim: any, view: string?): string
	local frame = capture(sim,view,partChunks)
	local parts = frame.parts
	frame.parts = nil
	-- Keep the fast serde path for populated data while preserving empty new lists.
	local fields = { ',"parts":', parts }
	for _, key in { "lights", "particles", "trails", "blasts" } do
		if #frame[key] == 0 then
			frame[key] = nil
			table.insert(fields, ',"' .. key .. '":[]')
		end
	end
	return serde.encode("json",frame):sub(1,-2) .. table.concat(fields) .. '}'
end

---------------------------------------------------------------------------
-- Explorer tree / inspector
---------------------------------------------------------------------------

local function findById(root: any, idOrName: string?): any
	if root == nil then
		return nil
	end
	if idOrName == nil or idOrName == "" or idOrName == "DataModel" or idOrName == "game" then
		return root
	end
	if simId(root) == tostring(idOrName) then
		return root
	end
	for _, inst in rawDescendants(root) do
		if simId(inst) == tostring(idOrName) then
			return inst
		end
	end
	local ok, byName = pcall(function()
		return root:FindFirstChild(idOrName)
	end)
	if ok and byName then
		return byName
	end
	return nil
end

local function treeNode(inst: any, depth: number): any
	local children = inst:GetChildren()
	local node = {
		id = simId(inst),
		name = tostring(inst.Name),
		className = inst.ClassName,
		childCount = #children,
	}
	if depth > 0 then
		local list = {}
		for _, child in children do
			table.insert(list, treeNode(child, depth - 1))
		end
		node.children = list
	end
	return node
end

function Snapshot.serializeTree(sim: any, view: string?, rootIdOrName: string?, depth: number?): any
	local vm = Snapshot.resolveVM(sim, view)
	local root = findById(gameOf(vm), rootIdOrName)
	if root == nil then
		return { error = "root not found: " .. tostring(rootIdOrName) }
	end
	return treeNode(root, math.clamp(depth or 1, 0, 8))
end

function Snapshot.inspectInstance(sim: any, view: string?, id: string): any
	local vm = Snapshot.resolveVM(sim, view)
	local inst = findById(gameOf(vm), id)
	if inst == nil then
		return { error = "instance not found: " .. tostring(id) }
	end
	local properties = {}
	local rawProps = rawget(inst, "__props") or {}
	local keys = {}
	for k in rawProps do
		table.insert(keys, k)
	end
	table.sort(keys)
	for _, k in keys do
		properties[k] = jsonValue(rawProps[k])
	end
	local attributes, attributeMap = {}, {}
	local names = {}
	for k in inst:GetAttributes() do
		table.insert(names, k)
	end
	table.sort(names)
	for _, k in names do
		local value = inst:GetAttribute(k)
		table.insert(attributes, string.format("%s = %s", k, tostring(value)))
		attributeMap[k] = jsonValue(value)
	end
	local children = {}
	for _, child in inst:GetChildren() do
		table.insert(children, { id = simId(child), name = tostring(child.Name), className = child.ClassName })
	end
	return {
		id = simId(inst),
		name = tostring(inst.Name),
		className = inst.ClassName,
		path = fullPath(inst),
		properties = properties,
		attributes = attributes,
		attributeMap = attributeMap,
		tags = inst:GetTags(),
		children = children,
	}
end

function Snapshot.computeOverviewCamera(sim: any, view: string?): (any, any)
	local vm = Snapshot.resolveVM(sim, view or Snapshot.defaultView(sim))
	local ws = workspaceOf(vm)
	local minX, minY, minZ = math.huge, math.huge, math.huge
	local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
	local parts, focused = {}, {}
	for _, inst in rawDescendants(ws) do
		local cn = rawget(inst, "__className")
		local isBP = if type(cn) == "string"
			then (cn ~= "Terrain" and cachedIsA(basePartClassCache, cn, "BasePart"))
			else (inst.ClassName ~= "Terrain" and isA(inst, "BasePart"))
		if isBP then
			local props = rawget(inst, "__props")
			local tr = num(if props then props.Transparency else field(inst, "Transparency"), 0)
			if tr < 1 then
				local cf = if props and props.CFrame then props.CFrame else inst.CFrame
				local sz = if props and props.Size then props.Size else inst.Size
				local item = { pos = cf.Position, size = sz }
				table.insert(parts, item)
				if math.max(sz.X, sz.Y, sz.Z) < 350 then
					table.insert(focused, item)
				end
			end
		end
	end
	local chosen = if #focused > 0 then focused else parts
	if #chosen == 0 then
		return Vector3.new(-18, 16, 22), Vector3.zero
	end
	for _, item in chosen do
		local p, s = item.pos, item.size
		local r = 0.5 * math.sqrt(s.X * s.X + s.Y * s.Y + s.Z * s.Z)
		minX = math.min(minX, p.X - r)
		maxX = math.max(maxX, p.X + r)
		minY = math.min(minY, p.Y - r)
		maxY = math.max(maxY, p.Y + r)
		minZ = math.min(minZ, p.Z - r)
		maxZ = math.max(maxZ, p.Z + r)
	end
	local cx, cy, cz = (minX + maxX) * 0.5, (minY + maxY) * 0.5, (minZ + maxZ) * 0.5
	local dx, dy, dz = maxX - minX, maxY - minY, maxZ - minZ
	local span = math.max(10, math.sqrt(dx * dx + dy * dy + dz * dz))
	local dist = span * 0.72
	return Vector3.new(cx - dist * 0.65, cy + dist * 0.52, cz + dist * 0.65), Vector3.new(cx, cy, cz)
end

-- Named views use the same pos/lookAt/fov values as SimWorld:setCamera().
function Snapshot.computeMapCameras(workspace: any): any
	local minX, minY, minZ = math.huge, math.huge, math.huge
	local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
	local parts = collectParts(rawDescendants(workspace))
	local hasDetail = false
	for _, part in parts do
		if math.max(table.unpack(part.size)) < 350 then
			hasDetail = true
			break
		end
	end
	for _, part in parts do
		local sx, sy, sz = table.unpack(part.visualSize or part.size)
		-- Exclude oversized baseplates when they would swamp the authored map.
		if hasDetail and math.max(table.unpack(part.size)) >= 350 and sy < math.min(sx, sz) * 0.05 then
			continue
		end
		local extents = {}
		for i = 1, 3 do
			extents[i] = (math.abs(part.right[i] * sx) + math.abs(part.up[i] * sy) + math.abs(part.look[i] * sz)) * 0.5
		end
		local px, py, pz = table.unpack(part.pos)
		local ex, ey, ez = table.unpack(extents)
		minX, maxX = math.min(minX, px - ex), math.max(maxX, px + ex)
		minY, maxY = math.min(minY, py - ey), math.max(maxY, py + ey)
		minZ, maxZ = math.min(minZ, pz - ez), math.max(maxZ, pz + ez)
	end
	if minX == math.huge then
		minX, minY, minZ, maxX, maxY, maxZ = -8, 0, -8, 8, 8, 8
	end
	local center = Vector3.new((minX + maxX) * 0.5, (minY + maxY) * 0.5, (minZ + maxZ) * 0.5)
	local corners = {}
	for _, x in { minX, maxX } do
		for _, y in { minY, maxY } do
			for _, z in { minZ, maxZ } do
				table.insert(corners, Vector3.new(x, y, z) - center)
			end
		end
	end
	local directions = {
		overview = Vector3.new(-0.9, 0.8, 1),
		topdown = Vector3.new(0, 1, 0.0001), -- keep the camera's north/south axis defined
		north = Vector3.new(0, 0.1, -1), east = Vector3.new(1, 0.1, 0),
		south = Vector3.new(0, 0.1, 1), west = Vector3.new(-1, 0.1, 0),
	}
	local fov = 55
	local tanV = math.tan(math.rad(fov / 2))
	local labels = {
		overview = "Overview", topdown = "Top-Down",
		north = "North", east = "East", south = "South", west = "West",
	}
	local out = {}
	for name, direction in directions do
		local back = direction.Unit
		local basis = CFrame.lookAt(back, Vector3.zero)
		local distance = 6
		for _, corner in corners do
			local frustum = math.max(math.abs(corner:Dot(basis.RightVector)), math.abs(corner:Dot(basis.UpVector)))
			distance = math.max(distance, corner:Dot(back) + 1.15 * frustum / tanV)
		end
		local position = center + back * distance
		out[name] = { name = name, label = labels[name], pos = position, position = position, lookAt = center, fov = fov }
	end
	return out
end

function Snapshot.attachGeomOverlay(frame: any, sim: any, view: string?, geomReport: any?)
	local vm, kind = Snapshot.resolveVM(sim, view or Snapshot.defaultView(sim))
	local ws = workspaceOf(vm)
	local wsOverlay = nil
	local vpOverlays = {}
	if geomReport and type(geomReport.targets) == "table" then
		local wanted = if kind == "server" then "Server.Workspace" else "Client.Workspace"
		for _, t in geomReport.targets do
			if t.title == wanted then
				wsOverlay = GeomAudit.overlayFromReport(t)
			elseif type(t.title) == "string" and t.title:sub(1, 14) == "ViewportFrame:" then
				vpOverlays[t.title:sub(15)] = GeomAudit.overlayFromReport(t)
			end
		end
	end
	if not wsOverlay and ws then
		local wOpts = { mode = "world", allowSunkSupport = true }
		local solids = GeomAudit.fromInstances(ws, wOpts)
		wsOverlay = GeomAudit.overlayFromReport(GeomAudit.audit(solids, wOpts))
	end
	if wsOverlay then
		wsOverlay.componentClipParts = Json.array(wsOverlay.componentClipParts)
		wsOverlay.turntableClipParts = Json.array(wsOverlay.turntableClipParts)
		frame.geomOverlay = wsOverlay
	end
	local itemLists = { frame.gui or {} }
	local fx = frame.fx or {}
	for _, list in { fx.billboards or {}, fx.surfaceGuis or {} } do
		for _, surface in list do
			if surface.items then table.insert(itemLists, surface.items) end
		end
	end
	local vpById = nil
	for _, items in itemLists do
		for _, item in items do
			if item.viewport3d then
				local ov = if item.path then vpOverlays[item.path] else nil
				if not ov then
					if not vpById then
						vpById = {}
						for _, root in { ws, if kind == "client" then playerGuiOf(vm) else nil } do
							for _, inst in rawDescendants(root) do
								if rawget(inst, "__className") == "ViewportFrame" then
									vpById[simId(inst)] = inst
								end
							end
						end
					end
					local vpInst = vpById[item.id]
					if vpInst then
						local vpRep = GeomAudit.auditViewportFrame(vpInst)
						if vpRep then
							ov = GeomAudit.overlayFromReport(vpRep)
						end
					end
				end
				if ov then
					ov.componentClipParts = Json.array(ov.componentClipParts)
					ov.turntableClipParts = Json.array(ov.turntableClipParts)
					item.viewport3d.geomOverlay = ov
				end
			end
		end
	end
	return frame
end

function Snapshot.captureViewportScenes(sim: any, opts: any?): { any }
	opts = opts or {}
	local frames = GeomAudit.collectViewportFrames(sim, opts)
	local scenes = {}
	for _, vp in frames do
		local vpRep = GeomAudit.auditViewportFrame(vp, opts)
		if not vpRep or not vpRep.allSolids or #vpRep.allSolids == 0 then
			continue
		end
		local partInsts = {}
		for _, s in vpRep.allSolids do
			if s.source then
				table.insert(partInsts, s.source)
			end
		end
		local parts = collectParts(partInsts)
		if #parts == 0 then
			continue
		end
		local stageIds = Json.array()
		for _, s in vpRep.stageSolids or {} do
			if s.simId then
				table.insert(stageIds, s.simId)
			end
		end
		local modelBounds = GeomAudit.bounds(if vpRep.modelSolids and #vpRep.modelSolids > 0 then vpRep.modelSolids else vpRep.allSolids)
		local pivot = if modelBounds then modelBounds.center else { 0, 0, 0 }
		local span = if modelBounds then math.max(0.5, modelBounds.span) else 4
		local cam = field(vp, "CurrentCamera")
		if not cam then
			for _, ch in rawget(vp, "__children") or {} do
				if rawget(ch, "__className") == "Camera" then
					cam = ch
					break
				end
			end
		end
		local camData
		local camUnavailable = cam == nil
		if cam then
			camData = cameraFrom(cam.CFrame, field(cam, "FieldOfView"))
		else
			local center = Vector3.new(pivot[1], pivot[2], pivot[3])
			local dist = math.max(2, span * 1.45)
			camData = cameraFrom(CFrame.lookAt(center + Vector3.new(0, span * 0.25, dist), center), 50)
		end
		local ov = GeomAudit.overlayFromReport(vpRep)
		ov.componentClipParts = Json.array(ov.componentClipParts)
		ov.turntableClipParts = Json.array(ov.turntableClipParts)
		table.insert(scenes, {
			name = tostring(field(vp, "Name") or "ViewportFrame"),
			path = fullPath(vp),
			aspect = GeomAudit.aspectOfViewport(vp),
			camera = camData,
			cameraUnavailable = camUnavailable,
			pivot = pivot,
			stagePartIds = stageIds,
			parts = parts,
			ambient = color3(field(vp, "Ambient"), { 0.78, 0.78, 0.78 }),
			lightColor = color3(field(vp, "LightColor"), { 0.55, 0.55, 0.55 }),
			lightDirection = arr3(field(vp, "LightDirection") or Vector3.new(-1, -1, -1)),
			bgColor = color3(field(vp, "BackgroundColor3"), { 0.09, 0.1, 0.13 }),
			bgTransparency = num(field(vp, "BackgroundTransparency"), 0),
			imageColor = color3(field(vp, "ImageColor3")),
			imageTransparency = num(field(vp, "ImageTransparency"), 0),
			geomOverlay = ov,
			errors = vpRep.errors,
			warnings = vpRep.warnings,
			unsupported = vpRep.unsupported or 0,
			skippedParked = vpRep.skippedParked or 0,
		})
	end
	table.sort(scenes, function(a, b)
		if a.errors ~= b.errors then return a.errors > b.errors end
		if a.warnings ~= b.warnings then return a.warnings > b.warnings end
		return a.path < b.path
	end)
	return scenes
end

return Snapshot
