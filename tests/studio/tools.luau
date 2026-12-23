say("rig",hum.RigType.Name)
a.Grip=CFrame.new(0,0,1)
case("equip A",function() hum:EquipTool(a) end) say("grip A",gripInfo(char))
case("equip A again",function() hum:EquipTool(a) end)
case("equip B over A",function() hum:EquipTool(b) end) say("where",path(a.Parent).." "..path(b.Parent))
case("activate on server",function() b:Activate() end)
case("unequip",function() hum:UnequipTools() end) say("grip after",gripInfo(char))
case("unequip nothing",function() hum:UnequipTools() end)
case("parent A to char",function() a.Parent=char end) say("grip A",gripInfo(char))
case("parent B to char too",function() b.Parent=char end) say("where",path(a.Parent).." "..path(b.Parent).." "..gripInfo(char))
case("parent A to bag",function() a.Parent=bag end) say("grip",gripInfo(char))
case("unequip rest",function() hum:UnequipTools() end)
case("equip NoHandle",function() hum:EquipTool(nh) end) say("where",path(nh.Parent).." "..gripInfo(char))
case("equip Free",function() hum:EquipTool(free) end) say("where",path(free.Parent).." "..path(nh.Parent).." "..gripInfo(char))
case("unequip Free",function() hum:UnequipTools() end)
say("client equip A",ask("equip","A")) out("client equip A") say("where",path(a.Parent).." "..gripInfo(char))
say("client activate",ask("activate","A")) out("client activate A")
say("client unequip",ask("unequip")) out("client unequip") say("where",path(a.Parent))
local w=tool("Ground",true,workspace) task.wait(.3) table.clear(log) ask("flush")
case("equip from workspace",function() hum:EquipTool(w) end) say("where",path(w.Parent))
local nl=tool("Loose",true,nil)
case("equip from nil",function() hum:EquipTool(nl) end) say("where",path(w.Parent).." "..path(nl.Parent))
case("destroy equipped",function() nl:Destroy() end) say("grip",gripInfo(char))
case("equip nil arg",function() hum:EquipTool(nil) end)
case("equip a part",function() hum:EquipTool(workspace.Floor) end) say("floor",path(workspace.Floor.Parent))
local npc
local ok,e=pcall(function() npc=Players:CreateHumanoidModelFromDescription(Instance.new("HumanoidDescription"),Enum.HumanoidRigType.R6) end)
if not ok then
	npc=Instance.new("Model") for _,q in {"HumanoidRootPart","Torso","Head","Right Arm"} do local p=Instance.new("Part") p.Name=q p.Size=Vector3.new(1,2,1) p.Position=Vector3.new(20,5,0) p.Anchored=true p.Parent=npc end
	Instance.new("Humanoid",npc)
end
npc.Name="Npc" npc:PivotTo(CFrame.new(20,5,0)) npc.Parent=workspace
say("npc",tostring(ok))
local nt=tool("NpcTool",true,workspace) table.clear(log)
case("npc equip",function() npc.Humanoid:EquipTool(nt) end) say("grip npc",gripInfo(npc))
case("npc unequip",function() npc.Humanoid:UnequipTools() end) say("where",path(nt.Parent))
case("npc parent",function() nt.Parent=npc end) say("grip npc",gripInfo(npc))

local W=Instance.new("Folder") W.Name="W" W.Parent=workspace
local function mk(name,parent) local f=Instance.new("Folder") f.Name=name f.Parent=parent return f end
local function wait2() task.wait(.35) end
local home,other=mk("Home",W),mk("Other",W)
local function fresh(name) local c=mk(name,home) mk("Fx",c) wait2() return c end
local function show(case) wait2() say(case,`home={ask("tree","W/Home")} other={ask("tree","W/Other")} log={ask("flush")}`) end
local c1=fresh("c1") ask("destroy","W/Home/c1/Fx") c1.Parent=other show("child destroyed, parent moved")
local c2=fresh("c2") ask("destroy","W/Home/c2/Fx") local new=mk("New",nil) c2.Parent=new new.Parent=other show("child destroyed, parent moved into new object")
local c3=fresh("c3") ask("destroy","W/Home/c3") c3.Parent=other show("destroyed, moved")
local c4=fresh("c4") ask("destroy","W/Home/c4") c4:SetAttribute("V",1) mk("Late",c4) show("destroyed, attribute and new child")
c4.Parent=other show("then moved")
local c5=fresh("c5") ask("destroy","W/Home/c5") c5.Parent=SS wait2() c5.Parent=other show("destroyed, to storage and later back")
local c6=fresh("c6") ask("unparent","W/Home/c6") c6.Parent=other show("unparented, moved")
local c7=fresh("c7") ask("mark","W/Home/c7") c7.Parent=SS c7.Parent=other show("storage and back in one step")
local c8=fresh("c8") ask("mark","W/Home/c8") c8.Parent=SS wait2() c8.Parent=other show("storage and back later")
local c9=fresh("c9") ask("mark","W/Home/c9") c9.Parent=nil c9.Parent=other show("nil and back in one step")
local d1=fresh("d1") ask("destroy","W/Home/d1/Fx") d1.Fx.Parent=other
show("child destroyed, child moved")
ask("listen","W/Other")
local e1=mk("e1",nil) e1.Parent=other e1:SetAttribute("V",1) mk("Kid",e1) show("new object, value and child after Parent")
local e2=fresh("e2") local box=mk("Box",nil) box.Parent=other e2.Parent=box mk("In",e2) show("new box, existing moved in, new child")
local e3=fresh("e3") ask("attr","W/Home/e3") e3:SetAttribute("V",1) e3.Parent=other e3:SetAttribute("V",2) show("value, move, value")
local e4=fresh("e4") ask("attr","W/Home/e4") local nb=mk("Nb",nil) e4.Parent=nb e4:SetAttribute("V",3) nb.Parent=other show("into unparented new box, value, then box shown")
local e5=mk("e5",other) e5:Destroy() show("new and destroyed at once")

hum.Health=100 hum:EquipTool(b) wait2() table.clear(log) ask("flush")
hum.Health=0 task.wait(1) say("after death",`{path(b.Parent)} grip={gripInfo(char)}`) out("death")
local t0=os.clock() while me.Character==char and os.clock()-t0<12 do task.wait(.1) end task.wait(1)
local names={} for _,t in me:FindFirstChild("Backpack") and me.Backpack:GetChildren() or {} do table.insert(names,t.Name) end
say("respawned",`new character={me.Character~=char} same backpack={me:FindFirstChild("Backpack")==bag} tools={table.concat(names,",")} b in {path(b.Parent)}`)
print("PROBE END")
