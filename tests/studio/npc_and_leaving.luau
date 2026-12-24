local wait2=function() task.wait(.35) end
local function npc() local m=Instance.new("Model") m.Name="N" local p=Instance.new("Part") p.Name="HumanoidRootPart" p.Anchored=true p.Position=Vector3.new(30,5,30) p.Parent=m local h2=Instance.new("Humanoid") h2.Parent=m m.PrimaryPart=p m.Parent=workspace h2.Died:Connect(function() L(`Died {h2.Health} {m.Parent}`) end) task.wait(.2) return m,h2 end
local function show(case) wait2() say(case,table.concat(log,"; ")) table.clear(log) end

local m,h=npc() local t=tool("Npc",true,bag) wait2() ask("watch","Npc") ask("flush") table.clear(log)
h:EquipTool(t) out("an NPC equips") h:UnequipTools() out("an NPC unequips") t.Parent=bag out("back from the NPC")
ask("moveTo","Npc") out("moved into an NPC on the client") t.Parent=nil wait2() t.Parent=bag out("back again") m:Destroy()
local function body(case,name,primary) local q=Instance.new("Model") q.Name="B" local p=Instance.new("Part") p.Name=name p.Anchored=true p.Position=Vector3.new(30,5,30) p.Parent=q local k=Instance.new("Humanoid") k.Parent=q if primary then q.PrimaryPart=p end q.Parent=workspace k.Died:Connect(function() L("Died") end) wait2() k.Health=0 show(case) q:Destroy() end
body("one part named Body","Body",false) body("a primary part named Body","Body",true) body("a part named Head","Head",false) body("a part named Torso","Torso",false)
local function thing() local f=Instance.new("StringValue") f.Name="T" f:SetAttribute("K",0) f.Parent=workspace wait2() ask("watchAny","T") return f end
local f=thing() f:SetAttribute("K",1) f.Value="x" f:AddTag("Tg") f:Destroy() wait2() say("changed then destroyed",ask("flush"))
f=thing() f:SetAttribute("K",1) f.Value="x" f.Parent=nil wait2() say("changed then unparented",ask("flush")) f:Destroy()
f=thing() f:SetAttribute("K",1) f.Value="x" f.Parent=game:GetService("ServerStorage") wait2() say("changed then stored",ask("flush")) f:Destroy()
f=thing() f:SetAttribute("K",1) f.Parent=nil f.Parent=workspace wait2() say("changed, out and back",ask("flush")) f:Destroy()
f=thing() local d=Instance.new("StringValue") d.Name="In" d.Parent=f wait2() ask("watchAny","T/In") d.Value="y" f:Destroy() wait2() say("child changed then destroyed",ask("flush"))
t=tool("Dea",false,bag) t.RequiresHandle=false wait2() ask("watch","Dea") hum:EquipTool(t) wait2() table.clear(log) ask("flush")
ask("unequipOn","Deactivated") ask("deactivate","Dea") out("client unequips in its Deactivated")
hum:EquipTool(t) wait2() table.clear(log) ask("flush") t.Enabled=false t:Deactivate() out("deactivated while disabled") ask("deactivate","Dea") out("client deactivates while disabled")
print("PROBE END")
