local fs = require("@lune/fs")
local process = require("@lune/process")

local ctx = ...
local sim = ctx.sim
local client = assert(sim:getClient(1), "Missing client 1")

-- RBXSIM_OUT_DIR redirects captures (stress runs) so the game repo stays clean.
local outDir = process.env.RBXSIM_OUT_DIR
if not outDir or outDir == "" then
	outDir = ctx.projectPath .. "/_preview/devices"
end
if not fs.isDir(outDir) then
	fs.writeDir(outDir) -- creates missing parents
end

local function stepSec(sec: number)
	sim:advance(sec, 30)
end

local function capture(name: string)
	local path = outDir .. "/" .. name
	local res = ctx.capture(sim, path, { view = "client:1" })
	assert(type(res) ~= "table" or res.ok ~= false, "Capture failed for " .. name .. ": " .. tostring(res and res.stderr))
end

local function countRemotes(pattern: string): number
	local n = 0
	for _, entry in sim:getRemoteLog() do
		if tostring(entry.name or entry.remote or ""):find(pattern, 1, true) then
			n += 1
		end
	end
	return n
end

-- Layout health of the current screen on a device preset (restored afterwards). Errors,
-- degenerate sizes and controls under a notch or thumb zone fail; other warnings are counted.
-- Decorative art bleeding past a safe inset is allowed.
local function auditLayout(preset: string)
	local bad, counts, summary = {}, {}, {}
	for _, issue in sim:auditDevice(1, preset) do
		counts[issue.kind] = (counts[issue.kind] or 0) + 1
		local message = tostring(issue.message or issue.detail)
		if issue.severity == "error" or issue.kind == "degenerate_size" or issue.kind == "thumbstick_overlap"
			or (issue.kind == "notch_unsafe" and string.sub(message, 1, 7) == "control") then
			table.insert(bad, string.format("[%s] %s: %s", issue.kind, issue.path, message))
		end
	end
	for kind, count in counts do
		table.insert(summary, kind .. "=" .. count)
	end
	table.sort(summary)
	print("audit " .. preset .. ": " .. (if #summary > 0 then table.concat(summary, " ") else "clean"))
	assert(#bad == 0, "auditDevice " .. preset .. " failed:\n" .. table.concat(bad, "\n"))
end

-- Boot server + client
stepSec(2.5)
sim:assertNoErrors()

-- ── 1. Xbox 720p on Title: controller profile, Gamepad2 isolation, unplug/reconnect cover ──
client:setDevicePreset("xbox_720")
stepSec(0.3)

assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local ir = require(lp.PlayerScripts.Client.InputRouter)
	local du = require(lp.PlayerScripts.Client.UI.DeviceUI)
	assert(ir.getDevice() == "Gamepad", "Expected Gamepad, got " .. tostring(ir.getDevice()))
	assert(du.layoutProfile() == "TV", "Expected TV profile, got " .. tostring(du.layoutProfile()))
	assert(du.isPlayStation() == false, "Xbox must not report PlayStation")
	assert(du.buttonLabel("ButtonA", false) == "A", "Expected Xbox A, got " .. tostring(du.buttonLabel("ButtonA", false)))
	assert(du.buttonLabel("ButtonB", true) == "B", "Expected Xbox B")
	return true
]]), "Xbox profile check failed")

-- Gamepad2 must not affect Player 1's Intro
client:connectGamepad(2)
client:pressGamepad("ButtonA", nil, 2)
stepSec(0.2)
assert(client:eval([[
	local pg = game:GetService("Players").LocalPlayer.PlayerGui
	local splash = pg:FindFirstChild("TitleSplash", true)
	assert(splash and splash.Visible, "Gamepad2 closed Player 1 TitleSplash!")
	return true
]]), "Gamepad2 leaked into Player 1")
client:disconnectGamepad(2)
stepSec(0.1)

-- Console unplug -> reconnect cover appears -> reconnect clears it
client:disconnectGamepad(1)
stepSec(0.2)
assert(client:eval([[
	local pg = game:GetService("Players").LocalPlayer.PlayerGui
	local rc = pg:FindFirstChild("DeviceReconnect")
	assert(rc and rc.Enabled, "DeviceReconnect cover should show when primary console pad disconnects")
	return true
]]), "DeviceReconnect failed on unplug")
client:connectGamepad(1)
stepSec(0.2)
assert(client:eval([[
	local pg = game:GetService("Players").LocalPlayer.PlayerGui
	local rc = pg:FindFirstChild("DeviceReconnect")
	assert(rc and not rc.Enabled, "DeviceReconnect cover should hide on reconnect")
	return true
]]), "DeviceReconnect failed to clear on reconnect")

-- ── 2. PS5 DualSense 1080p & Generic fallback checks ──
client:setDevicePreset("ps5_1080")
stepSec(0.3)

assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local uis = game:GetService("UserInputService")
	local du = require(lp.PlayerScripts.Client.UI.DeviceUI)
	assert(du.isPlayStation() == true, "PS5 should report isPlayStation() == true")
	assert(du.buttonLabel("ButtonA", false) == "Cross", "PS5 A -> Cross, got " .. tostring(du.buttonLabel("ButtonA", false)))
	assert(du.buttonLabel("ButtonB", false) == "Circle", "PS5 B -> Circle")
	assert(du.buttonLabel("ButtonX", false) == "Square", "PS5 X -> Square")
	assert(du.buttonLabel("ButtonY", false) == "Triangle", "PS5 Y -> Triangle")
	assert(du.buttonLabel("ButtonR2", false) == "R2", "PS5 R2 -> R2")
	assert(du.buttonLabel("ButtonL1", false) == "L1", "PS5 L1 -> L1")
	local img = uis:GetImageForKeyCode(Enum.KeyCode.ButtonA)
	assert(type(img) == "string" and img ~= "", "Expected a glyph image for DualSense, got " .. tostring(img))
	return true
]]), "PS5 DualSense compliance check failed")

-- Generic controller fallback (no engine glyph image)
client:setControllerProfile("generic")
stepSec(0.2)
assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local uis = game:GetService("UserInputService")
	local du = require(lp.PlayerScripts.Client.UI.DeviceUI)
	assert(uis:GetImageForKeyCode(Enum.KeyCode.ButtonA) == "", "Generic should return empty image")
	local lbl = du.buttonLabel("ButtonA", true)
	assert(lbl ~= "" and not lbl:find("^Button"), "Generic fallback must not expose raw Button* name: " .. tostring(lbl))
	return true
]]), "Generic fallback check failed")

-- ── 3. Dismiss Intro -> Menu (Xbox 720p capture) -> CodesModal -> Roguelike (PS5 1080p capture) ──
-- Mark veteran skip before closing Intro so Menu opens cleanly for full Sandbox/Menu/Gauntlet tour
client:fireRemote("HintDone", "g_skip")
stepSec(0.5)

client:setDevicePreset("xbox_720")
stepSec(0.2)
client:pressGamepad("ButtonA")
stepSec(4.0)

assert(client:eval([[
	local pg = game:GetService("Players").LocalPlayer.PlayerGui
	local menu = pg:FindFirstChild("Menu", true)
	assert(menu and (not menu:IsA("LayerCollector") or menu.Enabled) and (not menu:IsA("GuiObject") or menu.Visible), "Menu did not open after Title dismiss")
	return true
]]), "Menu failed to open")
capture("menu_xbox_720.png")
auditLayout("xbox_720")

-- Test CodesModal typing Backspace bug fix + keyboard avoidance on touch
assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local cm = require(lp.PlayerScripts.Client.UI.CodesModal)
	local st = cm.open()
	assert(st and st.box, "CodesModal failed to open")
	return true
]]), "CodesModal open failed")
stepSec(0.2)
client:pressGamepad("ButtonB")
stepSec(0.2)
assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local cm = require(lp.PlayerScripts.Client.UI.CodesModal)
	assert(cm.current == nil, "ButtonB should close CodesModal")
	return true
]]), "CodesModal ButtonB close failed")

-- Switch to PS5 1080p & open Roguelike / Gauntlet hub preview
client:setDevicePreset("ps5_1080")
stepSec(0.2)
assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local rl = require(lp.PlayerScripts.Client.UI.Roguelike)
	local snapshot = {
		act = 1, col = 1, phase = "map", heat = 1, hearts = 3, maxHearts = 3, yen = 200, battleBudget = 500,
		fighters = { { id = "LeafGenin", cost = 50 } }, relics = { "shinobi_headband" }, synergies = {},
	}
	local meta = { runs = 2, bestHeat = 1, dojo = {}, currency = 100 }
	rl.preview("hub", snapshot, meta, nil)
	return true
]]), "Roguelike hub preview failed")
stepSec(0.3)
assert(client:eval([[
	local gs = game:GetService("GuiService")
	local pg = game:GetService("Players").LocalPlayer.PlayerGui
	local rlGui = pg:FindFirstChild("Roguelike")
	assert(rlGui and rlGui.Enabled, "Roguelike ScreenGui should be Enabled")
	assert(gs.SelectedObject ~= nil and gs.SelectedObject:IsDescendantOf(rlGui), "Roguelike should auto-focus a control on Gamepad")
	return true
]]), "Roguelike Gamepad focus check failed")
capture("gauntlet_ps5_1080.png")
auditLayout("ps5_1080")

-- Close Roguelike back to Menu via ButtonB
client:pressGamepad("ButtonB")
stepSec(0.3)
assert(client:eval([[
	local pg = game:GetService("Players").LocalPlayer.PlayerGui
	local rlGui = pg:FindFirstChild("Roguelike")
	assert(not rlGui or not rlGui.Enabled, "ButtonB on Roguelike hub should close it")
	return true
]]), "Roguelike ButtonB close failed")

-- ── 4. Enter Sandbox on PS5 1080p: D-pad pick, Thumbstick2 aim, RT place + Hold-RT brush + R3 Undo + Haptics ──
client:pressGamepad("ButtonA")
stepSec(2.5)
assert(client:eval([[
	local pg = game:GetService("Players").LocalPlayer.PlayerGui
	local shelf = pg:FindFirstChild("Shelf")
	local hud = pg:FindFirstChild("Hud")
	assert(shelf and shelf.Enabled, "Shelf should be visible in Sandbox")
	assert(hud and hud.Enabled, "Hud should be visible in Sandbox")
	return true
]]), "Sandbox Shelf/Hud did not open")

-- Pick a fighter on shelf with D-pad
client:pressGamepad("DPadRight")
stepSec(0.2)

-- Verify Walk Mode default, then switch to Fly Mode so Thumbstick1/Thumbstick2 drive FreeCam & Brush-Place
assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local fc = require(lp.PlayerScripts.Client.FreeCam)
	local Settings = require(lp.PlayerScripts.Client.Settings)
	assert(fc.walking == true, "TAABS should start in Walk mode by default")
	Settings.set("walk", false)
	return true
]]), "Failed switching Sandbox to Fly mode")
stepSec(0.15)

-- Test LookCurve right-stick aim nudge slightly further onto Red floor
client:setGamepadStick("R", -0.25, -0.15)
stepSec(0.25)
client:setGamepadStick("R", 0, 0)
stepSec(0.15)

local beforePlace = countRemotes("PlaceUnit")
-- Press RT to place a unit
client:pressGamepad("ButtonR2")
stepSec(0.3)
local afterPlace = countRemotes("PlaceUnit")
assert(afterPlace > beforePlace, "Expected PlaceUnit from gamepad ButtonR2")

-- Hold RT + fly along open Red floor to trigger Console Brush-Place
client:setGamepadTrigger("R2", 1.0)
stepSec(0.35)
client:setGamepadStick("L", -0.6, 0.4)
stepSec(0.75)
client:setGamepadStick("L", 0, 0)
client:setGamepadTrigger("R2", 0)
stepSec(0.2)
local afterBrush = countRemotes("PlaceUnit")
assert(afterBrush > afterPlace, string.format("Expected hold-RT brush-place to fire additional PlaceUnit calls (afterPlace=%d, afterBrush=%d)", afterPlace, afterBrush))

-- Verify HapticService recorded rumble events
local haptics = sim:getHapticLog()
assert(#haptics > 0, "Expected HapticService log entries on console actions")

-- Undo via ButtonR3
local beforeUndo = countRemotes("RemoveUnit")
client:pressGamepad("ButtonR3")
stepSec(0.2)
assert(countRemotes("RemoveUnit") > beforeUndo, "Expected RemoveUnit from ButtonR3 undo")

-- Capture PS5 1080p placement + reticle
capture("sandbox_ps5_1080.png")
auditLayout("ps5_1080")

-- ── 5. Mobile Phone Notch (844x390), Phone SE (667x375), Tablet (1024x768) ──
client:setDevicePreset("phone_notch")
stepSec(0.3)
assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local pg = lp.PlayerGui
	local du = require(lp.PlayerScripts.Client.UI.DeviceUI)
	assert(du.layoutProfile() == "Compact", "phone_notch must use Compact profile")
	local safe = pg:FindFirstChild("DeviceSafe") and pg.DeviceSafe:FindFirstChild("Safe")
	assert(safe and safe.AbsoluteSize.X < 844, "DeviceSafe.Safe should shrink inside notch insets, got " .. tostring(safe and safe.AbsoluteSize.X))
	local tg = pg:FindFirstChild("TouchGui")
	assert(tg and tg.Enabled, "TouchGui should be enabled on Sandbox field")
	return true
]]), "phone_notch layout check failed")

-- Dismiss open Sandbox Guide card via its touch "no more tips" button so the center arena is clear
assert(client:clickText("no more tips"), "Could not tap 'no more tips' on Guide card")
stepSec(0.25)
stepSec(0.25)

-- Test persistent Touch gestures: drag (no place), pinch (no place), tap (places!), MORE -> BRUSH drag -> UNDO
local beforeTouchDrag = countRemotes("PlaceUnit")
client:touchDrag(600, 150, 570, 145, 0.25, 6)
stepSec(0.15)
assert(countRemotes("PlaceUnit") == beforeTouchDrag, "touchDrag should turn camera, not place")

client:touchPinch(450, 160, 80, 180, 0.25, 6)
stepSec(0.15)
assert(countRemotes("PlaceUnit") == beforeTouchDrag, "touchPinch should zoom camera, not place")

-- Tap open floor to place
client:tapScreen(360, 185)
stepSec(0.25)
assert(countRemotes("PlaceUnit") > beforeTouchDrag, "tapScreen should place a unit cleanly (persistent InputObject)")
capture("sandbox_phone_notch_844x390.png")
auditLayout("phone_notch")

-- Open MORE tray and test UNDO + BRUSH buttons on phone
assert(client:clickGui("Hud.Design.MORE.Face"), "Could not click MORE button on Compact HUD")
stepSec(0.2)
assert(client:eval([[
	local pg = game:GetService("Players").LocalPlayer.PlayerGui
	local hud = pg:FindFirstChild("Hud")
	assert(hud:FindFirstChild("UNDO", true), "Missing UNDO button in Compact MORE tray")
	assert(hud:FindFirstChild("BRUSH", true), "Missing BRUSH button in Compact MORE tray")
	return true
]]), "Compact MORE tray missing UNDO/BRUSH")

local beforeTouchUndo = countRemotes("RemoveUnit")
assert(client:clickGui("Hud.Design.More.UNDO.Face"), "Could not click UNDO")
stepSec(0.2)
assert(countRemotes("RemoveUnit") > beforeTouchUndo, "Mobile UNDO button failed to remove last placed unit")

assert(client:clickGui("Hud.Design.More.BRUSH.Face"), "Could not click BRUSH")
stepSec(0.15)
-- Close MORE tray and brush-drag across red half
assert(client:clickGui("Hud.Design.MORE.Face"), "Could not close MORE tray")
stepSec(0.15)
local beforeTouchBrush = countRemotes("PlaceUnit")
client:touchDrag(360, 175, 480, 205, 0.3, 8)
stepSec(0.2)
assert(countRemotes("PlaceUnit") > beforeTouchBrush, "Mobile touch BRUSH drag did not place units")

-- Phone SE (667x375)
client:setDevicePreset("phone_se")
stepSec(0.3)
assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local du = require(lp.PlayerScripts.Client.UI.DeviceUI)
	assert(du.layoutProfile() == "Compact", "phone_se must use Compact profile")
	return true
]]))
capture("sandbox_phone_se_667x375.png")
auditLayout("phone_se")

-- Tablet (1024x768)
client:setDevicePreset("tablet")
stepSec(0.3)
capture("sandbox_tablet_1024x768.png")
auditLayout("tablet")

-- Verify Menu TouchGui hiding when Roguelike opens on Touch
assert(client:eval([[
	local lp = game:GetService("Players").LocalPlayer
	local rl = require(lp.PlayerScripts.Client.UI.Roguelike)
	rl.preview("hub", { act = 1, col = 1, phase = "map", heat = 1, hearts = 3, maxHearts = 3, yen = 200, battleBudget = 500, fighters = {}, relics = {}, synergies = {} }, { runs = 1, bestHeat = 1, dojo = {}, currency = 0 }, nil)
	return true
]]))
stepSec(0.2)
assert(client:eval([[
	local pg = game:GetService("Players").LocalPlayer.PlayerGui
	local tg = pg:FindFirstChild("TouchGui")
	assert(tg and not tg.Enabled, "TouchGui should hide while Roguelike screen is open on Touch")
	return true
]]), "TouchGui stayed visible over Roguelike")

sim:assertNoErrors()
print("PASS TAABS multi-device E2E (Xbox 720p, PS5 1080p, Generic, Phone Notch, Phone SE, Tablet)")
