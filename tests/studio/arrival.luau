local CS=game:GetService("CollectionService")
local wait2=function() task.wait(.35) end
local function mk(name,parent) local f=Instance.new("Folder") f.Name=name f.Parent=parent return f end
local function show(case) wait2() say(case,table.concat(log,"; ")) table.clear(log) end
local function showC(case) wait2() say(case,`{ask("flush")} | home={ask("tree","W/Home")} other={ask("tree","W/Other")}`) end
local W=mk("W",workspace) local home,other=mk("Home",W),mk("Other",W)
local p=mk("p",home) local c
task.spawn(function() local x=p.ChildAdded:Wait() L("woke") x.Parent=other L("in "..tostring(x.Parent)) end) c=mk("c",p) L("finally "..tostring(c.Parent)) show("ChildAdded Wait then move")
p=mk("p",home) task.spawn(function() local x=p:WaitForChild("c") L("woke") x.Parent=other L("in "..tostring(x.Parent)) end) p.ChildAdded:Connect(function() L("listener") end) c=mk("c",p) L("finally "..tostring(c.Parent)) show("WaitForChild then move")
p=mk("p",home) task.spawn(function() local x=p:WaitForChild("c") L("woke") end) c=mk("zz",p) L("before rename") c.Name="c" L("after rename") show("WaitForChild and a rename")
p=mk("p",home) p.ChildAdded:Once(function(x) p:Destroy() L(`p {p.Parent} c {x.Parent}`) end) c=mk("c",p) L(`finally p {p.Parent} c {c.Parent}`) print(pcall(function() c.Parent=other end)) L(`later c {c.Parent}`) show("destroy the parent in ChildAdded")
p=mk("p",home) p.ChildAdded:Once(function(x) p:ClearAllChildren() L(`c {x.Parent}`) end) c=mk("c",p) L(`finally c {c.Parent}`) show("clear the parent in ChildAdded")
c=mk("c",home) c.Destroying:Once(function() L("d "..tostring(c.Parent)) local ok,e=pcall(function() c.Parent=other end) L(`{ok} {c.Parent}`) end) c:Destroy() L(`finally {c.Parent}`) show("set Parent in Destroying")
c=mk("c",home) mk("k",c) c.Destroying:Once(function() c.k.Parent=other end) c:Destroy() L(`k in {other:FindFirstChild("k")}`) other:ClearAllChildren() show("save the child in Destroying")
CS:GetInstanceAddedSignal("Q"):Connect(function(o) L(`tag+ {o.Name} in {o.Parent} live {o:IsDescendantOf(game)}`) end) CS:GetInstanceRemovedSignal("Q"):Connect(function(o) L(`tag- {o.Name} in {o.Parent} live {o:IsDescendantOf(game)}`) end)
c=mk("c",nil) c:AddTag("Q") c.Parent=home c.Parent=nil c.Parent=home c:Destroy() show("tag signals")
c=mk("c",nil) c:AddTag("Q") c.Parent=home CS:GetInstanceRemovedSignal("Q"):Once(function(o) o.Parent=other L("tried "..tostring(o.Parent)) end) c.Parent=nil L(`finally {c.Parent}`) c:Destroy() show("move in the removed signal")
local iv=Instance.new("IntValue") iv.Parent=home iv.Changed:Connect(function(v) L(`a{v}={iv.Value}`) end) iv.Changed:Connect(function(v) L(`b{v}={iv.Value}`) if v<3 then iv.Value+=1 end end) iv.Value=1 show("write in Changed")
local r=mk("r",nil) local y=mk("y",r) mk("z",r) r.Parent=home
home.DescendantRemoving:Connect(function(o) L("d-"..o.Name) if o==r then y:Destroy() L("y gone") end end) other.DescendantAdded:Connect(function(o) L("d+"..o.Name) if o==r then mk("n",r) L("n made") end end) r.Parent=other show("change the tree in Descendant events") other:ClearAllChildren() home:ClearAllChildren() table.clear(log) wait2() ask("flush")
local function pair(name) local m=mk(name,nil) mk("k1",m) mk("k2",m.k1) return m end
ask("onadd","destroy") local m=pair("a1") m.Parent=home showC("client destroys on arrival") m.Parent=other showC("  then the server moves it") m:SetAttribute("V",1) mk("late",m) showC("  then it changes")
ask("onadd","nil") m=pair("a2") m.Parent=home showC("client unparents on arrival") m:SetAttribute("V",1) mk("late",m) showC("  then it changes") m.Parent=other showC("  then the server moves it")
ask("onadd","other") m=pair("a3") m.Parent=home showC("client moves on arrival") m:SetAttribute("V",1) mk("late",m) showC("  then it changes")
ask("onadd","defer") m=pair("a4") m.Parent=home showC("client destroys deferred") m.Parent=other showC("  then the server moves it")
ask("waitfor","a5","destroy") m=pair("a5") m.Parent=home showC("client waits and destroys")
ask("onadd","none") m=pair("a6") m.Parent=home m.Parent=other showC("new and moved") ask("onadd","destroy") m=pair("a7") m.Parent=home m.Parent=other showC("new and moved, client destroys on arrival")
ask("onadd","none") home:ClearAllChildren() other:ClearAllChildren() wait2() ask("flush")
ask("watchGear") local SP=game:GetService("StarterPack") local st=Instance.new("Tool") st.Name="Start" st.RequiresHandle=false st.Parent=SP
local own=Instance.new("Tool") own.Name="Own" own.RequiresHandle=false own.Parent=me.Backpack local gear=Instance.new("Tool") gear.Name="Gear" gear.RequiresHandle=false gear.Parent=me.StarterGear wait2() ask("flush") table.clear(log)
local function bagText() local b=me:FindFirstChild("Backpack") if not b then return "none" end local n={} for _,x in b:GetChildren() do table.insert(n,x.Name) end return "{"..table.concat(n,",").."}" end
me.ChildAdded:Connect(function(x) L(`me+{x.Name} {bagText()}`) end) me.ChildRemoved:Connect(function(x) L(`me-{x.Name}`) end) me.CharacterAdded:Connect(function(x) L(`CharacterAdded bag={bagText()} parent={x.Parent} me.Character={me.Character==x}`) end) me.CharacterRemoving:Connect(function(x) L(`CharacterRemoving parent={x.Parent} bag={bagText()} me.Character={me.Character==x}`) end) me:GetPropertyChangedSignal("Character"):Connect(function() L(`Character changed {me.Character}`) end)
workspace.ChildAdded:Connect(function(x) if x:IsA("Model") then L(`ws+ kids={#x:GetChildren()} bag={bagText()}`) end end) workspace.ChildRemoved:Connect(function(x) if x:IsA("Model") then L("ws-") end end)
me:LoadCharacter() L("returned bag="..bagText()) task.wait(1.5) show("server respawn with tools") say("client respawn with tools",ask("flush"))
hum=me.Character:FindFirstChildOfClass("Humanoid") hum:EquipTool(me.Backpack:FindFirstChildOfClass("Tool")) wait2() table.clear(log) ask("flush") me:LoadCharacter() task.wait(1.5) show("respawn with a tool in hand") say("client respawn with a tool in hand",ask("flush"))
me.Character=nil L("bag="..bagText()) wait2() show("server Character nil")
print("PROBE END")
