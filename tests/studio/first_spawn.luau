local wait2=function() task.wait(.35) end
say("first spawn",table.concat(early,"; ").."; now "..bagOf(me))
local function hold(name) for _,x in bag:GetChildren() do if x.Name==name then hum:EquipTool(x) end end end
local g=tool("G",true,bag) local side=Instance.new("Part") side.Name="Side" side.Size=Vector3.new(1,1,1) side.Parent=g local w=Instance.new("WeldConstraint") w.Part0=g.Handle w.Part1=side w.Parent=g
local function collide() return `handle={g.Handle.CanCollide} side={g.Side.CanCollide} touch={g.Handle.CanTouch}` end
local s={} table.insert(s,"bag "..collide()) hum:EquipTool(g) table.insert(s,"at once "..collide()) wait2() table.insert(s,"held "..collide()) hum:UnequipTools() table.insert(s,"put away "..collide()) wait2() table.insert(s,"later "..collide()) hum:EquipTool(g) wait2() g.Parent=workspace table.insert(s,"dropped "..collide()) wait2() table.insert(s,"later "..collide()) say("collision",table.concat(s,"; "))
local far=CFrame.new(60,3,60)
for _,d in {.1,.3,.6,1,1.5} do hum:UnequipTools() hum:EquipTool(g) wait2() g.Parent=workspace g.Handle.CFrame=far g.Handle.Anchored=true task.wait(d) local t0=os.clock() g.Handle.CFrame=char.HumanoidRootPart.CFrame repeat task.wait() until g.Parent==char or os.clock()-t0>2.5 say(`pickup {d}s after the drop`,if g.Parent==char then "picked up" else "not") g.Handle.Anchored=false end
g.Parent=workspace g.Handle.CFrame=far g.Handle.Anchored=true hum:UnequipTools() hum:EquipTool(a) task.wait(1.5) table.clear(log) g.Handle.CFrame=char.HumanoidRootPart.CFrame task.wait(1.5) say("pickup with a tool in hand",table.concat(log,"; ")) table.clear(log)
hum:UnequipTools() a.Changed:Connect(function(k) if k=="Parent" then L("A Changed Parent") end end) table.clear(log) hum:EquipTool(a) hum:UnequipTools() say("equip and Changed",table.concat(log,"; ")) table.clear(log)
local o=Instance.new("Folder") o.AttributeChanged:Connect(function() L("any") end) o:GetAttributeChangedSignal("V"):Connect(function() L("one") end) o:SetAttribute("V",1) say("attribute order",table.concat(log,"; ")) table.clear(log)
hum.Died:Connect(function() L("Died") end) hum.HealthChanged:Connect(function(v) L("HealthChanged "..v) end) hum.Changed:Connect(function(k) if k=="Health" then L("Changed Health") end end) hum:GetPropertyChangedSignal("Health"):Connect(function() L("sig Health") end) table.clear(log) hum.Health=0 say("death order",table.concat(log,"; "))
print("PROBE END")
