--!nonstrict
-- Stable, pixel-free keys for UI audit issues and hanging waits, so diffs and baselines do not
-- report a 1px layout drift as a new issue. Keys:
--   ui|<WxH>|<kind>|<path>[#n]     (#2, #3 for repeats of the same key in one audit pass)
--   wait|<vm>|<parent>|<name>[#n]
local Json = require("../core/Json")

local Fingerprint = {}

Fingerprint.BASELINE_VERSION = 1

-- "1280x720" from a string, {w,h}, {x,y}, {1280,720} or a Vector2.
function Fingerprint.resolution(resolution): string
	if resolution == nil then return "?" end
	if type(resolution) == "string" then
		local w, h = resolution:match("^%s*(%d+)%s*[xX]%s*(%d+)%s*$")
		return if w then w .. "x" .. h else resolution
	end
	local ok, w, h = pcall(function()
		if type(resolution) == "table" and resolution.w then return resolution.w, resolution.h end
		if type(resolution) == "table" and resolution[1] then return resolution[1], resolution[2] end
		if type(resolution) == "table" and resolution.x then return resolution.x, resolution.y end
		return resolution.X, resolution.Y
	end)
	if ok and tonumber(w) and tonumber(h) then
		return string.format("%dx%d", math.round(tonumber(w)), math.round(tonumber(h)))
	end
	return tostring(resolution)
end

function Fingerprint.presetLabel(preset, resolution)
	local controller = preset:match("^(.-)_%d+$")
	return (if controller then "console_" .. controller else preset) .. "_" .. Fingerprint.resolution(resolution)
end

function Fingerprint.ui(resolution, issue): string
	return string.format("ui|%s|%s|%s", Fingerprint.resolution(resolution), tostring(issue.kind or "?"), tostring(issue.path or "?"))
end

local function label(value): string?
	if type(value) ~= "string" then return nil end
	local trimmed = value:match("^%s*(.-)%s*$")
	return if trimmed ~= "" then trimmed else nil
end

function Fingerprint.geom(issue): string
	local target = label(issue.target) or label(issue.viewport) or label(issue.scope) or "Workspace"
	local a = label(issue.nameA) or label(issue.a)
	local b = label(issue.nameB) or label(issue.b)
	local subject
	if a and b then
		subject = if b < a then b .. "&" .. a else a .. "&" .. b
	else
		local detail = label(issue.detail)
		subject = a or b or label(issue.part) or label(issue.summary)
			or (if detail then (detail:gsub("%-?%d+%.?%d*", "#")) else nil)
			or label(issue.path) or "?"
	end
	local fp = string.format("geom|%s|%s|%s", target, tostring(issue.kind or "geom"), subject)
	if issue.severity ~= nil and issue.severity ~= "error" then
		fp ..= "|" .. tostring(issue.severity)
	end
	local resolution = issue.resolution or issue.device
	if resolution ~= nil then
		fp ..= "|" .. Fingerprint.resolution(resolution)
	end
	return fp
end

local function waitParent(entry): string
	if entry.parentPath then return tostring(entry.parentPath) end
	local parent = entry.parent
	if type(parent) == "string" then return parent end
	if parent == nil then return "" end
	local ok, path = pcall(function() return parent:GetFullName() end)
	return if ok and type(path) == "string" then path else tostring(parent)
end

function Fingerprint.wait(entry): string
	local vm = tostring(entry.vmId or entry.vm or "server")
	return string.format("wait|%s|%s|%s", vm, waitParent(entry), tostring(entry.childName or entry.name or ""))
end

-- Stamps `.fingerprint` on each entry; repeats of a key get "#2", "#3" suffixes. Returns entries.
function Fingerprint.stamp(entries, getFp)
	local seen, used = {}, {}
	for _, entry in entries do
		local base = getFp(entry)
		local count = (seen[base] or 0) + 1
		local fp = if count == 1 then base else base .. "#" .. count
		while used[fp] do
			count += 1
			fp = base .. "#" .. count
		end
		seen[base] = count
		used[fp] = true
		entry.fingerprint = fp
	end
	return entries
end

function Fingerprint.tagAuditIssues(resolution, issues)
	return Fingerprint.stamp(issues, function(issue) return Fingerprint.ui(resolution, issue) end)
end

function Fingerprint.tagWaits(waits)
	return Fingerprint.stamp(waits, Fingerprint.wait)
end

function Fingerprint.tagGeomIssues(issues)
	return Fingerprint.stamp(issues, Fingerprint.geom)
end

local function defaultFp(entry): string
	if type(entry) == "string" then return entry end
	return entry.fingerprint
end

-- Map fingerprint -> entry. Accepts an array of entries/strings or an existing set.
function Fingerprint.index(entries, getFp)
	getFp = getFp or defaultFp
	local set = {}
	if entries == nil then return set end
	if #entries == 0 and next(entries) ~= nil then
		-- Already a set/map keyed by fingerprint.
		for key, value in entries do set[key] = value end
		return set
	end
	for _, entry in entries do
		local fp = getFp(entry)
		if fp ~= nil then set[fp] = entry end
	end
	return set
end

-- Splits current entries against a baseline set: new (not in baseline), known (in baseline),
-- fixed (baseline fingerprints no longer present, sorted strings).
function Fingerprint.partition(currentEntries, baselineSet, getFp, coverage)
	local unexamined = Json.array()
	getFp = getFp or defaultFp
	local baseline = Fingerprint.index(baselineSet)
	local new, known, fixed, present = Json.array(), Json.array(), Json.array(), {}
	for _, entry in currentEntries or {} do
		local fp = getFp(entry)
		if fp ~= nil then
			present[fp] = true
		end
		table.insert(if fp ~= nil and baseline[fp] ~= nil then known else new, entry)
	end
	for fp in baseline do
		if not present[fp] then
			local label = fp:match("^ui|([^|]+)|")
			local client = fp:match("^wait|(client:[^|]+)|")
			local outside = coverage and ((label and not coverage[label])
				or (client and coverage.clients and not coverage.clients[client])
				or ((client or fp:match("^wait|client|")) and coverage.client == false))
			table.insert(if outside then unexamined else fixed, fp)
		end
	end
	table.sort(fixed)
	table.sort(unexamined)
	return { new = new, known = known, fixed = fixed, unexamined = unexamined }
end

local function byFingerprint(a, b) return a.fingerprint < b.fingerprint end

-- audits: { { resolution = "WxH" | {w,h}, issues = {...} } } (gate's `audits`), or a flat array of
-- issues that already carry `.fingerprint`. waits: hanging-wait entries (raw or inspect-shaped).
function Fingerprint.serializeBaseline(meta, audits, waits, geom): string
	local ui = Json.array()
	for _, audit in audits or {} do
		if audit.issues then
			local label = Fingerprint.resolution(audit.resolution or audit.viewport or audit)
			local rows = {}
			for _, issue in audit.issues do
				table.insert(rows, { kind = issue.kind, path = issue.path, message = issue.message, fingerprint = issue.fingerprint })
			end
			Fingerprint.tagAuditIssues(label, rows)
			for _, row in rows do
				table.insert(ui, { fingerprint = row.fingerprint, resolution = label, kind = row.kind, path = row.path, message = row.message })
			end
		elseif type(audit) == "string" then
			table.insert(ui, { fingerprint = audit })
		elseif audit.fingerprint then
			table.insert(ui, {
				fingerprint = audit.fingerprint, resolution = audit.resolution, kind = audit.kind, path = audit.path, message = audit.message,
			})
		end
	end
	local waitRows = Json.array()
	for _, entry in waits or {} do
		if type(entry) == "string" then
			table.insert(waitRows, { fingerprint = entry, _baseFp = entry })
		else
			local baseFp = Fingerprint.wait(entry)
			table.insert(waitRows, {
				fingerprint = entry.fingerprint or baseFp,
				_baseFp = baseFp,
				vm = baseFp:match("^wait|([^|]+)|"), parent = waitParent(entry), name = tostring(entry.childName or entry.name or ""),
			})
		end
	end
	-- Re-stamp repeat suffixes from the un-suffixed base key so genuine "#2" names aren't stripped.
	Fingerprint.stamp(waitRows, function(row) return row._baseFp end)
	for _, row in waitRows do row._baseFp = nil end
	table.sort(ui, byFingerprint)
	table.sort(waitRows, byFingerprint)
	local geomRows = nil
	if geom then
		geomRows = Json.array()
		local seen = {}
		for _, entry in geom do
			local fp = if type(entry) == "string" then entry else entry.fingerprint or Fingerprint.geom(entry)
			if not seen[fp] then
				seen[fp] = true
				table.insert(geomRows, fp)
			end
		end
		table.sort(geomRows)
	end
	return Json.encode({ version = Fingerprint.BASELINE_VERSION, meta = meta or {}, ui = ui, waits = waitRows, geom = geomRows }, true)
end

-- Returns baseline, nil on success or nil, errorMessage. baseline = { version, meta, ui = set,
-- waits = set, uiEntries, waitEntries } where each set maps fingerprint -> entry.
function Fingerprint.parseBaseline(jsonStr: string)
	if type(jsonStr) ~= "string" or jsonStr:match("^%s*$") then
		return nil, "Baseline is empty"
	end
	local ok, decoded = pcall(Json.decode, jsonStr)
	if not ok then
		return nil, "Malformed baseline JSON: " .. (tostring(decoded):match("^[^\n]*") or "")
	end
	if type(decoded) ~= "table" then
		return nil, "Malformed baseline: expected a JSON object"
	end
	if decoded.version ~= Fingerprint.BASELINE_VERSION then
		return nil, string.format("Unsupported baseline version %s (expected %d)", tostring(decoded.version), Fingerprint.BASELINE_VERSION)
	end
	local function rows(list, field)
		if list == nil then return {} end
		if type(list) ~= "table" then error(string.format("Malformed baseline: '%s' must be an array", field), 0) end
		local count, maxIndex = 0, 0
		for k in list do
			if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
				error(string.format("Malformed baseline: '%s' must be an array", field), 0)
			end
			count += 1
			if k > maxIndex then maxIndex = k end
		end
		if count ~= maxIndex then
			error(string.format("Malformed baseline: '%s' must be a dense array", field), 0)
		end
		local out = {}
		for i = 1, maxIndex do
			local row = list[i]
			if type(row) == "string" then row = { fingerprint = row } end
			if type(row) ~= "table" or type(row.fingerprint) ~= "string" then
				error(string.format("Malformed baseline: every '%s' entry needs a fingerprint string", field), 0)
			end
			table.insert(out, row)
		end
		return out
	end
	local okRows, uiEntries, waitEntries, geomEntries = pcall(function()
		return rows(decoded.ui, "ui"), rows(decoded.waits, "waits"),
			if decoded.geom ~= nil then rows(decoded.geom, "geom") else nil
	end)
	if not okRows then return nil, tostring(uiEntries) end
	return {
		version = decoded.version,
		meta = decoded.meta or {},
		ui = Fingerprint.index(uiEntries),
		waits = Fingerprint.index(waitEntries),
		uiEntries = uiEntries,
		waitEntries = waitEntries,
		geom = if geomEntries then Fingerprint.index(geomEntries) else nil,
		geomEntries = geomEntries,
	}, nil
end

return Fingerprint
