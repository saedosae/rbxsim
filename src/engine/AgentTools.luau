local fs = require("@lune/fs")
local Luau = require("@lune/luau")
local serde = require("@lune/serde")
local Datatypes = require("../core/Datatypes")
local GuiLayout = require("./GuiLayout")

local AgentTools = {}
local Vector2 = Datatypes.Vector2
local Vector3 = Datatypes.Vector3

local function errorMessage(entry)
	return entry.message or entry.text
end

local function evaluate(sim, receiver, eval, code)
	local before = #sim:getErrors()
	local result = eval(receiver, code)
	local errors = sim:getErrors()
	if #errors > before then
		error(errorMessage(errors[before + 1]), 0)
	end
	return result
end

local function checkAssertion(sim, receiver, eval, code)
	local expression = "return (" .. code .. ")"
	-- Check syntax before evaluating so a valid statement chunk leaves no probe error.
	if pcall(Luau.load, expression) then
		code = expression
	end
	local result = evaluate(sim, receiver, eval, code)
	assert(result, "Assertion failed")
	return result
end

local clientCommands = {
	clickGui = "clickGui",
	clickText = "clickText",
	key = "pressKey",
	keyDown = "keyDown",
	keyUp = "keyUp",
	gamepad = "pressGamepad",
	mode = "setInputMode",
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
	return { total = #issues, issues = issues }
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
		sim:advance(tonumber(arg) or 0, fps)
		return
	elseif command == "step" then
		sim:stepFrames(math.max(0, math.floor(tonumber(arg) or 1)), fps)
		return
	elseif command == "addPlayer" then
		return sim:addPlayer(if arg == "" then nil else arg).Name
	elseif command == "removePlayer" then
		return sim:removePlayer(tonumber(arg) or arg)
	elseif command == "evalServer" then
		return evaluate(sim, sim, sim.evalServer, arg)
	elseif command == "assert" then
		return checkAssertion(sim, sim, sim.evalServer, arg)
	elseif command == "snap" then
		local capture = assert(opts.capture, "No capture callback supplied")
		local parent = arg:match("^(.*[/\\])[^/\\]+$")
		if parent and not fs.isDir(parent) then fs.writeDir(parent) end
		local result = capture(sim, arg, { view = opts.view, noTelemetry = opts.noTelemetry })
		if type(result) == "table" and result.ok == false then
			error("Capture failed: " .. tostring(result.stderr or arg), 0)
		end
		return result
	elseif command == "camera" then
		return setCamera(sim, arg, opts.view)
	end

	local client = sim.clients[opts.clientIdx or 1]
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
	elseif command == "click" or command == "tap" then
		assert(client, "Client not found")
		local x, y = arg:match("^([^,]+),([^,]+)$")
		x, y = tonumber(x), tonumber(y)
		assert(x and y, "Expected coordinates x,y")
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
		return evaluate(sim, client, client.eval, arg)
	elseif command == "assertClient" then
		assert(client, "Client not found")
		return checkAssertion(sim, client, client.eval, arg)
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
	local out = {}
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
	return { ok = true, stepsRun = #log, log = log }
end

local function inspectPlayers(sim)
	local players = {}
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
	local items = {}
	local gui = { viewport = { w = viewport and viewport.X or 0, h = viewport and viewport.Y or 0 }, totalCount = 0, items = items }
	if not client then return gui end
	local needle = opts.filter and opts.filter:lower()
	for _, row in client.layout:buildDrawList(client.playerGui, viewport, client.guiInset) do
		if needle and not (row.path:lower():find(needle, 1, true) or row.text:lower():find(needle, 1, true)
			or row.className:lower():find(needle, 1, true)) then
			continue
		end
		gui.totalCount += 1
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
	local screens = {}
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
	local surfaces = {}
	local function collect(root, useParent)
		for _, gui in root:_rawDescendants() do
			if not gui:IsA("SurfaceGui") or not gui.Enabled then continue end
			local adornee = gui.Adornee or (useParent and gui.Parent)
			if not (adornee and adornee:IsA("BasePart")) then
				if not useParent then continue end
				adornee = nil
			end
			local canvas, texts = gui.CanvasSize, {}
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
	local models, partCount = {}, 0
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

local function inspectRemotes(sim)
	local items, recent, calls = {}, {}, {}
	local traffic = sim.replication.traffic
	for _, entry in traffic do
		calls[entry.remote] = (calls[entry.remote] or 0) + 1
	end
	for _, remote in sim.server.services.ReplicatedStorage:_rawDescendants() do
		if remote:IsA("RemoteEvent") or remote:IsA("RemoteFunction") then
			local path = remote:GetFullName()
			table.insert(items, { path = path, className = remote.ClassName, calls = calls[path] or 0 })
		end
	end
	for index = math.max(1, #traffic - 9), #traffic do
		table.insert(recent, traffic[index])
	end
	return { items = items, totalCalls = #traffic, recent = recent }
end

function AgentTools.inspect(sim, opts)
	opts = opts or {}
	local clientIdx = opts.clientIdx or 1
	local client = sim.clients[clientIdx]
	local uiAudit = if opts.audit == true and client then auditUI(sim, clientIdx, opts.viewport) else nil
	local errors, assets = sim:getErrors(), sim:getAssetLog()
	local failed, waits = {}, {}
	for _, entry in assets do
		if entry.ok == false then table.insert(failed, entry) end
	end
	for _, w in sim:getHangingWaits() do
		table.insert(waits, {
			parent = tostring(w.parent or ""), name = tostring(w.childName or w.name or ""),
			startedAt = w.startedAt, timeout = w.timeout, vmId = w.vmId and tostring(w.vmId) or nil,
		})
	end
	return sanitize({
		project = sim.projectName,
		clock = sim.scheduler.now,
		players = inspectPlayers(sim),
		gui = inspectGui(client, opts),
		screenGuis = inspectScreenGuis(client, opts.viewport),
		surfaceGuis = inspectSurfaceGuis(sim.server.workspace, client),
		uiAudit = uiAudit,
		workspace = inspectWorkspace(sim.server.workspace, opts.maxModels or 60),
		remotes = inspectRemotes(sim),
		diagnostics = {
			errorCount = #errors, errors = errors, hangingWaits = waits,
			assetCalls = #assets, assetFailedCount = #failed, assetFailed = failed,
			latencyMs = math.round((sim.replication.latency or 0) * 1000),
		},
		profile = sim:getProfile(),
	})
end

local function indexed(items, getKey)
	local result = {}
	for _, entry in items do result[getKey(entry)] = entry end
	return result
end

local function missing(from, other)
	local out = {}
	for key in from do
		if other[key] == nil then table.insert(out, key) end
	end
	table.sort(out)
	return out
end

local function change(before, after)
	return { before = before, after = after, delta = after - before }
end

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
		bootWallMs = profile.bootWallMs,
		frameDesc = profile.maxFrameGetDescendants,
		raycasts = profile.raycasts,
	}
end

local defaultResolutions = { { w = 1280, h = 720 }, { w = 800, h = 450 }, { w = 667, h = 375 } }

local function auditIssues(sim, resolutions)
	local issues = {}
	if not sim.clients[1] then return issues end
	for _, size in resolutions do
		local label = size.label or string.format("%dx%d", size.w, size.h)
		for _, issue in sim:auditUI(1, { viewport = Vector2.new(size.w, size.h) }) do
			local key = string.format("%s [%s] %s: %s", label, issue.kind, issue.path, issue.message)
			issues[key] = true
		end
	end
	return issues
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
	local beforeErrors = indexed(baselineSim:getErrors(), errorMessage)
	local afterErrors = indexed(patchedSim:getErrors(), errorMessage)
	local beforeAudit, afterAudit = auditIssues(baselineSim, resolutions), auditIssues(patchedSim, resolutions)
	local errors = { added = missing(afterErrors, beforeErrors), fixed = missing(beforeErrors, afterErrors) }
	local uiAudit = { added = missing(afterAudit, beforeAudit), fixed = missing(beforeAudit, afterAudit) }
	local waits = change(#baselineSim:getHangingWaits(), #patchedSim:getHangingWaits())
	local regressions = {}
	if #errors.added > 0 then table.insert(regressions, "New runtime errors: " .. #errors.added) end
	if #uiAudit.added > 0 then table.insert(regressions, "New UI audit issues: " .. #uiAudit.added) end
	if waits.delta > 0 then table.insert(regressions, "Increased hanging waits: " .. waits.delta) end

	local beforeProfile, afterProfile = profileMetrics(baselineSim:getProfile()), profileMetrics(patchedSim:getProfile())
	local profile = {}
	for key, before in beforeProfile do profile[key] = change(before, afterProfile[key]) end

	local beforeWorld = inspectWorkspace(baselineSim.server.workspace, math.huge)
	local afterWorld = inspectWorkspace(patchedSim.server.workspace, math.huge)
	local function name(row) return row.name end
	local beforeModels, afterModels = indexed(beforeWorld.models, name), indexed(afterWorld.models, name)
	local attributes = changedAttributes(beforeWorld.attributes, afterWorld.attributes)
	local workspace = {
		partCountDelta = afterWorld.partCount - beforeWorld.partCount,
		addedModels = missing(afterModels, beforeModels),
		removedModels = missing(beforeModels, afterModels),
		changedAttributes = attributes,
	}

	local function path(row) return row.path end
	local beforeGui = indexed(inspectGui(baselineSim.clients[1], { maxGui = math.huge }).items, path)
	local afterGui = indexed(inspectGui(patchedSim.clients[1], { maxGui = math.huge }).items, path)
	local textChanges = {}
	for key, row in beforeGui do
		local after = afterGui[key]
		if after and row.text ~= after.text then
			table.insert(textChanges, { path = key, before = row.text, after = after.text })
		end
	end
	table.sort(textChanges, function(a, b) return a.path < b.path end)

	local beforeRemotes, afterRemotes = inspectRemotes(baselineSim), inspectRemotes(patchedSim)
	local beforePaths, afterPaths = indexed(beforeRemotes.items, path), indexed(afterRemotes.items, path)
	return {
		ok = #regressions == 0, regressions = regressions, errors = errors, uiAudit = uiAudit,
		profile = profile, workspace = workspace, hangingWaits = waits,
		gui = { addedElements = missing(afterGui, beforeGui), removedElements = missing(beforeGui, afterGui), textChanges = textChanges },
		remotes = {
			addedRemotes = missing(afterPaths, beforePaths), removedRemotes = missing(beforePaths, afterPaths),
			trafficDelta = afterRemotes.totalCalls - beforeRemotes.totalCalls,
		},
	}
end

local function clickableButtons(client)
	local layout, root, viewport, inset = client.layout, client.playerGui, client.viewport, client.guiInset
	local buttons = {}
	for _, record in layout:computeAll(root, viewport, inset).order do
		local button = record.inst
		if not record.effectiveVisible or not button:IsA("GuiButton") then continue end
		local p, s, clip = record.absPos, record.absSize, record.clipRect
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

function AgentTools.fuzz(sim, opts)
	opts = opts or {}
	local seed = opts.seed or 1
	local random = Datatypes.Random.new(seed)
	local client = sim.clients[opts.clientIdx or 1]
	local crashes, actionsRun, buttonsClicked, remotesFuzzed = {}, 0, 0, 0
	local function run(kind, target, payload, action)
		local before = #sim:getErrors()
		actionsRun += 1
		local ok, err = pcall(action)
		local function record(message)
			table.insert(crashes, { step = actionsRun, kind = kind, target = target, payload = payload, error = message })
		end
		local errors = sim:getErrors()
		if #errors > before then
			for i = before + 1, #errors do record(errorMessage(errors[i])) end
		elseif not ok then
			record(tostring(err))
		end
	end
	if client then
		local previousViewport = client.viewport
		if opts.viewport then client:setViewport(opts.viewport) end
		local ok, err = pcall(function()
			for _ = 1, opts.steps or 15 do
				local buttons = clickableButtons(client)
				if #buttons == 0 then break end
				local item = buttons[random:NextInteger(1, #buttons)]
				local clicks = random:NextInteger(1, 2)
				run("gui", item.path, item.text, function()
					for _ = 1, clicks do
						local hit = client.layout:hitTest(client.playerGui, item.x, item.y, client.viewport, client.guiInset)
						if hit ~= item.button then break end
						client:clickScreen(item.x, item.y)
						buttonsClicked += 1
					end
					sim:stepFrames(2)
				end)
			end
		end)
		if opts.viewport then client:setViewport(previousViewport) end
		if not ok then error(err, 0) end
	end

	local beforeChurn = #crashes
	if opts.churnPlayers ~= false then
		local name = "FuzzPlayer_Tmp"
		while sim:getClient(name) do name ..= "_" end
		run("churn", name, nil, function()
			local ok, err = pcall(function()
				sim:addPlayer(name)
				sim:stepFrames(3)
			end)
			if sim:getClient(name) then
				sim:removePlayer(name)
				sim:stepFrames(3)
			end
			if not ok then error(err, 0) end
		end)
	end
	local playerChurnErrors = #crashes - beforeChurn

	if opts.exploitRemotes == true and client and client.services and client.services.ReplicatedStorage then
		local remotes = {}
		for _, desc in client.services.ReplicatedStorage:GetDescendants() do
			if desc:IsA("RemoteEvent") or desc:IsA("RemoteFunction") then
				table.insert(remotes, desc)
			end
		end
		table.sort(remotes, function(a, b)
			return a:GetFullName() < b:GetFullName()
		end)
		local cases = {
			{ name = "nil", val = nil },
			{ name = "empty_str", val = "" },
			{ name = "neg", val = -1 },
			{ name = "nan", val = 0 / 0 },
			{ name = "inf", val = math.huge },
			{ name = "huge_num", val = 1e18 },
			{ name = "long_str", val = string.rep("A", 4096) },
			{ name = "table", val = { nested = { a = 1 } } },
			{ name = "bool", val = false },
		}
		for _, remote in remotes do
			local path = remote:GetFullName()
			for _, case in cases do
				run("remote", path, case.name, function()
					remotesFuzzed += 1
					if remote:IsA("RemoteEvent") then
						remote:FireServer(case.val)
					else
						remote:InvokeServer(case.val)
					end
					sim:stepFrames(2)
				end)
			end
		end
	end

	return {
		ok = #crashes == 0, seed = seed, actionsRun = actionsRun, buttonsClicked = buttonsClicked,
		remotesFuzzed = remotesFuzzed, playerChurnErrors = playerChurnErrors, crashes = crashes,
	}
end

return AgentTools
