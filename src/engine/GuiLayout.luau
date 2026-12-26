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

	Per ScreenGui (see screenInsetMode):
	  * ScreenInsets.None: full viewport, no top-bar or device insets.
	  * DeviceSafeInsets: left/right/bottom device insets, no top-bar inset.
	  * CoreUISafeInsets (default): guiInset (default Vector2(0, 36)) plus device
	    insets; with IgnoreGuiInset=true it behaves as DeviceSafeInsets.
	  * TopbarSafeInsets: the top-bar strip between the left/right device insets.
	safeInsets.top models the top bar itself, so only CoreUISafeInsets applies it.
]]

local D = require("../core/Datatypes")
local Types = require("../core/Types")
local TextMetrics = require("./TextMetrics")
local Vector2 = D.Vector2

local DEFAULT_VIEWPORT = Vector2.new(1280, 720)
local DEFAULT_TOPBAR = Vector2.new(0, 36)
local ZERO2 = Vector2.new(0, 0)

local GuiLayout = {}
GuiLayout.__index = GuiLayout

---------------------------------------------------------------------------
-- Duck-typing helpers
---------------------------------------------------------------------------

local function isInstance(inst: any): boolean
	return type(inst) == "table" and rawget(inst, "__rbxType") == "Instance"
end

local function index(inst: any, key: string): any
	return inst[key]
end

local function get(inst: any, key: string, default: any?): any
	if isInstance(inst) then
		local v = inst.__props[key]
		if v ~= nil then
			return v
		end
	end
	local ok, v = pcall(index, inst, key)
	if ok and v ~= nil then
		return v
	end
	return default
end

local function parentOf(inst: any): any
	return if isInstance(inst) then rawget(inst, "__parent") else get(inst, "Parent")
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
	SurfaceGui = "LayerCollector",
	LayerCollector = "GuiBase2d",
	GuiBase2d = "GuiBase",
	UIListLayout = "UIGridStyleLayout",
	UIGridLayout = "UIGridStyleLayout",
	UIPageLayout = "UIGridStyleLayout",
	UITableLayout = "UIGridStyleLayout",
	UIGridStyleLayout = "UILayout",
}

local function isA(inst: any, className: string): boolean
	if isInstance(inst) then
		return Types.isA(inst.__className, className)
	end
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
	if isInstance(inst) then
		return inst.__children
	end
	local ok, res = pcall(function()
		return inst:GetChildren()
	end)
	if ok and type(res) == "table" then
		return res
	end
	return {}
end

local enumNames = setmetatable({}, { __mode = "k" })

local function enumName(v: any, default: string): string
	if v == nil then
		return default
	end
	local name = enumNames[v]
	if name then
		return name
	end
	if D.typeof(v) == "EnumItem" then
		name = v.Name
		if type(v) == "userdata" then
			enumNames[v] = name
		end
		return name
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

local udims = setmetatable({}, { __mode = "k" })
local udim2s = setmetatable({}, { __mode = "k" })

local function udimPx(u: any, base: number, scale: number): number
	if u == nil then
		return 0
	end
	local known = udims[u]
	if not known then
		if typeof(u) ~= "UDim" then
			return u.Scale * base + u.Offset * scale
		end
		known = { u.Scale, u.Offset }
		udims[u] = known
	end
	return known[1] * base + known[2] * scale
end

local function udim2Px(u: any, baseX: number, baseY: number, scale: number): (number, number)
	local known = udim2s[u]
	if not known then
		if typeof(u) ~= "UDim2" then
			return udimPx(u.X, baseX, scale), udimPx(u.Y, baseY, scale)
		end
		local x, y = u.X, u.Y
		known = { x.Scale, x.Offset, y.Scale, y.Offset }
		udim2s[u] = known
	end
	return known[1] * baseX + known[2] * scale, known[3] * baseY + known[4] * scale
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
	if get(inst, "Interactable", true) == false then
		return false
	end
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

local NO_PROPS = table.freeze({})

local function propsOf(inst: any): any
	return if isInstance(inst) then inst.__props else NO_PROPS
end

local MODIFIERS = { "UIScale", "UIPadding", "UISizeConstraint", "UIAspectRatioConstraint" }
local classRoles = {}

local function rolesOf(inst: any): any
	local class = if isInstance(inst) then inst.__className else nil
	local roles = if class then classRoles[class] else nil
	if not roles then
		local modifiers = {}
		for _, name in MODIFIERS do
			if isA(inst, name) then
				table.insert(modifiers, name)
			end
		end
		roles = {
			object = isA(inst, "GuiObject"),
			group = isA(inst, "CanvasGroup"),
			scrolls = isA(inst, "ScrollingFrame"),
			list = isA(inst, "UIListLayout"),
			grid = isA(inst, "UIGridLayout"),
			folder = isA(inst, "Folder"),
			screen = isA(inst, "ScreenGui"),
			modifiers = if #modifiers > 0 then modifiers else nil,
		}
		roles.layout = roles.list or roles.grid
		roles.used = roles.object or roles.layout or roles.folder or roles.modifiers ~= nil
		if class then
			classRoles[class] = roles
		end
	end
	return roles
end

---------------------------------------------------------------------------
-- Solver
---------------------------------------------------------------------------

function GuiLayout.new()
	local self = setmetatable({}, GuiLayout)
	self._cache = setmetatable({}, { __mode = "k" }) -- playerGui -> assembled result
	self._screenCache = setmetatable({}, { __mode = "k" }) -- ScreenGui -> solved screen
	self._owner = setmetatable({}, { __mode = "kv" }) -- descendant -> ScreenGui it was solved under
	self._counts = setmetatable({}, { __mode = "k" })
	self._partial = setmetatable({}, { __mode = "k" }) -- ScreenGui -> geometry measured so far without solving the screen
	self._known = setmetatable({}, { __mode = "kv" }) -- GuiObject or layout -> the _partial entry it was last read from
	return self
end

-- Properties that never move or reorder anything: every reader takes them live from the instance.
-- GroupTransparency (solved into groupAlpha) and Name (SortOrder.Name) are deliberately absent.
local NON_LAYOUT_PROPS = {}
for name in
	string.gmatch(
		"BackgroundColor3 BackgroundTransparency BorderColor3 TextColor3 TextTransparency TextStrokeColor3 "
			.. "TextStrokeTransparency ImageColor3 ImageTransparency Image Color Transparency GroupColor3 Active "
			.. "AutoButtonColor Selectable NextSelectionUp NextSelectionDown NextSelectionLeft NextSelectionRight "
			.. "SelectionOrder SelectionBehaviorUp SelectionBehaviorDown SelectionBehaviorLeft SelectionBehaviorRight "
			.. "SelectionGroup MaxVisibleGraphemes",
		"%S+"
	)
do
	NON_LAYOUT_PROPS[name] = true
end

-- Not-a-number in one of these can make a full solve throw, so partial measuring is off once one was seen.
local THROWING_PROPS = { ZIndex = true, LayoutOrder = true, DisplayOrder = true, MinSize = true, MaxSize = true }
local canThrow = false

function GuiLayout:_dropPartial(sg: any)
	local partial = self._partial[sg]
	if partial then
		partial.key = nil
		self._partial[sg] = nil
	end
end

function GuiLayout:_dropPartials()
	for _, partial in self._partial do
		partial.key = nil
	end
	table.clear(self._partial)
end

function GuiLayout:_dirtyScreen(sg: any)
	self._screenCache[sg] = nil
	self:_dropPartial(sg)
	table.clear(self._cache) -- reassembly is cheap; other screens stay solved
end

local function screenOf(node: any): any?
	local real = isInstance(node)
	while node do
		if (if real then classRoles[node.__className] or rolesOf(node) else rolesOf(node)).screen then
			return node
		end
		node = if real then rawget(node, "__parent") else parentOf(node)
	end
	return nil
end

-- invalidate() drops everything; invalidate(inst, propKey?) drops only the ScreenGui(s) inst is or was in.
-- After a Parent change, oldParent is the parent before it (false: none).
function GuiLayout:invalidate(inst: any?, propKey: string?, oldParent: any?)
	if inst == nil then
		table.clear(self._cache)
		table.clear(self._screenCache)
		self:_dropPartials()
		return
	end
	if propKey == nil or propKey == "Parent" then
		-- _owner only knows the screens of full solves.
		local left = if oldParent then screenOf(oldParent) else nil
		if oldParent == nil then
			self:_dropPartials()
		elseif left then
			self:_dropPartial(left)
		end
	else
		if NON_LAYOUT_PROPS[propKey] then
			return
		end
		-- Text only moves geometry through AutomaticSize; TextBounds is computed on demand.
		if propKey == "Text" and enumName(get(inst, "AutomaticSize"), "None") == "None" then
			return
		end
		if THROWING_PROPS[propKey] and not canThrow then
			local value = get(inst, propKey)
			canThrow = value ~= value or (type(value) == "table" and (value.X ~= value.X or value.Y ~= value.Y))
		end
	end
	local previous = self._owner[inst]
	if previous then
		self:_dirtyScreen(previous)
	end
	local now = screenOf(inst)
	if now and not rawequal(now, previous) then
		self:_dirtyScreen(now)
	end
end

local computeSize

-- Text area of an object: its size minus any UIPadding, and where it starts.
local function textArea(obj: any, w: number, h: number, childScale: number): (number, number, number, number)
	local left, top = 0, 0
	local pad = findChildOfClass(obj, "UIPadding")
	if pad then
		left, top = udimPx(get(pad, "PaddingLeft"), w, childScale), udimPx(get(pad, "PaddingTop"), h, childScale)
		w -= left + udimPx(get(pad, "PaddingRight"), w, childScale)
		h -= top + udimPx(get(pad, "PaddingBottom"), h, childScale)
	end
	return math.max(0, w), math.max(0, h), left, top
end

local RICH_ENTITIES = { lt = "<", gt = ">", quot = '"', apos = "'", amp = "&" }
-- What RichText shows. Like Studio, markup with a mistake in it is shown as it was written.
local function richToPlain(text: string): string
	local out, open, at = {}, {}, 1
	while true do
		local mark = string.find(text, "[<&]", at)
		table.insert(out, string.sub(text, at, (mark or 0) - 1))
		if not mark then break end
		if string.byte(text, mark) == 38 then
			local name = string.match(text, "^&(#?%w+);", mark)
			local code = name and (tonumber(string.match(name, "^#(%d+)$")) or tonumber(string.match(name, "^#[xX](%x+)$") or "", 16))
			local char = if code and code <= 0x10FFFF then utf8.char(code) else name and RICH_ENTITIES[name]
			if name and not char then return text end
			table.insert(out, char or "&")
			at = mark + if name then #name + 2 else 1
		else
			local _, comment = string.find(text, "^<!%-%-.-%-%->", mark)
			local closing, name, rest = string.match(text, "^<(/?)(%a%w*)([^<>]*)>", mark)
			if comment then
				at = comment + 1
			elseif not name then
				return text
			else
				if closing == "/" then
					if table.remove(open) ~= name then return text end
				elseif string.sub(rest, -1) ~= "/" then
					table.insert(open, name)
				elseif name == "br" then
					table.insert(out, "\n")
				end
				at = mark + 2 + #closing + #name + #rest
			end
		end
	end
	return if #open > 0 then text else table.concat(out)
end

local function plainText(obj: any): string
	local text = tostring(get(obj, "Text", ""))
	if get(obj, "RichText", false) == true then
		return richToPlain(text)
	end
	return text
end

-- Lays the text of an object out in a w x h area (math.huge: no limit yet, for AutomaticSize).
local function layoutText(obj: any, text: string, w: number, h: number, childScale: number): any
	local face = TextMetrics.face(get(obj, "FontFace"))
	local lineHeight = get(obj, "LineHeight", 1)
	lineHeight = if lineHeight == lineHeight then math.clamp(lineHeight, 0, 3) else 1
	local textSize = get(obj, "TextSize", 14)
	textSize = if textSize == textSize then math.clamp(textSize, 1, 100) else 14
	if get(obj, "TextScaled", false) == true and h < math.huge then
		local low, high = 1, 100
		local limit = findChildOfClass(obj, "UITextSizeConstraint")
		if limit then
			low = get(limit, "MinTextSize", 1)
			high = math.max(low, math.min(100, get(limit, "MaxTextSize", 100)))
		end
		local size = TextMetrics.scaledSize(face, text, w, h, low * childScale, high * childScale, lineHeight)
		return TextMetrics.layout(face, text, size, w, h, lineHeight)
	end
	local wrapped = get(obj, "TextWrapped", false) == true and w > 0
	return TextMetrics.layout(face, text, textSize * childScale, if wrapped then w else nil, h, lineHeight)
end

-- Splits a UIListLayout with Wraps=true into lines. `room` is the main-axis space.
local function wrapLines(mains: { number }, crosses: { number }, room: number, gap: number): { any }
	local lines = {}
	local line
	for i, main in mains do
		if not line or line.main + gap + main > room + 1e-3 then
			line = { main = -gap, cross = 0, items = {} }
			table.insert(lines, line)
		end
		line.main += gap + main
		line.cross = math.max(line.cross, crosses[i])
		table.insert(line.items, i)
	end
	return lines
end

-- Forward declaration helper for automatic sizing on list/grid containers.
local function measureAutoChildren(obj: any, parts: any, auto: string, baseW: number, baseH: number, childScale: number, depth: number): (number, number)
	local w, h = baseW, baseH
	local text = if hasText(obj) then plainText(obj) else ""
	if text ~= "" then
		local pad, padW, padH = parts.UIPadding, 0, 0
		if pad then
			padW = udimPx(get(pad, "PaddingLeft"), w, childScale) + udimPx(get(pad, "PaddingRight"), w, childScale)
			padH = udimPx(get(pad, "PaddingTop"), h, childScale) + udimPx(get(pad, "PaddingBottom"), h, childScale)
		end
		-- The caller multiplies the box by the object's own UIScale, but text does not grow in proportion.
		local own = if parts.UIScale then get(parts.UIScale, "Scale", 1) else 1
		if type(own) ~= "number" or not (own > 0) then own = 1 end
		local room = if auto == "Y" then w else math.huge
		local limit = parts.UISizeConstraint and get(parts.UISizeConstraint, "MaxSize")
		if limit then room = math.min(room, limit.X) end
		local laid = layoutText(obj, text, math.max(1, room - padW) * own, math.huge, childScale * own)
		local tw, th = laid.width / own + padW, laid.height / own + padH
		if auto == "X" or auto == "XY" then
			w = math.max(w, tw)
		end
		if auto == "Y" or auto == "XY" then
			h = math.max(h, th)
		end
	end
	local guiChildren, layout = {}, nil
	for _, c in children(obj) do
		local roles = rolesOf(c)
		if roles.object and get(c, "Visible", true) ~= false then
			table.insert(guiChildren, c)
		elseif roles.layout and layout == nil then
			layout = c
		end
	end
	if #guiChildren > 0 then
		local roomW, roomH = math.max(w, 1), math.max(h, 1)
		local pad = parts.UIPadding
		local pl, pr, pt, pb = 0, 0, 0, 0
		if pad then
			pl = udimPx(get(pad, "PaddingLeft"), w, childScale)
			pr = udimPx(get(pad, "PaddingRight"), w, childScale)
			pt = udimPx(get(pad, "PaddingTop"), h, childScale)
			pb = udimPx(get(pad, "PaddingBottom"), h, childScale)
		end
		if layout and rolesOf(layout).list then
			local vertical = enumName(get(layout, "FillDirection"), "Vertical") == "Vertical"
			local gap = udimPx(get(layout, "Padding"), if vertical then h else w, childScale)
			local total, cross = 0, 0
			local mains, crosses = {}, {}
			for i, c in guiChildren do
				local sizeX, sizeY = computeSize(c, propsOf(c), roomW, roomH, childScale, depth + 1)
				local main = if vertical then sizeY else sizeX
				local cr = if vertical then sizeX else sizeY
				mains[i], crosses[i] = main, cr
				total += main + (if i > 1 then gap else 0)
				cross = math.max(cross, cr)
			end
			local mainAxis = if vertical then "Y" else "X"
			if get(layout, "Wraps", false) == true and string.find(auto, mainAxis, 1, true) == nil then
				local room = if vertical then h - pt - pb else w - pl - pr
				cross = -gap
				for _, line in wrapLines(mains, crosses, room, gap) do cross += gap + line.cross end
			end
			local cw = (if vertical then cross else total) + pl + pr
			local ch = (if vertical then total else cross) + pt + pb
			if auto == "X" or auto == "XY" then w = math.max(w, cw) end
			if auto == "Y" or auto == "XY" then h = math.max(h, ch) end
		elseif layout and rolesOf(layout).grid then
			local availW, availH = math.max(0, w - pl - pr), math.max(0, h - pt - pb)
			local cellU, padU = get(layout, "CellSize"), get(layout, "CellPadding")
			local cellW, cellH = 100, 100
			if cellU then
				cellW, cellH = udim2Px(cellU, availW, availH, childScale)
			end
			local padX, padY = 5, 5
			if padU then
				padX, padY = udim2Px(padU, availW, availH, childScale)
			end
			local horizontal = enumName(get(layout, "FillDirection"), "Horizontal") == "Horizontal"
			local maxCells = get(layout, "FillDirectionMaxCells", 0)
			local n = #guiChildren
			local step = if horizontal then cellW + padX else cellH + padY
			local room = if horizontal then availW + padX else availH + padY
			local perLine = if step > 0 then math.max(1, math.floor(room / step)) else n
			if type(maxCells) == "number" and maxCells > 0 then
				-- An axis that grows automatically is not limited by the base size.
				local grows = string.find(auto, if horizontal then "X" else "Y", 1, true) ~= nil
				perLine = if grows then maxCells else math.min(perLine, maxCells)
			end
			local along, across = math.min(n, perLine), math.ceil(n / perLine)
			local cols = if horizontal then along else across
			local rows = if horizontal then across else along
			local cw = cols * cellW + (cols - 1) * padX + pl + pr
			local ch = rows * cellH + (rows - 1) * padY + pt + pb
			if auto == "X" or auto == "XY" then w = math.max(w, cw) end
			if auto == "Y" or auto == "XY" then h = math.max(h, ch) end
		else
			local maxR, maxB = 0, 0
			for _, c in guiChildren do
				local sizeX, sizeY = computeSize(c, propsOf(c), roomW, roomH, childScale, depth + 1)
				local pos = get(c, "Position")
				local ap = get(c, "AnchorPoint", ZERO2)
				local ax, ay = 0, 0
				if pos then
					ax, ay = udim2Px(pos, w, h, childScale)
				end
				local lx = ax - ap.X * sizeX
				local ly = ay - ap.Y * sizeY
				maxR = math.max(maxR, lx + sizeX)
				maxB = math.max(maxB, ly + sizeY)
			end
			if auto == "X" or auto == "XY" then w = math.max(w, maxR + pl + pr) end
			if auto == "Y" or auto == "XY" then h = math.max(h, maxB + pt + pb) end
		end
	end
	return w, h
end

-- Collect GuiObjects under a container (flattening Folders) plus the layout object and the first modifier of each class.
local NO_PARTS = table.freeze({ objects = table.freeze({}) })

local function addObject(parts: any, obj: any, roles: any)
	table.insert(parts.objects, obj)
	if roles.group then
		parts.groups = true
	end
end

local function addFolder(parts: any, folder: any)
	for _, c in children(folder) do
		local roles = rolesOf(c)
		if roles.object then
			addObject(parts, c, roles)
		elseif roles.folder and not roles.layout then -- layouts inside folders don't affect outer siblings
			addFolder(parts, c)
		end
	end
end

local function partsOf(container: any): any
	local parts: any = NO_PARTS
	local real = isInstance(container)
	for _, c in children(container) do
		local roles = if real then classRoles[c.__className] or rolesOf(c) else rolesOf(c)
		if not roles.used then
			continue
		end
		if parts == NO_PARTS then
			parts = { objects = {}, real = real }
		end
		if roles.object then
			addObject(parts, c, roles)
		elseif roles.layout then
			parts.layout = parts.layout or c
		elseif roles.folder then
			addFolder(parts, c)
		end
		if roles.modifiers then
			for _, name in roles.modifiers do
				parts[name] = parts[name] or c
			end
		end
	end
	return parts
end

-- Size of a GuiObject before layout positioning. Returns width, height, childScale and its parts.
computeSize = function(obj: any, props: any, baseW: number, baseH: number, scale: number, depth: number): (number, number, number, any)
	local s = props.Size or get(obj, "Size")
	local w, h = 100, 100
	if s then
		local constraint = enumNames[props.SizeConstraint] or enumName(get(obj, "SizeConstraint"), "RelativeXY")
		w, h = udim2Px(s, if constraint == "RelativeYY" then baseH else baseW, if constraint == "RelativeXX" then baseW else baseH, scale)
	end
	local parts = if props == NO_PROPS or #obj.__children > 0 then partsOf(obj) else NO_PARTS
	local childScale = scale
	local uiScale = parts.UIScale
	local scaleFactor = 1
	if uiScale then
		local k = get(uiScale, "Scale", 1)
		if type(k) == "number" then
			scaleFactor = k
			childScale *= k
		end
	end
	if depth <= 12 then
		local auto = enumNames[props.AutomaticSize] or enumName(get(obj, "AutomaticSize"), "None")
		if auto ~= "None" then
			w, h = measureAutoChildren(obj, parts, auto, w, h, scale, depth)
		end
	end
	local sizeC = parts.UISizeConstraint
	if sizeC then
		local mn = get(sizeC, "MinSize", ZERO2)
		local mx = get(sizeC, "MaxSize", Vector2.new(math.huge, math.huge))
		w = math.clamp(w, mn.X, math.max(mn.X, mx.X))
		h = math.clamp(h, mn.Y, math.max(mn.Y, mx.Y))
	end
	local ar = parts.UIAspectRatioConstraint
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
	w *= scaleFactor
	h *= scaleFactor
	return math.max(0, w), math.max(0, h), childScale, parts
end

local function sortItems(items: { number }, insts: { any }, sortOrder: string)
	local sorted, last = true, nil
	if sortOrder == "LayoutOrder" or sortOrder == "Name" then
		for i, at in items do
			local v = propsOf(insts[at])[sortOrder]
			if v == nil or (i > 1 and v ~= last and not (type(v) == type(last) and last < v)) then
				sorted = false
				break
			end
			last = v
		end
	end
	if sorted then
		return
	end
	table.sort(items, function(a, b)
		if sortOrder == "LayoutOrder" then
			local la, lb = get(insts[a], "LayoutOrder", 0), get(insts[b], "LayoutOrder", 0)
			if la ~= lb then
				return la < lb
			end
		elseif sortOrder == "Name" then
			local na, nb = tostring(get(insts[a], "Name", "")), tostring(get(insts[b], "Name", ""))
			if na ~= nb then
				return na < nb
			end
		end
		return a < b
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

local function visibleItems(first: number, last: number, insts: { any }): { number }
	local visible = {}
	for at = first, last do
		if get(insts[at], "Visible", true) ~= false then
			table.insert(visible, at)
		end
	end
	return visible
end

local function applyListLayout(layout: any, first: number, last: number, ctx: any, solved: any)
	local xs, ys, ws, hs = solved.x, solved.y, solved.w, solved.h
	local visible = visibleItems(first, last, solved.inst)
	sortItems(visible, solved.inst, enumName(get(layout, "SortOrder"), "LayoutOrder"))
	local vertical = enumName(get(layout, "FillDirection"), "Vertical") == "Vertical"
	local hAlign = enumName(get(layout, "HorizontalAlignment"), "Left")
	local vAlign = enumName(get(layout, "VerticalAlignment"), "Top")
	local padU = get(layout, "Padding")
	local pad = udimPx(padU, if vertical then ctx.h else ctx.w, ctx.scale)
	if get(layout, "Wraps", false) == true then
		local mains, crosses = {}, {}
		for i, at in visible do
			mains[i] = if vertical then hs[at] else ws[at]
			crosses[i] = if vertical then ws[at] else hs[at]
		end
		local lines = wrapLines(mains, crosses, if vertical then ctx.h else ctx.w, pad)
		local mainMax, crossTotal = 0, -pad
		for _, line in lines do
			mainMax = math.max(mainMax, line.main)
			crossTotal += pad + line.cross
		end
		crossTotal = math.max(0, crossTotal)
		local crossAt = if vertical then alignOffset(hAlign, ctx.w - crossTotal, "Left", "Right")
			else alignOffset(vAlign, ctx.h - crossTotal, "Top", "Bottom")
		for _, line in lines do
			local mainAt = if vertical then alignOffset(vAlign, ctx.h - line.main, "Top", "Bottom")
				else alignOffset(hAlign, ctx.w - line.main, "Left", "Right")
			for _, i in line.items do
				local at = visible[i]
				if vertical then
					local inset = alignOffset(hAlign, line.cross - ws[at], "Left", "Right")
					xs[at], ys[at] = ctx.x + (crossAt + inset), ctx.y + mainAt
					mainAt += hs[at] + pad
				else
					local inset = alignOffset(vAlign, line.cross - hs[at], "Top", "Bottom")
					xs[at], ys[at] = ctx.x + mainAt, ctx.y + (crossAt + inset)
					mainAt += ws[at] + pad
				end
			end
			crossAt += line.cross + pad
		end
		solved.contentSizes[layout] = if vertical then Vector2.new(crossTotal, mainMax) else Vector2.new(mainMax, crossTotal)
		return
	end
	local total, cross = 0, 0
	for i, at in visible do
		local main = if vertical then hs[at] else ws[at]
		local c = if vertical then ws[at] else hs[at]
		total += main + (if i > 1 then pad else 0)
		cross = math.max(cross, c)
	end
	local cursor
	if vertical then
		cursor = alignOffset(vAlign, ctx.h - total, "Top", "Bottom")
	else
		cursor = alignOffset(hAlign, ctx.w - total, "Left", "Right")
	end
	for _, at in visible do
		if vertical then
			local x = alignOffset(hAlign, ctx.w - ws[at], "Left", "Right")
			xs[at], ys[at] = ctx.x + x, ctx.y + cursor
			cursor += hs[at] + pad
		else
			local y = alignOffset(vAlign, ctx.h - hs[at], "Top", "Bottom")
			xs[at], ys[at] = ctx.x + cursor, ctx.y + y
			cursor += ws[at] + pad
		end
	end
	solved.contentSizes[layout] = if vertical then Vector2.new(cross, total) else Vector2.new(total, cross)
end

local function applyGridLayout(layout: any, first: number, last: number, ctx: any, solved: any)
	local visible = visibleItems(first, last, solved.inst)
	sortItems(visible, solved.inst, enumName(get(layout, "SortOrder"), "LayoutOrder"))
	local cellU = get(layout, "CellSize")
	local padU = get(layout, "CellPadding")
	local cw, ch = 100, 100
	if cellU then
		cw, ch = udim2Px(cellU, ctx.w, ctx.h, ctx.scale)
	end
	local px, py = 5, 5
	if padU then
		px, py = udim2Px(padU, ctx.w, ctx.h, ctx.scale)
	end
	local horizontal = enumName(get(layout, "FillDirection"), "Horizontal") == "Horizontal"
	local maxCells = get(layout, "FillDirectionMaxCells", 0)
	local n = #visible
	local perLine
	if horizontal then
		perLine = if cw + px > 0 then math.floor((ctx.w + px) / (cw + px)) else n
	else
		perLine = if ch + py > 0 then math.floor((ctx.h + py) / (ch + py)) else n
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
	local ox = alignOffset(hAlign, ctx.w - contentW, "Left", "Right")
	local oy = alignOffset(vAlign, ctx.h - contentH, "Top", "Bottom")
	local corner = enumName(get(layout, "StartCorner"), "TopLeft")
	local mirrorX = corner == "TopRight" or corner == "BottomRight"
	local mirrorY = corner == "BottomLeft" or corner == "BottomRight"
	for i, at in visible do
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
		solved.w[at], solved.h[at] = cw, ch
		solved.x[at], solved.y[at] = ctx.x + (ox + x), ctx.y + (oy + y)
	end
	solved.contentSizes[layout] = Vector2.new(contentW, contentH)
end

local COLUMNS = { "inst", "x", "y", "w", "h", "childScale", "parts", "ctx", "rot", "visible", "groupAlpha", "zIndex", "paintSeq" }

local function newSolved(sg: any, displayOrder: number, sgIndex: number, room: number): any
	local solved: any = {
		sg = sg, displayOrder = displayOrder, sgIndex = sgIndex, global = false, shared = false, count = 0, painted = 0, lookups = 0,
		contentSizes = {}, scrolls = {}, recs = {},
	}
	for _, name in COLUMNS do
		solved[name] = table.create(room)
	end
	return solved
end

local function recordAt(solved: any, at: number): any
	local rec = solved.recs[at]
	if not rec then
		local ctx = solved.ctx[at]
		rec = {
			inst = solved.inst[at],
			screenGui = solved.sg,
			absPos = Vector2.new(solved.x[at], solved.y[at]),
			absSize = Vector2.new(solved.w[at], solved.h[at]),
			absRot = solved.rot[at],
			effectiveVisible = solved.visible[at],
			groupAlpha = solved.groupAlpha[at],
			zIndex = solved.zIndex[at],
			effectiveZIndex = if solved.global then solved.zIndex[at] else solved.paintSeq[at],
			clipRect = ctx.clip,
			scroll = ctx.scroll,
			treeSeq = at,
			paintSeq = solved.paintSeq[at],
			displayOrder = solved.displayOrder,
			sgIndex = solved.sgIndex,
			childScale = solved.childScale[at],
			spin = ctx.spin, -- rotated ancestors, nearest first: { x, y, deg, up }
		}
		solved.recs[at] = rec
	end
	return rec
end

local function sortByZIndex(items: { number }, zIndex: { number }): { number }
	table.sort(items, function(a, b)
		if zIndex[a] ~= zIndex[b] then
			return zIndex[a] < zIndex[b]
		end
		return a < b
	end)
	return items
end

local function scrollCanvas(obj: any, x: number, y: number, w: number, h: number, scale: number): (number, number, number, number)
	local canvas = get(obj, "CanvasSize")
	local cpos = get(obj, "CanvasPosition", ZERO2)
	local cwid, chei = w, h
	if canvas then
		cwid, chei = udim2Px(canvas, w, h, scale)
	end
	return x - cpos.X, y - cpos.Y, if cwid > 0 then cwid else w, if chei > 0 then chei else h
end

local function insidePadding(padding: any, x: number, y: number, w: number, h: number, scale: number): (number, number, number, number)
	local l = udimPx(get(padding, "PaddingLeft"), w, scale)
	local r = udimPx(get(padding, "PaddingRight"), w, scale)
	local t = udimPx(get(padding, "PaddingTop"), h, scale)
	local b = udimPx(get(padding, "PaddingBottom"), h, scale)
	return x + l, y + t, math.max(0, w - l - r), math.max(0, h - t - b)
end

local function applyLayout(layout: any, first: number, last: number, ctx: any, solved: any)
	if rolesOf(layout).grid then
		applyGridLayout(layout, first, last, ctx, solved)
	else
		applyListLayout(layout, first, last, ctx, solved)
	end
end

function GuiLayout:_processContainer(parts: any, ctx: any, solved: any)
	local objects, real = parts.objects, parts.real
	local first, last = solved.count + 1, solved.count + #objects
	solved.count = last
	local insts, xs, ys, ws, hs = solved.inst, solved.x, solved.y, solved.w, solved.h
	local scales, inners, contexts = solved.childScale, solved.parts, solved.ctx
	local originX, originY, baseW, baseH, scale = ctx.x, ctx.y, ctx.w, ctx.h, ctx.scale
	local at = first
	for _, obj in objects do
		local props = if real then obj.__props else propsOf(obj)
		local w, h, childScale, inner = computeSize(obj, props, baseW, baseH, scale, 0)
		local pos = props.Position or get(obj, "Position")
		local ap = props.AnchorPoint or get(obj, "AnchorPoint", ZERO2)
		local x, y = originX, originY
		if pos then
			local px, py = udim2Px(pos, baseW, baseH, scale)
			x, y = x + px, y + py
		end
		insts[at] = obj
		xs[at] = x - ap.X * w
		ys[at] = y - ap.Y * h
		ws[at] = w
		hs[at] = h
		scales[at] = childScale
		inners[at] = inner
		contexts[at] = ctx
		at += 1
	end

	local layout = parts.layout
	if layout then
		applyLayout(layout, first, last, ctx, solved)
	end

	-- Record geometry in tree order (needed for Global ZIndex ordering).
	local rots, visibles, alphas, zIndex = solved.rot, solved.visible, solved.groupAlpha, solved.zIndex
	local baseRot, baseVisible, baseAlpha = ctx.rot, ctx.visible, ctx.groupAlpha or 1
	at = first
	for _, obj in objects do
		local props = if real then obj.__props else propsOf(obj)
		local groupAlpha = baseAlpha
		if parts.groups and rolesOf(obj).group then
			groupAlpha *= 1 - math.clamp(get(obj, "GroupTransparency", 0), 0, 1)
		end
		rots[at] = baseRot + (props.Rotation or get(obj, "Rotation", 0) or 0)
		local visible = baseVisible
		if visible then
			visible = props.Visible
			if visible == nil then
				visible = get(obj, "Visible", true)
			end
			visible = visible ~= false and groupAlpha > 0.001
		end
		visibles[at] = visible
		alphas[at] = groupAlpha
		zIndex[at] = props.ZIndex or get(obj, "ZIndex", 1)
		at += 1
	end

	-- Recurse; Sibling mode paints children sorted by ZIndex after their parent.
	local ordered = nil
	for at = first + 1, last do
		local a, b = zIndex[at - 1], zIndex[at]
		if a ~= b and not (type(a) == "number" and type(b) == "number" and a < b) then
			ordered = table.create(last - first + 1)
			for item = first, last do
				table.insert(ordered, item)
			end
			sortByZIndex(ordered, zIndex)
			break
		end
	end
	local paintSeq = solved.paintSeq
	for item = first, last do
		at = if ordered then ordered[item - first + 1] else item
		solved.painted += 1
		paintSeq[at] = solved.painted
		local obj, inner = insts[at], inners[at]
		if #inner.objects == 0 and not inner.layout and propsOf(obj).ClipsDescendants ~= nil then
			continue
		end
		local x, y, w, h, childScale = xs[at], ys[at], ws[at], hs[at], scales[at]
		local contentX, contentY, contentW, contentH = x, y, w, h
		local isScroll = rolesOf(obj).scrolls
		local scroll = ctx.scroll
		if isScroll then
			contentX, contentY, contentW, contentH = scrollCanvas(obj, x, y, w, h, childScale)
			local auto = enumName(get(obj, "AutomaticCanvasSize"), "None")
			scroll = if get(obj, "ScrollingEnabled", true) == false then nil else {
				rec = at, canvas = rect(contentX, contentY, contentW, contentH),
				autoX = auto == "X" or auto == "XY", autoY = auto == "Y" or auto == "XY",
			}
			if scroll then
				table.insert(solved.scrolls, scroll)
			end
		end
		local padding = inner.UIPadding
		if padding then
			contentX, contentY, contentW, contentH = insidePadding(padding, contentX, contentY, contentW, contentH, childScale)
		end
		local clip = ctx.clip
		local spin = ctx.spin
		local turn = (get(obj, "Rotation", 0) or 0) % 360
		if turn ~= 0 then
			spin = { x = x + w / 2, y = y + h / 2, deg = turn, up = spin }
		end
		-- Roblox ignores ClipsDescendants when the object or an ancestor is rotated.
		if not spin and (isScroll or get(obj, "ClipsDescendants", false) == true) then
			clip = intersect(clip, rect(x, y, w, h))
		end
		self:_processContainer(inner, {
			x = contentX,
			y = contentY,
			w = contentW,
			h = contentH,
			scale = childScale,
			visible = visibles[at],
			rot = rots[at],
			clip = clip,
			spin = spin,
			scroll = scroll,
			groupAlpha = alphas[at],
		}, solved)
	end
end

-- One LayerCollector's records in paint order (Sibling or Global ZIndex).
local function paintOrder(solved: any): { any }
	if solved.order then
		return solved.order
	end
	local order = table.create(solved.count)
	if solved.global then
		local items = table.create(solved.count)
		for at = 1, solved.count do
			table.insert(items, at)
		end
		for _, at in sortByZIndex(items, solved.zIndex) do
			table.insert(order, recordAt(solved, at))
		end
	else
		for at = 1, solved.count do
			order[solved.paintSeq[at]] = recordAt(solved, at)
		end
	end
	solved.order = order
	return order
end

function GuiLayout:_solveObjects(root: any, ctx: any, solved: any)
	self:_processContainer(partsOf(root), ctx, solved)
	solved.global = enumName(get(root, "ZIndexBehavior"), "Sibling") == "Global"
	if solved.global then
		for _, z in solved.zIndex do
			if type(z) ~= "number" or z ~= z then
				paintOrder(solved)
				break
			end
		end
	end
	for _, scroll in solved.scrolls do
		scroll.rec = recordAt(solved, scroll.rec)
	end
end

local function isFixed(v: any): boolean
	return type(v) == "table" and table.isfrozen(v)
end

local function cacheKey(viewport: any, guiInset: any?, safe: any?): string
	local ins = if guiInset then `{guiInset.X},{guiInset.Y}` else "default"
	local sk = if safe then `{safe.top or 0},{safe.left or 0},{safe.right or 0},{safe.bottom or 0}` else "none"
	return `{viewport.X}x{viewport.Y}|{ins}|{sk}`
end

-- rbxsim-owned GUI (the simulated core TouchGui) is flagged with a raw __rbxsimInternal field.
local function isInternal(inst: any): boolean
	return type(inst) == "table" and rawget(inst, "__rbxsimInternal") == true
end
GuiLayout.isInternal = isInternal

-- Effective ScreenInsets mode: IgnoreGuiInset=true turns CoreUISafeInsets into DeviceSafeInsets.
local function screenInsetMode(sg: any): string
	local mode = enumName(get(sg, "ScreenInsets"), "CoreUISafeInsets")
	if mode == "CoreUISafeInsets" and get(sg, "IgnoreGuiInset", false) == true then
		return "DeviceSafeInsets"
	end
	return mode
end

-- Where a ScreenGui is, its top-bar inset and mode, and the left, right and bottom device insets it keeps clear of.
local function screenRect(sg: any, viewport: any, guiInset: any?, safe: any?): (any, any, string, number, number, number)
	local mode = screenInsetMode(sg)
	local baseInset = guiInset or DEFAULT_TOPBAR
	local inset = if mode == "CoreUISafeInsets" then baseInset else ZERO2
	local sl, sr, sb = 0, 0, 0
	if safe and mode ~= "None" then
		sl, sr, sb = safe.left or 0, safe.right or 0, safe.bottom or 0
	end
	local rootRect
	if mode == "TopbarSafeInsets" then
		local barH = if baseInset.Y > 0 then baseInset.Y else DEFAULT_TOPBAR.Y
		rootRect = rect(sl, 0, math.max(0, viewport.X - sl - sr), barH)
		sb = 0
	else
		rootRect = rect(
			inset.X + sl,
			inset.Y,
			math.max(0, viewport.X - inset.X - sl - sr),
			math.max(0, viewport.Y - inset.Y - sb)
		)
	end
	return rootRect, inset, mode, sl, sr, sb
end

function GuiLayout:_solveScreen(sg: any, viewport: any, guiInset: any?, safe: any?, displayOrder: number)
	local enabled = get(sg, "Enabled", true) ~= false
	local rootRect, inset, mode, sl, sr, sb = screenRect(sg, viewport, guiInset, safe)
	local solved = newSolved(sg, displayOrder, 0, self._counts[sg] or 0)
	self:_solveObjects(sg, {
		x = rootRect.x,
		y = rootRect.y,
		w = rootRect.w,
		h = rootRect.h,
		scale = 1,
		visible = enabled,
		rot = 0,
		clip = rect(0, 0, viewport.X, viewport.Y),
	}, solved)
	solved.screen = {
		rect = rootRect,
		inset = inset,
		mode = mode,
		safe = { left = sl, right = sr, bottom = sb },
		enabled = enabled,
		displayOrder = displayOrder,
		internal = isInternal(sg),
	}
	-- Remember every descendant (layouts and constraints too) so removing one dirties this screen.
	local owner, solvedScreens, real = self._owner, self._screenCache, isInstance(sg)
	local function own(node: any)
		local previous = owner[node]
		if previous and previous ~= sg and solvedScreens[previous] then
			solvedScreens[previous].shared = true
		end
		owner[node] = sg
		for _, c in if real then node.__children else children(node) do
			own(c)
		end
	end
	own(sg)
	self._counts[sg] = solved.count
	return solved
end

function GuiLayout:_keyOf(viewport: any, guiInset: any?): string
	local safe, last = self.safeInsets, self._lastKey
	if last and safe == nil and rawequal(viewport, last.viewport) and rawequal(guiInset, last.guiInset) then
		return last.key
	end
	local key = cacheKey(viewport, guiInset, safe)
	if safe == nil and isFixed(viewport) and (guiInset == nil or isFixed(guiInset)) then
		self._lastKey = { key = key, viewport = viewport, guiInset = guiInset }
	end
	return key
end

function GuiLayout:_assemble(playerGui: any, viewport: any?, guiInset: any?)
	viewport = viewport or DEFAULT_VIEWPORT
	local safe = self.safeInsets
	local cached = self._cache[playerGui]
	local key = self:_keyOf(viewport, guiInset)
	if cached and cached.key == key then
		return cached
	end

	local result = {
		records = {}, -- GuiObject -> record
		screens = {}, -- ScreenGui -> { rect, inset, mode, safe, enabled, displayOrder }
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

	local screens, solvedOf = {}, {}
	for sgIndex, entry in screenGuis do
		local sg = entry.inst
		local solved = self._screenCache[sg]
		if not solved or solved.key ~= key then
			solved = self:_solveScreen(sg, viewport, guiInset, safe, entry.order)
			solved.key = key
			self._screenCache[sg] = solved
		end
		result.screens[sg] = solved.screen
		for layout, size in solved.contentSizes do
			result.contentSizes[layout] = size
		end
		if solved.sgIndex ~= sgIndex then
			solved.sgIndex = sgIndex
			for _, rec in solved.recs do
				rec.sgIndex = sgIndex
			end
		end
		table.insert(screens, solved)
		solvedOf[sg] = solved
	end

	local shared = false
	for _, solved in screens do
		shared = shared or solved.shared
	end
	cached = {
		key = key, result = result, screens = screens, solvedOf = solvedOf, listed = false, mapped = false, shared = shared,
	}
	self._cache[playerGui] = cached
	return cached
end

function GuiLayout:_listed(playerGui: any, viewport: any?, guiInset: any?)
	local assembled = self:_assemble(playerGui, viewport, guiInset)
	local result = assembled.result
	if not assembled.listed then
		for _, solved in assembled.screens do
			local order = paintOrder(solved)
			table.move(order, 1, #order, #result.order + 1, result.order)
		end
		assembled.listed = true
	end
	return result, assembled
end

local function recordsOf(assembled: any): any
	local records = assembled.result.records
	if not assembled.mapped then
		for _, solved in assembled.screens do
			for at, inst in solved.inst do
				records[inst] = recordAt(solved, at)
			end
		end
		assembled.mapped = true
	end
	return records
end

function GuiLayout:computeAll(playerGui: any, viewport: any?, guiInset: any?)
	local result, assembled = self:_listed(playerGui, viewport, guiInset)
	recordsOf(assembled)
	return result
end

local function onScreen(inst: any, playerGui: any): boolean
	local node = inst
	while node do
		local parent = parentOf(node)
		if parent == playerGui then
			return isA(node, "ScreenGui")
		end
		node = parent
	end
	return false
end

local function slotOf(solved: any, inst: any): number?
	if solved.slots then
		return solved.slots[inst]
	elseif solved.lookups < 50 then
		solved.lookups += 1
		for slot = solved.count, 1, -1 do
			if rawequal(solved.inst[slot], inst) then
				return slot
			end
		end
		return nil
	end
	solved.slots = {}
	for slot, obj in solved.inst do
		solved.slots[obj] = slot
	end
	return solved.slots[inst]
end

function GuiLayout:_find(inst: any, assembled: any): any?
	if assembled.mapped or assembled.shared then
		return recordsOf(assembled)[inst]
	end
	local solved = assembled.solvedOf[self._owner[inst]]
	if solved == nil or not rolesOf(inst).object then
		return nil
	end
	local at = slotOf(solved, inst)
	return if at then recordAt(solved, at) else nil
end

-- Record lookup; recomputes once if the instance is missing from a stale cache.
function GuiLayout:_record(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	local assembled = self:_assemble(playerGui, viewport, guiInset)
	local res = assembled.result
	local rec = self:_find(inst, assembled)
	if rec == nil and res.screens[inst] == nil and res.contentSizes[inst] == nil and onScreen(inst, playerGui) then
		self:invalidate()
		assembled = self:_assemble(playerGui, viewport, guiInset)
		res = assembled.result
		rec = self:_find(inst, assembled)
	end
	return rec, res
end

function GuiLayout:getRecord(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	return (self:_record(inst, playerGui, viewport, guiInset))
end

local insideOf

local function keepBox(partial: any, ctx: any, obj: any, x: number, y: number, w: number, h: number, childScale: number, parts: any): any
	local box = {
		x = x, y = y, w = w, h = h, childScale = childScale, parts = parts,
		absRot = ctx.rot + (propsOf(obj).Rotation or get(obj, "Rotation", 0) or 0),
	}
	partial.boxes[obj] = box
	return box
end

local function placeObject(obj: any, ctx: any): (number, number, number, number, number, any)
	local props = propsOf(obj)
	local w, h, childScale, inner = computeSize(obj, props, ctx.w, ctx.h, ctx.scale, 0)
	local pos = props.Position or get(obj, "Position")
	local ap = props.AnchorPoint or get(obj, "AnchorPoint", ZERO2)
	local x, y = ctx.x, ctx.y
	if pos then
		local px, py = udim2Px(pos, ctx.w, ctx.h, ctx.scale)
		x, y = x + px, y + py
	end
	return x - ap.X * w, y - ap.Y * h, w, h, childScale, inner
end

-- The same numbers _processContainer finds for one object, from its ancestors and list or grid siblings only.
local function boxOf(partial: any, sg: any, obj: any): any?
	local box = partial.boxes[obj]
	if box then
		return box
	end
	local container = parentOf(obj)
	while not rawequal(container, sg) and rolesOf(container).folder do
		container = parentOf(container)
	end
	local ctx = insideOf(partial, sg, container)
	if not ctx then
		return nil
	end
	box = partial.boxes[obj]
	if box == nil and ctx.listed then
		partial.stale = true
		return nil
	end
	return box or keepBox(partial, ctx, obj, placeObject(obj, ctx))
end

insideOf = function(partial: any, sg: any, container: any): any?
	local ctx = partial.insides[container]
	if ctx then
		return ctx
	end
	local parts
	if rawequal(container, sg) then
		local root = partial.root
		parts = partsOf(sg)
		ctx = { x = root.x, y = root.y, w = root.w, h = root.h, scale = 1, rot = 0 }
	else
		local roles = rolesOf(container)
		local box = if roles.object then boxOf(partial, sg, container) else nil
		if not box then
			return nil
		end
		parts = box.parts
		local x, y, w, h, scale = box.x, box.y, box.w, box.h, box.childScale
		if roles.scrolls then
			x, y, w, h = scrollCanvas(container, x, y, w, h, scale)
		end
		if parts.UIPadding then
			x, y, w, h = insidePadding(parts.UIPadding, x, y, w, h, scale)
		end
		ctx = { x = x, y = y, w = w, h = h, scale = scale, rot = box.absRot }
	end
	if parts.layout then
		local objects = parts.objects
		local xs, ys, ws, hs, scales, inners = {}, {}, {}, {}, {}, {}
		for at, obj in objects do
			xs[at], ys[at], ws[at], hs[at], scales[at], inners[at] = placeObject(obj, ctx)
		end
		applyLayout(parts.layout, 1, #objects, ctx, { inst = objects, x = xs, y = ys, w = ws, h = hs, contentSizes = partial.contentSizes })
		for at, obj in objects do
			keepBox(partial, ctx, obj, xs[at], ys[at], ws[at], hs[at], scales[at], inners[at])
		end
		ctx.listed = true
	end
	partial.insides[container] = ctx
	return ctx
end

-- What the Absolute* getters need: the record (or box) of an object, the rect of a ScreenGui, the content size of a layout.
function GuiLayout:_lookup(inst: any, playerGui: any, viewport: any?, guiInset: any?): (any?, any?, any?)
	viewport = viewport or DEFAULT_VIEWPORT
	local key = self:_keyOf(viewport, guiInset)
	local cached = self._cache[playerGui]
	if canThrow or (cached and cached.key == key) or not isInstance(inst) or not isInstance(playerGui) then
		local rec, res = self:_record(inst, playerGui, viewport, guiInset)
		local scr = res.screens[inst]
		return rec, scr and scr.rect, res.contentSizes[inst]
	end
	local known = self._known[inst]
	if known and known.key == key and not self._screenCache[known.sg] and rawequal(parentOf(known.sg), playerGui) then
		return known.boxes[inst], nil, known.contentSizes[inst]
	end
	local sg = inst
	while true do
		local parent = parentOf(sg)
		if parent == nil then
			return nil, nil, nil
		elseif rawequal(parent, playerGui) then
			break
		end
		sg = parent
	end
	if not rolesOf(sg).screen then
		return nil, nil, nil
	end
	local roles = rolesOf(inst)
	local solved = self._screenCache[sg]
	if solved and solved.key == key and not solved.shared then
		if rawequal(inst, sg) then
			return nil, solved.screen.rect, nil
		elseif not roles.object then
			return nil, nil, solved.contentSizes[inst]
		end
		local at = slotOf(solved, inst)
		if at then
			return recordAt(solved, at), nil, nil
		end
	end
	local partial = self._partial[sg]
	if not partial or partial.key ~= key then
		self:_dropPartial(sg)
		partial = {
			key = key, sg = sg, root = screenRect(sg, viewport, guiInset, self.safeInsets),
			boxes = {}, insides = {}, contentSizes = {}, remember = isA(playerGui, "BasePlayerGui"),
		}
		self._partial[sg] = partial
	end
	if rawequal(inst, sg) then
		return nil, partial.root, nil
	end
	local box, size
	if roles.layout then
		insideOf(partial, sg, parentOf(inst))
		size = partial.contentSizes[inst]
	elseif roles.object then
		box = boxOf(partial, sg, inst)
		if box and not box.absSize then
			box.absPos, box.absSize = Vector2.new(box.x, box.y), Vector2.new(box.w, box.h)
		end
	end
	if partial.stale then
		self:invalidate()
		local rec, res = self:_record(inst, playerGui, viewport, guiInset)
		return rec, nil, res.contentSizes[inst]
	end
	if partial.remember and (box or size) then
		self._known[inst] = partial
	end
	return box, nil, size
end

-- The PlayerGui an object was last read under, as long as nothing on its screen changed since.
function GuiLayout:rootOf(inst: any): any?
	local known = self._known[inst]
	return if known and known.key then parentOf(known.sg) else nil
end

function GuiLayout:getScreenPosition(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	local rec, screen = self:_lookup(inst, playerGui, viewport, guiInset)
	if rec then
		return rec.absPos
	end
	return if screen then Vector2.new(screen.x, screen.y) else ZERO2
end

function GuiLayout:getAbsolutePosition(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	local rec, screen = self:_lookup(inst, playerGui, viewport, guiInset)
	if rec then
		return rec.absPos - (guiInset or DEFAULT_TOPBAR)
	end
	return if screen then Vector2.new(screen.x, screen.y) - (guiInset or DEFAULT_TOPBAR) else ZERO2
end

function GuiLayout:getAbsoluteSize(inst: any, playerGui: any, viewport: any?, guiInset: any?)
	local rec, screen = self:_lookup(inst, playerGui, viewport, guiInset)
	if rec then
		return rec.absSize
	end
	return if screen then Vector2.new(screen.w, screen.h) else ZERO2
end

function GuiLayout:getAbsoluteRotation(inst: any, playerGui: any, viewport: any?, guiInset: any?): number
	local rec = self:_lookup(inst, playerGui, viewport, guiInset)
	return if rec then rec.absRot else 0
end

function GuiLayout:getAbsoluteContentSize(layoutInst: any, playerGui: any, viewport: any?, guiInset: any?)
	local _, _, size = self:_lookup(layoutInst, playerGui, viewport, guiInset)
	return size or ZERO2
end

-- Rendered text extent and whether it fits (GuiObject.TextBounds / TextFits).
function GuiLayout:_textMetrics(obj: any, playerGui: any, viewport: any?, guiInset: any?): (number, number, boolean)
	local text = plainText(obj)
	if text == "" then
		return 0, 0, true
	end
	local rec = self:_lookup(obj, playerGui, viewport, guiInset)
	if not rec then
		local laid = layoutText(obj, text, 0, math.huge, 1)
		return laid.width, laid.height, true
	end
	local sc = rec.childScale or 1
	local w, h = textArea(obj, rec.absSize.X, rec.absSize.Y, sc)
	local laid = layoutText(obj, text, w, h, sc)
	return laid.width, laid.height, laid.fits and laid.width <= w + 1
end

function GuiLayout:getTextBounds(obj: any, playerGui: any, viewport: any?, guiInset: any?)
	local tw, th = self:_textMetrics(obj, playerGui, viewport, guiInset)
	return Vector2.new(tw, th)
end

function GuiLayout:getTextFits(obj: any, playerGui: any, viewport: any?, guiInset: any?): boolean
	local _, _, fits = self:_textMetrics(obj, playerGui, viewport, guiInset)
	return fits
end

---------------------------------------------------------------------------
-- Hit testing, draw list, audit
---------------------------------------------------------------------------

local function visibleRect(rec)
	return intersect(rect(rec.absPos.X, rec.absPos.Y, rec.absSize.X, rec.absSize.Y), rec.clipRect)
end

-- Where rotated ancestors put the centre of an element.
local function turnedCenter(rec): (number, number)
	local x, y = rec.absPos.X + rec.absSize.X / 2, rec.absPos.Y + rec.absSize.Y / 2
	local node = rec.spin
	while node do
		local cos, sin = math.cos(math.rad(node.deg)), math.sin(math.rad(node.deg))
		local dx, dy = x - node.x, y - node.y
		x, y = node.x + dx * cos - dy * sin, node.y + dx * sin + dy * cos
		node = node.up
	end
	return x, y
end

function GuiLayout:drawnCenter(rec: any)
	return Vector2.new(turnedCenter(rec))
end

-- Is the point on the visible part of the element, as it is drawn?
local function covers(rec, x: number, y: number): boolean
	local clip = rec.clipRect
	if x < clip.x or x >= clip.x + clip.w or y < clip.y or y >= clip.y + clip.h then
		return false
	end
	if rec.spin or rec.absRot % 360 ~= 0 then
		local cx, cy = turnedCenter(rec)
		local cos, sin = math.cos(math.rad(rec.absRot)), math.sin(math.rad(rec.absRot))
		local dx, dy = x - cx, y - cy
		x = rec.absPos.X + rec.absSize.X / 2 + dx * cos + dy * sin
		y = rec.absPos.Y + rec.absSize.Y / 2 - dx * sin + dy * cos
	end
	local p, s = rec.absPos, rec.absSize
	return x >= p.X and x < p.X + s.X and y >= p.Y and y < p.Y + s.Y
end

-- True when scrolling a visible ScrollingFrame can bring the element into view.
local function scrollReachable(rec): boolean
	local scroll = rec.scroll
	if not scroll then
		return false
	end
	local c, p, s = scroll.canvas, rec.absPos, rec.absSize
	if not scroll.autoX and (p.X + s.X <= c.x or p.X >= c.x + c.w) then
		return false
	end
	if not scroll.autoY and (p.Y + s.Y <= c.y or p.Y >= c.y + c.h) then
		return false
	end
	local window = visibleRect(scroll.rec)
	return (window.w > 0 and window.h > 0) or scrollReachable(scroll.rec)
end

local function screenEnabled(res, rec): boolean
	local scr = res.screens[rec.screenGui]
	return scr ~= nil and scr.enabled
end

-- BasePlayerGui:GetGuiObjectsAtPosition. Unlike hitTest (screen space, like GetMouseLocation),
-- x/y are AbsolutePosition space (top-bar inset excluded). Top-most first; Active is ignored.
function GuiLayout:getGuiObjectsAtPosition(playerGui: any, x: number, y: number, viewport: any?, guiInset: any?): { any }
	local res = self:_listed(playerGui, viewport, guiInset)
	local sx, sy = x + res.topInset.X, y + res.topInset.Y
	local out = {}
	for i = #res.order, 1, -1 do
		local rec = res.order[i]
		if rec.effectiveVisible and screenEnabled(res, rec) then
			if covers(rec, sx, sy) then
				table.insert(out, rec.inst)
			end
		end
	end
	return out
end

function GuiLayout:hitTest(playerGui: any, x: number, y: number, viewport: any?, guiInset: any?): any?
	local res = self:_listed(playerGui, viewport, guiInset)
	for i = #res.order, 1, -1 do
		local rec = res.order[i]
		if rec.effectiveVisible and screenEnabled(res, rec) and isInteractive(rec.inst) then
			if covers(rec, x, y) then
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

local function keypoints(sequence: any, map: (any) -> any, default: any): { any }
	local out = {}
	for _, point in get(sequence, "Keypoints", {}) do
		table.insert(out, { point.Time, map(point.Value) })
	end
	if #out == 0 then
		return { { 0, default }, { 1, default } }
	end
	return out
end

local function gradientOf(inst: any): any?
	local gradient = findChildOfClass(inst, "UIGradient")
	if not gradient or get(gradient, "Enabled", true) == false then
		return nil
	end
	local offset = get(gradient, "Offset", ZERO2)
	return {
		rotation = get(gradient, "Rotation", 0),
		offset = { offset.X, offset.Y },
		transparency = keypoints(get(gradient, "Transparency"), function(v)
			return v
		end, 0),
		color = keypoints(get(gradient, "Color"), function(v)
			return color3Array(v, { 1, 1, 1 })
		end, { 1, 1, 1 }),
	}
end

local function recordToDrawItem(rec: any): any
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
	-- The default ApplyStrokeMode (Contextual) outlines the text of a text object, not its box.
	local textStroke = { color = { 0, 0, 0 }, thickness = 0, transparency = 1 }
	local isText = inst:IsA("TextLabel") or inst:IsA("TextButton") or inst:IsA("TextBox")
	for _, stroke in inst:GetChildren() do
		if stroke.ClassName ~= "UIStroke" or get(stroke, "Enabled", true) == false then continue end
		local color = color3Array(get(stroke, "Color"), { 0, 0, 0 })
		local thickness, transparency = get(stroke, "Thickness", 1) * sc, get(stroke, "Transparency", 0)
		local mode = get(stroke, "ApplyStrokeMode")
		if isText and not (mode and mode.Name == "Border") then
			textStroke = { color = color, thickness = thickness, transparency = transparency }
		else
			strokeColor, strokeThickness, strokeTransparency = color, thickness, transparency
		end
	end
	local text, textColor, textTransparency, textSize = "", { 0, 0, 0 }, 1, 0
	local textScaled, textWrapped, richText, xAlign, yAlign = false, false, false, "Center", "Center"
	local textLayout = nil
	if hasText(inst) then
		text = tostring(get(inst, "Text", ""))
		textColor = color3Array(get(inst, "TextColor3"), { 0, 0, 0 })
		textTransparency = get(inst, "TextTransparency", 0)
		textSize = get(inst, "TextSize", 14) * sc
		textScaled = get(inst, "TextScaled", false) == true
		textWrapped = get(inst, "TextWrapped", false) == true
		richText = get(inst, "RichText", false) == true
		xAlign = enumName(get(inst, "TextXAlignment"), "Center")
		yAlign = enumName(get(inst, "TextYAlignment"), "Center")
		local plain = plainText(inst)
		if plain ~= "" then
			local tw, th, left, top = textArea(inst, w, h, sc)
			local laid = layoutText(inst, plain, tw, th, sc)
			textLayout = { text = plain, lines = laid.lines, widths = laid.widths, em = laid.em, step = laid.step, height = laid.height,
				font = laid.font, area = { left, top, tw, th } }
		end
	end
	local clip = rec.clipRect
	local shown = visibleRect(rec)
	local item = {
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
		textStrokeColor = textStroke.color,
		textStrokeThickness = textStroke.thickness,
		textStrokeTransparency = textStroke.transparency,
		text = text,
		textColor = textColor,
		textTransparency = textTransparency,
		textSize = textSize,
		textScaled = textScaled,
		textWrapped = textWrapped,
		richText = richText,
		textXAlign = xAlign,
		textYAlign = yAlign,
		textLayout = textLayout,
		interactive = shown.w > 0 and shown.h > 0 and isInteractive(inst),
		internal = isInternal(rec.screenGui) or nil,
		groupAlpha = rec.groupAlpha or 1,
		gradient = gradientOf(inst),
	}
	if rec.spin or rec.absRot % 360 ~= 0 then
		-- `rect` stays the unrotated layout box; `center` is where rotation puts it.
		local x, y = turnedCenter(rec)
		item.rotation, item.center = rec.absRot, { x, y }
	end
	if hasText(inst) then
		local graphemes = get(inst, "MaxVisibleGraphemes", -1)
		if graphemes >= 0 then
			item.maxGraphemes = graphemes
		end
	end
	if isA(inst, "ImageLabel") or isA(inst, "ImageButton") then
		local image = tostring(get(inst, "Image", ""))
		if image ~= "" then
			item.image = image
			item.imageTransparency = get(inst, "ImageTransparency", 0)
			item.imageColor = color3Array(get(inst, "ImageColor3"), { 1, 1, 1 })
		end
	end
	return item
end

function GuiLayout:buildDrawList(playerGui: any, viewport: any?, guiInset: any?): { any }
	local res = self:_listed(playerGui, viewport, guiInset)
	local out = {}
	for _, rec in res.order do
		if rec.effectiveVisible and screenEnabled(res, rec) then
			table.insert(out, recordToDrawItem(rec))
		end
	end
	return out
end

-- Draw list for a SurfaceGui in canvas pixels. Uncached: never touches self._cache.
function GuiLayout:buildSurfaceDrawList(surfaceGui: any, canvasSizeOverride: any?): { any }
	local canvas = canvasSizeOverride or get(surfaceGui, "CanvasSize", Vector2.new(800, 600))
	local solved = newSolved(surfaceGui, 0, 1, 0)
	self:_solveObjects(surfaceGui, {
		x = 0,
		y = 0,
		w = canvas.X,
		h = canvas.Y,
		scale = 1,
		visible = get(surfaceGui, "Enabled", true) ~= false,
		rot = 0,
		clip = rect(0, 0, canvas.X, canvas.Y),
	}, solved)
	local out = {}
	for _, rec in paintOrder(solved) do
		if rec.effectiveVisible then
			table.insert(out, recordToDrawItem(rec))
		end
	end
	return out
end

-- Text that sticks out of its box, or wrapped lines that Roblox leaves out.
local function textOverflows(rec: any): boolean
	local text = plainText(rec.inst)
	if (utf8.len(text) or #text) <= 2 then
		return false -- icon glyphs
	end
	local sc = rec.childScale or 1
	local w, h = textArea(rec.inst, rec.absSize.X, rec.absSize.Y, sc)
	local laid = layoutText(rec.inst, text, w, h, sc)
	return not laid.fits or laid.width > w * 1.03 + 2 or laid.needed > h * 1.25 + 6
end

local BACKDROP_SHARE = 0.85 -- elements this large are backdrops, not content

local function isAncestor(a: any, b: any): boolean
	local node = parentOf(b)
	while node ~= nil do
		if node == a then
			return true
		end
		node = parentOf(node)
	end
	return false
end

local function related(a: any, b: any): boolean
	return isAncestor(a, b) or isAncestor(b, a)
end

local function isOpaque(rec: any): boolean
	return get(rec.inst, "BackgroundTransparency", 0) < 0.2 and (rec.groupAlpha or 1) > 0.8
end

local function isTextShown(inst: any): boolean
	return hasText(inst) and tostring(get(inst, "Text", "")) ~= "" and get(inst, "TextTransparency", 0) < 0.9
end

-- Something a player can actually see: background, text or image.
local function paintsSomething(inst: any): boolean
	if get(inst, "BackgroundTransparency", 0) < 0.9 or isTextShown(inst) then
		return true
	end
	return isA(inst, "ImageLabel") and tostring(get(inst, "Image", "")) ~= "" and get(inst, "ImageTransparency", 0) < 0.9
end

-- opts (optional): { mode = "touch"|"gamepad"|"desktop", isConsole, touchControlsEnabled,
--   safeInsets = { top, bottom, left, right } }. Without opts only the device-agnostic rules run.
function GuiLayout:audit(playerGui: any, viewport: any?, guiInset: any?, opts: any?): { any }
	local res = self:_listed(playerGui, viewport, guiInset)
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
	local textByScreen, textScreens = {}, {} -- screens kept in paint order for stable output
	local indexOf = {}
	local smallScreen = vp.X <= 900 or vp.Y <= 500
	local touchCheck = smallScreen
	if opts and opts.mode then
		touchCheck = opts.mode == "touch"
	end
	for index, rec in res.order do
		if not (rec.effectiveVisible and screenEnabled(res, rec)) or isInternal(rec.screenGui) then
			continue
		end
		local inst = rec.inst
		local x, y, w, h = rec.absPos.X, rec.absPos.Y, rec.absSize.X, rec.absSize.Y
		local isButton = isA(inst, "GuiButton")
		local isControl = isButton or isA(inst, "TextBox")

		local reachable = scrollReachable(rec)
		if isControl and not reachable then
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

		local vr = visibleRect(rec)
		local onScreen = vr.w > 0 and vr.h > 0

		if touchCheck and isControl and onScreen and get(inst, "Interactable", true) ~= false then
			-- A row cut by the edge of its ScrollingFrame scrolls into full view.
			local tw, th = if reachable then w else vr.w, if reachable then h else vr.h
			if w > 1 and h > 1 and math.min(tw, th) < 36 then
				push("warning", "small_touch_target", rec, string.format("touch target %.0fx%.0f is under 36px", tw, th))
			end
		end

		local isText = isA(inst, "TextLabel") or isA(inst, "TextButton")
		if isText and onScreen and textStr ~= "" and get(inst, "TextTransparency", 0) < 0.9 then
			if w * h < vp.X * vp.Y * BACKDROP_SHARE then
				local list = textByScreen[rec.screenGui]
				if not list then
					list = {}
					textByScreen[rec.screenGui] = list
					table.insert(textScreens, list)
				end
				indexOf[rec] = index
				table.insert(list, rec)
			end
			if get(inst, "TextScaled", false) ~= true and w > 4 and h > 4 and textOverflows(rec) then
				push("warning", "text_overflow", rec, string.format("text does not fit in %.0fx%.0f", w, h))
			end
		end

		if isButton and onScreen then
			local cx, cy = vr.x + vr.w * 0.5, vr.y + vr.h * 0.5
			for j = index + 1, #res.order do
				local later = res.order[j]
				if later.effectiveVisible and screenEnabled(res, later) and not isInternal(later.screenGui) then
					local o = visibleRect(later)
					local covers
					if later.displayOrder > rec.displayOrder then
						covers = get(later.inst, "BackgroundTransparency", 0) < 0.85 or isInteractive(later.inst)
					else
						covers = isOpaque(later)
							and not related(inst, later.inst)
							-- sibling buttons are reported as overlapping_buttons
							and not (isA(later.inst, "GuiButton") and get(later.inst, "Parent") == get(inst, "Parent"))
					end
					if
						covers
						and cx >= o.x and cx < o.x + o.w and cy >= o.y and cy < o.y + o.h
						and o.w * o.h < vp.X * vp.Y * 0.90 -- full-screen menus cover the HUD on purpose
					then
						push("warning", "occluded_interactive", rec, `covered by {fullName(later.inst)}`)
						break
					end
				end
			end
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

	if opts then
		self:_auditDevice(res, opts, push)
	end

	-- True when an opaque element painted between a and b hides their shared area (e.g. a modal panel).
	local function hiddenBetween(a: any, b: any, area: any): boolean
		for k = indexOf[a] + 1, indexOf[b] - 1 do
			local mid = res.order[k]
			if mid.screenGui == a.screenGui and mid.effectiveVisible and isOpaque(mid) and not isAncestor(mid.inst, a.inst) then
				local r = visibleRect(mid)
				if r.x <= area.x and r.y <= area.y and r.x + r.w >= area.x + area.w and r.y + r.h >= area.y + area.h then
					return true
				end
			end
		end
		return false
	end
	-- Many labels share the name TextLabel; the words tell them apart.
	local function quoted(inst: any): string
		local text = string.gsub(tostring(get(inst, "Text", "")), "%s+", " ")
		local cut = utf8.offset(text, 25)
		return '"' .. (if cut and cut <= #text then string.sub(text, 1, cut - 1) .. "..." else text) .. '"'
	end
	for _, list in textScreens do
		for i = 1, #list do
			for j = i + 1, #list do
				local a, b = list[i], list[j]
				local ra, rb = visibleRect(a), visibleRect(b)
				local inter = intersect(ra, rb)
				local share = inter.w * inter.h / math.min(ra.w * ra.h, rb.w * rb.h)
				if share <= 0.30 or related(a.inst, b.inst) then
					continue
				end
				if
					isA(a.inst, "GuiButton")
					and isA(b.inst, "GuiButton")
					and get(a.inst, "Parent") == get(b.inst, "Parent")
				then
					continue -- reported as overlapping_buttons
				end
				if not hiddenBetween(a, b, inter) then
					push(
						"warning",
						"overlapping_text",
						b,
						string.format("text %s overlaps %s %s by %.0f%%", quoted(b.inst), tostring(get(a.inst, "Name", "?")), quoted(a.inst), share * 100)
					)
				end
			end
		end
	end
	return issues
end

local CONSOLE_MIN_TEXT = 14 -- floor; grows to 2% of viewport height
local TV_TITLE_SAFE = 0.05

-- Touch (notch, thumbstick, jump) and console (TV overscan, 10ft text) rules for audit(..., opts).
function GuiLayout:_auditDevice(res: any, opts: any, push: any)
	local vp = res.viewport
	local mode = opts.mode
	local safe = opts.safeInsets or {}
	local zones = {}
	if mode == "touch" and opts.touchControlsEnabled == true then
		local thumb, jump = nil, nil
		for _, rec in res.order do
			if isInternal(rec.screenGui) then
				local name = get(rec.inst, "Name")
				if name == "DynamicThumbstickFrame" then
					thumb = thumb or visibleRect(rec)
				elseif name == "JumpButton" then
					jump = jump or visibleRect(rec)
				end
			end
		end
		thumb = thumb or rect(20 + (safe.left or 0), vp.Y - (safe.bottom or 0) - 150, 130, 130)
		table.insert(zones, { rect = thumb, label = "thumbstick" })
		if jump then
			table.insert(zones, { rect = jump, label = "jump button" })
		end
	end
	local tvSafe = rect(vp.X * TV_TITLE_SAFE, vp.Y * TV_TITLE_SAFE, vp.X * (1 - 2 * TV_TITLE_SAFE), vp.Y * (1 - 2 * TV_TITLE_SAFE))
	local tenFoot = mode == "gamepad" and opts.isConsole == true
	local minText = math.max(CONSOLE_MIN_TEXT, math.floor(vp.Y * 0.02))
	for _, rec in res.order do
		if not (rec.effectiveVisible and screenEnabled(res, rec)) or isInternal(rec.screenGui) then
			continue
		end
		local inst = rec.inst
		local vr = visibleRect(rec)
		if vr.w <= 0 or vr.h <= 0 then
			continue
		end
		local control = isA(inst, "GuiButton") or isA(inst, "TextBox")
		local content = control
			or (
				(isA(inst, "TextLabel") or isA(inst, "ImageLabel"))
				and vr.w * vr.h < vp.X * vp.Y * BACKDROP_SHARE
				and paintsSomething(inst)
			)
		local what = if control then "control" else tostring(get(inst, "ClassName", "element"))
		if mode == "touch" and content then
			local l, r, t, b = safe.left or 0, safe.right or 0, safe.top or 0, safe.bottom or 0
			local scr = res.screens[rec.screenGui]
			local hits = {}
			if l > 0 and vr.x < l then
				table.insert(hits, "left")
			end
			if r > 0 and vr.x + vr.w > vp.X - r then
				table.insert(hits, "right")
			end
			if t > 0 and vr.y < t and scr.mode ~= "TopbarSafeInsets" then
				table.insert(hits, "top")
			end
			if b > 0 and vr.y + vr.h > vp.Y - b then
				table.insert(hits, "bottom")
			end
			if #hits > 0 then
				push("warning", "notch_unsafe", rec, `{what} overlaps the device {table.concat(hits, "/")} safe inset`)
			end
		end
		if control then
			for _, zone in zones do
				local o = intersect(vr, zone.rect)
				if o.w > 0 and o.h > 0 then
					push("warning", "thumbstick_overlap", rec, string.format("control overlaps the touch %s zone by %.0fx%.0f", zone.label, o.w, o.h))
				end
			end
		end
		if tenFoot then
			if content and (vr.x < tvSafe.x or vr.y < tvSafe.y or vr.x + vr.w > tvSafe.x + tvSafe.w or vr.y + vr.h > tvSafe.y + tvSafe.h) then
				push("warning", "tv_overscan", rec, `{what} is outside the 5% TV title-safe margin`)
			end
			if isTextShown(inst) then
				local text = plainText(inst)
				local chars = utf8.len(text) or #text
				if chars > 2 then
					local w, h = textArea(inst, rec.absSize.X, rec.absSize.Y, rec.childScale or 1)
					local size = layoutText(inst, text, w, h, rec.childScale or 1).size
					if size < minText then
						push("warning", "console_small_text", rec, string.format("text renders at %.0fpx, under %dpx on a 10ft TV", size, minText))
					end
				end
			end
		end
	end
end

return GuiLayout
