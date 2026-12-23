local W=Instance.new("Folder") W.Name="W" W.Parent=workspace
local function mk(name,parent) local f=Instance.new("Folder") f.Name=name f.Parent=parent return f end
local function wait2() task.wait(.35) end
local home,other=mk("Home",W),mk("Other",W)
local function fresh(name) local c=mk(name,home) mk("Fx",c) wait2() return c end
local function show(case) wait2() say(case,`home={ask("tree","W/Home")} other={ask("tree","W/Other")} log={ask("flush")}`) end

local function shown(case) wait2() say(case,ask("flush")) end
local RE=Instance.new("RemoteEvent") RE.Name="RE" RE.Parent=game:GetService("ReplicatedStorage") wait2() ask("remote")
ask("deep","W/Other")
local function tree(name) local m=Instance.new("Model") m.Name=name for i=1,3 do local p=Instance.new("Part") p.Name="p"..i p.Anchored=true p.Parent=m local a=Instance.new("Folder") a.Name="q"..i a.Parent=p end m.PrimaryPart=m.p2 local r=Instance.new("ObjectValue") r.Name="r" r.Value=m.p3 r.Parent=m m:SetAttribute("K",1) m:AddTag("Tg") return m end
local t1=tree("t1") t1.Parent=other shown("prebuilt tree")
local t2=Instance.new("Model") t2.Name="t2" t2.Parent=other for i=1,2 do local p=Instance.new("Folder") p.Name="s"..i p.Parent=t2 end shown("tree built after Parent")
local k=mk("k1",home) mk("Fx",k) mk("Deep",k.Fx) wait2() ask("all","W/Home/k1") ask("localchild","W/Home/k1") k.Parent=SS wait2() say("to storage",ask("flush").." kept="..ask("lc")) k.Parent=other wait2() say("back from storage",ask("flush").." kept="..ask("lc"))
k=mk("k2",home) mk("Fx",k) wait2() ask("all","W/Home/k2") ask("localchild","W/Home/k2") k.Parent=SS k.Parent=other wait2() say("storage and back at once",ask("flush").." kept="..ask("lc"))
k=mk("k3",home) mk("Fx",k) k:SetAttribute("V",1) wait2() ask("all","W/Home/k3") k.Parent=SS k:SetAttribute("V",2) k.Fx:SetAttribute("V",2) k.Parent=other shown("changed while away")
k=mk("k4",home) mk("Fx",k) wait2() ask("all","W/Home/k4") k.Parent=SS k.Fx.Parent=other k.Parent=other shown("child left while away")
k=mk("k5",home) mk("Fx",k) mk("Deep",k.Fx) wait2() ask("all","W/Home/k5") k:Destroy() shown("server destroys")
k=mk("k6",home) wait2() ask("all","W/Home/k6") k:SetAttribute("V",1) RE:FireClient(me,"k6",k) k:SetAttribute("V",2) shown("value, remote, value")
k=mk("k7",other) RE:FireClient(me,"k7",k) k:SetAttribute("V",2) mk("Kid",k) shown("new object, remote with it, value, child")
RE:FireClient(me,"early",nil) k=mk("k8",other) shown("remote, then new object")
k=mk("k9",other) k.Parent=home shown("new object moved again")
k=mk("k10",other) k.Parent=SS shown("new object put away again")
k=mk("k11",other) k.Parent=SS k.Parent=other shown("new object away and back")
k=mk("k12",home) wait2() ask("all","W/Home/k12") k:AddTag("Tg") k:RemoveTag("Tg") k:AddTag("Tg2") shown("tags") k:RemoveTag("Tg2") k:AddTag("Tg2") shown("tag off and on")
local r1=Instance.new("ObjectValue") r1.Name="r1" r1.Parent=home wait2() ask("value","W/Home/r1") local target=mk("target",nil) r1.Value=target wait2() say("reference to hidden",ask("flush")) target.Parent=other shown("then shown") 
r1.Value=nil wait2() ask("flush") local tg2=mk("tg2",nil) r1.Value=tg2 tg2.Parent=other shown("reference set before its target is shown, same step")
target.Parent=SS wait2() ask("flush") r1.Value=target wait2() say("reference to one put away",ask("flush"))
target:Destroy() wait2() say("target destroyed",ask("flush").." value="..ask("ref","W/Home/r1"))
k=mk("k13",home) mk("In",k) wait2() ask("all","W/Home/k13") k.In.Parent=home k.Parent=home.In shown("nesting turned around")
k=mk("k14",home) mk("a",k) mk("b",k) wait2() ask("all","W/Home/k14") k:ClearAllChildren() mk("c",k) shown("ClearAllChildren and a new child")
print("PROBE END")
