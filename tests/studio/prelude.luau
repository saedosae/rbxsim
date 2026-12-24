local Players=game:GetService("Players")
local SS=game:GetService("ServerStorage")
local Ask=game:GetService("ReplicatedStorage").Ask
local me=Players:GetPlayers()[1] or Players.PlayerAdded:Wait()
local function ask(...) return Ask:InvokeClient(me,...) end
while not me.Character or not me:FindFirstChild("Backpack") do task.wait() end
task.wait(1)
for _=1,50 do local ok,r=pcall(ask,"ready") if ok and r==true then break end task.wait(.2) end
local log={}
local function L(s) table.insert(log,s) end
local function path(o) return if o==nil then "nil" elseif o==me.Character then "Char" elseif o==me:FindFirstChild("Backpack") then "Backpack" else o.Name end
local n=0
local function out(case)
	task.wait(.35)
	n+=1
	print(`PROBE {string.format("%02d",n)} {case} S| {table.concat(log,"; ")}`)
	print(`PROBE {string.format("%02d",n)} {case} C| {ask("flush")}`)
	table.clear(log)
end
local function say(case,s) n+=1 print(`PROBE {string.format("%02d",n)} {case} = {s}`) end
local function watch(t)
	t.Equipped:Connect(function(m) L(`{t.Name}.Equipped({typeof(m)}) parent={path(t.Parent)} grip={t.Parent:FindFirstChild("RightGrip",true)~=nil}`) end)
	t.Unequipped:Connect(function() L(`{t.Name}.Unequipped parent={path(t.Parent)}`) end)
	t.Activated:Connect(function() L(`{t.Name}.Activated`) end)
	t.Deactivated:Connect(function() L(`{t.Name}.Deactivated`) end)
	t.AncestryChanged:Connect(function(c,p) if c==t then L(`{t.Name}.Ancestry {path(p)}`) end end)
end
local function tool(name,handle,parent)
	local t=Instance.new("Tool") t.Name=name
	if handle then local h=Instance.new("Part") h.Name="Handle" h.Size=Vector3.new(1,1,3) h.Parent=t end
	watch(t) t.Parent=parent return t
end
local function R(x) return (tostring(x):gsub("%-?%d+%.?%d*e?%-?%d*",function(s) return string.format("%.2f",tonumber(s)+0):gsub("^%-0%.00$","0.00") end)) end
local char,bag=me.Character,me.Backpack
local hum=char:FindFirstChildOfClass("Humanoid")
char.ChildAdded:Connect(function(c) if c:IsA("Tool") then L("char+"..c.Name) end end)
bag.ChildAdded:Connect(function(c) L("bag+"..c.Name) end)
ask("watchChar")
local a,b=tool("A",true,bag),tool("B",true,bag)
local nh=tool("NoHandle",false,bag)
local free=tool("Free",false,bag) free.RequiresHandle=false
task.wait(.3) for _,t in {"A","B","NoHandle","Free"} do ask("watch",t) end table.clear(log) ask("flush")
local function case(name,f) local ok,e=pcall(f) if not ok then L("ERR "..tostring(e):gsub("^.-:%d+: ","")) end L("returned") out(name) end
local function gripInfo(m)
	local g=m:FindFirstChild("RightGrip",true)
	return if g then `{g.ClassName} in {g.Parent.Name} p0={g.Part0 and g.Part0.Name} p1={g.Part1 and g.Part1.Name} C0={R(g.C0)} C1={R(g.C1)}` else "none"
end
