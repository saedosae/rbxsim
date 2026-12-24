--!nonstrict
local GeomOverlay = {}

GeomOverlay.OVERLAY_NAME = "_GeomGuardOverlay"
GeomOverlay.MARKER_TAG = "_GeomGuardMarker"

GeomOverlay.KIND_COLORS = {
	z_fight_coplanar = Color3.fromRGB(255, 210, 40),
	z_fight_transparent = Color3.fromRGB(255, 160, 40),
	component_clip = Color3.fromRGB(255, 50, 70),
	duplicate_part = Color3.fromRGB(255, 80, 220),
	buried_dead = Color3.fromRGB(140, 140, 160),
	turntable_clip = Color3.fromRGB(50, 235, 255),
	viewport_precision = Color3.fromRGB(80, 220, 255),
}

local STRIP_CLASSES = {
	"LuaSourceContainer",
	"JointInstance",
	"WeldConstraint",
	"Constraint",
	"Sound",
	"ProximityPrompt",
	"ClickDetector",
	"ParticleEmitter",
	"Trail",
	"Beam",
	"ForceField",
}

local savedCameraState = nil

local function resolveAudit(opts)
	if opts and opts.geomAudit then
		return opts.geomAudit
	end
	if _G.__GeomAuditModule then
		return _G.__GeomAuditModule
	end
	local okReq, mod = pcall(function()
		return require("../engine/GeomAudit")
	end)
	if okReq and type(mod) == "table" then
		return mod
	end
	if game then
		for _, svcName in { "ReplicatedStorage", "ServerStorage" } do
			local okS, svc = pcall(function()
				return game:GetService(svcName)
			end)
			if okS and svc then
				local found = svc:FindFirstChild("GeomAudit", true) or svc:FindFirstChild("GeomGuard", true)
				if found and found:IsA("ModuleScript") then
					return require(found)
				end
			end
		end
	end
	error("GeomOverlay: GeomAudit module not found")
end

local function envWorkspace(opts)
	if opts and opts.workspace then
		return opts.workspace
	end
	return workspace
end

local function envGuiRoots(opts)
	local ws = envWorkspace(opts)
	if opts and opts.guiRoots then
		return opts.guiRoots
	end
	local roots = {}
	if game then
		local okSG, sg = pcall(function() return game:GetService("StarterGui") end)
		if okSG and sg then table.insert(roots, sg) end
		local okPl, pl = pcall(function() return game:GetService("Players") end)
		if okPl and pl and pl.LocalPlayer then
			local pg = pl.LocalPlayer:FindFirstChild("PlayerGui")
			if pg then table.insert(roots, pg) end
		end
	end
	if ws then
		table.insert(roots, ws)
	end
	return roots
end

local function rawDescendants(root)
	if root == nil then
		return {}
	end
	if type(root) == "table" and type(root._rawDescendants) == "function" then
		return root:_rawDescendants()
	end
	return root:GetDescendants()
end

function GeomOverlay.restoreCamera(opts)
	if not savedCameraState then
		return false
	end
	local ws = envWorkspace(opts)
	local cam = ws and ws.CurrentCamera
	if cam then
		pcall(function()
			cam.CameraType = savedCameraState.cameraType
			cam.CFrame = savedCameraState.cframe
			cam.FieldOfView = savedCameraState.fov
		end)
	end
	savedCameraState = nil
	return true
end

function GeomOverlay.clearMarkers(opts)
	GeomOverlay.restoreCamera(opts)
	local ws = envWorkspace(opts)
	if ws then
		local old = ws:FindFirstChild(GeomOverlay.OVERLAY_NAME)
		if old then
			old:Destroy()
		end
	end
	local removed = 0
	for _, root in envGuiRoots(opts) do
		local toRemove = {}
		for _, d in rawDescendants(root) do
			if d.Name == GeomOverlay.MARKER_TAG then
				table.insert(toRemove, d)
			end
		end
		for _, d in toRemove do
			if d.Parent ~= nil then
				pcall(function() d:Destroy() end)
				removed += 1
			end
		end
	end
	return removed
end

local function ensureOverlayFolder(opts)
	local ws = envWorkspace(opts)
	local folder = ws:FindFirstChild(GeomOverlay.OVERLAY_NAME)
	if not folder then
		folder = Instance.new("Folder")
		folder.Name = GeomOverlay.OVERLAY_NAME
		folder.Archivable = false
		folder.Parent = ws
	end
	return folder
end

local function markWorldPart(overlay, ws, part, color, atPos, label)
	if not overlay or not part or not part:IsA("BasePart") then
		return 0, 0
	end
	local boxes, pins = 0, 0
	local box = Instance.new("SelectionBox")
	box.Adornee = part
	box.Color3 = color
	box.LineThickness = 0.06
	box.SurfaceTransparency = 0.78
	box.SurfaceColor3 = color
	box.Archivable = false
	box.Parent = overlay
	boxes += 1
	if atPos then
		local pin = Instance.new("SphereHandleAdornment")
		pin.Adornee = ws:FindFirstChildOfClass("Terrain") or part
		pin.CFrame = CFrame.new(atPos[1], atPos[2], atPos[3])
		pin.Radius = 0.25
		pin.Color3 = color
		pin.AlwaysOnTop = true
		pin.ZIndex = 10
		pin.Archivable = false
		pin.Parent = overlay
		pins += 1
	end
	if label then
		local bb = Instance.new("BillboardGui")
		bb.Adornee = part
		bb.Size = UDim2.fromOffset(180, 30)
		bb.AlwaysOnTop = true
		bb.Archivable = false
		bb.Parent = overlay
		local txt = Instance.new("TextLabel")
		txt.Size = UDim2.fromScale(1, 1)
		txt.BackgroundColor3 = Color3.fromRGB(16, 18, 28)
		txt.BackgroundTransparency = 0.15
		txt.TextColor3 = color
		txt.TextScaled = true
		txt.Font = Enum.Font.GothamBold
		txt.Text = label
		txt.Archivable = false
		txt.Parent = bb
	end
	return boxes, pins
end

function GeomOverlay.markWorldReport(report, opts)
	opts = opts or {}
	local ws = envWorkspace(opts)
	local overlay = ensureOverlayFolder(opts)
	local maxMarkers = opts.maxMarkers or 50
	local shown, boxes, pins = 0, 0, 0
	for _, f in report.findings or {} do
		if shown >= maxMarkers then
			break
		end
		shown += 1
		local c = GeomOverlay.KIND_COLORS[f.kind] or Color3.fromRGB(255, 80, 80)
		local sA = if f.a and report.solids then report.solids[f.a] else nil
		local sB = if f.b and report.solids then report.solids[f.b] else nil
		if sA and sA.source then
			local b1, p1 = markWorldPart(overlay, ws, sA.source, c, f.at, f.kind)
			boxes += b1
			pins += p1
		end
		if sB and sB.source then
			local b2, p2 = markWorldPart(overlay, ws, sB.source, c, nil, nil)
			boxes += b2
			pins += p2
		end
	end
	return { marked = shown, boxes = boxes, pins = pins }
end

local function shouldStripChild(inst)
	for _, className in STRIP_CLASSES do
		if inst:IsA(className) then
			return true
		end
	end
	return false
end

function GeomOverlay.markViewportFindings(vp, report, cam, stageIndex, opts)
	opts = opts or {}
	if not report then
		return nil
	end
	local markerContainer = vp:FindFirstChildWhichIsA("WorldModel") or vp
	local pinLayer = Instance.new("Frame")
	pinLayer.Name = GeomOverlay.MARKER_TAG
	pinLayer.BackgroundTransparency = 1
	pinLayer.Size = UDim2.fromScale(1, 1)
	pinLayer.ZIndex = 999
	pcall(function() pinLayer.Interactable = false end)
	pinLayer.Archivable = false
	pinLayer.Parent = vp

	local maxMarkers = opts.maxViewportMarkers or 24
	local shown, labels = 0, 0
	for _, f in report.findings or {} do
		if shown >= maxMarkers then
			break
		end
		if f.at then
			shown += 1
			local c = GeomOverlay.KIND_COLORS[f.kind] or Color3.fromRGB(255, 80, 80)
			local marker = Instance.new("Part")
			marker.Name = GeomOverlay.MARKER_TAG
			marker.Anchored = true
			marker.CanCollide = false
			marker.CanQuery = false
			marker.CanTouch = false
			marker.CastShadow = false
			marker.Material = Enum.Material.Neon
			marker.Color = c
			marker.Transparency = if f.kind == "component_clip" or f.kind == "turntable_clip" then 0.35 else 0.1
			marker.Archivable = false
			if f.normal then
				local n = Vector3.new(f.normal[1], f.normal[2], f.normal[3]).Unit
				local pos = Vector3.new(f.at[1], f.at[2], f.at[3]) + n * 0.05
				local up = if math.abs(n.Y) > 0.9 then Vector3.xAxis else Vector3.yAxis
				marker.Size = Vector3.new(0.6, 0.6, 0.08)
				marker.CFrame = CFrame.lookAt(pos, pos + n, up)
			else
				marker.Shape = Enum.PartType.Ball
				marker.Size = Vector3.new(0.55, 0.55, 0.55)
				marker.CFrame = CFrame.new(f.at[1], f.at[2], f.at[3])
			end
			marker.Parent = markerContainer

			if cam then
				local okPt, pt, inFront = pcall(function()
					return cam:WorldToViewportPoint(Vector3.new(f.at[1], f.at[2], f.at[3]))
				end)
				if okPt and pt and inFront then
					local lbl = Instance.new("TextLabel")
					lbl.Name = GeomOverlay.MARKER_TAG
					lbl.Size = UDim2.fromOffset(120, 20)
					lbl.AnchorPoint = Vector2.new(0.5, 0.5)
					lbl.Position = UDim2.fromScale(math.clamp(pt.X, 0.08, 0.92), math.clamp(pt.Y, 0.08, 0.92))
					lbl.BackgroundColor3 = Color3.fromRGB(14, 16, 26)
					lbl.BackgroundTransparency = 0.2
					lbl.TextColor3 = c
					lbl.TextScaled = true
					lbl.Font = Enum.Font.GothamBold
					lbl.Text = f.kind
					lbl.Archivable = false
					lbl.Parent = pinLayer
					labels += 1
				end
			end
		end
	end

	local stageInfo = nil
	if opts.cloneToWorkspace ~= false then
		local overlay = ensureOverlayFolder(opts)
		local stage = Instance.new("Model")
		stage.Name = "ViewportStage_" .. tostring(stageIndex or 1) .. "_" .. vp.Name
		stage.Archivable = false
		stage.Parent = overlay
		local offset = Vector3.new((stageIndex or 1) * 40, 120, 0)
		local solids = report.allSolids or report.solids or {}
		local minX, minY, minZ = math.huge, math.huge, math.huge
		local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
		local clonedCount = 0
		for _, s in solids do
			if s.source and s.source:IsA("BasePart") then
				local copy = s.source:Clone()
				if not copy then
					continue
				end
				copy.Archivable = false
				copy.Anchored = true
				copy.CanCollide = false
				copy.CanQuery = false
				copy.CanTouch = false
				pcall(function() copy:SetAttribute("_GeomStagePart", s.turntableStage == true) end)
				for _, ch in rawDescendants(copy) do
					if shouldStripChild(ch) then
						pcall(function() ch:Destroy() end)
					else
						pcall(function() ch.Archivable = false end)
					end
				end
				copy.CFrame = copy.CFrame + offset
				copy.Parent = stage
				clonedCount += 1
				local p = copy.CFrame.Position
				local sz = copy.Size
				local r = 0.5 * math.sqrt(sz.X * sz.X + sz.Y * sz.Y + sz.Z * sz.Z)
				minX = math.min(minX, p.X - r)
				minY = math.min(minY, p.Y - r)
				minZ = math.min(minZ, p.Z - r)
				maxX = math.max(maxX, p.X + r)
				maxY = math.max(maxY, p.Y + r)
				maxZ = math.max(maxZ, p.Z + r)
			end
		end
		if clonedCount > 0 then
			local cx, cy, cz = (minX + maxX) * 0.5, (minY + maxY) * 0.5, (minZ + maxZ) * 0.5
			local span = math.max(1.0, math.sqrt((maxX - minX) ^ 2 + (maxY - minY) ^ 2 + (maxZ - minZ) ^ 2))
			local dist = math.max(2.5, span * 1.45)
			local cameras = {}
			for _, deg in { 0, 90, 180, 270 } do
				local rad = math.rad(deg)
				table.insert(cameras, {
					angle = deg,
					pos = { cx + math.sin(rad) * dist, cy + span * 0.25, cz + math.cos(rad) * dist },
					lookAt = { cx, cy, cz },
					fov = 50,
				})
			end
			stageInfo = {
				name = stage.Name,
				viewport = vp:GetFullName(),
				clonedParts = clonedCount,
				center = { cx, cy, cz },
				span = span,
				offset = { offset.X, offset.Y, offset.Z },
				cameras = cameras,
			}
		end
	end

	return { markers = shown, labels = labels, stage = stageInfo }
end

function GeomOverlay.cameraNudgeFrame(pos, lookAt, nudgeStuds, fov, opts)
	local ws = envWorkspace(opts)
	local cam = ws and ws.CurrentCamera
	if not cam then
		error("GeomOverlay: CurrentCamera unavailable")
	end
	if not savedCameraState then
		savedCameraState = {
			cameraType = cam.CameraType,
			cframe = cam.CFrame,
			fov = cam.FieldOfView,
		}
	end
	cam.CameraType = Enum.CameraType.Scriptable
	if fov then
		cam.FieldOfView = fov
	end
	local eye = Vector3.new(pos[1], pos[2], pos[3])
	local target = Vector3.new(lookAt[1], lookAt[2], lookAt[3])
	local baseCf = CFrame.lookAt(eye, target)
	local nudge = tonumber(nudgeStuds) or 0
	cam.CFrame = if nudge ~= 0 then baseCf * CFrame.new(nudge, 0, 0) else baseCf
	return cam.CFrame
end

function GeomOverlay.rotateStageDeg(stageModel, pivot, deg)
	local rad = math.rad(deg)
	local pivotCf = CFrame.new(pivot[1], pivot[2], pivot[3])
	local rot = pivotCf * CFrame.Angles(0, rad, 0) * pivotCf:Inverse()
	local rotated = 0
	for _, inst in rawDescendants(stageModel) do
		if inst:IsA("BasePart") then
			local okS, isStage = pcall(function() return inst:GetAttribute("_GeomStagePart") end)
			if not (okS and isStage == true) then
				inst.CFrame = rot * inst.CFrame
				rotated += 1
			end
		end
	end
	return rotated
end

function GeomOverlay.runPlaySoloAudit(opts)
	opts = opts or {}
	local GeomAudit = resolveAudit(opts)
	local ws = envWorkspace(opts)
	GeomOverlay.clearMarkers(opts)

	local worldOpts = {
		mode = "world",
		allowSunkSupport = true,
		detectUntaggedClips = true,
		maxParts = opts.maxParts,
	}
	local wSolids, wStats = GeomAudit.fromInstances(ws, worldOpts)
	local wReport = GeomAudit.audit(wSolids, worldOpts)
	wReport.skippedParked = wStats.skippedParked
	wReport.skippedViewport = wStats.skippedViewport
	wReport.skippedBudget = wStats.skippedBudget
	local worldVisual = if opts.visualize ~= false then GeomOverlay.markWorldReport(wReport, opts) else nil

	local unsupportedTargets = {}
	for _, s in wSolids do
		if (s.shape == "other" or s.nonUniform) and #unsupportedTargets < 12 then
			local span = math.max(1.0, math.sqrt(s.w * s.w + s.h * s.h + s.d * s.d))
			table.insert(unsupportedTargets, {
				name = s.name,
				class = s.class,
				center = { s.x, s.y, s.z },
				span = span,
				cameraPos = { s.x + span * 1.1, s.y + span * 0.45, s.z + span * 1.1 },
			})
		end
	end

	local stages = {}
	local viewportReports = {}
	local seenVp = {}
	local stageIdx = 0
	local overlay = ws:FindFirstChild(GeomOverlay.OVERLAY_NAME)
	if opts.scanViewports ~= false then
		for _, root in envGuiRoots(opts) do
			for _, inst in rawDescendants(root) do
				if not inst:IsA("ViewportFrame") or seenVp[inst] then
					continue
				end
				if overlay and inst:IsDescendantOf(overlay) then
					continue
				end
				seenVp[inst] = true
				if not opts.allViewports and not GeomAudit.isGuiShown(inst) then
					continue
				end
				local vpRep = GeomAudit.auditViewportFrame(inst, opts)
				if vpRep then
					local cam = inst.CurrentCamera or inst:FindFirstChildWhichIsA("Camera")
					local plain = GeomAudit.plain(vpRep, "ViewportFrame:" .. inst:GetFullName())
					table.insert(viewportReports, plain)
					if opts.visualize ~= false and (vpRep.total > 0 or opts.stageAllViewports) then
						stageIdx += 1
						local marked = GeomOverlay.markViewportFindings(inst, vpRep, cam, stageIdx, opts)
						if marked and marked.stage then
							table.insert(stages, marked.stage)
						end
					end
				end
			end
		end
	end

	return {
		ok = wReport.ok,
		world = GeomAudit.plain(wReport, "Workspace"),
		worldVisual = worldVisual,
		viewports = viewportReports,
		stages = stages,
		unsupportedTargets = unsupportedTargets,
	}
end

return GeomOverlay
