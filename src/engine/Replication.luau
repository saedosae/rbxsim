local D = require("../core/Datatypes")
local Instance=require("../core/Instance")
local Replication={}
Replication.__index=Replication
local CF,V=D.CFrame,D.Vector3
local angled={Position=true,Orientation=true,Rotation=true}
local roots={"Workspace","ReplicatedFirst","ReplicatedStorage","Lighting","Players","StarterGui","StarterPlayer","SoundService","ProximityPromptService"}

-- Copy a value across the network boundary, mapping Instances to the receiving side.
local function transfer(value,map)
	local kind=type(value)
	if kind=="table" then
		local class=getmetatable(value)
		if (class==CF or class==V) and table.isfrozen(value) then return value end
		if rawget(value,"__rbxType")=="Instance" then return map[value] end
	elseif kind~="buffer" and kind~="function" and kind~="thread" then return D.fromRoblox(value) end
	return D.wireCopy(value,function(inst) return map[inst] end)
end

function Replication.new(world)
	return setmetatable({world=world,open={},queue={},parked=setmetatable({},{__mode="kv"}),head=1,traffic={},trafficTotal=0,
		latency=world.opts.latencySeconds or world.opts.latency or 0},Replication)
end

local private={PlayerGui=true,PlayerScripts=true,Backpack=true,StarterGear=true}
local function hidden(client,obj)
	return private[obj.__className] and obj.Parent~=client.serverPlayer
end
local function visible(client,obj)
	while obj do
		if client.roots[obj] then return true end
		if hidden(client,obj) then return false end
		obj=obj.Parent
	end
	return false
end

-- Clients never receive server code; a Script with RunContext.Client is client code.
local function serverCode(obj)
	return obj.ClassName=="Script" and obj.RunContext~=D.Enum.RunContext.Client
end

-- Marks the write as the server's, so it does not count as a local change. Listeners run inside it.
local function receive(ctx,dest,key,value,assign)
	ctx.receiving,ctx.receivingKey,ctx.receivingValue=dest,key,value
	if assign then dest[key]=value else dest:_rawSet(key,value) end
	ctx.receiving,ctx.receivingKey,ctx.receivingValue=nil,nil,nil
end
local function isInstance(value)
	return type(value)=="table" and rawget(value,"__rbxType")=="Instance"
end
local function pair(client,a,b)
	client.serverToClient[a]=b
	client.clientToServer[b]=a
	rawset(b,"__replicated",true)
end
local function property(client,dest,key,value)
	local mapped=transfer(value,client.serverToClient)
	local missing=rawget(dest,"__missing")
	if missing then missing[key]=nil end
	if mapped==nil and isInstance(value) then
		local waiting=client.pendingRefs[value]
		if not waiting then
			waiting={n=0,refs=setmetatable({},{__mode="v"})}
			client.pendingRefs[value]=waiting
		end
		if not missing then
			missing={}
			rawset(dest,"__missing",missing)
		end
		local ref={dest=dest,key=key}
		missing[key]=ref
		waiting.n+=1
		waiting.refs[waiting.n]=ref
	end
	return mapped
end
local function resolve(client,src,dest)
	local waiting=client.pendingRefs[src]
	if not waiting then return end
	client.pendingRefs[src]=nil
	for i=1,waiting.n do
		local ref=waiting.refs[i]
		local missing=ref and rawget(ref.dest,"__missing")
		if not missing or missing[ref.key]~=ref or ref.dest.__destroyed then continue end
		missing[ref.key]=nil
		receive(client.ctx,ref.dest,ref.key,dest)
	end
end

local function detach(home,dest)
	while home and home.Parent~=dest do home=home.Parent end
	if home then home.Parent=nil end
end
local function place(dest,home)
	if dest.__destroyed then return end
	if home and (home==dest or home:IsDescendantOf(dest)) then
		if home==dest then return end
		detach(home,dest)
	end
	dest.Parent=home
end

local function build(client,item)
	local map,ctx,src=client.serverToClient,client.ctx,item.obj
	local dest=map[src]
	if dest and dest.__destroyed then return nil end
	if dest then
		rawset(dest,"__missing",nil)
		for _,child in dest:GetChildren() do
			if rawget(child,"__replicated") then child.Parent=nil end
		end
		for key,value in dest.__props do
			if isInstance(value) and item.props[key]==nil then dest.__props[key]=nil end
		end
		for _,tag in dest:GetTags() do
			if not table.find(item.tags,tag) then dest:RemoveTag(tag) end
		end
	else
		ctx.receiving=true
		dest=Instance.new(src.ClassName,ctx)
		ctx.receiving=nil
		pair(client,src,dest)
	end
	dest.__logicalFile,dest.__sourceFile=src.__logicalFile,src.__sourceFile
	local props=dest.__props
	for k,v in item.props do
		local valueType=type(v)
		if valueType~="function" and not (k=="Source" and serverCode(src)) then
			-- Plain and frozen values cross unchanged; only references and tables need work.
			if valueType~="table" or (table.isfrozen(v) and rawget(v,"__rbxType")==nil) then props[k]=v
			else props[k]=property(client,dest,k,v) end
		end
	end
	if src.__className=="Motor6D" or src.__className=="AnimationConstraint" or src.__className=="Bone" then
		rawset(dest,"__serverPose",item.props.Transform)
	end
	if item.moves then rawset(dest,"__moves",item.moves) end
	if item.editable then rawset(dest,"__contentObject",item.editable) end
	if item.meshBounds then rawset(dest,"__meshBounds",item.meshBounds) end
	dest.__attributes=item.attrs
	for _,tag in item.tags do dest:AddTag(tag) end
	return dest
end
local function arrive(client,items)
	local map=client.serverToClient
	local whole=items[1].parent.__className=="PlayerGui"
	local built={}
	for i,item in items do
		local dest=build(client,item)
		if not dest then continue end
		if whole then built[i]=dest continue end
		place(dest,map[item.parent])
		resolve(client,item.obj,dest)
	end
	if whole then
		for i=2,#items do
			if built[i] then place(built[i],map[items[i].parent]) end
		end
		for i=1,#items do
			if built[i] then resolve(client,items[i].obj,built[i]) end
		end
		if built[1] then place(built[1],map[items[1].parent]) end
	end
	local first=items[1].obj
	if first.__className=="Player" and map[first] then client.services.Players.PlayerAdded:Fire(map[first]) end
end

local function list(client,obj,items)
	table.insert(items,{obj=obj,parent=obj.Parent})
	client.sent[obj],client.fresh[obj]=true,true
	for _,child in obj.__children do
		if not hidden(client,child) then list(client,child,items) end
	end
	return items
end
local function unlist(client,obj,inside)
	client.sent[obj],client.fresh[obj]=false,nil
	for _,child in obj.__children do
		if client.sent[child] then
			table.insert(inside,child)
			unlist(client,child,inside)
		end
	end
	return inside
end

function Replication:mutate(kind,obj,key,value)
	if type(value)=="function" or key=="Source" and serverCode(obj) then return end
	for _,client in self.world.clients do
		local sent=client.sent[obj]
		local change
		if kind=="parent" then
			local shown=key~=nil and visible(client,obj)
			if sent and shown then change={kind="move",key=key}
			elseif sent then
				change={kind="leave",inside=unlist(client,obj,{}),destroyed=obj.__destroyed}
			elseif shown then change={kind="arrive",items=list(client,obj,{})}
			else continue end
		elseif kind=="destroy" then
			if sent==nil then continue end
			client.sent[obj]=nil
			change={kind="forget"}
		elseif not sent or client.fresh[obj] and kind~="emit" then continue
		elseif kind=="emit" then change={kind="emit",key=key}
		else
			local byKey=client.merged[kind]
			if kind=="prop" and angled[key] and (obj:IsA("BasePart") or obj:IsA("Attachment")) then key="CFrame" end
			local slot=byKey[key]
			if not slot then
				slot={}
				byKey[key]=slot
			end
			if slot[obj] then
				slot[obj].value=value
				continue
			end
			change={kind=kind,key=key,value=value,client=client,obj=obj,at=0,moves=false}
			slot[obj]=change
		end
		change.client,change.obj=client,obj
		table.insert(self.open,change)
	end
end

local function apply(change)
	local client,obj,kind,key,value=change.client,change.obj,change.kind,change.key,change.value
	if client.removed then return end
	if kind=="remote" then return change.deliver() end
	if kind=="arrive" then return arrive(client,change.items) end
	local map=client.serverToClient
	local dest=map[obj]
	if not dest then return end
	if kind=="forget" then
		rawset(dest,"__missing",nil)
		map[obj],client.clientToServer[dest]=nil,nil
		return
	end
	if dest.__destroyed and kind~="leave" then return end
	if kind=="move" then place(dest,map[key])
	elseif kind=="leave" then
		if obj.__className=="Player" and not dest.__destroyed then client.services.Players.PlayerRemoving:Fire(dest) end
		rawset(dest,"__missing",nil)
		for _,left in change.inside do
			if map[left] then rawset(map[left],"__missing",nil) end
		end
		if not change.destroyed then
			dest.Parent=nil
			return
		end
		local doomed,order={[dest]=true},{dest}
		for i,left in change.inside do
			local replica=map[left]
			if not replica then continue end
			if change.gone[i] then
				doomed[replica]=true
				table.insert(order,replica)
			elseif replica:IsDescendantOf(dest) then replica.Parent=nil end
		end
		for _,replica in order do Instance.destroyOnly(replica,doomed) end
	elseif kind=="prop" then
		local mapped=property(client,dest,key,value)
		if change.moves then rawset(dest,"__moves",change.moves) end
		if mapped==nil and value~=nil and key=="Character" then return end
		if obj.__className=="WeldConstraint" and (key=="Part0" or key=="Part1") and dest.__props[key]==mapped then
			client.ctx.onMutate("prop",dest,key,mapped,mapped)
		end
		receive(client.ctx,dest,key,mapped,type(mapped)=="string" and mapped:match("^rbxassetid://")~=nil)
	elseif kind=="attr" then Instance.receiveAttribute(dest,key,transfer(value,map))
	elseif kind=="tag" then
		if value then dest:AddTag(key) else dest:RemoveTag(key) end
	elseif kind=="emit" then dest:Emit(key)
	elseif kind=="editable" then
		rawset(dest,"__contentObject",change.editable)
		if change.meshBounds then rawset(dest,"__meshBounds",change.meshBounds) end
	elseif kind=="pose" then
		-- A track this client plays on the same joint wins until it stops.
		rawset(dest,"__serverPose",value)
		for _,driven in client.ctx._animatedMotors or {} do
			if driven[dest] then return end
		end
		dest:_rawSet(key,value,true)
	end
end

function Replication:_apply(change)
	self.applying=change.kind~="remote"
	local ok,err=pcall(apply,change)
	self.applying=false
	if not ok then error(err,0) end
end

function Replication:beginStep()
	if self.latency>0 and #self.world.server.ctx.dying==0 then self:_send() end
end

local function cloneEditable(src)
	local editable=rawget(src,"__contentObject")
	if not (type(editable)=="table" and editable.ClassName=="EditableMesh") then return nil,nil end
	local verts,faces={},{}
	for i,v in editable.vertices or {} do verts[i]=v end
	for i,f in editable.faces or {} do faces[i]={f[1],f[2],f[3]} end
	local b=rawget(src,"__meshBounds")
	return {ClassName="EditableMesh",vertices=verts,faces=faces},if b then {center=b.center,size=b.size} else nil
end

function Replication:_send()
	local open=self.open
	if #open==0 then return end
	self.open={}
	local at=self.world.scheduler.now+self.latency
	for _,change in open do
		change.at=at
		local obj,kind=change.obj,change.kind
		local merged=change.client.merged[kind]
		if merged then
			merged[change.key][obj]=nil
			if not change.client.sent[obj] then continue end
		end
		if kind=="arrive" then
			for _,item in change.items do
				local src=item.obj
				change.client.fresh[src]=nil
				item.props,item.tags,item.attrs,item.moves=table.clone(src.__props),src:GetTags(),src:GetAttributes(),rawget(src,"__moves")
				item.editable,item.meshBounds=cloneEditable(src)
			end
		elseif kind=="leave" then
			change.gone={}
			for i,left in change.inside do change.gone[i]=left.__destroyed end
		elseif kind=="prop" then
			change.value,change.moves=obj:_rawGet(change.key),rawget(obj,"__moves")
			local world=self.world
			if obj.__className=="WeldConstraint" and change.value and not world.physics._weldConstraintOffsets[obj] then
				world.physics:_jointIndex(world.server.workspace)
			end
		elseif kind=="attr" then
			change.value=obj.__attributes[change.key]
		elseif kind=="tag" then
			change.value=obj.__tags[change.key]==true
		elseif kind=="editable" then
			change.editable,change.meshBounds=cloneEditable(obj)
		end
		table.insert(self.queue,change)
	end
end

function Replication:join(client)
	local server=self.world.server
	client.calls,client.fresh,client.roots,client.merged={},{},{},{prop={},attr={},tag={},pose={},editable={}}
	client.sent,client.pendingRefs,client.serverToClient=setmetatable({},{__mode="k"}),setmetatable({},{__mode="k"}),setmetatable({},{__mode="k"})
	client.clientToServer=setmetatable({},{__mode="kv"})
	pair(client,server.game,client.game)
	local trees={}
	for _,name in roots do
		local src,dest=server.game:GetService(name),client.game:GetService(name)
		client.roots[src],client.sent[src]=true,true
		pair(client,src,dest)
		for _,obj in dest:GetChildren() do
			local origin=src:FindFirstChild(obj.Name)
			if origin and origin.ClassName==obj.ClassName then pair(client,origin,obj) else obj:Destroy() end
		end
		table.insert(trees,{obj=src,parent=server.game})
		for _,child in src.__children do
			if not hidden(client,child) then list(client,child,trees) end
		end
	end
	for _,item in trees do
		local src=item.obj
		client.fresh[src]=nil
		item.props,item.tags,item.attrs,item.moves=table.clone(src.__props),src:GetTags(),src:GetAttributes(),rawget(src,"__moves")
		item.editable,item.meshBounds=cloneEditable(src)
	end
	arrive(client,trees)
	client.game.PlaceId,client.game.GameId=server.game.PlaceId,server.game.GameId
	client.player=client.serverToClient[client.serverPlayer]
	client.services.Players.LocalPlayer=client.player
	client.playerGui=client.player.PlayerGui
	client.ctx.playerGui=client.playerGui
end

-- A joining player bypasses latency without advancing earlier clients' writes.
function Replication:flushJoin(client)
	if self.latency<=0 then return self:flush() end
	self:_send()
	local due,future={},{}
	for i=self.head,#self.queue do
		local change=self.queue[i]
		table.insert(if change.client==client and change.kind~="remote" or change.at<=self.world.scheduler.now+1e-9 then due else future,change)
	end
	self.queue,self.head=future,1
	for _,change in due do self:_apply(change) end
end

function Replication:flush()
	if self.applying then return end
	self:_send()
	-- Sim time is monotonic and latency is fixed. Keep future entries in place.
	local queue,now=self.queue,self.world.scheduler.now+1e-9
	local tail=#queue
	while self.head<=tail do
		local change=queue[self.head]
		if change.at>now then break end
		queue[self.head]=false
		self.head+=1
		self:_apply(change)
		if self.queue~=queue or #queue<tail then return end
	end
	if self.head>#queue then
		if tail>0 then self.queue={} end
		self.head=1
	elseif self.head>256 and self.head>#queue/2 then
		self.queue=table.move(queue,self.head,#queue,1,{})
		self.head=1
	end
end

function Replication:resetGui(player)
	local gui=player.PlayerGui
	for _,child in gui:GetChildren() do
		if child:_rawGet("ResetOnSpawn")~=false then child:Destroy() end
	end
	for _,template in self.world.server.services.StarterGui:GetChildren() do
		if template:_rawGet("ResetOnSpawn")==false and gui:FindFirstChild(template.Name) then continue end
		local clone=template:Clone()
		if clone then
			clone.__sourceFile,clone.__logicalFile=template.__sourceFile,template.__logicalFile
			local originals=template:_rawDescendants()
			for i,node in clone:_rawDescendants() do
				node.__sourceFile,node.__logicalFile=originals[i].__sourceFile,originals[i].__logicalFile
			end
			clone.Parent=gui
		end
	end
end

-- Roblox queues an invocation until the callback is assigned.
local function callback(self,client,target,key,yieldable)
	local waited=0
	while not target:_rawGet(key) do
		assert(yieldable,key.." is not set")
		if waited==300 then
			self.world:_warn(client,("%s has waited 5 seconds for %s to be set"):format(target:GetFullName(),key))
		end
		waited+=1
		self.world.scheduler:wait(0)
		assert(not client.removed and not target.__destroyed,"Remote was destroyed before "..key.." was set")
	end
	return target:_rawGet(key)
end

local function flushSoon(self)
	if #self.world.server.ctx.dying==0 then self:flush() end
end
local function travel(self,client,calling,values)
	local scheduler,caller,out=self.world.scheduler,coroutine.running(),nil
	if calling then table.insert(client.calls,caller) end
	table.insert(self.open,{kind="remote",client=client,deliver=function()
		local index=table.find(client.calls,caller)
		if index then table.remove(client.calls,index) end
		out=transfer(values,client.serverToClient)
		if client.ctx.signalBehavior=="Deferred" then scheduler:defer(caller) else scheduler:resumeThread(caller) end
	end})
	self.parked[caller]=true
	coroutine.yield()
	self.parked[caller]=nil
	return out
end

local function settle(self,client)
	local scheduler=self.world.scheduler
	while (self.applying or (client.ctx.moving or 0)>0) and scheduler:canYield() do
		scheduler:defer(coroutine.running())
		coroutine.yield()
	end
	self:flush()
end

local function answer(self,client,toServer,fn,...)
	local scheduler,vm=self.world.scheduler,if toServer then self.world.server else client
	if not scheduler:canYield() then return table.pack(fn(...)) end
	local caller,out,waiting=coroutine.running(),nil,false
	local callee=scheduler:spawn(scheduler:_thread(function(...)
		out=table.pack(pcall(fn,...))
		if not waiting then return end
		local index=table.find(client.calls,caller)
		if index then table.remove(client.calls,index) end
		if not client.removed and coroutine.status(caller)=="suspended" and not scheduler:_stopped(caller) then scheduler:resumeThread(caller)
		elseif not out[1] then error(out[2],0) end
	end,{vm=vm,script=vm.sources[debug.info(fn,"s")]}),...)
	if not out then
		waiting=true
		if not toServer then table.insert(client.calls,caller) end
		self.parked[caller]=callee
		repeat coroutine.yield() until out or client.removed
		self.parked[caller]=nil
	end
	assert(not client.removed,"Player disconnected during the call")
	if not out[1] then error(out[2],0) end
	return table.pack(table.unpack(out,2,out.n))
end

local function route(self,client,remote,toServer,invoke,...)
	assert(client and not client.removed,"Player is not connected")
	local map=if toServer then client.clientToServer else client.serverToClient
	local scheduler=self.world.scheduler
	local identity=setmetatable({},{__index=function(_,key) return key end})
	local original=transfer(table.pack(...),identity)
	-- Bounded: a busy game logs millions of calls in a long soak run.
	if #self.traffic>=100000 then self.traffic=table.move(self.traffic,50001,#self.traffic,1,{}) end
	self.trafficTotal+=1
	table.insert(self.traffic,{id=self.trafficTotal,t=scheduler.now,dir=if toServer then "C->S" else "S->C",
		player=client.Name,remote=remote:GetFullName(),args=original})
	if invoke then
		-- Round trip: one latency there, one back. Only a scheduler thread can yield.
		local canWait=scheduler:canYield()
		local yieldable=self.latency>0 and canWait
		local args,out
		if yieldable then
			if toServer then scheduler:wait(self.latency) else args=travel(self,client,true,original) end
		elseif not toServer then settle(self,client) end
		assert(not client.removed,"Player disconnected during the call")
		args=args or transfer(original,map)
		local target=assert(map[remote],"Remote is not replicated: "..remote:GetFullName())
		local results
		if toServer then
			results=answer(self,client,true,callback(self,client,target,"OnServerInvoke",canWait),client.serverPlayer,table.unpack(args,1,args.n))
		else
			results=answer(self,client,false,callback(self,client,target,"OnClientInvoke",canWait),table.unpack(args,1,args.n))
		end
		results=transfer(results,identity)
		if yieldable then
			if toServer then out=travel(self,client,false,results) else scheduler:wait(self.latency) end
		elseif toServer then settle(self,client) end
		assert(not client.removed,"Player disconnected during the call")
		out=out or transfer(results,if toServer then client.serverToClient else client.clientToServer)
		return table.unpack(out,1,out.n)
	end
	local function deliver()
		if client.removed then return end
		local target=map[remote]
		if not target or target.__destroyed then return end
		local args=transfer(original,map)
		-- Reliable events wait for the first handler; unreliable ones are dropped.
		local signal=if toServer then target.OnServerEvent else target.OnClientEvent
		local fire=if target.ClassName=="UnreliableRemoteEvent" then signal.Fire else signal.FireQueued
		if toServer then fire(signal,client.serverPlayer,table.unpack(args,1,args.n))
		else fire(signal,table.unpack(args,1,args.n)) end
	end
	if not toServer then
		table.insert(self.open,{kind="remote",client=client,deliver=deliver})
		if self.latency==0 and scheduler.depth<8 then scheduler:defer(flushSoon,self) end
		return
	end
	-- Handlers that answer each other cross the network, so a long exchange spans frames.
	if self.latency>0 or scheduler.depth>=8 then scheduler:delay(self.latency,deliver) else scheduler:defer(deliver) end
end

function Replication:relay(obj,act,character,arg)
	local scheduler,vm=self.world.scheduler,obj.__ctx.vm
	if vm.role=="client" then
		local target,other=vm.clientToServer[obj],arg and vm.clientToServer[arg]
		if not target or vm.removed or vm.player.Character~=character then return end
		local function deliver()
			if not vm.removed and not target.__destroyed then act(target,other) end
		end
		if self.latency>0 then scheduler:delay(self.latency,deliver) else scheduler:defer(deliver) end
		return
	end
	local owner=self.world.server.services.Players:GetPlayerFromCharacter(character)
	for _,client in self.world.clients do
		if owner and client.serverPlayer~=owner then continue end
		table.insert(self.open,{kind="remote",client=client,deliver=function()
			local target=client.serverToClient[obj]
			if target and not target.__destroyed then act(target) end
		end})
		if self.latency==0 then scheduler:defer(flushSoon,self) end
	end
end

-- Core Instance supplies the remote as the first argument. Direct engine calls may supply ctx first.
for _,method in {"fireServer","fireClient","fireAllClients","invokeServer","invokeClient"} do
	Replication[method]=function(self,remote,...)
		if not remote.__ctx then return self[method](self,...) end
		local server=remote.__ctx.vmRole=="server"
		local invoke=method:sub(1,6)=="invoke"
		if method=="fireServer" or method=="invokeServer" then
			assert(not server,"Server-bound remotes require a client")
			return route(self,remote.__ctx.vm,remote,true,invoke,...)
		end
		assert(server,"Client-bound remotes require the server")
		if method=="fireAllClients" then
			for _,client in self.world.clients do route(self,client,remote,false,false,...) end
		else
			local player=...
			for _,client in self.world.clients do
				if client.serverPlayer==player then return route(self,client,remote,false,invoke,select(2,...)) end
			end
			if not invoke and self.world.departedPlayers and self.world.departedPlayers[player] then return end
			error("Player is not connected")
		end
	end
end
return Replication
