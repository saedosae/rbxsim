--!nonstrict
-- rbxsim test runner. `lune run tests/run_all.luau` (exits 0/1) or required by `rbxsim selftest` (returns boolean).
-- Each *.spec.luau returns `function(t)` that registers tests with t.test(name, fn).
local process = require("@lune/process")

local SPECS = {
	{
		name = "core",
		load = function()
			return require("./core.spec")
		end,
	},
	{
		name = "engine",
		load = function()
			return require("./engine.spec")
		end,
	},
	{
		name = "multiplayer",
		load = function()
			return require("./multiplayer.spec")
		end,
	},
	{
		name = "studio",
		load = function()
			return require("./studio.spec")
		end,
	},
	{
		name = "gui_and_visual",
		load = function()
			return require("./gui_and_visual.spec")
		end,
	},
	{
		name = "agent_tools",
		load = function()
			return require("./agent_tools.spec")
		end,
	},
	{
		name = "mesh_import",
		load = function()
			return require("./mesh_import.spec")
		end,
	},
	{
		name = "stress_audit",
		load = function()
			return require("./stress_audit.spec")
		end,
	},
}

---------------------------------------------------------------------------
-- Assertion helpers
---------------------------------------------------------------------------

local function describe(v: any): string
	if type(v) == "table" and getmetatable(v) == nil then
		local parts = {}
		for k, val in v do
			table.insert(parts, tostring(k) .. "=" .. describe(val))
			if #parts >= 8 then
				table.insert(parts, "...")
				break
			end
		end
		return "{" .. table.concat(parts, ", ") .. "}"
	end
	return tostring(v)
end

local function deepEqual(a: any, b: any): boolean
	if a == b then
		return true
	end
	if type(a) == "table" and type(b) == "table" and getmetatable(a) == nil and getmetatable(b) == nil then
		for k, v in a do
			if not deepEqual(v, b[k]) then
				return false
			end
		end
		for k in b do
			if a[k] == nil then
				return false
			end
		end
		return true
	end
	return false
end

local Assert = {}

function Assert.ok(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

function Assert.eq(actual: any, expected: any, msg: string?)
	if not deepEqual(actual, expected) then
		error(
			string.format("%sexpected %s, got %s", if msg then msg .. ": " else "", describe(expected), describe(actual)),
			2
		)
	end
end

function Assert.near(actual: number, expected: number, eps: number?, msg: string?)
	local e = eps or 1e-4
	if type(actual) ~= "number" or math.abs(actual - expected) > e then
		error(
			string.format("%sexpected ~%s (+/-%s), got %s", if msg then msg .. ": " else "", tostring(expected), tostring(e), tostring(actual)),
			2
		)
	end
end

function Assert.vec(actual: any, x: number, y: number, z: number, eps: number?, msg: string?)
	local e = eps or 1e-3
	if
		math.abs(actual.X - x) > e
		or math.abs(actual.Y - y) > e
		or math.abs(actual.Z - z) > e
	then
		error(
			string.format(
				"%sexpected (%g, %g, %g), got (%g, %g, %g)",
				if msg then msg .. ": " else "",
				x, y, z, actual.X, actual.Y, actual.Z
			),
			2
		)
	end
end

function Assert.contains(text: string, needle: string, msg: string?)
	if type(text) ~= "string" or not string.find(text, needle, 1, true) then
		error(string.format("%sexpected %q to contain %q", if msg then msg .. ": " else "", tostring(text), needle), 2)
	end
end

-- Asserts fn() raises; optionally that the message contains `needle`.
function Assert.throws(fn: () -> (), needle: string?, msg: string?)
	local ok, err = pcall(fn)
	if ok then
		error((msg or "expected an error") .. " (nothing was thrown)", 2)
	end
	if needle and not string.find(tostring(err), needle, 1, true) then
		error(string.format("expected error containing %q, got %q", needle, tostring(err)), 2)
	end
end

---------------------------------------------------------------------------
-- Runner
---------------------------------------------------------------------------

local passed, failed = 0, 0
local durations = {}
local started = os.clock()

-- RBXSIM_SPEC=core (or a comma list) and RBXSIM_TEST=<substring> run a subset while developing;
-- RBXSIM_TIER=fast skips tests registered with t.slow (CLI subprocesses, Python renderer).
-- RBXSIM_SHARD=i/n runs every n-th selected test, starting at i (tests/run_parallel.luau runs all n at once).
local onlySpec = process.env.RBXSIM_SPEC
if onlySpec == "" then
	onlySpec = nil
end
local onlyTest = process.env.RBXSIM_TEST
if onlyTest == "" then
	onlyTest = nil
end
local fast = process.env.RBXSIM_TIER == "fast"
local skippedSlow = 0

local shardEnv = process.env.RBXSIM_SHARD
local shardIndex, shardCount = 1, 1
if shardEnv and shardEnv ~= "" then
	local i, n = string.match(shardEnv, "^(%d+)/(%d+)$")
	shardIndex, shardCount = tonumber(i) or 0, tonumber(n) or 0
	if shardIndex < 1 or shardIndex > shardCount then
		error(string.format("RBXSIM_SHARD must be i/n with 1 <= i <= n, got %q", shardEnv), 0)
	end
end
-- Slow and quick tests are dealt out separately, so the expensive ones spread evenly.
local dealt = { [true] = 0, [false] = 0 }
local otherShards = 0

local function report(ok: boolean, label: string, err: any?)
	if ok then
		passed += 1
		print("PASS " .. label)
	else
		failed += 1
		print("FAIL " .. label)
		print("     " .. string.gsub(tostring(err), "\n", "\n     "))
	end
end

for _, spec in SPECS do
	if onlySpec and not string.find("," .. onlySpec .. ",", "," .. spec.name .. ",", 1, true) then
		continue
	end
	local tests = {}
	local function register(name: string, fn: () -> (), slow: boolean?)
		table.insert(tests, { name = name, fn = fn, slow = slow == true })
	end
	local t = setmetatable({
		test = function(name: string, fn: () -> ())
			register(name, fn)
		end,
		slow = function(name: string, fn: () -> ())
			register(name, fn, true)
		end,
	}, { __index = Assert })

	local okLoad, specFn = pcall(spec.load)
	if not okLoad then
		report(false, spec.name .. "/<load>", specFn)
	else
		local okReg, regErr = pcall(specFn, t)
		if not okReg then
			report(false, spec.name .. "/<register>", regErr)
		end
		for _, test in tests do
			if onlyTest and not string.find(test.name, onlyTest, 1, true) then
				continue
			end
			if fast and test.slow then
				skippedSlow += 1
				continue
			end
			dealt[test.slow] += 1
			if (dealt[test.slow] - 1) % shardCount + 1 ~= shardIndex then
				otherShards += 1
				continue
			end
			local label = spec.name .. "/" .. test.name
			local before = os.clock()
			local ok, err = xpcall(test.fn, function(e)
				return tostring(e) .. "\n" .. debug.traceback("", 2)
			end)
			table.insert(durations, { label = label, seconds = os.clock() - before })
			report(ok, label, err)
		end
	end
end

if #durations > 0 then
	table.sort(durations, function(a, b)
		return a.seconds > b.seconds
	end)
	print("== Slowest tests ==")
	for i = 1, math.min(8, #durations) do
		print(string.format("  %6.2fs  %s", durations[i].seconds, durations[i].label))
	end
end

-- A filter that selects nothing is a failure, never a silent 0/0 pass.
if passed + failed + otherShards == 0 and (onlySpec or onlyTest) then
	report(
		false,
		"<filter>",
		string.format("no tests ran for RBXSIM_SPEC=%s RBXSIM_TEST=%s%s", tostring(onlySpec), tostring(onlyTest),
			if skippedSlow > 0 then " (all matches are slow tests skipped by RBXSIM_TIER=fast)" else "")
	)
end

print(string.format("== %d passed, %d failed, %d slow skipped, %.1fs", passed, failed, skippedSlow, os.clock() - started))
local success = failed == 0

if not _G.__RBXSIM_EMBEDDED then
	process.exit(if success then 0 else 1)
end
return success
