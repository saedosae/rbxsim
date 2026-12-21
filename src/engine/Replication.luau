local D = require("../core/Datatypes")
local Instance=require("../core/Instance")
local Replication={}
Replication.__index=Replication
local roots={"Workspace","ReplicatedStorage","Lighting","Players","StarterGui","StarterPlayer","SoundService"}

-- Copy a value across the network boundary. The outer table (an argument pack or a
-- property value) is copied as is; nested tables follow Roblox wire rules.
local function transfer(value,map,seen)
	if typeof(value)=="buffer" then
		local out=buffer.create(buffer.len(value))
		buffer.copy(out,0,value)
		return out
	end
	if type(value)=="function" or type(value)=="thread" then return nil end
	if type(value)~="table" then return D.fromRoblox(value) end
	if rawget(value,"__rbxType")=="Instance" then return map[value] end
	local mt=getmetatable(value)
	if mt then
		local kind=D.typeof(value)
		if D[kind]==mt then
			-- Frozen datatypes (Vector3, CFrame, ...) cross as values; mutable sim objects do not.
			return if table.isfrozen(value) then value else nil
		end
		if type(mt)=="table" and (rawget(mt,"__type")=="RBXScriptSignal" or rawget(mt,"__type")=="RBXScriptConnection") then return nil end
		-- Any other metatable (class instances, proxies) is stripped: raw fields only.
	end
	local nested=seen~=nil
	seen=seen or {}
	if seen[value] then return seen[value] end
	local out={}
	seen[value]=out
	if not nested then
		for k,v in next,value do
			local key=transfer(k,map,seen)
			if key~=nil then out[key]=transfer(v,map,seen) end
		end
		return out
	end
	-- Arrays keep the contiguous run from 1: holes truncate, mixed-in keys are dropped.
	local count=0
	while rawget(value,count+1)~=nil do count+=1 end
	if count>0 then
		for i=1,count do out[i]=transfer(rawget(value,i),map,seen) end
		return out
	end
	-- Dictionaries: string keys survive, number keys arrive as strings, others drop.
	for k,v in next,value do
		local key=if type(k)=="string" then k elseif type(k)=="number" then tostring(k) else nil
		if key~=nil then out[key]=transfer(v,map,seen) end
	end
	return out
end

function Replication.new(world)
	return setmetatable({world=world,queue={},head=1,traffic={},latency=world.opts.latencySeconds or world.opts.latency or 0},Replication)
end

local function visible(client,obj)
	while obj do
		if client.roots[obj] then return true end
		if (obj.ClassName=="PlayerGui" or obj.ClassName=="PlayerScripts" or obj.ClassName=="Backpack") and obj.Parent~=client.serverPlayer then return false end
		obj=obj.Parent
	end
	return false
end

local function pair(client,a,b)
	client.serverToClient[a]=b
	client.clientToServer[b]=a
end

-- Capture the tree at send time. Allocate all replicas before resolving cross references.
local function snapshot(client,root)
	local entries={}
	local function add(obj)
		if not visible(client,obj) then return end
		client.sent[obj]=true
		table.insert(entries,{obj=obj,parent=obj.Parent,props=table.clone(obj.__props),tags=obj:GetTags(),attrs=obj:GetAttributes()})
		for _,child in obj:GetChildren() do add(child) end
	end
	add(root)
	return entries
end
local function materialize(client,entries)
	local map=client.serverToClient
	for _,item in entries do
		local src=item.obj
		if map[src] and map[src].__destroyed then
			client.clientToServer[map[src]]=nil
			map[src]=nil
		end
		if not map[src] then pair(client,src,Instance.new(src.ClassName,client.ctx)) end
	end
	for _,item in entries do
		local src=item.obj
		local dest=map[src]
		dest.__logicalFile,dest.__sourceFile=src.__logicalFile,src.__sourceFile
		for k,v in item.props do
			if type(v)~="function" and not (k=="Source" and src.ClassName=="Script") then
				dest.__props[k]=transfer(v,map)
			end
		end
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
end

function Replication:join(client)
	local server=self.world.server
	-- Visibility at the tail of the queue can differ from delivered replicas under latency.
	client.sent={}
	client.serverToClient,client.clientToServer,client.roots={},{},{}
	pair(client,server.game,client.game)
	local entries={}
	for _,name in roots do
		local src,dest=server.services[name],client.services[name]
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
	if kind=="create" or type(value)=="function" or (key=="Source" and obj.ClassName=="Script") then return end
	for _,client in self.world.clients do
		local entries
		if kind=="parent" and visible(client,obj) then
			local replica=client.serverToClient[obj]
			if client.sent[obj] and not (replica and replica.__destroyed) then
				table.insert(self.queue,{at=self.world.scheduler.now+self.latency,client=client,kind="reparent",obj=obj,key=key})
				continue
			end
			entries=snapshot(client,obj)
		elseif not client.sent[obj] then
			continue
		elseif kind=="parent" or kind=="destroy" then
			client.sent[obj]=nil
			for _,node in obj:_rawDescendants() do client.sent[node]=nil end
		end
		table.insert(self.queue,{at=self.world.scheduler.now+self.latency,client=client,kind=kind,obj=obj,key=key,value=value,entries=entries})
	end
end
local function apply(change)
	local client,obj,kind,key,value=change.client,change.obj,change.kind,change.key,change.value
	if client.removed then return end
	local map=client.serverToClient
	local dest=map[obj]
	if change.entries then
		if not dest or dest.__destroyed then
			materialize(client,change.entries)
			if obj:IsA("Player") then client.services.Players.PlayerAdded:Fire(map[obj]) end
		else dest.Parent=map[key] end
		return
	end
	if not dest or (client.roots[obj] and (kind=="parent" or kind=="destroy")) then return end
	if kind=="reparent" then
		if not dest.__destroyed then dest.Parent=map[key] end
	elseif kind=="parent" or kind=="destroy" then
		if obj:IsA("Player") then client.services.Players.PlayerRemoving:Fire(dest) end
		local nodes=dest:_rawDescendants()
		table.insert(nodes,dest)
		for _,node in nodes do
			local original=client.clientToServer[node]
			if original then map[original],client.clientToServer[node]=nil,nil end
		end
		dest:Destroy()
	elseif kind=="prop" then
		local mapped=transfer(value,map)
		if key=="Character" and obj:IsA("Player") then
			if dest.Character then dest.CharacterRemoving:Fire(dest.Character) end
			dest[key]=mapped
			if mapped then dest.CharacterAdded:Fire(mapped) end
		elseif type(mapped)=="string" and mapped:match("^rbxassetid://") then
			client.ctx.receiving=true
			dest[key]=mapped
			client.ctx.receiving=nil
		else dest[key]=mapped end
	elseif kind=="attr" then dest:SetAttribute(key,transfer(value,map))
	elseif kind=="tag" then
		if value then dest:AddTag(key) else dest:RemoveTag(key) end
	elseif kind=="emit" then dest:Emit(key) end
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

local function route(self,client,remote,toServer,invoke,...)
	assert(client and not client.removed,"Player is not connected")
	local map=if toServer then client.clientToServer else client.serverToClient
	local scheduler=self.world.scheduler
	if not toServer and self.latency==0 and #self.queue>0 then self:flush() end
	local identity=setmetatable({},{__index=function(_,key) return key end})
	local original=transfer(table.pack(...),identity)
	table.insert(self.traffic,{id=#self.traffic+1,t=scheduler.now,dir=if toServer then "C->S" else "S->C",
		player=client.Name,remote=remote:GetFullName(),args=original})
	if invoke then
		local target=assert(map[remote],"Remote is not replicated: "..remote:GetFullName())
		-- Round trip: one latency there, one back. Only a scheduler thread can yield.
		local yieldable=self.latency>0 and coroutine.isyieldable() and coroutine.running()~=nil
		if yieldable then scheduler:wait(self.latency) end
		local args=transfer(original,map)
		local results
		if toServer then
			results=table.pack(assert(target.OnServerInvoke,"OnServerInvoke is not set")(client.serverPlayer,table.unpack(args,1,args.n)))
		else
			results=table.pack(assert(target.OnClientInvoke,"OnClientInvoke is not set")(table.unpack(args,1,args.n)))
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
		if toServer then target.OnServerEvent:Fire(client.serverPlayer,table.unpack(args,1,args.n))
		else target.OnClientEvent:Fire(table.unpack(args,1,args.n)) end
	end
	if self.latency>0 then scheduler:delay(self.latency,deliver) else scheduler:defer(deliver) end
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
