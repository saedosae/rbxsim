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
	return setmetatable({world=world,queue={},head=1,open={},traffic={},trafficTotal=0,latency=world.opts.latencySeconds or world.opts.latency or 0},Replication)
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
	-- References that replicated before the instance they point at: see resolve.
	local waiting=client.pendingRefs and client.pendingRefs[a]
	if waiting then
		client.pendingRefs[a]=nil
		for _,ref in waiting do table.insert(client.arrived,{ref=ref,src=a,dest=b}) end
	end
end
-- What arrived is complete: let the references to it be seen. A character must be in place as well.
local function resolve(client,placed)
	local arrived=client.arrived
	client.arrived={}
	for _,item in arrived do
		local ref=item.ref
		if not placed and ref.key=="Character" then table.insert(client.arrived,item) continue end
		if ref.dest.__destroyed or ref.src.__props[ref.key]~=item.src or ref.dest.__props[ref.key]~=nil then continue end
		if ref.key=="Character" and ref.src:IsA("Player") then setCharacter(ref.dest,item.dest)
		else receive(client.ctx,ref.dest,ref.key,item.dest) end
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
		local away=client.away[obj]
		client.away[obj]=nil
		local item={obj=obj,parent=obj.Parent}
		-- One that comes back before the client took it away only gets what it missed.
		if away and not away.applied then item.missed,item.moved,item.back=away[obj] or {},true,true end
		capture(item)
		table.insert(entries,item)
		for _,child in obj:GetChildren() do add(child) end
	end
	add(root)
	return entries
end
-- What a listener takes out of an unfinished object again was never part of it.
function Replication:_withdraw(client,obj)
	local own=client.placing[obj]
	if not own or own==own.all[1] or own.back or own.all[1].change.queued then return end
	local out={own}
	for _,node in if own.moved then {} else obj:_rawDescendants() do
		local item=client.placing[node]
		if item and item.moved then return end
		if item then table.insert(out,item) end
	end
	for _,item in out do
		item.gone=true
		client.placing[item.obj]=nil
		if not item.moved then client.sent[item.obj]=nil end
	end
	return true
end
-- What leaves an unfinished object takes along what waits with it: things put into it, then its changes.
function Replication:_release(client,obj,host)
	if #self.open==0 or client.placing[obj] then return end
	local nodes,items={},{}
	local function take(node)
		local item=client.placing[node]
		if item and item.all[1].change.queued then item=nil end
		-- It only moves about inside the same one.
		if item and host and item.all==host.all then return end
		if item then
			-- Too tangled to take apart: the unfinished object goes first, as it is.
			if item.back or not (item.moved or self:_withdraw(client,node)) then return self:_sendFirst(client,node) end
			table.insert(items,item)
			if not item.moved then return end
			self:_withdraw(client,node)
		end
		table.insert(nodes,node)
		for _,child in node:GetChildren() do take(child) end
	end
	take(obj)
	local at=self.world.scheduler.now+self.latency
	for _,item in items do
		local change={client=client,kind="reparent",obj=item.obj,key=item.obj.Parent,at=at}
		if not item.moved then change.kind,change.entries="parent",snapshot(client,item.obj) end
		table.insert(self.queue,change)
	end
	for _,open in self.open do
		local writes=open.entries[1].writes
		if open.client~=client or open.queued or not writes or (host and open.entries==host.all) then continue end
		local out={}
		for _,node in nodes do
			if writes[node] then table.move(writes[node],1,#writes[node],#out+1,out) end
			writes[node]=nil
		end
		table.sort(out,function(a,b) return a.n<b.n end)
		for _,change in out do
			change.at=at
			table.insert(self.queue,change)
		end
	end
end
-- Clients follow every move of an object they have. It is nowhere while they lack its new parent.
function Replication:_shift(client,obj,parent)
	table.insert(self.queue,{at=self.world.scheduler.now+self.latency,client=client,kind="reparent",obj=obj,key=parent})
end
-- Changes that wait for an object the client already has. Replayed in the order they were made.
function Replication:_wait(lists,client,kind,obj,key,value)
	self.waits=(self.waits or 0)+1
	lists[obj]=lists[obj] or {}
	table.insert(lists[obj],{n=self.waits,client=client,kind=kind,obj=obj,key=key,value=value,moves=rawget(obj,"__moves")})
end
local apply
local function materialize(client,entries)
	local map=client.serverToClient
	settle(client,entries)
	local all=entries
	entries={}
	for _,item in all do
		if not item.gone then table.insert(entries,item) end
	end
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
		-- The client still has this object, with its own changes: it needs only what it missed.
		if item.moved and not item.created then continue end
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
	-- Client listeners run from here on, so every new object has its values by now.
	local children,moved,arriving={},{},{}
	for _,item in entries do
		arriving[item.obj]=true
		if item.moved then moved[map[item.obj]]=item end
		if not client.roots[item.obj] then
			children[item.parent]=children[item.parent] or {}
			table.insert(children[item.parent],map[item.obj])
		end
	end
	local function attach(parent)
		local home=map[parent]
		for _,dest in children[parent] or {} do
			-- A client listener may have destroyed either by now.
			if dest.__destroyed or dest.Parent==home or (home and home.__destroyed) then continue end
			-- Its new parent can still be inside it, below something else that moved: take that out first.
			local at,inner=home,nil
			while at and at~=dest do
				if moved[at] and at.Parent~=map[moved[at].parent] then inner=at end
				at=at.Parent
			end
			if at and inner then inner.Parent=nil end
			dest.Parent=home
		end
	end
	local built={}
	local function build(obj)
		if built[obj] then return end
		built[obj]=true
		for _,dest in children[obj] or {} do build(client.clientToServer[dest]) end
		attach(obj)
	end
	for i,item in entries do
		if i==1 or client.roots[item.obj] then build(item.obj)
		-- Something can go into what already was inside a moved object.
		elseif not arriving[item.parent] then build(item.parent) end
	end
	-- Added listeners see the object as the server had it: replay what kept objects missed first.
	local waiting={}
	for _,list in entries[1] and entries[1].writes or {} do table.move(list,1,#list,#waiting+1,waiting) end
	for _,item in entries do
		if item.missed and not item.created then table.move(item.missed,1,#item.missed,#waiting+1,waiting) end
	end
	table.sort(waiting,function(a,b) return a.n<b.n end)
	for _,change in waiting do apply(change) end
	resolve(client)
	if entries[1] and not client.roots[entries[1].obj] then attach(entries[1].parent) end
	resolve(client,true)
end

function Replication:join(client)
	local server=self.world.server
	-- Visibility at the tail of the queue can differ from delivered replicas under latency.
	client.sent={}
	-- Objects whose Parent listeners are running; removals under way; instances that references waited for.
	client.placing,client.away,client.arrived={},setmetatable({},{__mode="k"}),{}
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

-- A new object is sent when its Parent listeners are done, or before anything that depends on it.
function Replication:_send(change)
	if change.queued then return end
	change.queued,change.at=true,self.world.scheduler.now+self.latency
	table.insert(self.queue,change)
end
function Replication:_sendFirst(client,obj)
	local item=client.placing[obj]
	if not item then return end
	self:_send(item.all[1].change)
	-- It goes as it is now; what changes from here on follows in order.
	settle(client,item.all)
end
function Replication:_sendOpen()
	local open=self.open
	self.open={}
	for _,change in open do self:_send(change) end
end
function Replication:mutate(kind,obj,key,value)
	if type(value)=="function" or hiddenSource(key,obj) then return end
	local placing
	for _,client in self.world.clients do
		if kind=="placed" then
			local entries=key[client]
			-- One inside another that is being placed goes with that one.
			local change=entries and entries[1].change
			if not change then continue end
			settle(client,entries)
			self:_send(change)
			local at=table.find(self.open,change)
			if at then table.remove(self.open,at) end
			continue
		end
		local entries,away,host
		if kind=="parent" or kind=="destroy" then
			local own,at=client.placing[obj],if kind=="parent" and visible(client,obj) then key else nil
			while at and not host do
				host,at=client.placing[at],at.Parent
				if host and host.all[1].change.queued then host=nil end
			end
			if host and own and own.all==host.all then
				-- It moved again inside the new object.
				local again=table.clone(own)
				own.gone,again.parent=true,key
				client.placing[obj]=again
				table.insert(own.all,again)
				if own.moved then self:_shift(client,obj,key) end
				continue
			end
			self:_withdraw(client,obj)
		end
		if kind=="parent" and visible(client,obj) then
			local replica=client.serverToClient[obj]
			if client.sent[obj] and not (replica and replica.__destroyed) then
				self:_sendFirst(client,obj)
				self:_release(client,obj,host)
				if host and not host.all[1].change.queued then
					if client.placing[obj] then settle(client,{client.placing[obj]}) end
					-- Its state is for a client that lost its replica; settle takes it.
					local item={obj=obj,parent=key,all=host.all,moved=true,changed=true}
					capture(item)
					client.placing[obj]=item
					table.insert(host.all,item)
					self:_shift(client,obj,key)
					continue
				end
				self:_sendFirst(client,key)
				self:_shift(client,obj,key)
				continue
			end
			entries=snapshot(client,obj)
			placing=placing or {}
			placing[client]=entries
			-- What a listener puts into an object that is being placed arrives with it.
			local all=if host then host.all else entries
			for _,item in entries do
				item.all=all
				client.placing[item.obj]=item
				if host then table.insert(all,item) end
			end
			if host then continue end
			self:_sendFirst(client,key)
			entries[1].change={client=client,kind=kind,obj=obj,key=key,entries=entries}
			table.insert(self.open,entries[1].change)
			continue
		elseif not client.sent[obj] then
			away=client.away[obj]
			if away and not away.applied and kind~="parent" and kind~="destroy" and kind~="emit" then
				self:_wait(away,client,kind,obj,key,value)
			end
			continue
		elseif kind=="parent" or kind=="destroy" then
			away={}
			self:_sendFirst(client,obj)
			self:_release(client,obj)
			local nodes=obj:_rawDescendants()
			table.insert(nodes,obj)
			for _,node in nodes do
				self:_sendFirst(client,node)
				if client.placing[node] then settle(client,{client.placing[node]}) end
				client.sent[node],client.away[node]=nil,away
			end
		elseif #self.open>0 then
			local at,item=obj,nil
			while at and not item do item,at=client.placing[at],at.Parent end
			if item and item.moved and not item.all[1].change.queued then
				-- The client has this object already: replay its changes once it is in its new place.
				item.changed=true
				local first=item.all[1]
				first.writes=first.writes or {}
				self:_wait(first.writes,client,kind,obj,key,value)
				continue
			elseif item and not item.moved and item.obj==obj then
				if kind~="emit" then
					item.changed=true
					continue
				end
				self:_sendFirst(client,obj)
			end
		end
		table.insert(self.queue,{at=self.world.scheduler.now+self.latency,client=client,kind=kind,obj=obj,key=key,value=value,away=away,moves=rawget(obj,"__moves")})
	end
	return placing
end
function apply(change)
	local client,obj,kind,key,value=change.client,change.obj,change.kind,change.key,change.value
	if client.removed then return end
	local map=client.serverToClient
	local dest=map[obj]
	if change.entries then
		materialize(client,change.entries)
		if map[obj]~=dest and obj:IsA("Player") then client.services.Players.PlayerAdded:Fire(map[obj]) end
		return
	end
	if change.away then
		table.clear(change.away)
		change.away.applied=true
	end
	if not dest or (client.roots[obj] and (kind=="parent" or kind=="destroy")) then return end
	if kind=="reparent" then
		local home=map[key]
		local at=if home and home:IsDescendantOf(dest) then home else nil
		while at and at~=dest do
			-- Its new parent is still inside it, below something that is on its way out: take that out first.
			local original,up=client.clientToServer[at],at.Parent
			if original and client.clientToServer[up]~=original.Parent then at.Parent=nil break end
			at=up
		end
		if not dest.__destroyed then dest.Parent=home end
	elseif kind=="parent" or kind=="destroy" then
		if obj:IsA("Player") then client.services.Players.PlayerRemoving:Fire(dest) end
		local nodes=dest:_rawDescendants()
		table.insert(nodes,1,dest)
		-- What the server has sent again since is on its way back: take it out and keep it, with
		-- whatever this client put inside.
		local kept={}
		for _,node in nodes do
			local original=client.clientToServer[node]
			if original and client.sent[original] then kept[node]=true
			elseif original then map[original],client.clientToServer[node]=nil,nil
			elseif kept[node.Parent] then kept[node]="local" end
		end
		-- One by one: they may come back nested the other way round.
		for _,node in nodes do
			-- What is still in its parent on the server stays there, as nothing else would put it back.
			local original,home=client.clientToServer[node],client.clientToServer[node.Parent]
			if kept[node]==true and not (kept[node.Parent] and home and original.Parent==home) then node.Parent=nil end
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
	self:_sendOpen()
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

function Replication:flush(keepOpen)
	if not keepOpen then self:_sendOpen() end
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
	if not toServer and self.latency==0 and (#self.queue>0 or #self.open>0) then
		-- An event is delivered later; only an invocation needs unfinished objects now.
		self:flush(not invoke)
	end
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
