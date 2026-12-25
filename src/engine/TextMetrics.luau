--!nonstrict
-- Text layout as Roblox does it, from the widths of its own fonts (measured in Studio, tests/studio/text.json).
-- A line is TextSize (with UIScale, rounded down) high and its letters are (that height + 1) / (the font's line height) pixels per em.
-- Widths are rounded to the nearest pixel, also to decide whether a line still fits.
local Fonts = require("../core/Fonts")
local FontWidths = require("./FontWidths")

local TextMetrics = {}

local DEFAULT_FAMILY = "GothamSSm" -- for fonts uploaded to Roblox, whose files are not here
local LEGACY_HEIGHT = 1.5 -- Enum.Font.Legacy draws a TextSize of 10 as 15
local MAX_SCALED = 100

local loaded = {}
local function loadFile(name: string): any
	local face = loaded[name]
	if not face then
		local widths = {}
		for number in string.gmatch(FontWidths.files[name], "%d+") do table.insert(widths, tonumber(number) / 1000) end
		local pairs = {}
		for step, list in FontWidths.kerning[name] or {} do
			for at = 1, #list, 2 do pairs[string.byte(list, at) * 256 + string.byte(list, at + 1)] = step / 1000 end
		end
		face = { file = name, lineHeight = table.remove(widths, 1), widths = widths, pairs = pairs, known = {}, count = 0 }
		loaded[name] = face
	end
	return face
end

local function valueOf(item: any, default: any): any
	if type(item) == "number" then return item end
	local ok, value = pcall(function() return item.Value end)
	return if ok and value ~= nil then value else default
end

local faces = {}
-- The face of a Font or Enum.Font value (nil: the default font), with the scale its family is drawn at.
function TextMetrics.face(font: any?): any
	local family, weight, italic = DEFAULT_FAMILY, 400, false
	if typeof(font) == "EnumItem" then font = Fonts.fromEnum(font) end
	if font ~= nil then
		local ok = pcall(function()
			family = string.match(font.Family, "([%w_]+)%.json$") or DEFAULT_FAMILY
			weight = valueOf(font.Weight, 400)
			italic = string.find(tostring(font.Style), "Italic", 1, true) ~= nil
		end)
		if not ok then family = DEFAULT_FAMILY end
	end
	local key = `{family}/{weight}/{italic}`
	local face = faces[key]
	if not face then
		local best, bestScore = nil, math.huge
		for _, candidate in FontWidths.families[family] or FontWidths.families[DEFAULT_FAMILY] do
			local score = math.abs(candidate.weight - weight) + if candidate.italic == italic then 0 else 1000
			if score < bestScore then best, bestScore = candidate, score end
		end
		face = table.clone(loadFile(best.file))
		face.scale = if family == "LegacyArial" then LEGACY_HEIGHT else 1
		faces[key] = face
	end
	return face
end

-- Average widths in the fonts Roblox falls back to.
local function otherWidth(code: number): number
	if code == 0x200D or code >= 0xFE00 and code <= 0xFE0F or code >= 0x300 and code <= 0x36F then return 0 end
	if code >= 0x1F000 then return 1.05 end
	return if code >= 0x2E80 then 0.83 else 0.63
end

-- Width of one line in em.
local function emWidth(face: any, text: string): number
	local width = face.known[text]
	if width then return width end
	width = 0
	local widths = face.widths
	if string.find(text, "[\128-\255]") then
		if utf8.len(text) then
			for _, code in utf8.codes(text) do width += if code < 127 then widths[code - 31] or 0 else otherWidth(code) end
		else
			width = #text * 0.6
		end
	else
		local before, pairs = 0, face.pairs
		for at = 1, #text do
			local code = string.byte(text, at)
			width += (widths[code - 31] or 0) + (pairs[before * 256 + code] or 0)
			before = code
		end
	end
	if face.count > 4000 then
		table.clear(face.known)
		face.count = 0
	end
	face.known[text] = width
	face.count += 1
	return width
end

local function lineSize(face: any, size: number): number
	return math.max(1, math.floor(size * face.scale + 1e-4))
end

local function emSize(face: any, tall: number): number
	return (tall + 1) / face.lineHeight
end

local function breakWord(face: any, word: string, room: number, lines: { string }): string
	local line = ""
	if not utf8.len(word) then word = string.gsub(word, "[\128-\255]", "?") end
	for _, code in utf8.codes(word) do
		local letter = utf8.char(code)
		if line ~= "" and emWidth(face, line .. letter) > room then
			table.insert(lines, line)
			line = ""
		end
		line ..= letter
	end
	return line
end

-- `room` is the width in em. A word that is too long is cut between letters; `whole` returns nil instead.
local function wrapLine(face: any, text: string, room: number, whole: boolean?, lines: { string }): boolean
	if emWidth(face, text) <= room and not whole then
		table.insert(lines, text)
		return true
	end
	local line = nil
	for word, spaces in string.gmatch(text .. " ", "([^ ]*)( )") do
		local longer = if line then line .. " " .. word else word
		if line == nil or emWidth(face, longer) <= room or word == "" then
			line = longer
		else
			table.insert(lines, line)
			line = word
		end
		if word ~= "" and emWidth(face, word) > room then
			if whole then return false end
			line = breakWord(face, line, room, lines)
		end
	end
	table.insert(lines, line or "")
	return true
end

-- Lays plain text out. w = nil: no wrapping. h only decides how many wrapped lines are shown.
-- Returns { lines, widths, width, height, needed, em, size, fits }: `lines` are the lines shown, `width` counts the hidden ones too, `needed` is the height of all of them.
function TextMetrics.layout(face: any, text: string, size: number, w: number?, h: number?, lineHeight: number?): any
	local tall = lineSize(face, size)
	local em = emSize(face, tall)
	local step = tall * (lineHeight or 1)
	local lines = {}
	for _, row in string.split(text, "\n") do
		if w then wrapLine(face, row, (math.max(w, 1) + 0.5) / em, false, lines) else table.insert(lines, row) end
	end
	local total, widest, widths = #lines, 0, table.create(#lines)
	for at, line in lines do
		widths[at] = emWidth(face, line) * em
		widest = math.max(widest, widths[at])
	end
	if w and h then
		local shown = math.max(1, math.floor((h - tall) / step + 1e-6) + 1)
		for at = total, shown + 1, -1 do lines[at], widths[at] = nil, nil end
	end
	return { lines = lines, widths = widths, width = math.floor(widest + 0.5), height = math.ceil((#lines - 1) * step + tall - 1e-6),
		needed = (total - 1) * step + tall, em = em, size = tall / face.scale, font = face.file, step = step, fits = #lines == total }
end

-- Largest TextScaled size: every line fits and no word is cut.
function TextMetrics.scaledSize(face: any, text: string, w: number, h: number, low: number?, high: number?, lineHeight: number?): number
	local lo, hi = math.ceil((low or 1) * face.scale), math.floor((high or MAX_SCALED) * face.scale)
	local rows = string.split(text, "\n")
	local best = lo
	while lo <= hi do
		local tall = (lo + hi) // 2
		local em, lines, ok = emSize(face, tall), {}, true
		for _, row in rows do ok = ok and wrapLine(face, row, (w + 0.5) / em, true, lines) end
		if ok and (#lines - 1) * tall * (lineHeight or 1) + tall <= h then
			best, lo = tall, tall + 1
		else
			hi = tall - 1
		end
	end
	return best / face.scale
end

return TextMetrics
