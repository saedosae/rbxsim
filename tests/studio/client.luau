local Players=game:GetService("Players")
local me=Players.LocalPlayer
local RS=game:GetService("ReplicatedStorage")
local Ask=RS:WaitForChild("Ask")
local log={}
local function L(s) table.insert(log,s) end
local function path(o) return if o==nil then "nil" elseif o==me.Character then "Char" elseif o==me.Backpack then "Backpack" else o.Name end
local function watchTool(t)
	t.Equipped:Connect(function(m) L(`{t.Name}.Equipped({typeof(m)=="Instance" and m.ClassName or typeof(m)}) parent={path(t.Parent)} grip={me.Character:FindFirstChild("RightGrip",true)~=nil}`) end)
	t.Unequipped:Connect(function() L(`{t.Name}.Unequipped parent={path(t.Parent)}`) end)
	t.Activated:Connect(function() L(`{t.Name}.Activated`) end)
	t.Deactivated:Connect(function() L(`{t.Name}.Deactivated`) end)
	t.AncestryChanged:Connect(function(c,p) if c==t then L(`{t.Name}.Ancestry {path(p)}`) end end)
end
local A={}
function A.ready() return me.Character~=nil and me.Character:FindFirstChildOfClass("Humanoid")~=nil and me:FindFirstChild("Backpack")~=nil end
function A.flush() local s=table.concat(log,"; ") table.clear(log) return s end
function A.watch(name) for _,t in me.Backpack:GetChildren() do if t.Name==name then watchTool(t) return "ok" end end return "missing" end
function A.watchChar() me.Character.ChildAdded:Connect(function(c) if c:IsA("Tool") then L("char+"..c.Name) end end) me.Backpack.ChildAdded:Connect(function(c) L("bag+"..c.Name) end) return "ok" end
function A.equip(name) me.Character.Humanoid:EquipTool(me.Backpack[name]) return `after parent={path((me.Character:FindFirstChild(name) or me.Backpack:FindFirstChild(name)).Parent)}` end
function A.unequip() me.Character.Humanoid:UnequipTools() return "ok" end
function A.activate(name) me.Character[name]:Activate() return "ok" end
function A.destroy(p) local o=workspace for n in p:gmatch("[^/]+") do o=o[n] end o:Destroy() return "ok" end
function A.unparent(p) local o=workspace for n in p:gmatch("[^/]+") do o=o[n] end o.Parent=nil return "ok" end
function A.mark(p) local o=workspace for n in p:gmatch("[^/]+") do o=o[n] end o:SetAttribute("Mine",true) return "ok" end
function A.tree(p)
	local o=workspace for n in p:gmatch("[^/]+") do o=o:FindFirstChild(n) if not o then return "none" end end
	local function d(x) local c={} for _,k in x:GetChildren() do table.insert(c,d(k)) end table.sort(c)
		local a={} for k,v in x:GetAttributes() do table.insert(a,k.."="..tostring(v)) end table.sort(a)
		return x.Name..(if #a>0 then "["..table.concat(a,",").."]" else "")..(if #c>0 then "("..table.concat(c," ")..")" else "") end
	return d(o)
end
function A.listen(p) local o=workspace for n in p:gmatch("[^/]+") do o=o[n] end
	o.ChildAdded:Connect(function(c) L(`{o.Name}+{A.tree(p.."/"..c.Name)}`) end)
	o.ChildRemoved:Connect(function(c) L(`{o.Name}-{c.Name}`) end)
	o.DescendantAdded:Connect(function(c) L(`desc {c.Name} in {c.Parent and c.Parent.Name}`) end) return "ok" end
function A.attr(p) local o=workspace for n in p:gmatch("[^/]+") do o=o[n] end
	o.AttributeChanged:Connect(function(k) L(`{o.Name}.{k}={tostring(o:GetAttribute(k))} in {o.Parent and o.Parent.Name}`) end)
	o.AncestryChanged:Connect(function(_,q) L(`{o.Name} anc {q and q.Name}`) end) return "ok" end
local held
local function at(p) local o=workspace for n in p:gmatch("[^/]+") do o=o[n] end return o end
function A.keep(p) held=at(p) return "ok" end
function A.kept() return if held then `{held.Name} in {held.Parent and held.Parent.Name}` else "-" end
function A.same(root,name) local last=name:match("[^/]+$") for _,o in workspace[root]:GetDescendants() do if o.Name==last then return `{A.tree(root):find(last,1,true)~=nil} in {o.Parent.Name} same={o==held} mine={o:GetAttribute("Mine")} kids={#o:GetChildren()}` end end return "gone" end
function A.value(p) local o=at(p) o.Changed:Connect(function(v) L(`changed {v}`) end) o:GetPropertyChangedSignal("Name"):Connect(function() L("name "..o.Name) end) return "ok" end
function A.ref(p) return tostring(at(p).Value) end
function A.clear(p) at(p):ClearAllChildren() return "ok" end
function A.tap(name) local t=me.Character[name] t:Activate() t:Deactivate() return "ok" end
local CS=game:GetService("CollectionService")
local lchild
for _,tg in {"Tg","Tg2"} do CS:GetInstanceAddedSignal(tg):Connect(function(o) L(`tag+{tg} {o.Name}`) end) CS:GetInstanceRemovedSignal(tg):Connect(function(o) L(`tag-{tg} {o.Name}`) end) end
local function brief(o) local n={} for _,x in o:GetChildren() do table.insert(n,x.Name) end return "{"..table.concat(n,",").."}" end
function A.deep(p) local o=at(p) o.ChildAdded:Connect(function(c) L(`Other+{c.Name}{brief(c)}{c:GetAttribute("K") or ""}{c:IsA("Model") and tostring(c.PrimaryPart) or ""}`) if c:IsA("Model") then c.ChildAdded:Connect(function(q) L(`{c.Name}+{q.Name}{brief(q)}{q:IsA("ObjectValue") and tostring(q.Value) or ""}`) if q:IsA("ObjectValue") then q.Changed:Connect(function(v) L("r="..tostring(v)) end) end end) c:GetPropertyChangedSignal("PrimaryPart"):Connect(function() L("primary="..tostring(c.PrimaryPart)) end) end end) o.ChildRemoved:Connect(function(c) L("Other-"..c.Name) end) o.DescendantAdded:Connect(function(c) L("d+"..c.Name) end) return "ok" end
function A.all(p) local o=at(p) local function w(x) x.AncestryChanged:Connect(function(c,q) L(`{x.Name}:anc {c.Name}->{q and q.Name}`) end) x.AttributeChanged:Connect(function(k) L(`{x.Name}.{k}={tostring(x:GetAttribute(k))} in {x.Parent and x.Parent.Name}`) end) x.ChildAdded:Connect(function(c) L(`{x.Name}+{c.Name}`) end) x.ChildRemoved:Connect(function(c) L(`{x.Name}-{c.Name}`) end) x.Destroying:Connect(function() L(`{x.Name} destroying`) end) end w(o) for _,d in o:GetDescendants() do w(d) end return "ok" end
function A.localchild(p) lchild=Instance.new("Folder") lchild.Name="LC" lchild.Parent=at(p) return A.flush() end
function A.lc() return `{lchild.Parent and lchild.Parent.Name}` end
function A.remote() RS:WaitForChild("RE").OnClientEvent:Connect(function(n,o) L(`remote {n} {tostring(o)} V={o and tostring(o:GetAttribute("V"))} kids={o and #o:GetChildren()} in={o and tostring(o.Parent)}`) end) return "ok" end
function A.respawnwatch() me.CharacterAdded:Connect(function(c) L(`CharacterAdded {c.Name} kids={#c:GetChildren()} hum={c:FindFirstChildOfClass("Humanoid")~=nil} parent={c.Parent} bag={me:FindFirstChild("Backpack")~=nil}`) end) me.CharacterRemoving:Connect(function(c) L(`CharacterRemoving {c.Name} parent={c.Parent}`) end) workspace.ChildAdded:Connect(function(c) if c:IsA("Model") then L(`ws+{c.Name} kids={#c:GetChildren()} isChar={me.Character==c}`) end end) workspace.ChildRemoved:Connect(function(c) if c:IsA("Model") then L("ws-"..c.Name) end end) return "ok" end
function A.gui() me.PlayerGui.ChildAdded:Connect(function(c) L(`gui+{c.Name} kids={#c:GetChildren()}`) end) return "ok" end
function A.many() at("W/Other").ChildAdded:Connect(function(c) L(`+{c.Name}{brief(c):sub(1,9)}`) task.defer(function() L(`later {c.Name} {#c:GetChildren()}`) end) end) return "ok" end
local mode="none"
local function hook(o) o.ChildAdded:Connect(function(c)
	if mode=="none" then L(`{o.Name}+{c.Name}`) return end
	if c.Parent~=o then return end
	c.ChildAdded:Connect(function(k) L(`{c.Name}+{k.Name}`) end) c.Destroying:Connect(function() L(`{c.Name} destroying`) end) c.AttributeChanged:Connect(function(k) L(`{c.Name}.{k}`) end) c.AncestryChanged:Connect(function(_,q) L(`{c.Name} anc {q}`) end)
	local function act() if mode=="destroy" or mode=="defer" then c:Destroy() elseif mode=="nil" then c.Parent=nil elseif mode=="other" then c.Parent=workspace.W.Other end L(`{o.Name}+{c.Name} {mode} -> {c.Parent}`) end
	if mode=="defer" then task.defer(act) else act() end
end) end
local hooked=false
function A.onadd(m) mode=m if not hooked then hooked=true hook(at("W/Home")) hook(at("W/Other")) end return "ok" end
function A.waitfor(n,m) mode="none" task.spawn(function() local c=at("W/Home"):WaitForChild(n) L(`woke kids={#c:GetChildren()}`) c:Destroy() L(`-> {c.Parent}`) end) return "ok" end
function A.watchGear() local function bag() local b=me:FindFirstChild("Backpack") return if b then brief(b) else "none" end
	me.ChildAdded:Connect(function(c) L(`me+{c.Name} {bag()}`) if c.Name=="Backpack" then c.ChildAdded:Connect(function(t) L("bag+"..t.Name) end) end end) me.ChildRemoved:Connect(function(c) L(`me-{c.Name}`) end) me.CharacterAdded:Connect(function(c) L(`CharacterAdded bag={bag()}`) end) me.CharacterRemoving:Connect(function(c) L(`CharacterRemoving bag={bag()}`) end) workspace.ChildAdded:Connect(function(c) if c:IsA("Model") then L("ws+") end end) workspace.ChildRemoved:Connect(function(c) if c:IsA("Model") then L("ws-") end end) return "ok" end
function A.health() local h=workspace.N.Humanoid return `{h.Health}/{h.MaxHealth}` end
function A.disable(n) me.Character[n].Enabled=false return "ok" end
function A.where(n) local t=me.Character:FindFirstChild(n) or me.Backpack:FindFirstChild(n) return t and path(t.Parent) end
function A.unequipIn(n) me.Backpack[n].Equipped:Once(function() me.Character.Humanoid:UnequipTools() end) return "ok" end
function A.call() local f=RS.RF:InvokeServer() return `{f} {f and f.Parent} V={RS.RF:GetAttribute("V")}` end
function A.guiref() me.PlayerGui.ChildAdded:Connect(function(c) if c.Name=="SG" then L(`ref={c.Ref.Value}`) c.Ref.Changed:Connect(function(v) L(`later {v}`) end) end end) return "ok" end
function A.ran() local s={} for _,x in shared.ran or {} do table.insert(s,x) end return table.concat(s,",") end
function A.watchDied() local h=workspace.N.Humanoid h.Died:Connect(function() L(`Died {h.Health} {h.Parent and h.Parent.Parent}`) end) h.HealthChanged:Connect(function(v) L(`health {v}`) end) return "ok" end
function A.unequipOn(n,e) me.Character:FindFirstChildOfClass("Tool")[n]:Once(function() me.Character.Humanoid:UnequipTools() end) return "ok" end
function A.npcEquip(n) workspace.N.Humanoid:EquipTool(me.Backpack[n]) return "ok" end
function A.npcUnequip() workspace.N.Humanoid:UnequipTools() return "ok" end
function A.enable(n) me.Character[n].Enabled=true return "ok" end
function A.deactivate(n) me.Character[n]:Deactivate() return "ok" end
function A.moveTo(n) me.Backpack[n].Parent=workspace.N return "ok" end
function A.watchAny(p) local o=workspace for n in p:gmatch("[^/]+") do o=o[n] end o.AttributeChanged:Connect(function(k) L(`{o.Name}.{k}={o:GetAttribute(k)}`) end) o.Changed:Connect(function(v) L(`{o.Name}={v}`) end) o.AncestryChanged:Connect(function(_,q) L(`{o.Name}:anc {q and q.Name}`) end) o.Destroying:Connect(function() L(`{o.Name} destroying`) end) return "ok" end
local keep={}
local function state(o) local ok=pcall(function() local q=o.Parent o.Parent=if q==workspace then RS else workspace o.Parent=q end) return `{o.Name} in {o.Parent and o.Parent.Name} kids={#o:GetChildren()} {if ok then "free" else "locked"}` end
local function follow(o) keep[o.Name]=o o.Destroying:Connect(function() L(`{o.Name} destroying`) end) o.AncestryChanged:Connect(function(x,q) L(`{o.Name}:anc {x.Name}->{q and q.Name}`) end) end
function A.hold(f,n) follow(workspace[f][n]) return "ok" end
function A.moveOut(n) keep[n].Parent=workspace table.clear(log) return "ok" end
function A.addLocal(f) local p=Instance.new("Part") p.Name="Mine" p.Anchored=true Instance.new("Folder").Parent=p p.Parent=workspace[f] follow(p) table.clear(log) return "ok" end
function A.held(n) return state(keep[n]) end
function A.watchNext(n) workspace.DescendantAdded:Connect(function(o) if o.Name==n then o.Equipped:Connect(function() L("Equipped") end) end end) return "ok" end
function A.destroyEquip(n) local t=me.Backpack[n] t:Destroy() me.Character.Humanoid:EquipTool(t) return "ok" end
function A.watchMine() table.clear(log) me.Character.Humanoid.Died:Connect(function() L("Died") end) return "ok" end
function A.onKill() RS:WaitForChild("Kill").OnClientEvent:Connect(function() local n=workspace:FindFirstChild("N") L(`remote {n} {n and n:FindFirstChild("Humanoid") and n.Humanoid.Health}`) end) return "ok" end
function A.callStepped() local out game:GetService("RunService").Stepped:Once(function() local f=RS.Make:InvokeServer() out=`{f} {f and f.Parent} N={RS.Make:GetAttribute("N")}` end) while not out do task.wait() end return out end
Ask.OnClientInvoke=function(name,...) local ok,r=pcall(A[name],...) return if ok then r else "ERR "..tostring(r):gsub("^.-:%d+: ","") end
