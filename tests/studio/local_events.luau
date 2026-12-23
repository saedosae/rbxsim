local W=Instance.new("Folder") W.Name="W" W.Parent=workspace
local function mk(name,parent) local f=Instance.new("Folder") f.Name=name f.Parent=parent return f end
local function wait2() task.wait(.35) end
local home,other=mk("Home",W),mk("Other",W)
local function fresh(name) local c=mk(name,home) mk("Fx",c) wait2() return c end
local function show(case) wait2() say(case,`home={ask("tree","W/Home")} other={ask("tree","W/Other")} log={ask("flush")}`) end

local CS=game:GetService("CollectionService")
CS:GetInstanceAddedSignal("Tg"):Connect(function(o) L("tag+"..o.Name) end) CS:GetInstanceRemovedSignal("Tg"):Connect(function(o) L("tag-"..o.Name) end)
local function w(x) x.AncestryChanged:Connect(function(c,q) L(`{x.Name}:anc {c.Name}->{q and q.Name}`) end) x.AttributeChanged:Connect(function(k) L(`{x.Name}.{k}={tostring(x:GetAttribute(k))}`) end) x.ChildAdded:Connect(function(c) L(`{x.Name}+{c.Name}`) end) x.ChildRemoved:Connect(function(c) L(`{x.Name}-{c.Name}`) end) x.DescendantAdded:Connect(function(c) L(`{x.Name} d+{c.Name}`) end) x.DescendantRemoving:Connect(function(c) L(`{x.Name} d-{c.Name}`) end) x.Destroying:Connect(function() L(`{x.Name} destroying`) end) x:GetPropertyChangedSignal("Parent"):Connect(function() L(`{x.Name} prop Parent`) end) x.Changed:Connect(function(k) L(`{x.Name} Changed {k}`) end) return x end
local function flushS(case) say(case,table.concat(log,"; ")) table.clear(log) end
w(home) w(other)
local r=w(mk("r",nil)) local x=w(mk("x",r)) local y=w(mk("y",x)) local z=w(mk("z",r)) r:AddTag("Tg") x:AddTag("Tg") table.clear(log)
r.Parent=home flushS("L parent tree")
r.Parent=other flushS("L move tree")
r.Parent=nil flushS("L unparent tree")
r.Parent=other table.clear(log) r:ClearAllChildren() flushS("L clear")
local x2=w(mk("x2",r)) local y2=w(mk("y2",x2)) table.clear(log) r:Destroy() flushS("L destroy")
local at=w(mk("at",home)) table.clear(log) at:SetAttribute("V",1) at:SetAttribute("V",1) at:SetAttribute("V",nil) at:SetAttribute("V",nil) at.Name="at" at.Name="at2" flushS("L attributes")
local seq={} w(at) table.clear(log)
local par=mk("par",home) table.clear(log) par.ChildAdded:Connect(function(c) L("first "..c.Name) c.Parent=other end) par.ChildAdded:Connect(function(c) L("second "..c.Name.." in "..tostring(c.Parent)) end) mk("mv",par) flushS("L moved in listener")
ask("respawnwatch") task.wait(.2) ask("flush")
local ch=me.Character
local conn=me.CharacterAdded:Connect(function(c) L(`server CharacterAdded kids={#c:GetChildren()} parent={c.Parent}`) end)
task.spawn(function() me:LoadCharacter() L("load returned") end) task.wait(2.5) flushS("server respawn") task.wait(.5) say("client respawn",ask("flush"))
local m=Instance.new("Model") m.Name="NewChar" local hrp=Instance.new("Part") hrp.Name="HumanoidRootPart" hrp.Anchored=true hrp.Parent=m m.PrimaryPart=hrp Instance.new("Humanoid",m) me.Character=m m.Parent=workspace wait2() say("custom character, set then parented",ask("flush")) table.clear(log)
local m2=m:Clone() m2.Name="NewChar2" m2.Parent=workspace me.Character=m2 wait2() say("custom character, parented then set",ask("flush"))
me.Character=nil wait2() say("character nil",ask("flush"))
local sc=Instance.new("ScreenGui") sc.Name="SG" local fr=Instance.new("Frame",sc) fr.Name="Fr" ask("gui") sc.Parent=me.PlayerGui wait2() say("gui from server",ask("flush"))
ask("many") for i=1,3 do local q=mk("many"..i,other) mk("in",q) end wait2() say("three trees",ask("flush"))
local big=mk("big",nil) for i=1,3000 do mk("n"..i,big) end big.Parent=other task.wait(1.5) say("large tree",ask("flush"))
print("PROBE END")
