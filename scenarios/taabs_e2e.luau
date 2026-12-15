local ctx = ...
local sim = ctx.sim
local client = assert(sim:getClient(1))
sim:advance(3, 10)
sim:assertNoErrors()
local map = assert(sim:getServer().workspace:FindFirstChild("Map"))
assert(map:FindFirstChildWhichIsA("BasePart", true), "Empty arena")
assert(client.workspace.Map:FindFirstChildWhichIsA("BasePart", true), "Arena did not replicate")
local gui = client.playerGui
assert(gui:FindFirstChild("TitleSplash", true), "Missing intro")
assert(client:clickGui("ClickToPlay.Face"), "Play click missed")
sim:advance(4, 10)
sim:assertNoErrors()
assert(not gui.Intro.TitleSplash.Visible, "Title did not close")
assert(gui.Guide.Enabled and gui.Guide:FindFirstChild("BeginButton", true), "Welcome menu missing")
assert(gui:FindFirstChild("SettingsGear"), "Settings HUD missing")
local requests = sim:getAssetLog()
assert(#requests > 0 and #requests == sim:getProfile().assetCalls)
for _, request in requests do assert(request.ok, request.error) end
print("TAABS arena and menu ready", #requests, "asset requests")
