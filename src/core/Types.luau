local D = require("./Datatypes")
local r = require("@lune/roblox")
local db = r.getReflectionDatabase()
local V, V2, CF, E = D.Vector3, D.Vector2, D.CFrame, D.Enum
local Types = {}
local parents, templates, members = {}, {}, {}

local function parent(name)
	if name == "Instance" then return nil end
	if not parents[name] then
		local class = db:GetClass(name)
		parents[name] = (class and class.Superclass) or "Instance"
	end
	return parents[name]
end

function Types.isA(className: string, targetClass: string): boolean
	if targetClass == "FormFactorPart" and
		(className == "MeshPart" or className == "VehicleSeat" or className == "TrussPart"
		or className == "CornerWedgePart" or className == "WedgePart") then return true end
	while className do
		if className == targetClass then return true end
		className = parent(className)
	end
	return false
end

-- Reflection provides serialized defaults. Add runtime-only properties and public aliases.
local runtime = {
	Instance = {Archivable=true},
	Part = {Shape=E.PartType.Block},
	BasePart = {Material=E.Material.Plastic, Position=V.zero, BrickColor=r.BrickColor.new(194),
		AssemblyLinearVelocity=V.zero, AssemblyAngularVelocity=V.zero, LocalTransparencyModifier=0,
		TopSurface=E.SurfaceType.Smooth, BottomSurface=E.SurfaceType.Smooth, LeftSurface=E.SurfaceType.Smooth,
		RightSurface=E.SurfaceType.Smooth, FrontSurface=E.SurfaceType.Smooth, BackSurface=E.SurfaceType.Smooth},
	MeshPart = {MeshId="", TextureID="", MeshSize=V.one},
	Model = {WorldPivot=CF.identity, Scale=1},
	Workspace = {Gravity=196.2, FallenPartsDestroyHeight=-500, FilteringEnabled=true},
	GuiBase2d = {AbsolutePosition=V2.zero, AbsoluteSize=V2.zero, AbsoluteRotation=0},
	GuiService = {SelectedObject=nil, TouchControlsEnabled=false, AutoSelectGuiEnabled=true, CoreGuiNavigationEnabled=true,
		GuiNavigationEnabled=true, ReducedMotionEnabled=false},
	UserInputService = {OnScreenKeyboardSize=V2.zero, OnScreenKeyboardVisible=false},
	GamepadService = {GamepadCursorEnabled=false},
	HapticService = {},
	GuiObject = {AutomaticSize=E.AutomaticSize.None, SizeConstraint=E.SizeConstraint.RelativeXY,
		BorderMode=E.BorderMode.Outline, GuiState=E.GuiState.Idle, SelectionGroup=false,
		SelectionBehaviorUp=E.SelectionBehavior.Escape, SelectionBehaviorDown=E.SelectionBehavior.Escape,
		SelectionBehaviorLeft=E.SelectionBehavior.Escape, SelectionBehaviorRight=E.SelectionBehavior.Escape},
	LayerCollector = {ZIndexBehavior=E.ZIndexBehavior.Sibling},
	ScreenGui = {IgnoreGuiInset=false, ScreenInsets=E.ScreenInsets.CoreUISafeInsets},
	ScrollingFrame = {TopImage="", MidImage="", BottomImage="", AbsoluteCanvasSize=V2.zero, AbsoluteWindowSize=V2.zero, CanvasPosition=V2.zero,
		AutomaticCanvasSize=E.AutomaticSize.None},
	BillboardGui = {CurrentDistance=0},
	SurfaceGui = {Face=E.NormalId.Front, CanvasSize=V2.new(800,600), SizingMode=E.SurfaceGuiSizingMode.FixedSize,
		PixelsPerStud=50, Enabled=true, AlwaysOnTop=false, Adornee=nil},
	ParticleEmitter = {LocalTransparencyModifier=0, VelocitySpread=0},
	KeyframeSequence = {Priority=E.AnimationPriority.Action, Loop=true},
	Keyframe = {Time=0},
	Pose = {CFrame=CF.identity, Weight=1, EasingStyle=E.PoseEasingStyle.Linear, EasingDirection=E.PoseEasingDirection.In},
	Animator = {EvaluationThrottled=false, PreferLodEnabled=true},
	Highlight = {Enabled=true},
	Beam = {LocalTransparencyModifier=0}, Trail = {LocalTransparencyModifier=0},
	UIGridStyleLayout = {AbsoluteContentSize=V2.zero, SortOrder=E.SortOrder.LayoutOrder,
		FillDirection=E.FillDirection.Vertical, VerticalAlignment=E.VerticalAlignment.Top,
		HorizontalAlignment=E.HorizontalAlignment.Left},
	UIGridLayout = {FillDirection=E.FillDirection.Horizontal, AbsoluteCellCount=V2.zero, AbsoluteCellSize=V2.zero},
	TextBox = {CursorPosition=-1, SelectionStart=-1},
	ImageLabel = {Image="", IsLoaded=true}, ImageButton = {Image="", IsLoaded=true, HoverImage="", PressedImage=""},
	Humanoid = {Health=100, MaxHealth=100, Jump=false, Sit=false, PlatformStand=false,
		MoveDirection=V.zero, WalkToPoint=V.zero, CameraOffset=V.zero, FloorMaterial=E.Material.Air},
	Camera = {ViewportSize=V2.new(1280,720), NearPlaneZ=-0.5},
	Sound = {SoundId="", IsPlaying=false, IsPaused=false, IsLoaded=true, TimeLength=0, PlaybackLoudness=0},
	Lighting = {ClockTime=14},
	Player = {UserId=0, DisplayName="", AccountAge=0, LocaleId="en-us", Neutral=true,
		CameraMode=E.CameraMode.Classic, CameraMinZoomDistance=0.5, CameraMaxZoomDistance=128},
	WeldConstraint = {Enabled=true}, Motor6D = {Transform=D.CFrame.identity},
	DataModel = {PlaceId=0, GameId=0, JobId="", PlaceVersion=0, CreatorId=0, PrivateServerId="", PrivateServerOwnerId=0},
	Animation = {AnimationId=""},
	Attachment = {CFrame=CF.identity, Position=V.zero, Axis=V.xAxis, SecondaryAxis=V.yAxis},
	BoolValue={Value=false}, IntValue={Value=0}, NumberValue={Value=0}, StringValue={Value=""},
	Color3Value={Value=r.Color3.new()}, Vector3Value={Value=V.zero}, CFrameValue={Value=CF.identity},
	BrickColorValue={Value=r.BrickColor.new(194)},
	BaseScript={RunContext=E.RunContext.Legacy, Enabled=true, Disabled=false}, LuaSourceContainer={Source=""},
}
for _, name in {"TextLabel","TextButton","TextBox"} do
	local props = runtime[name] or {}
	props.Font, props.TextBounds, props.TextFits = E.Font.Legacy, V2.zero, true
	runtime[name] = props
end

local function build(name)
	local class = db:GetClass(name)
	local props = if class then table.clone(class.DefaultProperties) else {}
	local known = {}
	local current = name
	while current do
		local descriptor = db:GetClass(current)
		if descriptor then
			for key in descriptor.Properties do known[key] = true end
		end
		for key, value in runtime[current] or {} do
			if props[key] == nil then props[key] = value end
			known[key] = true
		end
		current = parent(current)
	end
	for key,value in props do props[key] = D.fromRoblox(value) end
	props.Name = name
	if name == "RemoteFunction" then known.OnServerInvoke, known.OnClientInvoke = true, true end
	if name == "BindableFunction" then known.OnInvoke = true end
	-- Instance derives these from CFrame on read.
	if typeof(props.CFrame) ~= "nil" and (Types.isA(name, "BasePart") or Types.isA(name, "Attachment")) then
		props.Orientation, props.Rotation = nil, nil
	end
	templates[name], members[name] = props, known
end

function Types.defaultsFor(className: string): {[string]: any}
	if not templates[className] then build(className) end
	local props = table.clone(templates[className])
	for key, value in props do
		if type(value) == "table" and not getmetatable(value) then props[key] = table.clone(value) end
	end
	return props
end

function Types.hasProperty(name, key)
	if not members[name] then build(name) end
	return members[name][key] == true
end

-- Assignment rules -----------------------------------------------------------
local function describe(value)
	local kind = D.scriptTypeof(value)
	return if value == nil then "nil" else kind
end
local function exactly(kind, optional)
	return function(value)
		if D.typeof(value) == kind or (optional and value == nil) then return true, value end
		return false, kind
	end
end
local function numeric(value)
	if type(value) == "number" then return true, value end
	local n = if type(value) == "string" then tonumber(value) else nil
	return n ~= nil, if n ~= nil then n else "number"
end
local function text(value)
	if type(value) == "string" then return true, value end
	if type(value) == "number" then return true, tostring(value) end
	return false, "string"
end
local checkers = {
	Bool=exactly("boolean"), String=text, ContentId=text, Float32=numeric, Float64=numeric, Int32=numeric, Int64=numeric,
	Ref=exactly("Instance", true), OptionalCFrame=exactly("CFrame", true), PhysicalProperties=exactly("PhysicalProperties", true),
}
for _, kind in {"Vector3","Vector2","CFrame","UDim","UDim2","Color3","BrickColor","NumberRange","NumberSequence","ColorSequence","Rect","Font"} do
	checkers[kind] = exactly(kind)
end
local function enumChecker(name)
	local prefix = "Enum." .. name .. "."
	local accepted = {}
	return function(value)
		if value ~= nil and accepted[value] then return true, value end
		if D.typeof(value) == "EnumItem" then
			if tostring(value):sub(1, #prefix) ~= prefix then return false, "EnumItem of type " .. name end
			accepted[value] = true
			return true, value
		end
		local item = if type(value) == "string" then E[name]:FromName(value)
			elseif type(value) == "number" then E[name]:FromValue(value) else nil
		return item ~= nil, item or "Enum." .. name
	end
end
local rules = {}
-- Mirrors a script assignment: numbers become strings, enum names become EnumItems, and a
-- wrong type or unknown member raises the error Roblox raises. Returns ok, value or message.
function Types.coerce(className, key, value)
	local class = rules[className]
	if not class then
		class = {}
		rules[className] = class
	end
	local rule = class[key]
	if rule == nil then
		rule = if Types.hasProperty(className, key) then true else false
		local current = className
		while rule and current do
			local descriptor = db:GetClass(current)
			local property = descriptor and descriptor.Properties[key]
			if property then
				local kind = property.Datatype
				rule = if kind:sub(1, 5) == "Enum." then enumChecker(kind:sub(6)) else checkers[kind] or true
				break
			end
			current = parent(current)
		end
		class[key] = rule
	end
	if rule == true then return true, value end
	if rule == false then return false, nil end
	local ok, result = rule(value)
	if ok then return true, result end
	return false, string.format("Unable to assign property %s. %s expected, got %s", key, result, describe(value))
end

local creatable = {}
function Types.isCreatable(className)
	local hit = creatable[className]
	if hit == nil then
		local class = db:GetClass(className)
		hit = class ~= nil and not table.find(class.Tags, "NotCreatable") and not table.find(class.Tags, "Service")
		creatable[className] = hit
	end
	return hit
end

-- Lune's reflection database lists properties only, so real methods and events
-- the sim does not implement come from this short list of commonly used members.
local knownMembers = {
	Instance = {Method="ClearAllChildren Clone Destroy FindFirstAncestor FindFirstAncestorOfClass FindFirstAncestorWhichIsA FindFirstChild FindFirstChildOfClass FindFirstChildWhichIsA FindFirstDescendant GetActor GetAttribute GetAttributeChangedSignal GetAttributes GetChildren GetDebugId GetDescendants GetFullName GetPropertyChangedSignal GetStyled GetTags HasTag AddTag RemoveTag IsA IsAncestorOf IsDescendantOf IsPropertyModified ResetPropertyToDefault SetAttribute WaitForChild",
		Event="AncestryChanged AttributeChanged Changed ChildAdded ChildRemoved DescendantAdded DescendantRemoving Destroying StyledPropertiesChanged"},
	PVInstance = {Method="GetPivot PivotTo"},
	BasePart = {Method="AngularAccelerationToTorque ApplyAngularImpulse ApplyImpulse ApplyImpulseAtPosition CanCollideWith CanSetNetworkOwnership GetClosestPointOnSurface GetConnectedParts GetJoints GetMass GetNetworkOwner GetNetworkOwnershipAuto GetNoCollisionConstraints GetRootPart GetTouchingParts GetVelocityAtPosition IntersectAsync IsGrounded Resize SetNetworkOwner SetNetworkOwnershipAuto SubtractAsync TorqueToAngularAcceleration UnionAsync",
		Event="Touched TouchEnded"},
	Model = {Method="AddPersistentPlayer GetBoundingBox GetExtentsSize GetPersistentPlayers GetScale MoveTo RemovePersistentPlayer ScaleTo"},
	WorldRoot = {Method="ArePartsTouchingOthers Blockcast BulkMoveTo GetPartBoundsInBox GetPartBoundsInRadius GetPartsInPart IKMoveTo Raycast Shapecast Spherecast"},
	Humanoid = {Method="AddAccessory ApplyDescription ApplyDescriptionReset BuildRigFromAttachments ChangeState EquipTool GetAccessories GetAppliedDescription GetBodyPartR15 GetLimb GetMoveVelocity GetPlayingAnimationTracks GetState GetStateEnabled LoadAnimation Move MoveTo RemoveAccessories ReplaceBodyPartR15 SetStateEnabled TakeDamage UnequipTools",
		Event="AnimationPlayed Climbing Died FallingDown FreeFalling GettingUp HealthChanged Jumping MoveToFinished PlatformStanding Ragdoll Running Seated StateChanged StateEnabledChanged Strafing Swimming Touched"},
	Animator = {Method="ApplyJointVelocities GetPlayingAnimationTracks LoadAnimation RegisterEvaluationParallelCallback StepAnimations", Event="AnimationPlayed"},
	AnimationController = {Method="GetPlayingAnimationTracks LoadAnimation", Event="AnimationPlayed"},
	KeyframeSequence = {Method="AddKeyframe GetKeyframes RemoveKeyframe"},
	Keyframe = {Method="AddMarker AddPose GetMarkers GetPoses RemoveMarker RemovePose"},
	PoseBase = {Method="AddSubPose GetSubPoses RemoveSubPose"},
	ParticleEmitter = {Method="Clear Emit"},
	Explosion = {Event="Hit"},
	Sound = {Method="Pause Play Resume Stop", Event="DidLoop Ended Loaded Paused Played Resumed Stopped"},
	GuiObject = {Method="TweenPosition TweenSize TweenSizeAndPosition",
		Event="InputBegan InputChanged InputEnded MouseEnter MouseLeave MouseMoved MouseWheelBackward MouseWheelForward SelectionGained SelectionLost TouchLongPress TouchPan TouchPinch TouchRotate TouchSwipe TouchTap"},
	GuiButton = {Event="Activated MouseButton1Click MouseButton1Down MouseButton1Up MouseButton2Click MouseButton2Down MouseButton2Up"},
	TextBox = {Method="CaptureFocus IsFocused ReleaseFocus", Event="FocusLost Focused ReturnPressedFromOnScreenKeyboard"},
	BasePlayerGui = {Method="GetGuiObjectsAtPosition"},
	ScrollingFrame = {Method="ScrollToTop"},
	Camera = {Method="GetPartsObscuringTarget GetRenderCFrame GetRoll Interpolate ScreenPointToRay SetRoll ViewportPointToRay WorldToScreenPoint WorldToViewportPoint ZoomToExtents"},
	Player = {Method="ClearCharacterAppearance DistanceFromCharacter GetFriendsOnline GetJoinData GetMouse GetNetworkPing GetRankInGroup GetRoleInGroup IsFriendsWith IsInGroup Kick LoadCharacter Move RequestStreamAroundAsync",
		Event="CharacterAdded CharacterAppearanceLoaded CharacterRemoving Chatted Idled OnTeleport"},
	BindableEvent = {Method="Fire", Event="Event"}, BindableFunction = {Method="Invoke"},
	RemoteEvent = {Method="FireAllClients FireClient FireServer", Event="OnClientEvent OnServerEvent"},
	UnreliableRemoteEvent = {Method="FireAllClients FireClient FireServer", Event="OnClientEvent OnServerEvent"},
	RemoteFunction = {Method="InvokeClient InvokeServer"},
	ClickDetector = {Event="MouseClick MouseHoverEnter MouseHoverLeave RightMouseClick"},
	ProximityPrompt = {Method="InputHoldBegin InputHoldEnd",
		Event="PromptButtonHoldBegan PromptButtonHoldEnded PromptHidden PromptShown TriggerEnded Triggered"},
	Tool = {Method="Activate Deactivate", Event="Activated Deactivated Equipped Unequipped"},
	Seat = {Method="Sit"}, VehicleSeat = {Method="Sit"},
	JointInstance = {Method="GetConnectedParts"}, Constraint = {Method="GetConnectedParts"},
	Attachment = {Method="GetConstraints"},
}
local memberCache = {}
local function knownMember(className, key)
	local list = knownMembers[className]
	if not list then return nil end
	for kind, names in list do
		if (" " .. names .. " "):find(" " .. key .. " ", 1, true) then return kind end
	end
	return nil
end

-- Walks the class chain; returns true and "Property" | "Method" | "Event" for a real Roblox member.
function Types.isReflectedMember(className: string, key: any): (boolean, string?)
	if type(key) ~= "string" or type(className) ~= "string" then return false, nil end
	local cacheKey = className .. "\0" .. key
	local cached = memberCache[cacheKey]
	if cached ~= nil then
		if cached == false then return false, nil end
		return true, cached
	end
	local kind = nil
	local current = className
	while current and not kind do
		local descriptor = db:GetClass(current)
		if descriptor and descriptor.Properties[key] then kind = "Property" end
		kind = kind or knownMember(current, key)
		current = parent(current)
	end
	memberCache[cacheKey] = kind or false
	return kind ~= nil, kind
end

return Types
