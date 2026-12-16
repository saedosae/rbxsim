local D = require("./Datatypes")
local r = require("@lune/roblox")
local db = r.getReflectionDatabase()
local V, V2, CF, E = D.Vector3, D.Vector2, D.CFrame, r.Enum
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
	BasePart = {Material=E.Material.Plastic, Position=V.zero, Orientation=V.zero, Rotation=V.zero, BrickColor=r.BrickColor.new(194),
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
	GuiObject = {AutomaticSize=E.AutomaticSize.None, SizeConstraint=E.SizeConstraint.RelativeXY,
		BorderMode=E.BorderMode.Outline, GuiState=E.GuiState.Idle},
	LayerCollector = {ZIndexBehavior=E.ZIndexBehavior.Sibling},
	ScreenGui = {IgnoreGuiInset=false},
	ScrollingFrame = {TopImage="", MidImage="", BottomImage="", AbsoluteCanvasSize=V2.zero, AbsoluteWindowSize=V2.zero, CanvasPosition=V2.zero,
		AutomaticCanvasSize=E.AutomaticSize.None},
	BillboardGui = {CurrentDistance=0},
	SurfaceGui = {Face=E.NormalId.Front, CanvasSize=V2.new(800,600), SizingMode=E.SurfaceGuiSizingMode.FixedSize,
		PixelsPerStud=50, Enabled=true, AlwaysOnTop=false, Adornee=nil},
	ParticleEmitter = {LocalTransparencyModifier=0, VelocitySpread=0},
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
	Player = {UserId=0, DisplayName="", AccountAge=0, LocaleId="en-us", Neutral=true},
	DataModel = {PlaceId=0, GameId=0, JobId="", PlaceVersion=0, CreatorId=0, PrivateServerId="", PrivateServerOwnerId=0},
	Animation = {AnimationId=""},
	Attachment = {CFrame=CF.identity, Rotation=V.zero, Position=V.zero, Orientation=V.zero, Axis=V.xAxis, SecondaryAxis=V.yAxis},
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

return Types
