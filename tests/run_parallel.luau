--!nonstrict
-- Runs the whole suite as N parallel shards of run_all.luau: `lune run tests/run_parallel.luau [N]` (default 6).
-- Each shard is its own process with its own TEMP folder. Exits 0 only when every shard passed and
-- the shards together ran each selected test exactly once.
local fs = require("@lune/fs")
local process = require("@lune/process")
local task = require("@lune/task")

local jobs = tonumber(process.args[1] or process.env.RBXSIM_JOBS or "") or 6
if jobs < 1 or jobs % 1 ~= 0 then
	print("usage: lune run tests/run_parallel.luau [jobs >= 1]")
	process.exit(2)
end

local source = string.gsub(debug.info(1, "s"), "\\", "/")
local here = string.match(source, "^(.*)/[^/]*$") or "."
local base = string.gsub(process.env.TEMP or process.env.TMP or ".", "\\", "/")
local root = string.format("%s/rbxsim_shards_%d_%d", base, os.time(), math.random(1, 1e6))
local lune = process.env.RBXSIM_LUNE or "lune"
local started = os.clock()

local results, finished = {}, 0
for i = 1, jobs do
	local temp = root .. "/" .. i
	fs.writeDir(temp)
	task.spawn(function()
		local ok, res = pcall(process.exec, lune, { "run", here .. "/run_all.luau" }, {
			env = { RBXSIM_SHARD = i .. "/" .. jobs, TEMP = temp, TMP = temp },
		})
		results[i] = if ok then res else { ok = false, stdout = "", stderr = tostring(res) }
		finished += 1
	end)
end
while finished < jobs do
	task.wait(0.1)
end

local passed, failed, seen, duplicate, crashed = 0, 0, {}, nil, false
for i, res in results do
	local out = string.gsub(res.stdout, "\r", "")
	local p, f = string.match(out, "== (%d+) passed, (%d+) failed")
	if not p or (not res.ok and f == "0") then
		crashed = true
		print(string.format("CRASH shard %d/%d (exit %s)\n%s\n%s", i, jobs, tostring(res.code), out, res.stderr))
		continue
	end
	passed += tonumber(p) :: number
	failed += tonumber(f) :: number
	for label in string.gmatch("\n" .. out, "\nPASS ([^\n]+)") do
		duplicate = duplicate or (if seen[label] then label else nil)
		seen[label] = true
	end
	if f ~= "0" then
		print(string.format("-- shard %d/%d", i, jobs))
		print(out)
	end
	print(string.format("   shard %d/%d %s", i, jobs, string.match(out, "== %d+ passed[^\n]*") or ""))
end
pcall(fs.removeDir, root)
if duplicate then
	print("FAIL sharding: a test ran twice: " .. duplicate)
end
print(string.format("== %d passed, %d failed in %d shards, %.1fs", passed, failed, jobs, os.clock() - started))
process.exit(if failed == 0 and not crashed and not duplicate and passed > 0 then 0 else 1)
