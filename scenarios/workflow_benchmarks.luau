local ctx = ...
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local sim = ctx.sim
local client = assert(sim:getClient(1))
local function elapsed(t) return (os.clock()-t)*1000 end

-- Hash relative paths as well as contents so additions/deletions cannot pass.
local function sourceDigest(root)
	local names = fs.readDir(root)
	table.sort(names)
	local hashes = {}
	for _,name in names do
		local path = root.."/"..name
		local hash = if fs.isDir(path) then sourceDigest(path) else serde.hash("sha256",fs.readFile(path))
		table.insert(hashes,name.."="..hash)
	end
	return serde.hash("sha256",table.concat(hashes,"|"))
end

local source = ctx.projectPath.."/src"
local before = sourceDigest(source)
local id = sim:getServer().services.HttpService:GenerateGUID(false).."-"..tostring(os.clock()):gsub("%D","")
local overlay = assert(process.env.TEMP).."/rbxsim-"..id
assert(not fs.isDir(overlay))
local started = os.clock()
fs.writeDir(overlay)
local ok,err = pcall(function()
	fs.writeDir(overlay.."/client")
	fs.writeFile(overlay.."/client/WorkflowProbe.client.luau", "shared.WorkflowProbe = "..string.format("%q",id))
	local trial = ctx.boot({overlays={overlay},players=1})
	trial:assertNoErrors()
	assert(trial:getClient(1):eval("return shared.WorkflowProbe")==id, "Overlay script did not run")
	assert(client:eval("return shared.WorkflowProbe")==nil, "Overlay leaked into baseline")
	trial:destroy()
end)
fs.removeDir(overlay)
assert(ok,err)
assert(not fs.isDir(overlay) and sourceDigest(source)==before,"Overlay cleanup or source integrity failed")
print(string.format("A overlay %.1f ms, source SHA-256 unchanged, temp removed",elapsed(started)))

local p = sim:getProfile()
local first = #p.stepSamplesMs+1
sim:stepFrames(60)
sim:assertNoErrors()
p = sim:getProfile()
local total = 0
for i=first,first+59 do total += p.stepSamplesMs[i] end
print(string.format("B bootWallMs=%.2f avgStepMs=%.2f frames=60",p.bootWallMs,total/60))
for _,key in {"getDescendants","maxFrameGetDescendants","raycasts","instancesCreated","assetCalls","startConnections","endConnections"} do
	print(key.."="..p[key])
end

started = os.clock()
local requests,counts = sim:getAssetLog(),{}
assert(#requests>0 and #requests==p.assetCalls)
for _,row in requests do
	assert(row.ok,row.error)
	counts[row.api] = (counts[row.api] or 0)+1
end
print("C audited "..#requests.." requests")
local names = {}
for name in counts do table.insert(names,name) end
table.sort(names)
for _,name in names do print(name.."="..counts[name]) end
local trial = ctx.boot({players=1})
trial:assertNoErrors()
trial:setAssetFault(".*","AssetDelivery403InvalidPermission")
local failed,status = trial:getClient(1):eval([[
	local status
	local ok = pcall(function()
		game:GetService("ContentProvider"):PreloadAsync({"rbxassetid://1"},function(_,result) status=result.Name end)
	end)
	return not ok,status
]])
local log = trial:getAssetLog()
local last = log[#log]
assert(failed and status=="Failure" and not last.ok and last.error:find("AssetDelivery403InvalidPermission",1,true))
trial:setAssetFault(".*",nil)
trial:stepFrames(2)
trial:assertNoErrors()
assert(trial:getClient(1):eval("return 6*7")==42)
trial:destroy()
print(string.format("C 403 callback=%s, VM responsive, %.1f ms",status,elapsed(started)))

started = os.clock()
local V,V2 = client:eval("return Vector3,Vector2")
client:pressKey("Space")
sim:advance(3,10)
assert(not client.playerGui.Intro.TitleSplash.Visible,"Intro still open")
for i,size in {V2.new(1280,720),V2.new(844,390)} do
	local pos = if i==1 then V.new(0,35,60) else V.new(60,25,0)
	sim:setCamera(pos,V.zero,60)
	local issues = sim:auditUI(1,{viewport=size})
	local safe = 0
	for _,issue in issues do if issue.kind=="safe_margin_bottom" then safe+=1 end end
	print(string.format("D %dx%d issues=%d bottomSafeMargin=%d camera=(%s)",size.X,size.Y,#issues,safe,tostring(pos)))
end
sim:clearCameraOverride()
sim:assertNoErrors()
print(string.format("D input and audits %.1f ms",elapsed(started)))
