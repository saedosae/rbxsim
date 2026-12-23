local early={} local EP=game:GetService("Players")
do local st=Instance.new("Tool") st.Name="Start" st.RequiresHandle=false st.Parent=game:GetService("StarterPack") end
local function bagOf(p) local b=p:FindFirstChild("Backpack") if not b then return "none" end local n={} for _,x in b:GetChildren() do table.insert(n,x.Name) end return "{"..table.concat(n,",").."}" end
local function joined(p) table.insert(early,`PlayerAdded bag={bagOf(p)} char={p.Character} gear={p:FindFirstChild("StarterGear")~=nil}`)
	p.ChildAdded:Connect(function(c) table.insert(early,`+{c.Name} {bagOf(p)}`) end) p.ChildRemoved:Connect(function(c) table.insert(early,`-{c.Name}`) end)
	p.CharacterAdded:Connect(function(c) table.insert(early,`CharacterAdded bag={bagOf(p)} parent={c.Parent}`) end)
	local b=p:FindFirstChild("Backpack") local e=Instance.new("Tool") e.Name="Early" e.RequiresHandle=false e.Parent=b table.insert(early,`gave {bagOf(p)}`) end
EP.PlayerAdded:Connect(joined) for _,p in EP:GetPlayers() do table.insert(early,"already here") joined(p) end
