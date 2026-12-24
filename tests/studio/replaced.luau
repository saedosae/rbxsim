local wait2=function() task.wait(.35) end
local function npc() local m=Instance.new("Model") m.Name="N" local p=Instance.new("Part") p.Name="HumanoidRootPart" p.Anchored=true p.Position=Vector3.new(30,5,30) p.Parent=m local h2=Instance.new("Humanoid") h2.Parent=m m.PrimaryPart=p m.Parent=workspace h2.Died:Connect(function() L(`Died {h2.Health} {m.Parent}`) end) task.wait(.2) return m,h2 end
local function show(case) wait2() say(case,table.concat(log,"; ")) table.clear(log) end

local m,h=npc() h.Health=0 wait2() L("|") h.Health=100 wait2() h.Health=0 show("killed, healed later, killed") m:Destroy()
m,h=npc() m.Parent=nil h.Health=0 wait2() L("|") m.Parent=workspace show("dead on arrival") m:Destroy()
m=Instance.new("Model") m.Name="Bare" h=Instance.new("Humanoid") h.Parent=m m.Parent=workspace h.Died:Connect(function() L("Died") end) wait2() h.Health=0 show("humanoid without parts") m:Destroy()
m=Instance.new("Model") h=Instance.new("Humanoid") h.Parent=m m.Parent=game:GetService("ReplicatedStorage") h.Died:Connect(function() L("Died") end) wait2() h.Health=0 show("humanoid in storage") m:Destroy()
m,h=npc() h.MaxHealth=50 L(`{h.Health}/{h.MaxHealth}`) wait2() L(`{h.Health}/{h.MaxHealth}`) h.MaxHealth=0 L(`{h.Health}/{h.MaxHealth}`) show("lower MaxHealth") m:Destroy()
m,h=npc() wait2() ask("watchDied") h.Health=0 wait2() say("Died on the client",ask("flush")) m:Destroy()
m,h=npc() wait2() ask("watchDied") h.Health=0 m:Destroy() wait2() say("destroyed at death, client",ask("flush"))
local t=tool("Act",false,bag) t.RequiresHandle=false wait2() ask("watch","Act") hum:EquipTool(t) wait2() table.clear(log) ask("flush")
local cn=t.Activated:Connect(function() hum:UnequipTools() end) t:Activate() out("unequipped in Activated") cn:Disconnect() hum:EquipTool(t) wait2() table.clear(log) ask("flush")
ask("unequipOn","Activated") ask("activate","Act") out("client unequips in its Activated")
hum:UnequipTools() wait2() table.clear(log) ask("flush")
m,h=npc() wait2() ask("npcEquip","Act") wait2() say("client equips an NPC",`server {path(t.Parent)} client {ask("where","Act")}`) table.clear(log) t.Parent=bag wait2() ask("flush") h:EquipTool(t) wait2() ask("npcUnequip") wait2() say("client unequips an NPC",`server {path(t.Parent)}`) t.Parent=bag m:Destroy()
hum:UnequipTools() wait2() t.Enabled=false hum:EquipTool(t) wait2() ask("enable","Act") table.clear(log) ask("activate","Act") out("enabled on the client only") hum:UnequipTools() wait2()
local sr=Instance.new("RemoteEvent") sr.Name="SR" sr.Parent=game:GetService("ReplicatedStorage")
local once=1 local names={} local function nm(c) return names[c] or "?" end
me.CharacterAdded:Connect(function(c) names[c]="c"..tostring(once) L(`added {nm(c)} parent={c.Parent and "world" or "nil"} char={me.Character==c}`) if once==1 then once=2 local d=Instance.new("Model") d.Name="Morph" names[d]="morph" local p=Instance.new("Part") p.Name="HumanoidRootPart" p.Anchored=true p.Parent=d Instance.new("Humanoid").Parent=d d.PrimaryPart=p me.Character=d d.Parent=workspace L(`first now parent={c.Parent and "world" or "nil"}`) shared.first=c end end)
table.clear(log) local ok=pcall(function() me:LoadCharacter() end) L(`returned {ok}`) task.wait(1) L(`now {nm(me.Character)} first={shared.first.Parent and "world" or "nil"}`) say("replaced in CharacterAdded",table.concat(log,"; ")) table.clear(log)
local again=true local cn2=me.CharacterAdded:Connect(function(c) if again then again=false L("again") me:LoadCharacter() L("again done") end end)
once=3 ok=pcall(function() me:LoadCharacter() end) L(`returned {ok}`) task.wait(1.5) L(`now {nm(me.Character)} world={me.Character and me.Character.Parent==workspace}`) local n=0 for _,x in workspace:GetChildren() do if x.Name==me.Name then n+=1 end end L(`bodies {n}`) say("loaded again in CharacterAdded",table.concat(log,"; "))
print("PROBE END")
