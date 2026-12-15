--!nonstrict
--[[
	rbxsim GuiLayout: 2D layout solver for a client's PlayerGui.

	Coordinates:
	  * Internally (records, draw list, hitTest, audit) everything is in SCREEN
	    space: (0,0) is the top-left of the device viewport.
	  * getAbsolutePosition() returns Roblox semantics: screen position minus the
	    top-bar inset (guiInset or Vector2(0, 36)), so a frame at {0,0} inside a
	    ScreenGui with IgnoreGuiInset=false reports (0,0), and inside an
	    IgnoreGuiInset=true ScreenGui reports (0,-36).

	Per ScreenGui, the effective inset is Vector2.zero when IgnoreGuiInset is
	true, otherwise guiInset (default Vector2(0, 36)).
]]

local D = require("../core/Datatypes")
local Vector2 = D.Vector2

local DEFAULT_VIEWPORT = Vector2.new(1280, 720)
local DEFAULT_TOPBAR = Vector2.new(0, 36)
local ZERO2 = Vector2.new(0, 0)

local GuiLayout = {}
GuiLayout.__index = GuiLayout

---------------------------------------------------------------------------
-- Duck-typing helpers
---------------------------------------------------------------------------

local function get(inst: any, key: string, default: any?): any
	local ok, v = pcall(function()
		return inst[key]
	end)
	if ok and v ~= nil then
		return v
	end
	return default
end

local SUPER = {
	Frame = "GuiObject",
	ScrollingFrame = "GuiObject",
	CanvasGroup = "GuiObject",
	ViewportFrame = "GuiObject",
	VideoFrame = "GuiObject",
	TextLabel = "GuiLabel",
	ImageLabel = "GuiLabel",
	GuiLabel = "GuiObject",
	TextButton = "GuiButton",
	ImageButton = "GuiButton",
	GuiButton = "GuiObject",
	TextBox = "GuiObject",
	GuiObject = "GuiBase2d",
	ScreenGui = "LayerCollector",
	LayerCollector = "GuiBase2d",
	GuiBase2d = "GuiBase",
	UIListLayout = "UIGridStyleLayout",
	UIGridLayout = "UIGridStyleLayout",
	UIPageLayout = "UIGridStyleLayout",
	UITableLayout = "UIGridStyleLayout",
	UIGridStyleLayout = "UILayout",
}

local function isA(inst: any, className: string): boolean
	local ok, res = pcall(function()
		return inst:IsA(className)
	end)
	if ok and type(res) == "boolean" then
		return res
	end
	local c = get(inst, "ClassName")
	local guard = 0
	while c ~= nil and guard < 16 do
		if c == className then
			return true
		end
		c = SUPER[c]
		guard += 1
	end
	return false
end

local function children(inst: any): { any }
	local ok, res = pcall(function()
		return inst:GetChildren()
	end)
	if ok and type(res) == "table" then
		return res
	end
	return {}
end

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

local function findChildOfClass(inst: any, className: string): any?
	for _, c in children(inst) do
		if isA(c, className) then
			return c
		end
	end
	return nil
end

local function udimPx(u: any, base: number, scale: number): number
	if u == nil then
		return 0
	end
	return u.Scale * base + u.Offset * scale
end

local function rect(x: number, y: number, w: number, h: number)
	return { x = x, y = y, w = w, h = h }
end

local function intersect(a, b)
	local x1 = math.max(a.x, b.x)
	local y1 = math.max(a.y, b.y)
	local x2 = math.min(a.x + a.w, b.x + b.w)
	local y2 = math.min(a.y + a.h, b.y + b.h)
	return rect(x1, y1, math.max(0, x2 - x1), math.max(0, y2 - y1))
end

local function hasText(inst: any): boolean
	return isA(inst, "TextLabel") or isA(inst, "TextButton") or isA(inst, "TextBox")
end

local function isInteractive(inst: any): boolean
	return isA(inst, "GuiButton") or isA(inst, "TextBox") or get(inst, "Active", false) == true
end

local function fullName(inst: any): string
	local ok, res = pcall(function()
		return inst:GetFullName()
	end)
	if ok and type(res) == "string" then
		return res
	end
	return tostring(get(inst, "Name", "?"))
end

---------------------------------------------------------------------------
-- Solver
---------------------------------------------------------------------------

function GuiLayout.new()
	local self = setmetatable({}, GuiLayout)
	self._cache = setmetatable({}, { __mode = "k" })
	return self
end

function GuiLayout:invalidate()
	table.clear(self._cache)
end

-- Size of a GuiObject before layout positioning. Returns size, childScale.
local function computeSize(obj: any, ctx: any): (any, number)
	local s = get(obj, "Size")
	local w, h = 100, 100
	if s then
		w = udimPx(s.X, ctx.size.X, ctx.scale)
		h = udimPx(s.Y, ctx.size.Y, ctx.scale)
	end
	local sizeC = findChildOfClass(obj, "UISizeConstraint")
	if sizeC then
		local mn = get(sizeC, "MinSize", ZERO2)
		local mx = get(sizeC, "MaxSize", Vector2.new(math.huge, math.huge))
		w = math.clamp(w, mn.X, math.max(mn.X, mx.X))
		h = math.clamp(h, mn.Y, math.max(mn.Y, mx.Y))
	end
	local ar = findChildOfClass(obj, "UIAspectRatioConstraint")
	if ar then
		local ratio = get(ar, "AspectRatio", 1)
		if type(ratio) == "number" and ratio > 0 then
			local aType = enumName(get(ar, "AspectType"), "FitWithinMaxSize")
			if aType == "ScaleWithParentSize" then
				local axis = enumName(get(ar, "DominantAxis"), "Width")
				if axis == "Height" then
					w = h * ratio
				else
					h = w / ratio
				end
			else -- FitWithinMaxSize
				if h > 0 and w / h > ratio then
					w = h * ratio
				else
					h = w / ratio
				end
			end
		end
	end
	local childScale = ctx.scale
	local uiScale = findChildOfClass(obj, "UIScale")
	if uiScale then
		local k = get(uiScale, "Scale", 1)
		if type(k) == "number" then
			w *= k
			h *= k
			childScale *= k
		end
	end
	return Vector2.new(math.max(0, w), math.max(0, h)), childScale
end

local function sortItems(items: { any }, sortOrder: string)
	table.sort(items, function(a, b)
		if sortOrder == "LayoutOrder" then
			local la, lb = get(a.inst, "LayoutOrder", 0), get(b.inst, "LayoutOrder", 0)
			if la ~= lb then
				return la < lb
			end
		elseif sortOrder == "Name" then
			local na, nb = tostring(get(a.inst, "Name", "")), tostring(get(b.inst, "Name", ""))
			if na ~= nb then
				return na < nb
			end
		end
		return a.treeIdx < b.treeIdx
	end)
end

local function alignOffset(name: string, free: number, startName: string, endName: string): number
	if name == startName then
		return 0
	elseif name == endName then
		return free
	end
	return free / 2
end

local function applyListLayout(layout: any, items: { any }, ctx: any, result: any)
	local visible = {}
	for _, it in items do
		if get(it.inst, "Visible", true) ~= false then
			table.insert(visible, it)
		end
	end
	sortItems(visible, enumName(get(layout, "SortOrder"), "LayoutOrder"))
	local vertical = enumName(get(layout, "FillDirection"), "Vertical") == "Vertical"
	local hAlign = enumName(get(layout, "HorizontalAlignment"), "Left")
	local vAlign = enumName(get(layout, "VerticalAlignment"), "Top")
	local padU = get(layout, "Padding")
	local pad = udimPx(padU, if vertical then ctx.size.Y else ctx.size.X, ctx.scale)
	local total, cross = 0, 0
	for i, it in visible do
		local main = if vertical then it.size.Y else it.size.X
		local c = if vertical then it.size.X else it.size.Y
		total += main + (if i > 1 then pad else 0)
		cross = math.max(cross, c)
	end
	local cursor
	if vertical then
		cursor = alignOffset(vAlign, ctx.size.Y - total, "Top", "Bottom")
	else
		cursor = alignOffset(hAlign, ctx.size.X - total, "Left", "Right")
	end
	for _, it in visible do
		if vertical then
			local x = alignOffset(hAlign, ctx.size.X - it.size.X, "Left", "Right")
			it.topLeft = ctx.pos + Vector2.new(x, cursor)
			cursor += it.size.Y + pad
		else
			local y = alignOffset(vAlign, ctx.size.Y - it.size.Y, "Top", "Bottom")
			it.topLeft = ctx.pos + Vector2.new(cursor, y)
			cursor += it.size.X + pad
		end
	end
	result.contentSizes[layout] = if vertical then Vector2.new(cross, total) else Vector2.new(total, cross)
end

local function applyGridLayout(layout: any, items: { any }, ctx: any, result: any)
	local visible = {}
	for _, it in items do
		if get(it.inst, "Visible", true) ~= false then
			table.insert(visible, it)
		end
	end
	sortItems(visible, enumName(get(layout, "SortOrder"), "LayoutOrder"))
	local cellU = get(layout, "CellSize")
	local padU = get(layout, "CellPadding")
	local cw = if cellU then udimPx(cellU.X, ctx.size.X, ctx.scale) else 100
	local ch = if cellU then udimPx(cellU.Y, ctx.size.Y, ctx.scale) else 100
	local px = if padU then udimPx(padU.X, ctx.size.X, ctx.scale) else 5
	local py = if padU then udimPx(padU.Y, ctx.size.Y, ctx.scale) else 5
	local horizontal = enumName(get(layout, "FillDirection"), "Horizontal") == "Horizontal"
	local maxCells = get(layout, "FillDirectionMaxCells", 0)
	local n = #visible
	local perLine
	if horizontal then
		perLine = if cw + px > 0 then math.floor((ctx.size.X + px) / (cw + px)) else n
	else
		perLine = if ch + py > 0 then math.floor((ctx.size.Y + py) / (ch + py)) else n
	end
	perLine = math.max(1, perLine)
	if type(maxCells) == "number" and maxCells > 0 then
		perLine = math.min(perLine, maxCells)
	end
	local cols, rows
	if n == 0 then
		cols, rows = 0, 0
	elseif horizontal then
		cols = math.min(n, perLine)
		rows = math.ceil(n / perLine)
	else
		rows = math.min(n, perLine)
		cols = math.ceil(n / perLine)
	end
	local contentW = math.max(0, cols * cw + math.max(0, cols - 1) * px)
	local contentH = math.max(0, rows * ch + math.max(0, rows - 1) * py)
	local hAlign = enumName(get(layout, "HorizontalAlignment"), "Left")
	local vAlign = enumName(get(layout, "VerticalAlignment"), "Top")
	local ox = alignOffset(hAlign, ctx.size.X - contentW, "Left", "Right")
	local oy = alignOffset(vAlign, ctx.size.Y - contentH, "Top", "Bottom")
	local corner = enumName(get(layout, "StartCorner"), "TopLeft")
	local mirrorX = corner == "TopRight" or corner == "BottomRight"
	local mirrorY = corner == "BottomLeft" or corner == "BottomRight"
	for i, it in visible do
		local idx = i - 1
		local col, row
		if horizontal then
			col, row = idx % perLine, math.floor(idx / perLine)
		else
			row, col = idx % perLine, math.floor(idx / perLine)
		end
		local x = col * (cw + px)
		local y = row * (ch + py)
		if mirrorX then
			x = contentW - cw - x
		end
		if mirrorY then
			y = contentH - ch - y
		end
		it.size = Vector2.new(cw, ch)
		it.topLeft = ctx.pos + Vector2.new(ox + x, oy + y)
	end
	result.contentSizes[layout] = Vector2.new(contentW, contentH)
end

-- Collect GuiObjects under a container (flattening Folders) plus the layout object.
local function collectGuiChildren(container: any, out: { any }, layoutOut: { any })
	for _, c in children(container) do
		if isA(c, "GuiObject") then
			table.insert(out, c)
		elseif isA(c, "UIGridLayout") or isA(c, "UIListLayout") then
			if layoutOut[1] == nil then
				layoutOut[1] = c
			end
		elseif isA(c, "Folder") then
			local sub = {}
			collectGuiChildren(c, sub, {}) -- layouts inside folders don't affect outer siblings
			for _, s in sub do
				table.insert(out, s)
			end
		end
	end
end

function GuiLayout:_processContainer(container: any, ctx: any, sg: any, result: any, state: any)
	local guiChildren, layoutBox = {}, {}
	collectGuiChildren(container, guiChildren, layoutBox)
	local layout = layoutBox[1]

	local items = {}
	for i, obj in guiChildren do
		local size, childScale = computeSize(obj, ctx)
		local item = { inst = obj, size = size, childScale = childScale, treeIdx = i }
		local pos = get(obj, "Position")
		local ap = get(obj, "AnchorPoint", ZERO2)
		local anchor = ctx.pos
		if pos then
			anchor = ctx.pos
				+ Vector2.new(udimPx(pos.X, ctx.size.X, ctx.scale), udimPx(pos.Y, ctx.size.Y, ctx.scale))
		end
		item.topLeft = anchor - Vector2.new(ap.X * size.X, ap.Y * size.Y)
		table.insert(items, item)
	end

	if layout then
		if isA(layout, "UIGridLayout") then
			applyGridLayout(layout, items, ctx, result)
		else
			applyListLayout(layout, items, ctx, result)
		end
	end

	-- Record geometry in tree order (needed for Global ZIndex ordering).
	for _, it in items do
		state.treeSeq += 1
		local obj = it.inst
		local rec = {
			inst = obj,
			screenGui = sg,
			absPos = it.topLeft,
			absSize = it.size,
			absRot = ctx.rot + (get(obj, "Rotation", 0) or 0),
			effectiveVisible = ctx.visible and get(obj, "Visible", true) ~= false and not (isA(obj, "CanvasGroup") and (get(obj, "GroupTransparency", 0) or 0) >= 1),
			zIndex = get(obj, "ZIndex", 1),
			effectiveZIndex = 0,
			clipRect = ctx.clip,
			treeSeq = state.treeSeq,
			paintSeq = 0,
			displayOrder = state.displayOrder,
			sgIndex = state.sgIndex,
			childScale = it.childScale,
		}
		it.rec = rec
		result.records[obj] = rec
		table.insert(state.recs, rec)
	end

	-- Recurse; Sibling mode paints children sorted by ZIndex after their parent.
	local ordered = table.clone(items)
	table.sort(ordered, function(a, b)
		if a.rec.zIndex ~= b.rec.zIndex then
			return a.rec.zIndex < b.rec.zIndex
		end
		return a.treeIdx < b.treeIdx
	end)
	for _, it in ordered do
		local rec = it.rec
		local obj = it.inst
		state.paintSeq += 1
		rec.paintSeq = state.paintSeq
		local w, h = rec.absSize.X, rec.absSize.Y
		local myRect = rect(rec.absPos.X, rec.absPos.Y, w, h)
		local contentPos, contentSize = rec.absPos, rec.absSize
		local isScroll = isA(obj, "ScrollingFrame")
		if isScroll then
			local canvas = get(obj, "CanvasSize")
			local cpos = get(obj, "CanvasPosition", ZERO2)
			local cwid = if canvas then udimPx(canvas.X, w, it.childScale) else w
			local chei = if canvas then udimPx(canvas.Y, h, it.childScale) else h
			contentSize = Vector2.new(if cwid > 0 then cwid else w, if chei > 0 then chei else h)
			contentPos = contentPos - cpos
		end
		local padding = findChildOfClass(obj, "UIPadding")
		if padding then
			local l = udimPx(get(padding, "PaddingLeft"), contentSize.X, it.childScale)
			local r = udimPx(get(padding, "PaddingRight"), contentSize.X, it.childScale)
			local t = udimPx(get(padding, "PaddingTop"), contentSize.Y, it.childScale)
			local b = udimPx(get(padding, "PaddingBottom"), contentSize.Y, it.childScale)
			contentPos = contentPos + Vector2.new(l, t)
			contentSize = Vector2.new(math.max(0, contentSize.X - l - r), math.max(0, contentSize.Y - t - b))
		end
		local clip = ctx.clip
		if isScroll or get(obj, "ClipsDescendants", false) == true then
			clip = intersect(clip, myRect)
		end
		self:_processContainer(obj, {
			pos = contentPos,
			size = contentSize,
			scale = it.childScale,
			visible = rec.effectiveVisible,
			rot = rec.absRot,
			clip = clip,
		}, sg, result, state)
	end
end

local function cacheKey(viewport: any, guiInset: any?): string
	local ins = if guiInset then `{guiInset.X},{guiInset.Y}` else "default"
	return `{viewport.X}x{viewport.Y}|{ins}`
end

function GuiLayout:computeAll(playerGui: any, viewport: any?, guiInset: any?)
	viewport = viewport or DEFAULT_VIEWPORT
	local key = cacheKey(viewport, guiInset)
	local cached = self._cache[playerGui]
	if cached and cached.key == key then
		return cached.result
	end

	local result = {
		records = {}, -- GuiObject -> record
		screens = {}, -- ScreenGui -> { rect, inset, enabled, displayOrder }
		contentSizes = {}, -- UILayout -> Vector2
		order = {}, -- records in global paint order (bottom -> top)
		viewport = viewport,
		topInset = guiInset or DEFAULT_TOPBAR,
	}

	local screenGuis = {}
	for i, c in children(playerGui) do
		if isA(c, "ScreenGui") then
			table.insert(screenGuis, { inst = c, idx = i, order = get(c, "DisplayOrder", 0) })
		end
	end
	table.sort(screenGuis, function(a, b)
		if a.order ~= b.order then
			return a.order < b.order
		end
		return a.idx < b.idx
	end)

	for sgIndex, entry in screenGuis do
		local sg = entry.inst
		local enabled = get(sg, "Enabled", true) ~= false
		local ignoreInset = get(sg, "IgnoreGuiInset", false) == true
		local inset = if ignoreInset then ZERO2 else (guiInset or DEFAULT_TOPBAR)
		local rootRect = rect(inset.X, inset.Y, math.max(0, viewport.X - inset.X), math.max(0, viewport.Y - inset.Y))
		result.screens[sg] = {
			rect = rootRect,
			inset = inset,
			enabled = enabled,
			displayOrder = entry.order,
		}
		local state = {
			treeSeq = 0,
			paintSeq = 0,
			recs = {},
			displayOrder = entry.order,
			sgIndex = sgIndex,
		}
		self:_processContainer(sg, {
			pos = Vector2.new(rootRect.x, rootRect.y),
			size = Vector2.new(rootRect.w, rootRect.h),
			scale = 1,
			visible = enabled,
			rot = 0,
			clip = rect(0, 0, viewport.X, viewport.Y),
		}, sg, result, state)

		local global = enumName(get(sg, "ZIndexBehavior"), "Sibling") == "Global"
		local recs = state.recs
		if global then
			table.sort(recs, function(a, b)
				if a.zIndex ~= b.zIndex then
					return a.zIndex < b.zIndex
				end
				return a.treeSeq < b.treeSeq
			end)
			for _, r in recs do
				r.effectiveZIndex = r.zIndex
			end
		else
			table.sort(recs, function(a, b)
				return a.paintSeq < b.paintSeq
			end)
			for _, r in recs do
				r.effectiveZIndex = r.paintSeq
			end
		end
		for _, r in recs do
			table.insert(result.order, r)
		end
	end

	self._cache[playerGui] = { key = key, result = result }
	return result
end

-- Record lookup; recomputes once if the instance is missing from a stale cache.
function GuiLayout:_record(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	local res = self:computeAll(playerGui, viewport, guiInset)
	local rec = res.records[inst]
	if rec == nil and res.screens[inst] == nil and res.contentSizes[inst] == nil then
		self._cache[playerGui] = nil
		res = self:computeAll(playerGui, viewport, guiInset)
		rec = res.records[inst]
	end
	return rec, res
end

function GuiLayout:getRecord(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	return (self:_record(inst, playerGui, viewport, guiInset))
end

function GuiLayout:getScreenPosition(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	local rec, res = self:_record(inst, playerGui, viewport, guiInset)
	if rec then
		return rec.absPos
	end
	local scr = res.screens[inst]
	if scr then
		return Vector2.new(scr.rect.x, scr.rect.y)
	end
	return ZERO2
end

function GuiLayout:getAbsolutePosition(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	local p = self:getScreenPosition(inst, playerGui, viewport, guiInset)
	local res = self:computeAll(playerGui, viewport, guiInset)
	if res.records[inst] == nil and res.screens[inst] == nil then
		return ZERO2
	end
	return p - res.topInset
end

function GuiLayout:getAbsoluteSize(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	local rec, res = self:_record(inst, playerGui, viewport, guiInset)
	if rec then
		return rec.absSize
	end
	local scr = res.screens[inst]
	if scr then
		return Vector2.new(scr.rect.w, scr.rect.h)
	end
	return ZERO2
end

function GuiLayout:getAbsoluteRotation(inst: any, playerGui: any, viewport: any?, guiInset: any?): number
	local rec = self:_record(inst, playerGui, viewport, guiInset)
	return if rec then rec.absRot else 0
end

function GuiLayout:getAbsoluteContentSize(layoutInst: any, playerGui: any, viewport: any?, guiInset: any?)
	local _, res = self:_record(layoutInst, playerGui, viewport, guiInset)
	return res.contentSizes[layoutInst] or ZERO2
end

---------------------------------------------------------------------------
-- Hit testing, draw list, audit
---------------------------------------------------------------------------

local function visibleRect(rec)
	return intersect(rect(rec.absPos.X, rec.absPos.Y, rec.absSize.X, rec.absSize.Y), rec.clipRect)
end

local function screenEnabled(res, rec): boolean
	local scr = res.screens[rec.screenGui]
	return scr ~= nil and scr.enabled
end

function GuiLayout:hitTest(playerGui: any, x: number, y: number, viewport: any?, guiInset: any?): any?
	local res = self:computeAll(playerGui, viewport, guiInset)
	for i = #res.order, 1, -1 do
		local rec = res.order[i]
		if rec.effectiveVisible and screenEnabled(res, rec) and isInteractive(rec.inst) then
			local r = visibleRect(rec)
			if r.w > 0 and r.h > 0 and x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h then
				return rec.inst
			end
		end
	end
	return nil
end

local function color3Array(c: any, default: { number }): { number }
	if c ~= nil and D.typeof(c) == "Color3" then
		return { c.R, c.G, c.B }
	end
	return default
end

function GuiLayout:buildDrawList(playerGui: any, viewport: any?, guiInset: any?): { any }
	local res = self:computeAll(playerGui, viewport, guiInset)
	local out = {}
	for _, rec in res.order do
		if not (rec.effectiveVisible and screenEnabled(res, rec)) then
			continue
		end
		local inst = rec.inst
		local w, h = rec.absSize.X, rec.absSize.Y
		local sc = rec.childScale or 1
		local corner = 0
		local uiCorner = findChildOfClass(inst, "UICorner")
		if uiCorner then
			local cr = get(uiCorner, "CornerRadius")
			local m = math.min(w, h)
			if cr then
				corner = math.clamp(cr.Scale * m + cr.Offset * sc, 0, m / 2)
			end
		end
		local strokeColor, strokeThickness, strokeTransparency = { 0, 0, 0 }, 0, 1
		local stroke = findChildOfClass(inst, "UIStroke")
		if stroke and get(stroke, "Enabled", true) ~= false then
			strokeColor = color3Array(get(stroke, "Color"), { 0, 0, 0 })
			strokeThickness = get(stroke, "Thickness", 1) * sc
			strokeTransparency = get(stroke, "Transparency", 0)
		end
		local text, textColor, textTransparency, textSize = "", { 0, 0, 0 }, 1, 0
		local textScaled, textWrapped, xAlign, yAlign = false, false, "Center", "Center"
		if hasText(inst) then
			text = tostring(get(inst, "Text", ""))
			textColor = color3Array(get(inst, "TextColor3"), { 0, 0, 0 })
			textTransparency = get(inst, "TextTransparency", 0)
			textSize = get(inst, "TextSize", 14) * sc
			textScaled = get(inst, "TextScaled", false) == true
			textWrapped = get(inst, "TextWrapped", false) == true
			xAlign = enumName(get(inst, "TextXAlignment"), "Center")
			yAlign = enumName(get(inst, "TextYAlignment"), "Center")
		end
		local clip = rec.clipRect
		table.insert(out, {
			id = tostring(get(inst, "__simId", "")),
			name = tostring(get(inst, "Name", "")),
			className = tostring(get(inst, "ClassName", "")),
			path = fullName(inst),
			rect = { rec.absPos.X, rec.absPos.Y, w, h },
			clip = { clip.x, clip.y, clip.w, clip.h },
			zIndex = rec.effectiveZIndex,
			displayOrder = rec.displayOrder,
			bgColor = color3Array(get(inst, "BackgroundColor3"), { 1, 1, 1 }),
			bgTransparency = get(inst, "BackgroundTransparency", 0),
			cornerRadius = corner,
			strokeColor = strokeColor,
			strokeThickness = strokeThickness,
			strokeTransparency = strokeTransparency,
			text = text,
			textColor = textColor,
			textTransparency = textTransparency,
			textSize = textSize,
			textScaled = textScaled,
			textWrapped = textWrapped,
			textXAlign = xAlign,
			textYAlign = yAlign,
			interactive = isInteractive(inst),
		})
	end
	return out
end

function GuiLayout:audit(playerGui: any, viewport: any?, guiInset: any?): { any }
	local res = self:computeAll(playerGui, viewport, guiInset)
	local vp = res.viewport
	local issues = {}
	local function push(severity, kind, rec, message)
		table.insert(issues, {
			severity = severity,
			kind = kind,
			path = fullName(rec.inst),
			rect = { rec.absPos.X, rec.absPos.Y, rec.absSize.X, rec.absSize.Y },
			message = message,
		})
	end

	local buttonsByParent = {}
	for _, rec in res.order do
		if not (rec.effectiveVisible and screenEnabled(res, rec)) then
			continue
		end
		local inst = rec.inst
		local x, y, w, h = rec.absPos.X, rec.absPos.Y, rec.absSize.X, rec.absSize.Y
		local isButton = isA(inst, "GuiButton")
		local isControl = isButton or isA(inst, "TextBox")

		if isControl then
			if x + w <= 0 or y + h <= 0 or x >= vp.X or y >= vp.Y then
				push("error", "offscreen", rec, `{get(inst, "ClassName", "Gui")} is completely off-screen`)
			elseif x < 0 or y < 0 or x + w > vp.X or y + h > vp.Y then
				push("warning", "offscreen_partial", rec, `{get(inst, "ClassName", "Gui")} is partially off-screen`)
			end
		end

		local textStr = if hasText(inst) then tostring(get(inst, "Text", "")) else ""
		if (isButton or textStr ~= "") and (w <= 1 or h <= 1) then
			push("error", "degenerate_size", rec, string.format("degenerate size %.1fx%.1f", w, h))
		end

		if isButton then
			local parent = get(inst, "Parent")
			if parent then
				buttonsByParent[parent] = buttonsByParent[parent] or {}
				table.insert(buttonsByParent[parent], rec)
			end
		end
	end

	for _, list in buttonsByParent do
		for i = 1, #list do
			for j = i + 1, #list do
				local a, b = list[i], list[j]
				local ra = rect(a.absPos.X, a.absPos.Y, a.absSize.X, a.absSize.Y)
				local rb = rect(b.absPos.X, b.absPos.Y, b.absSize.X, b.absSize.Y)
				local inter = intersect(ra, rb)
				local area = inter.w * inter.h
				local smaller = math.min(ra.w * ra.h, rb.w * rb.h)
				if smaller > 0 and area / smaller > 0.25 then
					push(
						"warning",
						"overlapping_buttons",
						b,
						string.format(
							"overlaps sibling button %s by %.0f%%",
							tostring(get(a.inst, "Name", "?")),
							area / smaller * 100
						)
					)
				end
			end
		end
	end
	return issues
end

return GuiLayout
