local fs = require("@lune/fs")
local Luau = require("@lune/luau")
local serde = require("@lune/serde")
local Datatypes = require("../core/Datatypes")
local GuiLayout = require("./GuiLayout")
local Fingerprint = require("./Fingerprint")
local Json = require("../core/Json")

local AgentTools = {}
local Vector2 = Datatypes.Vector2
local Vector3 = Datatypes.Vector3

-- ".../rbxsim/src/": frames under it are simulator code, not the game's.
local SIM_SOURCE = string.match(string.gsub(debug.info(1, "s"), "\\", "/"), "^(.*/)engine/[^/]*$") or "\0"

-- Where the game went wrong: an error raised inside a simulated API names the simulator's own line,
-- so take the first game frame of the trace instead.
local function gameLocation(message, trace)
	local at = string.match(message, "^(.-:%d+):")
	if not at or string.find(string.gsub(at, "\\", "/"), SIM_SOURCE, 1, true) ~= 1 then return at end
	for frame in string.gmatch(trace or "", "[^\n]+") do
		local spot = string.match(frame, "^%s*(.-:%d+)")
		if spot and string.sub(spot, 1, 1) ~= "[" and string.find(string.gsub(spot, "\\", "/"), SIM_SOURCE, 1, true) ~= 1 then
			return spot
		end
	end
	return at
end

local function errorMessage(entry)
	return entry.message or entry.text
end

local EVAL_SECONDS = 10

-- Runs `code` to its end and returns what it returned, stepping the simulation while it waits.
-- eval alone returns at the first yield, which would hide a later error or result.
local function evaluate(sim, receiver, eval, code, fps)
	assert(code:match("%S"), "Expected Luau code")
	local before = #sim:getErrors()
	local slot = nil
	if pcall(Luau.compile, code) then
		slot = eval(receiver, "local slot = {} task.spawn(function() slot.values = table.pack((function(...) "
			.. code .. "\nend)()) end) return slot")
		for _ = 1, EVAL_SECONDS * fps do
			if slot.values or #sim:getErrors() > before then break end
			sim:step(1 / fps)
		end
	else
		eval(receiver, code) -- records the syntax error
	end
	local errors = sim:getErrors()
	if #errors > before then
		error(errorMessage(errors[before + 1]), 0)
	end
	assert(slot and slot.values, "Code is still running after " .. EVAL_SECONDS .. " simulated seconds (use task.spawn for background work)")
	return table.unpack(slot.values, 1, slot.values.n)
end

local function checkAssertion(sim, receiver, eval, code, fps)
	local expression = "return (" .. code .. ")"
	-- Check syntax before evaluating so a valid statement chunk leaves no probe error.
	if pcall(Luau.load, expression) then
		code = expression
	end
	local result = evaluate(sim, receiver, eval, code, fps)
	assert(result, "Assertion failed")
	return result
end

local clientCommands = {
	clickGui = "clickGui",
	clickText = "clickText",
	mode = "setInputMode",
	device = "setDevicePreset",
	controller = "setControllerProfile",
	prompt = "triggerPrompt",
}

local function trim(value)
	return value:match("^%s*(.-)%s*$")
end

local function splitActions(line)
	local actions, parts = {}, {}
	local start = 1
	while true do
		local separator = line:find(";", start, true)
		if not separator then break end
		local escapes = separator
		while escapes > start and line:sub(escapes - 1, escapes - 1) == "\\" do
			escapes -= 1
		end
		local count = separator - escapes
		table.insert(parts, line:sub(start, escapes - 1) .. string.rep("\\", math.floor(count / 2)))
		if count % 2 == 1 then
			table.insert(parts, ";")
		else
			table.insert(actions, table.concat(parts))
			table.clear(parts)
		end
		start = separator + 1
	end
	table.insert(parts, line:sub(start))
	table.insert(actions, table.concat(parts))
	return actions
end

local function viewportFromArg(arg)
	local w, h = arg:match("^(%d+)[xX](%d+)$")
	w, h = tonumber(w), tonumber(h)
	assert(w and h and w > 0 and h > 0, "Expected a positive viewport WxH")
	return Vector2.new(w, h)
end

local function findScreenGui(root, key)
	local needle, matches = key:lower(), {}
	for _, gui in root:_rawDescendants() do
		if not gui:IsA("ScreenGui") then continue end
		local path = gui:GetFullName()
		if path == key or gui.Name == key then return gui end
		if path:lower():find(needle, 1, true) then table.insert(matches, gui) end
	end
	if #matches > 1 then
		error("Ambiguous ScreenGui '" .. key .. "' matched " .. #matches .. " ScreenGuis", 0)
	end
	return matches[1]
end

local function auditUI(sim, clientIdx, viewport)
	local issues = sim:auditUI(clientIdx, { viewport = viewport })
	local client = sim.clients[clientIdx]
	local resolution = Fingerprint.resolution(Datatypes.fromRoblox(viewport) or (client and client.viewport))
	Fingerprint.tagAuditIssues(resolution, issues)
	return { total = #issues, resolution = resolution, issues = Json.array(issues) }
end

-- Audit with touch/console rules for the client's current device, or for a preset (restored after).
local function auditDevice(sim, clientIdx, preset)
	local issues, state = sim:auditDevice(clientIdx, if preset == "" then nil else preset)
	local resolution = Fingerprint.resolution(state.viewport)
	local label = Fingerprint.presetLabel(state.devicePreset or state.mode or "device", resolution)
	Fingerprint.tagAuditIssues(label, issues)
	return {
		total = #issues,
		device = state.devicePreset,
		mode = state.mode,
		controller = state.controllerProfile,
		console = state.tenFoot,
		resolution = resolution,
		issues = Json.array(issues),
	}
end

local function numbers(arg, count, what)
	local out = {}
	for _, part in string.split(arg, ",") do
		local n = tonumber(trim(part))
		assert(n and math.abs(n) < math.huge, "Expected " .. what)
		table.insert(out, n)
	end
	assert(#out == count, "Expected " .. what)
	return table.unpack(out)
end

local function padNumber(value)
	if value == nil then return 1 end
	local n = tonumber(value)
	assert(n and n % 1 == 0 and n >= 1 and n <= 8, "Expected integer pad number 1-8")
	return n
end

local function durationValue(value)
	if value == nil then return nil end
	local n = tonumber(value)
	assert(n and n >= 0 and n < math.huge, "Expected non-negative duration")
	return n
end

local function cameraVector(arg)
	local x, y, z = arg:match("^([^,]+),([^,]+),([^,]+)$")
	x, y, z = tonumber(x), tonumber(y), tonumber(z)
	assert(x and y and z, "Expected camera coordinates x,y,z")
	return Vector3.new(x, y, z)
end

local function setCamera(sim, arg, view)
	if arg == "clear" then
		return sim:clearCameraOverride()
	elseif arg == "overview" then
		local eye, target = require("../visual/Snapshot").computeOverviewCamera(sim, view)
		return sim:setCamera(eye, target)
	end
	local pos, look, fov = arg:match("^([^:]+):([^:]+):([^:]+)$")
	if not pos then pos, look = arg:match("^([^:]+):([^:]+)$") end
	assert(pos and look, "Expected camera position:lookAt[:fov]")
	local degrees = tonumber(fov)
	assert(not fov or (degrees and degrees > 0 and degrees < 180), "Expected a camera FOV between 0 and 180 degrees")
	return sim:setCamera(cameraVector(pos), cameraVector(look), degrees)
end

local function fireRemote(client, arg)
	local remote, json = arg:match("^([^:]+):(.*)$")
	if not remote then return client:fireRemote(arg) end
	local ok, decoded = pcall(serde.decode, "json", json)
	assert(ok, "Invalid JSON arguments for " .. remote .. ": " .. tostring(decoded))
	if json:match("^%s*%[") then
		return client:fireRemote(remote, table.unpack(decoded))
	end
	return client:fireRemote(remote, decoded)
end

local function runAction(sim, token, opts)
	local command, arg = token:match("^([^:]+):(.*)$")
	command, arg = trim(command or token), trim(arg or "")
	local fps = opts.fps or 30
	if command == "wait" then
		sim:advance(durationValue(arg), fps)
		return
	elseif command == "step" then
		local count = if arg == "" then 1 else tonumber(arg)
		assert(count and count >= 0 and count % 1 == 0, "Expected non-negative integer step count")
		sim:stepFrames(count, fps)
		return
	elseif command == "addPlayer" then
		return sim:addPlayer(if arg == "" then nil else arg).Name
	elseif command == "removePlayer" then
		return sim:removePlayer(tonumber(arg) or arg)
	elseif command == "evalServer" then
		return evaluate(sim, sim, sim.evalServer, arg, fps)
	elseif command == "assert" then
		return checkAssertion(sim, sim, sim.evalServer, arg, fps)
	elseif command == "snap" then
		local capture = assert(opts.capture, "No capture callback supplied")
		local parent = arg:match("^(.*[/\\])[^/\\]+$")
		if parent and not fs.isDir(parent) then fs.writeDir(parent) end
		local result = capture(sim, arg, { view = opts.view, noTelemetry = opts.noTelemetry })
		if type(result) == "table" and result.ok == false then
			error("Capture failed: " .. tostring(result.stderr or arg), 0)
		end
		return result
	elseif command == "auditMap" or command == "auditVfx" then
		assert(arg == "", command .. " takes no arguments")
		return if command == "auditMap" then sim:auditMap() else sim:auditVfx()
	elseif command == "auditGeometry" then
		assert(arg == "" or arg == "viewports", "Expected auditGeometry or auditGeometry:viewports")
		local rep = sim:auditGeometry(if arg == "viewports" then { viewportsOnly = true } else nil)
		rep._serverReport = nil
		rep.issues = Json.array(rep.issues or {})
		rep.targets = Json.array(rep.targets or {})
		for _, tgt in rep.targets do
			tgt.findings = Json.array(tgt.findings or {})
		end
		return rep
	elseif command == "auditAnim" then
		local fields = string.split(arg, ":")
		local path = trim(fields[1]):gsub("/", "."):gsub("^game%.", ""):gsub("^[Ww]orkspace%.", "")
		local frames = if fields[2] then tonumber(fields[2]) else 30
		assert(path ~= "" and #fields <= 2 and frames and frames > 0 and frames % 1 == 0, "Expected auditAnim:<rigPath>[:positive integer frames]")
		local rig = sim.server.workspace
		for _, name in string.split(path, ".") do
			rig = assert(rig:FindFirstChild(name), "Rig not found: " .. path)
		end
		assert(rig:IsA("Model"), "Expected a rig Model: " .. path)
		return sim:auditAnimation(rig, { frames = frames })
	elseif command == "camera" then
		return setCamera(sim, arg, opts.view)
	end

	local client = sim.clients[opts.clientIdx or 1]
	if command == "key" or command == "keyDown" or command == "keyUp" then
		assert(client, "Client not found")
		-- An unknown name dispatches KeyCode.Unknown, which no handler listens to.
		local down = if command == "keyUp" then client:keyUp(arg) else client:keyDown(arg)
		assert(down.KeyCode.Name ~= "Unknown", "Unknown key: " .. arg)
		if command == "key" then client:keyUp(arg) end
		return
	end
	local method = clientCommands[command]
	if method then
		assert(client, "Client not found")
		if command == "mode" then
			assert(arg == "desktop" or arg == "touch" or arg == "gamepad", "Invalid input mode: " .. arg)
		end
		local result = client[method](client, arg)
		if command == "clickGui" or command == "clickText" then
			assert(result, "Could not click " .. arg)
		end
		return result
	elseif command == "gamepad" then
		assert(client, "Client not found")
		local fields = string.split(arg, ":")
		assert(#fields <= 3 and trim(fields[1]) ~= "", "Expected gamepad:<Button>[:hold[:padNum]]")
		local hold, pad = durationValue(fields[2]), padNumber(fields[3])
		local down = client:pressGamepad(trim(fields[1]), hold, pad)
		assert(down, "Gamepad " .. pad .. " is disconnected")
		return down.KeyCode.Name
	elseif command == "stick" or command == "trigger" then
		assert(client, "Client not found")
		local fields = string.split(arg, ":")
		assert(#fields >= 2 and #fields <= 3, "Expected " .. command .. ":side:values[:padNum]")
		local side, values, pad = trim(fields[1]):upper(), fields[2], padNumber(fields[3])
		if command == "stick" then
			assert(side == "L" or side == "R", "Expected stick side L or R")
			local x, y = numbers(values, 2, "stick values x,y")
			local moved = client:setGamepadStick(side, x, y, pad)
			assert(moved, "Gamepad " .. pad .. " is disconnected")
			return { keyCode = moved.KeyCode.Name, x = moved.Position.X, y = moved.Position.Y }
		end
		assert(side == "L2" or side == "R2", "Expected trigger side L2 or R2")
		local z = numbers(values, 1, "trigger value z")
		local pulled = client:setGamepadTrigger(side, z, pad)
		assert(pulled, "Gamepad " .. pad .. " is disconnected")
		return { keyCode = pulled.KeyCode.Name, z = pulled.Position.Z }
	elseif command == "padConnect" or command == "padDisconnect" then
		assert(client, "Client not found")
		local pad = padNumber(if arg == "" then nil else arg)
		return if command == "padConnect" then client:connectGamepad(pad) else client:disconnectGamepad(pad)
	elseif command == "touchDrag" or command == "touchPinch" or command == "touchHold" then
		assert(client, "Client not found")
		local fields = string.split(arg, ":")
		assert(#fields <= 2, "Expected coordinates[:duration]")
		local head, duration = fields[1], durationValue(fields[2])
		if command == "touchDrag" then
			local x1, y1, x2, y2 = numbers(head, 4, "touchDrag:x1,y1,x2,y2[:dur]")
			client:touchDrag(x1, y1, x2, y2, duration)
		elseif command == "touchPinch" then
			local cx, cy, s1, s2 = numbers(head, 4, "touchPinch:cx,cy,s1,s2[:dur]")
			client:touchPinch(cx, cy, s1, s2, duration)
		else
			local x, y = numbers(head, 2, "touchHold:x,y[:dur]")
			client:touchHold(x, y, duration)
		end
		return command
	elseif command == "touchMove" then
		assert(client, "Client not found")
		local x, z = numbers(arg, 2, "touchMove:x,z")
		return client:setTouchMoveVector(x, z)
	elseif command == "auditDevice" then
		assert(client, "Client not found")
		return auditDevice(sim, opts.clientIdx or 1, arg)
	elseif command == "click" or command == "tap" then
		assert(client, "Client not found")
		local x, y = arg:match("^([^,]+),([^,]+)$")
		x, y = tonumber(x), tonumber(y)
		assert(x and y, "Expected coordinates x,y")
		assert(x >= 0 and y >= 0 and x < client.viewport.X and y < client.viewport.Y,
			string.format("Point %s,%s is outside the %dx%d viewport", tostring(x), tostring(y), client.viewport.X, client.viewport.Y))
		if command == "click" then
			return client:clickScreen(x, y)
		end
		return client:tapScreen(x, y)
	elseif command == "viewport" then
		assert(client, "Client not found")
		return client:setViewport(viewportFromArg(arg))
	elseif command == "hideGui" or command == "showGui" then
		assert(client, "Client not found")
		assert(arg ~= "", "Expected a ScreenGui name or path")
		local gui = assert(findScreenGui(client.playerGui, arg), "ScreenGui not found: " .. arg)
		gui.Enabled = command == "showGui"
		return gui.Enabled
	elseif command == "setText" then
		assert(client, "Client not found")
		local guiPath, value = arg:match("^([^=]+)=(.*)$")
		assert(guiPath, "Expected setText:<guiPath>=<value>")
		return client:setTextBox(trim(guiPath), value)
	elseif command == "audit" then
		assert(client, "Client not found")
		return auditUI(sim, opts.clientIdx or 1, if arg == "" then opts.viewport else viewportFromArg(arg))
	elseif command == "fireRemote" then
		assert(client, "Client not found")
		return fireRemote(client, arg)
	elseif command == "eval" then
		assert(client, "Client not found")
		return evaluate(sim, client, client.eval, arg, fps)
	elseif command == "assertClient" then
		assert(client, "Client not found")
		return checkAssertion(sim, client, client.eval, arg, fps)
	end
	error("Unknown action: " .. command, 0)
end

local function vector(v)
	return { x = v.X, y = v.Y, z = v.Z }
end

local function sanitize(value, ancestors)
	local kind = Datatypes.typeof(value)
	if kind == "number" then
		return if math.abs(value) < math.huge then value else tostring(value)
	elseif kind == "string" or kind == "boolean" or kind == "nil" then
		return value
	elseif kind == "Instance" then
		return value:GetFullName()
	elseif kind == "Vector2" then
		return sanitize({ x = value.X, y = value.Y }, ancestors)
	elseif kind == "Vector3" then
		return sanitize(vector(value), ancestors)
	elseif kind ~= "table" then
		return tostring(value)
	end

	ancestors = ancestors or {}
	if ancestors[value] then return "<cycle>" end
	ancestors[value] = true
	local out = Json.copyMarker(value, {})
	local length, count, array = #value, 0, true
	for key in pairs(value) do
		count += 1
		if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > length then
			array = false
		end
	end
	for key, item in pairs(value) do
		out[if array and length == count then key else tostring(key)] = sanitize(item, ancestors)
	end
	ancestors[value] = nil
	return out
end

function AgentTools.runActions(sim, actions, opts)
	opts = opts or {}
	local log = {}
	for _, line in if type(actions) == "string" then { actions } else actions do
		for _, part in splitActions(line) do
			local token = trim(part)
			if token == "" then continue end
			local step = #log + 1
			local ok, result = pcall(runAction, sim, token, opts)
			if not ok then
				local message = tostring(result)
				log[step] = { step = step, action = token, ok = false, error = message }
				return { ok = false, stepsRun = step, log = log, error = message }
			end
			log[step] = { step = step, action = token, ok = true, result = sanitize(result) }
		end
	end
	if #log == 0 then return { ok = false, stepsRun = 0, log = log, error = "--act contains no actions" } end
	return { ok = true, stepsRun = #log, log = log }
end

local LOG_CAP = 25
local HIGH_LATENCY_MS = 100

-- True when `needle` (lower-cased) is absent, or found in any of the given values.
local function matches(needle, ...)
	if not needle then return true end
	for i = 1, select("#", ...) do
		local value = select(i, ...)
		if value ~= nil and tostring(value):lower():find(needle, 1, true) then return true end
	end
	return false
end

local function inspectPlayers(sim)
	local players = Json.array()
	for _, client in sim.clients do
		local player = client.serverPlayer
		local row = { name = player.Name, userId = player.UserId, attributes = player:GetAttributes(), leaderstats = {} }
		local character = player.Character
		if character then
			row.characterPos = vector(character:GetPivot().Position)
			local humanoid = character:FindFirstChildOfClass("Humanoid")
			if humanoid then
				row.health, row.maxHealth, row.walkSpeed = humanoid.Health, humanoid.MaxHealth, humanoid.WalkSpeed
			end
		end
		for _, folder in player:GetChildren() do
			if folder.Name ~= "leaderstats" or not folder:IsA("Folder") then continue end
			for _, stat in folder:GetChildren() do
				local value = stat:_rawGet("Value")
				local kind = type(value)
				if kind == "number" or kind == "string" or kind == "boolean" then
					row.leaderstats[stat.Name] = value
				end
			end
		end
		table.insert(players, row)
	end
	return players
end

local function inspectGui(client, opts)
	local viewport = Datatypes.fromRoblox(opts.viewport) or (client and client.viewport)
	local items = Json.array()
	local gui = {
		viewport = { w = viewport and viewport.X or 0, h = viewport and viewport.Y or 0 },
		totalCount = 0, clickableCount = 0, items = items,
	}
	if not client then return gui end
	local needle = opts.filter and opts.filter:lower()
	for _, row in client.layout:buildDrawList(client.playerGui, viewport, client.guiInset) do
		if not matches(needle, row.path, row.text, row.className) then continue end
		gui.totalCount += 1
		if row.interactive then gui.clickableCount += 1 end
		if #items >= (opts.maxGui or 80) then continue end
		local x, y, w, h = table.unpack(row.rect)
		local cx, cy, cw, ch = table.unpack(row.clip)
		table.insert(items, {
			path = row.path, className = row.className, text = row.text,
			rect = { x = x, y = y, w = w, h = h },
			clickable = row.interactive,
			clipped = x < cx or y < cy or x + w > cx + cw or y + h > cy + ch,
			zIndex = row.zIndex,
		})
	end
	return gui
end

local function inspectScreenGuis(client, viewport)
	local screens = Json.array()
	if not client then return screens end
	local layout = client.layout:computeAll(client.playerGui, Datatypes.fromRoblox(viewport) or client.viewport, client.guiInset)
	local visibleCounts = {}
	for _, row in layout.order do
		if row.effectiveVisible then
			visibleCounts[row.screenGui] = (visibleCounts[row.screenGui] or 0) + 1
		end
	end
	for _, gui in client.playerGui:_rawDescendants() do
		if gui:IsA("ScreenGui") then
			table.insert(screens, {
				name = gui.Name, path = gui:GetFullName(), enabled = gui.Enabled, displayOrder = gui.DisplayOrder,
				ignoreGuiInset = gui.IgnoreGuiInset, visibleCount = visibleCounts[gui] or 0,
			})
		end
	end
	table.sort(screens, function(a, b)
		if a.displayOrder ~= b.displayOrder then return a.displayOrder < b.displayOrder end
		if a.name ~= b.name then return a.name < b.name end
		return a.path < b.path
	end)
	return screens
end

local surfaceLayout = GuiLayout.new()

local function inspectSurfaceGuis(workspace, client)
	local surfaces = Json.array()
	local function collect(root, useParent)
		for _, gui in root:_rawDescendants() do
			if not gui:IsA("SurfaceGui") or not gui.Enabled then continue end
			local adornee = gui.Adornee or (useParent and gui.Parent)
			if not (adornee and adornee:IsA("BasePart")) then
				if not useParent then continue end
				adornee = nil
			end
			local canvas, texts = gui.CanvasSize, Json.array()
			for _, row in surfaceLayout:buildSurfaceDrawList(gui) do
				if (row.className == "TextLabel" or row.className == "TextButton") and row.text ~= "" then
					table.insert(texts, row.text)
				end
			end
			table.insert(surfaces, {
				path = gui:GetFullName(), enabled = gui.Enabled, face = gui.Face.Name,
				adornee = adornee and adornee:GetFullName(), canvasSize = { canvas.X, canvas.Y }, texts = texts,
			})
		end
	end
	collect(workspace, true)
	if client then collect(client.playerGui, false) end
	table.sort(surfaces, function(a, b) return a.path < b.path end)
	return surfaces
end

local function absolute(v)
	return Vector3.new(math.abs(v.X), math.abs(v.Y), math.abs(v.Z))
end

local function partExtent(part)
	local cf, half = part.CFrame, part.Size * 0.5
	return absolute(cf.RightVector) * half.X + absolute(cf.UpVector) * half.Y + absolute(cf.LookVector) * half.Z
end

local function inspectWorkspace(workspace, maxModels)
	local models, partCount = Json.array(), 0
	for _, root in workspace:GetChildren() do
		if root:IsA("Terrain") or root:IsA("Camera") then continue end
		local nodes = root:_rawDescendants()
		local count, low, high = 0, nil, nil
		local include = #models < maxModels
		local function visit(part)
			if not part:IsA("BasePart") then return end
			count += 1
			if include then
				local extent = partExtent(part)
				local min, max = part.Position - extent, part.Position + extent
				low = if low then low:Min(min) else min
				high = if high then high:Max(max) else max
			end
		end
		visit(root)
		for _, node in nodes do visit(node) end
		partCount += count
		if include then
			table.insert(models, {
				name = root.Name, className = root.ClassName, partCount = count, attributes = root:GetAttributes(),
				bounds = if low then {
					min = vector(low), max = vector(high), center = vector((low + high) * 0.5), size = vector(high - low),
				} else nil,
			})
		end
	end
	return { partCount = partCount, attributes = workspace:GetAttributes(), models = models }
end

local function inspectRemotes(sim, needle)
	local items, recent, calls = Json.array(), Json.array(), {}
	local traffic = sim.replication.traffic
	for _, entry in traffic do
		calls[entry.remote] = (calls[entry.remote] or 0) + 1
	end
	for _, remote in sim.server.services.ReplicatedStorage:_rawDescendants() do
		if remote:IsA("RemoteEvent") or remote:IsA("RemoteFunction") then
			local path = remote:GetFullName()
			if matches(needle, path) then
				table.insert(items, { path = path, className = remote.ClassName, calls = calls[path] or 0 })
			end
		end
	end
	for index = math.max(1, #traffic - 9), #traffic do
		table.insert(recent, traffic[index])
	end
	return { items = items, totalCalls = #traffic, recent = recent }
end

local function isWarning(entry)
	local level = entry.level or entry.severity
	return level == "warn" or level == "warning"
end

-- Log totals and the most recent warnings; nil when the sim exposes no logs.
local function inspectLogs(sim)
	if type(sim.getLogs) ~= "function" then return nil end
	local logs = sim:getLogs() or {}
	local warnings
	if type(sim.getWarnings) == "function" then
		warnings = sim:getWarnings() or {}
	else
		warnings = {}
		for _, entry in logs do
			if isWarning(entry) then table.insert(warnings, entry) end
		end
	end
	local recent = Json.array()
	for i = math.max(1, #warnings - LOG_CAP + 1), #warnings do
		local entry = warnings[i]
		table.insert(recent, { t = entry.t, script = entry.script, message = entry.message or entry.text })
	end
	return { total = #logs, warningCount = #warnings, warnings = recent }
end

-- DataStore call totals and failures; nil until SimWorld exposes getDatastoreLog().
local function inspectDatastore(sim)
	if type(sim.getDatastoreLog) ~= "function" then return nil end
	local entries = sim:getDatastoreLog() or {}
	local failed = Json.array()
	local failedCount = 0
	for _, entry in entries do
		if entry.ok == false then
			failedCount += 1
			if #failed < LOG_CAP then table.insert(failed, entry) end
		end
	end
	return { total = #entries, failedCount = failedCount, failed = failed }
end

-- Pending WaitForChild calls plus modules whose require() can never return: their owner thread is
-- parked on something other than a timer or a WaitForChild (which is already listed).
function AgentTools.pendingWaits(sim)
	local waits, accounted = sim:getHangingWaits(), {}
	for _, w in waits do
		if w.thread then accounted[w.thread] = true end
	end
	for _, timer in sim.scheduler and sim.scheduler.timers or {} do accounted[timer.thread] = true end
	local vms = { sim.server }
	for _, client in sim.clients do table.insert(vms, client) end
	local stuck = {}
	for _, vm in vms do
		for module, loading in vm.loading or {} do
			local owner, parked = loading.owner, sim.replication.parked
			while type(parked[owner]) == "thread" and coroutine.status(owner) ~= "dead" do owner = parked[owner] end
			if not accounted[owner] and (not parked[owner] or coroutine.status(owner) == "dead") then
				table.insert(stuck, { vmId = vm.id, parent = module, name = "require()", kind = "require" })
			end
		end
	end
	table.sort(stuck, function(x, y)
		return x.vmId .. x.parent:GetFullName() < y.vmId .. y.parent:GetFullName()
	end)
	for _, w in stuck do table.insert(waits, w) end
	return waits
end

local function collectWaits(sim)
	local waits = Json.array()
	for _, w in AgentTools.pendingWaits(sim) do
		local parentPath = nil
		if w.parent ~= nil and type(w.parent) ~= "string" then
			local ok, path = pcall(function() return w.parent:GetFullName() end)
			if ok and type(path) == "string" then parentPath = path end
		end
		table.insert(waits, {
			parent = tostring(w.parent or ""), parentPath = parentPath, name = tostring(w.childName or w.name or ""),
			startedAt = w.startedAt, timeout = w.timeout, vmId = w.vmId and tostring(w.vmId) or nil, kind = w.kind,
		})
	end
	return Fingerprint.tagWaits(waits)
end

local function buildHints(sim, waits, failedAssets, datastore, latencyMs)
	local hints = Json.array()
	local now = sim.scheduler and sim.scheduler.now or 0
	for _, w in waits do
		if w.kind == "require" then
			table.insert(hints, string.format("require of %s never returned: the module yields and nothing resumes it.", w.parentPath or w.parent))
			continue
		end
		local age = if type(w.startedAt) == "number" then string.format(" for %.1fs", now - w.startedAt) else ""
		table.insert(hints, string.format(
			"WaitForChild(%q) on %s has been pending%s: create or replicate that child, fix the name, or pass a timeout.",
			w.name, w.parentPath or w.parent, age
		))
	end
	for _, entry in failedAssets do
		local message = tostring(entry.error or "failed")
		if message:find("403", 1, true) then
			table.insert(hints, string.format(
				"Asset %s returned 403 (%s): the place cannot use it. Upload it to the game's owner or make it public.",
				tostring(entry.assetId), tostring(entry.api)
			))
		else
			table.insert(hints, string.format("Asset %s failed via %s: %s", tostring(entry.assetId), tostring(entry.api), message))
		end
	end
	if datastore then
		for _, entry in datastore.failed do
			local store = entry.store or entry.name or entry.dataStore or "?"
			local method = entry.method or entry.op or entry.api or "call"
			table.insert(hints, string.format(
				"DataStore %s:%s(%s) failed: %s. Wrap DataStore calls in pcall and retry or fall back to defaults.",
				tostring(store), tostring(method), tostring(entry.key or ""), tostring(entry.error or entry.message or "error")
			))
		end
	end
	if latencyMs > HIGH_LATENCY_MS then
		table.insert(hints, string.format(
			"Replication latency is %dms: remote replies and replicated state arrive late, so step at least that long before asserting.",
			latencyMs
		))
	end
	return hints
end

function AgentTools.inspect(sim, opts)
	opts = opts or {}
	local clientIdx = opts.clientIdx or 1
	local client = sim.clients[clientIdx]
	local needle = opts.filter and opts.filter:lower()
	local uiAudit = if opts.audit == true and client then auditUI(sim, clientIdx, opts.viewport) else nil
	local errors, assets = sim:getErrors(), sim:getAssetLog()
	local failed = Json.array()
	for _, entry in assets do
		if entry.ok == false then table.insert(failed, entry) end
	end
	local waits = collectWaits(sim)
	local latencyMs = math.round((sim.replication.latency or 0) * 1000)
	local logs, datastore = inspectLogs(sim), inspectDatastore(sim)
	local hints = buildHints(sim, waits, failed, datastore, latencyMs)

	local shownErrors, shownWaits = Json.array(), Json.array()
	for _, entry in errors do
		if matches(needle, errorMessage(entry)) then table.insert(shownErrors, entry) end
	end
	for _, w in waits do
		if matches(needle, w.parent, w.parentPath, w.name) then table.insert(shownWaits, w) end
	end

	local gui = inspectGui(client, opts)
	local screenGuis = inspectScreenGuis(client, opts.viewport)
	local surfaceGuis = inspectSurfaceGuis(sim.server.workspace, client)
	local remotes = inspectRemotes(sim, needle)
	local players = inspectPlayers(sim)
	local warningCount = if logs then logs.warningCount else 0
	return sanitize({
		project = sim.projectName,
		clock = sim.scheduler.now,
		summary = {
			ok = #errors == 0 and #waits == 0 and #failed == 0 and (datastore == nil or datastore.failedCount == 0),
			errorCount = #errors, warningCount = warningCount, hangingWaitCount = #waits,
			assetFailedCount = #failed, datastoreFailedCount = if datastore then datastore.failedCount else 0,
			playerCount = #players, remoteCallCount = remotes.totalCalls, remoteRecentCount = #remotes.recent,
			guiItemCount = gui.totalCount, clickableCount = gui.clickableCount,
			screenGuiCount = #screenGuis, surfaceGuiCount = #surfaceGuis,
			uiIssueCount = if uiAudit then uiAudit.total else 0, latencyMs = latencyMs,
		},
		players = players,
		gui = gui,
		screenGuis = screenGuis,
		surfaceGuis = surfaceGuis,
		uiAudit = uiAudit,
		workspace = inspectWorkspace(sim.server.workspace, opts.maxModels or 60),
		remotes = remotes,
		logs = logs,
		datastore = datastore,
		diagnostics = {
			errorCount = #errors, errors = shownErrors, hangingWaits = shownWaits,
			assetCalls = #assets, assetFailedCount = #failed, assetFailed = failed,
			latencyMs = latencyMs, hints = hints,
		},
		profile = sim:getProfile(),
	})
end

local function indexed(items, getKey)
	local result = {}
	for _, entry in items or {} do result[getKey(entry)] = entry end
	return result
end

local function indexedUnique(items, getKey)
	local result, seen = {}, {}
	for _, entry in items or {} do
		local base = getKey(entry)
		local count = (seen[base] or 0) + 1
		local key = if count == 1 then base else base .. "#" .. count
		while result[key] ~= nil do
			count += 1
			key = base .. "#" .. count
		end
		seen[base] = count
		result[key] = entry
	end
	return result
end

local function missing(from, other)
	local out = Json.array()
	for key in from do
		if other[key] == nil then table.insert(out, key) end
	end
	table.sort(out)
	return out
end

-- One entry per script + message with addresses, chunk paths and line numbers removed, then one per distinct
-- raw position. An overlay changes the chunk path and shifts lines, so raw text would report old errors as new.
local function errorIndex(entries)
	local index, positions = {}, {}
	for _, entry in entries do
		local raw = tostring(errorMessage(entry)):gsub("0x%x+", "0x?")
		local key = tostring(entry.script) .. "|" .. raw:gsub('%[string "[^"]*"%]:%d+', "[script]")
		local seen = positions[key]
		if not seen then
			seen = { count = 0 }
			positions[key] = seen
		end
		if not seen[raw] then
			seen[raw] = true
			seen.count += 1
			index[key .. "#" .. seen.count] = errorMessage(entry)
		end
	end
	return index
end

local function missingErrors(from, other)
	local out = Json.array()
	for key, message in from do
		if other[key] == nil then table.insert(out, message) end
	end
	table.sort(out)
	return out
end

local function change(before, after)
	return { before = before, after = after, delta = after - before }
end

-- Message -> occurrence count, so repeated identical messages still count as new.
local function messageCounts(entries)
	local counts = {}
	for _, entry in entries or {} do
		local message = if type(entry) == "string" then entry else errorMessage(entry)
		if message ~= nil then counts[message] = (counts[message] or 0) + 1 end
	end
	return counts
end

local function newMessages(before, after)
	local remaining, out = messageCounts(before), Json.array()
	for _, entry in after or {} do
		local message = if type(entry) == "string" then entry else errorMessage(entry)
		if message == nil then continue end
		if (remaining[message] or 0) > 0 then
			remaining[message] -= 1
		else
			table.insert(out, message)
		end
	end
	return out
end

local function sortedChanges(map, keyName)
	local out = Json.array()
	local keys = {}
	for key in map do table.insert(keys, key) end
	table.sort(keys)
	for _, key in keys do
		local row = map[key]
		row[keyName] = key
		table.insert(out, row)
	end
	return out
end

local function valueChange(before, after)
	local row = { before = before, after = after }
	if type(before) == "number" and type(after) == "number" then row.delta = after - before end
	return row
end

-- Compares two AgentTools.inspect() results (before/after an --act script).
function AgentTools.diffInspectSnapshots(before, after)
	before, after = before or {}, after or {}

	local leaderstats = Json.array()
	local beforePlayers = indexed(before.players, function(p) return p.name end)
	for _, player in after.players or {} do
		local old = beforePlayers[player.name]
		local oldStats = old and old.leaderstats or {}
		local stats = player.leaderstats or {}
		local changes = {}
		for stat, value in stats do
			if oldStats[stat] ~= value then changes[stat] = valueChange(oldStats[stat], value) end
		end
		for stat, value in oldStats do
			if stats[stat] == nil then changes[stat] = valueChange(value, nil) end
		end
		for _, row in sortedChanges(changes, "stat") do
			row.player = player.name
			table.insert(leaderstats, row)
		end
	end

	local attrs = {}
	local beforeAttrs = before.workspace and before.workspace.attributes or {}
	local afterAttrs = after.workspace and after.workspace.attributes or {}
	for key, value in afterAttrs do
		if beforeAttrs[key] ~= value then attrs[key] = valueChange(beforeAttrs[key], value) end
	end
	for key, value in beforeAttrs do
		if afterAttrs[key] == nil then attrs[key] = valueChange(value, nil) end
	end

	local remotes = {}
	local function path(row) return row.path end
	local beforeRemotes = indexed(before.remotes and before.remotes.items, path)
	for _, row in after.remotes and after.remotes.items or {} do
		local old = beforeRemotes[row.path]
		local delta = (row.calls or 0) - (old and old.calls or 0)
		if delta ~= 0 then remotes[row.path] = { before = old and old.calls or 0, after = row.calls or 0, delta = delta } end
	end

	local guiText = {}
	local beforeGui = indexedUnique(before.gui and before.gui.items, path)
	local afterGui = indexedUnique(after.gui and after.gui.items, path)
	for key, row in afterGui do
		local old = beforeGui[key]
		if old and old.text ~= row.text then guiText[key] = { before = old.text, after = row.text } end
	end

	local beforeWarnings = before.logs and before.logs.warnings
	local afterWarnings = after.logs and after.logs.warnings
	return {
		leaderstats = leaderstats,
		workspaceAttributes = sortedChanges(attrs, "key"),
		remotesFired = sortedChanges(remotes, "path"),
		remoteCallDelta = ((after.remotes and after.remotes.totalCalls) or 0) - ((before.remotes and before.remotes.totalCalls) or 0),
		guiText = sortedChanges(guiText, "path"),
		guiAdded = missing(afterGui, beforeGui),
		guiRemoved = missing(beforeGui, afterGui),
		newErrors = newMessages(before.diagnostics and before.diagnostics.errors, after.diagnostics and after.diagnostics.errors),
		newWarnings = newMessages(beforeWarnings, afterWarnings),
		errorCountDelta = ((after.diagnostics and after.diagnostics.errorCount) or 0) - ((before.diagnostics and before.diagnostics.errorCount) or 0),
		warningCountDelta = ((after.logs and after.logs.warningCount) or 0) - ((before.logs and before.logs.warningCount) or 0),
	}
end

-- Deterministic metrics only: wall-clock boot time varies run to run and is left out.
local function profileMetrics(profile)
	local sum, peak = 0, 0
	local samples = profile.stepSamplesMs
	for _, ms in samples do
		sum += ms
		peak = math.max(peak, ms)
	end
	return {
		avgStepMs = if #samples > 0 then sum / #samples else 0,
		maxStepMs = peak,
		frameDesc = profile.maxFrameGetDescendants,
		raycasts = profile.raycasts,
	}
end

local defaultResolutions = { { w = 1280, h = 720 }, { w = 800, h = 450 }, { w = 667, h = 375 } }

-- Fingerprint -> issue across every resolution. Keys carry no pixels, so 1px drift is not a change.
local function auditIssues(sim, resolutions, audits)
	local issues = {}
	if not audits and not sim.clients[1] then return issues end
	for _, size in audits or resolutions do
		local label = size.resolution or size.label or string.format("%dx%d", size.w, size.h)
		local found = size.issues or sim:auditUI(1, { viewport = Vector2.new(size.w, size.h) })
		if not audits then Fingerprint.tagAuditIssues(label, found) end
		for _, issue in found do
			issues[issue.fingerprint] = {
				fingerprint = issue.fingerprint, resolution = label, kind = issue.kind, path = issue.path,
				severity = issue.severity, message = issue.message,
			}
		end
	end
	return issues
end

local function waitIndex(sim)
	return Fingerprint.index(collectWaits(sim))
end

local function changedAttributes(before, after)
	local changed = {}
	for key, value in before do
		if value ~= after[key] then changed[key] = { before = sanitize(value), after = sanitize(after[key]) } end
	end
	for key, value in after do
		if before[key] == nil then changed[key] = { after = sanitize(value) } end
	end
	return changed
end

local function rectMoved(a, b)
	return math.abs(a.x - b.x) > 0.5 or math.abs(a.y - b.y) > 0.5 or math.abs(a.w - b.w) > 0.5 or math.abs(a.h - b.h) > 0.5
end

function AgentTools.diff(baselineSim, patchedSim, opts)
	local resolutions = (opts and opts.resolutions) or defaultResolutions
	if type(resolutions) == "string" then
		local parsed = {}
		for spec in resolutions:gmatch("[^,]+") do
			local w, h = trim(spec):match("^(%d+)[xX](%d+)$")
			assert(w and h, "Invalid audit resolution: " .. spec)
			table.insert(parsed, { w = tonumber(w), h = tonumber(h) })
		end
		resolutions = parsed
	end
	-- Audit first: callbacks that throw while the viewport resizes must land in the error diff.
	local beforeAudit = auditIssues(baselineSim, resolutions, opts and opts.baseAudits)
	local afterAudit = auditIssues(patchedSim, resolutions, opts and opts.patchedAudits)
	local beforeErrors, afterErrors = errorIndex(baselineSim:getErrors()), errorIndex(patchedSim:getErrors())
	local errors = { added = missingErrors(afterErrors, beforeErrors), fixed = missingErrors(beforeErrors, afterErrors) }
	local addedFps = missing(afterAudit, beforeAudit)
	local addedIssues = Json.array()
	for _, fp in addedFps do table.insert(addedIssues, afterAudit[fp]) end
	local uiAudit = { added = addedFps, fixed = missing(beforeAudit, afterAudit), addedIssues = addedIssues }

	local beforeWaits, afterWaits = waitIndex(baselineSim), waitIndex(patchedSim)
	local waits = change(#AgentTools.pendingWaits(baselineSim), #AgentTools.pendingWaits(patchedSim))
	waits.baseline, waits.patched = waits.before, waits.after
	waits.added, waits.removed = missing(afterWaits, beforeWaits), missing(beforeWaits, afterWaits)

	local regressions = Json.array()
	if #errors.added > 0 then table.insert(regressions, "New runtime errors: " .. #errors.added) end
	if #uiAudit.added > 0 then table.insert(regressions, "New UI audit issues: " .. #uiAudit.added) end
	if #waits.added > 0 then table.insert(regressions, "New hanging waits: " .. #waits.added) end

	local beforeProfile, afterProfile = profileMetrics(baselineSim:getProfile()), profileMetrics(patchedSim:getProfile())
	local profile = {}
	for key, before in beforeProfile do profile[key] = change(before, afterProfile[key]) end

	local beforeWorld = inspectWorkspace(baselineSim.server.workspace, math.huge)
	local afterWorld = inspectWorkspace(patchedSim.server.workspace, math.huge)
	local function name(row) return row.name end
	local beforeModels, afterModels = indexedUnique(beforeWorld.models, name), indexedUnique(afterWorld.models, name)
	local attributes = changedAttributes(beforeWorld.attributes, afterWorld.attributes)
	local workspace = {
		partCountDelta = afterWorld.partCount - beforeWorld.partCount,
		addedModels = missing(afterModels, beforeModels),
		removedModels = missing(beforeModels, afterModels),
		changedAttributes = attributes,
	}

	local function path(row) return row.path end
	local beforeGui = indexedUnique(inspectGui(baselineSim.clients[1], { maxGui = math.huge }).items, path)
	local afterGui = indexedUnique(inspectGui(patchedSim.clients[1], { maxGui = math.huge }).items, path)
	local textChanges, rectChanges, clickableChanges = Json.array(), Json.array(), Json.array()
	for key, row in beforeGui do
		local after = afterGui[key]
		if not after then continue end
		if row.text ~= after.text then
			table.insert(textChanges, { path = key, before = row.text, after = after.text })
		end
		if rectMoved(row.rect, after.rect) then
			table.insert(rectChanges, { path = key, before = row.rect, after = after.rect })
		end
		if row.clickable ~= after.clickable then
			table.insert(clickableChanges, { path = key, before = row.clickable, after = after.clickable })
		end
	end
	local function byPath(a, b) return a.path < b.path end
	table.sort(textChanges, byPath)
	table.sort(rectChanges, byPath)
	table.sort(clickableChanges, byPath)

	local beforeRemotes, afterRemotes = inspectRemotes(baselineSim), inspectRemotes(patchedSim)
	local beforePaths, afterPaths = indexed(beforeRemotes.items, path), indexed(afterRemotes.items, path)
	local callDeltas = {}
	for key, row in afterPaths do
		local old = beforePaths[key]
		local delta = row.calls - (old and old.calls or 0)
		if delta ~= 0 then callDeltas[key] = { before = old and old.calls or 0, after = row.calls, delta = delta } end
	end
	for key, row in beforePaths do
		if not afterPaths[key] and row.calls ~= 0 then callDeltas[key] = { before = row.calls, after = 0, delta = -row.calls } end
	end
	return {
		ok = #regressions == 0, regressions = regressions, errors = errors, uiAudit = uiAudit,
		profile = profile, workspace = workspace, hangingWaits = waits,
		gui = {
			addedElements = missing(afterGui, beforeGui), removedElements = missing(beforeGui, afterGui),
			textChanges = textChanges, rectChanges = rectChanges, clickableChanges = clickableChanges,
		},
		remotes = {
			addedRemotes = missing(afterPaths, beforePaths), removedRemotes = missing(beforePaths, afterPaths),
			trafficDelta = afterRemotes.totalCalls - beforeRemotes.totalCalls,
			callDeltas = sortedChanges(callDeltas, "path"),
		},
	}
end

local function clickableButtons(client)
	local layout, root, viewport, inset = client.layout, client.playerGui, client.viewport, client.guiInset
	local buttons = {}
	for _, record in layout:computeAll(root, viewport, inset).order do
		local button = record.inst
		if not record.effectiveVisible or not button:IsA("GuiButton") then continue end
		local clip, turn = record.clipRect, math.rad(record.absRot)
		local cos, sin = math.abs(math.cos(turn)), math.abs(math.sin(turn))
		local w, h = record.absSize.X, record.absSize.Y
		local s = Vector2.new(w * cos + h * sin, w * sin + h * cos) -- the box around the rotated button
		local p = layout:drawnCenter(record) - s / 2
		local left, top = math.max(p.X, clip.x), math.max(p.Y, clip.y)
		local right, bottom = math.min(p.X + s.X, clip.x + clip.w), math.min(p.Y + s.Y, clip.y + clip.h)
		if right <= left or bottom <= top then continue end
		local x, y = (left + right) * 0.5, (top + bottom) * 0.5
		if layout:hitTest(root, x, y, viewport, inset) == button then
			table.insert(buttons, { button = button, path = button:GetFullName(), text = button:_rawGet("Text") or "", x = x, y = y })
		end
	end
	return buttons
end

-- Payload cases for remote fuzzing. `lua` is a source literal for eval repros; `json` is set when
-- the value survives a JSON round trip (so `fireRemote:<path>:[json]` reproduces it exactly).
local FUZZ_CASES = {
	-- No `json` field for nil: JSON decoding `[null]` drops the element in Luau tables, losing arg arity.
	{ name = "nil", val = nil, lua = "nil" },
	{ name = "empty_str", val = "", lua = '""', json = '""' },
	{ name = "neg", val = -1, lua = "-1", json = "-1" },
	{ name = "nan", val = 0 / 0, lua = "0/0" },
	{ name = "inf", val = math.huge, lua = "math.huge" },
	{ name = "huge_num", val = 1e18, lua = "1e18", json = "1e18" },
	{ name = "long_str", val = string.rep("A", 4096), lua = 'string.rep("A", 4096)' },
	{ name = "table", val = { nested = { a = 1 } }, lua = "{nested={a=1}}", json = '{"nested":{"a":1}}' },
	{ name = "bool", val = false, lua = "false", json = "false" },
}

local function patternList(value)
	if value == nil then return nil end
	local list = {}
	for _, item in if type(value) == "string" then { value } else value do
		for part in tostring(item):gmatch("[^,]+") do
			part = trim(part)
			if part ~= "" then
				local escaped = part:gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0")
				table.insert(list, "^" .. escaped:gsub("%*", ".*"):gsub("%?", ".") .. "$")
			end
		end
	end
	return list
end

local function globMatch(patterns, remote, path)
	for _, pattern in patterns do
		if path:match(pattern) or remote.Name:match(pattern) or path:gsub("^ReplicatedStorage%.", ""):match(pattern) then
			return true
		end
	end
	return false
end

-- Luau expression that reaches `inst` from `game`, for eval repros.
local function luauPath(inst)
	local chain, node = {}, inst
	while node.Parent and node.Parent.Parent do
		table.insert(chain, 1, string.format("[%q]", node.Name))
		node = node.Parent
	end
	return string.format("game:GetService(%q)", node.ClassName) .. table.concat(chain)
end

local function remoteRepro(remote, path, args)
	local isFunction = remote:IsA("RemoteFunction")
	if not isFunction then
		local parts = {}
		for _, case in args do
			if not case.json then parts = nil break end
			table.insert(parts, case.json)
		end
		if parts then return "fireRemote:" .. path .. ":[" .. table.concat(parts, ",") .. "]" end
	end
	local literals = {}
	for _, case in args do table.insert(literals, case.lua) end
	return string.format("eval:%s:%s(%s)", luauPath(remote), if isFunction then "InvokeServer" else "FireServer", table.concat(literals, ", "))
end

function AgentTools.fuzz(sim, opts)
	opts = opts or {}
	local seed = opts.seed or 1
	local steps = math.max(0, math.floor(opts.steps or 15))
	local fps = opts.fps or 30
	local random = Datatypes.Random.new(seed)
	local client = sim.clients[opts.clientIdx or 1]
	local latency = (sim.replication and sim.replication.latency) or 0
	-- Wait out replication latency plus a short settle window so delayed errors stay attributed.
	local settleFrames = 2 + math.ceil(latency * fps)
	local allCrashes, crashes, groups, payloadSeen = Json.array(), Json.array(), {}, {}
	local actionsRun, buttonsClicked, remotesFuzzed = 0, 0, 0

	local function errorList() return sim.errors or sim:getErrors() end
	local cursor = #errorList()
	local startupCount, startupErrors = 0, Json.array()
	local gapMessages = {}
	local function isGap(message)
		local gap = message:match("(%[rbxsim%-gap%][^\n]*)")
		if not gap then return false end
		gapMessages[gap] = (gapMessages[gap] or 0) + 1
		return true
	end
	for _, event in errorList() do
		local message = errorMessage(event)
		if not isGap(message) then
			startupCount += 1
			if #startupErrors == LOG_CAP then table.remove(startupErrors, 1) end
			table.insert(startupErrors, message)
		end
	end

	local function record(kind, target, payload, repro, message, event)
		if isGap(message) then return end
		local vm = if event then event.vm else "simulation"
		local scriptName = if event then event.script else "step"
		-- A handler can interpolate the entire payload into its error text. Group by
		-- source location when available, preserving every raw message in allCrashes.
		local line = message:match("^[^\n]+") or message
		local location = gameLocation(line, if type(event) == "table" then event.trace else nil)
		local signature = location or line:gsub("0x%x+", "0x?")
		local entry = { step = actionsRun, kind = kind, target = target, payload = payload, repro = repro,
			error = message, message = message, vm = vm, script = scriptName, signature = signature, location = location }
		table.insert(allCrashes, entry)
		local key = table.concat({kind, target, vm or "?", scriptName or "?", signature}, "|")
		local group = groups[key]
		if not group then
			group = {
				vm = vm, script = scriptName, signature = signature, location = location,
				kind = kind, target = target, errorCount = 0, payloads = Json.array(), step = actionsRun,
				firstError = message, message = message, error = message, repro = repro, payload = payload,
			}
			groups[key], payloadSeen[key] = group, {}
			table.insert(crashes, group)
		end
		group.errorCount += 1
		if payload ~= nil and not payloadSeen[key][payload] then
			payloadSeen[key][payload] = true
			table.insert(group.payloads, payload)
		end
	end

	local function collect(kind, target, payload, repro)
		local errors = errorList()
		local found = {}
		for i = cursor + 1, #errors do
			local message = errorMessage(errors[i])
			found[message] = true
			record(kind, target, payload, repro, message, errors[i])
		end
		cursor = #errors
		return found
	end

	local function settle(count, target, payload, repro)
		local ok, err = pcall(sim.stepFrames, sim, count, fps)
		if not ok then record("step", target, payload, repro, tostring(err)) end
	end

	local function run(kind, target, payload, repro, action)
		actionsRun += 1
		local ok, err = pcall(action)
		settle(settleFrames, target, payload, repro)
		local found = collect(kind, target, payload, repro)
		if not ok and not found[tostring(err)] then
			record(kind, target, payload, repro, tostring(err))
		end
	end

	if client then
		local previousViewport = client.viewport
		if opts.viewport then client:setViewport(opts.viewport) end
		local ok, err = pcall(function()
			for _ = 1, steps do
				local buttons = clickableButtons(client)
				if #buttons == 0 then break end
				local item = buttons[random:NextInteger(1, #buttons)]
				local clicks = random:NextInteger(1, 2)
				local repro = "clickGui:" .. item.path
				if clicks > 1 then repro ..= "; " .. repro end
				run("gui", item.path, item.text, repro, function()
					for _ = 1, clicks do
						local hit = client.layout:hitTest(client.playerGui, item.x, item.y, client.viewport, client.guiInset)
						if hit ~= item.button then break end
						client:clickScreen(item.x, item.y)
						buttonsClicked += 1
					end
				end)
			end
		end)
		if opts.viewport then client:setViewport(previousViewport) end
		if not ok then error(err, 0) end
	end

	local beforeChurn = #allCrashes
	if opts.churnPlayers ~= false then
		local name = "FuzzPlayer_Tmp"
		while sim:getClient(name) do name ..= "_" end
		run("churn", name, nil, string.format("addPlayer:%s; step:3; removePlayer:%s", name, name), function()
			local ok, err = pcall(function()
				sim:addPlayer(name)
				sim:stepFrames(3, fps)
			end)
			if sim:getClient(name) then
				sim:removePlayer(name)
				sim:stepFrames(3, fps)
			end
			if not ok then error(err, 0) end
		end)
	end
	local playerChurnErrors = #allCrashes - beforeChurn

	local remotes = {}
	if opts.exploitRemotes == true and client and client.services and client.services.ReplicatedStorage then
		local allow, deny = patternList(opts.allowRemotes), patternList(opts.denyRemotes)
		local remoteTypes = opts.remoteTypes or "all"
		assert(remoteTypes == "all" or remoteTypes == "event" or remoteTypes == "function",
			"remoteTypes must be all, event or function")
		for _, desc in client.services.ReplicatedStorage:GetDescendants() do
			local isFunction = desc:IsA("RemoteFunction")
			if not (desc:IsA("RemoteEvent") or isFunction) then continue end
			if (remoteTypes == "event" and isFunction) or (remoteTypes == "function" and not isFunction) then continue end
			local path = desc:GetFullName()
			if allow and #allow > 0 and not globMatch(allow, desc, path) then continue end
			if deny and globMatch(deny, desc, path) then continue end
			table.insert(remotes, desc)
		end
		assert(#remotes > 0 or not (allow and #allow > 0), "No remote matches --allow-remote " .. table.concat(
			if type(opts.allowRemotes) == "table" then opts.allowRemotes else { tostring(opts.allowRemotes) }, ", "))
		table.sort(remotes, function(a, b)
			return a:GetFullName() < b:GetFullName()
		end)

		local function fire(remote, args)
			local path = remote:GetFullName()
			local names, values = {}, table.create(#args)
			for i, case in args do
				names[i] = case.name
				values[i] = case.val
			end
			run("remote", path, table.concat(names, ","), remoteRepro(remote, path, args), function()
				remotesFuzzed += 1
				if remote:IsA("RemoteEvent") then
					remote:FireServer(table.unpack(values, 1, #args))
				else
					local done, okInvoke, invokeErr = false, true, nil
					local co = sim.scheduler:_thread(function()
						okInvoke, invokeErr = pcall(function()
							remote:InvokeServer(table.unpack(values, 1, #args))
						end)
						done = true
					end, { vm = client })
					sim.scheduler:spawn(co)
					local maxPump = math.max(settleFrames, math.ceil(0.5 * fps))
					for _ = 1, maxPump do
						if done or coroutine.status(co) == "dead" then break end
						sim:step(1 / fps)
					end
					if not done and coroutine.status(co) ~= "dead" then
						pcall(sim.scheduler.cancel, sim.scheduler, co)
						error(string.format("RemoteFunction timed out after %d frames (%.2fs)", maxPump, maxPump / fps), 0)
					elseif not okInvoke then
						error(invokeErr, 0)
					end
				end
			end)
		end
		-- Every remote gets every single-argument case, then `steps` seeded multi-argument rounds.
		for _, remote in remotes do
			for _, case in FUZZ_CASES do fire(remote, { case }) end
		end
		if #remotes > 0 then
			for _ = 1, steps do
				local remote = remotes[random:NextInteger(1, #remotes)]
				local args = {}
				for i = 1, random:NextInteger(1, 3) do
					args[i] = FUZZ_CASES[random:NextInteger(1, #FUZZ_CASES)]
				end
				fire(remote, args)
			end
		end
	end

	-- Final drain: errors from delayed callbacks (task.delay, latency) still get reported.
	settle(settleFrames + 5, "post-fuzz", nil, nil)
	collect("drain", "post-fuzz", nil, nil)
	local gaps = Json.array(if sim.getSimGaps then sim:getSimGaps() else {})
	if #gaps == 0 then
		for message, count in gapMessages do table.insert(gaps, {message = message, count = count}) end
		table.sort(gaps, function(a, b) return a.message < b.message end)
	end

	return {
		simGaps = gaps, incompleteCoverage = #gaps > 0,
		warning = if #gaps > 0 then "SIM GAPS: incomplete fuzz coverage" else nil,
		ok = #allCrashes == 0, seed = seed, steps = steps, actionsRun = actionsRun, buttonsClicked = buttonsClicked,
		remotesFuzzed = remotesFuzzed, remotesTested = #remotes, playerChurnErrors = playerChurnErrors,
		didNothing = remotesFuzzed == 0 and buttonsClicked == 0,
		latencyMs = math.round(latency * 1000),
		startupErrorCount = startupCount, startupErrors = startupErrors,
		crashCount = #allCrashes, crashes = crashes, allCrashes = allCrashes,
	}
end

AgentTools.evaluate = evaluate

return AgentTools
