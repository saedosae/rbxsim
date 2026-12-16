--!nonstrict
local fs = require("@lune/fs")
local net = require("@lune/net")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")
local task = require("@lune/task")

local SimWorld = require("../src/engine/SimWorld")
local Snapshot = require("../src/visual/Snapshot")
local Server = require("../src/visual/Server")

local Datatypes = require("../src/core/Datatypes")
local Vector2, Vector3 = Datatypes.Vector2, Datatypes.Vector3

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function normalize(path: string): string
	return (string.gsub(path, "\\", "/"))
end

local function rbxsimRoot(): string
	local env = process.env.RBXSIM_ROOT
	if env and env ~= "" then
		return normalize(env)
	end
	local source = normalize(debug.info(1, "s") or "")
	local dir = string.match(source, "^(.*)/[^/]*$") or "."
	return (string.match(dir, "^(.*)/[^/]*$")) or ".."
end
local ROOT = rbxsimRoot()

local function tempDir(label: string): string
	local base = normalize(process.env.TEMP or process.env.TMP or ".")
	return string.format("%s/rbxsim_%s_%d_%d", base, label, os.time(), math.random(1, 1e6))
end

local function writeFiles(root: string, files: { [string]: string })
	for rel, content in files do
		local full = root .. "/" .. rel
		fs.writeDir((string.match(full, "^(.*)/[^/]+$")))
		fs.writeFile(full, content)
	end
end

local PROJECT = [[{
  "name": "GuiSpec",
  "tree": {
    "$className": "DataModel",
    "ServerScriptService": { "$className": "ServerScriptService", "$path": "src/server" },
    "ReplicatedStorage": { "$className": "ReplicatedStorage", "$path": "src/shared" }
  }
}]]

local SCENE = [[
local floor = Instance.new("Part")
floor.Name = "Floor"
floor.Anchored = true
floor.Size = Vector3.new(60, 2, 60)
floor.Position = Vector3.new(0, -1, 0)
floor.Color = Color3.fromRGB(80, 160, 80)
floor.Material = Enum.Material.Grass
floor:SetAttribute("Level", 7)
floor:AddTag("Ground")
floor.Parent = workspace

local ball = Instance.new("Part")
ball.Name = "Ball"
ball.Shape = Enum.PartType.Ball
ball.Anchored = true
ball.Size = Vector3.new(4, 4, 4)
ball.Position = Vector3.new(5, 3, 0)
ball.Color = Color3.new(1, 0, 0)
ball.Parent = workspace

local cyl = Instance.new("Part")
cyl.Name = "Cyl"
cyl.Shape = Enum.PartType.Cylinder
cyl.Anchored = true
cyl.Position = Vector3.new(-5, 2, 0)
cyl.Parent = workspace

local wedge = Instance.new("WedgePart")
wedge.Name = "Wedge"
wedge.Anchored = true
wedge.Position = Vector3.new(0, 2, -6)
wedge.Parent = workspace

local ghost = Instance.new("Part")
ghost.Name = "Ghost"
ghost.Anchored = true
ghost.Transparency = 1
ghost.Parent = workspace

local glow = Instance.new("Highlight")
glow.FillColor = Color3.new(1, 0.5, 0)
glow.Parent = ball

local a0 = Instance.new("Attachment")
a0.Position = Vector3.new(0, 1, 0)
a0.Parent = floor
local a1 = Instance.new("Attachment")
a1.Parent = ball
local beam = Instance.new("Beam")
beam.Attachment0, beam.Attachment1 = a0, a1
beam.Width0 = 0.5
beam.Parent = floor

local emitter = Instance.new("ParticleEmitter")
emitter.Parent = a1
emitter:Emit(5)

local bb = Instance.new("BillboardGui")
bb.Parent = ball
local label = Instance.new("TextLabel")
label.Text = "Hello"
label.TextColor3 = Color3.new(0, 1, 0)
label.Parent = bb

game:GetService("Lighting").ClockTime = 6
print("scene ready")
]]

local function boot(files: { [string]: string }?, opts: any?): (any, () -> ())
	local root = tempDir("gv")
	local all = {
		["default.project.json"] = PROJECT,
		["src/server/Scene.server.luau"] = "print('no scene')",
		["src/shared/Placeholder.luau"] = "return {}",
	}
	for k, v in files or {} do
		all[k] = v
	end
	writeFiles(root, all)
	local config = opts or {}
	config.players = config.players or 1
	local sim = SimWorld.boot(root, config)
	return sim,
		function()
			pcall(function()
				sim:destroy()
			end)
			pcall(fs.removeDir, root)
		end
end

local function guard(cleanup: () -> (), fn: () -> ())
	local ok, err = pcall(fn)
	cleanup()
	if not ok then
		error(err, 0)
	end
end

-- Builds client UI by running code inside the client VM.
local function ui(client, source: string)
	client:eval(
		[[
		local sg = game.Players.LocalPlayer.PlayerGui:FindFirstChild("T") or Instance.new("ScreenGui")
		sg.Name = "T"
		sg.Parent = game.Players.LocalPlayer.PlayerGui
		local function new(class, props, parent)
			local o = Instance.new(class)
			for k, v in props do o[k] = v end
			o.Parent = parent or sg
			return o
		end
		]]
			.. source
	)
end

local function get(client, path: string)
	local node = client.playerGui
	for part in string.gmatch(path, "[^.]+") do
		node = node:FindFirstChild(part)
		if node == nil then
			error("missing GUI node " .. path)
		end
	end
	return node
end

local function isArrayOf(value: any, n: number): boolean
	if type(value) ~= "table" or #value ~= n then
		return false
	end
	for i = 1, n do
		if type(value[i]) ~= "number" then
			return false
		end
	end
	return true
end

local function request(method: string, url: string, body: any?)
	local res = net.request({
		url = url,
		method = method,
		headers = { ["Content-Type"] = "application/json" },
		body = if body then serde.encode("json", body) else nil,
	})
	local decoded
	if #res.body > 0 and string.find(res.headers["content-type"] or "", "json", 1, true) then
		decoded = serde.decode("json", res.body)
	end
	return res, decoded
end

local function luneExecutable(): string
	local env = process.env.RBXSIM_LUNE
	if env and env ~= "" then
		return env
	end
	local ok, res = pcall(process.exec, "lune", { "--version" })
	if ok and res.ok then
		return "lune"
	end
	return normalize(process.env.USERPROFILE or "") .. "/.local/bin/lune.exe"
end

local function runCli(args: { string })
	local full = { "run", ROOT .. "/src/cli.luau", "--" }
	for _, a in args do
		table.insert(full, a)
	end
	return process.exec(luneExecutable(), full, { env = { RBXSIM_ROOT = ROOT } })
end

return function(t)
	-----------------------------------------------------------------------
	-- GUI layout
	-----------------------------------------------------------------------
	t.test("UIListLayout orders, spaces and aligns children", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local client = sim.clients[1]
			ui(
				client,
				[[
				local root = new("Frame", { Name = "Root", Size = UDim2.fromOffset(400, 300) })
				local list = new("UIListLayout", { Name = "List", Padding = UDim.new(0, 10) }, root)
				for _, n in { "A", "B", "C" } do
					new("Frame", { Name = n, Size = UDim2.fromOffset(100, 50) }, root)
				end
			]]
			)
			local a, b, c = get(client, "T.Root.A"), get(client, "T.Root.B"), get(client, "T.Root.C")
			t.near(b.AbsolutePosition.Y - a.AbsolutePosition.Y, 60, 1e-3)
			t.near(c.AbsolutePosition.Y - b.AbsolutePosition.Y, 60, 1e-3)
			t.near(a.AbsolutePosition.X, b.AbsolutePosition.X, 1e-3)
			local content = get(client, "T.Root.List").AbsoluteContentSize
			t.near(content.X, 100, 1e-3)
			t.near(content.Y, 170, 1e-3)
			-- reorder through LayoutOrder
			c.LayoutOrder = -1
			t.ok(c.AbsolutePosition.Y < a.AbsolutePosition.Y, "LayoutOrder moves C first")
			-- horizontal fill direction and centred alignment
			local list = get(client, "T.Root.List")
			list.FillDirection = roblox.Enum.FillDirection.Horizontal
			t.near(b.AbsolutePosition.X - a.AbsolutePosition.X, 110, 1e-3)
			list.FillDirection = roblox.Enum.FillDirection.Vertical
			list.HorizontalAlignment = roblox.Enum.HorizontalAlignment.Center
			t.near(a.AbsolutePosition.X - get(client, "T.Root").AbsolutePosition.X, 150, 1e-3, "centred in 400px")
		end)
	end)

	t.test("UIGridLayout wraps cells by available width", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local client = sim.clients[1]
			ui(
				client,
				[[
				local root = new("Frame", { Name = "Root", Size = UDim2.fromOffset(200, 300) })
				new("UIGridLayout", {
					Name = "Grid",
					CellSize = UDim2.fromOffset(50, 50),
					CellPadding = UDim2.fromOffset(10, 10),
				}, root)
				for i = 1, 4 do
					new("Frame", { Name = "C" .. i, LayoutOrder = i }, root)
				end
			]]
			)
			local c1, c2, c3, c4 = get(client, "T.Root.C1"), get(client, "T.Root.C2"), get(client, "T.Root.C3"), get(client, "T.Root.C4")
			t.near(c1.AbsoluteSize.X, 50, 1e-3)
			t.near(c2.AbsolutePosition.X - c1.AbsolutePosition.X, 60, 1e-3)
			t.near(c3.AbsolutePosition.X - c2.AbsolutePosition.X, 60, 1e-3)
			t.near(c4.AbsolutePosition.X, c1.AbsolutePosition.X, 1e-3, "fourth cell wraps to the next row")
			t.near(c4.AbsolutePosition.Y - c1.AbsolutePosition.Y, 60, 1e-3)
		end)
	end)

	t.test("UIPadding, UIScale and UIAspectRatioConstraint", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local client = sim.clients[1]
			ui(
				client,
				[[
				local padded = new("Frame", { Name = "Padded", Size = UDim2.fromOffset(200, 100) })
				new("UIPadding", {
					PaddingLeft = UDim.new(0, 20), PaddingRight = UDim.new(0, 20),
					PaddingTop = UDim.new(0, 30), PaddingBottom = UDim.new(0, 10),
				}, padded)
				new("Frame", { Name = "Inner", Size = UDim2.fromScale(1, 1) }, padded)

				local scaled = new("Frame", { Name = "Scaled", Size = UDim2.fromOffset(100, 50) })
				new("UIScale", { Scale = 2 }, scaled)
				new("Frame", { Name = "Kid", Size = UDim2.fromOffset(10, 10) }, scaled)

				local box = new("Frame", { Name = "Box", Size = UDim2.fromOffset(400, 200) })
				local ratio = new("Frame", { Name = "Ratio", Size = UDim2.fromScale(1, 1) }, box)
				new("UIAspectRatioConstraint", { AspectRatio = 1 }, ratio)
			]]
			)
			local padded, inner = get(client, "T.Padded"), get(client, "T.Padded.Inner")
			t.near(inner.AbsolutePosition.X - padded.AbsolutePosition.X, 20, 1e-3)
			t.near(inner.AbsolutePosition.Y - padded.AbsolutePosition.Y, 30, 1e-3)
			t.near(inner.AbsoluteSize.X, 160, 1e-3)
			t.near(inner.AbsoluteSize.Y, 60, 1e-3)
			local scaled, kid = get(client, "T.Scaled"), get(client, "T.Scaled.Kid")
			t.near(scaled.AbsoluteSize.X, 200, 1e-3)
			t.near(scaled.AbsoluteSize.Y, 100, 1e-3)
			t.near(kid.AbsoluteSize.X, 20, 1e-3, "children inherit the scale")
			local ratio = get(client, "T.Box.Ratio")
			t.near(ratio.AbsoluteSize.X, 200, 1e-3, "square fitted in 400x200")
			t.near(ratio.AbsoluteSize.Y, 200, 1e-3)
		end)
	end)

	t.test("ClipsDescendants limits drawing and hit testing", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local client = sim.clients[1]
			ui(
				client,
				[[
				local root = new("Frame", { Name = "Root", Size = UDim2.fromOffset(100, 100), ClipsDescendants = true })
				new("TextButton", { Name = "Inside", Text = "in", Position = UDim2.fromOffset(10, 10), Size = UDim2.fromOffset(40, 40) }, root)
				new("TextButton", { Name = "Edge", Text = "edge", Position = UDim2.fromOffset(80, 10), Size = UDim2.fromOffset(100, 40) }, root)
			]]
			)
			local inset = client.guiInset.Y
			local layout, gui = client.layout, client.playerGui
			local inside = get(client, "T.Root.Inside")
			t.eq(layout:hitTest(gui, 20, inset + 20, client.viewport, client.guiInset), inside)
			t.eq(layout:hitTest(gui, 90, inset + 20, client.viewport, client.guiInset), get(client, "T.Root.Edge"), "visible part of Edge is clickable")
			t.eq(layout:hitTest(gui, 150, inset + 20, client.viewport, client.guiInset), nil, "clipped part of Edge is not")
			local draw = layout:buildDrawList(gui, client.viewport, client.guiInset)
			local edgeRow
			for _, row in draw do
				if row.name == "Edge" then
					edgeRow = row
				end
			end
			t.ok(edgeRow ~= nil)
			t.near(edgeRow.clip[3], 100, 1e-3, "clip rect is the clipping ancestor's width")
			t.near(edgeRow.rect[3], 100, 1e-3, "own rect is unclipped")
		end)
	end)

	-----------------------------------------------------------------------
	-- Input
	-----------------------------------------------------------------------
	t.test("hitTest / clickScreen / clickGui / clickText activate buttons", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local client = sim.clients[1]
			ui(
				client,
				[[
				_G.clicks = 0
				local frame = new("Frame", { Name = "Panel", Size = UDim2.fromOffset(300, 200), Position = UDim2.fromOffset(50, 50) })
				local buy = new("TextButton", { Name = "Buy", Text = "Buy now", Size = UDim2.fromOffset(120, 40), Position = UDim2.fromOffset(10, 10) }, frame)
				buy.Activated:Connect(function() _G.clicks += 1 end)
				buy.MouseButton1Click:Connect(function() _G.clicked = true end)
				new("TextButton", { Name = "Sell", Text = "Sell", Size = UDim2.fromOffset(120, 40), Position = UDim2.fromOffset(10, 100) }, frame)
			]]
			)
			local buy = get(client, "T.Panel.Buy")
			local inset = client.guiInset.Y
			local cx, cy = 50 + 10 + 60, inset + 50 + 10 + 20
			t.eq(client.layout:hitTest(client.playerGui, cx, cy, client.viewport, client.guiInset), buy)
			t.eq(client.layout:hitTest(client.playerGui, 5, 5, client.viewport, client.guiInset), nil, "empty space")
			t.eq(client.layout:hitTest(client.playerGui, 60, inset + 50 + 150, client.viewport, client.guiInset), nil, "non-interactive Panel is click-through")

			t.eq(client:clickScreen(cx, cy), buy)
			t.eq(client:eval("return _G.clicks"), 1, "clickScreen fires Activated")
			t.eq(client:eval("return _G.clicked"), true, "and MouseButton1Click")
			client:clickGui("Buy")
			t.eq(client:eval("return _G.clicks"), 2, "clickGui by name")
			client:clickGui("Panel.Buy")
			t.eq(client:eval("return _G.clicks"), 3, "clickGui by path suffix")
			client:clickText("buy now")
			t.eq(client:eval("return _G.clicks"), 4, "clickText exact, case-insensitive")
			client:clickText("buy")
			t.eq(client:eval("return _G.clicks"), 5, "clickText partial")
			t.throws(function()
				client:clickText("does not exist")
			end, "No visible button")
			t.throws(function()
				client:clickGui("Nope")
			end, "not found")

			-- an invisible or covered control cannot be clicked
			buy.Visible = false
			t.throws(function()
				client:clickGui("Buy")
			end, "Invisible, obscured")
			buy.Visible = true
			ui(client, [[new("TextButton", { Name = "Cover", Text = "", ZIndex = 50, Size = UDim2.fromOffset(500, 500), Position = UDim2.fromOffset(0, 0) })]])
			t.eq(client.layout:hitTest(client.playerGui, cx, cy, client.viewport, client.guiInset), get(client, "T.Cover"), "higher ZIndex wins")
			t.throws(function()
				client:clickGui("Buy")
			end, "Invisible, obscured")
			t.eq(client:eval("return _G.clicks"), 5, "no click leaked through the cover")
			t.eq(#sim:getErrors(), 0)
		end)
	end)

	t.test("UserInputService:IsKeyDown(Enum.KeyCode.X) reflects held keys", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local client = sim.clients[1]
			local query = "return game:GetService('UserInputService'):IsKeyDown(Enum.KeyCode.E)"
			t.eq(client:eval(query), false)
			client:keyDown("E")
			t.eq(client:eval(query), true, "key is held after keyDown")
			client:keyUp("E")
			t.eq(client:eval(query), false, "released after keyUp")
		end)
	end)
	t.test("Keyboard and mouse input reach UserInputService", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local client = sim.clients[1]
			client:eval(
				[[
				local uis = game:GetService("UserInputService")
				_G.keys = {}
				uis.InputBegan:Connect(function(input, processed) table.insert(_G.keys, input.KeyCode.Name .. ":down") end)
				uis.InputEnded:Connect(function(input) table.insert(_G.keys, input.KeyCode.Name .. ":up") end)
			]]
			)
			client:keyDown("E")
			client:keyUp("E")
			client:pressKey("Space")
			t.eq(client:eval("return table.concat(_G.keys, ',')"), "E:down,E:up,Space:down,Space:up")
			client:moveMouse(300, 200)
			t.eq(client:eval("local p = game:GetService('UserInputService'):GetMouseLocation() return p.X + p.Y"), 500)
		end)
	end)

	-----------------------------------------------------------------------
	-- Multi-resolution safe-rail audit
	-----------------------------------------------------------------------
	local function auditKinds(issues, pathPart)
		local kinds = {}
		for _, issue in issues do
			if string.find(issue.path, pathPart, 1, true) then
				kinds[issue.kind] = issue.severity
			end
		end
		return kinds
	end

	t.test("UI audit flags a bottom button that falls off-screen on small viewports", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local client = sim.clients[1]
			ui(
				client,
				[[
				new("TextButton", { Name = "Bottom", Text = "Collect", Size = UDim2.fromOffset(200, 50), Position = UDim2.fromOffset(20, 600) })
				new("TextButton", { Name = "Top", Text = "Menu", Size = UDim2.fromOffset(100, 40), Position = UDim2.fromOffset(20, 20) })
			]]
			)
			local desktop = sim:auditUI(1, { viewport = Vector2.new(1280, 720) })
			t.eq(auditKinds(desktop, "Bottom"), {}, "fits at 1280x720")
			t.eq(auditKinds(desktop, "Top"), {})

			local phone = sim:auditUI(1, { viewport = Vector2.new(844, 390) })
			local bottom = auditKinds(phone, "Bottom")
			t.eq(bottom.offscreen, "error", "Bottom is completely below the 390px viewport")
			t.eq(auditKinds(phone, "Top"), {}, "Top is still fine on the phone")

			-- the same viewport can be requested at boot
			local phoneSim, phoneCleanup = boot(nil, { viewport = Vector2.new(844, 390) })
			guard(phoneCleanup, function()
				t.eq(phoneSim.clients[1].viewport, Vector2.new(844, 390))
				ui(phoneSim.clients[1], [[new("TextButton", { Name = "Bottom", Text = "Collect", Size = UDim2.fromOffset(200, 50), Position = UDim2.fromOffset(20, 600) })]])
				t.eq(auditKinds(phoneSim:auditUI(1), "Bottom").offscreen, "error")
			end)

			-- a button inside the bottom safe margin is warned about
			ui(client, [[new("TextButton", { Name = "Rail", Text = "Rail", Size = UDim2.fromOffset(100, 40), Position = UDim2.fromOffset(300, 640) })]])
			local rail = auditKinds(sim:auditUI(1, { viewport = Vector2.new(1280, 720) }), "Rail")
			t.ok(rail.safe_margin_bottom ~= nil or rail.offscreen_partial ~= nil, "bottom rail overlap detected")
		end)
	end)

	t.test("UI audit flags small targets, overflowing and overlapping text, and occlusion", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local client = sim.clients[1]
			ui(
				client,
				[[
				new("TextButton", { Name = "Tiny", Text = "x", Size = UDim2.fromOffset(30, 30), Position = UDim2.fromOffset(10, 10) })
				new("TextLabel", { Name = "Long", Text = "This label is far too long for its box", TextSize = 24,
					Size = UDim2.fromOffset(80, 30), Position = UDim2.fromOffset(100, 10) })
				new("TextLabel", { Name = "Fits", Text = "ok then", Size = UDim2.fromOffset(120, 30), Position = UDim2.fromOffset(10, 60) })
				local group = new("Frame", { Name = "Group", Size = UDim2.fromOffset(200, 40), Position = UDim2.fromOffset(10, 110) })
				new("TextLabel", { Name = "One", Text = "first", Size = UDim2.fromOffset(100, 40) }, group)
				new("TextLabel", { Name = "Two", Text = "second", Size = UDim2.fromOffset(100, 40), Position = UDim2.fromOffset(20, 0) }, group)
				new("TextButton", { Name = "Under", Text = "Buy", Size = UDim2.fromOffset(100, 40), Position = UDim2.fromOffset(300, 100) })

				local pg = game.Players.LocalPlayer.PlayerGui
				local function overlay(name, order, props)
					local screen = Instance.new("ScreenGui")
					screen.Name = name
					screen.DisplayOrder = order
					screen.IgnoreGuiInset = true
					screen.Parent = pg
					new("Frame", props, screen)
				end
				overlay("Dim", 5, { Name = "Full", Size = UDim2.fromScale(1, 1) })
			]]
			)
			local phone = sim:auditUI(1, { viewport = Vector2.new(667, 375) })
			t.eq(auditKinds(phone, "Tiny").small_touch_target, "warning")
			t.eq(auditKinds(sim:auditUI(1, { viewport = Vector2.new(1280, 720) }), "Tiny").small_touch_target, nil)
			t.eq(auditKinds(phone, "Long").text_overflow, "warning")
			t.eq(auditKinds(phone, "Fits").text_overflow, nil)
			t.eq(auditKinds(phone, "Group.Two").overlapping_text, "warning")
			t.eq(auditKinds(phone, "Under").occluded_interactive, nil, "a full-screen backdrop is not flagged")
			client:eval([[
				local screen = Instance.new("ScreenGui")
				screen.DisplayOrder = 10
				screen.IgnoreGuiInset = true
				screen.Parent = game.Players.LocalPlayer.PlayerGui
				local modal = Instance.new("Frame")
				modal.Size = UDim2.fromOffset(200, 120)
				modal.Position = UDim2.fromOffset(280, 100)
				modal.Parent = screen
			]])
			local covered = sim:auditUI(1, { viewport = Vector2.new(667, 375) })
			t.eq(auditKinds(covered, "Under").occluded_interactive, "warning")
		end)
	end)

	t.test("SurfaceGui in Workspace and PlayerGui+Adornee is captured and rendered", function()
		local sim, cleanup = boot()
		local dir = tempDir("surface")
		fs.writeDir(dir)
		local ok, err = pcall(function()
			local client = sim.clients[1]
			client:eval([[
				local function board(name, parent, adornee, face)
					local sg = Instance.new("SurfaceGui")
					sg.Name = name
					sg.Face = face
					sg.Adornee = adornee
					local label = Instance.new("TextLabel")
					label.Size = UDim2.fromScale(1, 1)
					label.Text = name
					label.Parent = sg
					sg.Parent = parent
				end
				local part = Instance.new("Part")
				part.Name = "Board"
				part.Anchored = true
				part.Size = Vector3.new(8, 4, 2)
				part.Position = Vector3.new(0, 3, 0)
				part.Parent = workspace
				board("OnPart", part, nil, Enum.NormalId.Front)
				board("FromGui", game.Players.LocalPlayer.PlayerGui, part, Enum.NormalId.Back)
				board("Orphan", game.Players.LocalPlayer.PlayerGui, nil, Enum.NormalId.Back)
			]])
			local snap = Snapshot.capture(sim, "client:1")
			local byFace = {}
			for _, sg in snap.fx.surfaceGuis do
				byFace[sg.face] = sg
			end
			t.eq(#snap.fx.surfaceGuis, 2, "a SurfaceGui with no BasePart adornee is skipped")
			t.eq(byFace.Front.items[1].text, "OnPart")
			t.eq(byFace.Back.items[1].text, "FromGui")
			t.eq(byFace.Front.canvasSize, { 800, 600 })
			t.eq(byFace.Front.corners[1], { 4, 5, -1 }, "Front top-left is at +X, seen from -Z")
			t.eq(byFace.Back.corners[1], { -4, 5, 1 })
			client:eval([[
				local part = workspace.Board
				local pps = Instance.new("SurfaceGui")
				pps.Name = "StudBoard"
				pps.SizingMode = Enum.SurfaceGuiSizingMode.PixelsPerStud
				pps.PixelsPerStud = 25
				pps.ZOffset = 2
				local rt = Instance.new("TextLabel")
				rt.Size = UDim2.fromScale(1, 1)
				rt.RichText = true
				rt.Text = "<b>Hi</b>"
				rt.Parent = pps
				pps.Parent = part
			]])
			local snap2 = Snapshot.capture(sim, "client:1")
			local stud = nil
			for _, sg in snap2.fx.surfaceGuis do
				if sg.zOffset == 2 then stud = sg end
			end
			t.ok(stud ~= nil, "SurfaceGui with ZOffset emitted")
			t.eq(stud.canvasSize, { 200, 100 }, "8x4 part at 25 PixelsPerStud -> 200x100")
			t.eq(stud.items[1].richText, true)
			local jsonPath, pngPath = dir .. "/snap.json", dir .. "/out.png"
			fs.writeFile(jsonPath, serde.encode("json", snap))
			local result = process.exec("python", { ROOT .. "/renderer/render.py", "--input", jsonPath, "--png", pngPath })
			t.ok(result.ok, result.stderr)
			t.ok(fs.isFile(pngPath))
		end)
		pcall(fs.removeDir, dir)
		cleanup()
		if not ok then
			error(err, 0)
		end
	end)

	-----------------------------------------------------------------------
	-- Snapshot
	-----------------------------------------------------------------------
	t.test("Snapshot.capture matches the Contract B schema", function()
		local sim, cleanup = boot({ ["src/server/Scene.server.luau"] = SCENE })
		guard(cleanup, function()
			local client = sim.clients[1]
			ui(client, [[new("TextButton", { Name = "Hud", Text = "Play", BackgroundColor3 = Color3.new(0, 0, 1), Size = UDim2.fromOffset(120, 40), Position = UDim2.fromOffset(10, 10) })]])
			sim:advance(0.2, 30)

			local profile = sim:getProfile()
			local descendantsBefore, raysBefore = profile.getDescendants, profile.raycasts
			local snap = Snapshot.capture(sim, "client:1")
			Snapshot.capture(sim, "server")
			Snapshot.capture(sim)
			t.eq(sim:getProfile().getDescendants, descendantsBefore, "capture never calls GetDescendants")
			t.eq(sim:getProfile().raycasts, raysBefore, "capture never raycasts")

			t.eq(snap.version, 1)
			local meta = snap.meta
			t.eq(meta.view, "client:1")
			t.eq(type(meta.project), "string")
			t.ok(meta.simTime >= 0.19 and meta.simTime <= 0.5, "simTime " .. tostring(meta.simTime))
			t.ok(meta.frame >= 6)
			t.eq(meta.viewport, { 1280, 720 })
			t.eq(meta.playerCount, 1)
			t.ok(meta.instanceCount > 20)
			t.eq(meta.errorCount, 0)
			t.eq(type(meta.fps), "number")

			local cam = snap.camera
			for _, key in { "pos", "right", "up", "look" } do
				t.ok(isArrayOf(cam[key], 3), "camera." .. key)
			end
			t.near(cam.fov, 70)
			local look, right, up = cam.look, cam.right, cam.up
			t.near(math.sqrt(look[1] ^ 2 + look[2] ^ 2 + look[3] ^ 2), 1, 1e-3)
			t.near(right[1] * up[1] + right[2] * up[2] + right[3] * up[3], 0, 1e-3)
			-- right x up == -look in Roblox's right-handed convention
			t.near(right[2] * up[3] - right[3] * up[2], -look[1], 1e-3)
			t.near(right[3] * up[1] - right[1] * up[3], -look[2], 1e-3)
			t.near(right[1] * up[2] - right[2] * up[1], -look[3], 1e-3)

			local lighting = snap.lighting
			t.near(lighting.clockTime, 6)
			t.eq(type(lighting.brightness), "number")
			for _, key in { "ambient", "fogColor" } do
				t.ok(isArrayOf(lighting[key], 3), "lighting." .. key)
			end
			t.eq(type(lighting.fogStart), "number")
			t.eq(type(lighting.fogEnd), "number")

			local byName, ids, shapes = {}, {}, {}
			for _, part in snap.parts do
				byName[part.name] = part
				t.eq(type(part.id), "string")
				t.ok(not ids[part.id], "unique id " .. part.id)
				ids[part.id] = true
				shapes[part.shape] = true
				for _, key in { "pos", "right", "up", "look", "size", "color" } do
					t.ok(isArrayOf(part[key], 3), part.name .. "." .. key)
				end
				t.eq(type(part.transparency), "number")
				t.eq(type(part.material), "string")
				t.eq(type(part.path), "string")
				t.ok(part.transparency < 1)
			end
			t.eq(byName.Ghost, nil, "fully transparent parts are omitted")
			t.eq(byName.Terrain, nil)
			t.ok(shapes.Block and shapes.Ball and shapes.Cylinder and shapes.Wedge, "all shape kinds exported")
			t.eq(byName.Ball.shape, "Ball")
			t.eq(byName.Floor.material, "Grass")
			t.eq(byName.Floor.path, "Workspace.Floor")
			t.eq(byName.Floor.size, { 60, 2, 60 })
			t.near(byName.Floor.pos[2], -1)
			t.near(byName.Ball.color[1], 1, 1e-3)
			t.ok(isArrayOf(byName.Ball.highlight, 3), "Highlight child marks the part")
			t.near(byName.Ball.highlight[1], 1)
			t.eq(byName.Floor.highlight, nil)

			t.eq(#snap.fx.beams, 1)
			local beam = snap.fx.beams[1]
			t.ok(isArrayOf(beam.from, 3) and isArrayOf(beam.to, 3))
			t.near(beam.from[2], 0, 1e-3, "Attachment0 world position (floor top)")
			t.near(beam.to[1], 5, 1e-3)
			t.near(beam.width, 0.5)
			t.ok(isArrayOf(beam.color, 3))
			t.eq(type(beam.transparency), "number")
			t.ok(#snap.fx.particles >= 1, "emitter exported")
			local particle = snap.fx.particles[1]
			t.ok(isArrayOf(particle.pos, 3))
			t.eq(type(particle.radius), "number")
			t.ok(particle.count >= 1)
			t.eq(#snap.fx.billboards, 1)
			t.eq(snap.fx.billboards[1].text, "Hello")
			t.near(snap.fx.billboards[1].color[2], 1)
			t.ok(isArrayOf(snap.fx.billboards[1].pos, 3))
			t.eq(type(snap.fx.billboards[1].bgTransparency), "number")

			t.ok(#snap.gui >= 1, "button in the draw list")
			local hud
			for _, row in snap.gui do
				if row.name == "Hud" then
					hud = row
				end
			end
			t.ok(hud ~= nil)
			t.eq(hud.text, "Play")
			t.eq(hud.interactive, true)
			t.eq(hud.className, "TextButton")
			t.ok(isArrayOf(hud.rect, 4) and isArrayOf(hud.clip, 4) and isArrayOf(hud.bgColor, 3))
			t.near(hud.bgColor[3], 1)

			local d = snap.diagnostics
			for _, key in { "errors", "warns", "prints", "remotes", "waiting" } do
				t.eq(type(d[key]), "table", "diagnostics." .. key)
			end
			t.ok(#d.prints >= 1, "scene print captured")

			-- server view: world but no GUI
			local server = Snapshot.capture(sim, "server")
			t.eq(server.meta.view, "server")
			t.eq(server.gui, {})
			t.ok(#server.parts >= 4)
			t.eq(Snapshot.capture(sim).meta.view, "client:1", "default view prefers client:1")

			-- JSON round trip as consumed by render.py
			local decoded = serde.decode("json", serde.encode("json", snap))
			t.eq(decoded.meta.viewport, { 1280, 720 })
			t.eq(#decoded.parts, #snap.parts)
		end)
	end)

	t.test("Snapshot honours setCamera overrides", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local base = Snapshot.capture(sim, "client:1").camera
			t.vec(Vector3.new(base.pos[1], base.pos[2], base.pos[3]), 0, 7, 14)
			sim:setCamera(Vector3.new(0, 10, 20), Vector3.zero, 50)
			local snap = Snapshot.capture(sim, "client:1")
			t.near(snap.camera.fov, 50)
			t.vec(Vector3.new(snap.camera.pos[1], snap.camera.pos[2], snap.camera.pos[3]), 0, 10, 20)
			local expected = Vector3.new(0, -10, -20).Unit
			t.vec(Vector3.new(snap.camera.look[1], snap.camera.look[2], snap.camera.look[3]), expected.X, expected.Y, expected.Z, 1e-3, "no 180 degree flip")
			sim:setCamera(Vector3.new(30, 0, 0), Vector3.zero)
			local side = Snapshot.capture(sim, "client:1").camera
			t.near(side.look[1], -1, 1e-3)
			t.near(side.fov, 70, 1e-6, "fov defaults when omitted")
			sim:clearCameraOverride()
			t.near(Snapshot.capture(sim, "client:1").camera.pos[3], 14)
		end)
	end)

	t.test("Custom camera follows SpawnLocation character until scripted", function()
		local spawnServer = [[
			local sp = Instance.new("SpawnLocation")
			sp.Size = Vector3.new(8, 1, 8)
			sp.Position = Vector3.new(30, 0.5, 50)
			sp.Anchored = true
			sp.Parent = workspace
		]]
		local sim, cleanup = boot({ ["src/server/Spawn.server.luau"] = spawnServer })
		guard(cleanup, function()
			local snap = Snapshot.capture(sim, "client:1")
			t.vec(Vector3.new(snap.camera.pos[1], snap.camera.pos[2], snap.camera.pos[3]), 30, 8, 64, 1e-2)
			sim:advance(0.1, 30)
			local afterStep = Snapshot.capture(sim, "client:1")
			t.vec(Vector3.new(afterStep.camera.pos[1], afterStep.camera.pos[2], afterStep.camera.pos[3]), 30, 8, 64, 1e-2)
			sim.clients[1]:eval("workspace.CurrentCamera.CFrame = CFrame.new(1, 2, 3)")
			sim:advance(0.1, 30)
			local scripted = Snapshot.capture(sim, "client:1")
			t.vec(Vector3.new(scripted.camera.pos[1], scripted.camera.pos[2], scripted.camera.pos[3]), 1, 2, 3, 1e-2)
		end)
	end)

	t.test("Snapshot.serializeTree and inspectInstance", function()
		local sim, cleanup = boot({ ["src/server/Scene.server.luau"] = SCENE })
		guard(cleanup, function()
			sim:advance(0.1, 30)
			local root = Snapshot.serializeTree(sim, "server", "DataModel", 1)
			t.eq(root.className, "DataModel")
			t.ok(root.childCount > 5)
			t.eq(type(root.id), "string")
			local children = {}
			for _, child in root.children do
				children[child.name] = child
				t.eq(child.children, nil, "depth 1 does not expand grandchildren")
			end
			t.ok(children.Workspace and children.ReplicatedStorage and children.ServerStorage)
			t.eq(Snapshot.serializeTree(sim, "server", "DataModel", 0).children, nil)

			local ws = Snapshot.serializeTree(sim, "server", children.Workspace.id, 2)
			t.eq(ws.name, "Workspace")
			local names = {}
			for _, child in ws.children do
				names[child.name] = child
			end
			t.ok(names.Floor and names.Ball and names.Camera)
			t.ok(names.Floor.childCount >= 2, "Floor has attachments and a beam")
			t.ok(Snapshot.serializeTree(sim, "server", "nope").error ~= nil)

			-- the client's tree does not contain server-only content
			local clientTree = Snapshot.serializeTree(sim, "client:1", "DataModel", 1)
			for _, child in clientTree.children do
				if child.name == "ServerStorage" or child.name == "ServerScriptService" then
					t.eq(child.childCount, 0, child.name .. " is empty on the client")
				end
			end

			local info = Snapshot.inspectInstance(sim, "server", names.Floor.id)
			t.eq(info.name, "Floor")
			t.eq(info.className, "Part")
			t.eq(info.path, "Workspace.Floor")
			t.eq(info.properties.Size, { x = 60, y = 2, z = 60 })
			t.eq(info.properties.Anchored, true)
			t.eq(info.attributes, { "Level = 7" })
			t.eq(info.attributeMap.Level, 7)
			t.eq(info.tags, { "Ground" })
			t.ok(#info.children >= 2)
			t.eq(type(info.children[1].id), "string")
			t.ok(Snapshot.inspectInstance(sim, "server", "99999999").error ~= nil)
			-- everything the viewer asks for is JSON encodable
			t.ok(#serde.encode("json", info) > 50)
			t.ok(#serde.encode("json", root) > 50)
		end)
	end)

	-----------------------------------------------------------------------
	-- HTTP server (Contract C)
	-----------------------------------------------------------------------
	t.test("Server serves every Contract C route and stops cleanly", function()
		local root = tempDir("srv")
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/server/Scene.server.luau"] = SCENE .. "\n_G.bootToken = (_G.bootToken or 0) + 1",
			["src/shared/Placeholder.luau"] = "return {}",
		})
		local live = SimWorld.boot(root, { players = 1 })
		local server = Server.start(live, {
			port = 0,
			fps = 30,
			reboot = function()
				return SimWorld.boot(root, { players = 1 })
			end,
		})
		local url = server.url
		local ok, err = pcall(function()
			t.ok(server.port >= 1024 and server.port <= 65535)
			t.eq(url, "http://127.0.0.1:" .. server.port)

			-- viewer page
			local page = net.request(url .. "/")
			t.eq(page.statusCode, 200)
			t.contains(page.headers["content-type"], "text/html")
			t.contains(string.lower(page.body), "<html")

			-- state
			local res, state = request("GET", url .. "/api/state")
			t.eq(res.statusCode, 200)
			t.eq(res.headers["access-control-allow-origin"], "*", "CORS header")
			t.eq(state.running, false)
			t.eq(state.speed, 1)
			t.eq(state.view, "client:1")
			t.eq(state.views, { "server", "client:1" })
			t.eq(state.playerCount, 1)
			t.eq(state.errorCount, 0)
			t.eq(type(state.simTime), "number")
			t.eq(type(state.frame), "number")
			t.eq(state.fps, 30)

			-- snapshot / tree / inspect / logs / audit
			local _, snap = request("GET", url .. "/api/snapshot?view=client:1")
			t.eq(snap.version, 1)
			t.eq(snap.meta.view, "client:1")
			t.eq(snap.meta.viewport, { 1280, 720 })
			local _, serverSnap = request("GET", url .. "/api/snapshot?view=server")
			t.eq(serverSnap.meta.view, "server")
			t.ok(#serverSnap.parts >= 4)
			local _, tree = request("GET", url .. "/api/tree?view=server&root=DataModel&depth=1")
			t.eq(tree.className, "DataModel")
			local floorId
			for _, part in serverSnap.parts do
				if part.name == "Floor" then
					floorId = part.id
				end
			end
			local _, info = request("GET", url .. "/api/inspect?view=server&id=" .. floorId)
			t.eq(info.name, "Floor")
			local _, logs = request("GET", url .. "/api/logs?since=0")
			t.eq(type(logs.cursor), "number")
			t.ok(#logs.logs >= 1)
			t.eq(logs.logs[1].message, "scene ready")
			t.eq(logs.remotes, {})
			local _, again = request("GET", url .. "/api/logs?since=" .. string.format("%d", logs.cursor))
			t.eq(#again.logs, 0, "cursor skips entries already delivered")
			local _, audit = request("GET", url .. "/api/audit?view=client:1")
			t.eq(type(audit), "table")
			local _, serverAudit = request("GET", url .. "/api/audit?view=server")
			t.eq(serverAudit, {})

			-- control: step / speed / players / view
			local frameBefore = state.frame
			local _, stepped = request("POST", url .. "/api/control", { action = "step", frames = 3 })
			t.eq(stepped.ok, true)
			local _, state2 = request("GET", url .. "/api/state")
			t.eq(state2.frame, frameBefore + 3)
			request("POST", url .. "/api/control", { action = "step", dt = 0.5 })
			local _, state3 = request("GET", url .. "/api/state")
			t.near(state3.simTime - state2.simTime, 0.5, 1e-6, "step with explicit dt")
			request("POST", url .. "/api/control", { action = "speed", speed = 2 })
			t.eq(select(2, request("GET", url .. "/api/state")).speed, 2)
			request("POST", url .. "/api/control", { action = "speed", speed = 1 })
			request("POST", url .. "/api/control", { action = "addPlayer" })
			local _, withTwo = request("GET", url .. "/api/state")
			t.eq(withTwo.playerCount, 2)
			t.eq(withTwo.views, { "server", "client:1", "client:2" })
			request("POST", url .. "/api/control", { action = "removePlayer" })
			t.eq(select(2, request("GET", url .. "/api/state")).playerCount, 1)
			request("POST", url .. "/api/control", { action = "setView", view = "server" })
			t.eq(select(2, request("GET", url .. "/api/state")).view, "server")
			request("POST", url .. "/api/control", { action = "setView", view = "client:1" })
			local bad = request("POST", url .. "/api/control", { action = "dance" })
			t.eq(bad.statusCode, 400)

			-- play runs the simulation in the background, pause stops it
			request("POST", url .. "/api/control", { action = "play" })
			t.eq(select(2, request("GET", url .. "/api/state")).running, true)
			task.wait(0.4)
			request("POST", url .. "/api/control", { action = "pause" })
			local _, paused = request("GET", url .. "/api/state")
			t.eq(paused.running, false)
			t.ok(paused.frame > state3.frame + 3, "background loop advanced frames: " .. paused.frame .. " vs " .. state3.frame)
			task.wait(0.15)
			t.eq(select(2, request("GET", url .. "/api/state")).frame, paused.frame, "no frames after pause")

			-- eval
			local _, evalOk = request("POST", url .. "/api/eval", { view = "server", code = "1 + 1" })
			t.eq(evalOk.ok, true)
			t.eq(evalOk.result, "2")
			local _, evalStmt = request("POST", url .. "/api/eval", { view = "server", code = "print('from eval') return _G.bootToken" })
			t.eq(evalStmt.ok, true)
			t.eq(evalStmt.result, "1")
			t.ok(#evalStmt.logs >= 1)
			local _, evalClient = request("POST", url .. "/api/eval", { view = "client:1", code = "game.Players.LocalPlayer.Name" })
			t.eq(evalClient.result, "Player1")
			local _, evalErr = request("POST", url .. "/api/eval", { view = "server", code = "error('nope')" })
			t.eq(evalErr.ok, false)
			t.contains(evalErr.error, "nope")
			local _, evalSyntax = request("POST", url .. "/api/eval", { view = "server", code = "return +" })
			t.eq(evalSyntax.ok, false)

			-- input
			ui(live.clients[1], [[
				_G.hit = 0
				local b = new("TextButton", { Name = "Btn", Text = "x", Size = UDim2.fromOffset(100, 40), Position = UDim2.fromOffset(100, 100) })
				b.Activated:Connect(function() _G.hit += 1 end)
			]])
			local inset = live.clients[1].guiInset.Y
			local _, clicked = request("POST", url .. "/api/input", { view = "client:1", kind = "click", x = 150, y = 120 + inset })
			t.eq(clicked.ok, true)
			request("POST", url .. "/api/input", { view = "client:1", kind = "clickGui", guiPath = "T.Btn" })
			t.eq(live.clients[1]:eval("return _G.hit"), 2)
			request("POST", url .. "/api/input", { view = "client:1", kind = "keyDown", key = "W" })
			request("POST", url .. "/api/input", { view = "client:1", kind = "keyUp", key = "W" })
			request("POST", url .. "/api/input", { view = "client:1", kind = "mouseMove", x = 10, y = 10 })
			local serverInput = request("POST", url .. "/api/input", { view = "server", kind = "click", x = 1, y = 1 })
			t.eq(serverInput.statusCode, 400, "input needs a client view")

			-- 404 and viewer fallback
			t.eq(net.request(url .. "/api/nope").statusCode, 404)
			t.eq(request("OPTIONS", url .. "/api/state").statusCode, 204)

			-- reset reboots the project cleanly
			live:evalServer("_G.dirty = true")
			request("POST", url .. "/api/control", { action = "reset" })
			local _, afterReset = request("GET", url .. "/api/state")
			t.ok(afterReset.frame < 10, "frame counter restarted: " .. afterReset.frame)
			local _, dirty = request("POST", url .. "/api/eval", { view = "server", code = "_G.dirty" })
			t.eq(dirty.result, "nil", "globals from the previous run are gone")
			t.eq(afterReset.playerCount, 1)
			t.eq(afterReset.errorCount, 0)
		end)
		server.stop()
		pcall(function()
			server.state.sim:destroy()
		end)
		pcall(function()
			live:destroy()
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
		local after = pcall(net.request, url .. "/api/state")
		t.eq(after, false, "port is closed after stop()")
	end)

	t.test("Server caches GET /api/snapshot per revision and invalidates on step", function()
		local root = tempDir("srvcache")
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/server/Scene.server.luau"] = SCENE,
			["src/shared/Placeholder.luau"] = "return {}",
		})
		local live = SimWorld.boot(root, { players = 1 })
		local server = Server.start(live, { port = 0, fps = 30 })
		local ok, err = pcall(function()
			local r1, s1 = request("GET", server.url .. "/api/snapshot?view=client:1")
			local r2, s2 = request("GET", server.url .. "/api/snapshot?view=client:1")
			t.eq(r1.statusCode, 200)
			t.eq(r2.statusCode, 200)
			t.eq(r2.body, r1.body, "cached snapshot matches within same revision")
			t.eq(s2.meta.frame, s1.meta.frame)
			request("POST", server.url .. "/api/control", { action = "step", frames = 2 })
			local r3, s3 = request("GET", server.url .. "/api/snapshot?view=client:1")
			t.eq(s3.meta.frame, s1.meta.frame + 2)
			t.ok(r3.body ~= r1.body, "snapshot invalidated after step")
		end)
		server.stop()
		pcall(function()
			live:destroy()
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)

	t.test("Server degrades gracefully when the viewer file is missing", function()
		local sim, cleanup = boot()
		local server = Server.start(sim, { port = 0, viewerPath = tempDir("missing") .. "/index.html" })
		local ok, err = pcall(function()
			local res = net.request(server.url .. "/")
			t.eq(res.statusCode, 503)
			t.contains(res.body, "viewer unavailable")
			t.eq(net.request(server.url .. "/api/state").statusCode, 200, "API still available")
		end)
		server.stop()
		cleanup()
		if not ok then
			error(err, 0)
		end
	end)

	-----------------------------------------------------------------------
	-- Renderer + CLI
	-----------------------------------------------------------------------
	t.test("renderer/render.py produces a non-empty PNG from a snapshot", function()
		local sim, cleanup = boot({ ["src/server/Scene.server.luau"] = SCENE })
		local dir = tempDir("render")
		fs.writeDir(dir)
		local ok, err = pcall(function()
			sim:advance(0.2, 30)
			local jsonPath, pngPath = dir .. "/snap.json", dir .. "/out.png"
			fs.writeFile(jsonPath, serde.encode("json", Snapshot.capture(sim, "client:1")))
			local python
			for _, exe in { "python", "py", "python3" } do
				local launched, res = pcall(process.exec, exe, { "--version" })
				if launched and res.ok then
					python = exe
					break
				end
			end
			t.ok(python ~= nil, "python not found on PATH")
			local result = process.exec(python, { ROOT .. "/renderer/render.py", "--input", jsonPath, "--png", pngPath })
			t.ok(result.ok, "render.py exit code " .. tostring(result.code) .. ": " .. result.stderr)
			t.ok(fs.isFile(pngPath), "PNG written")
			local bytes = fs.readFile(pngPath)
			t.ok(#bytes > 1024, "PNG is non-trivial: " .. #bytes .. " bytes")
			t.eq(string.sub(bytes, 2, 4), "PNG", "valid PNG signature")
		end)
		pcall(fs.removeDir, dir)
		cleanup()
		t.ok(not fs.isDir(dir), "temp render dir removed")
		if not ok then
			error(err, 0)
		end
	end)

	t.test("CLI: help, boot, eval, test and exit codes", function()
		local help = runCli({ "--help" })
		t.eq(help.code, 0)
		t.contains(help.stdout, "Usage")
		t.contains(help.stdout, "rbxsim boot")
		t.eq(runCli({}).code, 0, "no args prints usage")
		t.eq(runCli({ "bogus" }).code, 2, "unknown command")

		local root = tempDir("cli")
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/server/Main.server.luau"] = 'print("cli hello"); workspace:SetAttribute("Answer", 42)',
			["src/shared/Placeholder.luau"] = "return {}",
		})
		local scenario = root .. "/scenario.luau"
		fs.writeFile(
			scenario,
			[[
			local ctx = ...
			local sim = ctx.sim
			assert(sim:evalServer("return workspace:GetAttribute('Answer')") == 42, "answer attribute")
			assert(ctx.rbxsimRoot ~= nil and ctx.projectPath ~= nil)
			local other = ctx.boot({ players = 2 })
			assert(#other.clients == 2, "boot helper honours options")
			return true
		]]
		)
		local failing = root .. "/failing.luau"
		fs.writeFile(failing, [[error("scenario assertion failed")]])
		local ok, err = pcall(function()
			local boot = runCli({ "boot", root, "--seconds", "0.5", "--profile", "--audit-resolutions", "1280x720,844x390" })
			t.eq(boot.code, 0, boot.stdout .. boot.stderr)
			t.contains(boot.stdout, "cli hello")
			t.contains(boot.stdout, "errors: 0")
			t.contains(boot.stdout, "-- profile --")
			t.contains(boot.stdout, "UI audit @ 844x390")
			t.contains(boot.stdout, "RESULT: OK")
			local asJson = runCli({ "boot", root, "--seconds", "0.2", "--json" })
			t.eq(asJson.code, 0)
			local parsed = serde.decode("json", asJson.stdout)
			t.eq(parsed.ok, true)

			local evalResult = runCli({ "eval", root, "--code", "workspace:GetAttribute('Answer') + 8" })
			t.eq(evalResult.code, 0, evalResult.stdout .. evalResult.stderr)
			t.eq(string.gsub(evalResult.stdout, "%s+$", ""), "50")
			local evalBad = runCli({ "eval", root, "--code", "error('bad')" })
			t.eq(evalBad.code, 1)
			t.contains(evalBad.stdout, "bad")

			local passing = runCli({ "test", root, scenario })
			t.eq(passing.code, 0, passing.stdout .. passing.stderr)
			t.contains(passing.stdout, "RESULT: PASS")
			local broken = runCli({ "test", root, failing })
			t.eq(broken.code, 1)
			t.contains(broken.stdout, "scenario assertion failed")

			local crashRoot = root .. "_crash"
			writeFiles(crashRoot, {
				["default.project.json"] = PROJECT,
				["src/server/Main.server.luau"] = 'error("boot crash")',
				["src/shared/Placeholder.luau"] = "return {}",
			})
			local crash = runCli({ "boot", crashRoot, "--seconds", "0.2" })
			pcall(fs.removeDir, crashRoot)
			t.eq(crash.code, 1, "script errors fail the boot")
			t.contains(crash.stdout, "boot crash")

			local missing = runCli({ "boot", root .. "/does-not-exist" })
			t.eq(missing.code, 1)
		end)
		pcall(fs.removeDir, root)
		t.ok(not fs.isDir(root))
		if not ok then
			error(err, 0)
		end
	end)

	t.test("CLI capture writes a PNG and cleans up temporary frames", function()
		local root = tempDir("cap")
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/server/Scene.server.luau"] = SCENE,
			["src/shared/Placeholder.luau"] = "return {}",
		})
		local png = root .. "/shot.png"
		local sheet = root .. "/sheet.png"
		local ok, err = pcall(function()
			local result = runCli({ "capture", root, "--seconds", "0.4", "--fps", "10", "--png", png, "--sheet", sheet, "--cols", "2" })
			t.eq(result.code, 0, result.stdout .. result.stderr)
			t.ok(fs.isFile(png) and #fs.readFile(png) > 1024, "PNG written")
			t.ok(fs.isFile(sheet) and #fs.readFile(sheet) > 1024, "contact sheet written")
			t.contains(result.stdout, "wrote")
			local temp = normalize(process.env.TEMP or ".")
			local leftovers = 0
			for _, name in fs.readDir(temp) do
				if string.find(name, "^rbxsim_frames_%d+%.jsonl$") then
					leftovers += 1
				end
			end
			t.eq(leftovers, 0, "temporary frames.jsonl removed")
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)

	t.test("Multi-device input: setInputMode, tapScreen, pressGamepad navigation, and lowercase keys", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local c = sim.clients[1]
			ui(c, [[
				local UIS = game:GetService("UserInputService")
				_G.dev = { a = 0, b = 0, worldTaps = 0, lastType = nil }
				UIS.LastInputTypeChanged:Connect(function(t) _G.dev.lastType = tostring(t) end)
				UIS.TouchTapInWorld:Connect(function() _G.dev.worldTaps += 1 end)
				local a = new("TextButton", { Name = "BtnA", Text = "A", Size = UDim2.fromOffset(100, 40), Position = UDim2.fromOffset(100, 100) })
				local b = new("TextButton", { Name = "BtnB", Text = "B", Size = UDim2.fromOffset(100, 40), Position = UDim2.fromOffset(220, 100) })
				a.Activated:Connect(function() _G.dev.a += 1 end)
				b.Activated:Connect(function() _G.dev.b += 1 end)
			]])
			c:setInputMode("touch")
			t.eq(c:eval("return game:GetService('UserInputService').TouchEnabled"), true)
			t.eq(c:eval("return game:GetService('GuiService').TouchControlsEnabled"), true)
			c:tapScreen(150, 120 + c.guiInset.Y)
			c:tapScreen(10, 10)
			t.eq(c:eval("return _G.dev.a"), 1)
			t.eq(c:eval("return _G.dev.worldTaps"), 1)

			c:setInputMode("gamepad")
			t.eq(c:eval("return game:GetService('UserInputService').GamepadEnabled"), true)
			c:pressGamepad("DPadRight")
			c:pressGamepad("ButtonA")
			c:pressGamepad("DPadRight")
			c:pressGamepad("ButtonA")
			t.eq(c:eval("return _G.dev.a"), 2)
			t.eq(c:eval("return _G.dev.b"), 1)

			c:setInputMode("desktop")
			t.eq(c:eval("return game:GetService('UserInputService').KeyboardEnabled"), true)
			c:keyDown("w")
			t.eq(c:eval("return game:GetService('UserInputService'):IsKeyDown(Enum.KeyCode.W)"), true)
			c:keyUp("w")
			t.eq(c:eval("return game:GetService('UserInputService'):IsKeyDown(Enum.KeyCode.W)"), false)
		end)
	end)

	t.test("Default WASD avatar walking moves Character and follows camera", function()
		local sim, cleanup = boot()
		guard(cleanup, function()
			local c = sim.clients[1]
			local p0 = c.serverPlayer.Character:GetPivot().Position
			c:keyDown("W")
			sim:advance(0.5, 30)
			c:keyUp("W")
			local p1 = c.serverPlayer.Character:GetPivot().Position
			t.ok(p1.Z < p0.Z - 4, "character moved forward: " .. tostring(p1.Z) .. " vs " .. tostring(p0.Z))
			local camPos = Snapshot.capture(sim, "client:1").camera.pos
			t.ok(camPos[3] < 10, "follow camera moved with avatar: z=" .. tostring(camPos[3]))
		end)
	end)

	t.test("Server setViewport, setInputMode, tap, gamepad, and --watch live hot-reload", function()
		local root = tempDir("srvwatch")
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/server/Scene.server.luau"] = SCENE .. "\nworkspace:SetAttribute('Ver', 1)",
			["src/shared/Placeholder.luau"] = "return {}",
		})
		local live = SimWorld.boot(root, { players = 1 })
		local server = Server.start(live, {
			port = 0,
			fps = 30,
			watchPaths = { root .. "/src" },
			watchInterval = 0.1,
			reboot = function()
				return SimWorld.boot(root, { players = 1 })
			end,
		})
		local ok, err = pcall(function()
			local _, st = request("GET", server.url .. "/api/state")
			t.eq(st.watching, true)
			t.eq(st.reloadCount, 0)
			t.eq(st.viewport, { 1280, 720 })
			t.eq(st.inputMode, "desktop")

			request("POST", server.url .. "/api/control", { action = "setViewport", width = 667, height = 375 })
			request("POST", server.url .. "/api/control", { action = "setInputMode", mode = "touch" })
			local _, sn = request("GET", server.url .. "/api/snapshot?view=client:1")
			t.eq(sn.meta.viewport, { 667, 375 })
			local _, st2 = request("GET", server.url .. "/api/state")
			t.eq(st2.inputMode, "touch")

			ui(server.state.sim.clients[1], [[
				_G.n = 0
				local b = new("TextButton", { Name = "TouchBtn", Text = "T", Size = UDim2.fromOffset(100, 40), Position = UDim2.fromOffset(40, 40) })
				b.Activated:Connect(function() _G.n += 1 end)
			]])
			local inset = server.state.sim.clients[1].guiInset.Y
			request("POST", server.url .. "/api/input", { view = "client:1", kind = "tap", x = 80, y = 60 + inset })
			request("POST", server.url .. "/api/input", { view = "client:1", kind = "gamepad", button = "DPadRight" })
			request("POST", server.url .. "/api/input", { view = "client:1", kind = "gamepad", button = "ButtonA" })
			t.eq(server.state.sim.clients[1]:eval("return _G.n"), 2)

			fs.writeFile(root .. "/src/server/Scene.server.luau", SCENE .. "\nworkspace:SetAttribute('Ver', 2)")
			local reloaded = false
			for _ = 1, 25 do
				task.wait(0.1)
				local _, sAfter = request("GET", server.url .. "/api/state")
				if sAfter.reloadCount >= 1 then
					reloaded = true
					break
				end
			end
			t.ok(reloaded, "file edit triggered hot-reload")
			local _, ev = request("POST", server.url .. "/api/eval", { view = "server", code = "workspace:GetAttribute('Ver')" })
			t.eq(ev.result, "2")
			local _, snAfter = request("GET", server.url .. "/api/snapshot?view=client:1")
			t.eq(snAfter.meta.viewport, { 667, 375 }, "viewport preserved after reload")
		end)
		server.stop()
		pcall(function()
			server.state.sim:destroy()
		end)
		pcall(function()
			live:destroy()
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)

	t.test("CLI proto and gate (--analyze --strict-ui --capture-dir) succeed across templates", function()
		for _, tpl in { "basic", "arena", "tycoon" } do
			local root = tempDir("proto_" .. tpl)
			local ok, err = pcall(function()
				local pr = runCli({ "proto", root, "--template", tpl })
				t.eq(pr.code, 0, pr.stdout .. pr.stderr)
				local args = { "gate", root, "--analyze", "--strict-ui", "--seconds", "1.2", "--json" }
				local capDir = root .. "/_preview"
				if tpl == "arena" then
					table.insert(args, "--capture-dir")
					table.insert(args, capDir)
				end
				local gt = runCli(args)
				t.eq(gt.code, 0, tpl .. " gate failed:\n" .. gt.stdout .. gt.stderr)
				local data = serde.decode("json", gt.stdout)
				t.eq(data.ok, true)
				t.eq(data.analyze.ok, true, tpl .. " analyzer: " .. tostring(data.analyze.output))
				t.eq(data.analyze.warnings, 0, tpl .. " analyzer warnings: " .. tostring(data.analyze.output))
				t.eq(data.totalUiIssues, 0, tpl .. " UI issues")
				if tpl == "arena" then
					for _, name in { "desktop_1280x720.png", "mobile_667x375.png", "overview.png" } do
						local p = capDir .. "/" .. name
						t.ok(fs.isFile(p) and #fs.readFile(p) > 1024, "missing/small capture: " .. p)
					end
				end
			end)
			pcall(fs.removeDir, root)
			if not ok then
				error(err, 0)
			end
		end
	end)

	t.test("Templates.scaffold refuses to overwrite non-empty src/ without --force", function()
		local Templates = require("../src/engine/Templates")
		local root = tempDir("tplguard")
		local ok, err = pcall(function()
			writeFiles(root, {
				["src/server/Keep.server.luau"] = "-- keep me",
			})
			local overwrote = pcall(function()
				Templates.scaffold(root, { template = "basic" })
			end)
			t.eq(overwrote, false, "scaffold must refuse non-empty src without --force")
			t.eq(fs.readFile(root .. "/src/server/Keep.server.luau"), "-- keep me")
			local forced = Templates.scaffold(root, { template = "basic", force = true })
			t.eq(forced.template, "basic")
			t.ok(fs.isFile(root .. "/default.project.json"))
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)

	t.test("Touch tapScreen activates 3D ClickDetector when no GUI is hit", function()
		local clickScene = [[
			local p = Instance.new("Part")
			p.Name = "TapBox"
			p.Anchored = true
			p.Size = Vector3.new(10, 10, 4)
			p.Position = Vector3.new(0, 3, 0)
			local cd = Instance.new("ClickDetector")
			cd.MaxActivationDistance = 128
			cd.MouseClick:Connect(function(plr)
				workspace:SetAttribute("TappedBy", plr.Name)
			end)
			cd.Parent = p
			p.Parent = workspace
		]]
		local sim, cleanup = boot({ ["src/server/TapBox.server.luau"] = clickScene })
		guard(cleanup, function()
			local c = sim.clients[1]
			c:setInputMode("touch")
			c:tapScreen(640, 360)
			t.eq(sim:evalServer("return workspace:GetAttribute('TappedBy')"), "Player1")
		end)
	end)

	t.test("Server validates inputMode, exposes reload telemetry, and serves capture action", function()
		local root = tempDir("srvphaseb")
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/server/Scene.server.luau"] = SCENE .. "\nworkspace:SetAttribute('Tag', 1)",
			["src/shared/Placeholder.luau"] = "return {}",
		})
		local live = SimWorld.boot(root, { players = 1 })
		local capturedCount = 0
		local server = Server.start(live, {
			port = 0,
			fps = 30,
			watchPaths = { root .. "/src" },
			watchInterval = 0.1,
			reboot = function()
				return SimWorld.boot(root, { players = 1 })
			end,
			onCapture = function(_, view)
				capturedCount += 1
				return root .. "/_preview/snap_" .. tostring(capturedCount) .. "_" .. tostring(view) .. ".png"
			end,
		})
		local ok, err = pcall(function()
			local badMode = request("POST", server.url .. "/api/control", { action = "setInputMode", mode = "banana" })
			t.eq(badMode.statusCode, 400, "invalid inputMode rejected with 400")
			local capRes, capBody = request("POST", server.url .. "/api/control", { action = "capture" })
			t.eq(capRes.statusCode, 200)
			t.eq(capBody.ok, true)
			t.contains(capBody.path, "snap_1_")

			fs.writeFile(root .. "/src/server/Scene.server.luau", SCENE .. "\nworkspace:SetAttribute('Tag', 2)")
			local stAfter
			for _ = 1, 25 do
				task.wait(0.1)
				local _, st = request("GET", server.url .. "/api/state")
				if st.reloadCount >= 1 then
					stAfter = st
					break
				end
			end
			t.ok(stAfter ~= nil, "hot-reload finished")
			t.eq(type(stAfter.lastReloadMs), "number")
			t.contains(tostring(stAfter.lastChangedPath), "Scene.server.luau")
		end)
		server.stop()
		pcall(function()
			server.state.sim:destroy()
		end)
		pcall(function()
			live:destroy()
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)

	t.test("CLI gate --scenario, --analyze-scope touched, and --no-telemetry work end to end", function()
		local root = tempDir("gatescope")
		local ov = tempDir("gateov")
		local capDir = root .. "/_preview"
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/server/Scene.server.luau"] = SCENE,
			["src/shared/Placeholder.luau"] = "return {}",
			["src/shared/UntouchedBroken.luau"] = "--!strict\nlocal bad: number = 'oops'\nreturn bad\n",
		})
		writeFiles(ov, {
			["client/OverlayClean.client.luau"] = "--!nonstrict\nlocal x = 1\nassert(x == 1)\n",
		})
		local passScen = root .. "/pass.luau"
		local failScen = root .. "/fail.luau"
		fs.writeFile(passScen, "local ctx = ...\nctx.sim:evalServer('workspace:SetAttribute(\"RanScen\", true)')\nreturn true\n")
		fs.writeFile(failScen, "return false\n")
		local ok, err = pcall(function()
			local res = runCli({
				"gate",
				root,
				"--overlay",
				ov,
				"--analyze",
				"--scenario",
				passScen,
				"--capture-dir",
				capDir,
				"--no-telemetry",
				"--seconds",
				"0.2",
				"--json",
			})
			t.eq(res.code, 0, res.stdout .. res.stderr)
			local data = serde.decode("json", res.stdout)
			t.eq(data.ok, true)
			t.eq(data.analyze.scope, "touched")
			t.eq(data.analyze.ok, true)
			t.eq(data.analyze.errorCount, 0)
			t.eq(data.scenario.ok, true)
			t.ok(fs.isFile(capDir .. "/desktop_1280x720.png"))

			local allRes = runCli({
				"gate",
				root,
				"--overlay",
				ov,
				"--analyze",
				"--analyze-scope",
				"all",
				"--seconds",
				"0.2",
				"--json",
			})
			t.eq(allRes.code, 1, "scope=all catches untouched UntouchedBroken error")
			local allData = serde.decode("json", allRes.stdout)
			t.eq(allData.analyze.ok, false)
			t.ok(allData.analyze.errorCount >= 1)

			local failRes = runCli({ "gate", root, "--scenario", failScen, "--seconds", "0.2", "--json" })
			t.eq(failRes.code, 1)
			local failData = serde.decode("json", failRes.stdout)
			t.eq(failData.ok, false)
			t.eq(failData.scenario.ok, false)
		end)
		pcall(fs.removeDir, root)
		pcall(fs.removeDir, ov)
		if not ok then
			error(err, 0)
		end
	end)

	-----------------------------------------------------------------------
	-- Audit T1: renderer z-buffer regressions (Python, no Lune VM needed)
	-----------------------------------------------------------------------
	t.test("renderer z-buffer regressions pass (tests/render_zbuffer.py)", function()
		local python
		for _, exe in { "python", "py", "python3" } do
			local launched, res = pcall(process.exec, exe, { "--version" })
			if launched and res.ok then
				python = exe
				break
			end
		end
		t.ok(python ~= nil, "python not found on PATH")
		local result = process.exec(python, { ROOT .. "/tests/render_zbuffer.py" })
		t.ok(result.ok, "render_zbuffer.py exit " .. tostring(result.code) .. ":\n" .. result.stdout .. result.stderr)
	end)

	-----------------------------------------------------------------------
	-- Audit T2: CLI argument-parsing contract
	-----------------------------------------------------------------------
	t.test("CLI rejects bad arguments with documented exit codes and messages", function()
		local root = tempDir("cliargs")
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/server/Main.server.luau"] = "print('args')",
			["src/shared/Placeholder.luau"] = "return {}",
		})
		local function expect(args: { string }, code: number, text: { string })
			local res = runCli(args)
			local out = res.stdout .. res.stderr
			t.eq(res.code, code, table.concat(args, " ") .. " -> " .. out)
			for _, needle in text do
				t.contains(out, needle)
			end
		end
		local ok, err = pcall(function()
			expect({ "boot", root, "--bogus-flag" }, 2, { "unknown option --bogus-flag" })
			expect({ "gate", root, "--analyze-scope", "bogus" }, 1, { "--analyze-scope must be 'touched' or 'all'" })
			expect({ "boot", root, "--port" }, 2, { "expects a value" })
			expect({ "boot", root, "--audit-resolutions", "12by4" }, 1, { "invalid resolution" })
			expect({ "proto", root .. "/proto_out", "--template", "nope" }, 1, { "basic", "arena", "tycoon" })
			t.ok(not fs.isDir(root .. "/proto_out"), "bad template writes nothing")
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)

	-----------------------------------------------------------------------
	-- Audit T3: gate policy (what reports vs. what fails) and --fail-assets
	-----------------------------------------------------------------------
	t.test("gate reports perf budgets without failing, fails on --strict-ui, and surfaces --fail-assets", function()
		local root = tempDir("gatepolicy")
		local project = [[{
  "name": "GatePolicy",
  "tree": {
    "$className": "DataModel",
    "ServerScriptService": { "$className": "ServerScriptService", "$path": "src/server" },
    "ReplicatedStorage": { "$className": "ReplicatedStorage", "$path": "src/shared" },
    "StarterPlayer": {
      "$className": "StarterPlayer",
      "StarterPlayerScripts": { "$className": "StarterPlayerScripts", "$path": "src/client" }
    }
  }
}]]
		writeFiles(root, {
			["default.project.json"] = project,
			["src/shared/Placeholder.luau"] = "return {}",
			["src/server/Main.server.luau"] = [[
				game:GetService("RunService").Heartbeat:Connect(function()
					local _ = workspace:GetDescendants()
				end)
				pcall(function()
					return game:GetService("AssetService"):CreateMeshPartAsync("rbxassetid://666")
				end)
			]],
			["src/client/Main.client.luau"] = [[
				local pg = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
				local sg = Instance.new("ScreenGui")
				sg.Parent = pg
				local b = Instance.new("TextButton")
				b.Name = "Lost"
				b.Text = "Lost"
				b.Size = UDim2.fromOffset(120, 40)
				b.Position = UDim2.fromOffset(20, 5000)
				b.Parent = sg
			]],
		})
		local ok, err = pcall(function()
			local base = { "gate", root, "--seconds", "0.3", "--max-frame-descendants", "0", "--json" }
			local function withArgs(...: string)
				local out = table.clone(base)
				for _, a in { ... } do
					table.insert(out, a)
				end
				return runCli(out)
			end

			local perf = withArgs("--fail-assets", "rbxassetid://666")
			t.eq(perf.code, 0, "perf budgets and failed assets are reported, not fatal: " .. perf.stdout .. perf.stderr)
			local data = serde.decode("json", perf.stdout)
			t.eq(data.ok, true)
			t.ok(type(data.perfFlags) == "table" and #data.perfFlags >= 1, "tight budget fills perfFlags")
			t.ok(data.assets ~= nil and #data.assets.failed >= 1, "--fail-assets fault surfaces in assets.failed")
			t.ok(data.totalUiIssues >= 1, "off-screen button is audited even without --strict-ui")

			local strict = withArgs("--strict-ui")
			t.eq(strict.code, 1, "--strict-ui fails on the off-screen button")
			t.eq(serde.decode("json", strict.stdout).ok, false)
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)

	-----------------------------------------------------------------------
	-- Audit T4: hot-reload recovers from a syntax error
	-----------------------------------------------------------------------
	t.test("hot-reload keeps the last snapshot on a syntax error and recovers when fixed", function()
		local root = tempDir("srvsyntax")
		local scenePath = root .. "/src/server/Scene.server.luau"
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/server/Scene.server.luau"] = SCENE .. "\nworkspace:SetAttribute('Ver', 1)",
			["src/shared/Placeholder.luau"] = "return {}",
		})
		local live = SimWorld.boot(root, { players = 1 })
		local server = Server.start(live, {
			port = 0,
			fps = 30,
			watchPaths = { root .. "/src" },
			watchInterval = 0.1,
			reboot = function()
				return SimWorld.boot(root, { players = 1 })
			end,
		})
		local function poll(pred: (any) -> boolean): any
			for _ = 1, 40 do
				task.wait(0.1)
				local _, st = request("GET", server.url .. "/api/state")
				if pred(st) then
					return st
				end
			end
			return nil
		end
		local ok, err = pcall(function()
			fs.writeFile(scenePath, "local x = = 1 -- invalid Luau")
			local bad = poll(function(st)
				return st.lastReloadError ~= nil and st.lastReloadError ~= ""
			end)
			t.ok(bad ~= nil, "syntax error surfaces as lastReloadError")
			t.eq(bad.reloadCount, 0, "failed reload does not count")
			local snap = request("GET", server.url .. "/api/snapshot?view=client:1")
			t.eq(snap.statusCode, 200, "last snapshot keeps serving")
			local _, ev = request("POST", server.url .. "/api/eval", { view = "server", code = "workspace:GetAttribute('Ver')" })
			t.eq(ev.result, "1", "old world still live")

			fs.writeFile(scenePath, SCENE .. "\nworkspace:SetAttribute('Ver', 3)")
			local good = poll(function(st)
				return st.reloadCount >= 1 and (st.lastReloadError == nil or st.lastReloadError == "")
			end)
			t.ok(good ~= nil, "fixing the file clears lastReloadError and increments reloadCount")
			local _, ev2 = request("POST", server.url .. "/api/eval", { view = "server", code = "workspace:GetAttribute('Ver')" })
			t.eq(ev2.result, "3")
		end)
		server.stop()
		pcall(function()
			server.state.sim:destroy()
		end)
		pcall(function()
			live:destroy()
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)

	t.test("scenario loader invokes returned functions and strips UTF-8 BOM", function()
		local root = tempDir("scenwrap")
		writeFiles(root, {
			["default.project.json"] = PROJECT,
			["src/shared/Placeholder.luau"] = "return {}",
			["src/server/Scene.server.luau"] = SCENE,
		})
		local failScen = root .. "/fail.luau"
		local passScen = root .. "/pass.luau"
		fs.writeFile(failScen, "\239\187\191return function(ctx)\n  return false\nend\n")
		fs.writeFile(passScen, "\239\187\191return function(ctx)\n  ctx.sim:evalServer(\"workspace:SetAttribute('Ran', true)\")\n  return ctx.sim:evalServer(\"return workspace:GetAttribute('Ran')\") == true\nend\n")
		local ok, err = pcall(function()
			local tFail = runCli({ "test", root, failScen })
			t.eq(tFail.code, 1, "returned function returning false fails test")
			local gFail = runCli({ "gate", root, "--scenario", failScen, "--seconds", "0.1" })
			t.eq(gFail.code, 1, "returned function returning false fails gate")
			local tPass = runCli({ "test", root, passScen })
			t.eq(tPass.code, 0, "BOM + returned function executes and passes test: " .. tPass.stdout .. tPass.stderr)
			local gPass = runCli({ "gate", root, "--scenario", passScen, "--seconds", "0.1" })
			t.eq(gPass.code, 0, "BOM + returned function executes and passes gate: " .. gPass.stdout .. gPass.stderr)
		end)
		pcall(fs.removeDir, root)
		if not ok then
			error(err, 0)
		end
	end)
end
