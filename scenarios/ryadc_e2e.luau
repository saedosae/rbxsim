local ctx = ...
local sim = assert(ctx.sim, "ryadc_e2e expects pre-booted sim")
sim:advance(2.0, 10)
sim:assertNoErrors()

local c1 = assert(sim:getClient(1), "Client 1 missing")
local logs = sim:getLogs()
local srvOk, cliOk, loadedOk = false, false, false
for _, entry in logs do
	if entry.text:find("[RYADC] server boot ok", 1, true) then
		srvOk = true
	elseif entry.text:find("[RYADC] client boot ok", 1, true) then
		cliOk = true
	elseif entry.text:find("load ok", 1, true) then
		loadedOk = true
	end
end
assert(srvOk, "Missing RYADC server boot ok")
assert(cliOk, "Missing RYADC client boot ok")
assert(loadedOk, "Missing RYADC PlayerData load ok")

local gui = c1.playerGui
local issues = sim:auditUI(1)
print(string.format("RYADC E2E OK: server=true client=true datastore=true guiChildren=%d uiIssues=%d", #gui:GetChildren(), #issues))
