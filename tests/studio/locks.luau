local wait2=function() task.wait(.35) end
local function mk(name,parent) local f=Instance.new("Folder") f.Name=name f.Parent=parent return f end
local function show(case) wait2() say(case,table.concat(log,"; ")) table.clear(log) end
local W=mk("W",workspace) local home,other=mk("Home",W),mk("Other",W)
do local b=Instance.new("BindableEvent") local hit=false b.Event:Connect(function() hit=true end) b:Fire() say("fires at once",tostring(hit)) end 
local be=Instance.new("BindableEvent") for i=1,3 do be.Event:Connect(function(v) L(`c{i} {v}`) end) end be.Event:Once(function() L("once") end) be:Fire("a") L("after fire") be:Fire("b") L("after 2") show("connection order")
local function try(name,f) local ok,e=pcall(f) L(name..(if ok then " ok" else " ERR "..tostring(e))) end
local p=mk("p",home) p.ChildAdded:Once(function(c) try("move child",function() c.Parent=other end) L("now in "..tostring(c.Parent)) end) local c=mk("c",p) L("finally "..tostring(c.Parent)) show("move the child in ChildAdded")
p=mk("p",home) p.ChildAdded:Once(function(c) try("destroy",function() c:Destroy() end) L("now in "..tostring(c.Parent)) end) c=mk("c",p) L("finally "..tostring(c.Parent)) show("destroy the child in ChildAdded")
p=mk("p",home) p.ChildAdded:Once(function(c) try("move parent",function() p.Parent=other end) L(`p in {p.Parent} c in {c.Parent}`) end) c=mk("c",p) L(`finally p in {p.Parent} c in {c.Parent}`) show("move the parent in ChildAdded")
p=mk("p",home) c=mk("c",p) p.ChildRemoved:Once(function(c) try("put back",function() c.Parent=p end) L("now in "..tostring(c.Parent)) end) c.Parent=other L("finally "..tostring(c.Parent)) show("put back in ChildRemoved")
p=mk("p",home) c=mk("c",p) c.AncestryChanged:Once(function() try("move self",function() c.Parent=home end) L("now in "..tostring(c.Parent)) end) c.Parent=other L("finally "..tostring(c.Parent)) show("move self in AncestryChanged")
p=mk("p",home) c=mk("c",p) c:GetPropertyChangedSignal("Parent"):Once(function() try("move self",function() c.Parent=home end) L("now in "..tostring(c.Parent)) end) c.Parent=other L("finally "..tostring(c.Parent)) show("move self in Parent changed")
p=mk("p",home) home.DescendantAdded:Once(function(c) try("move it",function() c.Parent=other end) L("now in "..tostring(c.Parent)) end) c=mk("c",p) L("finally "..tostring(c.Parent)) show("move in DescendantAdded")
p=mk("p",home) for i=1,3 do local q=mk("q"..i,p) q.Destroying:Connect(function() L(q.Name) end) for j=1,2 do local s=mk(q.Name.."."..j,q) s.Destroying:Connect(function() L(s.Name) end) end end p:Destroy() show("destroy order")
local t=Instance.new("Tool") t.Name="T" t.RequiresHandle=false t.Parent=me.Backpack t.Equipped:Connect(function() try("unequip in Equipped",function() hum:UnequipTools() end) L("in "..tostring(t.Parent)) end) hum:EquipTool(t) L("finally "..tostring(t.Parent)) show("unequip in Equipped")
local part=Instance.new("Part") part.Anchored=true part.Parent=home part.Changed:Connect(function(k) L("changed "..k) end) part:GetPropertyChangedSignal("Position"):Connect(function() L("sig Position") end) part:GetPropertyChangedSignal("CFrame"):Connect(function() L("sig CFrame") end) part.Position=Vector3.new(1,2,3) L("|") part.CFrame=CFrame.new(5,5,5) L("|") part.Size=Vector3.new(2,2,2) L("|") part.Name=part.Name show("part signals")
print("PROBE END")
