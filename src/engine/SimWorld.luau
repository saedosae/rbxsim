local luau=require("@lune/luau")
local r=require("@lune/roblox")
local Instance=require("../core/Instance")
local Scheduler=require("../core/Scheduler")
local Signal=require("../core/Signal")
local D=require("../core/Datatypes")
local Types=require("../core/Types")
local Bytecode=require("../core/Bytecode")
local Physics=require("./Physics")
local TweenEngine=require("./TweenEngine")
local GuiLayout=require("./GuiLayout")
local Services=require("./Services")
local ParticleEngine=require("./ParticleEngine")
local SceneAudits=require("./SceneAudits")
local Loader=require("./ProjectLoader")
local Replication=require("./Replication")
local V,V2,E=D.Vector3,D.Vector2,D.Enum
local World,Client={},{}
local defaultPlayerModule=[[
local UserInputService = game:GetService("UserInputService")
local controls = {
	Enable = function() end,
	Disable = function() end,
	GetMoveVector = function() return UserInputService:_rbxsimMoveVector() end,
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
local UserInputService = game:GetService("UserInputService")
return {
	Enable = function() end,
	Disable = function() end,
	GetMoveVector = function() return UserInputService:_rbxsimMoveVector() end,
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

local function notifyTag(ctx,obj,tag,added)
	local sig=ctx.tagEvents[if added then "Added" else "Removed"][tag]
	if sig then sig:Fire(obj) end
end
local function within(node,root)
	while node do
		if node==root then return true end
		node=rawget(node,"__parent")
	end
	return false
end
local function treeSize(obj)
	local n=1
	for _,child in obj.__children do n+=treeSize(child) end
	return n
end
local function tagMutation(ctx,kind,obj,key,value)
	if kind=="tag" and obj:IsDescendantOf(ctx.game) then notifyTag(ctx,obj,key,value)
	elseif kind=="parent" then
		local before,after=within(value,ctx.game),within(key,ctx.game)
		if before~=after then
			local stats=ctx.vm.services and ctx.vm.services.Stats
			if stats then stats.__props.InstanceCount+=(if after then 1 else -1)*treeSize(obj) end
		end
	end
end

function World:_warn(client,message) record(self,client or self.server,nil,"warn",message) end

local samplePeaks
local function sampleParticlePeak(world)
	local total=world.server.particles.count
	for _,client in world.clients do total+=client.particles.count end
	world.peakParticles=math.max(world.peakParticles or 0,total)
	if world.measuring then
		local w=world.profiler.measured
		w.peakParticles=math.max(w.peakParticles,total)
	end
end
local promptInput
-- What moves a rig's other parts when a local script writes it.
local jointInputs={C0=true,C1=true,Transform=true,Part0=true,Part1=true,Enabled=true,Attachment0=true,Attachment1=true,IsKinematic=true}
local function isJoint(obj)
	return obj:IsA("JointInstance") or obj:IsA("WeldConstraint") or obj.__className=="AnimationConstraint"
end
local placed={CFrame=true,Position=true,Orientation=true,Rotation=true}
-- True for a write the server sent. A listener on the same instance may write inside it: that is local.
local function arriving(ctx,obj,key,value)
	return ctx.receiving==obj and key==ctx.receivingKey and value==ctx.receivingValue
end
local effectClass={ParticleEmitter=true,Smoke=true,Fire=true,Sparkles=true,Trail=true,Explosion=true}
local CAMERA_ZOOM=V.new(0,4,14).Magnitude
local function newVM(world,role,id)
	local vm=setmetatable({world=world,id=id,role=role,inputMode="desktop",globals={},shared={},cache={},loading={},started={},cameraZoom=CAMERA_ZOOM,
		tweens=TweenEngine.new(world.scheduler),layout=GuiLayout.new()},Client)
	vm.particles=ParticleEngine.new({seed=world.opts.seed or 1})
	function vm.particles.emit(engine,emitter,count)
		ParticleEngine.emit(engine,emitter,count)
		sampleParticlePeak(world)
	end
	local ctx={vmRole=role,vmId=id,vm=vm,world=world,profiler=world.profiler,scheduler=world.scheduler,
		particleEngine=vm.particles,hasEffects=false,effects=setmetatable({},{__mode="k"}),signalBehavior=world.opts.signalBehavior or "Immediate",
		physicsProvider=world.physics,tweenProvider=vm.tweens,layoutProvider=vm.layout,remoteRouter=world.replication,
		viewport=D.fromRoblox(world.opts.viewport) or V2.new(1280,720),guiInset=V2.new(0,36),render={},keys={},mouse=V2.zero,actions={},closeHandlers={},lastInputType=E.UserInputType.MouseMovement,inputMode="desktop",
		controllerProfile="xbox",isConsole=nil,connectedPads={},padState={},touchMoveVector=V.zero,safeInsets={36,0,0,0},hapticLog={},hapticMotors={},
		prompts=setmetatable({},{__mode="k"}),joints=setmetatable({},{__mode="k"}),moved={},dying={},promptsShown={},promptHolds={}}
	vm.ctx,vm.physics=ctx,world.physics
	if role=="server" then ctx.onDied=function(humanoid) world:_respawn(humanoid.Parent) end
	else ctx.promptInput=function(prompt,down) promptInput(vm,prompt,down) end end
	vm.guiLayout=vm.layout
	vm.random=D.Random.new(world.opts.seed or 1)
	vm.math=table.clone(math)
	vm.math.randomseed=function(seed) vm.random=D.Random.new(seed) end
	vm.math.random=function(low,high)
		if low==nil then return vm.random:NextNumber() end
		if high==nil then return vm.random:NextInteger(1,low) end
		return vm.random:NextInteger(low,high)
	end
	D.onUnknownEnum=function(enum,item)
		local key="Enum."..enum.."."..tostring(item)
		if world.unknownEnums[key] then return end
		world.unknownEnums[key]=true
		record(world,vm,nil,"warn",key.." is not in the simulator's Roblox API dump: if it is a typo, Roblox raises an error here")
	end
	-- Signals share a single clock and timer queue, but callback failures belong to the receiving VM.
	vm.sources={}
	local function callbackThread(fn)
		local source=if type(fn)=="function" then debug.info(fn,"s") else nil
		local obj=source and vm.sources[source]
		return world.scheduler:_thread(fn,{vm=vm,script=obj,run=obj and vm.started[obj]})
	end
	ctx.scheduler=setmetatable({
		spawn=function(_,fn,...) return world.scheduler:spawn(callbackThread(fn),...) end,
		defer=function(_,fn,...) return world.scheduler:defer(callbackThread(fn),...) end,
		-- The script run a handler belongs to; disabling the script silences its connections.
		runOf=function(fn)
			local obj=vm.sources[debug.info(fn,"s")]
			return obj and vm.started[obj]
		end,
	},{__index=world.scheduler,__newindex=world.scheduler})
	vm.tweens._scheduler,vm.tweens._deferred=ctx.scheduler,ctx.signalBehavior=="Deferred"
	local function walked(obj,key,value,old)
		return (key=="Position" or key=="CFrame") and obj.__props.Name=="HumanoidRootPart" and (key=="Position" or value.Position~=old.Position)
	end
	if role=="server" then
		ctx.onReplicate=function(obj,kind,key,value,old)
			if kind=="prop" and walked(obj,key,value,old) then rawset(obj,"__moves",(rawget(obj,"__moves") or 0)+1) end
			if #world.clients>0 then world.replication:mutate(kind,obj,key,value) end
		end
	end
	ctx.onMutate=function(kind,obj,key,value,old)
		if ctx.snapshotMutation then ctx.snapshotMutation(kind,obj,key,value) end
		if kind~="prop" and ctx.tagEvents then tagMutation(ctx,kind,obj,key,value) end
		if kind=="create" and effectClass[obj.__className] then
			ctx.hasEffects=true
			ctx.effects[obj]=true
		end
		if kind=="create" and obj.__className=="ProximityPrompt" then ctx.prompts[obj]=true end
		if role=="client" then
			if kind=="create" and isJoint(obj) then
				ctx.joints[obj]=true
				if not ctx.receiving then ctx.jointsChanged,ctx._animDirty=true,true end
			end
			if kind=="parent" and ctx.workspace and not rawget(obj,"__replicated") then
				local index=rawget(ctx.workspace,"__physicsIndex")
				if ctx.joints[obj] or (index and index.linked[obj]) then ctx._animDirty=true end
			elseif kind=="prop" and obj.__className=="Camera" then
				-- A game script's CFrame lasts until the default camera next runs, as in Roblox. A scenario's
				-- pins the camera until CameraType or CameraSubject is set.
				if key=="CFrame" then
					local by=world.scheduler.contexts[coroutine.running()]
					local scenario=if type(by)=="table" then not by.script else world.scheduler.running==0 and not vm.tweening
					if scenario then rawset(obj,"__pinned",true) end
					rawset(obj,"__userCFrame",rawget(obj,"__pinned")==true)
				end
			elseif kind=="prop" and obj==vm.player and (key=="CameraMinZoomDistance" or key=="CameraMaxZoomDistance") then
				-- The zoom stays where a limit pushed it after the limit loosens.
				vm.cameraZoom=math.max(obj.CameraMinZoomDistance,math.min(vm.cameraZoom,obj.CameraMaxZoomDistance))
			elseif kind=="prop" and (placed[key] or jointInputs[key]) then
				if arriving(ctx,obj,key,value) then
					if ctx.jointsChanged then
						local index=rawget(ctx.workspace,"__physicsIndex")
						if ctx.joints[obj] or (index and (index.jointed[obj] or index.linked[obj])) then ctx._animDirty=true end
					end
				elseif placed[key] then
					-- A local move holds until a server move this client had not seen yet: see promptUsable.
					if walked(obj,key,value,old) then rawset(obj,"__movedAfter",rawget(obj,"__moves") or 0) end
					local index=rawget(ctx.workspace,"__physicsIndex")
					if not index then ctx.moved[obj]=true
					elseif index.pendingCount>0 or index.jointed[obj] or index.linked[obj] then ctx._animDirty=true end
				elseif isJoint(obj) then
					-- The server keeps sending its own pose for these parts, so solve from now on.
					ctx.jointsChanged,ctx._animDirty=true,true
				end
			end
		end
		if world.measuring and obj.__className=="Highlight" and (kind=="parent" or key=="Enabled") then
			samplePeaks(world)
		end
		if kind=="prop" and type(value)=="string" and value:match("^rbxassetid://") and not arriving(ctx,obj,key,value) then
			local ok,err=pcall(Services.asset,ctx,obj.ClassName.."."..key,value)
			if not ok then
				if world.project then error(err,2) else record(world,vm,nil,"error",err,err) end
			end
		end
	end
	ctx.onWarn=function(message)
		local label=world.scheduler.contexts[coroutine.running()]
		record(world,vm,if type(label)=="table" then label.script else nil,"warn",message)
	end
	vm.game,vm.services=Services.build(ctx)
	ctx.onTag=function(obj,tag,added) notifyTag(ctx,obj,tag,added) end
	if ctx.signalBehavior=="Deferred" then
		-- Services also install some signals eagerly.
		for _,service in vm.services do
			for _,signal in rawget(service,"__signals") or {} do signal.deferred=true end
		end
	end
	vm.dataModel,vm.workspace,vm.scheduler,vm.viewport,vm.guiInset=vm.game,ctx.workspace,world.scheduler,ctx.viewport,ctx.guiInset
	return vm
end

local globals={math=math,string=string,table=table,bit32=bit32,utf8=utf8,buffer=buffer,coroutine=coroutine,
	pairs=pairs,ipairs=ipairs,next=next,pcall=pcall,xpcall=xpcall,assert=assert,error=error,select=select,
	tonumber=tonumber,tostring=tostring,setmetatable=setmetatable,getmetatable=getmetatable,
	rawget=rawget,rawset=rawset,rawequal=rawequal,rawlen=rawlen,unpack=unpack,newproxy=newproxy,
	_VERSION=_VERSION,gcinfo=gcinfo,debug={traceback=debug.traceback,info=debug.info,profilebegin=function() end,
		profileend=function() end,setmemorycategory=function() return "" end,resetmemorycategory=function() end}}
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
		if coroutine.status(thread)~="suspended" or self:_stopped(thread) then return false end
		world.writingThreads[thread]=true
		self.running+=1
		local ok,value,json=coroutine.resume(thread,...)
		while ok and value==writeRequest do
			ok,value,json=coroutine.resume(thread,pcall(writeBreadcrumb,world,json))
		end
		self.running-=1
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
	env.task=world.scheduler:makeTaskLib({vm=vm,script=obj,run=obj and vm.started[obj]})
	env.spawn,env.wait,env.delay=env.task.spawn,env.task.wait,env.task.delay
	env.Instance={fromExisting=Instance.fromExisting,new=function(class,parent)
		if type(class)~="string" or not Types.isCreatable(class) then
			error(string.format('Unable to create an Instance of type "%s"',tostring(class)),2)
		end
		local instance=Instance.new(class,vm.ctx)
		if Types.isNewerClass(class) then Instance.recordGap(instance,"Instance.new","Class") end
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
		local chunk=if obj and type(code)=="string" and string.byte(code)~=0 then Bytecode.get(code) or code else code
		local ok,fn=pcall(luau.load,chunk,{environment={},injectGlobals=false,debugName=name or "loadstring"})
		if not ok then return nil,fn end
		setfenv(fn,table.clone(env))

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
			local values=table.pack(fn())
			assert(values.n==1,"Module code did not return exactly one value")
			return values[1]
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
	local run=if obj then {} else nil
	if obj then vm.started[obj]=run end
	local fn,err=environment(self,vm,obj).loadstring(code or obj.Source,path or obj.__sourceFile or obj:GetFullName())
	if not fn then record(self,vm,obj,"error",err,err) return end
	return self.scheduler:spawn(self.scheduler:_thread(fn,{vm=vm,script=obj,run=run}))
end
-- Where Roblox runs a script: Legacy scripts by class and container, others by RunContext.
local function runsHere(vm,obj)
	if obj.__destroyed or not obj:IsDescendantOf(vm.game) then return false end
	local s=vm.services
	local context=obj.ClassName=="Script" and obj.RunContext or E.RunContext.Legacy
	if vm.role=="server" then
		if obj.ClassName~="Script" or context==E.RunContext.Client then return false end
		return obj:IsDescendantOf(s.ServerScriptService) or obj:IsDescendantOf(s.Workspace)
			or (context==E.RunContext.Server and obj:IsDescendantOf(s.ReplicatedStorage))
			or (obj:IsDescendantOf(s.Players) and obj:FindFirstAncestorOfClass("Backpack")~=nil)
	end
	if obj:FindFirstAncestorOfClass("StarterGear") then return false end
	if context==E.RunContext.Client then
		return obj:IsDescendantOf(s.Workspace) or obj:IsDescendantOf(s.ReplicatedStorage) or obj:IsDescendantOf(s.ReplicatedFirst)
			or obj:IsDescendantOf(vm.player)
	end
	if obj.ClassName~="LocalScript" then return false end
	local character=vm.player.Character
	return obj:IsDescendantOf(s.ReplicatedFirst) or obj:IsDescendantOf(vm.player) or (character~=nil and obj:IsDescendantOf(character))
end
-- Scripts cloned, parented in or enabled at runtime start on the next deferred pass.
local function startWhenParented(vm)
	local function start(obj)
		if vm.started[obj] or not runsHere(vm,obj) then return end
		vm.world.scheduler:defer(function()
			if not vm.removed and not vm.world.destroyed and runsHere(vm,obj) then vm.world:_runScript(vm,obj) end
		end)
	end
	vm.ctx.onScriptParented=start
	-- Disabling drops the script's threads; enabling it or changing RunContext starts a fresh run.
	vm.ctx.onScriptToggled=function(obj)
		local run=vm.started[obj]
		if run then
			vm.started[obj]=nil
			vm.world.scheduler:stopRun(run)
		end
		start(obj)
	end
end

-- Returns what the code returns, or nil and the message when it fails before it yields.
local function evaluate(vm,code,...)
	local fn,err=environment(vm.world,vm,nil).loadstring(code,"eval-"..vm.id)
	if not fn then record(vm.world,vm,nil,"error",err,err) return nil,(tostring(err):gsub("%s*%[Stack Begin%].*",""):gsub("%s*stack traceback:.*","")) end
	local results
	local label={vm=vm}
	vm.scheduler:spawn(vm.scheduler:_thread(function(...) results=table.pack(fn(...)) end,label),...)
	if results then return table.unpack(results,1,results.n) end
	if label.failed~=nil then return nil,tostring(label.failed) end
end
function Client:eval(code,...) return evaluate(self,code,...) end
function World:evalServer(code,...) return evaluate(self.server,code,...) end

local function startLocal(client)
	if client.removed or client.world.opts.autoStartScripts==false then return end
	local s=client.services
	for _,root in {s.ReplicatedFirst,client.player,client.player.Character or false,s.ReplicatedStorage,s.Workspace} do
		if root then
			for _,obj in root:_rawDescendants() do
				if (obj.ClassName=="LocalScript" or obj.ClassName=="Script") and runsHere(client,obj) then
					client.world:_runScript(client,obj)
				end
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
		old:Destroy()
	end
	local pack=player:FindFirstChildOfClass("Backpack")
	if pack then pack:Destroy() end
	pack=Instance.new("Backpack",self.server.ctx)
	pack.Parent=player
	cloneChildren(self.server.services.StarterPack,pack)
	cloneChildren(player.StarterGear,pack)
	local char=Services.character(self.server.ctx,player.Name,self.opts)
	cloneChildren(self.server.services.StarterPlayer.StarterCharacterScripts,char)
	self.replication:resetGui(player)
	local outer=self.midway
	self.midway=true
	Instance.setCharacter(player,char,true)
	self.midway=outer
	if player.Character==char and player.Parent and not char.__destroyed then char.Parent=self.server.workspace end
end

-- Roblox respawns a dead player's character after Players.RespawnTime.
function World:_respawn(char)
	local players=self.server.services.Players
	for _,client in self.clients do
		local player=client.serverPlayer
		if char and player.Character==char then
			self.scheduler:delay(players.RespawnTime or 5,function()
				if not client.removed and player.Character==char and players.CharacterAutoLoads then self:_spawn(player) end
			end)
			return
		end
	end
end

-- Walk every humanoid with a MoveTo goal. A client's own character moves on the server, as its
-- network ownership would replicate.
local ARRIVE_RADIUS=0.05
local function stepWalkers(world,vm,dt)
	local list=vm.ctx.walkers
	if not list or #list==0 or dt<=0 then return end
	local function isCharacter(part)
		local model=part:FindFirstAncestorOfClass("Model")
		for _,client in world.clients do
			if model and (client.serverPlayer.Character==model or (client.player and client.player.Character==model)) then return true end
		end
		return false
	end
	for _,hum in table.clone(list) do
		local walk=hum.__walk
		local model=hum.Parent
		if not walk or hum.__destroyed or not model or hum.Health<=0 then
			hum.__walk=nil
			table.remove(list,table.find(list,hum))
			continue
		end
		if vm.serverPlayer and vm.player and vm.player.Character==model then model=vm.serverPlayer.Character or model end
		local root=model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart
		walk.left-=dt
		local goal=hum.WalkToPoint
		local target=hum.WalkToPart
		if target then goal=if target.__destroyed then nil else target.CFrame:PointToWorldSpace(goal) end
		local arrived=false
		local isPlayer=root~=nil and isCharacter(root)
		-- Simulated player rigs are anchored by the simulator; any other anchored root stays put, as in Roblox.
		if root and goal and (isPlayer or not root.Anchored) then
			local offset=(goal-root.Position)*V.new(1,0,1)
			local reach=hum.WalkSpeed*dt
			local dir=if offset.Magnitude>1e-6 then offset.Unit else V.zero
			local ws=model:FindFirstAncestorOfClass("Workspace")
			local wall=ws and offset.Magnitude>1e-6
				and world.physics:walkObstacle(ws,hum,root,dir*math.min(offset.Magnitude,reach+root.Size.Z/2),isCharacter)
			if not wall then
				arrived=offset.Magnitude<=math.max(reach,ARRIVE_RADIUS)
				local position=root.Position+(if arrived then offset else dir*reach)
				if root.Anchored and ws then
					-- An anchored rig has no gravity: keep its feet on whatever is below.
					local height=Physics.standHeight(hum,root)
					local params=D.RaycastParams.new()
					params.FilterDescendantsInstances={model}
					params.RespectCanCollide=true
					params.CollisionGroup=root.CollisionGroup
					local ground=ws:Raycast(position,V.new(0,-height-4,0),params)
					if ground then position=V.new(position.X,ground.Position.Y+height,position.Z) end
				end
				local facing=if offset.Magnitude>0.01 then D.CFrame.lookAt(position,position+dir) else root.CFrame.Rotation+position
				model:PivotTo(facing*root.CFrame:ToObjectSpace(model:GetPivot()))
			end
			hum.MoveDirection=if arrived or wall then V.zero else dir
		end
		if arrived or walk.left<=0 then
			hum.__walk=nil
			hum.MoveDirection=V.zero
			table.remove(list,table.find(list,hum))
			hum.MoveToFinished:Fire(arrived)
		end
	end
end
local function stepTouches(world,vm,dt)
	local characters={}
	for _,player in vm.services.Players:GetPlayers() do
		if player.Character then characters[player.Character]=true end
	end
	world.physics:stepTouches(vm.workspace,dt,characters)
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
	if not pos then return end
	-- Follow from the direction the camera already has, so a cutscene hands over where it looked.
	local cf,state=cam:_rawGet("CFrame"),client.cameraState
	if not state or not rawequal(state.cf,cf) then
		local pitch,yaw=cf:ToOrientation()
		pitch=math.clamp(pitch,-math.rad(80),math.rad(80))
		state={look=D.CFrame.fromOrientation(pitch,yaw,0).LookVector}
		client.cameraState=state
	end
	local player=client.player
	client.cameraZoom=math.max(player.CameraMinZoomDistance,math.min(client.cameraZoom,player.CameraMaxZoomDistance))
	local zoom=if player.CameraMode==E.CameraMode.LockFirstPerson then 0.5 else client.cameraZoom
	cam:_rawSet("CFrame",D.CFrame.lookAt(pos-state.look*zoom,pos),true)
	state.cf=cam:_rawGet("CFrame")
end

function World:addPlayer(name,userId)
	self.nextId+=1
	name=name or "Player"..self.nextId
	assert(not self:getClient(name),"Duplicate player "..name)
	local s=self.server.services
	local player=Instance.new("Player",self.server.ctx)
	player.Name,player.DisplayName,player.UserId=name,name,userId or self.nextId
	for _,class in {"PlayerGui","PlayerScripts","Backpack","StarterGear"} do Instance.new(class,self.server.ctx).Parent=player end
	for _,key in {"CameraMode","CameraMaxZoomDistance","CameraMinZoomDistance"} do
		local value=s.StarterPlayer:_rawGet(key)
		if value~=nil then player[key]=value end
	end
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
	local function load()
		if self.midway and self.scheduler:canYield() then
			self.scheduler:wait(0)
			if not player.Parent then return end
		end
		self:_spawn(player)
		local char=player.Character
		if char and char.__destroyed then error("The Parent property of "..char.Name.." is locked, current parent: NULL, new parent Workspace",2) end
	end
	player:_rawSet("LoadCharacter",load)
	player:_rawSet("LoadCharacterAsync",load)
	player:_rawSet("GetJoinData",function() return {TeleportData=self.teleportData} end)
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
	client.player:_rawSet("GetJoinData",player.GetJoinData)
	-- Simulated players belong to no group.
	for _,p in {player,client.player} do
		p:_rawSet("IsInGroup",function() return false end)
		p:_rawSet("GetRankInGroup",function() return 0 end)
		p:_rawSet("GetRoleInGroup",function() return "Guest" end)
	end
	updateDefaultCamera(client)
	client.player.CharacterAdded:Connect(function() self.scheduler:defer(function() updateDefaultCamera(client) startLocal(client) end) end)
	client.game.Loaded:Fire()
	startLocal(client)
	if self.opts.autoStartScripts~=false then startWhenParented(client) end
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
local function mergeGaps(out,gaps)
	for id,gap in gaps or {} do
		if out[id] then out[id].count+=gap.count else out[id]=table.clone(gap) end
	end
end

function World:getSimGaps()
	local byId,rows={},{}
	mergeGaps(byId,self.departedGaps)
	mergeGaps(byId,self.server.ctx.simGaps)
	for _,client in self.clients do mergeGaps(byId,client.ctx.simGaps) end
	for _,row in byId do table.insert(rows,row) end
	table.sort(rows,function(a,b)
		if a.className==b.className then return a.member<b.member end
		return a.className<b.className
	end)
	return rows
end

function World:getHighlightStats()
	local stats={resident=0,enabled=0,maxPerView=0}
	local function count(vm)
		local resident,enabled=SceneAudits.countHighlights(vm)
		stats.enabled+=enabled
		stats.resident+=resident
		stats.maxPerView=math.max(stats.maxPerView,resident)
	end
	count(self.server)
	for _,client in self.clients do count(client) end
	return stats
end

function World:getParticleStats()
	local totals=self.server.particles:getStats()
	for _,client in self.clients do
		for key,value in client.particles:getStats() do totals[key]+=value end
	end
	-- A sum of independent per-view peaks can exceed the simultaneous peak.
	totals.peakParticles=self.peakParticles or 0
	return totals
end
function World:auditAnimation(rig,opts) return SceneAudits.auditAnimation(rig,self,opts) end
function World:auditMap(opts) return SceneAudits.auditMap(self.server.workspace,self.server.physics,opts) end
function World:auditVfx(opts)
	return SceneAudits.auditVfx(self,opts)
end
function World:auditGeometry(opts)
	return SceneAudits.auditGeometry(self,opts)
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
	for _,caller in client.calls do self.scheduler:resumeThread(caller) end
	table.clear(client.calls)
	self.server.services.Players.PlayerRemoving:Fire(player)
	if player.Character then player.CharacterRemoving:Fire(player.Character) player.Character:Destroy() end
	player:Destroy()
	-- The departed machine is gone: drop its connections so teardown runs none of its code.
	for _,obj in client.game:_rawDescendants() do
		for _,signals in {obj.__signals,obj.__propSignals,obj.__attrSignals} do
			for _,sig in signals do sig:Destroy() end
		end
	end
	client.game:Destroy()
	self.departedGaps=self.departedGaps or {}
	mergeGaps(self.departedGaps,client.ctx.simGaps)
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
	local self=setmetatable({opts=opts,clients={},nextId=0,unknownEnums={},logs={},errors={},assetLog={},datastoreLog={},assetFaults={},stores={},storeFaults={},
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
	assert(not opts.signalBehavior or opts.signalBehavior=="Immediate" or opts.signalBehavior=="Deferred","Invalid signalBehavior")
	self.scheduler=Scheduler.new({epoch=opts.epoch,onError=function(err,trace,label)
		local info=if type(label)=="table" then label else {}
		record(self,info.vm or self.server,info.script,"error",err,trace)
	end})
	if opts.breadcrumbPath then installBreadcrumbWriter(self) end
	self.replication=Replication.new(self)
	self.server=newVM(self,"server","server")
	self.particles=self.server.particles
	self.project=Loader.load(path,self.server.game,self.server.ctx,opts)
	self.projectName=self.project.projectName
	for _,metric in self.project.chunkMetrics do
		if metric.warning then record(self,self.server,self.project.byPath[metric.logicalPath],"warn",metric.warning) end
	end
	self.server.game.Loaded:Fire()
	if opts.autoStartScripts~=false then
		for _,obj in self.project.scripts do
			if runsHere(self.server,obj) then self:_runScript(self.server,obj) end
		end
		startWhenParented(self.server)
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
	local stick=client.services.UserInputService:_rbxsimMoveVector()
	local char=client.serverPlayer.Character
	if not char then return end
	local hum=char:FindFirstChildOfClass("Humanoid")
	-- Relinquish control when a script supplies its own direction.
	local expected=if client.__walking and client.__walkHum==hum then client.__walkDir else V.zero
	if hum and hum.MoveDirection~=expected then
		client.__walking,client.__walkDir=false,nil
		return
	end
	if stick.Magnitude<1e-4 then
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
	local move=right*stick.X-fwd*stick.Z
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

samplePeaks=function(world)
	local w=world.profiler.measured
	local h=world:getHighlightStats()
	w.peakResidentHighlights=math.max(w.peakResidentHighlights,h.resident)
	w.peakEnabledHighlights=math.max(w.peakEnabledHighlights,h.enabled)
	w.peakHighlightsPerView=math.max(w.peakHighlightsPerView,h.maxPerView)
	sampleParticlePeak(world)
end

-- Instances created since the last call by the busiest VM. Server and clients are separate machines
-- in Roblox, so their work never adds up into one frame.
local function heaviestFrame(world)
	local most=0
	local function count(vm)
		local ctx=vm.ctx
		local created=ctx.instancesCreated or 0
		most=math.max(most,created-(ctx.frameMark or 0))
		ctx.frameMark=created
	end
	count(world.server)
	for _,client in world.clients do count(client) end
	return most
end

local function sampleBetweenSteps(world)
	local p,w,mark=world.profiler,world.profiler.measured,world.measureMark
	local delta=p.instancesCreated-mark.created
	w.betweenFrameInstances+=delta
	w.maxFrameInstances=math.max(w.maxFrameInstances,heaviestFrame(world))
	w.maxFrameGetDescendants=math.max(w.maxFrameGetDescendants,p.getDescendants-mark.calls)
	mark.created,mark.calls=p.instancesCreated,p.getDescendants
	samplePeaks(world)
end

-- Did a local script move a jointed part? Asked while a client has no index: building one for a big
-- map takes a visible hitch, and most moved parts are effects without joints.
local function movedJoint(ctx)
	local moved=ctx.moved
	if not next(moved) then return false end
	ctx.moved={}
	for joint in ctx.joints do
		if joint.__destroyed then ctx.joints[joint]=nil continue end
		local props=joint.__props
		if moved[props.Part0] or moved[props.Part1] then return true end
		if joint.__className=="AnimationConstraint" then
			local a,b=Physics.jointEndpoints(joint)
			if moved[a] or moved[b] or moved[props.Attachment0] or moved[props.Attachment1] then return true end
		end
	end
	return false
end

local function solveClientJoints(client,advanceTracks)
	local ctx=client.ctx
	if not (ctx._animDirty or movedJoint(ctx) or (advanceTracks and ctx.activeAnimTracks and #ctx.activeAnimTracks>0)) then return end
	table.clear(ctx.moved)
	client.physics:_solveJoints(client.physics:_jointIndex(client.workspace))
	ctx._animDirty=false
end

-- ProximityPrompt: which prompts a player sees, and holding their key or button.
local PROMPT_SERVICE_EVENT={Triggered="PromptTriggered",TriggerEnded="PromptTriggerEnded"}
local function firePrompt(client,prompt,event)
	local name=PROMPT_SERVICE_EVENT[event] or event
	local function fire(vm,target,player)
		if not target or target.__destroyed then return end
		target[event]:Fire(player)
		vm.game:GetService("ProximityPromptService")[name]:Fire(target,player)
	end
	fire(client.world.server,client.clientToServer[prompt],client.serverPlayer)
	fire(client,prompt,client.player)
end
local function promptPosition(prompt)
	local parent=rawget(prompt,"__parent")
	if not parent then return nil end
	if parent:IsA("BasePart") then return parent.__props.Position end
	if parent:IsA("Attachment") then return parent.WorldPosition end
	return parent:IsA("Model") and parent.PrimaryPart and parent.PrimaryPart.Position or nil
end
-- Where an enabled prompt is, if the player's character is close enough to use it.
local function promptInReach(vm,prompt,here)
	-- Runs for every prompt in the game, every frame: read raw and leave the ancestor walk for last.
	local props=prompt.__props
	local at=props.Enabled and promptPosition(prompt)
	if not at then return nil end
	local gap=vector.create(at.X-here.X,at.Y-here.Y,at.Z-here.Z)
	if math.sqrt(gap.x*gap.x+gap.y*gap.y+gap.z*gap.z)<=props.MaxActivationDistance and within(prompt,vm.workspace) then return at end
	return nil
end
local function promptInSight(client,prompt,at,here)
	if not prompt.RequiresLineOfSight then return true end
	local parent,camera=prompt.Parent,client.workspace.CurrentCamera
	local params=D.RaycastParams.new()
	params.FilterDescendantsInstances={client.player.Character,if parent:IsA("Attachment") then parent.Parent else parent}
	local function clear(from) return client.physics:raycast(client.workspace,from,at-from,params)==nil end
	-- Roblox looks from the camera. Nobody turns the simulated one, so a clear view from the character counts too.
	return clear(here+V.new(0,1.5,0)) or (camera~=nil and clear(camera.CFrame.Position))
end
-- The part a player uses prompts from, or nil while they can use none.
local function promptUser(vm,player)
	local char=player.Character
	local root=char and char:FindFirstChild("HumanoidRootPart")
	return if vm.game:GetService("ProximityPromptService").Enabled~=false then root else nil
end
-- keyProperty: the input the prompts share or compete for, KeyboardKeyCode or GamepadKeyCode.
local function promptsShown(client,keyProperty)
	local ctx,out,near=client.ctx,{},{}
	local root=next(ctx.prompts) and promptUser(client,client.player)
	if not root then return out end
	local here,camera=root.Position,client.workspace.CurrentCamera
	local view=if camera then camera.CFrame else root.CFrame
	for prompt in ctx.prompts do
		if prompt.__destroyed then ctx.prompts[prompt]=nil continue end
		local at=promptInReach(client,prompt,here)
		if at then
			local offset=at-view.Position
			table.insert(near,{prompt=prompt,at=at,facing=offset:Dot(view.LookVector)/math.max(offset.Magnitude,1e-6)})
		end
	end
	-- Of prompts that compete, Roblox shows the one the camera points at.
	table.sort(near,function(a,b)
		if a.facing==b.facing then return a.prompt.__simId<b.prompt.__simId end
		return a.facing>b.facing
	end)
	local X=E.ProximityPromptExclusivity
	local limit,usedKeys,competing,global=client.game:GetService("ProximityPromptService").MaxPromptsVisible,{},false,false
	for _,entry in near do
		if #out>=limit then break end
		local prompt=entry.prompt
		local how,key=prompt.Exclusivity,tostring(prompt[keyProperty])
		if how~=X.AlwaysShow and (global or usedKeys[key] or (how==X.OneGlobally and competing)) then continue end
		if not promptInSight(client,prompt,entry.at,here) then continue end
		if how~=X.AlwaysShow then usedKeys[key],competing,global=true,true,how==X.OneGlobally end
		table.insert(out,prompt)
	end
	return out
end
-- The player can use the prompt now. The server checks too: it may have moved or replaced the player's
-- root, moved or disabled the prompt, or turned all prompts off, since this client last heard. A client owns its character in Roblox, so
-- where a local script put it counts for the server, until the server moves it again.
local function promptUsable(client,prompt)
	local root=promptUser(client,client.player)
	if not root or prompt.__destroyed then return false end
	local here,original=root.Position,client.clientToServer[prompt]
	local at=promptInReach(client,prompt,here)
	if not at then return false end
	if original then
		local serverRoot=promptUser(client.world.server,client.serverPlayer)
		-- Another root or character: the server respawned the player, or replaced either.
		if not serverRoot or serverRoot~=client.clientToServer[root] or client.serverPlayer.Character~=client.clientToServer[client.player.Character] then return false end
		local there=if rawget(root,"__movedAfter")==(rawget(serverRoot,"__moves") or 0) then here else serverRoot.Position
		if not promptInReach(client.world.server,original,there) then return false end
	end
	return promptInSight(client,prompt,at,here)
end
-- Ends the holds of one key, or of one prompt on it.
local function releasePrompts(client,index,only)
	local holds=client.ctx.promptHolds[index]
	if not only then client.ctx.promptHolds[index]=nil end
	for _,held in table.clone(holds or {}) do
		if only and held.prompt~=only then continue end
		table.remove(holds,table.find(holds,held))
		if held.timed then firePrompt(client,held.prompt,"PromptButtonHoldEnded") end
		if held.triggered then firePrompt(client,held.prompt,"TriggerEnded") end
	end
	-- A key stays with its prompts until release; InputHoldBegin has no key.
	if index==only and client.ctx.promptHolds[index]==holds then client.ctx.promptHolds[index]=nil end
end
local function holdPrompts(client,index,prompts)
	releasePrompts(client,index)
	local holds={}
	client.ctx.promptHolds[index]=holds
	for _,prompt in prompts do
		-- The key stays with a prompt the server already refuses, but no hold begins.
		if not promptUsable(client,prompt) then continue end
		local held={prompt=prompt,char=client.player.Character,timed=prompt.HoldDuration>0,triggered=false}
		table.insert(holds,held)
		local function trigger()
			if client.removed or client.ctx.promptHolds[index]~=holds or not table.find(holds,held) then return end
			if client.player.Character~=held.char or not promptUsable(client,prompt) then return end
			held.triggered=true
			firePrompt(client,prompt,"Triggered")
		end
		if held.timed then
			firePrompt(client,prompt,"PromptButtonHoldBegan")
			client.world.scheduler:delay(prompt.HoldDuration,trigger)
		else trigger() end
	end
end
function promptInput(client,prompt,down)
	if not down then return releasePrompts(client,prompt) end
	if promptUsable(client,prompt) then holdPrompts(client,prompt,{prompt}) end
end
local function stepPrompts(client)
	local ctx=client.ctx
	if not next(ctx.prompts) and #ctx.promptsShown==0 and not next(ctx.promptHolds) then return end
	local mode=ctx.inputMode
	local before,now=ctx.promptsShown,promptsShown(client,if mode=="gamepad" then "GamepadKeyCode" else "KeyboardKeyCode")
	ctx.promptsShown=now
	local input=E.ProximityPromptInputType[if mode=="gamepad" then "Gamepad" elseif mode=="touch" then "Touch" else "Keyboard"]
	local service=client.game:GetService("ProximityPromptService")
	for index,holds in table.clone(ctx.promptHolds) do
		for _,held in table.clone(holds) do
			-- A listener may have ended this hold already, or begun a new one in its place.
			if ctx.promptHolds[index]~=holds or not table.find(holds,held) then continue end
			local prompt=held.prompt
			-- The prompt may have been pressed before it was ever shown. A new character does not go on holding.
			local hidden=table.find(before,prompt) and not table.find(now,prompt)
			if hidden or client.player.Character~=held.char or not promptUsable(client,prompt) then releasePrompts(client,index,prompt) end
		end
	end
	for _,prompt in before do
		if table.find(now,prompt) then continue end
		if prompt.__destroyed then continue end
		prompt.PromptHidden:Fire()
		service.PromptHidden:Fire(prompt)
	end
	for _,prompt in now do
		if table.find(before,prompt) then continue end
		prompt.PromptShown:Fire(input)
		service.PromptShown:Fire(prompt,input)
	end
end
-- A press reaches the prompts in reach right now, so a scenario may move the character and press at once.
-- True when a prompt took the key.
local function promptKey(client,index,keyProperty,key,down)
	if not down then
		local held=client.ctx.promptHolds[index]~=nil
		releasePrompts(client,index)
		return held
	end
	if client.ctx.focus then return false end
	local prompts={}
	for _,prompt in promptsShown(client,keyProperty) do
		if prompt[keyProperty]==key then table.insert(prompts,prompt) end
	end
	if #prompts>0 then holdPrompts(client,index,prompts) end
	return #prompts>0
end

function World:step(dt)
	assert(not self.destroyed,"Simulation destroyed")
	dt=dt or 1/60
	assert(dt>=0,"Negative timestep")
	local start,p=os.clock(),self.profiler
	-- Startup scripts run between zero-duration steps. Include their calls
	-- in the next boot frame without charging them to measured gameplay.
	local calls=if self.booted then p.getDescendants else self.bootCalls or 0
	local rays=p.raycasts
	if self.measuring then sampleBetweenSteps(self) else heaviestFrame(self) end
	for _,client in self.clients do stepDefaultWalk(client,dt) end
	local run=self.server.services.RunService
	local phases,t=p.phases,os.clock()
	phases.clientMs+=(t-start)*1000
	local function finish(key)
		local now=os.clock()
		phases[key]+=(now-t)*1000
		t=now
	end
	self.replication:beginStep()
	run.PreAnimation:Fire(dt)
	Instance.stepAnimations(self.server.ctx,dt)
	for _,client in self.clients do
		client.services.RunService.PreAnimation:Fire(dt)
		Instance.stepAnimations(client.ctx,dt)
	end
	run.PreSimulation:Fire(dt)
	run.Stepped:Fire(self.scheduler.now,dt)
	for _,client in self.clients do
		client.services.RunService.PreSimulation:Fire(dt)
		client.services.RunService.Stepped:Fire(self.scheduler.now,dt)
	end
	finish("schedulerMs")
	stepWalkers(self,self.server,dt)
	for _,client in self.clients do stepWalkers(self,client,dt) end
	self.physics:step(self.server.workspace,dt)
	stepTouches(self,self.server,dt)
	finish("physicsMs")
	self.scheduler:step(dt)
	run.PostSimulation:Fire(dt)
	run.Heartbeat:Fire(dt)
	self.server.tweens:step(dt)
	self.scheduler:flushDeferred()
	self.midway=true
	Instance.stepDeaths(self.server.ctx)
	self.scheduler:flushDeferred()
	self.midway=false
	finish("schedulerMs")
	self.replication:flush()
	for _,client in self.clients do solveClientJoints(client,true) end
	for _,client in self.clients do stepPrompts(client) end
	local now=self.scheduler.now
	self.server.particles:step(self.server.workspace,dt,now)
	for _,client in self.clients do client.particles:step(client.workspace,dt,now) end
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
		for _,entry in callbacks do client.ctx.scheduler:spawn(entry.fn,dt) end
		stepTouches(self,client,dt)
		cr.PostSimulation:Fire(dt)
		cr.Heartbeat:Fire(dt)
		client.tweening=true
		client.tweens:step(dt)
		client.tweening=nil
	end
	finish("clientMs")
	self.scheduler:flushDeferred()
	for _,client in self:getClients() do Instance.stepDeaths(client.ctx) end
	self.scheduler:flushDeferred()
	for _,client in self.clients do solveClientJoints(client,false) end
	finish("schedulerMs")
	p.maxFrameGetDescendants=math.max(p.maxFrameGetDescendants,p.getDescendants-calls)
	if not self.booted then self.bootCalls=p.getDescendants end
	p.maxFrameRaycasts=math.max(p.maxFrameRaycasts,p.raycasts-rays)
	local frameInstances=heaviestFrame(self)
	p.maxFrameInstances=math.max(p.maxFrameInstances,frameInstances)
	if self.measuring then
		local w=p.measured
		w.maxFrameInstances=math.max(w.maxFrameInstances,frameInstances)
		w.maxFrameGetDescendants=math.max(w.maxFrameGetDescendants,p.getDescendants-calls)
		self.measureMark.created,self.measureMark.calls=p.instancesCreated,p.getDescendants
		samplePeaks(self)
	end
	if dt>0 or not self.booted then
		local elapsed=(os.clock()-start)*1000
		table.insert(if dt>0 then p.stepSamplesMs else p.bootStepSamplesMs,elapsed)
		if self.measuring and dt>0 then
			table.insert(p.measured.stepSamplesMs,elapsed)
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

local function isGamepadType(kind)
	return tostring(kind):match("Gamepad%d+$")~=nil
end
local function gamepadType(n) return E.UserInputType["Gamepad"..n] end
local function padNumber(n)
	n=if n==nil then 1 else tonumber(n)
	assert(n and n%1==0 and n>=1 and n<=8,"Gamepad number must be 1-8")
	return n
end

-- opts.obj reuses one InputObject across Begin/Change/End (real Roblox keeps the same reference
-- per touch contact and per held key); opts.skipActions means the engine GUI navigation sank it.
local function dispatch(client,kind,key,state,processed,opts)
	opts=opts or {}
	local ctx=client.ctx
	local input=client.services.UserInputService
	if kind~=ctx.lastInputType then
		ctx.lastInputType=kind
		input.LastInputTypeChanged:Fire(kind)
	end
	-- Equal native EnumItems may have distinct userdata identities.
	local index
	if kind==E.UserInputType.Keyboard or kind==E.UserInputType.Gamepad1 then index=tostring(key)
	elseif isGamepadType(kind) then index=tostring(kind)..":"..tostring(key)
	else index=tostring(kind) end
	-- Releasing a key or button ends the InputObject its press began, so input.Changed listeners hear it.
	local obj=opts.obj or (if state==E.UserInputState.End then ctx.keys[index] else nil)
	local position=opts.position or (if opts.obj then obj.Position else V.new(ctx.mouse.X,ctx.mouse.Y,0))
	if obj then
		obj.UserInputState,obj.Position,obj.Delta=state,position,opts.delta or V.zero
	else
		obj=Services.inputObject(ctx,kind,key,state,position,opts.delta or V.zero)
	end
	local event
	if state==E.UserInputState.Begin then event="InputBegan" ctx.keys[index]=obj
	elseif state==E.UserInputState.End then event="InputEnded" if ctx.keys[index]==obj or not opts.obj then ctx.keys[index]=nil end
	else event="InputChanged" end
	-- A prompt in reach takes its key from ContextActionService; UserInputService still hears it, as processed.
	-- The prompt keeps the key until its release, even when it is gone by then.
	local prompted=ctx.promptHolds[index]~=nil
	if state~=E.UserInputState.Change and not opts.skipActions and (prompted or next(ctx.prompts)) then
		local down=state==E.UserInputState.Begin
		if kind==E.UserInputType.Keyboard then prompted=promptKey(client,index,"KeyboardKeyCode",key,down)
		elseif isGamepadType(kind) then prompted=promptKey(client,index,"GamepadKeyCode",key,down) end
	end
	if prompted then processed=true
	elseif not opts.skipActions then
		local actions={}
		for _,binding in ctx.actions do
			if table.find(binding.inputTypes,key) or table.find(binding.inputTypes,kind) then table.insert(actions,binding) end
		end
		-- Highest priority first, then the most recent binding.
		table.sort(actions,function(a,b)
			if a.priorityLevel==b.priorityLevel then return a.order>b.order end
			return a.priorityLevel>b.priorityLevel
		end)
		for _,action in actions do
			-- Only an explicit Pass lets the input through; returning nothing sinks it.
			local sink=true
			ctx.scheduler:spawn(ctx.scheduler:_thread(function()
				sink=action.fn(action.name,state,obj)~=E.ContextActionResult.Pass
			end,{vm=client,script=client.sources[debug.info(action.fn,"s")]}))
			if sink then processed=true break end
		end
	end
	input[event]:Fire(obj,processed or false)
	if state==E.UserInputState.Begin and not processed and not ctx.focus and client.player.Character
		and ((kind==E.UserInputType.Keyboard and key==E.KeyCode.Space) or (isGamepadType(kind) and key==E.KeyCode.ButtonA)) then
		input.JumpRequest:Fire()
	end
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
local GAMEPAD_ALIASES={
	a="ButtonA",b="ButtonB",x="ButtonX",y="ButtonY",
	cross="ButtonA",circle="ButtonB",square="ButtonX",triangle="ButtonY",
	lb="ButtonL1",rb="ButtonR1",lt="ButtonL2",rt="ButtonR2",l1="ButtonL1",r1="ButtonR1",l2="ButtonL2",r2="ButtonR2",
	l3="ButtonL3",r3="ButtonR3",ls="ButtonL3",rs="ButtonR3",zl="ButtonL2",zr="ButtonR2",
	start="ButtonStart",options="ButtonStart",menu="ButtonStart",plus="ButtonStart",
	select="ButtonSelect",back="ButtonSelect",view="ButtonSelect",touchpad="ButtonSelect",minus="ButtonSelect",
	up="DPadUp",down="DPadDown",left="DPadLeft",right="DPadRight",
	dpadup="DPadUp",dpaddown="DPadDown",dpadleft="DPadLeft",dpadright="DPadRight",
}
local function safeKeyEnum(name)
	local ok,val=pcall(function() return r.Enum.KeyCode[name] end)
	return if ok and val~=nil then D.fromRoblox(val) else nil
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
local function gamepadKeyCode(name)
	if type(name)~="string" then return name end
	local alias=GAMEPAD_ALIASES[string.lower(name)]
	if alias then return E.KeyCode[alias] end
	return keyCode(name)
end
function Client:keyDown(key) return dispatch(self,E.UserInputType.Keyboard,keyCode(key),E.UserInputState.Begin) end
function Client:keyUp(key) return dispatch(self,E.UserInputType.Keyboard,keyCode(key),E.UserInputState.End) end
function Client:pressKey(key,hold)
	local down=self:keyDown(key)
	if hold and hold>0 then self.scheduler:delay(hold,function()
		if not self.removed and self.ctx.keys[tostring(down.KeyCode)]==down then self:keyUp(key) end
	end)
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

local function useTool(client)
	local character=client.player.Character
	local tool=character and character:FindFirstChildOfClass("Tool")
	if not tool or tool.ManualActivationOnly then return end
	tool:Activate()
	tool:Deactivate()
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
	useTool(self)
	return clickWorld(self,x,y)
end
local function center(client,obj)
	local rec=client.layout:getRecord(obj,client.playerGui,client.viewport,client.guiInset)
	if not rec or not rec.effectiveVisible or rec.absSize.X<=0 or rec.absSize.Y<=0 then return end
	local pos=client.layout:drawnCenter(rec)
	if pos.X<0 or pos.Y<0 or pos.X>=client.viewport.X or pos.Y>=client.viewport.Y then return end
	local hit=client.layout:hitTest(client.playerGui,pos.X,pos.Y,client.viewport,client.guiInset)
	if hit==obj or (hit and obj:IsDescendantOf(hit)) then return pos end
end
local function isInternalGui(obj)
	local sg=obj:FindFirstAncestorOfClass("ScreenGui")
	return rawget(obj,"__rbxsimInternal")==true or (sg~=nil and rawget(sg,"__rbxsimInternal")==true)
end
local selectable=Services.isGuiSelectable
local function guiVisible(client,obj)
	if not obj or obj.__destroyed or not obj:IsDescendantOf(client.playerGui) then return false end
	local rec=client.layout:getRecord(obj,client.playerGui,client.viewport,client.guiInset)
	return rec~=nil and rec.effectiveVisible and rec.absSize.X>0 and rec.absSize.Y>0
end
local function visibleButtons(client)
	local out={}
	for _,obj in client.playerGui:_rawDescendants() do
		if obj:IsA("GuiButton") and selectable(obj) and not isInternalGui(obj) then
			local rec=client.layout:getRecord(obj,client.playerGui,client.viewport,client.guiInset)
			if rec and rec.effectiveVisible and rec.absSize.X>0 and rec.absSize.Y>0 then
				local p=client.layout:drawnCenter(rec)
				if p.X>=0 and p.Y>=0 and p.X<client.viewport.X and p.Y<client.viewport.Y then
					local hit=client.layout:hitTest(client.playerGui,p.X,p.Y,client.viewport,client.guiInset)
					if hit==obj or (hit and obj:IsDescendantOf(hit)) then table.insert(out,obj) end
				end
			end
		end
	end
	return out
end
local NAV_DIRS={DPadLeft="Left",DPadRight="Right",DPadUp="Up",DPadDown="Down"}
-- Nearest SelectionGroup ancestor that stops selection from leaving it in `dir`.
local function stopGroup(cur,dir)
	local node=cur
	while node and node:IsA("GuiObject") do
		if node:_rawGet("SelectionGroup")==true and node:_rawGet("SelectionBehavior"..dir)==E.SelectionBehavior.Stop then return node end
		node=node.Parent
	end
end
-- Engine D-pad navigation: explicit NextSelection* first, then visible selectable buttons in order.
local function navigate(client,dir,cur)
	if cur then
		local explicit=cur:_rawGet("NextSelection"..dir)
		if explicit and selectable(explicit) and guiVisible(client,explicit) then return explicit,true end
	end
	local btns=visibleButtons(client)
	local wrap=true
	local group=cur and stopGroup(cur,dir)
	if group then
		local inside={}
		for _,b in btns do if b==group or b:IsDescendantOf(group) then table.insert(inside,b) end end
		btns,wrap=inside,false
	end
	if #btns==0 then return nil,false end
	local idx=table.find(btns,cur) or 0
	if dir=="Right" or dir=="Down" then
		idx=if idx>=#btns then (if wrap then 1 else #btns) else idx+1
	else
		idx=if idx<=1 then (if wrap or idx==0 then #btns else 1) else idx-1
	end
	return btns[idx],true
end
local function setSelected(guiSvc,cur,nxt)
	if cur==nxt then return end
	if cur then cur.SelectionLost:Fire() end
	guiSvc:_rawSet("SelectedObject",nxt,false)
	if nxt then nxt.SelectionGained:Fire() end
end

local function syncTouchGui(client)
	local tg=rawget(client,"touchGui")
	if tg and not tg.__destroyed then tg.Enabled=client.services.GuiService.TouchControlsEnabled==true end
end
-- Simulated core TouchGui (thumbstick + jump), created client-side like Roblox's PlayerModule does.
local function ensureTouchGui(client)
	local pg=client.playerGui
	if not pg then return nil end
	local existing=rawget(client,"touchGui")
	if existing and not existing.__destroyed and existing.Parent==pg then return existing end
	local ctx=client.ctx
	local function make(class,name,props)
		local o=Instance.new(class,ctx)
		o.Name=name
		for k,v in props do o[k]=v end
		rawset(o,"__rbxsimInternal",true)
		return o
	end
	local sg=make("ScreenGui","TouchGui",{ResetOnSpawn=false,Enabled=client.services.GuiService.TouchControlsEnabled==true})
	local frame=make("Frame","TouchControlFrame",{Size=r.UDim2.fromScale(1,1),BackgroundTransparency=1})
	frame.Parent=sg
	make("Frame","DynamicThumbstickFrame",{Size=r.UDim2.fromOffset(130,130),Position=r.UDim2.new(0,20,1,-150),
		BackgroundTransparency=0.8,Active=false}).Parent=frame
	local jump=make("ImageButton","JumpButton",{Size=r.UDim2.fromOffset(70,70),Position=r.UDim2.new(1,-95,1,-90),
		BackgroundTransparency=0.8,Image="rbxasset://textures/ui/Input/TouchControlsSheetV2.png"})
	jump.Parent=frame
	jump.InputBegan:Connect(function(input)
		if input.UserInputType==E.UserInputType.Touch and client.player.Character then
			client.services.UserInputService.JumpRequest:Fire()
		end
	end)
	client.touchGui=sg
	if not rawget(client,"touchGuiSync") then
		client.touchGuiSync=client.services.GuiService:GetPropertyChangedSignal("TouchControlsEnabled"):Connect(function()
			syncTouchGui(client)
		end)
	end
	sg.Parent=pg
	return sg
end

function Client:connectGamepad(padNum)
	local n=padNumber(padNum)
	local ctx=self.ctx
	if ctx.connectedPads[n] then return false end
	ctx.connectedPads[n]=true
	Services.padState(ctx,n)
	local input=self.services.UserInputService
	input.GamepadEnabled=true
	input.GamepadConnected:Fire(gamepadType(n))
	return true
end
local function releaseGamepad(client,n)
	local st=client.ctx.padState[n]
	if not st then return end
	for name,held in table.clone(st.buttons) do
		st.buttons[name]=nil
		if st.triggers[name] then st.triggers[name]=0 end
		dispatch(client,gamepadType(n),held.KeyCode,E.UserInputState.End,false,{obj=held,position=V.zero})
	end
end

function Client:disconnectGamepad(padNum)
	local n=padNumber(padNum)
	local ctx=self.ctx
	if not ctx.connectedPads[n] then return false end
	releaseGamepad(self,n)
	ctx.connectedPads[n]=nil
	ctx.padState[n]=nil
	ctx.hapticMotors[n]=nil
	local input=self.services.UserInputService
	input.GamepadEnabled=next(ctx.connectedPads)~=nil
	input.GamepadDisconnected:Fire(gamepadType(n))
	return true
end
local CONTROLLER_PROFILES={xbox=true,ps5=true,ps4=true,switch=true,generic=true}
function Client:setControllerProfile(profile)
	profile=string.lower(tostring(profile or "xbox"))
	assert(CONTROLLER_PROFILES[profile],"Invalid controller profile: "..profile.." (expected xbox|ps5|ps4|switch|generic)")
	local ctx=self.ctx
	if ctx.controllerProfile==profile then self.controllerProfile=profile return profile end
	local pads=Services.connectedPads(ctx)
	for _,n in pads do self:disconnectGamepad(n) end
	ctx.controllerProfile,self.controllerProfile=profile,profile
	for _,n in pads do self:connectGamepad(n) end
	return profile
end
function Client:setConsole(enabled)
	assert(enabled==nil or type(enabled)=="boolean","setConsole expects a boolean or nil")
	self.ctx.isConsole=enabled
	return enabled
end

function Client:setInputMode(mode)
	mode=string.lower(tostring(mode or "desktop"))
	local ctx=self.ctx
	local input=self.services.UserInputService
	local guiSvc=self.services.GuiService
	if ctx.inputMode==mode then return mode end
	local disconnect=ctx.inputMode=="gamepad"
	ctx.inputMode,self.inputMode=mode,mode
	if disconnect then
		for _,n in Services.connectedPads(ctx) do self:disconnectGamepad(n) end
	end
	if mode=="touch" then
		input.TouchEnabled,input.KeyboardEnabled,input.MouseEnabled,input.GamepadEnabled=true,false,false,false
		input.PreferredInput=E.PreferredInput.Touch
		guiSvc.TouchControlsEnabled=true
		ensureTouchGui(self)
		syncTouchGui(self)
		ctx.lastInputType=E.UserInputType.Touch
		input.LastInputTypeChanged:Fire(E.UserInputType.Touch)
	elseif mode=="gamepad" then
		input.TouchEnabled,input.KeyboardEnabled,input.MouseEnabled=false,false,false
		input.PreferredInput=E.PreferredInput.Gamepad
		guiSvc.TouchControlsEnabled=false
		ctx.lastInputType=E.UserInputType.Gamepad1
		self:connectGamepad(1)
		input.GamepadEnabled=true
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

-- Touch contacts: one InputObject per finger, mutated in place from Begin to End.
local function touchBegin(self,x,y)
	local input=self.services.UserInputService
	self.ctx.mouse=V2.new(x,y)
	local gui=self.layout:hitTest(self.playerGui,x,y,self.viewport,self.guiInset)
	local obj=dispatch(self,E.UserInputType.Touch,E.KeyCode.Unknown,E.UserInputState.Begin,gui~=nil,{position=V.new(x,y,0)})
	input.TouchStarted:Fire(obj,gui~=nil)
	if gui then gui.InputBegan:Fire(obj) end
	return obj,gui
end
local function touchMove(self,obj,gui,x,y)
	local input=self.services.UserInputService
	local pos=V.new(x,y,0)
	self.ctx.mouse=V2.new(x,y)
	dispatch(self,E.UserInputType.Touch,E.KeyCode.Unknown,E.UserInputState.Change,gui~=nil,{obj=obj,position=pos,delta=pos-obj.Position})
	input.TouchMoved:Fire(obj,gui~=nil)
	if gui then gui.InputChanged:Fire(obj) end
end
local function touchEnd(self,obj,gui,x,y)
	local input=self.services.UserInputService
	local pos=V.new(x,y,0)
	dispatch(self,E.UserInputType.Touch,E.KeyCode.Unknown,E.UserInputState.End,gui~=nil,{obj=obj,position=pos,delta=pos-obj.Position})
	input.TouchEnded:Fire(obj,gui~=nil)
	if gui then gui.InputEnded:Fire(obj) end
end
function Client:tapScreen(x,y)
	local ctx=self.ctx
	local input=self.services.UserInputService
	local obj,gui=touchBegin(self,x,y)
	if gui then gui.TouchTap:Fire({V2.new(x,y)}) end
	input.TouchTap:Fire({V2.new(x,y)},gui~=nil)
	touchEnd(self,obj,gui,x,y)
	if gui then
		if gui:IsA("GuiButton") then
			gui.MouseButton1Click:Fire()
			gui.Activated:Fire(obj,1)
		elseif gui:IsA("TextBox") then ctx.focus=gui gui.Focused:Fire() end
		return gui
	end
	useTool(self)
	local detector=clickWorld(self,x,y)
	input.TouchTapInWorld:Fire(V2.new(x,y),false)
	return detector
end
local function gestureTiming(duration,steps,defaultDuration)
	duration=math.max(0,tonumber(duration) or defaultDuration)
	steps=math.max(1,math.floor(tonumber(steps) or 8))
	return duration,steps,duration/steps
end
function Client:touchDrag(x1,y1,x2,y2,duration,steps)
	local input=self.services.UserInputService
	local _,count,dt=gestureTiming(duration,steps,0.25)
	local obj,gui=touchBegin(self,x1,y1)
	local start=V2.new(x1,y1)
	input.TouchPan:Fire({start},V2.zero,V2.zero,E.UserInputState.Begin,gui~=nil)
	for i=1,count do
		if dt>0 then self.world:advance(dt) end
		if self.removed then return obj end
		local a=i/count
		local x,y=x1+(x2-x1)*a,y1+(y2-y1)*a
		touchMove(self,obj,gui,x,y)
		input.TouchPan:Fire({V2.new(x,y)},V2.new(x,y)-start,if dt>0 then (V2.new(x2,y2)-start)/(dt*count) else V2.zero,E.UserInputState.Change,gui~=nil)
	end
	touchEnd(self,obj,gui,x2,y2)
	input.TouchPan:Fire({V2.new(x2,y2)},V2.new(x2,y2)-start,V2.zero,E.UserInputState.End,gui~=nil)
	return obj
end
function Client:touchPinch(cx,cy,span1,span2,duration,steps)
	local input=self.services.UserInputService
	local _,count,dt=gestureTiming(duration,steps,0.3)
	span1,span2=math.max(1,tonumber(span1) or 100),math.max(1,tonumber(span2) or 200)
	local function points(span) return cx-span/2,cy,cx+span/2,cy end
	local ax,ay,bx,by=points(span1)
	local a,guiA=touchBegin(self,ax,ay)
	local b,guiB=touchBegin(self,bx,by)
	local processed=guiA~=nil or guiB~=nil
	input.TouchPinch:Fire({V2.new(ax,ay),V2.new(bx,by)},1,0,E.UserInputState.Begin,processed)
	for i=1,count do
		if dt>0 then self.world:advance(dt) end
		if self.removed then return a,b end
		local span=span1+(span2-span1)*(i/count)
		ax,ay,bx,by=points(span)
		touchMove(self,a,guiA,ax,ay)
		touchMove(self,b,guiB,bx,by)
		input.TouchPinch:Fire({V2.new(ax,ay),V2.new(bx,by)},span/span1,if dt>0 then (span2-span1)/span1/(dt*count) else 0,E.UserInputState.Change,processed)
	end
	touchEnd(self,a,guiA,ax,ay)
	touchEnd(self,b,guiB,bx,by)
	input.TouchPinch:Fire({V2.new(ax,ay),V2.new(bx,by)},span2/span1,0,E.UserInputState.End,processed)
	return a,b
end
function Client:touchHold(x,y,duration)
	local input=self.services.UserInputService
	duration=math.max(0,tonumber(duration) or 1)
	local obj,gui=touchBegin(self,x,y)
	local isButton=gui~=nil and gui:IsA("GuiButton")
	if isButton then gui.MouseButton1Down:Fire(x,y) end
	if duration>0 then self.world:advance(duration) end
	if self.removed then return obj end
	local positions={V2.new(x,y)}
	input.TouchLongPress:Fire(positions,E.UserInputState.Begin,gui~=nil)
	if gui then gui.TouchLongPress:Fire(positions,E.UserInputState.Begin) end
	touchEnd(self,obj,gui,x,y)
	input.TouchLongPress:Fire(positions,E.UserInputState.End,gui~=nil)
	if isButton then
		gui.MouseButton1Up:Fire(x,y)
		gui.MouseButton1Click:Fire()
		gui.Activated:Fire(obj,1)
	end
	return obj
end
function Client:setTouchMoveVector(x,z)
	self.ctx.touchMoveVector=V.new(tonumber(x) or 0,0,tonumber(z) or 0)
	return self.ctx.touchMoveVector
end

local STICKS={l="Thumbstick1",left="Thumbstick1",thumbstick1="Thumbstick1",r="Thumbstick2",right="Thumbstick2",thumbstick2="Thumbstick2"}
local TRIGGERS={l2="ButtonL2",lt="ButtonL2",zl="ButtonL2",buttonl2="ButtonL2",r2="ButtonR2",rt="ButtonR2",zr="ButtonR2",buttonr2="ButtonR2"}
function Client:setGamepadStick(stickName,x,y,padNum)
	local stick=STICKS[string.lower(tostring(stickName))]
	assert(stick,"Invalid stick: "..tostring(stickName).." (expected Thumbstick1|Thumbstick2|L|R)")
	local n=padNumber(padNum)
	x,y=math.clamp(tonumber(x) or 0,-1,1),math.clamp(tonumber(y) or 0,-1,1)
	if not self.ctx.connectedPads[n] then return nil end
	local st=Services.padState(self.ctx,n)
	local old=st.sticks[stick]
	st.sticks[stick]=V2.new(x,y)
	return dispatch(self,gamepadType(n),E.KeyCode[stick],E.UserInputState.Change,false,
		{position=V.new(x,y,0),delta=V.new(x-old.X,y-old.Y,0)})
end
function Client:setGamepadTrigger(triggerName,z,padNum)
	local key=TRIGGERS[string.lower(tostring(triggerName))]
	assert(key,"Invalid trigger: "..tostring(triggerName).." (expected ButtonL2|ButtonR2|L2|R2)")
	local n=padNumber(padNum)
	z=math.clamp(tonumber(z) or 0,0,1)
	if not self.ctx.connectedPads[n] then return nil end
	local st=Services.padState(self.ctx,n)
	local old=st.triggers[key]
	st.triggers[key]=z
	local kind,kc,pos=gamepadType(n),E.KeyCode[key],V.new(0,0,z)
	-- The press comes first, so a prompt that takes the key takes this change too.
	if old<0.5 and z>=0.5 then st.buttons[key]=dispatch(self,kind,kc,E.UserInputState.Begin,false,{position=pos}) end
	local changed=dispatch(self,kind,kc,E.UserInputState.Change,false,{position=pos,delta=V.new(0,0,z-old)})
	if old>=0.5 and z<0.5 then
		local held=st.buttons[key]
		st.buttons[key]=nil
		dispatch(self,kind,kc,E.UserInputState.End,false,{obj=held,position=pos})
	end
	return changed
end
function Client:pressGamepad(buttonName,hold,padNum)
	local n=padNumber(padNum)
	local kc=gamepadKeyCode(buttonName)
	local kind=gamepadType(n)
	if not self.ctx.connectedPads[n] then return nil end
	local st=Services.padState(self.ctx,n)
	local guiSvc=self.services.GuiService
	local cur=guiSvc.SelectedObject
	-- Only the navigation gamepad drives engine GUI selection, and only when selection is active or auto-select is on.
	local nav=self.services.UserInputService:GetNavigationGamepads()[1]==kind and guiSvc.GuiNavigationEnabled==true and (cur~=nil or guiSvc.AutoSelectGuiEnabled==true)
	local sink,activate=false,nil
	if nav then
		local dir=NAV_DIRS[kc.Name]
		if dir then
			local nxt,handled=navigate(self,dir,cur)
			if handled then
				-- With nothing selected yet the game still sees the press (auto-select only picks a target).
				sink=cur~=nil
				if nxt then setSelected(guiSvc,cur,nxt) end
			end
		elseif kc==E.KeyCode.ButtonA and cur and cur:IsA("GuiButton") and selectable(cur) and guiVisible(self,cur) then
			sink,activate=true,cur
		end
	end
	local trigger=st.triggers[kc.Name]~=nil
	if trigger then st.triggers[kc.Name]=1 end
	local down=dispatch(self,kind,kc,E.UserInputState.Begin,sink,{skipActions=sink,position=if trigger then V.new(0,0,1) else V.zero})
	st.buttons[kc.Name]=down
	if activate then
		activate.MouseButton1Click:Fire()
		activate.Activated:Fire(down,1)
	end
	local function release()
		if self.removed then return end
		local pad=self.ctx.padState[n]
		if not pad or pad.buttons[kc.Name]~=down then return end
		pad.buttons[kc.Name]=nil
		if trigger then pad.triggers[kc.Name]=0 end
		dispatch(self,kind,kc,E.UserInputState.End,sink,{skipActions=sink,obj=down,position=V.zero})
	end
	if hold and hold>0 then self.scheduler:delay(hold,release) else release() end
	return down
end

local DEVICE_PRESETS={
	desktop={viewport={1280,720},mode="desktop",insets={36,0,0,0},console=false},
	phone_se={viewport={667,375},mode="touch",insets={36,0,0,0},console=false},
	phone_notch={viewport={844,390},mode="touch",insets={36,21,44,44},console=false},
	tablet={viewport={1024,768},mode="touch",insets={36,0,0,0},console=false},
	xbox_720={viewport={1280,720},mode="gamepad",controller="xbox",insets={0,0,0,0},console=true},
	ps5_720={viewport={1280,720},mode="gamepad",controller="ps5",insets={0,0,0,0},console=true},
	ps5_1080={viewport={1920,1080},mode="gamepad",controller="ps5",insets={0,0,0,0},console=true},
	switch_720={viewport={1280,720},mode="gamepad",controller="switch",insets={0,0,0,0},console=true},
}
World.DEVICE_PRESETS=DEVICE_PRESETS
function Client:setSafeInsets(top,bottom,left,right)
	local t,b,l,rr=math.max(0,tonumber(top) or 0),math.max(0,tonumber(bottom) or 0),math.max(0,tonumber(left) or 0),math.max(0,tonumber(right) or 0)
	self.ctx.safeInsets={t,b,l,rr}
	self:_relayout(function()
		local inset=V2.new(0,t)
		self.ctx.guiInset,self.guiInset=inset,inset
		self.layout.safeInsets={top=t,bottom=b,left=l,right=rr}
	end)
	return self.ctx.safeInsets
end
function Client:setDevicePreset(name)
	name=string.lower(tostring(name))
	local preset=DEVICE_PRESETS[name]
	if not preset then
		local names={}
		for key in DEVICE_PRESETS do table.insert(names,key) end
		table.sort(names)
		error("Unknown device preset: "..name.." (expected "..table.concat(names,"|")..")",2)
	end
	if preset.controller then self:setControllerProfile(preset.controller) end
	self:setConsole(preset.console)
	self:setInputMode(preset.mode)
	self:setSafeInsets(table.unpack(preset.insets))
	self:setViewport(V2.new(preset.viewport[1],preset.viewport[2]))
	self.devicePreset=name
	return name
end
local function copyPadState(pads)
	local copy={}
	for n,pad in pads do
		copy[n]={sticks=table.clone(pad.sticks),triggers=table.clone(pad.triggers),buttons=table.clone(pad.buttons)}
	end
	return copy
end
function Client:getDeviceState()
	local ctx=self.ctx
	return {viewport=self.viewport,mode=ctx.inputMode,controllerProfile=ctx.controllerProfile,isConsole=ctx.isConsole,
		tenFoot=self.services.GuiService:IsTenFootInterface(),safeInsets=table.clone(ctx.safeInsets),devicePreset=rawget(self,"devicePreset"),
		connectedPads=Services.connectedPads(ctx),touchMoveVector=ctx.touchMoveVector,lastInputType=ctx.lastInputType,
		padState=copyPadState(ctx.padState),keys=table.clone(ctx.keys),
		touchControlsEnabled=self.services.GuiService.TouchControlsEnabled==true}
end
function Client:restoreDeviceState(state)
	local ctx=self.ctx
	-- Audit teardown is not a hardware event. Bypass input dispatch and hotplug callbacks.
	local mode=state.mode or "desktop"
	local profile=state.controllerProfile or "xbox"
	ctx.inputMode,self.inputMode=mode,mode
	ctx.controllerProfile,self.controllerProfile=profile,profile
	ctx.isConsole=state.isConsole
	ctx.keys=table.clone(state.keys or {})
	ctx.connectedPads,ctx.padState={},copyPadState(state.padState or {})
	for _,n in state.connectedPads or {} do
		ctx.connectedPads[n]=true
		Services.padState(ctx,n)
	end
	for n in ctx.hapticMotors do
		if not ctx.connectedPads[n] then ctx.hapticMotors[n]=nil end
	end
	local input=self.services.UserInputService
	input:_rawSet("GamepadEnabled",next(ctx.connectedPads)~=nil,true)
	input:_rawSet("TouchEnabled",mode=="touch",true)
	input:_rawSet("KeyboardEnabled",mode=="desktop",true)
	input:_rawSet("MouseEnabled",mode=="desktop",true)
	input:_rawSet("PreferredInput",if mode=="gamepad" then E.PreferredInput.Gamepad
		elseif mode=="touch" then E.PreferredInput.Touch else E.PreferredInput.KeyboardAndMouse,true)
	ctx.lastInputType=state.lastInputType or ctx.lastInputType
	ctx.touchMoveVector=state.touchMoveVector or V.zero
	self.services.GuiService:_rawSet("TouchControlsEnabled",state.touchControlsEnabled==true,true)
	local tg=if mode=="touch" then ensureTouchGui(self) else rawget(self,"touchGui")
	if tg and not tg.__destroyed then tg:_rawSet("Enabled",state.touchControlsEnabled==true,true) end
	self.devicePreset=state.devicePreset
	self:setSafeInsets(table.unpack(state.safeInsets or {36,0,0,0}))
	if state.viewport and state.viewport~=self.viewport then self:setViewport(state.viewport) end
end
function Client:getHaptics()
	local motors={}
	for n,list in self.ctx.hapticMotors do motors["Gamepad"..n]=table.clone(list) end
	return {log=table.clone(self.ctx.hapticLog),motors=motors}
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
	-- Fires whatever the distance. A prompt this client made fires only here.
	assert(self.serverToClient[prompt] or prompt.__ctx==self.ctx,"Prompt is not replicated")
	firePrompt(self,self.serverToClient[prompt] or prompt,"Triggered")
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

-- Apply a layout-affecting change, then fire Absolute* property listeners whose values moved.
function Client:_relayout(apply)
	local previous={}
	measureLayoutListeners(self.playerGui,previous)
	apply()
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
function Client:setViewport(viewport)
	local size=D.fromRoblox(viewport)
	self:_relayout(function()
		self.ctx.viewport,self.viewport=size,size
		self.workspace.CurrentCamera.ViewportSize=size
	end)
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
	local p=self.profiler
	p.measured={stepSamplesMs={},maxFrameGetDescendants=0,maxFrameInstances=0,totalInstancesCreated=0,
		instancesByClass={},betweenFrameInstances=0,peakResidentHighlights=0,peakEnabledHighlights=0,
		peakHighlightsPerView=0,bulkMoveCalls=0,bulkMoveParts=0,peakParticles=0}
	self.measureMark={created=p.instancesCreated,calls=p.getDescendants,start=p.instancesCreated,
		classes=table.clone(p.instancesByClass or {}),moves=p.bulkMoveCalls or 0,parts=p.bulkMoveParts or 0}
	heaviestFrame(self)
	self.measuring=true
	samplePeaks(self)
	return p.measured
end
local function updateMeasured(world)
	if not world.measuring then return end
	local p,w,mark=world.profiler,world.profiler.measured,world.measureMark
	w.totalInstancesCreated=p.instancesCreated-mark.start
	for class,count in p.instancesByClass or {} do
		local delta=count-(mark.classes[class] or 0)
		if delta>0 then w.instancesByClass[class]=delta end
	end
	w.bulkMoveCalls=(p.bulkMoveCalls or 0)-mark.moves
	w.bulkMoveParts=(p.bulkMoveParts or 0)-mark.parts
	samplePeaks(world)
end
function World:endMeasuredWindow()
	if self.measuring then
		sampleBetweenSteps(self)
		updateMeasured(self)
		self.measuring=false
	end
	return summarize(self.profiler.measured)
end
function World:getProfile()
	updateMeasured(self)
	summarize(self.profiler)
	summarize(self.profiler.measured)
	self.profiler.endConnections=connections(self)
	return self.profiler
end
function World:getStats()
	return {time=self.scheduler.now,frame=self.scheduler.frame,players=#self.clients,instances=#self.server.game:_rawDescendants()+1,
		errors=#self.errors,logs=#self.logs,remoteCalls=self.replication.trafficTotal,assetCalls=#self.assetLog,connections=connections(self)}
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
		local auditOpts=nil
		if opts.deviceRules then
			local si=c.ctx.safeInsets
			local guiSvc=c.services.GuiService
			auditOpts={mode=c.ctx.inputMode,isConsole=guiSvc:IsTenFootInterface(),touchControlsEnabled=guiSvc.TouchControlsEnabled==true,
				safeInsets={top=si[1],bottom=si[2],left=si[3],right=si[4]}}
		end
		local issues=c.layout:audit(c.playerGui,vp,c.guiInset,auditOpts)
		for _,row in c.layout:buildDrawList(c.playerGui,vp,c.guiInset) do
			if row.interactive and not row.internal and row.rect[2]+row.rect[4]>vp.Y-(opts.safeMarginBottom or 8) then
				table.insert(issues,{severity="warning",kind="safe_margin_bottom",path=row.path,rect=row.rect,message="Control extends into bottom safe margin"})
			end
		end
		local geom = nil
		if opts.auditGeometry then
			local gOpts = if type(opts.auditGeometry) == "table" then table.clone(opts.auditGeometry) else {}
			gOpts.client = index or 1
			gOpts.viewportsOnly = true
			geom = self:auditGeometry(gOpts)
		end
		return issues, geom
	end
	local prevViewport=c.viewport
	if not opts.viewport or opts.responsive==false or (vp-prevViewport).Magnitude<=1e-3 then return audit() end
	local ok,issues,geom=pcall(function()
		c:setViewport(vp)
		return audit()
	end)
	local restored,restoreError=pcall(c.setViewport,c,prevViewport)
	if not ok then error(issues,0) end
	if not restored then error(restoreError,0) end
	return issues,geom
end
function World:auditDevice(index,preset,opts)
	if type(index)=="string" then index,preset,opts=1,index,preset end
	opts=opts or {}
	local c=assert(self:getClient(index),"No client")
	local saved=c:getDeviceState()
	local ok,issues,geom=pcall(function()
		if preset then
			c:setDevicePreset(preset)
			if opts.stepFrame~=false then self:stepFrames(opts.settleFrames or 1,60) end
		end
		self.scheduler:flushDeferred()
		return self:auditUI(index,{deviceRules=true,safeMarginBottom=opts.safeMarginBottom,auditGeometry=opts.auditGeometry})
	end)
	local state=c:getDeviceState()
	if preset then
		local restored,restoreError=pcall(c.restoreDeviceState,c,saved)
		self.scheduler:flushDeferred()
		if ok and not restored then error(restoreError,0) end
	end
	if not ok then error(issues,0) end
	return issues,state,geom
end
function World:getHapticLog()
	local out={}
	for _,client in self.clients do
		for _,entry in client.ctx.hapticLog do
			local row=table.clone(entry)
			row.player=client.Name
			table.insert(out,row)
		end
	end
	table.sort(out,function(a,b) return a.t<b.t end)
	return out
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
	table.clear(self.replication.open)
	self.destroyed=true
end
return World
