local D = require("./Datatypes")
local r = require("@lune/roblox")
local Types = require("./Types")
local Fonts = require("./Fonts")
local Signal = require("./Signal")
local V, CF, E = D.Vector3, D.CFrame, D.Enum
local Instance = {__type="Instance"}
local Methods = {}
local nextId = 0

local events = {
	Instance="ChildAdded ChildRemoved DescendantAdded DescendantRemoving AncestryChanged Destroying Changed AttributeChanged",
	BasePart="Touched TouchEnded",
	GuiObject="InputBegan InputChanged InputEnded MouseEnter MouseLeave MouseMoved MouseWheelForward MouseWheelBackward SelectionGained SelectionLost TouchLongPress TouchTap TouchPan TouchPinch TouchRotate TouchSwipe",
	GuiButton="Activated MouseButton1Click MouseButton1Down MouseButton1Up MouseButton2Click MouseButton2Down MouseButton2Up",
	TextBox="Focused FocusLost ReturnPressedFromOnScreenKeyboard",
	Humanoid="Died HealthChanged Running StateChanged StateEnabledChanged MoveToFinished Jumping FreeFalling FallingDown Ragdoll GettingUp Seated AnimationPlayed",
	Animator="AnimationPlayed", AnimationController="AnimationPlayed",
	BaseRemoteEvent="OnServerEvent OnClientEvent", BindableEvent="Event",
	Sound="Ended Stopped Played Paused Resumed DidLoop Loaded", VideoFrame="Played Paused",
	ClickDetector="MouseClick RightMouseClick MouseHoverEnter MouseHoverLeave",
	ProximityPrompt="Triggered TriggerEnded PromptShown PromptHidden PromptButtonHoldBegan PromptButtonHoldEnded",
	Player="CharacterAdded CharacterRemoving Chatted Idled",
	Tool="Equipped Unequipped Activated Deactivated",
	Explosion="Hit", ProximityPromptService="PromptTriggered PromptTriggerEnded PromptShown PromptHidden PromptButtonHoldBegan PromptButtonHoldEnded",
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
		dict[key] = Signal.new(key, self.__ctx.scheduler, self.__ctx.signalBehavior == "Deferred")
		if self.__destroyed then dict[key]:Destroy() end
		if dict == self.__signals and (key == "Touched" or key == "TouchEnded") then
			-- Contact detection only looks at parts someone listens to.
			local ctx = self.__ctx
			ctx.touchParts = ctx.touchParts or {}
			if not table.find(ctx.touchParts, self) then table.insert(ctx.touchParts, self) end
		end
	end
	return dict[key]
end

local function fire(dict, key, ...)
	if dict[key] then dict[key]:Fire(...) end
end

local function mutate(self, kind, key, value, old)
	local callback = self.__ctx.onMutate
	if callback then callback(kind, self, key, value, old) end
end

-- Queues a server change for the clients. Called before the listeners of that change run, so what they
-- change in turn arrives after it.
local function replicate(self, kind, key, value, old)
	local callback = self.__ctx.onReplicate
	if callback then callback(self, kind, key, value, old) end
end

function Instance.new(className, context)
	nextId += 1
	local ctx = context or {}
	ctx.instancesCreated = (ctx.instancesCreated or 0) + 1
	local profiler = ctx.profiler
	if profiler then
		profiler.instancesCreated = (profiler.instancesCreated or 0) + 1
		local byClass = profiler.instancesByClass
		if not byClass then
			byClass = {}
			profiler.instancesByClass = byClass
		end
		byClass[className] = (byClass[className] or 0) + 1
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
local ancestry = Types.ancestry
function Methods:IsA(class)
	local known = ancestry[self.__className]
	local answer = known and known[class]
	if answer == nil then return Types.isA(self.__className, class) end
	return answer
end
function Methods:GetChildren() return table.clone(self.__children) end

local function collect(self, out)
	for _, child in self.__children do
		table.insert(out, child)
		if #child.__children > 0 then collect(child, out) end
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
		node = rawget(node, "__parent")
	end
	return nil
end

local function named(node, key) return node.__props.Name == key end
-- String parameters accept numbers in Roblox; a missing name is an error, not "no match".
local function nameArg(name)
	if type(name) == "string" then return name end
	if type(name) == "number" then return tostring(name) end
	error(if name == nil then "Argument 1 missing or nil" else "invalid argument #1 (string expected, got " .. D.scriptTypeof(name) .. ")", 3)
end
local function exact(node, key) return node.__className == key end
function Methods:FindFirstChild(name, recursive) return find(self, nameArg(name), recursive, named) end
function Methods:FindFirstChildOfClass(class) return find(self, class, false, exact) end
function Methods:FindFirstChildWhichIsA(class, recursive) return find(self, class, recursive, Methods.IsA) end
function Methods:FindFirstAncestor(name) return ancestor(self, nameArg(name), named) end
function Methods:FindFirstAncestorOfClass(class) return ancestor(self, class, exact) end
function Methods:FindFirstAncestorWhichIsA(class) return ancestor(self, class, Methods.IsA) end
function Methods:GetActor() return self:FindFirstAncestorOfClass("Actor") end
function Methods:IsDescendantOf(other)
	local node = self.Parent
	while node do
		if node == other then return true end
		node = rawget(node, "__parent")
	end
	return false
end
function Methods:IsAncestorOf(other) return other:IsDescendantOf(self) end
function Methods:GetFullName()
	local name, depth, node = self.Name, 1, self.Parent
	while node and node.__className ~= "DataModel" do
		depth += 1
		node = rawget(node, "__parent")
	end
	local names = table.create(depth)
	names[depth], node = name, self.Parent
	for i = depth - 1, 1, -1 do
		names[i] = node.__props.Name
		node = rawget(node, "__parent")
	end
	return table.concat(names, ".")
end

function Methods:WaitForChild(name, timeout)
	name = nameArg(name)
	local found = self:FindFirstChild(name)
	if found or (timeout and timeout <= 0) then return found end
	local scheduler = assert(self.__ctx.scheduler, "WaitForChild requires a scheduler")
	local thread = assert(coroutine.running(), "WaitForChild requires a coroutine")
	local connection, renamed, destroying, timer, token
	local function cleanup()
		connection:Disconnect()
		renamed:Disconnect()
		destroying:Disconnect()
		scheduler:clearWait(token)
		if timer and timer ~= coroutine.running() then scheduler:cancel(timer) end
	end
	local function finish(child)
		cleanup()
		scheduler:resumeThread(thread, child)
	end
	local function check(child)
		if child.Name ~= name then return end
		cleanup()
		scheduler:defer(thread, child)
	end
	connection = self.ChildAdded:Connect(check)
	renamed = signal(self, self.__signals, "__ChildRenamed"):Connect(check)
	-- Destroying the parent does not wake the waiter: it times out, or never resumes.
	destroying = self.Destroying:Connect(function()
		if not timeout then cleanup() end
	end)
	token = scheduler:registerWait({instance=self, parent=self:GetFullName(), name=name, childName=name,
		startedAt=scheduler:clock(), timeout=timeout, thread=thread, cancel=cleanup, vmId=self.__ctx.vmId})
	if timeout then timer = scheduler:delay(timeout, finish) end
	return coroutine.yield()
end

local function invalidate(self, key, oldParent)
	local layout = self.__ctx.layoutProvider
	if layout and layout.invalidate then layout:invalidate(self, key, oldParent) end
end

-- Classes whose membership changes what physics and spatial queries see.
local spatialClasses = {"BasePart", "JointInstance", "WeldConstraint", "Constraint", "BodyMover", "Attachment", "Humanoid"}
local spatialCache, guiCache = {}, {}
local function isSpatial(className)
	local hit = spatialCache[className]
	if hit == nil then
		hit = false
		for _, base in spatialClasses do
			if Types.isA(className, base) then hit = true break end
		end
		spatialCache[className] = hit
	end
	return hit
end
local function isGui(className)
	local hit = guiCache[className]
	if hit == nil then
		hit = Types.isA(className, "GuiBase") or Types.isA(className, "UIBase")
			or Types.isA(className, "BasePlayerGui") or className == "StarterGui"
		guiCache[className] = hit
	end
	return hit
end

-- Live Highlights: a set on ctx plus a profiler counter, so audits never scan the tree.
local function trackHighlight(self, parent)
	local ctx = self.__ctx
	local set = ctx.highlights
	if not set then
		set = {}
		ctx.highlights = set
	end
	local live = parent ~= nil and not self.__destroyed
	if (set[self] == true) == live then return end
	set[self] = if live then true else nil
	local profiler = ctx.profiler
	if profiler then
		profiler.activeHighlights = math.max(0, (profiler.activeHighlights or 0) + (if live then 1 else -1))
	end
end

local function dropGrip(tool)
	local grip = rawget(tool, "__grip")
	rawset(tool, "__grip", nil)
	if grip then grip:Destroy() end
end

local function die(humanoid)
	rawset(humanoid, "__dead", true)
	if humanoid.Parent then
		for _, node in collect(humanoid.Parent, {}) do
			if node.__className == "AnimationConstraint" then node.Enabled = false end
		end
	end
	fire(humanoid.__signals, "Died")
	for _, item in if humanoid.Parent then humanoid.Parent:GetChildren() else {} do
		if item.__className == "Tool" then dropGrip(item) end
	end
	local onDied = humanoid.__ctx.onDied
	if onDied then onDied(humanoid) end
end

local function changed(self, key, value, old)
	if self.__signals.Changed then
		if not Types.isA(self.__className, "ValueBase") then
			fire(self.__signals, "Changed", key)
		elseif key == "Value" then
			fire(self.__signals, "Changed", value)
		end
	end
	if self.__propSignals[key] then fire(self.__propSignals, key) end
	if key == "Name" and self.Parent then fire(self.Parent.__signals, "__ChildRenamed", self) end
	if key == "Health" and Types.isA(self.__className, "Humanoid") then
		fire(self.__signals, "HealthChanged", value)
		if old > 0 and value <= 0 then
			local dying = self.__ctx.dying
			if dying then table.insert(dying, self) elseif not rawget(self, "__dead") then die(self) end
		end
	end
end

local function listening(node, event)
	local out = nil
	while node do
		local sig = node.__signals[event]
		if sig and #sig.connections > 0 then
			out = out or {}
			table.insert(out, sig)
		end
		node = rawget(node, "__parent")
	end
	return out
end

local function announce(node, signals, onTag, added)
	local tags = if onTag and added and next(node.__tags) then node:GetTags() else nil
	for _, sig in signals do sig:Fire(node) end
	if onTag and not added and next(node.__tags) then tags = node:GetTags() end
	if tags then
		for _, tag in tags do
			if node.__tags[tag] then onTag(node, tag, added) end
		end
	end
	if #node.__children == 0 then return end
	for _, child in table.clone(node.__children) do
		if rawget(child, "__parent") == node then announce(child, signals, onTag, added) end
	end
end

local function isLive(node, game)
	while node do
		if node == game then return true end
		node = rawget(node, "__parent")
	end
	return false
end

function Instance.stepDeaths(ctx)
	local dying = ctx.dying
	if #dying == 0 then return end
	ctx.dying = {}
	for _, humanoid in dying do
		if not rawget(humanoid, "__dead") and humanoid.__props.Health <= 0 and isLive(humanoid, ctx.workspace)
			and (humanoid.Parent:FindFirstChild("HumanoidRootPart") or humanoid.Parent:FindFirstChild("Torso")) then die(humanoid) end
	end
end

local function rightArm(character)
	return character:FindFirstChild("Right Arm") or character:FindFirstChild("RightHand")
end

local function makeGrip(tool, handle)
	local ctx, holder = tool.__ctx, rawget(tool, "__holder")
	if ctx.vmRole == "client" or not handle or not ctx.scheduler then return end
	ctx.scheduler:defer(function()
		local humanoid = holder:FindFirstChildOfClass("Humanoid")
		local arm = rightArm(holder)
		if rawget(tool, "__holder") ~= holder or rawget(tool, "__grip") or handle.Parent ~= tool or not arm
			or not humanoid or humanoid.Health <= 0 then return end
		local weld = Instance.new("Weld", ctx)
		weld.Name = "RightGrip"
		weld.Part0, weld.Part1 = arm, handle
		weld.C0, weld.C1 = CF.new(0, -1, 0) * CF.Angles(-math.pi / 2, 0, 0), tool.Grip
		weld.Parent = arm
		rawset(tool, "__grip", weld)
	end)
end

local function waitForPickup(tool, handle)
	local ctx = tool.__ctx
	if ctx.vmRole ~= "server" or rawget(tool, "__pickup") or not handle or tool.Parent ~= ctx.workspace then return end
	rawset(tool, "__pickupHandle", handle)
	rawset(tool, "__pickup", handle.Touched:Connect(function(hit)
		if ctx.scheduler:clock() - (rawget(tool, "__droppedAt") or -math.huge) < 0.07 then return end
		local character = hit.Parent
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if humanoid and humanoid.Health > 0 and tool.Parent == ctx.workspace and not character:FindFirstChildOfClass("Tool") and ctx.vm.services.Players:GetPlayerFromCharacter(character) then
			humanoid:EquipTool(tool)
		end
	end))
end

local function updateTool(tool, arriving)
	local ctx = tool.__ctx
	local parent, held = tool.Parent, rawget(tool, "__holder")
	local handle = tool:FindFirstChild("Handle")
	if handle and not handle:IsA("BasePart") then handle = nil end
	local ready = parent ~= nil and (handle ~= nil or not tool.RequiresHandle)
		and parent:FindFirstChildOfClass("Humanoid") ~= nil and (handle == nil or rightArm(parent) ~= nil)
	local pickup = rawget(tool, "__pickup")
	if pickup and (parent ~= ctx.workspace or rawget(tool, "__pickupHandle") ~= handle) then
		pickup:Disconnect()
		rawset(tool, "__pickup", nil)
	end
	if held and not (ready and parent == held) then
		rawset(tool, "__holder", nil)
		dropGrip(tool)
		if handle and ctx.vmRole ~= "client" then handle.CanCollide = true end
		if ctx.scheduler then rawset(tool, "__droppedAt", ctx.scheduler:clock()) end
		fire(tool.__signals, "Unequipped")
		held = nil
	end
	if not arriving then return end
	if ready and not held and ctx.workspace and isLive(parent, ctx.workspace) then
		rawset(tool, "__holder", parent)
		if handle and ctx.vmRole ~= "client" then handle.CanCollide = false end
		makeGrip(tool, handle)
		ctx.toolMouse = ctx.toolMouse or Instance.new("Mouse", ctx)
		fire(tool.__signals, "Equipped", ctx.toolMouse)
	end
	waitForPickup(tool, handle)
end

local function announceAncestry(node, moved, parent)
	if #node.__children > 0 then
		for _, child in table.clone(node.__children) do
			if rawget(child, "__parent") == node then announceAncestry(child, moved, parent) end
		end
	end
	if node.__signals.AncestryChanged then fire(node.__signals, "AncestryChanged", moved, parent) end
	if node.__className == "Tool" then updateTool(node, true) end
end

local function refused(self, parent)
	if not rawget(self, "__parentChanging") then return false end
	local onWarn = self.__ctx.onWarn
	if onWarn then
		onWarn(string.format("Something unexpectedly tried to set the parent of %s to %s while trying to set the parent of %s. Current parent is %s.",
			self.Name, if parent then parent.Name else "NULL", self.Name, if self.Parent then self.Parent.Name else "NULL"))
	end
	return true
end

-- Tell a physics index which nodes to look at again. Past the size of the index a rebuild is
-- cheaper, and nothing else would release the nodes if no query ever comes.
function Instance.markSpatial(index, nodes)
	if not index.pending then return end
	index.pendingCount += #nodes
	if index.pendingCount > index.size + 1000 then index.pending = nil else table.insert(index.pending, nodes) end
end

local function setParent(self, parent, silent, destroying)
	local old = rawget(self, "__parent")
	if old == parent then return end
	assert(not parent or (type(parent) == "table" and rawget(parent,"__rbxType") == "Instance"), "invalid Parent")
	if parent and self.__destroyed or rawget(self, "__destroying") and not self.__destroyed then
		error(string.format("The Parent property of %s is locked, current parent: %s, new parent %s", self.Name,
			if old then old.Name else "NULL", if parent then parent.Name else "NULL"), 3)
	end
	assert(not isLive(parent, self), "cyclic Parent")
	local holder = if destroying then nil else old
	while holder do
		if rawget(holder, "__destroying") then error("trying to set locked parent!", 3) end
		holder = rawget(holder, "__parent")
	end
	if rawget(self, "__parentChanging") and refused(self, parent) then return end
	rawset(self, "__parentChanging", true)
	local ctx = self.__ctx
	ctx.moving = (ctx.moving or 0) + 1
	local left, entered = nil, nil
	if ctx.onTag then
		local before, after = isLive(old, ctx.game), isLive(parent, ctx.game)
		if before and not after then left = ctx.onTag elseif after and not before then entered = ctx.onTag end
	end
	if old then
		if not silent then
			local signals = listening(old, "DescendantRemoving")
			if signals or left then announce(self, signals or {}, left, false) end
			if parent and parent:IsDescendantOf(self) then
				rawset(self, "__parentChanging", nil)
				ctx.moving -= 1
				error("cyclic Parent", 3)
			end
		end
		table.remove(old.__children, table.find(old.__children, self))
	end
	local nodes = collect(self, {self})
	rawset(self, "__parent", parent)
	if parent then table.insert(parent.__children, self) end
	-- Scoped invalidation: VFX folders, values and GUI reparenting skip the spatial rebuild,
	-- and non-GUI trees skip the layout cache flush.
	local scripts, wantScripts = nil, parent ~= nil and self.__ctx.onScriptParented ~= nil
	local spatial, gui = false, isGui(self.__className)
		or (old ~= nil and isGui(old.__className)) or (parent ~= nil and isGui(parent.__className))
	for _, node in nodes do
		local class = node.__className
		if not spatial and isSpatial(class) then spatial = true end
		if not gui and isGui(class) then gui = true end
		if class == "Humanoid" and parent and ctx.dying and node.__props.Health <= 0 then table.insert(ctx.dying, node) end
		if wantScripts then
			if class == "Script" or class == "LocalScript" then
				scripts = scripts or {}
				table.insert(scripts, node)
			end
		end
	end
	if spatial then
		for _, node in {old or false, parent or false} do
			while node do
				local index = rawget(node, "__physicsIndex")
				if index then Instance.markSpatial(index, nodes) end
				node = rawget(node, "__parent")
			end
		end
	end
	if gui then invalidate(self, "Parent", old or false) end
	if self.__className == "Highlight" then trackHighlight(self, parent) end
	if silent then
		rawset(self, "__parentChanging", nil)
		ctx.moving -= 1
		return
	end
	replicate(self, "parent", parent)
	if old then fire(old.__signals, "ChildRemoved", self) end
	if parent then
		local signals = listening(parent, "DescendantAdded")
		if signals or entered then announce(self, signals or {}, entered, true) end
		fire(parent.__signals, "ChildAdded", self)
	end
	if self.__className == "Tool" then updateTool(self) end
	announceAncestry(self, self, parent)
	if self.__props.Name == "Handle" then
		if old and old.__className == "Tool" then updateTool(old) end
		if parent and parent.__className == "Tool" then updateTool(parent, true) end
	elseif parent and (self.__props.Name == "Right Arm" or self.__props.Name == "RightHand") then
		for _, child in parent:GetChildren() do
			if child.__className == "Tool" then updateTool(child, true) end
		end
	end
	changed(self, "Parent", parent, old)
	rawset(self, "__parentChanging", nil)
	ctx.moving -= 1
	mutate(self, "parent", parent, old)
	if scripts then
		for _, node in scripts do self.__ctx.onScriptParented(node) end
	end
end

function Methods:GetAttribute(key) return self.__attributes[key] end
function Methods:GetAttributes() return table.clone(self.__attributes) end
local attributeTypes = {}
for name in ("nil string boolean number UDim UDim2 BrickColor Color3 Vector2 Vector3 CFrame NumberSequence ColorSequence NumberRange Rect Font EnumItem"):gmatch("%S+") do
	attributeTypes[name] = true
end
function Methods:SetAttribute(key, value)
	value = D.fromRoblox(value)
	if type(key) ~= "string" or #key > 100 or not key:find("^[%w_%./%-]+$") or key:find("^RBX") then
		error(string.format("Attribute name '%s' is invalid", tostring(key)), 2)
	end
	if not attributeTypes[D.typeof(value)] then
		error(D.scriptTypeof(value) .. " is not a supported attribute type", 2)
	end
	local old = self.__attributes[key]
	if old == value then return end
	self.__attributes[key] = value
	replicate(self, "attr", key, value)
	fire(self.__signals, "AttributeChanged", key)
	fire(self.__attrSignals, key)
	mutate(self, "attr", key, value, old)
end
function Instance.receiveAttribute(self, key, value)
	local old = self.__attributes[key]
	self.__attributes[key] = value
	fire(self.__signals, "AttributeChanged", key)
	fire(self.__attrSignals, key)
	mutate(self, "attr", key, value, old)
end
function Methods:GetAttributeChangedSignal(key) return signal(self, self.__attrSignals, key) end
function Methods:GetPropertyChangedSignal(key)
	if not self.__propSignals[key] and key ~= "Parent" and key ~= "ClassName" and self.__props[key] == nil
		and not Types.hasProperty(self.__className, key) then
		error(string.format("%s is not a valid property name.", tostring(key)), 2)
	end
	return signal(self, self.__propSignals, key)
end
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
	replicate(self, "tag", tag, add)
	local ctx = self.__ctx
	ctx.tagged = ctx.tagged or {}
	ctx.tagged[tag] = ctx.tagged[tag] or setmetatable({}, {__mode="k"})
	ctx.tagSeq = (ctx.tagSeq or 0) + 1
	ctx.tagged[tag][self] = if add then ctx.tagSeq else nil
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
	local children = self:GetChildren()
	for i = #children, 1, -1 do children[i]:Destroy() end
end

local function destroy(self, doomed)
	if self.__destroyed or rawget(self, "__destroying") then return end
	rawset(self, "__destroying", true)
	fire(self.__signals, "Destroying")
	local stays = refused(self, nil)
	if not stays then
		self.__destroyed = true
		setParent(self, nil, false, true)
	end
	rawset(self, "__destroying", nil)
	if #self.__children > 0 then
		for _, child in self:GetChildren() do
			if not doomed or doomed[child] then destroy(child, doomed) end
		end
	end
	if not stays and next(self.__tags) ~= nil then
		for _, tag in self:GetTags() do self:RemoveTag(tag) end
	end
	for _, dict in {self.__signals, self.__attrSignals, self.__propSignals} do
		for _, sig in dict do
			if stays then sig:DisconnectAll() else sig:Destroy() end
		end
	end
	if stays then return end
	replicate(self, "destroy")
	mutate(self, "destroy")
end
function Methods:Destroy() destroy(self) end
Instance.destroyOnly = destroy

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
		copy.__contentObject, copy.__meshBounds = rawget(node, "__contentObject"), rawget(node, "__meshBounds")
		if type(copy.__contentObject) == "table" and copy.__contentObject.__owners then
			copy.__contentObject.__owners[copy] = true
		end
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

local function degrees(x,y,z) return V.new(math.deg(x), math.deg(y), math.deg(z)) end
-- Angles of a part or attachment are derived on read: most CFrame writes never need them.
local angleKeys = {
	Orientation = function(cf) return degrees(cf:ToOrientation()) end,
	Rotation = function(cf) return degrees(cf:ToEulerAnglesXYZ()) end,
}
local function readProp(props, key)
	local value = props[key]
	if value == nil and angleKeys[key] and props.CFrame then return angleKeys[key](props.CFrame) end
	return value
end

local layoutGetters = {AbsolutePosition="getAbsolutePosition", AbsoluteSize="getAbsoluteSize",
	AbsoluteRotation="getAbsoluteRotation", AbsoluteContentSize="getAbsoluteContentSize",
	TextBounds="getTextBounds", TextFits="getTextFits"}

function Methods:_rawGet(key)
	if key == "Parent" then return rawget(self, "__parent") end
	if key == "ClassName" then return self.__className end
	return readProp(self.__props, key)
end

-- Methods whose names are also likely child names ("Play", "Clear", "Move") exist only on the
-- classes that have them, so menu.Play still finds the button.
local methodClasses = {
	Play="Sound VideoFrame AudioPlayer", Stop="Sound AudioPlayer", Pause="Sound VideoFrame", Resume="Sound", Fire="BindableEvent", Invoke="BindableFunction",
	FireServer="BaseRemoteEvent", FireClient="BaseRemoteEvent", FireAllClients="BaseRemoteEvent",
	InvokeServer="RemoteFunction", InvokeClient="RemoteFunction", Emit="ParticleEmitter", Clear="ParticleEmitter Trail",
	Move="Humanoid Player", MoveTo="Humanoid Model", GetState="Humanoid", ChangeState="Humanoid", TakeDamage="Humanoid",
	SetStateEnabled="Humanoid", GetStateEnabled="Humanoid",
	CanSetNetworkOwnership="BasePart", GetJoints="BasePart", GetConnectedParts="BasePart",
	Spherecast="WorldRoot", Blockcast="WorldRoot",
	EquipTool="Humanoid", UnequipTools="Humanoid", Activate="Tool", Deactivate="Tool",
}
local methodCache = {}
local function methodFor(className, key)
	local classes = methodClasses[key]
	if not classes then return Methods[key] end
	local cache = methodCache[className]
	if not cache then
		cache = {}
		methodCache[className] = cache
	end
	local hit = cache[key]
	if hit == nil then
		hit = false
		for base in classes:gmatch("%S+") do
			if Types.isA(className, base) then hit = Methods[key] break end
		end
		cache[key] = hit
	end
	return hit
end

-- A real Roblox member the simulator does not cover: reported as incomplete coverage.
local function recordGap(self, key: string, kind: string?)
	local ctx = self.__ctx
	local gaps = ctx.simGaps
	if not gaps then
		gaps = {}
		ctx.simGaps = gaps
	end
	local id = self.__className .. ":" .. key
	local gap = gaps[id]
	if gap then
		gap.count += 1
	else
		gaps[id] = {className=self.__className, member=key, kind=kind, count=1, samplePath=self:GetFullName()}
	end
end

Instance.recordGap = recordGap

function Instance.recordDynamicAnimationConstraint(inst)
	if rawget(inst, "__kinematicGap") then return end
	rawset(inst, "__kinematicGap", true)
	recordGap(inst, "IsKinematic", "Property")
end

function Instance.attachmentFrame(att, posed, linked)
	if not att or not att:IsA("Attachment") then return nil, nil end
	local cf
	repeat
		if linked then linked[att] = true end
		local offset = att.CFrame
		if posed and att.ClassName == "Bone" then offset *= att.Transform end
		cf = if cf then offset * cf else offset
		att = att.Parent
	until not att or not att:IsA("Attachment")
	return if att and att:IsA("BasePart") then att else nil, cf
end

local function attachmentWorld(att, posed)
	local owner, offset = Instance.attachmentFrame(att, posed)
	return if owner then owner.CFrame * offset else offset
end

local direct = {}
local derived = {ContentText=true, WorldPivot=true, Mass=true, CenterOfMass=true, AssemblyMass=true, AssemblyRootPart=true,
	AssemblyCenterOfMass=true, WorldCFrame=true, WorldPosition=true, WorldAxis=true, WorldSecondaryAxis=true,
	Axis=true, SecondaryAxis=true, TransformedCFrame=true, TransformedWorldCFrame=true}
function Instance:__index(key)
	if key == "Parent" then return rawget(self, "__parent") end
	local known = direct[key]
	if known == true then
		local value = self.__props[key]
		if value ~= nil then return value end
	elseif known then return known
	elseif key == "ClassName" then return self.__className end
	if type(key) == "string" and string.byte(key, 1) == 95 and string.byte(key, 2) == 95 then return nil end
	local method = methodFor(self.__className, key)
	if method then return method end
	local getter = layoutGetters[key]
	local layout = self.__ctx.layoutProvider
	if getter and layout and layout[getter] then
		local root = layout.rootOf and layout:rootOf(self)
			or self:FindFirstAncestorWhichIsA("BasePlayerGui") or self.__ctx.playerGui or self
		local value = layout[getter](layout, self, root, self.__ctx.viewport, self.__ctx.guiInset)
		if value ~= nil then return value end
	end
	local props = self.__props
	if key == "ContentText" and props.Text then return props.Text end
	if key == "WorldPivot" and props.PrimaryPart then return props.PrimaryPart:GetPivot() end
	if key == "Mass" then return self:GetMass() end
	if key == "CenterOfMass" then return V.zero end
	if (key == "AssemblyMass" or key == "AssemblyRootPart" or key == "AssemblyCenterOfMass") and self:IsA("BasePart") then
		local physics, workspace = self.__ctx.physicsProvider, self.__ctx.workspace
		local root, list = self, {self}
		if physics and physics.getAssembly and workspace and self:IsDescendantOf(workspace) then
			root, list = physics:getAssembly(workspace, self)
		end
		if key == "AssemblyRootPart" then return root end
		local mass, moment = 0, V.zero
		for _, part in list do
			if part == root or not part.__props.Massless then
				local m = part:GetMass()
				mass += m
				moment += part.__props.Position * m
			end
		end
		return if key == "AssemblyMass" then mass else moment / mass
	end
	if self.__className == "Bone" then
		if key == "TransformedCFrame" then return props.CFrame * props.Transform end
		if key == "TransformedWorldCFrame" then return attachmentWorld(self, true) end
	end
	if self.__className == "Attachment" or self.__className == "Bone" then
		if key == "Axis" then return props.CFrame.RightVector end
		if key == "SecondaryAxis" then return props.CFrame.UpVector end
		if key == "WorldCFrame" or key == "WorldPosition" or key == "WorldAxis" or key == "WorldSecondaryAxis" then
			local cf = attachmentWorld(self, self.__className ~= "Bone")
			if key == "WorldCFrame" then return cf end
			if key == "WorldAxis" then return cf.RightVector end
			if key == "WorldSecondaryAxis" then return cf.UpVector end
			return cf.Position
		end
	end
	local value = readProp(props, key)
	if value ~= nil then
		if type(key) == "string" and Methods[key] == nil and not getter and not derived[key] then direct[key] = true end
		return value
	end
	if self.__signals[key] or hasEvent(self.ClassName, key) then return signal(self, self.__signals, key) end
	if Types.hasProperty(self.ClassName, key) then
		if Types.isNewerProperty(self.__className, key) then
			recordGap(self, key, "Property")
			return Types.newerDefault(self.__className, key)
		end
		local ctx = self.__ctx
		if ctx.trackNilProps then
			local reads = ctx.nilPropReads
			if not reads then
				reads = {}
				ctx.nilPropReads = reads
			end
			local id = self.__className .. ":" .. tostring(key)
			if not reads[id] then
				reads[id] = {className=self.__className, member=key, samplePath=self:GetFullName()}
			end
		end
		return nil
	end
	local child = Methods.FindFirstChild(self, key)
	if child then return child end
	local real, kind = Types.isReflectedMember(self.__className, key)
	if real then
		recordGap(self, key, kind)
		-- Connecting to an event that never fires here is harmless; calling a missing method is not.
		if kind == "Event" then return signal(self, self.__signals, key) end
		error(string.format('[rbxsim-gap] %s is a real Roblox %s of %s "%s" not yet implemented in rbxsim (fix rbxsim, do not patch game src)',
			tostring(key), kind or "member", self.__className, self:GetFullName()), 2)
	end
	error(string.format('%s is not a valid member of %s "%s"', tostring(key), self.ClassName, self:GetFullName()), 2)
end

local palette, reds, greens, blues = {}, {}, {}, {}
local brickCache = {}
local function nearestBrick(color)
	local key = math.floor(color.R * 255 + 0.5) * 65536 + math.floor(color.G * 255 + 0.5) * 256 + math.floor(color.B * 255 + 0.5)
	if brickCache[key] then return brickCache[key] end
	if #palette == 0 then
		for i = 1, 128 do
			local brick = r.BrickColor.palette(i)
			local c = brick.Color
			palette[i], reds[i], greens[i], blues[i] = brick, c.R, c.G, c.B
		end
	end
	local red, green, blue = color.R, color.G, color.B
	local best, distance = nil, math.huge
	for i, brick in palette do
		local d = (red-reds[i])^2 + (green-greens[i])^2 + (blue-blues[i])^2
		if d < distance then best, distance = brick, d end
	end
	brickCache[key] = best
	return best
end

local function writes(names)
	local kind = {}
	for name in ("WorldPivot Health CameraMinZoomDistance CameraMaxZoomDistance CameraType CameraSubject Character CFrame Grip " .. names):gmatch("%S+") do
		kind[name] = true
	end
	return kind
end
local spatialKind = writes("Position Orientation Rotation Size Color BrickColor Velocity RotVelocity AssemblyLinearVelocity AssemblyAngularVelocity")
local soundKind, scriptKind, guiKind, plainKind = writes("Playing IsPlaying"), writes("Enabled Disabled RunContext"), writes(""), writes("")
local textKind = writes("Font FontFace")
local setKinds = {}
local function setKind(className)
	local kind = setKinds[className]
	if kind == nil then
		kind = if Types.isA(className, "BasePart") or Types.isA(className, "Attachment") then spatialKind
			elseif Types.isA(className, "Sound") then soundKind
			elseif Types.isA(className, "BaseScript") then scriptKind
			elseif className == "TextLabel" or className == "TextButton" or className == "TextBox" then textKind
			elseif isGui(className) then guiKind else plainKind
		setKinds[className] = kind
	end
	return kind
end
function Instance.setCharacter(player, character, respawned)
	local props = player.__props
	local old = props.Character
	if old and not respawned then
		fire(player.__signals, "CharacterRemoving", old)
		local workspace = player.__ctx.workspace
		if player.__ctx.vmRole == "server" and workspace and old:IsDescendantOf(workspace) then old.Parent = nil end
	end
	props.Character = character
	replicate(player, "prop", "Character", character)
	if character then fire(player.__signals, "CharacterAdded", character) end
	changed(player, "Character", character, old)
	mutate(player, "prop", "Character", character, old)
end

local items = {}
local function convert(value)
	local result = D.fromRoblox(value)
	if rawequal(result, value) and typeof(value) == "EnumItem" then items[value] = true end
	return result
end

local partMoved = {"AssemblyCenterOfMass", "Orientation", "Rotation"}
local attachmentMoved = {"Orientation", "Rotation"}
local function announceMove(self)
	if not self.__signals.Changed and next(self.__propSignals) == nil then return end
	changed(self, "CFrame")
	changed(self, "Position")
	for _, name in if self:IsA("Attachment") then attachmentMoved else partMoved do
		if self.__signals.Changed or self.__propSignals[name] then changed(self, name) end
	end
end
-- A move leaves Position out and the first read fills it in: most moves are never read back.
local pending = {
	__index = function(props, key)
		if key ~= "Position" then return nil end
		local cf = props.CFrame
		local position = if cf then cf.Position else nil
		props.Position = position
		return position
	end,
	__iter = function(props)
		local _ = props.Position
		return next, props
	end,
}
local function place(props, cf)
	local old = props.CFrame
	if getmetatable(cf) == CF and getmetatable(old) == CF then
		if old.__p == cf.__p and old == cf then return false end
		if rawget(props, "Position") ~= nil then props.Position = nil end
		if getmetatable(props) == nil then setmetatable(props, pending) end
	else
		if old == cf then return false end
		props.Position = cf.Position
	end
	props.CFrame = cf
	return true
end
function Methods:_rawSet(key, value, silent)
	local item = nil
	if type(value) == "userdata" then
		item = items[value]
		if not item then value = D.fromRoblox(value) end
	end
	if key == "Parent" then return setParent(self, value, silent) end
	local props = self.__props
	local kind = setKind(self.__className)
	if self.__className == "Attachment" or self.__className == "Bone" then
		if key == "WorldCFrame" or key == "WorldPosition" or key == "WorldAxis" or key == "WorldSecondaryAxis" then
			local parent = attachmentWorld(self, self.__className ~= "Bone") * props.CFrame:Inverse()
			if key == "WorldCFrame" then key, value = "CFrame", parent:ToObjectSpace(value)
			elseif key == "WorldPosition" then key, value = "Position", parent:PointToObjectSpace(value)
			else key, value = key:sub(6), parent:VectorToObjectSpace(value) end
		end
		if key == "Axis" or key == "SecondaryAxis" then
			local cf = props.CFrame
			if key == "SecondaryAxis" then value -= cf.RightVector * cf.RightVector:Dot(value) end
			if value.Magnitude < 1e-6 then return end
			value = if key == "Axis" then CF.fromRotationBetweenVectors(cf.RightVector, value) * cf.Rotation + cf.Position
				else CF.fromMatrix(cf.Position, cf.RightVector, value.Unit, cf.RightVector:Cross(value.Unit))
			key = "CFrame"
		end
	end
	if not kind[key] then
		local old = props[key]
		if item and rawequal(old, value) or old == value then return end
		props[key] = value
		if kind == guiKind or kind == textKind then invalidate(self, key) end
		if silent then return end
		if self.__className == "Bone" and key == "Transform" then
			replicate(self, "pose", key, value, old)
			if self.__ctx.vmRole == "client" then self.__ctx._animDirty = true end
		else
			replicate(self, "prop", key, value, old)
		end
		changed(self, key, value, old)
		mutate(self, "prop", key, value, old)
		return
	end
	if key == "CFrame" and value and kind == spatialKind then
		local old = props.CFrame
		if not place(props, value) or silent then return end
		replicate(self, "prop", key, value, old)
		announceMove(self)
		mutate(self, "prop", key, value, old)
		return
	end
	if key == "Font" and kind == textKind and value ~= nil and value.Name == "Unknown" then return end
	local old = if kind == spatialKind then readProp(props, key) else props[key]
	if key == "WorldPivot" then self.__pivotSet = true end
	local ctx = self.__ctx
	local limited = not (ctx.receiving == self and ctx.receivingKey == key and ctx.receivingValue == value)
	if key == "Health" and limited and type(value) == "number" and self.__className == "Humanoid" then
		value = math.clamp(value, 0, math.max(0, props.MaxHealth))
	elseif key == "CameraMinZoomDistance" and limited and self.__className == "Player" then value = math.min(value, props.CameraMaxZoomDistance)
	elseif key == "CameraMaxZoomDistance" and limited and self.__className == "Player" then value = math.max(value, props.CameraMinZoomDistance)
	elseif (key == "CameraType" or key == "CameraSubject") and not silent then
		-- Handing the camera over counts even when the value stays the same.
		rawset(self, "__userCFrame", false)
		rawset(self, "__pinned", false)
	end
	if old == value then return end
	if key == "Character" and self.__className == "Player" and not silent then return Instance.setCharacter(self, value) end
	local moved, twin, twinValue, twinOld = false, nil, nil, nil
	if kind == spatialKind then
		local cf
		if key == "Position" then cf = props.CFrame.Rotation + value
		elseif key == "Orientation" or key == "Rotation" then
			local angles = if key == "Orientation" then CF.fromOrientation else CF.Angles
			cf = angles(math.rad(value.X), math.rad(value.Y), math.rad(value.Z)) + props.Position
		elseif key == "Color" and not silent then twin, twinValue = "BrickColor", nearestBrick(value)
		elseif key == "BrickColor" then twin, twinValue = "Color", value.Color
		elseif key == "Velocity" then twin, twinValue = "AssemblyLinearVelocity", value
		elseif key == "AssemblyLinearVelocity" then twin, twinValue = "Velocity", value
		elseif key == "RotVelocity" then twin, twinValue = "AssemblyAngularVelocity", value
		elseif key == "AssemblyAngularVelocity" then twin, twinValue = "RotVelocity", value
		end
		if cf then
			place(props, cf)
			moved = true
		end
	elseif kind == soundKind and (key == "Playing" or key == "IsPlaying") then
		twin, twinValue = if key == "Playing" then "IsPlaying" else "Playing", value
	elseif kind == scriptKind and (key == "Enabled" or key == "Disabled") then
		twin, twinValue = if key == "Enabled" then "Disabled" else "Enabled", not value
	elseif kind == textKind and value ~= nil and (key == "Font" or key == "FontFace") then
		twin, twinValue = if key == "Font" then "FontFace" else "Font", if key == "Font" then Fonts.fromEnum(value) else Fonts.toEnum(value)
	elseif not silent and self.__className == "Camera" and key == "CFrame" then
		rawset(self, "__userCFrame", true)
	end
	if twin then
		twinOld = props[twin]
		if twinOld == twinValue then twin = nil else props[twin] = twinValue end
	end
	if not (kind == spatialKind and angleKeys[key]) then props[key] = value end
	if kind == guiKind or kind == textKind then invalidate(self, key) end
	if not silent then
		replicate(self, "prop", key, value, old)
		if moved then
			announceMove(self)
		else
			changed(self, key, value, old)
			if twin then changed(self, twin, twinValue, twinOld) end
			if key == "Grip" and rawget(self, "__grip") then rawget(self, "__grip").C1 = value end
			if key == "Size" and kind == spatialKind then
				changed(self, "AssemblyMass")
				changed(self, "Mass")
			end
		end
		mutate(self, "prop", key, value, old)
	end
	if kind == scriptKind and (key == "Enabled" or key == "Disabled" or key == "RunContext") and self.__ctx.onScriptToggled then
		self.__ctx.onScriptToggled(self)
	end
end

function Instance:__newindex(key, value)
	if type(key) ~= "string" then key:sub(1, 2) end
	if string.byte(key, 1) == 95 and string.byte(key, 2) == 95 then rawset(self,key,value) return end
	if key == "ClassName" or (key == "CurrentAngle" and self.__className == "HingeConstraint")
		or (key == "CurrentPosition" and self.__className == "PrismaticConstraint")
		or ((key == "TransformedCFrame" or key == "TransformedWorldCFrame") and self.__className == "Bone") then
		error("Unable to assign property "..key..". Property is read only", 2)
	end
	if getmetatable(value) == CF then
		if key == "Transform" then
			local class = self.__className
			if class == "Motor6D" or class == "AnimationConstraint" or class == "Bone" then return Methods._rawSet(self, key, value) end
		elseif key == "CFrame" and setKind(self.__className) == spatialKind then
			return Methods._rawSet(self, key, value)
		end
	end
	if key ~= "Parent" then
		if type(value) == "userdata" and not items[value] then value = convert(value) end
		local ok, result = Types.coerce(self.__className, key, value)
		if ok then
			value = result
		elseif result then
			-- rbxsim has no default for this property, so the game read nil from it: writing that back
			-- (save, change, restore) is not the game's mistake.
			if value == nil and self.__props[key] == nil then return end
			error(result, 2)
		elseif self.__props[key] == nil and type(value) ~= "function" then
			error(string.format('%s is not a valid member of %s "%s"', tostring(key), self.__className, self:GetFullName()), 2)
		end
	end
	if key == "IsKinematic" and value == false and self.__className == "AnimationConstraint" then
		Instance.recordDynamicAnimationConstraint(self)
	end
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
		-- The world step walks it there; MoveToFinished fires on arrival or after 8 seconds.
		local ctx = self.__ctx
		ctx.walkers = ctx.walkers or {}
		if not self.__walk then table.insert(ctx.walkers, self) end
		self.__walk = {left=8}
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
local function impulseRoot(part)
	local ctx = part.__ctx
	local physics, workspace = ctx.physicsProvider, ctx.workspace
	if physics and physics.getAssemblyRoot and workspace and part:IsDescendantOf(workspace) then
		return physics:getAssemblyRoot(workspace, part)
	end
	return part
end
function Methods:ApplyImpulse(v)
	local root = impulseRoot(self)
	if not root.Anchored then root.AssemblyLinearVelocity += v / math.max(root:GetMass(), 1e-6) end
end
function Methods:ApplyAngularImpulse(v)
	local root = impulseRoot(self)
	if not root.Anchored then root.AssemblyAngularVelocity += v / math.max(root:GetMass(), 0.1) end
end
function Methods:CanSetNetworkOwnership()
	if self.Anchored or impulseRoot(self).Anchored then return false, "Anchored" end
	return true, ""
end
function Methods:GetJoints()
	local ws = self:FindFirstAncestorOfClass("Workspace")
	local physics = self.__ctx.physicsProvider
	return if ws and physics then physics:getJoints(ws, self) else {}
end
function Methods:GetConnectedParts(recursive)
	local ws = self:FindFirstAncestorOfClass("Workspace")
	local physics = self.__ctx.physicsProvider
	return if ws and physics then physics:getConnectedParts(ws, self, recursive) else {}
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
	if self.Parent and self.Parent:FindFirstChildOfClass("ForceField") then return end
	self.Health -= amount
end
local function relay(self, act, character, arg)
	local router = self.__ctx.remoteRouter
	if router and character then router:relay(self, act, character, arg) end
end
local function unequip(humanoid)
	local character = humanoid.Parent
	if not character then return false end
	local services = humanoid.__ctx.vm and humanoid.__ctx.vm.services
	local player = services and services.Players:GetPlayerFromCharacter(character)
	local pack = player and player:FindFirstChildOfClass("Backpack")
	local free = true
	for _, tool in character:GetChildren() do
		if tool.__className ~= "Tool" then continue end
		if rawget(tool, "__parentChanging") then free = false end
		tool.Parent = pack
	end
	return free
end
local function equip(humanoid, tool)
	if not humanoid.Parent then return end
	unequip(humanoid)
	if tool and not tool.__destroyed then tool.Parent = humanoid.Parent end
end
function Methods:EquipTool(tool)
	if type(tool) ~= "table" or rawget(tool, "__rbxType") ~= "Instance" or tool.__className ~= "Tool" then return end
	local character = self.Parent
	equip(self, tool)
	if self.__ctx.vmRole == "client" then relay(self, equip, character, if tool.__destroyed then nil else tool) end
end
function Methods:UnequipTools()
	local character = self.Parent
	if unequip(self) and self.__ctx.vmRole == "client" then relay(self, unequip, character) end
end
local function use(event)
	local function act(tool)
		if tool.Enabled and (tool.__ctx.vmRole == "client" or rawget(tool, "__holder")) then fire(tool.__signals, event) end
	end
	return function(tool)
		local character = rawget(tool, "__holder")
		if not character or not tool.Enabled then return end
		act(tool)
		relay(tool, act, character)
	end
end
Methods.Activate, Methods.Deactivate = use("Activated"), use("Deactivated")
function Methods:Move(dir, relative)
	local workspace = self.__ctx.workspace
	if relative and workspace and workspace.CurrentCamera then
		dir = workspace.CurrentCamera.CFrame:VectorToWorldSpace(dir)
	end
	self.MoveDirection = dir
	self.__walk = nil
	fire(self.__signals, "Running", dir.Magnitude * self.WalkSpeed)
end
function Methods:GetAppliedDescription()
	local description = self:FindFirstChildOfClass("HumanoidDescription")
	return (description and description:Clone()) or Instance.new("HumanoidDescription", self.__ctx)
end

function Methods:GetState() return self.__state or E.HumanoidStateType.Running end
function Methods:GetStateEnabled(state)
	local disabled = rawget(self, "__disabledStates")
	return not (disabled and disabled[state])
end
function Methods:SetStateEnabled(state, enabled)
	if self:GetStateEnabled(state) == enabled then return end
	local disabled = rawget(self, "__disabledStates") or {}
	rawset(self, "__disabledStates", disabled)
	disabled[state] = if enabled then nil else true
	fire(self.__signals, "StateEnabledChanged", state, enabled)
end
local states = E.HumanoidStateType
local recoveryTime = {[states.Ragdoll]=1, [states.FallingDown]=3, [states.GettingUp]=0.25}
function Methods:ChangeState(state)
	if state ~= E.HumanoidStateType.Dead and not self:GetStateEnabled(state) then return end
	local old = self:GetState()
	if old == state then return end
	self.__state = state
	local ctx = self.__ctx
	if recoveryTime[state] then ctx.recovering = ctx.recovering or {} end
	if ctx.recovering then ctx.recovering[self] = recoveryTime[state] end
	if recoveryTime[old] then fire(self.__signals, old.Name, false) end
	fire(self.__signals, "StateChanged", old, state)
	if recoveryTime[state] and self.__state == state then fire(self.__signals, state.Name, true) end
end
function Instance.stepHumanoids(ctx, dt)
	local active = ctx and ctx.recovering
	if not active then return end
	for h, remaining in active do
		if h.__destroyed or h.Health <= 0 then active[h] = nil continue end
		active[h] = remaining - dt
		if active[h] <= 1e-8 then
			h:ChangeState(if h:GetState() == states.GettingUp then states.Running else states.GettingUp)
		end
	end
	if not next(active) then ctx.recovering = nil end
end
-- AnimationTrack ------------------------------------------------------------
-- Tracks sample a KeyframeSequence (the Animation itself, a descendant of it, or
-- ctx.animationRegistry[AnimationId]). Playing tracks sit in the ordered array
-- ctx.activeAnimTracks; Instance.stepAnimations(ctx, dt) (or track:_step(dt)
-- then track:_applyToRig()) advances them and writes Motor6D.Transform.
local Track = {__type = "AnimationTrack", __sim = true}
Track.__index = Track

local priorityRank = {Core=-1, Idle=0, Movement=1, Action=2, Action2=3, Action3=4, Action4=5}
local function rankOf(priority)
	local name = if priority ~= nil then priority.Name else "Core"
	return priorityRank[name] or 0
end

local function enumName(value, fallback)
	if value == nil then return fallback end
	local ok, name = pcall(function() return value.Name end)
	return if ok and type(name) == "string" then name else tostring(value)
end

local function bounce(t)
	if t < 1/2.75 then return 7.5625*t*t
	elseif t < 2/2.75 then t -= 1.5/2.75 return 7.5625*t*t + 0.75
	elseif t < 2.5/2.75 then t -= 2.25/2.75 return 7.5625*t*t + 0.9375 end
	t -= 2.625/2.75
	return 7.5625*t*t + 0.984375
end
local easeIn = {
	Linear = function(t) return t end,
	Constant = function(_) return 0 end,
	Cubic = function(t) return t*t*t end,
	CubicV2 = function(t) return t*t*t end,
	Elastic = function(t)
		if t == 0 or t == 1 then return t end
		return -(2^(10*(t-1))) * math.sin((t - 1.075) * (2*math.pi) / 0.3)
	end,
	Bounce = function(t) return 1 - bounce(1 - t) end,
}
local function ease(style, direction, t)
	local name = enumName(style, "Linear")
	if name == "Linear" or name == "Constant" then return easeIn[name](t) end
	local fn = easeIn[name] or easeIn.Linear
	local dir = enumName(direction, "In")
	if name == "Cubic" and dir ~= "InOut" then dir = if dir == "In" then "Out" else "In" end
	if dir == "Out" then return 1 - fn(1 - t) end
	if dir == "InOut" then
		return if t < 0.5 then fn(t*2)/2 else 1 - fn((1 - t)*2)/2
	end
	return fn(t)
end

local function isInstance(value)
	return type(value) == "table" and rawget(value, "__rbxType") == "Instance"
end

local function findSequence(ctx, animation)
	if not isInstance(animation) then return nil end
	if animation:IsA("KeyframeSequence") then return animation end
	local child = animation:FindFirstChildWhichIsA("KeyframeSequence", true)
	if child then return child end
	local registry = ctx.animationRegistry
	local id = animation.__props.AnimationId
	if registry and id and registry[id] then return registry[id] end
	return nil
end

-- Flatten a KeyframeSequence into sorted keyframes, markers and per-part pose curves.
local function compile(sequence)
	local frames, curves, roots = {}, {}, {}
	for _, kf in sequence.__children do
		if kf:IsA("Keyframe") then table.insert(frames, kf) end
	end
	table.sort(frames, function(a, b) return (a.__props.Time or 0) < (b.__props.Time or 0) end)
	local out = {}
	for _, kf in frames do
		local time = kf.__props.Time or 0
		local markers, paths = {}, {}
		table.insert(out, {time=time, name=kf.__props.Name, markers=markers})
		for _, node in collect(kf, {}) do
			if node:IsA("Pose") then
				local props = node.__props
				local parent = paths[node.Parent]
				local siblings = if parent then parent.children else roots
				local curve = siblings[props.Name]
				if not curve then
					curve = {name=props.Name, parent=parent, children={}}
					siblings[props.Name] = curve
					table.insert(curves, curve)
				end
				paths[node] = curve
				if #curve > 0 and curve[#curve].time == time then table.remove(curve) end
				table.insert(curve, {time=time, cframe=props.CFrame or CF.identity, weight=props.Weight or 1,
					style=props.EasingStyle, direction=props.EasingDirection})
			elseif node:IsA("KeyframeMarker") then
				table.insert(markers, {name=node.__props.Name, value=node.__props.Value})
			end
		end
	end
	local length = if #out > 0 then out[#out].time else nil
	return {keyframes=out, curves=curves, length=length}
end

local function sampleCurve(curve, t)
	local n = #curve
	if n == 0 then return nil end
	if t <= curve[1].time then return curve[1].cframe end
	if t >= curve[n].time then return curve[n].cframe end
	for i = 1, n - 1 do
		local a, b = curve[i], curve[i + 1]
		if t >= a.time and t < b.time then
			if t == a.time or a.style == E.PoseEasingStyle.Constant or a.cframe == b.cframe then return a.cframe end
			local span = b.time - a.time
			local alpha = if span > 0 then (t - a.time) / span else 1
			return a.cframe:Lerp(b.cframe, ease(a.style, a.direction, alpha))
		end
	end
	return curve[n].cframe
end

local function activeList(ctx)
	local list = ctx.activeAnimTracks
	if not list then
		list = {}
		ctx.activeAnimTracks = list
	end
	return list
end
local function register(track)
	local list = activeList(track._ctx)
	if not table.find(list, track) then table.insert(list, track) end
end
local function unregister(track)
	local list = track._ctx.activeAnimTracks
	local i = list and table.find(list, track)
	if i then table.remove(list, i) end
end

function Track:GetMarkerReachedSignal(name)
	local sig = self._markers[name]
	if not sig then
		sig = Signal.new(name, self._scheduler, self._deferred)
		self._markers[name] = sig
	end
	return sig
end

function Track:GetTimeOfKeyframe(name)
	for _, kf in self._clip and self._clip.keyframes or {} do
		if kf.name == name then return kf.time end
	end
	error(string.format('Keyframe "%s" not found in AnimationTrack "%s"', tostring(name), tostring(self.Name)), 2)
end

function Track:Play(fadeTime, weight, speed)
	fadeTime = fadeTime or 0.1
	if not self.IsPlaying then
		if self.TimePosition >= self.Length then self.TimePosition = 0 end
		self._fromStart = self.TimePosition == 0
		self._emittedInitialForwardBoundary = nil
		self._wrappedBackward = nil
	end
	self.IsPlaying = true
	self.Speed = speed or 1
	self.WeightTarget = weight or 1
	self._fadeTime = fadeTime
	if fadeTime <= 0 then self.WeightCurrent = self.WeightTarget end
	self._stopping = nil
	register(self)
	local owner = self._owner
	if owner and not owner.__destroyed then fire(owner.__signals, "AnimationPlayed", self) end
end

function Track:Stop(fadeTime)
	if not self.IsPlaying then return end
	fadeTime = fadeTime or 0.1
	self.IsPlaying = false
	self.WeightTarget = 0
	self._fadeTime = fadeTime
	self.Stopped:Fire()
	local generation = (self._stopGen or 0) + 1
	self._stopGen = generation
	local function ended()
		if self.IsPlaying or self._stopGen ~= generation then return end
		self.WeightCurrent = 0
		self._stopping = nil
		unregister(self)
		self._currentPoses = {}
		self:_applyToRig()
		self.Ended:Fire()
	end
	if fadeTime <= 0 or not self._scheduler then
		ended()
	else
		-- Fade out through _step; the timer guarantees Ended even if nothing steps tracks.
		self._stopping = true
		self._scheduler:delay(fadeTime, ended)
	end
end

function Track:AdjustSpeed(speed) self.Speed = speed or 1 end
function Track:AdjustWeight(weight, fadeTime)
	self.WeightTarget = weight or 1
	self._fadeTime = fadeTime or 0.1
	if self._fadeTime <= 0 then self.WeightCurrent = self.WeightTarget end
end

function Track:_fireBetween(from, to, inclusiveStart)
	local clip = self._clip
	if not clip then return end
	local direction = if to < from then -1 else 1
	local frames = clip.keyframes
	local first, last = 1, #frames
	if direction < 0 then first, last = last, first end
	for i = first, last, direction do
		local kf = frames[i]
		if (kf.time - to) * direction > 0 then break end
		if (kf.time - from) * direction < 0 or (kf.time == from and not inclusiveStart) then continue end
		if kf.name ~= "Keyframe" then self.KeyframeReached:Fire(kf.name) end
		for _, marker in kf.markers do
			local sig = self._markers[marker.name]
			if sig then sig:Fire(marker.value) end
		end
	end
end

function Track:_step(dt)
	-- Weight fades run while playing and while a Stop fade-out is pending.
	if self.WeightCurrent ~= self.WeightTarget then
		local fade = self._fadeTime or 0
		if fade <= 0 then
			self.WeightCurrent = self.WeightTarget
		else
			local delta = dt / fade
			if self.WeightCurrent < self.WeightTarget then
				self.WeightCurrent = math.min(self.WeightTarget, self.WeightCurrent + delta)
			else
				self.WeightCurrent = math.max(self.WeightTarget, self.WeightCurrent - delta)
			end
		end
	end
	if not self.IsPlaying then return end
	local length, prev = self.Length, self.TimePosition
	local delta = dt * (self.Speed or 1)
	local reverse = delta < 0
	local start, finish = 0, length
	if reverse then start, finish = finish, start end
	local fromStart = self._fromStart and prev == 0
	self._fromStart = nil
	local includesStart = fromStart and not reverse
	if reverse then
		self._emittedInitialForwardBoundary = nil
	elseif includesStart then
		self._emittedInitialForwardBoundary = true
	end
	if reverse and prev == 0 and self.Looped and (self._wrappedBackward or fromStart) then
		prev = length
		includesStart = fromStart
	end
	if delta ~= 0 or prev ~= 0 then self._wrappedBackward = nil end
	local now = prev + delta
	if length > 0 and ((not reverse and now >= length) or (reverse and now <= 0)) then
		if self.Looped then
			local beyond = math.abs(now - finish)
			local cycles = math.min(100, 1 + math.floor(beyond / length))
			local remainder = beyond % length
			for _ = 1, cycles do
				self:_fireBetween(prev, finish, includesStart and not reverse)
				self.TimePosition = start
				self.DidLoop:Fire()
				if not self.IsPlaying then return end
				if self._emittedInitialForwardBoundary then
					self._emittedInitialForwardBoundary = nil
				else
					self:_fireBetween(start, start, true)
					if not self.IsPlaying then return end
				end
				prev = start
				includesStart = false
			end
			now = if reverse then start - remainder else remainder
			self:_fireBetween(start, now, false)
			self._wrappedBackward = reverse and remainder == 0
		else
			self:_fireBetween(prev, finish, includesStart)
			self.TimePosition = finish
			self:_samplePoses()
			self:Stop(self._fadeTime)
			return
		end
	else
		self:_fireBetween(prev, now, includesStart)
	end
	self.TimePosition = if self._wrappedBackward then 0 else now
	self:_samplePoses()
end

function Track:_samplePoses()
	local poses = {}
	local clip = self._clip
	if clip then
		for i, curve in clip.curves do
			poses[i] = sampleCurve(curve, self.TimePosition)
		end
	end
	self._currentPoses = poses
end

-- Blend every active track on a rig: the highest priority with weight wins per joint,
-- same-priority tracks mix by weight. Written silently: Transform fires no signal. The server's
-- pose reaches clients, as a server animation does in Roblox.
local function pose(joint, value)
	local old = joint.__props.Transform
	Methods._rawSet(joint, "Transform", value, true)
	if old == value then return end
	replicate(joint, "pose", "Transform", value)
	mutate(joint, "pose", "Transform", value)
end
local function applyRig(ctx, rig)
	if not rig then return end
	ctx._animatedMotors = ctx._animatedMotors or {}
	local previous = ctx._animatedMotors[rig] or {}
	if rig.__destroyed then
		ctx._animatedMotors[rig] = nil
		return
	end
	local joints, parents, edges = {}, {}, nil
	for _, node in collect(rig, {}) do
		local target, parent
		if node.__className == "Bone" then
			target, parent = node, node.Parent
		elseif node.__className == "Motor6D" then
			target, parent = node.__props.Part1, node.__props.Part0
		elseif node.__className == "AnimationConstraint" then
			if not edges and ctx.workspace and ctx.physicsProvider then
				edges = ctx.physicsProvider:getAnimationEdges(ctx.workspace)
			end
			local edge = edges and edges[node]
			if edge then
				target, parent = edge.child, edge.parent
			else
				parent = Instance.attachmentFrame(node.__props.Attachment0)
				target = Instance.attachmentFrame(node.__props.Attachment1)
				if target and parent and ((target.Anchored and not parent.Anchored)
					or (target.Anchored == parent.Anchored and (target == rig.PrimaryPart or target.Name == "HumanoidRootPart"))) then
					target, parent = parent, target
				end
			end
		end
		if target then
			local name = target.__props.Name
			joints[name] = joints[name] or {}
			table.insert(joints[name], {joint=node, target=target})
			parents[target] = parent
		end
	end
	local function matches(curve, target)
		while curve and target do
			if target.Name ~= curve.name then return false end
			curve, target = curve.parent, parents[target]
		end
		return true
	end
	local best = {}
	for _, track in ctx.activeAnimTracks or {} do
		if track._rig == rig and track.WeightCurrent > 0 then
			local rank = rankOf(track.Priority)
			for i, cf in track._currentPoses do
				local curve = track._clip.curves[i]
				local bucket = joints[curve.name]
				if not bucket then continue end
				for _, binding in bucket do
					if #bucket > 1 and not matches(curve.parent, parents[binding.target]) then continue end
					local joint = binding.joint
					local entry = best[joint]
					if not entry or rank > entry.rank then
						best[joint] = {rank=rank, cf=cf, weight=track.WeightCurrent}
					elseif rank == entry.rank then
						local total = entry.weight + track.WeightCurrent
						entry.cf = entry.cf:Lerp(cf, track.WeightCurrent / total)
						entry.weight = total
					end
				end
			end
		end
	end
	local driven = {}
	for joint, entry in best do
		driven[joint] = true
		pose(joint, if entry.weight >= 1 then entry.cf else CF.identity:Lerp(entry.cf, entry.weight))
	end
	for joint in previous do
		if not driven[joint] and not joint.__destroyed then
			pose(joint, rawget(joint, "__serverPose") or CF.identity)
			ctx._animDirty = true
		end
	end
	ctx._animatedMotors[rig] = if next(driven) then driven else nil
end

function Track:_applyToRig() applyRig(self._ctx, self._rig) end

function Track:Destroy()
	self:Stop(0)
	for _, sig in {self.Stopped, self.Ended, self.DidLoop, self.KeyframeReached} do sig:Destroy() end
	for _, sig in self._markers do sig:Destroy() end
end

-- Step every active track in a deterministic order, then pose each rig once.
function Instance.stepAnimations(ctx, dt)
	if ctx.vmRole == "client" and ctx.recovering then Instance.stepHumanoids(ctx, dt) end
	local list = ctx.activeAnimTracks
	if (not list or #list == 0) and (not ctx._animatedMotors or not next(ctx._animatedMotors)) then return end
	local rigs, order = {}, {}
	for _, track in table.clone(list or {}) do
		track:_step(dt)
		local rig = track._rig
		if rig and not rigs[rig] then
			rigs[rig] = true
			table.insert(order, rig)
		end
	end
	for rig in ctx._animatedMotors or {} do
		if not rigs[rig] then table.insert(order, rig) end
	end
	for _, rig in order do applyRig(ctx, rig) end
end

function Methods:LoadAnimation(animation)
	local ctx = self.__ctx
	local scheduler = ctx.scheduler
	local deferred = ctx.signalBehavior == "Deferred"
	local sequence = findSequence(ctx, animation)
	local clip = if sequence then compile(sequence) else nil
	local rig = if self:IsA("Model") then self else self:FindFirstAncestorWhichIsA("Model")
	local priority = if sequence then sequence.__props.Priority else nil
	local function sig(name) return Signal.new(name, scheduler, deferred) end
	local track = setmetatable({
		Animation = animation,
		Name = if isInstance(animation) then animation.__props.Name else "AnimationTrack",
		IsPlaying = false,
		Looped = if sequence then sequence.__props.Loop == true else false,
		Priority = priority or E.AnimationPriority.Core,
		Speed = 1, WeightCurrent = 0, WeightTarget = 1, TimePosition = 0,
		Length = if clip and clip.length and clip.length > 0 then clip.length else 1.0,
		Stopped = sig("Stopped"), Ended = sig("Ended"), DidLoop = sig("DidLoop"),
		KeyframeReached = sig("KeyframeReached"),
		_markers = {}, _clip = clip, _rig = rig, _owner = self, _ctx = ctx,
		_scheduler = scheduler, _deferred = deferred, _currentPoses = {},
	}, Track)
	local owned = rawget(self, "__animTracks")
	if not owned then
		owned = {}
		rawset(self, "__animTracks", owned)
	end
	table.insert(owned, track)
	return track
end
function Methods:GetPlayingAnimationTracks()
	local out = {}
	for _, track in rawget(self, "__animTracks") or {} do
		if track.IsPlaying then table.insert(out, track) end
	end
	return out
end

local function sameInstance(inst) return inst end
-- Bindables copy tables too: identity and metatables do not survive the call.
local function bindableCopy(...)
	for i = 1, select("#", ...) do
		if type((select(i, ...))) == "table" then
			local args = D.wireCopy(table.pack(...), sameInstance, true)
			return table.unpack(args, 1, args.n)
		end
	end
	return ...
end
function Methods:Fire(...)
	if not self.__signals.Event then return end
	self.__signals.Event:Fire(bindableCopy(...))
end
function Methods:Invoke(...)
	while not self:_rawGet("OnInvoke") do
		assert(self.__ctx.scheduler and self.__ctx.scheduler:canYield(), "OnInvoke is not set")
		self.__ctx.scheduler:wait(0)
	end
	return bindableCopy(self:_rawGet("OnInvoke")(bindableCopy(...)))
end
for _, method in {"FireServer","FireClient","FireAllClients","InvokeServer","InvokeClient"} do
	local lower = method:sub(1,1):lower() .. method:sub(2)
	local cast = method:sub(-4) == "cast"
	Methods[method] = function(self, ...)
		local router = assert(self.__ctx.remoteRouter, "remoteRouter unavailable")
		return (router[lower] or router[method])(router, self, ...)
	end
end

-- Sound, VideoFrame and AudioPlayer share method names, not properties.
function Methods:Play()
	if self:IsA("AudioPlayer") then return self:_rawSet("IsPlaying", true) end
	self.Playing = true
	if self:IsA("Sound") then self.IsPaused = false end
	fire(self.__signals, "Played", self.__props.SoundId or self.__props.Video)
end
function Methods:Stop()
	-- AudioPlayer keeps its TimePosition.
	if self:IsA("AudioPlayer") then return self:_rawSet("IsPlaying", false) end
	self.Playing, self.IsPaused, self.TimePosition = false, false, 0
	fire(self.__signals, "Stopped", self.SoundId)
end
function Methods:Pause()
	self.Playing = false
	if self:IsA("Sound") then self.IsPaused = true end
	fire(self.__signals, "Paused", self.__props.SoundId or self.__props.Video)
end
function Methods:Resume()
	self.Playing, self.IsPaused = true, false
	fire(self.__signals, "Resumed", self.SoundId)
end
function Methods:CaptureFocus()
	local ctx = self.__ctx
	if ctx.focus == self then return end
	if ctx.focus then ctx.focus:ReleaseFocus() end
	ctx.focus = self
	fire(self.__signals, "Focused")
end
function Methods:ReleaseFocus(submitted)
	local ctx = self.__ctx
	if ctx.focus ~= self then return end
	ctx.focus = nil
	fire(self.__signals, "FocusLost", submitted == true, nil)
end
function Methods:IsFocused() return self.__ctx.focus == self end

-- TeleportOptions
function Methods:SetTeleportData(data) rawset(self, "__teleportData", data) end
function Methods:GetTeleportData() return self.__teleportData end

function Methods:Emit(count)
	local amount = count or 1
	self.__emitted = (self.__emitted or 0) + amount
	replicate(self, "emit", amount)
	mutate(self, "emit", amount)
	local engine = self.__ctx.particleEngine
	if engine and engine.emit then engine:emit(self, count or 16) end
end
function Methods:Clear()
	self.__emitted = 0
	local engine = self.__ctx.particleEngine
	if engine and engine.clear then engine:clear(self) end
end
-- ProximityPrompt: a script's own button stands in for the key.
function Methods:InputHoldBegin()
	local input = self.__ctx.promptInput
	if input then input(self, true) end
end
function Methods:InputHoldEnd()
	local input = self.__ctx.promptInput
	if input then input(self, false) end
end
function Methods:GetGuiObjectsAtPosition(x, y)
	local layout = self.__ctx.layoutProvider
	if self:IsA("BasePlayerGui") and layout and layout.getGuiObjectsAtPosition then
		return layout:getGuiObjectsAtPosition(self, x, y, self.__ctx.viewport, self.__ctx.guiInset) or {}
	end
	return {}
end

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

for _, method in {"Raycast","Spherecast","Blockcast","GetPartBoundsInBox","GetPartBoundsInRadius","GetPartsInPart"} do
	local lower = method:sub(1,1):lower() .. method:sub(2)
	local cast = method:sub(-4) == "cast"
	Methods[method] = function(self, ...)
		local p = self.__ctx and self.__ctx.profiler
		if p and cast then
			p.raycasts = (p.raycasts or 0) + 1
		end
		local provider = self.__ctx.physicsProvider
		if not provider then return if cast then nil else {} end
		return provider[lower](provider, self, ...)
	end
end
function Methods:GetServerTimeNow() return self.__ctx.scheduler:unixNow() end
function Methods:BulkMoveTo(partList, cframeList, eventMode)
	if type(partList) ~= "table" or type(cframeList) ~= "table" then return end
	local count = math.min(#partList, #cframeList)
	local quiet = eventMode and tostring(eventMode):find("FireCFrameChanged") ~= nil
	for i = 1, count do
		local part, cf = partList[i], cframeList[i]
		if part and cf then
			local old = part.__props.CFrame
			Methods._rawSet(part, "CFrame", cf, quiet)
			-- Quiet for listeners only: clients still get the move.
			local now = part.__props.CFrame
			if quiet and old ~= now then replicate(part, "prop", "CFrame", now, old) end
		end
	end
	local p = self.__ctx and self.__ctx.profiler
	if p then
		p.bulkMoveCalls = (p.bulkMoveCalls or 0) + 1
		p.bulkMoveParts = (p.bulkMoveParts or 0) + count
	end
end
for name, method in Methods do
	if not methodClasses[name] then direct[name] = method end
end

return Instance
