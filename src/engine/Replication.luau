local D = require("../core/Datatypes")
local Instance=require("../core/Instance")
local Replication={}
Replication.__index=Replication
local roots={"Workspace","ReplicatedFirst","ReplicatedStorage","Lighting","Players","StarterGui","StarterPlayer","SoundService","ProximityPromptService"}

-- Copy a value across the network boundary, mapping Instances to the receiving side.
local function transfer(value,map)
	local kind=type(value)
	if kind~="table" and kind~="buffer" and kind~="function" and kind~="thread" then return D.fromRoblox(value) end
	if kind=="table" and rawget(value,"__rbxType")=="Instance" then return map[value] end
	return D.wireCopy(value,function(inst) return map[inst] end)
end

function Replication.new(world)
	return setmetatable({world=world,queue={},head=1,traffic={},trafficTotal=0,latency=world.opts.latencySeconds or world.opts.latency or 0},Replication)
end

local function visible(client,obj)
	while obj do
		if client.roots[obj] then return true end
		if (obj.ClassName=="PlayerGui" or obj.ClassName=="PlayerScripts" or obj.ClassName=="Backpack") and obj.Parent~=client.serverPlayer then return false end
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
-- A new character announces itself, whether it or the reference to it arrives first.
local function setCharacter(player,character)
	if player.Character then player.CharacterRemoving:Fire(player.Character) end
	player.Character=character
	if character then player.CharacterAdded:Fire(character) end
end
local function pair(client,a,b)
	client.serverToClient[a]=b
	client.clientToServer[b]=a
	-- Fill references that replicated before the instance they point at.
	local waiting=client.pendingRefs and client.pendingRefs[a]
	if waiting then
		client.pendingRefs[a]=nil
		for _,ref in waiting do
			if not ref.dest.__destroyed and ref.src.__props[ref.key]==a and ref.dest.__props[ref.key]==nil then
				-- A character is announced once it is complete: see materialize.
				if ref.key=="Character" and ref.src:IsA("Player") then client.newCharacters[ref.dest]=b
				else receive(client.ctx,ref.dest,ref.key,b) end
			end
		end
	end
end
-- Map a property value. A reference to an instance the client lacks is retried when it arrives.
local function property(client,src,dest,key,value)
	local mapped=transfer(value,client.serverToClient)
	if mapped==nil and type(value)=="table" and rawget(value,"__rbxType")=="Instance" and not value.__destroyed then
		client.pendingRefs=client.pendingRefs or setmetatable({},{__mode="k"})
		local waiting=client.pendingRefs[value] or {}
		client.pendingRefs[value]=waiting
		table.insert(waiting,{src=src,dest=dest,key=key})
	end
	return mapped
end

local function capture(item)
	local obj=item.obj
	item.props,item.tags,item.attrs,item.moves=table.clone(obj.__props),obj:GetTags(),obj:GetAttributes(),rawget(obj,"__moves")
end
-- What listeners change on an object while it is being placed belongs to its snapshot.
local function settle(client,entries)
	for _,item in entries do
		if client.placing[item.obj]~=item then continue end
		client.placing[item.obj]=nil
		if item.changed then capture(item) end
	end
end
-- Capture the tree at send time. Allocate all replicas before resolving cross references.
local function snapshot(client,root)
	local entries={}
	local function add(obj)
		if not visible(client,obj) then return end
		client.sent[obj]=true
		local item={obj=obj,parent=obj.Parent}
		capture(item)
		table.insert(entries,item)
		for _,child in obj:GetChildren() do add(child) end
	end
	add(root)
	return entries
end
local function materialize(client,entries)
	local map=client.serverToClient
	settle(client,entries)
	for _,item in entries do
		local src=item.obj
		if map[src] and map[src].__destroyed then
			client.clientToServer[map[src]]=nil
			map[src]=nil
		end
		if not map[src] then
			item.created=true
			client.ctx.receiving=true
			local copy=Instance.new(src.ClassName,client.ctx)
			client.ctx.receiving=nil
			pair(client,src,copy)
		end
	end
	for _,item in entries do
		local src=item.obj
		local dest=map[src]
		dest.__logicalFile,dest.__sourceFile=src.__logicalFile,src.__sourceFile
		if not item.created then
			-- A replica that was only taken out keeps its identity, not its old state.
			for k,v in dest.__props do
				if item.props[k]==nil and type(v)=="table" and rawget(v,"__rbxType")=="Instance" then dest.__props[k]=nil end
			end
			for _,tag in dest:GetTags() do
				if not table.find(item.tags,tag) then dest:RemoveTag(tag) end
			end
		end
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
	end
	-- Attach each sibling list in source order before exposing its parent.
	local children={}
	for _,item in entries do
		if not client.roots[item.obj] then
			children[item.parent]=children[item.parent] or {}
			table.insert(children[item.parent],map[item.obj])
		end
	end
	local function attach(parent)
		for _,dest in children[parent] or {} do
			if dest.Parent~=map[parent] then dest.Parent=map[parent] end
		end
	end
	for i=#entries,1,-1 do attach(entries[i].obj) end
	if entries[1] and not client.roots[entries[1].obj] then attach(entries[1].parent) end
	for player,character in client.newCharacters do
		client.newCharacters[player]=nil
		setCharacter(player,character)
	end
end

function Replication:join(client)
	local server=self.world.server
	-- Visibility at the tail of the queue can differ from delivered replicas under latency.
	client.sent={}
	-- Objects whose Parent listeners are running, and characters that arrived after their reference.
	client.placing,client.newCharacters={},{}
	client.serverToClient,client.clientToServer,client.roots={},{},{}
	pair(client,server.game,client.game)
	local entries={}
	for _,name in roots do
		local src,dest=server.game:GetService(name),client.game:GetService(name)
		client.roots[src]=true
		pair(client,src,dest)
		for _,obj in dest:GetChildren() do
			local origin=src:FindFirstChild(obj.Name)
			if origin and origin.ClassName==obj.ClassName then pair(client,origin,obj) else obj:Destroy() end
		end
		for _,item in snapshot(client,src) do table.insert(entries,item) end
	end
	materialize(client,entries)
	client.game.PlaceId,client.game.GameId=server.game.PlaceId,server.game.GameId
	client.player=client.serverToClient[client.serverPlayer]
	client.services.Players.LocalPlayer=client.player
	client.playerGui=client.player.PlayerGui
	client.ctx.playerGui=client.playerGui
end

function Replication:mutate(kind,obj,key,value)
	if type(value)=="function" or hiddenSource(key,obj) then return end
	local placing
	for _,client in self.world.clients do
		if kind=="placed" then
			if key[client] then settle(client,key[client]) end
			continue
		end
		local entries
		if kind=="parent" and visible(client,obj) then
			local replica=client.serverToClient[obj]
			if client.sent[obj] and not (replica and replica.__destroyed) then
				table.insert(self.queue,{at=self.world.scheduler.now+self.latency,client=client,kind="reparent",obj=obj,key=key})
				continue
			end
			entries=snapshot(client,obj)
			placing=placing or {}
			placing[client]=entries
			for _,item in entries do client.placing[item.obj]=item end
		elseif not client.sent[obj] then
			continue
		elseif kind=="parent" or kind=="destroy" then
			client.sent[obj],client.placing[obj]=nil,nil
			for _,node in obj:_rawDescendants() do client.sent[node],client.placing[node]=nil,nil end
		elseif client.placing[obj] and kind~="emit" then
			client.placing[obj].changed=true
			continue
		end
		table.insert(self.queue,{at=self.world.scheduler.now+self.latency,client=client,kind=kind,obj=obj,key=key,value=value,entries=entries,moves=rawget(obj,"__moves")})
	end
	return placing
end
local function apply(change)
	local client,obj,kind,key,value=change.client,change.obj,change.kind,change.key,change.value
	if client.removed then return end
	local map=client.serverToClient
	local dest=map[obj]
	if change.entries then
		materialize(client,change.entries)
		if map[obj]~=dest and obj:IsA("Player") then client.services.Players.PlayerAdded:Fire(map[obj]) end
		return
	end
	if not dest or (client.roots[obj] and (kind=="parent" or kind=="destroy")) then return end
	if kind=="reparent" then
		if not dest.__destroyed then dest.Parent=map[key] end
	elseif kind=="parent" or kind=="destroy" then
		if obj:IsA("Player") then client.services.Players.PlayerRemoving:Fire(dest) end
		local nodes=dest:_rawDescendants()
		table.insert(nodes,dest)
		-- What the server has sent again since is on its way back: take it out and keep it.
		local kept={}
		for _,node in nodes do
			local original=client.clientToServer[node]
			if original and client.sent[original] then kept[node]=true
			elseif original then map[original],client.clientToServer[node]=nil,nil end
		end
		-- One by one: they may come back nested the other way round.
		for _,node in nodes do
			if kept[node] then node.Parent=nil end
		end
		for _,node in nodes do
			if not kept[node] and not node.__destroyed and (node==dest or kept[node.Parent]) then node:Destroy() end
		end
	elseif kind=="prop" then
		local mapped=property(client,obj,dest,key,value)
		if change.moves then rawset(dest,"__moves",change.moves) end
		if key=="Character" and obj:IsA("Player") then
			setCharacter(dest,mapped)
		elseif type(mapped)=="string" and mapped:match("^rbxassetid://") then
			receive(client.ctx,dest,key,mapped,true)
		else receive(client.ctx,dest,key,mapped) end
	elseif kind=="attr" then dest:SetAttribute(key,transfer(value,map))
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
-- A joining player bypasses latency without advancing earlier clients' writes.
function Replication:flushJoin(client)
	if self.latency<=0 then return self:flush() end
	local due,future={},{}
	for i=self.head,#self.queue do
		local change=self.queue[i]
		if change.client==client or change.at<=self.world.scheduler.now+1e-9 then
			table.insert(due,change)
		else
			table.insert(future,change)
		end
	end
	self.queue,self.head=future,1
	for _,change in due do apply(change) end
end

function Replication:flush()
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
	if not toServer and self.latency==0 and #self.queue>0 then self:flush() end
	local identity=setmetatable({},{__index=function(_,key) return key end})
	local original=transfer(table.pack(...),identity)
	-- Bounded: a busy game logs millions of calls in a long soak run.
	if #self.traffic>=100000 then self.traffic=table.move(self.traffic,50001,#self.traffic,1,{}) end
	self.trafficTotal+=1
	table.insert(self.traffic,{id=self.trafficTotal,t=scheduler.now,dir=if toServer then "C->S" else "S->C",
		player=client.Name,remote=remote:GetFullName(),args=original})
	if invoke then
		local target=assert(map[remote],"Remote is not replicated: "..remote:GetFullName())
		-- Round trip: one latency there, one back. Only a scheduler thread can yield.
		local canWait=scheduler:canYield()
		local yieldable=self.latency>0 and canWait
		if yieldable then scheduler:wait(self.latency) end
		local args=transfer(original,map)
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
		if not toServer then self:flush() end
		local target=map[remote]
		if not target or target.__destroyed then return end
		local args=transfer(original,map)
		-- Reliable events wait for the first handler; unreliable ones are dropped.
		local signal=if toServer then target.OnServerEvent else target.OnClientEvent
		local fire=if target.ClassName=="UnreliableRemoteEvent" then signal.Fire else signal.FireQueued
		if toServer then fire(signal,client.serverPlayer,table.unpack(args,1,args.n))
		else fire(signal,table.unpack(args,1,args.n)) end
	end
	-- Handlers that answer each other cross the network, so a long exchange spans frames.
	if self.latency>0 or scheduler.depth>=8 then scheduler:delay(self.latency,deliver) else scheduler:defer(deliver) end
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
