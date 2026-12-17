--!nonstrict
-- Deterministic JSON encoder. Lune's serde encodes an empty table as `{}`, which breaks consumers
-- that expect a list. Tables marked with Json.array(t) always encode as `[...]` (empty -> `[]`).
-- Unmarked tables encode as arrays when they are a non-empty 1..n sequence, else as objects with
-- sorted keys. NaN and +/-Inf encode as null.
local serde = require("@lune/serde")

local Json = {}

-- Weak-keyed marker set, so marking never touches a table's own metatable.
local arrays = setmetatable({}, { __mode = "k" })

-- Marks `t` (or a new empty table) as a JSON array and returns it.
function Json.array(t)
	t = t or {}
	arrays[t] = true
	return t
end

function Json.isArray(t): boolean
	return arrays[t] == true
end

-- Copies the array marker from `source` to `target` (for code that rebuilds tables).
function Json.copyMarker(source, target)
	if arrays[source] then arrays[target] = true end
	return target
end

local escapes = {
	['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
	["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function escapeChar(c)
	return escapes[c] or string.format("\\u%04x", string.byte(c))
end

local function sanitizeUtf8(s: string): string
	if utf8.len(s) then return s end
	-- Invalid UTF-8: preserve valid UTF-8 sequences and escape only invalid bytes as Latin-1.
	local parts, i, len = {}, 1, #s
	while i <= len do
		local okLen, errPos = utf8.len(s, i)
		if okLen then
			table.insert(parts, string.sub(s, i))
			break
		end
		if errPos > i then
			table.insert(parts, string.sub(s, i, errPos - 1))
		end
		table.insert(parts, utf8.char(string.byte(s, errPos)))
		i = errPos + 1
	end
	return table.concat(parts)
end

local function encodeString(s: string): string
	s = sanitizeUtf8(s)
	return '"' .. s:gsub('[%c"\\]', escapeChar) .. '"'
end

local function encodeNumber(n: number): string
	if n ~= n or n == math.huge or n == -math.huge then return "null" end
	if n % 1 == 0 and math.abs(n) < 2 ^ 53 then return string.format("%d", n) end
	for precision = 15, 17 do
		local text = string.format("%." .. precision .. "g", n)
		if tonumber(text) == n then return text end
	end
	return string.format("%.17g", n)
end

local function arraySpan(t): number?
	local maxIndex = 0
	for k in t do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
			return nil
		end
		if k > maxIndex then maxIndex = k end
	end
	return maxIndex
end

local function keyText(key): string
	local kind = type(key)
	if kind == "string" then return key end
	if kind == "number" then return encodeNumber(key) end
	return tostring(key)
end

local function encodeValue(value, out, pretty: boolean, indent: string, seen)
	local kind = type(value)
	if kind == "nil" then
		table.insert(out, "null")
	elseif kind == "boolean" then
		table.insert(out, if value then "true" else "false")
	elseif kind == "number" then
		table.insert(out, encodeNumber(value))
	elseif kind == "string" then
		table.insert(out, encodeString(value))
	elseif kind ~= "table" then
		table.insert(out, encodeString(tostring(value)))
	elseif seen[value] then
		table.insert(out, '"<cycle>"')
	else
		seen[value] = true
		local inner = indent .. "  "
		local open = if pretty then "\n" .. inner else ""
		local sep = if pretty then ",\n" .. inner else ","
		local close = if pretty then "\n" .. indent else ""
		local marked = arrays[value] == true
		local n = nil
		if marked then
			n = arraySpan(value)
		else
			local count, maxIndex = 0, 0
			local allInt = true
			for k in value do
				if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
					allInt = false
					break
				end
				count += 1
				if k > maxIndex then maxIndex = k end
			end
			if allInt and count == maxIndex and maxIndex > 0 then n = maxIndex end
		end
		if (marked and n ~= nil) or (n and n > 0) then
			local length = n
			if length == 0 then
				table.insert(out, "[]")
			else
				table.insert(out, "[" .. open)
				for i = 1, length do
					if i > 1 then table.insert(out, sep) end
					encodeValue(value[i], out, pretty, inner, seen)
				end
				table.insert(out, close .. "]")
			end
		else
			local keys = {}
			for key in value do table.insert(keys, key) end
			if #keys == 0 then
				table.insert(out, "{}")
			else
				local texts, seenKeys = {}, {}
				for _, key in keys do
					local text = sanitizeUtf8(keyText(key))
					if seenKeys[text] then
						error("Json.encode: duplicate object key '" .. text .. "'", 0)
					end
					seenKeys[text] = true
					texts[key] = text
				end
				table.sort(keys, function(a, b) return texts[a] < texts[b] end)
				table.insert(out, "{" .. open)
				for i, key in keys do
					if i > 1 then table.insert(out, sep) end
					table.insert(out, encodeString(texts[key]) .. (if pretty then ": " else ":"))
					encodeValue(value[key], out, pretty, inner, seen)
				end
				table.insert(out, close .. "}")
			end
		end
		seen[value] = nil
	end
end

-- Encodes `value` as JSON. `pretty` indents with two spaces. Object keys are always sorted.
function Json.encode(value, pretty: boolean?): string
	local out = {}
	encodeValue(value, out, pretty == true, "", {})
	return table.concat(out)
end

function Json.decode(text: string)
	return serde.decode("json", text)
end

return Json
