local luau=require("@lune/luau")
local r=require("@lune/roblox")
local Instance=require("../core/Instance")
local Scheduler=require("../core/Scheduler")
local Signal=require("../core/Signal")
local D=require("../core/Datatypes")
local Physics=require("./Physics")
local TweenEngine=require("./TweenEngine")
local GuiLayout=require("./GuiLayout")
local Services=require("./Services")
local Loader=require("./ProjectLoader")
local Replication=require("./Replication")
local V,V2,E=D.Vector3,D.Vector2,r.Enum
local World,Client={},{}
local defaultPlayerModule=[[
local controls = {
	Enable = function() end,
	Disable = function() end,
	GetMoveVector = function() return Vector3.zero end,
}
local cameras = {
	GetActiveCameraController = function() return nil end,
}
return {
	GetControls = function() return controls end,
	GetCameras = function() return cameras end,
}
]]
local defaultCameraModule="return {}\n"
local defaultCameraInputModule=[[
return {
	getRotation = function() return Vector2.zero end,
}
]]
local defaultControlModule=[[
return {
	Enable = function() end,
	Disable = function() end,
	GetMoveVector = function() return Vector3.zero end,
}
]]
World.__index,Client.__index=World,Client

local function record(world,vm,scriptInst,level,message,trace)
	local entry={t=world.scheduler.now,vm=vm.id,script=scriptInst and scriptInst:GetFullName() or "eval",
		level=level,severity=level,text=tostring(message),message=tostring(message),trace=trace or ""}
	table.insert(world.logs,entry)
	if level=="error" then
		table.insert(world.errors,entry)
		if not world.reporting and vm.services then
			world.reporting=true
			vm.services.ScriptContext.Error:Fire(entry.message,entry.trace,scriptInst)
			world.reporting=false
		end
	end
end

local function tagMutation(ctx,kind,obj,key,value)
	local function notify(item,tag,added)
		local sig=ctx.tagEvents[if added then "Added" else "Removed"][tag]
		if sig then sig:Fire(item) end
	end
	if kind=="tag" and obj:IsDescendantOf(ctx.game) then notify(obj,key,value)
	elseif kind=="parent" then
		local before=value and (value==ctx.game or value:IsDescendantOf(ctx.game)) or false
		local after=key and (key==ctx.game or key:IsDescendantOf(ctx.game)) or false
		if before~=after then
			local stats=ctx.vm.services and ctx.vm.services.Stats
			local descendants=if #obj.__children>0 then obj:_rawDescendants() else {}
			if stats then stats:_rawSet("InstanceCount",stats.InstanceCount+(if after then 1 else -1)*(#descendants+1),true) end
			for _,tag in obj:GetTags() do notify(obj,tag,after) end
			if #obj.__children>0 then
				for _,child in descendants do
					for _,tag in child:GetTags() do notify(child,tag,after) end
				end
			end
		end
	end
end

local function newVM(world,role,id)
	local vm=setmetatable({world=world,id=id,role=role,inputMode="desktop",globals={},shared={},cache={},loading={},started={},
		tweens=TweenEngine.new(world.scheduler),layout=GuiLayout.new()},Client)
	local ctx={vmRole=role,vmId=id,vm=vm,world=world,profiler=world.profiler,scheduler=world.scheduler,
		physicsProvider=world.physics,tweenProvider=vm.tweens,layoutProvider=vm.layout,remoteRouter=world.replication,
		viewport=D.fromRoblox(world.opts.viewport) or V2.new(1280,720),guiInset=V2.new(0,36),render={},keys={},mouse=V2.zero,actions={},closeHandlers={},lastInputType=E.UserInputType.MouseMovement,inputMode="desktop"}
	vm.ctx=ctx
	vm.guiLayout=vm.layout
	vm.random=D.Random.new(world.opts.seed or 1)
	vm.math=table.clone(math)
	vm.math.randomseed=function(seed) vm.random=D.Random.new(seed) end
	vm.math.random=function(low,high)
		if low==nil then return vm.random:NextNumber() end
		if high==nil then return vm.random:NextInteger(1,low) end
		return vm.random:NextInteger(low,high)
	end
	-- Signals share a single clock and timer queue, but callback failures belong to the receiving VM.
	vm.sources={}
	ctx.scheduler=setmetatable({
		spawn=function(_,fn,...)
			local source=if type(fn)=="function" then debug.info(fn,"s") else nil
			local label={vm=vm,script=source and vm.sources[source]}
			return world.scheduler:spawn(world.scheduler:_thread(fn,label),...)
		end,
	},{__index=world.scheduler,__newindex=world.scheduler})
	ctx.onMutate=function(kind,obj,key,value)
		if ctx.snapshotMutation then ctx.snapshotMutation(kind,obj,key,value) end
		if ctx.tagEvents then tagMutation(ctx,kind,obj,key,value) end
		if role=="server" and #world.clients>0 then world.replication:mutate(kind,obj,key,value) end
		if kind=="prop" and type(value)=="string" and value:match("^rbxassetid://") and not ctx.receiving then
			local ok,err=pcall(Services.asset,ctx,obj.ClassName.."."..key,value)
			if not ok then
				if world.project then error(err,2) else record(world,vm,nil,"error",err,err) end
			end
		end
	end
	vm.game,vm.services=Services.build(ctx)
	vm.dataModel,vm.workspace,vm.scheduler,vm.viewport,vm.guiInset=vm.game,ctx.workspace,world.scheduler,ctx.viewport,ctx.guiInset
	return vm
end

local globals={math=math,string=string,table=table,bit32=bit32,utf8=utf8,buffer=buffer,coroutine=coroutine,
	pairs=pairs,ipairs=ipairs,next=next,pcall=pcall,xpcall=xpcall,assert=assert,error=error,select=select,
	tonumber=tonumber,tostring=tostring,type=type,setmetatable=setmetatable,getmetatable=getmetatable,
	rawget=rawget,rawset=rawset,rawequal=rawequal,rawlen=rawlen,unpack=unpack,newproxy=newproxy,
	_VERSION=_VERSION,debug={traceback=debug.traceback,info=debug.info},gcinfo=gcinfo}
local function resolve(world,vm,from,path)
	local base=(from and from.__logicalFile or ""):match("^(.*)/[^/]*$") or "."
	local logical=Loader.normalize(base.."/"..path)
	for _,suffix in {"",".luau",".lua","/init.luau","/init.lua",".json"} do
		local src=world.project.byPath[logical..suffix]
		if src then return if vm.role=="server" then src else vm.serverToClient[src] end
	end
	local node=from and from.Parent
	for part in path:gmatch("[^/]+") do
		if node and part~="." then node=if part==".." then node.Parent else node:FindFirstChild(part) end
	end
	return node
end

-- Lune file I/O yields to its host scheduler. Relay writes through nested
-- simulation resumes to the host before allowing the script to continue.
local writeRequest={}
local function writeBreadcrumb(world,json)
	if world.writingThreads[coroutine.running()] then
		local ok,err=coroutine.yield(writeRequest,json)
		if not ok then error(err,0) end
	else
		world.fs.writeFile(world.opts.breadcrumbPath,json)
	end
end

local function installBreadcrumbWriter(world)
	world.fs=require("@lune/fs")
	world.serde=require("@lune/serde")
	world.writingThreads={}
	function world.scheduler:resumeThread(thread,...)
		if coroutine.status(thread)~="suspended" then return false end
		world.writingThreads[thread]=true
		local ok,value,json=coroutine.resume(thread,...)
		while ok and value==writeRequest do
			ok,value,json=coroutine.resume(thread,pcall(writeBreadcrumb,world,json))
		end
		world.writingThreads[thread]=nil
		if not ok then self:_error(value,debug.traceback(thread,tostring(value)),self.contexts[thread]) end
		return ok
	end
end

local function breadcrumb(world,vm,phase,obj,name,bytes)
	local thread=coroutine.running()
	local chain=world.loadChains[thread] or {}
	local logical=(obj and obj.__logicalFile) or name
	local entry={phase=phase,vm=vm.id,logicalPath=logical,physicalPath=(obj and obj.__sourceFile) or name,
		bytes=bytes,requireChain=table.clone(chain)}
	table.insert(entry.requireChain,logical)
	if world.opts.traceLoads then table.insert(world.loadTrace,entry) end
	if world.opts.breadcrumbPath then
		writeBreadcrumb(world,world.serde.encode("json",entry))
	end
	return thread,chain,entry.requireChain
end

local function environment(world,vm,obj)
	local env=D.buildEnvDatatypes(world.scheduler)
	for k,v in globals do env[k]=v end
	env.math=vm.math
	env.Random={new=function(seed) return D.Random.new(seed or vm.random:NextInteger(0,4294967295)) end}
	env.game,env.workspace,env.script,env._G,env.shared=vm.game,vm.workspace,obj,vm.globals,vm.shared
	env.task=world.scheduler:makeTaskLib({vm=vm,script=obj})
	env.spawn,env.wait,env.delay=env.task.spawn,env.task.wait,env.task.delay
	env.Instance={fromExisting=Instance.fromExisting,new=function(class,parent)
		local instance=Instance.new(class,vm.ctx)
		if parent then instance.Parent=parent end
		return instance
	end}
	env.TextBoundsParams={new=function() return {Text="",Size=14,Width=0} end}
	for _,level in {"print","warn"} do
		env[level]=function(...)
			local words={}
			for i=1,select("#",...) do words[i]=tostring(select(i,...)) end
			record(world,vm,obj,level,table.concat(words,"\t"))
		end
	end
	env.loadstring=function(code,name)
		if world.loadChains then breadcrumb(world,vm,"compile",obj,name or "loadstring",#code) end
		local ok,fn=pcall(luau.load,code,{environment=env,injectGlobals=false,debugName=name or "loadstring"})
		if ok then
			if obj then vm.sources[debug.info(fn,"s")]=obj end
			if world.loadChains then
				return function(...)
					local thread,previous,chain=breadcrumb(world,vm,"execute",obj,name or "loadstring",#code)
					world.loadChains[thread]=chain
					local result=table.pack(pcall(fn,...))
					world.loadChains[thread]=previous
					if not result[1] then error(result[2],0) end
					return table.unpack(result,2,result.n)
				end
			end
			return fn
		end
		return nil,fn
	end
	env.require=function(target)
		local mod=if type(target)=="string" then resolve(world,vm,obj,target) else target
		assert(D.typeof(mod)=="Instance" and mod:IsA("ModuleScript"),"Module not found: "..tostring(target))
		if vm.cache[mod]~=nil then return vm.cache[mod].value end
		if world.loadChains then breadcrumb(world,vm,"require",mod,mod:GetFullName(),#mod.Source) end
		local loading=vm.loading[mod]
		if loading then
			assert(loading.owner~=coroutine.running(),"Circular require: "..mod:GetFullName())
			local ok,result=loading.ready:Wait()
			if not ok then error(result,2) end
			return result
		end
		loading={owner=coroutine.running(),ready=Signal.new("ModuleReady",world.scheduler)}
		vm.loading[mod]=loading
		local ok,result=pcall(function()
			local fn,err=environment(world,vm,mod).loadstring(mod.Source,mod.__sourceFile or mod:GetFullName())
			assert(fn,err)
			return fn()
		end)
		vm.loading[mod]=nil
		if ok then vm.cache[mod]={value=result} end
		loading.ready:Fire(ok,result)
		if not ok then error(result,2) end
		return result
	end
	return env
end

function World:probeModule(logicalPath)
	local start=os.clock()
	local path=Loader.normalize(logicalPath)
	local fullPath=Loader.normalize(self.project.root.."/"..path)
	local mod=self.project.byPath[path] or self.project.byPath[fullPath]
	if not mod then
		local lowerPath, lowerFull = string.lower(path), string.lower(fullPath)
		for k, v in self.project.byPath do
			local lk = string.lower(k)
			if lk == lowerPath or lk == lowerFull then
				mod = v
				break
			end
		end
	end
	local result={modulePath=logicalPath,ok=false}
	if not mod or not mod:IsA("ModuleScript") then
		result.error="Module not found: "..logicalPath
	else
		local vm=self.server
		local thread=self.scheduler:_thread(function()
			local ok,err=pcall(environment(self,vm,nil).require,mod)
			result.ok=ok
			if not ok then result.error=tostring(err) end
		end,{vm=vm,script=mod})
		self.scheduler:spawn(thread)
		for _=1,(self.opts.probeMaxFrames or 600) do
			if coroutine.status(thread)=="dead" then break end
			self:step(1/60)
		end
		if coroutine.status(thread)~="dead" then
			result.error="Module probe timed out"
			self.scheduler:cancel(thread)
			for target,loading in vm.loading do
				if loading.owner==thread then
					vm.loading[target]=nil
					loading.ready:Fire(false,result.error)
				end
			end
		end
	end
	result.elapsedMs=(os.clock()-start)*1000
	return result
end

function World:_runScript(vm,obj,code,path)
	if obj and (vm.started[obj] or obj.Disabled or not obj.Enabled) then return end
	if obj then vm.started[obj]=true end
	local fn,err=environment(self,vm,obj).loadstring(code or obj.Source,path or obj.__sourceFile or obj:GetFullName())
	if not fn then record(self,vm,obj,"error",err,err) return end
	return self.scheduler:spawn(self.scheduler:_thread(fn,{vm=vm,script=obj}))
end
local function evaluate(vm,code)
	local fn,err=environment(vm.world,vm,nil).loadstring(code,"eval-"..vm.id)
	if not fn then record(vm.world,vm,nil,"error",err,err) return nil,err end
	local results
	vm.scheduler:spawn(vm.scheduler:_thread(function() results=table.pack(fn()) end,{vm=vm}))
	if results then return table.unpack(results,1,results.n) end
end
function Client:eval(code) return evaluate(self,code) end
function World:evalServer(code) return evaluate(self.server,code) end

local function startLocal(client)
	if client.removed or client.world.opts.autoStartScripts==false then return end
	for _,root in {client.player.PlayerScripts,client.playerGui,client.player.Character} do
		if root then
			for _,obj in root:_rawDescendants() do
				if obj.ClassName=="LocalScript" then client.world:_runScript(client,obj) end
			end
		end
	end
end
local function cloneChildren(src,dest)
	for _,child in src:GetChildren() do
		local c=child:Clone()
		if c then
			c.__logicalFile,c.__sourceFile=child.__logicalFile,child.__sourceFile
			local originals=child:_rawDescendants()
			for i,node in c:_rawDescendants() do
				node.__logicalFile,node.__sourceFile=originals[i].__logicalFile,originals[i].__sourceFile
			end
			c.Parent=dest
		end
	end
end
function World:_spawn(player)
	local old=player.Character
	if old then
		player.CharacterRemoving:Fire(old)
		player.Character=nil
		old:Destroy()
	end
	local char=Services.character(self.server.ctx,player.Name)
	cloneChildren(self.server.services.StarterPlayer.StarterCharacterScripts,char)
	self.replication:resetGui(player)
	char.Parent=self.server.workspace
	player.Character=char
	player.CharacterAdded:Fire(char)
end

local function subjectPosition(obj)
	if not obj then return nil end
	if obj:IsA("BasePart") then return obj.Position end
	if obj:IsA("Humanoid") then
		local model=obj.Parent
		if model then
			local root=model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart or model:FindFirstChild("Head")
			if root and root:IsA("BasePart") then return root.Position end
		end
	elseif obj:IsA("Model") then
		return obj:GetPivot().Position
	end
end
local function updateDefaultCamera(client)
	local cam=client.workspace and client.workspace.CurrentCamera
	if not cam or rawget(cam,"__userCFrame")==true then return end
	local camType=cam:_rawGet("CameraType")
	if camType~=E.CameraType.Custom and tostring(camType)~="Enum.CameraType.Custom" then return end
	local char=(client.player and client.player.Character) or (client.workspace and client.workspace:FindFirstChild(client.Name))
	local subject=cam:_rawGet("CameraSubject")
	if subject==nil and char then
		subject=char:FindFirstChildOfClass("Humanoid") or char:FindFirstChild("HumanoidRootPart") or char.PrimaryPart
		if subject then cam:_rawSet("CameraSubject",subject,true) end
	end
	local pos=subjectPosition(subject)
	if not pos and char then
		local root=char:FindFirstChild("HumanoidRootPart") or char.PrimaryPart or char:FindFirstChild("Head")
		if root and root:IsA("BasePart") then pos=root.Position end
	end
	if pos then
		cam:_rawSet("CFrame",D.CFrame.lookAt(pos+V.new(0,4,14),pos),true)
	end
end

function World:addPlayer(name,userId)
	self.nextId+=1
	name=name or "Player"..self.nextId
	assert(not self:getClient(name),"Duplicate player "..name)
	local s=self.server.services
	local player=Instance.new("Player",self.server.ctx)
	player.Name,player.DisplayName,player.UserId=name,name,userId or self.nextId
	for _,class in {"PlayerGui","PlayerScripts","Backpack"} do Instance.new(class,self.server.ctx).Parent=player end
	cloneChildren(s.StarterPlayer.StarterPlayerScripts,player.PlayerScripts)
	if not player.PlayerScripts:FindFirstChild("PlayerModule") then
		local module=Instance.new("ModuleScript",self.server.ctx)
		module.Name="PlayerModule"
		module.Source=defaultPlayerModule
		for childName,childSource in {CameraModule=defaultCameraModule,ControlModule=defaultControlModule} do
			local sub=Instance.new("ModuleScript",self.server.ctx)
			sub.Name=childName
			sub.Source=childSource
			if childName=="CameraModule" then
				local camInput=Instance.new("ModuleScript",self.server.ctx)
				camInput.Name="CameraInput"
				camInput.Source=defaultCameraInputModule
				camInput.Parent=sub
			end
			sub.Parent=module
		end
		module.Parent=player.PlayerScripts
	end
	cloneChildren(s.StarterPack,player.Backpack)
	player.LoadCharacter=function() self:_spawn(player) end
	player.LoadCharacterAsync=player.LoadCharacter
	player.GetJoinData=function() return {TeleportData=self.teleportData} end
	player.Parent=s.Players
	local client=newVM(self,"client","client:"..name)
	client.Name,client.name,client.serverPlayer=name,name,player
	self.replication:join(client)
	table.insert(self.clients,client)
	s.Players.PlayerAdded:Fire(player)
	if s.Players.CharacterAutoLoads and not player.Character then self:_spawn(player) end
	self.scheduler:flushDeferred()
	-- The joining player receives a complete initial snapshot, even with live latency.
	self.replication:flushJoin(client)
	client.player.GetJoinData=player.GetJoinData
	updateDefaultCamera(client)
	client.player.CharacterAdded:Connect(function() self.scheduler:defer(function() updateDefaultCamera(client) startLocal(client) end) end)
	client.game.Loaded:Fire()
	startLocal(client)
	self.scheduler:flushDeferred()
	return client
end
function World:getServer() return self.server end
function World:getClients() return table.clone(self.clients) end
function World:getClient(key)
	if not key or type(key)=="number" then return self.clients[key or 1] end
	for _,c in self.clients do
		if c.Name==key or c==key or c.player==key or c.serverPlayer==key then return c end
	end
end
function World:removePlayer(key)
	local client=assert(self:getClient(key),"Player not found")
	client.removed=true
	table.remove(self.clients,table.find(self.clients,client))
	local player=client.serverPlayer
	self.departedPlayers=self.departedPlayers or setmetatable({},{__mode="k"})
	if player then self.departedPlayers[player]=true end
	-- A removed client must not keep running delayed tasks in later frames.
	for thread,label in self.scheduler.contexts do
		if type(label)=="table" and label.vm==client and coroutine.status(thread)=="suspended" then
			self.scheduler:cancel(thread)
		end
	end
	self.server.services.Players.PlayerRemoving:Fire(player)
	if player.Character then player.CharacterRemoving:Fire(player.Character) player.Character:Destroy() end
	player:Destroy()
	client.game:Destroy()
	self.replication:flush()
end

local function connections(world)
	local total=0
	local function count(vm)
		for _,obj in vm.game:_rawDescendants() do
			for _,signals in {obj.__signals,obj.__propSignals,obj.__attrSignals} do
				for _,sig in signals do total+=sig:GetConnectionCount() end
			end
		end
	end
	count(world.server)
	for _,client in world.clients do count(client) end
	return total
end

local function updateServerCamera(world)
	local cam=world.server.workspace and world.server.workspace.CurrentCamera
	if not cam or rawget(cam,"__userCFrame")==true then return end
	local spawn=world.server.workspace:FindFirstChildWhichIsA("SpawnLocation",true)
	if spawn then
		local pos=spawn.Position+V.new(0,spawn.Size.Y/2+3,0)
		cam:_rawSet("CFrame",D.CFrame.lookAt(pos+V.new(0,4,14),pos),true)
	end
end

function World.boot(path,opts)
	local start=os.clock()
	opts=opts or {}
	local self=setmetatable({opts=opts,clients={},nextId=0,logs={},errors={},assetLog={},datastoreLog={},assetFaults={},stores={},storeFaults={},
		random=D.Random.new(opts.seed or 1),passes={},badges={},analytics={},teleportData=opts.teleportData,physics=Physics.new(),
		profiler={bootWallMs=0,stepSamplesMs={},bootStepSamplesMs={},
			phases={physicsMs=0,schedulerMs=0,replicationMs=0,clientMs=0},instancesCreated=0,getDescendants=0,raycasts=0,assetCalls=0,
			maxFrameGetDescendants=0,maxFrameRaycasts=0,maxFrameInstances=0,startConnections=0,endConnections=0}},World)
	if opts.breadcrumbPath or opts.traceLoads then
		self.loadChains=setmetatable({},{__mode="k"})
		self.loadTrace={}
	end
	for k,v in opts.failAssets or {} do
		if type(k)=="number" then self.assetFaults[tostring(v)]="permission denied" else self.assetFaults[k]=v end
	end
	for k,v in opts.failDataStore or {} do
		if type(k)=="number" then self.storeFaults[tostring(v)]="datastore unavailable" else self.storeFaults[k]=v end
	end
	self.scheduler=Scheduler.new({onError=function(err,trace,label)
		local info=if type(label)=="table" then label else {}
		record(self,info.vm or self.server,info.script,"error",err,trace)
	end})
	if opts.breadcrumbPath then installBreadcrumbWriter(self) end
	self.replication=Replication.new(self)
	self.server=newVM(self,"server","server")
	self.project=Loader.load(path,self.server.game,self.server.ctx,opts)
	self.projectName=self.project.projectName
	for _,metric in self.project.chunkMetrics do
		if metric.warning then record(self,self.server,self.project.byPath[metric.logicalPath],"warn",metric.warning) end
	end
	self.server.game.Loaded:Fire()
	if opts.autoStartScripts~=false then
		for _,obj in self.project.scripts do
			if obj.ClassName=="Script" and (obj:IsDescendantOf(self.server.services.ServerScriptService) or obj:IsDescendantOf(self.server.workspace)) then
				self:_runScript(self.server,obj)
			end
		end
	end
	self.scheduler:flushDeferred()
	self:step(0)
	for i=1,opts.players or 1 do self:addPlayer((opts.playerNames or {})[i]) end
	self:step(0)
	updateServerCamera(self)
	self.booted=true
	self:markBootComplete()
	self.profiler.bootWallMs=(os.clock()-start)*1000
	self.profiler.startConnections=connections(self)
	self.profiler.endConnections=self.profiler.startConnections
	return self
end

local function stepDefaultWalk(client,dt)
	if dt<=0 or not client.serverPlayer then return end
	local keys=client.ctx.keys
	local wDown=keys[tostring(E.KeyCode.W)]~=nil
	local sDown=keys[tostring(E.KeyCode.S)]~=nil
	local aDown=keys[tostring(E.KeyCode.A)]~=nil
	local dDown=keys[tostring(E.KeyCode.D)]~=nil
	local char=client.serverPlayer.Character
	if not char then return end
	local hum=char:FindFirstChildOfClass("Humanoid")
	-- Relinquish control when a script supplies its own direction.
	local expected=if client.__walking and client.__walkHum==hum then client.__walkDir else V.zero
	if hum and hum.MoveDirection~=expected then
		client.__walking,client.__walkDir=false,nil
		return
	end
	if not (wDown or sDown or aDown or dDown) then
		if hum and rawget(client,"__walking") then
			client.__walking,client.__walkDir=false,nil
			hum.MoveDirection=V.zero
		end
		return
	end
	local cam=client.workspace and client.workspace.CurrentCamera
	local lv=if cam then cam.CFrame.LookVector else V.new(0,0,-1)
	local rv=if cam then cam.CFrame.RightVector else V.new(1,0,0)
	local fwd=V.new(lv.X,0,lv.Z)
	local right=V.new(rv.X,0,rv.Z)
	fwd=if fwd.Magnitude>1e-4 then fwd.Unit else V.new(0,0,-1)
	right=if right.Magnitude>1e-4 then right.Unit else V.new(1,0,0)
	local move=V.zero
	if wDown then move+=fwd end
	if sDown then move-=fwd end
	if dDown then move+=right end
	if aDown then move-=right end
	if move.Magnitude<1e-4 then
		client.__walking,client.__walkDir=false,nil
		if hum then hum.MoveDirection=V.zero end
		return
	end
	local dir=move.Unit
	local speed=if hum then hum.WalkSpeed else 16
	if hum then
		client.__walking,client.__walkHum,client.__walkDir=true,hum,dir
		hum.MoveDirection=dir
		if hum.MoveDirection~=dir then return end
	end
	local piv=char:GetPivot()
	local nextPos=piv.Position+dir*speed*dt
	char:PivotTo(D.CFrame.lookAt(nextPos,nextPos+dir))
end

function World:step(dt)
	assert(not self.destroyed,"Simulation destroyed")
	dt=dt or 1/60
	assert(dt>=0,"Negative timestep")
	local start,p=os.clock(),self.profiler
	-- Startup scripts run between zero-duration steps. Include their calls
	-- in the next boot frame without charging them to measured gameplay.
	local calls=if self.booted then p.getDescendants else self.bootCalls or 0
	local rays,created=p.raycasts,p.instancesCreated
	for _,client in self.clients do stepDefaultWalk(client,dt) end
	local run=self.server.services.RunService
	local phases,t=p.phases,os.clock()
	phases.clientMs+=(t-start)*1000
	local function finish(key)
		local now=os.clock()
		phases[key]+=(now-t)*1000
		t=now
	end
	self.physics:step(self.server.workspace,dt)
	finish("physicsMs")
	run.PreAnimation:Fire(dt)
	run.PreSimulation:Fire(dt)
	run.Stepped:Fire(self.scheduler.now,dt)
	self.scheduler:step(dt)
	run.PostSimulation:Fire(dt)
	run.Heartbeat:Fire(dt)
	self.server.tweens:step(dt)
	finish("schedulerMs")
	self.replication:flush()
	finish("replicationMs")
	for _,client in self.clients do
		updateDefaultCamera(client)
		local cr=client.services.RunService
		cr.PreRender:Fire(dt)
		cr.RenderStepped:Fire(dt)
		local callbacks={}
		for _,entry in client.ctx.render do table.insert(callbacks,entry) end
		table.sort(callbacks,function(a,b)
			if a.priority==b.priority then return a.name<b.name end
			return a.priority<b.priority
		end)
		for _,entry in callbacks do self.scheduler:spawn(self.scheduler:_thread(entry.fn,{vm=client}),dt) end
		cr.Heartbeat:Fire(dt)
		client.tweens:step(dt)
	end
	finish("clientMs")
	self.scheduler:flushDeferred()
	finish("schedulerMs")
	p.maxFrameGetDescendants=math.max(p.maxFrameGetDescendants,p.getDescendants-calls)
	if not self.booted then self.bootCalls=p.getDescendants end
	p.maxFrameRaycasts=math.max(p.maxFrameRaycasts,p.raycasts-rays)
	p.maxFrameInstances=math.max(p.maxFrameInstances,p.instancesCreated-created)
	if dt>0 or not self.booted then
		local elapsed=(os.clock()-start)*1000
		table.insert(if dt>0 then p.stepSamplesMs else p.bootStepSamplesMs,elapsed)
		if self.measuring and dt>0 then
			local window=p.measured
			table.insert(window.stepSamplesMs,elapsed)
			window.maxFrameGetDescendants=math.max(window.maxFrameGetDescendants,p.getDescendants-calls)
		end
	end
	return self
end
function World:stepFrames(n,fps)
	assert((fps or 60)>0,"Invalid fps")
	for _=1,n do self:step(1/(fps or 60)) end
	return self
end
function World:advance(seconds,fps)
	local rate=fps or 60
	assert(seconds>=0 and rate>0,"Invalid duration or fps")
	local frames=math.floor(seconds*rate+1e-9)
	self:stepFrames(frames,rate)
	if seconds-frames/rate>1e-9 then self:step(seconds-frames/rate) end
	return self
end

local function lookup(root,key,class)
	if type(key)=="table" then return key end
	local path=key:gsub("/","."):gsub("^game%.","")
	for _,obj in root:_rawDescendants() do
		if not obj:IsA(class) then continue end
		local full=obj:GetFullName()
		if obj.Name==key or full==path or full:sub(-#path-1)=="."..path then return obj end
	end
	error(class.." not found: "..key,3)
end

function Client:setTextBox(key,text)
	local box=lookup(self.playerGui,key,"TextBox")
	assert(box.TextEditable~=false,"TextBox is not editable: "..box:GetFullName())
	local rec=self.layout:getRecord(box,self.playerGui,self.viewport,self.guiInset)
	assert(rec and rec.effectiveVisible,"Invisible TextBox: "..box:GetFullName())
	self.ctx.focus=box
	box.Focused:Fire()
	box.Text=tostring(text)
	self.ctx.focus=nil
	box.FocusLost:Fire(true,nil)
	return box
end

local function dispatch(client,kind,key,state,processed)
	local ctx=client.ctx
	local input=client.services.UserInputService
	if kind~=ctx.lastInputType then
		ctx.lastInputType=kind
		input.LastInputTypeChanged:Fire(kind)
	end
	local obj={__rbxType="InputObject",UserInputType=kind,KeyCode=key,UserInputState=state,Position=V.new(ctx.mouse.X,ctx.mouse.Y,0),Delta=V.zero}
	-- Equal native EnumItems may have distinct userdata identities.
	local index=tostring(if kind==E.UserInputType.Keyboard or kind==E.UserInputType.Gamepad1 then key else kind)
	local event
	if state==E.UserInputState.Begin then event="InputBegan" ctx.keys[index]=obj
	elseif state==E.UserInputState.End then event="InputEnded" ctx.keys[index]=nil
	else event="InputChanged" end
	local actions={}
	for _,binding in ctx.actions do
		if table.find(binding.inputTypes,key) or table.find(binding.inputTypes,kind) then table.insert(actions,binding) end
	end
	table.sort(actions,function(a,b) return a.priorityLevel>b.priorityLevel end)
	for _,action in actions do
		local sink=false
		ctx.scheduler:spawn(ctx.scheduler:_thread(function()
			sink=action.fn(action.name,state,obj)==E.ContextActionResult.Sink
		end,{vm=client}))
		if sink then processed=true break end
	end
	input[event]:Fire(obj,processed or false)
	return obj
end
local KEY_ALIASES={
	[" "]="Space",space="Space",
	["0"]="Zero",["1"]="One",["2"]="Two",["3"]="Three",["4"]="Four",
	["5"]="Five",["6"]="Six",["7"]="Seven",["8"]="Eight",["9"]="Nine",
	arrowup="Up",up="Up",arrowdown="Down",down="Down",
	arrowleft="Left",left="Left",arrowright="Right",right="Right",
	enter="Return",["return"]="Return",
	shift="LeftShift",leftshift="LeftShift",rightshift="RightShift",
	control="LeftControl",ctrl="LeftControl",leftcontrol="LeftControl",
	alt="LeftAlt",leftalt="LeftAlt",
	escape="Escape",esc="Escape",backspace="Backspace",tab="Tab",
}
local function safeKeyEnum(name)
	local ok,val=pcall(function() return E.KeyCode[name] end)
	return if ok and val~=nil then val else nil
end
local function keyCode(key)
	if type(key)~="string" then return key end
	local exact=safeKeyEnum(key)
	if exact then return exact end
	local mapped=KEY_ALIASES[string.lower(key)]
	if mapped then
		local v=safeKeyEnum(mapped)
		if v then return v end
	end
	if #key==1 and key:match("%a") then
		local v=safeKeyEnum(string.upper(key))
		if v then return v end
	end
	return E.KeyCode.Unknown
end
function Client:keyDown(key) return dispatch(self,E.UserInputType.Keyboard,keyCode(key),E.UserInputState.Begin) end
function Client:keyUp(key) return dispatch(self,E.UserInputType.Keyboard,keyCode(key),E.UserInputState.End) end
function Client:pressKey(key,hold)
	self:keyDown(key)
	if hold and hold>0 then self.scheduler:delay(hold,function() if not self.removed then self:keyUp(key) end end)
	else self:keyUp(key) end
end
function Client:moveMouse(x,y)
	self.ctx.mouse=V2.new(x,y)
	return dispatch(self,E.UserInputType.MouseMovement,E.KeyCode.Unknown,E.UserInputState.Change)
end
local function clickWorld(self,x,y)
	local ray=self.workspace.CurrentCamera:ViewportPointToRay(x,y)
	local hit=self.workspace:Raycast(ray.Origin,ray.Direction*10000)
	local part=hit and hit.Instance
	while part and part~=self.workspace do
		local detector=part:FindFirstChildOfClass("ClickDetector")
		if detector then
			detector.MouseClick:Fire(self.player)
			local server=self.clientToServer[detector]
			if server then server.MouseClick:Fire(self.serverPlayer) end
			return detector
		end
		part=part.Parent
	end
end

function Client:clickScreen(x,y)
	self:moveMouse(x,y)
	local gui=self.layout:hitTest(self.playerGui,x,y,self.viewport,self.guiInset)
	local down=dispatch(self,E.UserInputType.MouseButton1,E.KeyCode.Unknown,E.UserInputState.Begin,gui~=nil)
	if gui then
		gui.InputBegan:Fire(down)
		if gui:IsA("GuiButton") then gui.MouseButton1Down:Fire(x,y) end
	end
	local up=dispatch(self,E.UserInputType.MouseButton1,E.KeyCode.Unknown,E.UserInputState.End,gui~=nil)
	if gui then
		gui.InputEnded:Fire(up)
		if gui:IsA("GuiButton") then
			gui.MouseButton1Up:Fire(x,y)
			gui.MouseButton1Click:Fire()
			gui.Activated:Fire(up,1)
		elseif gui:IsA("TextBox") then self.ctx.focus=gui gui.Focused:Fire() end
		return gui
	end
	return clickWorld(self,x,y)
end
local function center(client,obj)
	local rec=client.layout:getRecord(obj,client.playerGui,client.viewport,client.guiInset)
	if not rec or not rec.effectiveVisible or rec.absSize.X<=0 or rec.absSize.Y<=0 then return end
	local pos=rec.absPos+rec.absSize*.5
	if pos.X<0 or pos.Y<0 or pos.X>=client.viewport.X or pos.Y>=client.viewport.Y then return end
	local hit=client.layout:hitTest(client.playerGui,pos.X,pos.Y,client.viewport,client.guiInset)
	if hit==obj or (hit and obj:IsDescendantOf(hit)) then return pos end
end
local function visibleButtons(client)
	local out={}
	for _,obj in client.playerGui:_rawDescendants() do
		if obj:IsA("GuiButton") then
			local rec=client.layout:getRecord(obj,client.playerGui,client.viewport,client.guiInset)
			if rec and rec.effectiveVisible and rec.absSize.X>0 and rec.absSize.Y>0 then
				local p=rec.absPos+rec.absSize*.5
				if p.X>=0 and p.Y>=0 and p.X<client.viewport.X and p.Y<client.viewport.Y then
					local hit=client.layout:hitTest(client.playerGui,p.X,p.Y,client.viewport,client.guiInset)
					if hit==obj or (hit and obj:IsDescendantOf(hit)) then table.insert(out,obj) end
				end
			end
		end
	end
	return out
end
function Client:setInputMode(mode)
	mode=string.lower(tostring(mode or "desktop"))
	local ctx=self.ctx
	local input=self.services.UserInputService
	local guiSvc=self.services.GuiService
	if ctx.inputMode==mode then return mode end
	local disconnect=ctx.inputMode=="gamepad"
	ctx.inputMode,self.inputMode=mode,mode
	if disconnect then input.GamepadDisconnected:Fire(E.UserInputType.Gamepad1) end
	if mode=="touch" then
		input.TouchEnabled,input.KeyboardEnabled,input.MouseEnabled,input.GamepadEnabled=true,false,false,false
		input.PreferredInput=E.PreferredInput.Touch
		guiSvc.TouchControlsEnabled=true
		ctx.lastInputType=E.UserInputType.Touch
		input.LastInputTypeChanged:Fire(E.UserInputType.Touch)
	elseif mode=="gamepad" then
		input.TouchEnabled,input.KeyboardEnabled,input.MouseEnabled,input.GamepadEnabled=false,false,false,true
		input.PreferredInput=E.PreferredInput.Gamepad
		guiSvc.TouchControlsEnabled=false
		ctx.lastInputType=E.UserInputType.Gamepad1
		input.GamepadConnected:Fire(E.UserInputType.Gamepad1)
		input.LastInputTypeChanged:Fire(E.UserInputType.Gamepad1)
	else
		input.TouchEnabled,input.KeyboardEnabled,input.MouseEnabled,input.GamepadEnabled=false,true,true,false
		input.PreferredInput=E.PreferredInput.KeyboardAndMouse
		guiSvc.TouchControlsEnabled=false
		ctx.lastInputType=E.UserInputType.MouseMovement
		input.LastInputTypeChanged:Fire(E.UserInputType.MouseMovement)
	end
	return mode
end
function Client:tapScreen(x,y)
	local ctx=self.ctx
	local input=self.services.UserInputService
	ctx.mouse=V2.new(x,y)
	local gui=self.layout:hitTest(self.playerGui,x,y,self.viewport,self.guiInset)
	local down=dispatch(self,E.UserInputType.Touch,E.KeyCode.Unknown,E.UserInputState.Begin,gui~=nil)
	input.TouchStarted:Fire(down,gui~=nil)
	if gui then
		gui.InputBegan:Fire(down)
		gui.TouchTap:Fire({V2.new(x,y)})
	end
	input.TouchTap:Fire({V2.new(x,y)},gui~=nil)
	local up=dispatch(self,E.UserInputType.Touch,E.KeyCode.Unknown,E.UserInputState.End,gui~=nil)
	input.TouchEnded:Fire(up,gui~=nil)
	if gui then
		gui.InputEnded:Fire(up)
		if gui:IsA("GuiButton") then
			gui.MouseButton1Click:Fire()
			gui.Activated:Fire(up,1)
		elseif gui:IsA("TextBox") then ctx.focus=gui gui.Focused:Fire() end
		return gui
	end
	local detector=clickWorld(self,x,y)
	input.TouchTapInWorld:Fire(V2.new(x,y),false)
	return detector
end
function Client:pressGamepad(buttonName,hold)
	local kc=keyCode(buttonName)
	local down=dispatch(self,E.UserInputType.Gamepad1,kc,E.UserInputState.Begin)
	local guiSvc=self.services.GuiService
	if guiSvc.GuiNavigationEnabled then
		local cur=guiSvc.SelectedObject
		if kc==E.KeyCode.DPadRight or kc==E.KeyCode.DPadDown or kc==E.KeyCode.DPadLeft or kc==E.KeyCode.DPadUp then
			local btns=visibleButtons(self)
			if #btns>0 then
				local idx=table.find(btns,cur) or 0
				if kc==E.KeyCode.DPadRight or kc==E.KeyCode.DPadDown then
					idx=(idx%#btns)+1
				else
					idx=if idx<=1 then #btns else idx-1
				end
				local nxt=btns[idx]
				if cur and cur~=nxt then cur.SelectionLost:Fire() end
				guiSvc:_rawSet("SelectedObject",nxt,false)
				if nxt and nxt~=cur then nxt.SelectionGained:Fire() end
			end
		elseif kc==E.KeyCode.ButtonA and cur and cur:IsA("GuiButton") then
			local rec=self.layout:getRecord(cur,self.playerGui,self.viewport,self.guiInset)
			if rec and rec.effectiveVisible then
				cur.MouseButton1Click:Fire()
				cur.Activated:Fire(down,1)
			end
		end
	end
	if hold and hold>0 then
		self.scheduler:delay(hold,function()
			if not self.removed then dispatch(self,E.UserInputType.Gamepad1,kc,E.UserInputState.End) end
		end)
	else
		dispatch(self,E.UserInputType.Gamepad1,kc,E.UserInputState.End)
	end
end
function Client:clickGui(key)
	local obj=lookup(self.playerGui,key,"GuiObject")
	local pos=assert(center(self,obj),"Invisible, obscured or noninteractive GUI: "..obj:GetFullName())
	return self:clickScreen(pos.X,pos.Y)
end
function Client:clickText(text)
	local needle=text:lower()
	local fallback
	for _,obj in self.playerGui:_rawDescendants() do
		if not (obj:IsA("GuiButton") or obj:IsA("TextLabel")) then continue end
		local label=(obj:_rawGet("Text") or ""):lower()
		if not label:find(needle,1,true) then continue end
		local btn=if obj:IsA("GuiButton") then obj else obj:FindFirstAncestorWhichIsA("GuiButton")
		if btn and center(self,btn) and (btn==obj or center(self,obj)) then
			if label==needle then return self:clickGui(btn) end
			fallback=fallback or btn
		end
	end
	return self:clickGui(assert(fallback,"No visible button containing "..text))
end
function Client:triggerPrompt(key)
	local prompt=lookup(self.workspace,key,"ProximityPrompt")
	local server=self.clientToServer[prompt] or self.serverToClient[prompt] and prompt
	assert(server,"Prompt is not replicated")
	server.Triggered:Fire(self.serverPlayer)
	self.serverToClient[server].Triggered:Fire(self.player)
end
function Client:fireRemote(key,...)
	return lookup(self.game,key,"BaseRemoteEvent"):FireServer(...)
end

local function since(items,t)
	if not t then return table.clone(items) end
	local out={}
	for _,entry in items do if entry.t>=t then table.insert(out,entry) end end
	return out
end
local layoutProperties={"AbsoluteSize","AbsolutePosition","AbsoluteContentSize"}

local function measureLayoutListeners(root,previous,changed)
	if not root then return end
	local objects=root:_rawDescendants()
	table.insert(objects,1,root)
	for _,obj in objects do
		for _,prop in layoutProperties do
			local signal=obj.__propSignals[prop]
			if not signal or signal:GetConnectionCount()==0 then continue end
			local values=previous[obj]
			local old=values and values[prop]
			if not changed and old~=nil then continue end
			local ok,value=pcall(function() return obj[prop] end)
			if not ok or value==nil then continue end
			if not values then
				values={}
				previous[obj]=values
			end
			values[prop]=value
			if not changed or old==nil then continue end
			if (type(value)=="number" and type(old)=="number" and math.abs(value-old)>1e-3)
				or (D.typeof(value)=="Vector2" and D.typeof(old)=="Vector2" and (value-old).Magnitude>1e-3) then
				table.insert(changed,signal)
			end
		end
	end
end

function Client:setViewport(viewport)
	local size=D.fromRoblox(viewport)
	local previous={}
	measureLayoutListeners(self.playerGui,previous)
	self.ctx.viewport,self.viewport=size,size
	self.workspace.CurrentCamera.ViewportSize=size
	self.layout:invalidate()
	for _=1,3 do
		local changed={}
		measureLayoutListeners(self.playerGui,previous,changed)
		if #changed==0 then break end
		for _,signal in changed do signal:Fire() end
		-- Capture listeners created during dispatch before deferred callbacks can resize their objects.
		measureLayoutListeners(self.playerGui,previous)
		self.scheduler:flushDeferred()
		self.layout:invalidate()
	end
end
function World:setViewport(width,height)
	local size=if D.typeof(width)=="Vector2" then D.fromRoblox(width) else V2.new(width,height)
	self.opts.viewport=size
	self.server:setViewport(size)
	for _,client in self.clients do client:setViewport(size) end
end
function World:getRemoteLog(t) return self:getRemoteTraffic(t) end
function World:getErrors() return table.clone(self.errors) end
function World:getLogs(t) return since(self.logs,t) end
function World:getRemoteTraffic(t) return since(self.replication.traffic,t) end
function World:getHangingWaits() return self.scheduler:getPendingWaits() end
function World:getWarnings(t)
	local warnings={}
	for _,entry in self:getLogs(t) do
		if entry.level=="warn" then table.insert(warnings,entry) end
	end
	return warnings
end
function World:getDatastoreLog() return table.clone(self.datastoreLog) end
function World:getDatastoreFailed()
	local failed={}
	for _,entry in self.datastoreLog do
		if entry.ok==false then table.insert(failed,entry) end
	end
	return failed
end
function World:getAssetLog() return table.clone(self.assetLog) end
function World:setAssetFault(pattern,msg) self.assetFaults[tostring(pattern)]=msg end
function World:setDataStoreFault(pattern,msg) self.storeFaults[pattern]=msg end
function World:setTeleportData(data) self.teleportData=data end
function World:grantGamePass(uid,id) self.server.services.MarketplaceService:grantGamePass(uid,id) end
function World:simulateReceipt(player,id)
	local client=self:getClient(player)
	return self.server.services.MarketplaceService:simulateReceipt(if client then client.serverPlayer else player,id)
end
local function summarize(profile)
	local samples=table.clone(profile.stepSamplesMs)
	table.sort(samples)
	local sum=0
	for _,ms in samples do sum+=ms end
	profile.avgStepMs=sum/math.max(1,#samples)
	profile.p95StepMs=samples[math.ceil(#samples*0.95)] or 0
	profile.maxStepMs=samples[#samples] or 0
	return profile
end
function World:markBootComplete()
	local p=self.profiler
	p.bootMaxGetDescendants=p.maxFrameGetDescendants
	if self.opts.breadcrumbPath then
		writeBreadcrumb(self,self.serde.encode("json",{phase="booted",requireChain={}}))
	end
	self:beginMeasuredWindow()
end
function World:beginMeasuredWindow()
	self.profiler.measured={stepSamplesMs={},maxFrameGetDescendants=0}
	self.measuring=true
end
function World:endMeasuredWindow()
	self.measuring=false
	return summarize(self.profiler.measured)
end
function World:getProfile()
	summarize(self.profiler)
	summarize(self.profiler.measured)
	self.profiler.endConnections=connections(self)
	return self.profiler
end
function World:getStats()
	return {time=self.scheduler.now,frame=self.scheduler.frame,players=#self.clients,instances=#self.server.game:_rawDescendants()+1,
		errors=#self.errors,logs=#self.logs,remoteCalls=#self.replication.traffic,assetCalls=#self.assetLog,connections=connections(self)}
end
function World:setCamera(pos,lookAt,fov)
	self._cameraOverride={pos=D.fromRoblox(pos),lookAt=D.fromRoblox(lookAt),fov=fov}
end
function World:clearCameraOverride() self._cameraOverride=nil end
function World:auditUI(index,opts)
	if type(index)=="table" then opts,index=index,nil end
	opts=opts or {}
	local c=assert(self:getClient(index),"No client")
	local vp=D.fromRoblox(opts.viewport) or c.viewport
	local function audit()
		local issues=c.layout:audit(c.playerGui,vp,c.guiInset)
		for _,row in c.layout:buildDrawList(c.playerGui,vp,c.guiInset) do
			if row.interactive and row.rect[2]+row.rect[4]>vp.Y-(opts.safeMarginBottom or 8) then
				table.insert(issues,{severity="warning",kind="safe_margin_bottom",path=row.path,rect=row.rect,message="Control extends into bottom safe margin"})
			end
		end
		return issues
	end
	local prevViewport=c.viewport
	if not opts.viewport or opts.responsive==false or (vp-prevViewport).Magnitude<=1e-3 then return audit() end
	local ok,issues=pcall(function()
		c:setViewport(vp)
		return audit()
	end)
	local restored,restoreError=pcall(c.setViewport,c,prevViewport)
	if not ok then error(issues,0) end
	if not restored then error(restoreError,0) end
	return issues
end
function World:assertNoErrors()
	if #self.errors>0 then error(self.errors[1].message.."\n"..self.errors[1].trace,2) end
	return true
end
function World:destroy()
	if self.destroyed then return end
	for _,client in self:getClients() do self:removePlayer(client) end
	for _,fn in self.server.ctx.closeHandlers do self.scheduler:spawn(fn) end
	self.scheduler:flushDeferred()
	self.server.game:Destroy()
	table.clear(self.scheduler.timers)
	table.clear(self.scheduler.deferred)
	table.clear(self.scheduler.waits)
	table.clear(self.replication.queue)
	self.destroyed=true
end
return World
