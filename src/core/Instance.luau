local D = require("./Datatypes")
local r = require("@lune/roblox")
local Types = require("./Types")
local Signal = require("./Signal")
local V, CF, E = D.Vector3, D.CFrame, r.Enum
local Instance = {__type="Instance"}
local Methods = {}
local nextId = 0

local events = {
	Instance="ChildAdded ChildRemoved DescendantAdded DescendantRemoving AncestryChanged Destroying Changed AttributeChanged",
	BasePart="Touched TouchEnded",
	GuiObject="InputBegan InputChanged InputEnded MouseEnter MouseLeave MouseMoved MouseWheelForward MouseWheelBackward SelectionGained SelectionLost TouchLongPress TouchTap TouchPan TouchPinch TouchRotate TouchSwipe",
	GuiButton="Activated MouseButton1Click MouseButton1Down MouseButton1Up MouseButton2Click MouseButton2Down MouseButton2Up",
	TextBox="Focused FocusLost ReturnPressedFromOnScreenKeyboard",
	Humanoid="Died HealthChanged Running StateChanged MoveToFinished Jumping FreeFalling Seated",
	BaseRemoteEvent="OnServerEvent OnClientEvent", BindableEvent="Event",
	Sound="Ended Stopped Played Paused Resumed DidLoop Loaded",
	ClickDetector="MouseClick RightMouseClick MouseHoverEnter MouseHoverLeave",
	ProximityPrompt="Triggered TriggerEnded PromptShown PromptHidden PromptButtonHoldBegan PromptButtonHoldEnded",
	Player="CharacterAdded CharacterRemoving Chatted Idled",
}
local eventCache = {}
local function hasEvent(class, key)
	if not eventCache[class] then
		local names = {}
		for base, list in events do
			if Types.isA(class, base) then
				for name in list:gmatch("%S+") do names[name] = true end
			end
		end
		eventCache[class] = names
	end
	return eventCache[class][key]
end

local function signal(self, dict, key)
	if not dict[key] then
		dict[key] = Signal.new(key, self.__ctx.scheduler)
		if self.__destroyed then dict[key]:Destroy() end
	end
	return dict[key]
end

local function fire(dict, key, ...)
	if dict[key] then dict[key]:Fire(...) end
end

local function mutate(self, kind, ...)
	local callback = self.__ctx.onMutate
	if callback then callback(kind, self, ...) end
end

function Instance.new(className, context)
	nextId += 1
	local ctx = context or {}
	if ctx.profiler then
		ctx.profiler.instancesCreated = (ctx.profiler.instancesCreated or 0) + 1
	end
	local self = setmetatable({
		__simId=nextId, __className=className, __props=Types.defaultsFor(className),
		__children={}, __attributes={}, __tags={}, __attrSignals={}, __propSignals={},
		__signals={}, __ctx=ctx, __destroyed=false, __rbxType="Instance",
	}, Instance)
	mutate(self, "create")
	return self
end

function Instance:__tostring() return self.__props.Name end
function Methods:IsA(class) return Types.isA(self.__className, class) end
function Methods:GetChildren() return table.clone(self.__children) end

local function collect(self, out)
	for _, child in self.__children do
		table.insert(out, child)
		collect(child, out)
	end
	return out
end
function Methods:_rawDescendants()
	return collect(self, {})
end
function Methods:GetDescendants()
	local p = self.__ctx and self.__ctx.profiler
	if p then p.getDescendants = (p.getDescendants or 0) + 1 end
	return collect(self, {})
end

local function find(self, key, recursive, test)
	for _, child in self.__children do
		if test(child, key) then return child end
	end
	if recursive then
		for _, child in self.__children do
			local hit = find(child, key, true, test)
			if hit then return hit end
		end
	end
	return nil
end

local function ancestor(self, key, test)
	local node = self.Parent
	while node do
		if test(node, key) then return node end
		node = node.Parent
	end
	return nil
end

local function named(node, key) return node.Name == key end
local function exact(node, key) return node.ClassName == key end
function Methods:FindFirstChild(name, recursive) return find(self, name, recursive, named) end
function Methods:FindFirstChildOfClass(class) return find(self, class, false, exact) end
function Methods:FindFirstChildWhichIsA(class, recursive) return find(self, class, recursive, Methods.IsA) end
function Methods:FindFirstAncestor(name) return ancestor(self, name, named) end
function Methods:FindFirstAncestorOfClass(class) return ancestor(self, class, exact) end
function Methods:FindFirstAncestorWhichIsA(class) return ancestor(self, class, Methods.IsA) end
function Methods:GetActor() return self:FindFirstAncestorOfClass("Actor") end
function Methods:IsDescendantOf(other)
	local node = self.Parent
	while node do
		if node == other then return true end
		node = node.Parent
	end
	return false
end
function Methods:IsAncestorOf(other) return other:IsDescendantOf(self) end
function Methods:GetFullName()
	local names, node = {self.Name}, self.Parent
	while node and node.ClassName ~= "DataModel" do
		table.insert(names, 1, node.Name)
		node = node.Parent
	end
	return table.concat(names, ".")
end

function Methods:WaitForChild(name, timeout)
	local found = self:FindFirstChild(name)
	if found or (timeout and timeout <= 0) then return found end
	local scheduler = assert(self.__ctx.scheduler, "WaitForChild requires a scheduler")
	local thread = assert(coroutine.running(), "WaitForChild requires a coroutine")
	local connection, destroying, timer, token
	local function cleanup()
		connection:Disconnect()
		destroying:Disconnect()
		scheduler:clearWait(token)
		if timer and timer ~= coroutine.running() then scheduler:cancel(timer) end
	end
	local function finish(child)
		cleanup()
		scheduler:resumeThread(thread, child)
	end
	connection = self.ChildAdded:Connect(function(child)
		if child.Name == name then finish(child) end
	end)
	destroying = self.Destroying:Connect(function() finish(nil) end)
	token = scheduler:registerWait({instance=self, parent=self:GetFullName(), name=name, childName=name,
		startedAt=scheduler:clock(), timeout=timeout, thread=thread, cancel=cleanup, vmId=self.__ctx.vmId})
	if timeout then timer = scheduler:delay(timeout, finish) end
	return coroutine.yield()
end

local function invalidate(self)
	local layout = self.__ctx.layoutProvider
	if layout and layout.invalidate then layout:invalidate(self) end
end

local function changed(self, key, value, old)
	fire(self.__propSignals, key)
	if self:IsA("ValueBase") then
		if key == "Value" then fire(self.__signals, "Changed", value) end
	else
		fire(self.__signals, "Changed", key)
	end
	if key == "Health" and self:IsA("Humanoid") then
		fire(self.__signals, "HealthChanged", value)
		if old > 0 and value <= 0 then fire(self.__signals, "Died") end
	end
end

local function notifyAncestors(node, event, nodes)
	while node do
		for _, descendant in nodes do fire(node.__signals, event, descendant) end
		node = node.Parent
	end
end

local function setParent(self, parent, silent)
	local old = self.Parent
	if old == parent then return end
	assert(not parent or (type(parent) == "table" and rawget(parent,"__rbxType") == "Instance"), "invalid Parent")
	assert(not parent or (not self.__destroyed and not parent.__destroyed), "Parent is locked")
	assert(not parent or (self ~= parent and not parent:IsDescendantOf(self)), "cyclic Parent")
	assert(not self.__parentChanging, "recursive Parent change")
	local nodes = collect(self, {self})
	rawset(self, "__parentChanging", true)
	if old then
		if not silent then notifyAncestors(old, "DescendantRemoving", nodes) end
		table.remove(old.__children, table.find(old.__children, self))
	end
	rawset(self, "__parent", parent)
	if parent then table.insert(parent.__children, self) end
	rawset(self, "__parentChanging", nil)
	-- A spatial query may cache membership, never transforms or query flags.
	local function invalidateParts(node)
		while node do
			rawset(node, "__queryParts", nil)
			node = rawget(node, "__parent")
		end
	end
	invalidateParts(old)
	invalidateParts(parent)
	invalidate(self)
	if silent then return end
	if old then fire(old.__signals, "ChildRemoved", self) end
	if parent then
		fire(parent.__signals, "ChildAdded", self)
		notifyAncestors(parent, "DescendantAdded", nodes)
	end
	for _, node in nodes do fire(node.__signals, "AncestryChanged", node, node.Parent) end
	changed(self, "Parent", parent, old)
	mutate(self, "parent", parent, old)
end

function Methods:GetAttribute(key) return self.__attributes[key] end
function Methods:GetAttributes() return table.clone(self.__attributes) end
function Methods:SetAttribute(key, value)
	value = D.fromRoblox(value)
	local old = self.__attributes[key]
	if old == value then return end
	self.__attributes[key] = value
	fire(self.__attrSignals, key)
	fire(self.__signals, "AttributeChanged", key)
	mutate(self, "attr", key, value, old)
end
function Methods:GetAttributeChangedSignal(key) return signal(self, self.__attrSignals, key) end
function Methods:GetPropertyChangedSignal(key) return signal(self, self.__propSignals, key) end
function Methods:HasTag(tag) return self.__tags[tag] == true end
function Methods:GetTags()
	local out = {}
	for tag in self.__tags do table.insert(out, tag) end
	table.sort(out)
	return out
end
local function tagChange(self, tag, add)
	if self:HasTag(tag) == add then return end
	self.__tags[tag] = add or nil
	local service = self.__ctx.collectionService
	if service then
		local fn = service[if add then "AddTag" else "RemoveTag"]
		if fn then fn(service, self, tag) end
	end
	mutate(self, "tag", tag, add)
end
function Methods:AddTag(tag) tagChange(self, tag, true) end
function Methods:RemoveTag(tag) tagChange(self, tag, false) end

function Methods:ClearAllChildren()
	for _, child in self:GetChildren() do child:Destroy() end
end

function Methods:Destroy()
	if self.__destroyed or self.__destroying then return end
	rawset(self, "__destroying", true)
	fire(self.__signals, "Destroying")
	self.__destroyed = true
	setParent(self, nil)
	self:ClearAllChildren()
	for _, tag in self:GetTags() do self:RemoveTag(tag) end
	for _, dict in {self.__signals, self.__attrSignals, self.__propSignals} do
		for _, sig in dict do sig:Destroy() end
	end
	mutate(self, "destroy")
end

function Instance.fromExisting(inst)
	assert(getmetatable(inst)==Instance and not inst.__destroyed, "Instance.fromExisting expects a live Instance")
	local copy = Instance.new(inst.ClassName, inst.__ctx)
	copy.__props = table.clone(inst.__props)
	copy.__attributes = inst:GetAttributes()
	copy.__pivotSet = inst.__pivotSet
	copy.__sourceFile, copy.__logicalFile = inst.__sourceFile, inst.__logicalFile
	for _, tag in inst:GetTags() do copy:AddTag(tag) end
	return copy
end

function Methods:Clone()
	if not self.Archivable then return nil end
	local copies = {}
	local function copyTree(node)
		local copy = Instance.new(node.ClassName, node.__ctx)
		copies[node] = copy
		copy.__attributes = node:GetAttributes()
		copy.__pivotSet = node.__pivotSet
		copy.__props = table.clone(node.__props)
		for _, child in node.__children do
			if child.Archivable then copyTree(child).Parent = copy end
		end
		return copy
	end
	local root = copyTree(self)
	local function remap(value)
		if type(value) ~= "table" then return value end
		if rawget(value, "__rbxType") then return copies[value] or value end
		if getmetatable(value) then return value end
		local copy = {}
		copies[value] = copy
		for k, v in value do copy[k] = copies[v] or remap(v) end
		return copy
	end
	for _, node in collect(self, {self}) do
		local copy = copies[node]
		if copy then
			for key, value in copy.__props do copy.__props[key] = copies[value] or remap(value) end
			for _, tag in node:GetTags() do copy:AddTag(tag) end
		end
	end
	return root
end

local layoutGetters = {AbsolutePosition="getAbsolutePosition", AbsoluteSize="getAbsoluteSize",
	AbsoluteRotation="getAbsoluteRotation", AbsoluteContentSize="getAbsoluteContentSize"}

function Methods:_rawGet(key)
	if key == "Parent" then return rawget(self, "__parent") end
	if key == "ClassName" then return self.__className end
	return self.__props[key]
end

function Instance:__index(key)
	if type(key) == "string" and key:sub(1,2) == "__" then return nil end
	if Methods[key] then return Methods[key] end
	if key == "Parent" or key == "ClassName" then return Methods._rawGet(self, key) end
	local getter = layoutGetters[key]
	local layout = self.__ctx.layoutProvider
	if getter and layout and layout[getter] then
		local root = self:FindFirstAncestorWhichIsA("BasePlayerGui") or self.__ctx.playerGui or self
		local value = layout[getter](layout, self, root, self.__ctx.viewport, self.__ctx.guiInset)
		if value ~= nil then return value end
	end
	local props = self.__props
	if key == "ContentText" and props.Text then return props.Text end
	if key == "WorldPivot" and props.PrimaryPart then return props.PrimaryPart:GetPivot() end
	if key == "Mass" or key == "AssemblyMass" then return self:GetMass() end
	if key == "AssemblyRootPart" then return props.AssemblyRootPart or self end
	if key == "AssemblyCenterOfMass" or key == "CenterOfMass" then return props.Position end
	if key == "WorldCFrame" or key == "WorldPosition" then
		local cf = (if self.Parent and self.Parent:IsA("BasePart") then self.Parent.CFrame else CF.identity) * props.CFrame
		return if key == "WorldCFrame" then cf else cf.Position
	end
	if props[key] ~= nil then return props[key] end
	if self.__signals[key] or hasEvent(self.ClassName, key) then return signal(self, self.__signals, key) end
	if Types.hasProperty(self.ClassName, key) then return nil end
	local child = Methods.FindFirstChild(self, key)
	if child then return child end
	error(string.format('%s is not a valid member of %s "%s"', tostring(key), self.ClassName, self:GetFullName()), 2)
end

local palette = {}
local brickCache = {}
local function nearestBrick(color)
	local key = math.floor(color.R * 255 + 0.5) * 65536 + math.floor(color.G * 255 + 0.5) * 256 + math.floor(color.B * 255 + 0.5)
	if brickCache[key] then return brickCache[key] end
	if #palette == 0 then
		for i = 1, 128 do table.insert(palette, r.BrickColor.palette(i)) end
	end
	local best, distance = nil, math.huge
	for _, brick in palette do
		local c = brick.Color
		local d = (color.R-c.R)^2 + (color.G-c.G)^2 + (color.B-c.B)^2
		if d < distance then best, distance = brick, d end
	end
	brickCache[key] = best
	return best
end

local function degrees(x,y,z) return V.new(math.deg(x), math.deg(y), math.deg(z)) end
function Methods:_rawSet(key, value, silent)
	value = D.fromRoblox(value)
	if key == "Parent" then return setParent(self, value, silent) end
	local props = self.__props
	local old = props[key]
	if key == "WorldPivot" then self.__pivotSet = true end
	if old == value then return end
	local updates = {}
	local function sync(k, v)
		if k ~= key and props[k] ~= v then
			table.insert(updates, {k, v, props[k]})
			props[k] = v
		end
	end
	if self:IsA("BasePart") or self:IsA("Attachment") then
		local cf
		if key == "CFrame" then cf = value
		elseif key == "Position" then cf = props.CFrame.Rotation + value
		elseif key == "Orientation" or key == "Rotation" then
			local angles = if key == "Orientation" then CF.fromOrientation else CF.Angles
			cf = angles(math.rad(value.X), math.rad(value.Y), math.rad(value.Z)) + props.Position
		elseif key == "Color" and not silent then sync("BrickColor", nearestBrick(value))
		elseif key == "BrickColor" then sync("Color", value.Color)
		elseif key == "Velocity" then sync("AssemblyLinearVelocity", value)
		elseif key == "AssemblyLinearVelocity" then sync("Velocity", value)
		elseif key == "RotVelocity" then sync("AssemblyAngularVelocity", value)
		elseif key == "AssemblyAngularVelocity" then sync("RotVelocity", value)
		end
		if cf then
			sync("CFrame", cf)
			sync("Position", cf.Position)
			sync("Orientation", degrees(cf:ToOrientation()))
			sync("Rotation", degrees(cf:ToEulerAnglesXYZ()))
		end
	elseif self:IsA("Sound") and (key == "Playing" or key == "IsPlaying") then
		sync("Playing", value)
		sync("IsPlaying", value)
	elseif self:IsA("BaseScript") and (key == "Enabled" or key == "Disabled") then
		sync(if key == "Enabled" then "Disabled" else "Enabled", not value)
	elseif not silent and self.__className == "Camera" and key == "CFrame" then
		rawset(self, "__userCFrame", true)
	end
	props[key] = value
	if self:IsA("GuiBase") or self:IsA("UIBase") then invalidate(self) end
	if not silent then
		changed(self, key, value, old)
		for _, update in updates do changed(self, table.unpack(update)) end
		mutate(self, "prop", key, value, old)
	end
end

function Instance:__newindex(key, value)
	if key:sub(1,2) == "__" then rawset(self,key,value) return end
	assert(key ~= "ClassName", "ClassName is read-only")
	Methods._rawSet(self,key,value)
end

local function parts(self)
	local out = {}
	for _, node in self:GetDescendants() do
		if node:IsA("BasePart") then table.insert(out, node) end
	end
	return out
end

function Methods:GetBoundingBox()
	local basis = if self:IsA("Model") then self.WorldPivot else CF.identity
	local lo, hi = V.one * math.huge, V.one * -math.huge
	local found = false
	for _, part in parts(self) do
		found = true
		local cf = basis:ToObjectSpace(part.CFrame)
		local size = part.Size * 0.5
		local function abs(v) return V.new(math.abs(v.X),math.abs(v.Y),math.abs(v.Z)) end
		local extent = abs(cf.RightVector)*size.X + abs(cf.UpVector)*size.Y + abs(cf.LookVector)*size.Z
		lo = lo:Min(cf.Position - extent)
		hi = hi:Max(cf.Position + extent)
	end
	if not found then return basis, V.zero end
	return basis * CF.new((lo + hi)*0.5), hi - lo
end
function Methods:GetExtentsSize() return select(2,self:GetBoundingBox()) end
function Methods:GetPivot()
	if self:IsA("BasePart") then return self.CFrame * self.PivotOffset end
	if self:IsA("Camera") then return self.CFrame end
	if self.PrimaryPart or self.__pivotSet or self.WorldPivot ~= CF.identity then return self.WorldPivot end
	return (self:GetBoundingBox())
end
function Methods:PivotTo(target)
	target = D.fromRoblox(target)
	if self:IsA("BasePart") then self.CFrame = target * self.PivotOffset:Inverse() return end
	if self:IsA("Camera") then self.CFrame = target return end
	local delta = target * self:GetPivot():Inverse()
	for _, node in self:GetDescendants() do
		if node:IsA("BasePart") then node.CFrame = delta * node.CFrame
		elseif node:IsA("Model") and not node.PrimaryPart and node.__pivotSet then
			node.WorldPivot = delta * node.WorldPivot
		end
	end
	self.__pivotSet = true
	self.WorldPivot = target
end
function Methods:MoveTo(pos, part)
	if self:IsA("Humanoid") then
		self.WalkToPoint, self.WalkToPart = pos, part
		local root = self.RootPart or (self.Parent and self.Parent:FindFirstChild("HumanoidRootPart"))
		if root then root.Position = pos end
		fire(self.__signals, "MoveToFinished", true)
	else
		self:PivotTo(self:GetPivot().Rotation + pos)
	end
end
function Methods:GetScale() return self.__props.Scale or 1 end
function Methods:ScaleTo(scale)
	assert(scale > 0, "scale must be positive")
	local ratio, pivot = scale / self:GetScale(), self:GetPivot()
	for _, part in parts(self) do
		part.Size *= ratio
		local offset = part.PivotOffset
		part.PivotOffset = offset.Rotation + offset.Position * ratio
		part.Position = pivot.Position + (part.Position - pivot.Position)*ratio
	end
	self.Scale = scale
end
function Methods:GetMass()
	local size, physical = self.Size, self.CustomPhysicalProperties
	return size.X*size.Y*size.Z*(if physical then physical.Density else 0.7)
end
function Methods:ApplyImpulse(v)
	if not self.Anchored then self.AssemblyLinearVelocity += v / math.max(self:GetMass(), 1e-6) end
end
function Methods:SetNetworkOwner(player) self.__owner = player end
function Methods:GetNetworkOwner() return self.__owner end
function Methods:GetTouchingParts()
	local physics = self.__ctx.physicsProvider
	local workspace = self.__ctx.workspace or self:FindFirstAncestorOfClass("Workspace")
	if physics and workspace then return physics:getTouchingParts(workspace, self) end
	return {}
end

function Methods:TakeDamage(amount)
	self.Health = math.clamp(self.Health - amount, 0, self.MaxHealth)
end
function Methods:Move(dir, relative)
	local workspace = self.__ctx.workspace
	if relative and workspace and workspace.CurrentCamera then
		dir = workspace.CurrentCamera.CFrame:VectorToWorldSpace(dir)
	end
	self.MoveDirection = dir
	fire(self.__signals, "Running", dir.Magnitude * self.WalkSpeed)
end
function Methods:GetState() return self.__state or E.HumanoidStateType.Running end
function Methods:ChangeState(state)
	local old = self:GetState()
	self.__state = state
	if old ~= state then fire(self.__signals, "StateChanged", old, state) end
end
function Methods:LoadAnimation(animation)
	local scheduler = self.__ctx.scheduler
	local track = {Animation=animation, Length=0.5, IsPlaying=false, Speed=1, Looped=false,
		Stopped=Signal.new("Stopped",scheduler), Ended=Signal.new("Ended",scheduler),
		DidLoop=Signal.new("DidLoop",scheduler)}
	local markers = {}
	function track:Play(_, _, speed) self.IsPlaying, self.Speed = true, speed or 1 end
	function track:Stop()
		if not self.IsPlaying then return end
		self.IsPlaying = false
		self.Stopped:Fire()
		self.Ended:Fire()
	end
	function track:AdjustSpeed(speed) self.Speed = speed or 1 end
	function track:GetMarkerReachedSignal(name)
		if not markers[name] then markers[name] = Signal.new(name,scheduler) end
		return markers[name]
	end
	return track
end

function Methods:Fire(...) self.Event:Fire(...) end
function Methods:Invoke(...) return assert(self.OnInvoke, "OnInvoke is not set")(...) end
for _, method in {"FireServer","FireClient","FireAllClients","InvokeServer","InvokeClient"} do
	local lower = method:sub(1,1):lower() .. method:sub(2)
	Methods[method] = function(self, ...)
		local router = assert(self.__ctx.remoteRouter, "remoteRouter unavailable")
		return (router[lower] or router[method])(router, self, ...)
	end
end

function Methods:Play()
	self.Playing, self.IsPaused = true, false
	fire(self.__signals, "Played", self.SoundId)
end
function Methods:Stop()
	self.Playing, self.IsPaused, self.TimePosition = false, false, 0
	fire(self.__signals, "Stopped", self.SoundId)
end
function Methods:Pause()
	self.Playing, self.IsPaused = false, true
	fire(self.__signals, "Paused", self.SoundId)
end
function Methods:Resume()
	self.Playing, self.IsPaused = true, false
	fire(self.__signals, "Resumed", self.SoundId)
end
function Methods:Emit(count)
	local amount = count or 1
	self.__emitted = (self.__emitted or 0) + amount
	mutate(self, "emit", amount)
end
function Methods:Clear() self.__emitted = 0 end

local function focalLength(self)
	return self.ViewportSize.Y * 0.5 / math.tan(math.rad(self.FieldOfView) * 0.5)
end
function Methods:WorldToViewportPoint(world)
	local cf, size = self.CFrame, self.ViewportSize
	local d = D.fromRoblox(world) - cf.Position
	local cx, cy, depth = d:Dot(cf.RightVector), d:Dot(cf.UpVector), d:Dot(cf.LookVector)
	local scale = focalLength(self) / (if depth == 0 then 1e-8 else depth)
	local x, y = size.X*0.5 + cx*scale, size.Y*0.5 - cy*scale
	return V.new(x,y,depth), depth > 0 and x >= 0 and x <= size.X and y >= 0 and y <= size.Y
end
Methods.WorldToScreenPoint = Methods.WorldToViewportPoint
function Methods:ViewportPointToRay(x, y, depth)
	local cf, size, focal = self.CFrame, self.ViewportSize, focalLength(self)
	local dir = cf.LookVector + cf.RightVector*((x-size.X*0.5)/focal) + cf.UpVector*((size.Y*0.5-y)/focal)
	return D.Ray.new(cf.Position + dir*(depth or 0), dir.Unit)
end
Methods.ScreenPointToRay = Methods.ViewportPointToRay

for _, method in {"Raycast","GetPartBoundsInBox","GetPartBoundsInRadius","GetPartsInPart"} do
	local lower = method:sub(1,1):lower() .. method:sub(2)
	Methods[method] = function(self, ...)
		local p = self.__ctx and self.__ctx.profiler
		if p and method == "Raycast" then
			p.raycasts = (p.raycasts or 0) + 1
		end
		local provider = self.__ctx.physicsProvider
		if not provider then return if method == "Raycast" then nil else {} end
		return provider[lower](provider, self, ...)
	end
end
function Methods:GetServerTimeNow() return self.__ctx.scheduler:clock() end
function Methods:BulkMoveTo(partList, cframeList, eventMode)
	if type(partList) ~= "table" or type(cframeList) ~= "table" then return end
	local count = math.min(#partList, #cframeList)
	local quiet = eventMode and tostring(eventMode):find("FireCFrameChanged") ~= nil
	for i = 1, count do
		local part, cf = partList[i], cframeList[i]
		if part and cf and Methods._rawSet then
			Methods._rawSet(part, "CFrame", cf, quiet)
		end
	end
end

return Instance
