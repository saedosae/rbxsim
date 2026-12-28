local r=require("@lune/roblox")
local serde=require("@lune/serde")
local Json=require("../core/Json")
local Instance=require("../core/Instance")
local Signal=require("../core/Signal")
local D=require("../core/Datatypes")
local Types=require("../core/Types")
local TextMetrics=require("./TextMetrics")
local MeshLoader=require("./MeshLoader")
local V,V2,CF,E=D.Vector3,D.Vector2,D.CFrame,D.Enum
local Services={}
local serviceNames="Workspace ReplicatedFirst ReplicatedStorage ServerScriptService ServerStorage StarterGui StarterPack StarterPlayer Lighting SoundService RunService Players CollectionService TweenService UserInputService ContextActionService GuiService Debris PhysicsService HttpService EncodingService TextService DataStoreService MemoryStoreService MarketplaceService TeleportService AssetService InsertService ContentProvider GroupService PolicyService BadgeService AnalyticsService UserService Stats ScriptContext AvatarEditorService MessagingService PathfindingService HapticService GamepadService"
local base64Alphabet="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local base64Values={}
for i=1,#base64Alphabet do base64Values[string.byte(base64Alphabet,i)]=i-1 end

local function base64Encode(_,input)
	local len=buffer.len(input)
	local out=buffer.create(math.ceil(len/3)*4)
	local offset=0
	for i=0,len-1,3 do
		local a=buffer.readu8(input,i)
		local b=if i+1<len then buffer.readu8(input,i+1) else 0
		local c=if i+2<len then buffer.readu8(input,i+2) else 0
		buffer.writeu8(out,offset,string.byte(base64Alphabet,math.floor(a/4)+1))
		buffer.writeu8(out,offset+1,string.byte(base64Alphabet,(a%4)*16+math.floor(b/16)+1))
		buffer.writeu8(out,offset+2,if i+1<len then string.byte(base64Alphabet,(b%16)*4+math.floor(c/64)+1) else 61)
		buffer.writeu8(out,offset+3,if i+2<len then string.byte(base64Alphabet,c%64+1) else 61)
		offset+=4
	end
	return out
end

local function base64Decode(_,input)
	local len=buffer.len(input)
	assert(len%4==0,"Invalid Base64 data")
	local padding=0
	if len>0 and buffer.readu8(input,len-1)==61 then
		padding=if buffer.readu8(input,len-2)==61 then 2 else 1
	end
	local size=len/4*3-padding
	local out=buffer.create(size)
	local offset=0
	for i=0,len-1,4 do
		local a,b=base64Values[buffer.readu8(input,i)],base64Values[buffer.readu8(input,i+1)]
		local c,d=base64Values[buffer.readu8(input,i+2)],base64Values[buffer.readu8(input,i+3)]
		local bytes=math.min(3,size-offset)
		assert(a and b and (if bytes==1 then b%16==0 else c and (if bytes==2 then c%4==0 else d)),"Invalid Base64 data")
		buffer.writeu8(out,offset,a*4+math.floor(b/16))
		if bytes>=2 then buffer.writeu8(out,offset+1,(b%16)*16+math.floor(c/4)) end
		if bytes==3 then buffer.writeu8(out,offset+2,(c%4)*64+d) end
		offset+=3
	end
	return out
end
local keyStrings={Space=" ",Zero="0",One="1",Two="2",Three="3",Four="4",Five="5",Six="6",Seven="7",Eight="8",Nine="9",
	Return="\n",Tab="\t",Unknown=""}
-- Gamepad KeyCodes and the platform strings Roblox reports for PlayStation pads.
local gamepadKeys={ButtonA=true,ButtonB=true,ButtonX=true,ButtonY=true,ButtonL1=true,ButtonR1=true,ButtonL2=true,ButtonR2=true,
	ButtonL3=true,ButtonR3=true,ButtonStart=true,ButtonSelect=true,DPadLeft=true,DPadRight=true,DPadUp=true,DPadDown=true,
	Thumbstick1=true,Thumbstick2=true}
local playStationStrings={ButtonA="ButtonCross",ButtonB="ButtonCircle",ButtonX="ButtonSquare",ButtonY="ButtonTriangle",
	ButtonStart="ButtonOptions",ButtonSelect="ButtonTouchpad"}
local glyphProfiles={xbox=true,ps5=true,ps4=true,switch=true}
local hapticMotors={Large=true,Small=true,LeftTrigger=true,RightTrigger=true}
Services.gamepadKeys=gamepadKeys

-- Accepts Enum.UserInputType.GamepadN, "GamepadN" or N; returns N (default 1).
function Services.padNumber(pad)
	if pad==nil then return 1 end
	if type(pad)=="number" then return math.floor(pad) end
	local n=tonumber(tostring(pad):match("Gamepad(%d+)$"))
	return n or 1
end
function Services.padState(ctx,n)
	local pads=ctx.padState
	if not pads[n] then
		pads[n]={sticks={Thumbstick1=V2.zero,Thumbstick2=V2.zero},triggers={ButtonL2=0,ButtonR2=0},buttons={}}
	end
	return pads[n]
end
local function connectedList(ctx)
	local out={}
	for n in ctx.connectedPads do table.insert(out,n) end
	table.sort(out)
	return out
end
Services.connectedPads=connectedList

-- Shared selection rule: selectable, visible all the way up, and on an enabled LayerCollector.
function Services.isGuiSelectable(obj)
	if not obj or not obj:IsA("GuiObject") or obj.Visible==false then return false end
	local flag=obj:_rawGet("Selectable")
	-- Only buttons and text boxes are Selectable by default.
	if obj:IsA("GuiButton") or obj:IsA("TextBox") then
		if flag==false then return false end
	elseif flag~=true then return false end
	local node=obj.Parent
	while node do
		if node:IsA("GuiObject") then
			if node.Visible==false then return false end
		elseif node:IsA("LayerCollector") then
			return node.Enabled~=false
		end
		node=node.Parent
	end
	return true
end

-- A real Instance, so drag code can use input.Changed. Not charged to the game's instance budget.
function Services.inputObject(ctx,kind,key,state,position,delta)
	local obj=Instance.new("InputObject",{scheduler=ctx.scheduler,signalBehavior=ctx.signalBehavior,vmId=ctx.vmId})
	local props=obj.__props
	props.UserInputType,props.KeyCode,props.UserInputState,props.Position,props.Delta=kind,key or E.KeyCode.Unknown,state,position,delta
	return obj
end

local function create(ctx,class,parent,name)
	local obj=Instance.new(class,ctx)
	obj.Name=name or class
	obj.Parent=parent
	return obj
end
local function events(obj,names)
	for name in names:gmatch("%S+") do
		obj.__signals[name]=Signal.new(name,obj.__ctx.scheduler,obj.__ctx.signalBehavior=="Deferred")
	end
end
local function copy(t)
	if type(t)~="table" then return t end
	local out={}
	for k,v in t do out[k]=copy(v) end
	return out
end
-- What survives JSON, for HttpService and DataStores: arrays win over mixed-in keys, other
-- keys become strings. reject(value) handles anything JSON cannot hold.
local function jsonShape(value,reject,open)
	if type(value)~="table" then
		if type(value)=="number" or type(value)=="boolean" or value==nil then return value end
		if type(value)=="string" and utf8.len(value) then return value end
		return reject(value)
	end
	if D.scriptType(value)~="table" then return reject(value) end
	open=open or {}
	assert(not open[value],"tables cannot be cyclic")
	open[value]=true
	local out={}
	if rawget(value,1)~=nil or next(value)==nil then
		Json.array(out)
		for i,v in ipairs(value) do out[i]=jsonShape(v,reject,open) end
	else
		for k,v in next,value do out[tostring(k)]=jsonShape(v,reject,open) end
	end
	open[value]=nil
	return out
end
local function regionSize(region)
	if type(region)=="table" or D.typeof(region)=="Region3" then
		local size=region.Size
		if D.typeof(size)=="Vector3" then return size end
	end
end
local function pages(items,size)
	local first=1
	size=size or 50
	assert(size>=1 and size<=100,"107: PageSize must be between 1 and 100")
	local page={IsFinished=#items<=size}
	function page:GetCurrentPage()
		local out={}
		for i=first,math.min(first+size-1,#items) do table.insert(out,items[i]) end
		return out
	end
	function page:AdvanceToNextPageAsync()
		if self.IsFinished then return end
		first+=size
		self.IsFinished=first+size>#items
	end
	return page
end
local function fault(faults,name)
	for pattern,msg in faults do
		if name:find(pattern,1,true) then return tostring(msg) end
		local ok,matched=pcall(string.match,name,pattern)
		if ok and matched then return tostring(msg) end
	end
end

local function storage(s,world)
	local function store(kind,name,scope)
		local id=kind.."/"..name.."/"..(scope or "global")
		if world.stores[id] then return world.stores[id] end
		local data,expiry,sortKeys,meta={},{},{},{}
		local obj={Name=name}
		world.stores[id]=obj
		local memory=kind=="SortedMap" or kind=="HashMap"
		local function keyName(key)
			if type(key)=="number" then key=tostring(key) end
			if type(key)~="string" then error("Argument 1 missing or nil: key must be a string",3) end
			if not memory then
				if key=="" then error("101: Key name can't be empty.",3) end
				if #key>50 then error("102: Key name exceeds the 50 character limit.",3) end
			end
			return key
		end
		local function cannotStore(value)
			if type(value)=="buffer" then return value end
			error("104: Cannot store "..D.scriptTypeof(value).." in data store. Data stores can only accept valid UTF-8 characters.",0)
		end
		local function storable(value)
			if memory then return copy(value) end
			if value==nil then error("Argument 2 missing or nil",0) end
			if kind=="OrderedDataStore" and (type(value)~="number" or value%1~=0) then
				error("103: OrderedDataStore only accepts integer values, got "..tostring(value),0)
			end
			return jsonShape(value,cannotStore)
		end
		local function keyInfo(key)
			local m=meta[key]
			if not m then return nil end
			return {Version=m.version,CreatedTime=m.created,UpdatedTime=m.updated,
				GetUserIds=function() return table.clone(m.userIds) end,GetMetadata=function() return copy(m.metadata) end}
		end
		local function check(key)
			local problem=fault(world.storeFaults,name)
			if problem then error(problem,3) end
			if expiry[key] and expiry[key]<=world.scheduler.now then data[key],expiry[key],sortKeys[key]=nil,nil,nil end
		end
		function obj:GetAsync(key)
			key=keyName(key)
			check(key)
			if memory then return copy(data[key]),sortKeys[key] end
			return copy(data[key]),keyInfo(key)
		end
		-- Third and fourth arguments: expiration and sort key for memory stores, user IDs for data stores.
		function obj:SetAsync(key,value,ttl,sortKey)
			key=keyName(key)
			check(key)
			data[key]=storable(value)
			if memory then
				expiry[key]=ttl and world.scheduler.now+ttl
				sortKeys[key]=sortKey
				return tostring(world.scheduler.now)
			end
			world.storeVersion=(world.storeVersion or 0)+1
			local now=math.floor(world.scheduler:unixNow()*1000)
			meta[key]={version=string.format("%016X",world.storeVersion),created=if meta[key] then meta[key].created else now,updated=now,
				userIds=if type(ttl)=="table" then table.clone(ttl) else {},metadata={}}
			return meta[key].version
		end
		function obj:UpdateAsync(key,transform,ttl)
			key=keyName(key)
			-- The callback may run again on a conflict, so Roblox forbids yielding in it.
			local thread=coroutine.create(transform)
			local result=table.pack(coroutine.resume(thread,self:GetAsync(key)))
			if not result[1] then error(result[2],0) end
			if coroutine.status(thread)=="suspended" then
				world.scheduler:cancel(thread)
				error("UpdateAsync: Callbacks cannot yield",0)
			end
			local value,extra=result[2],result[3]
			if value==nil then return nil end
			self:SetAsync(key,value,if memory then ttl else extra,extra)
			if memory then return value,extra end
			return self:GetAsync(key)
		end
		function obj:IncrementAsync(key,delta)
			delta=delta or 1
			assert(type(delta)=="number" and delta%1==0,"103: IncrementAsync delta must be an integer")
			return self:UpdateAsync(key,function(old)
				assert(old==nil or (type(old)=="number" and old%1==0),"103: IncrementAsync needs an integer value")
				return (old or 0)+delta
			end)
		end
		function obj:RemoveAsync(key)
			key=keyName(key)
			local old,info=self:GetAsync(key)
			data[key],expiry[key],sortKeys[key],meta[key]=nil,nil,nil,nil
			return old,info
		end
		function obj:ListKeysAsync(prefix,size)
			check("")
			local items={}
			for k in data do
				check(k)
				if data[k]~=nil and tostring(k):sub(1,#(prefix or ""))==(prefix or "") then table.insert(items,{KeyName=k}) end
			end
			table.sort(items,function(a,b) return a.KeyName<b.KeyName end)
			return pages(items,size)
		end
		local function ordered(asc,min,max)
			check("")
			local items={}
			for key,v in data do
				check(key)
				local rank=if memory then sortKeys[key] or key else v
				if data[key]~=nil and (not min or rank>=min) and (not max or rank<=max) then
					table.insert(items,{key=key,value=copy(v),sortKey=sortKeys[key]})
				end
			end
			table.sort(items,function(a,b)
				local x,y=a.sortKey or (if memory then a.key else a.value),b.sortKey or (if memory then b.key else b.value)
				if x==y then return a.key<b.key end
				return if asc then x<y else x>y
			end)
			return items
		end
		function obj:GetSortedAsync(asc,size,min,max) return pages(ordered(asc,min,max),size) end
		function obj:GetRangeAsync(direction,count,lower,upper)
			local out={}
			for _,entry in ordered(tostring(direction):find("Descending")==nil) do
				local key=entry.sortKey or entry.key
				if (not lower or key>(lower.sortKey or lower.key)) and (not upper or key<(upper.sortKey or upper.key)) then
					table.insert(out,entry)
					if #out>=count then break end
				end
			end
			return out
		end
		function obj:ListItemsAsync(size) return pages(ordered(true),size) end
		-- Call the unwrapped implementation internally so UpdateAsync logs once.
		if not memory then
			local public={Name=name}
			for op,method in obj do
				if type(method)~="function" then continue end
				public[op]=function(_,...)
					local key=if op=="GetSortedAsync" or op=="ListItemsAsync" then nil else ...
					local entry={store=name,op=op,key=key,t=world.scheduler.now}
					table.insert(world.datastoreLog,entry)
					local result=table.pack(pcall(method,obj,...))
					entry.ok=result[1]
					if not entry.ok then
						entry.error=tostring(result[2])
						error(result[2],0)
					end
					return table.unpack(result,2,result.n)
				end
			end
			world.stores[id]=public
			return public
		end
		return obj
	end
	for _,kind in {"DataStore","OrderedDataStore","SortedMap","HashMap"} do
		local target=if kind:find("DataStore") then s.DataStoreService else s.MemoryStoreService
		target["Get"..kind]=function(self,name,scope)
			if self.__ctx.vmRole=="client" then error(self.ClassName.." can't be accessed from the client",2) end
			return store(kind,name,scope)
		end
	end
	function s.DataStoreService:GetGlobalDataStore() return self:GetDataStore("global") end
	function s.DataStoreService:GetRequestBudgetForRequestType() return 60+40*#world.clients end
	function s.DataStoreService:setDataStoreFault(pattern,msg) world.storeFaults[pattern]=msg end
	function s.MemoryStoreService:GetQueue(name,invisibility)
		local key="queue/"..name
		if world.stores[key] then return world.stores[key] end
		local queue,items,token={},{},0
		world.stores[key]=queue
		function queue:AddAsync(value,ttl,priority)
			local i=#items+1
			while i>1 and items[i-1].priority<(priority or 0) do i-=1 end
			table.insert(items,i,{value=copy(value),expires=world.scheduler.now+ttl,priority=priority or 0,visible=0})
		end
		function queue:ReadAsync(count,all)
			local now=world.scheduler.now
			local picked,out={},{}
			for i=#items,1,-1 do if items[i].expires<=now then table.remove(items,i) end end
			for _,item in items do
				if item.visible<=now then table.insert(picked,item) end
				if #picked==count then break end
			end
			if all and #picked<count then return {} end
			token+=1
			for _,item in picked do
				item.visible,item.id=now+(invisibility or 30),tostring(token)
				table.insert(out,copy(item.value))
			end
			return out,tostring(token)
		end
		function queue:RemoveAsync(id)
			for i=#items,1,-1 do if items[i].id==id then table.remove(items,i) end end
		end
		return queue
	end
end

function Services.asset(ctx,api,id,batch)
	local w=ctx.world
	local name=tostring(id)
	local err=fault(w.assetFaults,name)
	if err and err~="AssetDelivery403InvalidPermission" then err="AssetDelivery403InvalidPermission: "..err end
	w.profiler.assetCalls+=1
	table.insert(w.assetLog,{t=w.scheduler.now,vm=ctx.vmId,api=api,assetId=name,batchSize=batch or 1,ok=not err,error=err})
	if err then error(err,3) end
end
local function assetId(value)
	if D.typeof(value)=="Content" then return value.Uri or tostring(value) end
	return value
end

local function assets(s,ctx)
	function s.PathfindingService:CreatePath(_agentParams)
		local path={Status=D.Enum.PathStatus.NoPath, Blocked=Signal.new("Blocked",ctx.scheduler)}
		local points={}
		function path:ComputeAsync(startPos,endPos)
			local walk=D.Enum.PathWaypointAction.Walk
			points={{Position=startPos,Action=walk},{Position=endPos,Action=walk}}
			self.Status=D.Enum.PathStatus.Success
		end
		function path:GetWaypoints() return table.clone(points) end
		return path
	end
	function s.AssetService:CreateEditableMeshAsync(content,...)
		Services.asset(ctx,"CreateEditableMeshAsync",assetId(content))
		return self:CreateEditableMesh()
	end
	function s.AssetService:CreateSurfaceAppearance(...)
		return Instance.new("SurfaceAppearance",ctx)
	end
	function s.AssetService:CreateSurfaceAppearanceAsync(...)
		return self:CreateSurfaceAppearance(...)
	end
	function s.AssetService:CreateMeshPartAsync(id)
		local sourceObj = if D.typeof(id)=="Content" then id.Object else nil
		local resolved=assetId(id)
		Services.asset(ctx,"CreateMeshPartAsync",resolved)
		local mesh=Instance.new("MeshPart",ctx)
		mesh:_rawSet("MeshId",resolved,true)
		if sourceObj then
			mesh.__contentObject=sourceObj
			if type(sourceObj)=="table" and sourceObj.__owners then
				sourceObj.__owners[mesh]=true
			end
		end
		MeshLoader.adopt(mesh,sourceObj)
		return mesh
	end
	function s.AssetService:CreateEditableMesh()
		local owners=setmetatable({},{__mode="k"})
		local mesh={ClassName="EditableMesh",vertices={},faces={},__owners=owners}
		local function notify()
			for part in owners do
				if not part.__destroyed and part.__ctx and part.__ctx.onReplicate then
					part.__ctx.onReplicate(part,"editable","EditableMesh",mesh)
				end
			end
		end
		function mesh:AddVertex(v) table.insert(self.vertices,v) notify() return #self.vertices end
		function mesh:AddTriangle(a,b,c) table.insert(self.faces,{a,b,c}) notify() return #self.faces end
		function mesh:GetPosition(id) return self.vertices[id] end
		function mesh:SetPosition(id,v) self.vertices[id]=v notify() end
		function mesh:GetFaceVertices(id) return self.faces[id] end
		for _,key in {"vertices","faces"} do
			mesh[if key=="faces" then "GetFaces" else "GetVertices"]=function()
				local ids={}
				for i in mesh[key] do table.insert(ids,i) end
				return ids
			end
		end
		return mesh
	end
	function s.AssetService:CreateEditableImage(options)
		local size=(options or {}).Size or V2.new(512,512)
		local image={ClassName="EditableImage",Size=size,pixels=buffer.create(size.X*size.Y*4)}
		local function transfer(pos,area,pixels,read)
			assert(pos.X>=0 and pos.Y>=0 and pos.X+area.X<=size.X and pos.Y+area.Y<=size.Y,"pixel bounds")
			for y=0,area.Y-1 do
				local i,j=((pos.Y+y)*size.X+pos.X)*4,y*area.X*4
				if read then buffer.copy(pixels,j,image.pixels,i,area.X*4)
				else buffer.copy(image.pixels,i,pixels,j,area.X*4) end
			end
			return pixels
		end
		function image:WritePixelsBuffer(pos,area,pixels) transfer(pos,area,pixels,false) end
		function image:ReadPixelsBuffer(pos,area) return transfer(pos,area,buffer.create(area.X*area.Y*4),true) end
		return image
	end
	function s.InsertService:LoadAsset(id)
		Services.asset(ctx,"LoadAsset",id)
		local model=Instance.new("Model",ctx)
		create(ctx,"Part",model)
		return model
	end
	s.ContentProvider.RequestQueueSize=0
	function s.ContentProvider:PreloadAsync(items,callback)
		local firstError
		for _,item in items do
			local id=item
			if D.typeof(item)=="Instance" then
				for _,key in {"Image","SoundId","MeshId","Texture","AnimationId"} do
					if item:_rawGet(key) then id=item:_rawGet(key) break end
				end
			end
			local ok,err=pcall(Services.asset,ctx,"PreloadAsync",id,#items)
			if not ok then firstError=firstError or err end
			if callback then callback(tostring(id),if ok then E.AssetFetchStatus.Success else E.AssetFetchStatus.Failure) end
		end
		if firstError then error(firstError) end
	end
end

function Services.character(ctx,name,opts)
	local starter=ctx.vm and ctx.vm.services and ctx.vm.services.StarterPlayer
	local template=starter and starter:FindFirstChild("StarterCharacter")
	local spawn=ctx.workspace:FindFirstChildWhichIsA("SpawnLocation",true)
	local origin=if spawn then spawn.Position+V.new(0,spawn.Size.Y/2+3,0) else V.new(0,3,0)
	if template and template:IsA("Model") and not (opts and opts.rigType) and template:FindFirstChildWhichIsA("BasePart",true) then
		local clone=template:Clone()
		if clone then
			clone.Name=name or "Character"
			local hrp=clone:FindFirstChild("HumanoidRootPart") or clone.PrimaryPart or clone:FindFirstChildWhichIsA("BasePart",true)
			if clone.PrimaryPart==nil and hrp then clone.PrimaryPart=hrp end
			local hum=clone:FindFirstChildOfClass("Humanoid") or create(ctx,"Humanoid",clone)
			if hrp then hum.RootPart=hrp end
			if not hum:FindFirstChildOfClass("Animator") then create(ctx,"Animator",hum) end
			local pivot=clone:GetPivot()
			clone:PivotTo(CF.new(origin)*pivot.Rotation)
			return clone
		end
	end
	local templateHum=template and template:FindFirstChildOfClass("Humanoid")
	local templateType=templateHum and templateHum.RigType
	if template and template:FindFirstChild("UpperTorso") and template:FindFirstChild("LowerTorso") then
		templateType=E.HumanoidRigType.R15
	end
	local rigType=(opts and opts.rigType) or templateType or (starter and starter.HumanoidRigType)
	local r15=rigType=="R15" or rigType==E.HumanoidRigType.R15
	local model=create(ctx,"Model",nil,name or "Character")
	local offsets={}
	local function part(label,size,offset)
		local p=create(ctx,"Part",model,label)
		offsets[p]=offset
		p.Size,p.Position,p.Anchored=size,origin+offset,true
		return p
	end
	local root=part("HumanoidRootPart",V.new(2,2,1),V.zero)
	root.Transparency,root.CanCollide=1,false
	model.PrimaryPart=root
	local torso=if r15 then nil else part("Torso",V.new(2,2,1),V.zero)
	local function joint(label,a,b,pivot)
		local m=create(ctx,"Motor6D",if r15 then b else a,label)
		m.Part0,m.Part1=a,b
		m.C0,m.C1=CF.new(pivot),CF.new(offsets[a]+pivot-offsets[b])
		return m
	end
	local function attach(host,label,cf)
		local a=create(ctx,"Attachment",host,label)
		a.CFrame=cf
		return a
	end
	attach(root,"RootAttachment",CF.identity)
	local head=if r15 then part("Head",V.one*1.2,V.new(0,1.6,0)) else part("Head",V.new(2,1,1),V.new(0,1.5,0))
	local face=create(ctx,"Decal",head,"face")
	face.Face=E.NormalId.Front
	attach(head,"HairAttachment",CF.new(0,0.6,0))
	attach(head,"HatAttachment",CF.new(0,0.6,0))
	attach(head,"FaceFrontAttachment",CF.new(0,0,-0.6))
	attach(head,"FaceCenterAttachment",CF.identity)
	if r15 then
		local function bind(label,a,b,pivot)
			local motor=joint(label,a,b,pivot)
			attach(a,label.."RigAttachment",motor.C0)
			attach(b,label.."RigAttachment",motor.C1)
		end
		local lower=part("LowerTorso",V.new(2,.4,1),V.new(0,-.8,0))
		local upper=part("UpperTorso",V.new(2,1.6,1),V.new(0,.2,0))
		bind("Root",root,lower,-V.yAxis)
		bind("Waist",lower,upper,V.new(0,.2,0))
		bind("Neck",upper,head,V.new(0,.8,0))
		attach(upper,"NeckAttachment",CF.new(0,.8,0))
		attach(upper,"BodyFrontAttachment",CF.new(0,0,-.5))
		attach(upper,"BodyBackAttachment",CF.new(0,0,.5))
		attach(lower,"WaistFrontAttachment",CF.new(0,0,-.5))
		attach(lower,"WaistCenterAttachment",CF.identity)
		attach(lower,"WaistBackAttachment",CF.new(0,0,.5))
		for side,sign in {Left=-1,Right=1} do
			local arm=part(side.."UpperArm",V.new(1,1.1687,1),V.new(1.5*sign,.3687,0))
			local forearm=part(side.."LowerArm",V.new(1,1.0519,1),V.new(1.5*sign,-.2241,0))
			local hand=part(side.."Hand",V.new(1,.3,1),V.new(1.5*sign,-.85,0))
			local thigh=part(side.."UpperLeg",V.new(1,1.2166,1),V.new(.5*sign,-1.4208,0))
			local shin=part(side.."LowerLeg",V.new(1,1.1931,1),V.new(.5*sign,-2.2009,0))
			local foot=part(side.."Foot",V.new(1,.3,1),V.new(.5*sign,-2.85,0))
			bind(side.."Shoulder",upper,arm,V.new(sign,.563,0))
			bind(side.."Elbow",arm,forearm,V.new(0,-.3341,0))
			bind(side.."Wrist",forearm,hand,V.new(0,-.5009,0))
			bind(side.."Hip",lower,thigh,V.new(.5*sign,-.2,0))
			bind(side.."Knee",thigh,shin,V.new(0,-.401,0))
			bind(side.."Ankle",shin,foot,V.new(0,-.5472,0))
			attach(upper,side.."CollarAttachment",CF.new(sign,.8,0))
			attach(arm,side.."ShoulderAttachment",CF.new(0,.58,0))
			attach(hand,side.."GripAttachment",CF.Angles(-math.pi/2,0,0))
			attach(foot,side.."FootAttachment",CF.new(0,-.15,0))
		end
		local hum=create(ctx,"Humanoid",model)
		hum.RigType,hum.RootPart,hum.HipHeight=E.HumanoidRigType.R15,root,2
		create(ctx,"Animator",hum)
		return model
	end
	attach(torso,"NeckAttachment",CF.new(0,1,0))
	attach(torso,"BodyFrontAttachment",CF.new(0,0,-0.5))
	attach(torso,"BodyBackAttachment",CF.new(0,0,0.5))
	attach(torso,"LeftCollarAttachment",CF.new(-1,1,0))
	attach(torso,"RightCollarAttachment",CF.new(1,1,0))
	attach(torso,"WaistFrontAttachment",CF.new(0,-1,-0.5))
	attach(torso,"WaistCenterAttachment",CF.new(0,-1,0))
	attach(torso,"WaistBackAttachment",CF.new(0,-1,0.5))
	joint("RootJoint",root,torso,V.zero)
	joint("Neck",torso,head,V.yAxis)
	for side,sign in {Left=-1,Right=1} do
		local arm=part(side.." Arm",V.new(1,2,1),V.new(1.5*sign,0,0))
		local leg=part(side.." Leg",V.new(1,2,1),V.new(.5*sign,-2,0))
		attach(arm,side.."ShoulderAttachment",CF.new(0,1,0))
		attach(arm,side.."GripAttachment",CF.new(0,-1,0)*CF.Angles(-math.pi/2,0,0))
		attach(leg,side.."FootAttachment",CF.new(0,-1,0))
		joint(side.." Shoulder",torso,arm,V.new(sign,.5,0))
		joint(side.." Hip",torso,leg,V.new(.5*sign,-1,0))
	end
	local hum=create(ctx,"Humanoid",model)
	hum.RigType,hum.RootPart=E.HumanoidRigType.R6,root
	create(ctx,"Animator",hum)
	return model
end

local function platform(s,ctx,w)
	local http=s.HttpService
	function http:JSONDecode(str) return serde.decode("json",str) end
	-- NaN encodes as null, which is what values JSON cannot hold turn into.
	function http:JSONEncode(obj) return Json.encode(jsonShape(obj,function() return 0/0 end)) end
	function http:GenerateGUID(braces)
		local id=string.gsub("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx","[xy]",function(c)
			return string.format("%x",if c=="y" then w.random:NextInteger(8,11) else w.random:NextInteger(0,15))
		end)
		return if braces==false then id else "{"..id.."}"
	end
	function http:UrlEncode(str) return (str:gsub("[^%w%-_%.~]",function(c) return string.format("%%%02X",string.byte(c)) end)) end
	function http:RequestAsync(request)
		if w.opts.httpHandler then return w.opts.httpHandler(request) end
		return {Success=false,StatusCode=403,StatusMessage="HTTP disabled in rbxsim",Body="",Headers={}}
	end
	function http:GetAsync(url)
		local res=self:RequestAsync({Url=url,Method="GET"})
		assert(res.Success,res.StatusMessage)
		return res.Body
	end
	function http:PostAsync(url,body)
		local res=self:RequestAsync({Url=url,Method="POST",Body=body})
		assert(res.Success,res.StatusMessage)
		return res.Body
	end
	function s.TextService:GetTextSize(text,size,font,bounds)
		local limit=if bounds and bounds.X>0 then bounds.X else nil
		if font==E.Font.SourceSansItalic then font=E.Font.SourceSans end -- Studio measures it as upright
		local laid=TextMetrics.layout(TextMetrics.face(font),text,size,limit)
		return V2.new(laid.width,laid.height)
	end
	function s.TextService:GetTextBoundsAsync(p) return self:GetTextSize(p.Text,p.Size,p.Font,V2.new(p.Width or 0,0)) end
	function s.TextService:FilterStringAsync(str)
		local function text() return str end
		return {GetChatForUserAsync=text,GetNonChatStringForBroadcastAsync=text,GetNonChatStringForUserAsync=text}
	end
	local market=s.MarketplaceService
	market.ProcessReceipt=function() return E.ProductPurchaseDecision.NotProcessedYet end
	events(market,"PromptGamePassPurchaseFinished PromptProductPurchaseFinished")
	function market:grantGamePass(uid,id) w.passes[uid..":"..id]=true end
	function market:UserOwnsGamePassAsync(uid,id) return w.passes[uid..":"..id]==true end
	function market:PlayerOwnsAsset() return false end
	function market:GetProductInfo(id) return {AssetId=id,ProductId=id,Name="Product "..id,PriceInRobux=0} end
	market.GetProductInfoAsync=market.GetProductInfo
	function market:PromptGamePassPurchase(player,id) self.PromptGamePassPurchaseFinished:Fire(player,id,self:UserOwnsGamePassAsync(player.UserId,id)) end
	function market:PromptProductPurchase(player,id) self.PromptProductPurchaseFinished:Fire(player.UserId,id,false) end
	function market:simulateReceipt(player,id)
		local process=w.server.services.MarketplaceService:_rawGet("ProcessReceipt")
		if not process then return E.ProductPurchaseDecision.NotProcessedYet end
		local result=process({PlayerId=player.UserId,ProductId=id,PurchaseId=http:GenerateGUID(false),CurrencySpent=0,PlaceIdWherePurchased=ctx.game.PlaceId})
		self.PromptProductPurchaseFinished:Fire(player.UserId,id,result==E.ProductPurchaseDecision.PurchaseGranted)
		return result
	end
	function s.TeleportService:setTeleportData(data) w.teleportData=data end
	function s.TeleportService:GetLocalPlayerTeleportData() return copy(w.teleportData) end
	function s.TeleportService:Teleport(place,player,data) w.lastTeleport={placeId=place,players={player},data=data} end
	function s.TeleportService:TeleportAsync(place,players,options) w.lastTeleport={placeId=place,players=players,options=options} return {} end
	events(s.TeleportService,"TeleportInitFailed")
	function s.TeleportService:ReserveServer(placeId)
		w.reservedServers=(w.reservedServers or 0)+1
		local suffix=tostring(placeId).."-"..w.reservedServers
		return "rbxsim-access-"..suffix,"rbxsim-private-"..suffix
	end
	events(s.AvatarEditorService,"PromptSetFavoriteCompleted")
	function s.AvatarEditorService:PromptSetFavorite(_assetId,_assetType,_isFavorite)
		self.PromptSetFavoriteCompleted:Fire(E.AvatarPromptResult.Success)
	end
	function s.MessagingService:SubscribeAsync(topic,callback)
		assert(type(callback)=="function","MessagingService callback must be a function")
		w.messagingTopics=w.messagingTopics or {}
		local subscriptions=w.messagingTopics[topic] or {}
		w.messagingTopics[topic]=subscriptions
		local subscription={fn=callback,active=true,scheduler=ctx.scheduler}
		table.insert(subscriptions,subscription)
		local connection={Connected=true}
		function connection:Disconnect()
			if not subscription.active then return end
			subscription.active=false
			self.Connected=false
			table.remove(subscriptions,table.find(subscriptions,subscription))
			if #subscriptions==0 then w.messagingTopics[topic]=nil end
		end
		return connection
	end
	function s.MessagingService:PublishAsync(topic,message)
		local subscriptions=w.messagingTopics and w.messagingTopics[topic]
		if not subscriptions then return end
		local data,sent=copy(message),w.scheduler.now
		for _,subscription in table.clone(subscriptions) do
			if subscription.active then
				subscription.scheduler:spawn(subscription.fn,{Data=copy(data),Sent=sent})
			end
		end
	end
	function s.GroupService:GetGroupsAsync() return {} end
	function s.GroupService:GetGroupInfoAsync(id) return {Id=id,Name="Group "..id,Roles={}} end
	function s.PolicyService:GetPolicyInfoForPlayerAsync() return {ArePaidRandomItemsRestricted=false,AllowedExternalLinkReferences={}} end
	function s.BadgeService:AwardBadge(uid,id) w.badges[uid..":"..id]=true return true end
	s.BadgeService.AwardBadgeAsync=s.BadgeService.AwardBadge
	function s.BadgeService:UserHasBadgeAsync(uid,id) return w.badges[uid..":"..id]==true end
	function s.BadgeService:GetBadgeInfoAsync(id) return {Name="Badge "..id,IsEnabled=true} end
	for _,key in {"LogCustomEvent","LogOnboardingFunnelStepEvent","LogEconomyEvent"} do
		s.AnalyticsService[key]=function(_,...) table.insert(w.analytics,{api=key,args=table.pack(...)}) end
	end
	function s.UserService:GetUserInfosByUserIdsAsync(ids)
		local users={}
		for _,id in ids do
			local player=s.Players:GetPlayerByUserId(id)
			local name=if player then player.Name else "Player"..id
			table.insert(users,{Id=id,Username=name,DisplayName=name,HasVerifiedBadge=false})
		end
		return users
	end
	function s.Stats:GetTotalMemoryUsageMb() return gcinfo()/1024 end
end

function Services.build(ctx)
	local w=ctx.world
	local game=Instance.new("DataModel",ctx)
	ctx.game=game
	local s={}
	function game:GetService(name)
		if not s[name] then
			assert(Types.isService(name),"Unknown service "..tostring(name))
			s[name]=create(ctx,name,self)
		end
		return s[name]
	end
	function game:FindService(name) return s[name] end
	function game:BindToClose(fn) table.insert(ctx.closeHandlers,fn) end
	function game:IsLoaded() return true end
	events(game,"Loaded")
	for name in serviceNames:gmatch("%S+") do s[name]=create(ctx,name,game) end
	s.EncodingService.Base64Decode,s.EncodingService.Base64Encode=base64Decode,base64Encode
	game.Name="game"
	game.PlaceId,game.GameId,game.JobId=w.opts.placeId or 0,w.opts.gameId or 0,"rbxsim-"..(w.opts.seed or 1)
	local ws=s.Workspace
	ctx.workspace=ws
	game.Workspace=ws
	ws.Gravity=196.2
	ws.GlobalWind=V.zero
	ws.CurrentCamera=create(ctx,"Camera",ws)
	ws.CurrentCamera.ViewportSize=ctx.viewport
	ws.CurrentCamera:_rawSet("CameraType",E.CameraType.Custom,true)
	ws.CurrentCamera:_rawSet("CFrame",D.CFrame.lookAt(V.new(0,7,14),V.new(0,3,0)),true)
	rawset(ws.CurrentCamera,"__userCFrame",false)
	ws.CurrentCamera.FieldOfView=70
	local terrain=create(ctx,"Terrain",ws)
	ws.Terrain=terrain
	terrain.WaterColor=r.Color3.fromRGB(12,84,92)
	terrain.WaterTransparency=0.3
	terrain.WaterReflectance=1
	terrain.WaterWaveSize=0.15
	terrain.WaterWaveSpeed=10
	terrain.Decoration=true
	local matColors={}
	function terrain:GetMaterialColor(mat)
		local key=tostring(mat)
		return matColors[key] or r.Color3.fromRGB(128,128,128)
	end
	function terrain:SetMaterialColor(mat,col) matColors[tostring(mat)]=col end
	function terrain:FillBlock() end
	function terrain:FillBall() end
	function terrain:FillCylinder(_cframe,_height,_radius,_material) end
	function terrain:FillWedge(_cframe,_size,_material) end
	function terrain:FillRegion() end
	function terrain:ReplaceMaterial() end
	function terrain:Clear() end
	function terrain:ReadVoxels(region,resolution)
		local size=regionSize(region) or V.zero
		local res=math.max(0.01,resolution or 4)
		local nx=math.clamp(math.floor(size.X/res+0.5),1,64)
		local ny=math.clamp(math.floor(size.Y/res+0.5),1,64)
		local nz=math.clamp(math.floor(size.Z/res+0.5),1,64)
		local dimensions=V.new(nx,ny,nz)
		local materials,occupancy={Size=dimensions},{Size=dimensions}
		for x=1,nx do
			materials[x],occupancy[x]={},{}
			for y=1,ny do
				materials[x][y]=table.create(nz,E.Material.Air)
				occupancy[x][y]=table.create(nz,0)
			end
		end
		return materials,occupancy
	end
	function terrain:WriteVoxels(region,resolution,materials,occupancy)
		if not regionSize(region) or type(resolution)~="number" or not (resolution>0) then return end
		if type(materials)~="table" or type(occupancy)~="table" then return end
		-- The simulator currently has no terrain voxel storage.
	end
	create(ctx,"StarterPlayerScripts",s.StarterPlayer)
	create(ctx,"StarterCharacterScripts",s.StarterPlayer)
	local light=s.Lighting
	light.ClockTime,light.Brightness,light.Technology=14,2,E.Technology.ShadowMap
	light.Ambient,light.OutdoorAmbient=r.Color3.new(.5,.5,.5),r.Color3.new(.5,.5,.5)
	light.FogStart,light.FogEnd,light.FogColor=0,100000,r.Color3.new(.75,.75,.75)
	light.GeographicLatitude,light.ExposureCompensation=41.73,0
	light.EnvironmentDiffuseScale,light.EnvironmentSpecularScale=0,0
	light.ColorShift_Top,light.ColorShift_Bottom=r.Color3.new(0,0,0),r.Color3.new(0,0,0)
	light.ShadowSoftness,light.GlobalShadows=0.2,true
	function light:GetSunDirection()
		local hour=(self.ClockTime or 14)%24/12*math.pi
		local tilt=math.rad((self.GeographicLatitude or 41.73)-23.5)
		return V.new(math.sin(hour)*math.cos(tilt),-math.cos(hour)*math.cos(tilt),math.sin(tilt)).Unit
	end
	function light:GetMoonDirection() return -self:GetSunDirection() end
	function light:GetMinutesAfterMidnight() return ((self.ClockTime or 14)%24)*60 end
	function light:SetMinutesAfterMidnight(mins) self.ClockTime=((tonumber(mins) or 0)/60)%24 end
	events(light,"LightingChanged")
	local function tap(name,before)
		local tapped=Signal.new(name,ctx.scheduler,ctx.signalBehavior=="Deferred")
		function tapped:Fire(...)
			before(...)
			Signal.Fire(self,...)
		end
		light.__signals[name]=tapped
	end
	local function timeText(clock)
		local seconds=math.floor(clock%24*3600+0.5)%86400
		return string.format("%02d:%02d:%02d",seconds//3600,seconds//60%60,seconds%60)
	end
	local function clockOf(text)
		local h,m,sec=string.match(text,"^%s*(%d+):(%d+):(%d+)%s*$")
		if not h then h,m=string.match(text,"^%s*(%d+):(%d+)%s*$") end
		return if h then (tonumber(h)+tonumber(m)/60+(tonumber(sec) or 0)/3600)%24 else nil
	end
	local syncing=false
	tap("Changed",function(key)
		if syncing or key=="Name" or key=="Archivable" then return end
		if key=="ClockTime" or key=="TimeOfDay" then
			syncing=true
			if key=="TimeOfDay" then light.ClockTime=clockOf(light.TimeOfDay) or light.ClockTime end
			light.TimeOfDay=timeText(light.ClockTime)
			syncing=false
		end
		light.__signals.LightingChanged:Fire(false)
	end)
	for _,name in {"ChildAdded","ChildRemoved"} do
		tap(name,function(child)
			if child.ClassName=="Sky" then light.__signals.LightingChanged:Fire(true) end
		end)
	end
	s.SoundService.RespectFilteringEnabled=true
	function s.SoundService:PlayLocalSound(sound) sound:Play() end
	local run=s.RunService
	events(run,"Heartbeat RenderStepped Stepped PreSimulation PostSimulation PreRender PreAnimation")
	function run:IsServer() return ctx.vmRole=="server" end
	function run:IsClient() return not self:IsServer() end
	function run:IsStudio() return w.opts.isStudio~=false end
	function run:IsRunning() return not w.destroyed end
	function run:IsRunMode() return false end
	function run:BindToRenderStep(name,priority,fn) ctx.render[name]={name=name,priority=priority,fn=fn} end
	function run:UnbindFromRenderStep(name) ctx.render[name]=nil end
	local players=s.Players
	players.MaxPlayers,players.CharacterAutoLoads=50,true
	events(players,"PlayerAdded PlayerRemoving")
	function players:GetPlayers()
		local out={}
		for _,p in self:GetChildren() do if p:IsA("Player") then table.insert(out,p) end end
		return out
	end
	function players:GetPlayerByUserId(uid) for _,p in self:GetPlayers() do if p.UserId==uid then return p end end end
	function players:GetPlayerFromCharacter(model) for _,p in self:GetPlayers() do if p.Character==model then return p end end end
	function players:GetUserThumbnailAsync(_uid,_thumbType,_thumbSize) return "",true end
	function players:GetHumanoidDescriptionFromUserIdAsync(userId)
		local player=self:GetPlayerByUserId(userId)
		local humanoid=player and player.Character and player.Character:FindFirstChildOfClass("Humanoid")
		return if humanoid then humanoid:GetAppliedDescription() else Instance.new("HumanoidDescription",ctx)
	end
	function players:CreateHumanoidModelFromDescription(description,rigType)
		local model=Services.character(ctx,nil,{rigType=rigType})
		local copy=description and description:Clone()
		if copy then copy.Parent=model:FindFirstChildOfClass("Humanoid") end
		return model
	end
	players.CreateHumanoidModelFromDescriptionAsync=players.CreateHumanoidModelFromDescription
	local cs=s.CollectionService
	local tagEvents={Added={},Removed={}}
	ctx.collectionService=cs
	for _,event in {"Added","Removed"} do
		cs["GetInstance"..event.."Signal"]=function(_,tag)
			local map=tagEvents[event]
			map[tag]=map[tag] or Signal.new(event..tag,ctx.scheduler,ctx.signalBehavior=="Deferred")
			return map[tag]
		end
	end
	-- Instance methods precede properties in __index. Override only on this service.
	for _,method in {"AddTag","RemoveTag","HasTag","GetTags"} do
		local original=cs[method]
		rawset(cs,method,function(_,inst,tag)
			if type(inst)~="table" then return original(cs,inst) end
			return inst[method](inst,tag)
		end)
	end
	ctx.tagEvents=tagEvents
	function cs:GetTagged(tag)
		local out={}
		local tagged=ctx.tagged and ctx.tagged[tag]
		if not tagged then return out end
		for obj in tagged do if obj:IsDescendantOf(game) then table.insert(out,obj) end end
		-- Oldest tag first: stable for a seed, whatever the hash order.
		table.sort(out,function(a,b) return tagged[a]<tagged[b] end)
		return out
	end
	function s.TweenService:Create(...) return ctx.tweenProvider:create(...) end
	function s.TweenService:GetValue(alpha,style,dir) return ctx.tweenProvider.ease(style.Name,dir.Name,alpha) end
	local input=s.UserInputService
	events(input,"InputBegan InputChanged InputEnded JumpRequest WindowFocused WindowFocusReleased TouchTapInWorld TouchTap TouchStarted TouchMoved TouchEnded TouchLongPress TouchPan TouchPinch TouchSwipe TouchRotate GamepadConnected GamepadDisconnected LastInputTypeChanged TextBoxFocused TextBoxFocusReleased PointerAction")
	input.TouchEnabled,input.KeyboardEnabled,input.MouseEnabled,input.GamepadEnabled=false,true,true,false
	input.PreferredInput=E.PreferredInput.KeyboardAndMouse
	input.MouseBehavior=E.MouseBehavior.Default
	input.MouseIconEnabled=true
	input.MouseDeltaSensitivity=1
	input.OnScreenKeyboardSize,input.OnScreenKeyboardVisible=V2.zero,false
	function input:GetStringForKeyCode(kc)
		local name=kc and kc.Name or ""
		local profile=ctx.controllerProfile or "xbox"
		if gamepadKeys[name] and (profile=="ps5" or profile=="ps4") then return playStationStrings[name] or name end
		return keyStrings[name] or name
	end
	function input:GetImageForKeyCode(kc)
		local name=kc and kc.Name or ""
		local profile=ctx.controllerProfile or "xbox"
		if not (gamepadKeys[name] and glyphProfiles[profile]) then return "" end
		return "rbxasset://textures/ui/Controls/"..profile.."/"..name..".png"
	end
	-- Hidden hook read by the simulated PlayerModule ControlModule:GetMoveVector().
	-- Priority: touch thumbstick, then Gamepad1 left stick, then WASD.
	function input:_rbxsimMoveVector()
		local touch=ctx.touchMoveVector
		if touch and touch.Magnitude>0 then return touch end
		local pad=ctx.connectedPads[1] and ctx.padState[1]
		if pad then
			local stick=pad.sticks.Thumbstick1
			if stick.Magnitude>0.1 then return V.new(stick.X,0,-stick.Y) end
		end
		if ctx.focus then return V.zero end -- typing in a TextBox
		local function axis(positive,negative)
			return (if ctx.keys[tostring(E.KeyCode[positive])] then 1 else 0)-(if ctx.keys[tostring(E.KeyCode[negative])] then 1 else 0)
		end
		local move=V.new(axis("D","A"),0,axis("S","W"))
		return if move.Magnitude>0 then move.Unit else V.zero
	end
	function input:GetMouseLocation() return ctx.mouse end
	function input:GetMouseDelta() return V2.zero end
	function input:GetKeysPressed()
		local out={}
		for _,v in ctx.keys do if v.UserInputType==E.UserInputType.Keyboard then table.insert(out,v) end end
		return out
	end
	function input:IsKeyDown(key) return ctx.keys[tostring(key)]~=nil end
	function input:IsMouseButtonPressed(key) return ctx.keys[tostring(key)]~=nil end
	function input:GetFocusedTextBox() return ctx.focus end
	function input:GetNavigationGamepads()
		local first=connectedList(ctx)[1]
		return if first then {E.UserInputType["Gamepad"..first]} else {}
	end
	function input:GetConnectedGamepads()
		local out={}
		for _,n in connectedList(ctx) do table.insert(out,E.UserInputType["Gamepad"..n]) end
		return out
	end
	function input:GetGamepadState(pad)
		local n=Services.padNumber(pad)
		if not ctx.connectedPads[n] then return {} end
		local kind=E.UserInputType["Gamepad"..n]
		local st=Services.padState(ctx,n)
		local out={}
		local function add(key,pos)
			table.insert(out,Services.inputObject(ctx,kind,E.KeyCode[key],E.UserInputState.Change,pos,V.zero))
		end
		for _,stick in {"Thumbstick1","Thumbstick2"} do
			local v=st.sticks[stick]
			add(stick,V.new(v.X,v.Y,0))
		end
		for _,trigger in {"ButtonL2","ButtonR2"} do add(trigger,V.new(0,0,st.triggers[trigger])) end
		local held={}
		for name in st.buttons do if name~="ButtonL2" and name~="ButtonR2" then table.insert(held,name) end end
		table.sort(held)
		for _,name in held do
			local obj=st.buttons[name]
			table.insert(out,Services.inputObject(ctx,kind,obj.KeyCode,E.UserInputState.Begin,obj.Position,V.zero))
		end
		return out
	end
	function input:GetGamepadConnected(pad)
		if pad==nil then return #connectedList(ctx)>0 end
		return ctx.connectedPads[Services.padNumber(pad)]==true
	end
	function input:IsGamepadButtonDown(pad,btn)
		local st=ctx.padState[Services.padNumber(pad)]
		return st~=nil and btn~=nil and st.buttons[btn.Name]~=nil
	end
	function input:GetSupportedGamepadKeyCodes(pad)
		if not ctx.connectedPads[Services.padNumber(pad)] then return {} end
		local out={}
		for name in gamepadKeys do table.insert(out,E.KeyCode[name]) end
		table.sort(out,function(a,b) return a.Name<b.Name end)
		return out
	end
	function input:GamepadSupports(pad,kc) return ctx.connectedPads[Services.padNumber(pad)]==true and kc~=nil and gamepadKeys[kc.Name]==true end
	function input:GetLastInputType() return ctx.lastInputType or E.UserInputType.MouseMovement end
	local cas=s.ContextActionService
	function cas:BindActionAtPriority(name,fn,touch,priority,...)
		ctx.actionOrder=(ctx.actionOrder or 0)+1
		ctx.actions[name]={name=name,order=ctx.actionOrder,fn=fn,createTouchButton=touch,priorityLevel=priority,inputTypes={...}}
	end
	function cas:BindAction(name,fn,touch,...) self:BindActionAtPriority(name,fn,touch,2000,...) end
	function cas:UnbindAction(name) ctx.actions[name]=nil end
	function cas:GetBoundActionInfo(name) return ctx.actions[name] or {} end
	function cas:SetTitle(name,title) self:GetBoundActionInfo(name).title=title end
	function cas:SetPosition(name,pos) self:GetBoundActionInfo(name).position=pos end
	events(s.GuiService,"MenuOpened MenuClosed")
	s.GuiService.TouchControlsEnabled=false
	s.GuiService.AutoSelectGuiEnabled=true
	s.GuiService.CoreGuiNavigationEnabled=true
	s.GuiService.GuiNavigationEnabled=true
	s.GuiService.ReducedMotionEnabled=false
	s.GuiService:_rawSet("SelectedObject",nil,true)
	function s.GuiService:GetGuiInset() return ctx.guiInset,V2.zero end
	function s.GuiService:IsTenFootInterface()
		if ctx.isConsole~=nil then return ctx.isConsole end
		return ctx.inputMode=="gamepad"
	end
	local selectionGroups={}
	ctx.selectionGroups=selectionGroups
	function s.GuiService:AddSelectionParent(name,parent) selectionGroups[tostring(name)]=parent end
	function s.GuiService:AddSelectionTuple(name,...) selectionGroups[tostring(name)]={...} end
	function s.GuiService:RemoveSelectionGroup(name) selectionGroups[tostring(name)]=nil end
	function s.GuiService:Select(root)
		local target=nil
		if root and root.__rbxType=="Instance" then
			if Services.isGuiSelectable(root) then target=root
			else
				-- Lowest SelectionOrder wins; ties keep tree order.
				local best=math.huge
				for _,obj in root:_rawDescendants() do
					if Services.isGuiSelectable(obj) then
						local order=obj.SelectionOrder or 0
						if order<best then target,best=obj,order end
					end
				end
			end
		end
		local cur=self.SelectedObject
		if target==cur then return end
		if cur then cur.SelectionLost:Fire() end
		self:_rawSet("SelectedObject",target)
		if target then target.SelectionGained:Fire() end
	end
	local haptic=s.HapticService
	ctx.hapticMotors=ctx.hapticMotors or {}
	ctx.hapticLog=ctx.hapticLog or {}
	local function motorName(motor) return if motor==nil then "" elseif type(motor)=="string" then motor else motor.Name end
	function haptic:IsVibrationSupported(pad)
		local n=Services.padNumber(pad)
		return ctx.connectedPads[n]==true and (ctx.controllerProfile or "xbox")~="generic"
	end
	function haptic:IsMotorSupported(pad,motor) return self:IsVibrationSupported(pad) and hapticMotors[motorName(motor)]==true end
	function haptic:SetMotor(pad,motor,...)
		local n=Services.padNumber(pad)
		local value=tonumber((...)) or 0
		local name=motorName(motor)
		ctx.hapticMotors[n]=ctx.hapticMotors[n] or {}
		ctx.hapticMotors[n][name]=value
		table.insert(ctx.hapticLog,{t=ctx.scheduler.now,pad="Gamepad"..n,motor=tostring(motor),value=value,vm=ctx.vmId,
			supported=self:IsMotorSupported(n,motor)})
	end
	function haptic:GetMotor(pad,motor)
		local motors=ctx.hapticMotors[Services.padNumber(pad)]
		return motors and motors[motorName(motor)] or 0
	end
	local gamepadSvc=s.GamepadService
	gamepadSvc.GamepadCursorEnabled=false
	function gamepadSvc:EnableGamepadCursor(guiObject)
		ctx.gamepadCursorTarget=guiObject
		self.GamepadCursorEnabled=true
	end
	function gamepadSvc:DisableGamepadCursor()
		ctx.gamepadCursorTarget=nil
		self.GamepadCursorEnabled=false
	end
	local starterGui=s.StarterGui
	local coreEnabled={}
	local coreValues={}
	function starterGui:SetCoreGuiEnabled(coreType,enabled) coreEnabled[tostring(coreType)]=enabled end
	function starterGui:GetCoreGuiEnabled(coreType)
		local v=coreEnabled[tostring(coreType)]
		return if v==nil then true else v
	end
	function starterGui:SetCore(name,val) coreValues[name]=val end
	function starterGui:GetCore(name) return coreValues[name] end
	function s.Debris:AddItem(item,ttl) ctx.scheduler:delay(ttl or 10,function() item:Destroy() end) end
	for _,method in {"RegisterCollisionGroup","UnregisterCollisionGroup","CollisionGroupSetCollidable","CollisionGroupsAreCollidable","IsCollisionGroupRegistered","GetRegisteredCollisionGroups"} do
		local lower=method:sub(1,1):lower()..method:sub(2)
		s.PhysicsService[method]=function(_,...) return ctx.physicsProvider[lower](ctx.physicsProvider,...) end
	end
	s.PhysicsService.CreateCollisionGroup=s.PhysicsService.RegisterCollisionGroup
	events(s.ScriptContext,"Error")
	storage(s,w)
	assets(s,ctx)
	platform(s,ctx,w)
	s.Stats.InstanceCount=#game:_rawDescendants()+1
	s.Stats.PhysicsStepTimeMs=0
	return game,s
end
return Services
