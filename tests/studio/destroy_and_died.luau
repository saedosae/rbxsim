local wait2=function() task.wait(.35) end
local function npc() local m=Instance.new("Model") m.Name="N" local p=Instance.new("Part") p.Name="HumanoidRootPart" p.Anchored=true p.Position=Vector3.new(30,5,30) p.Parent=m local h2=Instance.new("Humanoid") h2.Parent=m m.PrimaryPart=p m.Parent=workspace h2.Died:Connect(function() L(`Died {h2.Health} {m.Parent}`) end) task.wait(.2) return m,h2 end
local function show(case) wait2() say(case,table.concat(log,"; ")) table.clear(log) end

local function folder() local f=Instance.new("Folder") f.Name="F" for _,n in {"P","Q"} do local p=Instance.new("Part") p.Name=n p.Anchored=true p.Position=Vector3.new(60,5,60) p.Parent=f local k=Instance.new("Folder") k.Name=n.."kid" k.Parent=p end f.Parent=workspace wait2() return f end
local f=folder() ask("hold","F","P") ask("moveOut","P") f:Destroy() wait2() say("client moved a part out, server destroys the folder",ask("flush").." now "..ask("held","P"))
f=folder() ask("addLocal","F") f:Destroy() wait2() say("client added a part, server destroys the folder",ask("flush").." now "..ask("held","Mine")) 
f=folder() ask("addLocal","F") f.Parent=nil wait2() say("client added a part, server unparents the folder",ask("flush").." now "..ask("held","Mine")) f:Destroy() wait2() say("then destroys it",ask("flush").." now "..ask("held","Mine"))
f=folder() ask("hold","F","P") ask("moveOut","P") f.Parent=nil wait2() say("client moved a part out, server unparents the folder",ask("flush").." now "..ask("held","P")) f:Destroy()
local CS=game:GetService("CollectionService") CS:GetInstanceAddedSignal("Late"):Connect(function(o) L("+"..o.Name) end) CS:GetInstanceRemovedSignal("Late"):Connect(function(o) L("-"..o.Name) end)
local cn=workspace.DescendantAdded:Connect(function(o) if o.Name=="Tagme" then L("desc") o:AddTag("Late") L("tagged") end end) table.clear(log)
local g=Instance.new("Folder") g.Name="Tagme" g.Parent=workspace L("|") g.Parent=nil cn:Disconnect() show("tagged inside DescendantAdded") g:Destroy()
cn=workspace.ChildAdded:Connect(function(o) if o.Name=="Tagme" then L("child") o:AddTag("Late") L("tagged") end end) g=Instance.new("Folder") g.Name="Tagme" g.Parent=workspace L("|") g.Parent=nil cn:Disconnect() show("tagged inside ChildAdded") g:Destroy()
g=Instance.new("Folder") g.Name="Tagme" g:AddTag("Late") g.Parent=workspace cn=workspace.DescendantRemoving:Connect(function(o) if o==g then L("removing") o:RemoveTag("Late") L("untagged") end end) table.clear(log) g.Parent=nil cn:Disconnect() show("untagged inside DescendantRemoving") g:Destroy()
local m,h=npc() wait2() ask("watchDied") h.Died:Connect(function() m:Destroy() end) h.Health=0 wait2() table.clear(log) say("NPC destroyed in Died, client",ask("flush"))
m=Instance.new("Model") m.Name="N" local p=Instance.new("Part") p.Name="HumanoidRootPart" p.Anchored=true p.Position=Vector3.new(30,5,30) p.Parent=m h=Instance.new("Humanoid") h.Parent=m local t=tool("Early",false,m) t.RequiresHandle=false local arm=Instance.new("Part") arm.Name="Right Arm" arm.Anchored=true arm.Position=Vector3.new(30,5,30) arm.Parent=m t.Equipped:Connect(function() L("Equipped") end) wait2() table.clear(log) ask("watchNext","Early") m.Parent=workspace wait2() say("tool before the arm",`server {table.concat(log,"; ")} client {ask("flush")}`) m:Destroy() table.clear(log)
m=Instance.new("Model") m.Name="N" p=p:Clone() p.Parent=m h=Instance.new("Humanoid") h.Parent=m m.Parent=workspace t=tool("Early",false,nil) t.RequiresHandle=false t.Parent=m table.clear(log) t.Equipped:Connect(function() L("Equipped") end) wait2() L("|") arm=arm:Clone() arm.Parent=m show("arm added after the tool") m:Destroy()
t=Instance.new("Tool") t.Name="Ren" local hp=Instance.new("Part") hp.Name="Body" hp.Anchored=true hp.CanCollide=false hp.Size=Vector3.new(6,6,6) hp.Parent=t t.Parent=workspace wait2() hp.Name="Handle" hp.CFrame=char.PrimaryPart.CFrame task.wait(1) say("handle named after parenting",`{path(t.Parent)}`) t:Destroy()
t=tool("Gone",false,bag) t.RequiresHandle=false local u=tool("Hand",false,bag) u.RequiresHandle=false wait2() hum:EquipTool(u) wait2() table.clear(log) ask("flush") ask("destroyEquip","Gone") wait2() say("client equips a tool it destroyed",`server Gone {path(t.Parent)} Hand {path(u.Parent)} client Hand {ask("where","Hand")}`) t:Destroy() u:Destroy()
game:GetService("Players").RespawnTime=1
local function life(case,fn) local c=me.Character local hh=c:FindFirstChildOfClass("Humanoid") ask("watchMine") hh.Died:Connect(function() L("Died") fn(c,hh) end) table.clear(log) hh.Health=0 task.wait(4) say(case,`{table.concat(log,"; ")} respawned={me.Character~=c and me.Character~=nil} client {ask("flush"):gsub("; .*","")}`) table.clear(log) if me.Character==c or not me.Character then me:LoadCharacter() end task.wait(1.5) end
life("plain death",function() end)
life("character destroyed in Died",function(c) c:Destroy() end)
life("humanoid destroyed in Died",function(c,x) x:Destroy() end)
life("LoadCharacter in Died",function() me:LoadCharacter() end)
print("PROBE END")
