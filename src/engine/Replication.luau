local D = require("../core/Datatypes")
local Instance=require("../core/Instance")
local Replication={}
Replication.__index=Replication
local angled={Position=true,Orientation=true,Rotation=true}
local roots={"Workspace","ReplicatedFirst","ReplicatedStorage","Lighting","Players","StarterGui","StarterPlayer","SoundService","ProximityPromptService"}

-- Copy a value across the network boundary, mapping Instances to the receiving side.
local function transfer(value,map)
	local kind=type(value)
	if kind~="table" and kind~="buffer" and kind~="function" and kind~="thread" then return D.fromRoblox(value) end
	if kind=="table" and rawget(value,"__rbxType")=="Instance" then return map[value] end
	return D.wireCopy(value,function(inst) return map[inst] end)
end

function Replication.new(world)
	return setmetatable({world=world,open={},queue={},head=1,merged={prop={},attr={},tag={},pose={}},traffic={},trafficTotal=0,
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
local function hiddenSource(key,obj)
	return key=="Source" and obj.ClassName=="Script" and obj.RunContext~=D.Enum.RunContext.Client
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
end
local function property(client,src,dest,key,value)
	local mapped=transfer(value,client.serverToClient)
	if mapped==nil and isInstance(value) and not value.__destroyed then
		local waiting=client.pendingRefs[value]
		if not waiting then
			waiting={}
			client.pendingRefs[value]=waiting
		end
		table.insert(waiting,{src=src,dest=dest,key=key})
	end
	return mapped
end
local function resolve(client,src,dest)
	local waiting=client.pendingRefs[src]
	if not waiting then return end
	client.pendingRefs[src]=nil
	for _,ref in waiting do
		if ref.dest.__destroyed or ref.src.__props[ref.key]~=src then continue end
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
		for _,child in dest:GetChildren() do
			if client.clientToServer[child] then child.Parent=nil end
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
	for k,v in item.props do
		if type(v)~="function" and not hiddenSource(k,src) then
			-- Plain and frozen values cross unchanged; only references and tables need work.
			if type(v)~="table" or (table.isfrozen(v) and rawget(v,"__rbxType")==nil) then dest.__props[k]=v
			else dest.__props[k]=property(client,src,dest,k,v) end
		end
	end
	if src.__className=="Motor6D" then rawset(dest,"__serverPose",item.props.Transform) end
	if item.moves then rawset(dest,"__moves",item.moves) end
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
		if built[1] then place(built[1],map[items[1].parent]) end
		for i,dest in built do resolve(client,items[i].obj,dest) end
	end
	local first=items[1].obj
	if first.__className=="Player" and map[first] then client.services.Players.PlayerAdded:Fire(map[first]) end
end

-- Lists a tree top-down, as it is now. Values are read when the list is sent.
local function list(client,obj,items)
	table.insert(items,{obj=obj,parent=obj.Parent})
	client.sent[obj],client.fresh[obj]=true,true
	for _,child in obj.__children do
		if not hidden(client,child) then list(client,child,items) end
	end
	return items
end
local function unlist(client,obj)
	client.sent[obj],client.fresh[obj]=false,nil
	for _,child in obj.__children do
		if client.sent[child] then unlist(client,child) end
	end
end

-- Each client gets one ordered list of changes per step. Repeated writes to one value share the first entry.
function Replication:mutate(kind,obj,key,value)
	if type(value)=="function" or hiddenSource(key,obj) then return end
	for _,client in self.world.clients do
		local sent=client.sent[obj]
		local change
		if kind=="parent" then
			local shown=key~=nil and visible(client,obj)
			if sent and shown then change={kind="move",key=key}
			elseif sent then
				unlist(client,obj)
				change={kind="leave"}
			elseif shown then change={kind="arrive",items=list(client,obj,{})}
			else continue end
		elseif kind=="destroy" then
			if sent==nil then continue end
			client.sent[obj]=nil
			change={kind="forget"}
		elseif not sent or client.fresh[obj] and kind~="emit" then continue
		elseif kind=="emit" then change={kind="emit",key=key}
		else
			local byKey=self.merged[kind]
			if angled[key] and (obj:IsA("BasePart") or obj:IsA("Attachment")) then key="CFrame" end
			local slot=byKey[key]
			if not slot then
				slot={}
				byKey[key]=slot
			end
			local byClient=slot[obj]
			if not byClient then
				byClient={}
				slot[obj]=byClient
			end
			if byClient[client] then
				byClient[client].value=value
				continue
			end
			change={kind=kind,key=key,value=value}
			byClient[client]=change
		end
		change.client,change.obj,change.at=client,obj,self.world.scheduler.now+self.latency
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
		map[obj],client.clientToServer[dest]=nil,nil
		return
	end
	if dest.__destroyed then return end
	if kind=="move" then place(dest,map[key])
	elseif kind=="leave" then
		if obj.__className=="Player" then client.services.Players.PlayerRemoving:Fire(dest) end
		if change.destroyed then dest:Destroy() else dest.Parent=nil end
	elseif kind=="prop" then
		local mapped=property(client,obj,dest,key,value)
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
	elseif kind=="pose" then
		-- A track this client plays on the same joint wins until it stops.
		rawset(dest,"__serverPose",value)
		for _,driven in client.ctx._animatedMotors or {} do
			if driven[dest] then return end
		end
		dest:_rawSet(key,value,true)
	end
end

-- Reads the values of everything listed so far and puts it on its way.
function Replication:_send()
	local open=self.open
	if #open==0 then return end
	self.open={}
	for _,change in open do
		local obj,kind=change.obj,change.kind
		if kind=="arrive" then
			for _,item in change.items do
				local src=item.obj
				change.client.fresh[src]=nil
				item.props,item.tags,item.attrs,item.moves=table.clone(src.__props),src:GetTags(),src:GetAttributes(),rawget(src,"__moves")
			end
		elseif kind=="leave" then change.destroyed=obj.__destroyed
		elseif kind=="prop" then
			change.value,change.moves=obj:_rawGet(change.key),rawget(obj,"__moves")
			self.merged.prop[change.key][obj]=nil
			local world=self.world
			if obj.__className=="WeldConstraint" and change.value and not world.physics._weldConstraintOffsets[obj] then
				world.physics:_jointIndex(world.server.workspace)
			end
		elseif kind=="attr" then
			change.value=obj.__attributes[change.key]
			self.merged.attr[change.key][obj]=nil
		elseif kind=="tag" then
			change.value=obj.__tags[change.key]==true
			self.merged.tag[change.key][obj]=nil
		elseif kind=="pose" then self.merged.pose[change.key][obj]=nil end
		table.insert(self.queue,change)
	end
end

function Replication:join(client)
	local server=self.world.server
	client.sent,client.fresh={},{}
	client.pendingRefs=setmetatable({},{__mode="k"})
	client.serverToClient,client.clientToServer,client.roots={},{},{}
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
		table.insert(if change.client==client or change.at<=self.world.scheduler.now+1e-9 then due else future,change)
	end
	self.queue,self.head=future,1
	for _,change in due do apply(change) end
end

function Replication:flush()
	self:_send()
	-- Sim time is monotonic and latency is fixed. Keep future entries in place.
	local queue,now=self.queue,self.world.scheduler.now+1e-9
	local tail=#queue
	while self.head<=tail do
		local change=queue[self.head]
		if change.at>now then break end
		queue[self.head]=false
		self.head+=1
		apply(change)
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
		if yieldable then scheduler:wait(self.latency) end
		if not toServer then self:flush() end
		local args=transfer(original,map)
		local target=assert(map[remote],"Remote is not replicated: "..remote:GetFullName())
		local results
		if toServer then
			results=table.pack(callback(self,client,target,"OnServerInvoke",canWait)(client.serverPlayer,table.unpack(args,1,args.n)))
		else
			results=table.pack(callback(self,client,target,"OnClientInvoke",canWait)(table.unpack(args,1,args.n)))
		end
		local out=transfer(results,if toServer then client.serverToClient else client.clientToServer)
		if yieldable then scheduler:wait(self.latency) end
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
		table.insert(self.open,{kind="remote",client=client,at=scheduler.now+self.latency,deliver=deliver})
		if self.latency==0 and scheduler.depth<8 then scheduler:defer(function() self:flush() end) end
		return
	end
	-- Handlers that answer each other cross the network, so a long exchange spans frames.
	if self.latency>0 or scheduler.depth>=8 then scheduler:delay(self.latency,deliver) else scheduler:defer(deliver) end
end

-- Repeats what one side did with an object on the other side: a client's on the server, the server's for the
-- player holding the tool.
function Replication:relay(obj,act,arg)
	local scheduler,vm=self.world.scheduler,obj.__ctx.vm
	if vm.role=="client" then
		local target,other=vm.clientToServer[obj],arg and vm.clientToServer[arg]
		if not target or vm.removed then return end
		local function deliver()
			if not vm.removed and not target.__destroyed then act(target,other) end
		end
		if self.latency>0 then scheduler:delay(self.latency,deliver) else scheduler:defer(deliver) end
		return
	end
	for _,client in self.world.clients do
		if client.serverPlayer.Character~=obj.Parent then continue end
		table.insert(self.open,{kind="remote",client=client,at=scheduler.now+self.latency,deliver=function()
			local target=client.serverToClient[obj]
			if target and not target.__destroyed then act(target,arg) end
		end})
		if self.latency==0 then scheduler:defer(function() self:flush() end) end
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
