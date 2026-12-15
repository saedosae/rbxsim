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
local roblox = require("@lune/roblox")
local Datatypes = require("../core/Datatypes")

local Vector3, Vector2 = Datatypes.Vector3, Datatypes.Vector2
local CFrame = Datatypes.CFrame
local Snapshot = {}

local RECENT = 20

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

local function lastN(list: { any }, n: number): { any }
	local out = {}
	for i = math.max(1, #list - n + 1), #list do
		table.insert(out, list[i])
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
	for _, w in lastN(waiting, RECENT) do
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
		errors = lastN(errors, RECENT),
		warns = lastN(warns, RECENT),
		prints = lastN(prints, RECENT),
		remotes = lastN(listOf(sim, "getRemoteTraffic", "remoteLog"), RECENT),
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

local function cameraInfo(sim: any, vm: any, ws: any): (any, any)
	local override = field(sim, "_cameraOverride")
	if type(override) == "table" and override.pos and override.lookAt then
		local cf = CFrame.lookAt(override.pos, override.lookAt)
		return {
			pos = arr3(cf.Position),
			right = arr3(cf.RightVector),
			up = arr3(cf.UpVector),
			look = arr3(cf.LookVector),
			fov = num(override.fov, 70),
		}, nil
	end
	local cam = ws and field(ws, "CurrentCamera")
	if cam then
		local cf = cam.CFrame
		return {
			pos = arr3(cf.Position),
			right = arr3(cf.RightVector),
			up = arr3(cf.UpVector),
			look = arr3(cf.LookVector),
			fov = num(field(cam, "FieldOfView"), 70),
		}, cam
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
	local game = gameOf(vm)
	local lighting = nil
	if game then
		local ok, found = pcall(function()
			return game:FindFirstChildOfClass("Lighting")
		end)
		if ok then
			lighting = found
		end
	end
	local function lp(key: string, default: any): any
		local v = lighting and field(lighting, key)
		if v == nil then
			return default
		end
		return v
	end
	return {
		clockTime = num(lp("ClockTime", 14), 14),
		brightness = num(lp("Brightness", 2), 2),
		ambient = color3(lp("Ambient", nil), { 0.27, 0.27, 0.27 }),
		fogColor = color3(lp("FogColor", nil), { 0.75, 0.75, 0.75 }),
		fogStart = num(lp("FogStart", 0), 0),
		fogEnd = num(lp("FogEnd", 100000), 100000),
	}
end

local function shapeOf(part: any): string
	if isA(part, "WedgePart") then
		return "Wedge"
	elseif isA(part, "CornerWedgePart") then
		return "CornerWedge"
	elseif isA(part, "Part") then
		local name = enumName(field(part, "Shape"), "Block")
		if name == "Ball" or name == "Cylinder" or name == "Wedge" or name == "CornerWedge" then
			return name
		end
	end
	return "Block"
end

-- Maps an instance to the first enabled Highlight's colour that applies to it.
local function buildHighlightMap(descendants: { any }): { [any]: { number } }
	local map = {}
	for _, inst in descendants do
		if isA(inst, "Highlight") and field(inst, "Enabled") ~= false then
			local target = field(inst, "Adornee") or inst.Parent
			local fillT = num(field(inst, "FillTransparency"), 0.5)
			if target and not isA(target, "Workspace") and not isA(target, "DataModel") and (isA(target, "Model") or isA(target, "BasePart")) then
				if fillT < 1 and map[target] == nil then
					map[target] = color3(field(inst, "FillColor"), { 1, 0.9, 0.2 })
				end
			end
		end
	end
	return map
end

local function highlightFor(part: any, map: any): { number }?
	local node = part
	while node do
		if map[node] then
			return map[node]
		end
		node = node.Parent
	end
	return nil
end

local function worldPosOf(inst: any): any?
	if inst == nil then
		return nil
	end
	if isA(inst, "BasePart") then
		return inst.Position
	elseif isA(inst, "Attachment") then
		return field(inst, "WorldPosition")
	end
	return nil
end

local function collectFx(descendants: { any }): any
	local beams, particles, billboards = {}, {}, {}
	for _, inst in descendants do
		if isA(inst, "Beam") then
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
		elseif isA(inst, "ParticleEmitter") then
			local emitted = num(rawget(inst, "__emitted"), 0)
			if field(inst, "Enabled") == true or emitted > 0 then
				local parent = inst.Parent
				local pos = worldPosOf(parent)
				if pos then
					local size = num(firstKeypoint(field(inst, "Size")), 1)
					local count = emitted
					if count <= 0 then
						count = math.max(1, math.ceil(num(field(inst, "Rate"), 20) * 0.1))
					end
					table.insert(particles, {
						pos = arr3(pos),
						radius = math.max(0.5, size * 2),
						color = color3(firstKeypoint(field(inst, "Color")), { 1, 1, 1 }),
						transparency = num(firstKeypoint(field(inst, "Transparency")), 0),
						count = math.min(count, 64),
					})
				end
			end
		elseif isA(inst, "BillboardGui") then
			if field(inst, "Enabled") ~= false then
				local anchor = field(inst, "Adornee") or inst.Parent
				local pos = worldPosOf(anchor)
				if pos then
					local text, textColor, bg, bgT = "", { 1, 1, 1 }, { 0.1, 0.1, 0.12 }, 0.35
					local foundText, foundBg = false, false
					for _, child in rawDescendants(inst) do
						if not foundText and (isA(child, "TextLabel") or isA(child, "TextButton")) then
							text = tostring(field(child, "Text") or "")
							textColor = color3(field(child, "TextColor3"), textColor)
							foundText = true
						end
						if not foundBg and isA(child, "GuiObject") and not foundBg then
							local bt = field(child, "BackgroundTransparency")
							if type(bt) == "number" and bt < 1 then
								bg = color3(field(child, "BackgroundColor3"), bg)
								bgT = bt
								foundBg = true
							end
						end
					end
					local offset = field(inst, "StudsOffsetWorldSpace") or Vector3.zero
					local studs = field(inst, "StudsOffset") or Vector3.zero
					table.insert(billboards, {
						pos = arr3(pos + offset + Vector3.new(0, studs.Y, 0)),
						text = text,
						color = textColor,
						bgColor = bg,
						bgTransparency = bgT,
					})
				end
			end
		end
	end
	return { beams = beams, particles = particles, billboards = billboards }
end

local function collectParts(ws: any, wsDescendants: { any }): { any }
	local highlights = buildHighlightMap(wsDescendants)
	local out = {}
	for _, inst in wsDescendants do
		if isA(inst, "BasePart") and inst.ClassName ~= "Terrain" then
			local transparency = num(field(inst, "Transparency"), 0)
			if transparency < 1 then
				local cf = inst.CFrame
				table.insert(out, {
					id = simId(inst),
					name = tostring(inst.Name),
					path = fullPath(inst),
					shape = shapeOf(inst),
					pos = arr3(cf.Position),
					right = arr3(cf.RightVector),
					up = arr3(cf.UpVector),
					look = arr3(cf.LookVector),
					size = arr3(inst.Size),
					color = color3(field(inst, "Color"), { 0.64, 0.64, 0.64 }),
					transparency = transparency,
					material = enumName(field(inst, "Material"), "Plastic"),
					highlight = highlightFor(inst, highlights),
				})
			end
		end
	end
	return out
end

function Snapshot.capture(sim: any, view: string?): any
	view = view or Snapshot.defaultView(sim)
	local vm, kind, idx = Snapshot.resolveVM(sim, view)
	local ws = workspaceOf(vm)
	local wsDescendants = rawDescendants(ws)
	local camera, camInst = cameraInfo(sim, vm, ws)
	local scheduler = field(sim, "scheduler")

	local viewport = field(vm, "viewport") or (camInst and field(camInst, "ViewportSize"))
	local vw = viewport and num(viewport.X, 1280) or 1280
	local vh = viewport and num(viewport.Y, 720) or 720

	local gui = {}
	if kind == "client" and vm then
		local layout = field(vm, "layout") or field(vm, "guiLayout")
		local playerGui = playerGuiOf(vm)
		if layout and playerGui then
			local ok, list = pcall(function()
				return layout:buildDrawList(playerGui, Vector2.new(vw, vh), field(vm, "guiInset"))
			end)
			if ok and type(list) == "table" then
				gui = list
			end
		end
	end

	local gameRoot = gameOf(vm)
	local instanceCount = #rawDescendants(gameRoot)
	local simTime = scheduler and field(scheduler, "now") or 0
	local frame = scheduler and field(scheduler, "frame") or 0
	return {
		version = 1,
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
		parts = collectParts(ws, wsDescendants),
		fx = collectFx(wsDescendants),
		gui = gui,
		diagnostics = Snapshot.diagnostics(sim),
	}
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

local function jsonValue(v: any, level: number?): any
	level = level or 0
	local t = Datatypes.typeof(v)
	if v == nil or t == "boolean" or t == "string" then
		return v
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
	elseif t == "EnumItem" then
		return tostring(v)
	elseif t == "table" then
		if rawget(v, "__rbxType") == "Instance" then
			return "<" .. v.ClassName .. "> " .. fullPath(v)
		end
		if level >= 4 or getmetatable(v) then
			return tostring(v)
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
			out[tostring(k)] = jsonValue(val, level + 1)
		end
		return out
	end
	return tostring(v)
end
Snapshot.jsonValue = jsonValue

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

return Snapshot
