local wait2=function() task.wait(.35) end
local function npc() local m=Instance.new("Model") m.Name="N" local p=Instance.new("Part") p.Name="HumanoidRootPart" p.Anchored=true p.Position=Vector3.new(30,5,30) p.Parent=m local h2=Instance.new("Humanoid") h2.Parent=m m.PrimaryPart=p m.Parent=workspace h2.Died:Connect(function() L(`Died {h2.Health} {m.Parent}`) end) task.wait(.2) return m,h2 end
local function show(case) wait2() say(case,table.concat(log,"; ")) table.clear(log) end

char.Archivable=true local m=char:Clone() m.Name="N" m:PivotTo(CFrame.new(30,8,30)) m.Parent=workspace local h=m:FindFirstChildOfClass("Humanoid") task.wait(1)
local t=tool("Npc",true,bag) wait2() ask("watch","Npc") ask("flush") table.clear(log)
local function grip() local g=m:FindFirstChild("RightGrip",true) return if g then `{g.ClassName} in {g.Parent.Name}` else "none" end
h:EquipTool(t) out("full NPC equips") say("full NPC grip",`{grip()} collide={t.Handle.CanCollide}`)
t:Activate() out("full NPC activates") t:Deactivate() out("full NPC deactivates")
h:UnequipTools() out("full NPC unequips") say("full NPC grip after",`{grip()} collide={t.Handle.CanCollide} parent={path(t.Parent)}`)
t.Parent=m out("parented into a full NPC") say("parented NPC grip",`{grip()} collide={t.Handle.CanCollide}`)
hum:EquipTool(t) out("player takes it") say("grips",`{grip()} mine={char:FindFirstChild("RightGrip",true)~=nil}`)
hum:UnequipTools() wait2() h:EquipTool(t) wait2() h.Died:Connect(function() L("Died") end) table.clear(log) ask("flush") h.Health=0 out("full NPC dies with a tool") say("dead NPC grip",`{grip()} parent={path(t.Parent)}`)
print("PROBE END")
