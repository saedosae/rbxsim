local wait2=function() task.wait(.35) end
local function npc() local m=Instance.new("Model") m.Name="N" local p=Instance.new("Part") p.Name="HumanoidRootPart" p.Anchored=true p.Position=Vector3.new(30,5,30) p.Parent=m local h2=Instance.new("Humanoid") h2.Parent=m m.PrimaryPart=p m.Parent=workspace h2.Died:Connect(function() L(`Died {h2.Health} {m.Parent}`) end) task.wait(.2) return m,h2 end
local function show(case) wait2() say(case,table.concat(log,"; ")) table.clear(log) end

local RS=game:GetService("ReplicatedStorage") local re=Instance.new("RemoteEvent") re.Name="Kill" re.Parent=RS local rf=Instance.new("RemoteFunction") rf.Name="Make" rf.Parent=RS
rf.OnServerInvoke=function() local f=Instance.new("Folder") f.Name="Made" f.Parent=workspace rf:SetAttribute("N",(rf:GetAttribute("N") or 0)+1) return f end
wait2() ask("onKill")
local m,h=npc() wait2() ask("watchDied") h.Died:Connect(function() m:Destroy() end) h.Health=0 re:FireAllClients() wait2() say("kill and remote, destroyed in Died",ask("flush"))
m,h=npc() wait2() ask("watchDied") h.Died:Connect(function() m:Destroy() end) re:FireAllClients() h.Health=0 wait2() say("remote and kill, destroyed in Died",ask("flush"))
m,h=npc() wait2() ask("watchDied") h.Health=0 re:FireAllClients() wait2() say("kill and remote",ask("flush")) m:Destroy()
local CS=game:GetService("CollectionService") CS:GetInstanceAddedSignal("Late"):Connect(function(o) L("+"..o.Name) end) CS:GetInstanceRemovedSignal("Late"):Connect(function(o) L("-"..o.Name) end)
local g=Instance.new("Folder") g.Name="G" g.Parent=workspace local cn=workspace.DescendantRemoving:Connect(function(o) if o==g then L("removing") o:AddTag("Late") L("tagged") end end) table.clear(log) g.Parent=nil cn:Disconnect() show("tagged inside DescendantRemoving") g:Destroy()
say("called from Stepped",ask("callStepped"))
print("PROBE END")
