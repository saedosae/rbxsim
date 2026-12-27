--!nonstrict
local AssetService = game:GetService("AssetService")

local MeshHook = {}

function MeshHook.buildCrystalEditableMesh()
	local em = AssetService:CreateEditableMesh()
	local vTop = em:AddVertex(Vector3.new(0, 1.9, 0))
	local u1 = em:AddVertex(Vector3.new(1.1, 0.55, 0))
	local u2 = em:AddVertex(Vector3.new(0, 0.55, 1.1))
	local u3 = em:AddVertex(Vector3.new(-1.1, 0.55, 0))
	local u4 = em:AddVertex(Vector3.new(0, 0.55, -1.1))
	local l1 = em:AddVertex(Vector3.new(0.85, -0.65, 0.85))
	local l2 = em:AddVertex(Vector3.new(-0.85, -0.65, 0.85))
	local l3 = em:AddVertex(Vector3.new(-0.85, -0.65, -0.85))
	local l4 = em:AddVertex(Vector3.new(0.85, -0.65, -0.85))
	local vBot = em:AddVertex(Vector3.new(0, -1.9, 0))

	em:AddTriangle(vTop, u2, u1)
	em:AddTriangle(vTop, u3, u2)
	em:AddTriangle(vTop, u4, u3)
	em:AddTriangle(vTop, u1, u4)

	em:AddTriangle(u1, u2, l1)
	em:AddTriangle(u2, l2, l1)
	em:AddTriangle(u2, u3, l2)
	em:AddTriangle(u3, l3, l2)
	em:AddTriangle(u3, u4, l3)
	em:AddTriangle(u4, l4, l3)
	em:AddTriangle(u4, u1, l4)
	em:AddTriangle(u1, l1, l4)

	em:AddTriangle(vBot, l1, l2)
	em:AddTriangle(vBot, l2, l3)
	em:AddTriangle(vBot, l3, l4)
	em:AddTriangle(vBot, l4, l1)

	return em
end

function MeshHook.createSculptedLantern(size: Vector3, color: Color3): MeshPart
	local em = MeshHook.buildCrystalEditableMesh()
	local meshPart = AssetService:CreateMeshPartAsync(Content.fromObject(em))
	meshPart.Name = "SculptedCrystalLantern"
	meshPart.Anchored = true
	meshPart.CanCollide = true
	meshPart.Size = size
	meshPart.Color = color
	meshPart.Material = Enum.Material.Neon
	meshPart:SetAttribute("MeshSource", "EditableMesh")
	meshPart:SetAttribute("VertexCount", #em:GetVertices())
	meshPart:SetAttribute("TriangleCount", #em:GetFaces())
	return meshPart
end

function MeshHook.loadExternalMesh(meshPath: string, size: Vector3, color: Color3): MeshPart
	local ok, created = pcall(function()
		return AssetService:CreateMeshPartAsync(Content.fromUri(meshPath))
	end)
	local meshPart: MeshPart
	if ok and created then
		meshPart = created
	else
		meshPart = Instance.new("MeshPart")
	end
	meshPart.Name = "ExternalBlenderRelic"
	meshPart.Anchored = true
	meshPart.CanCollide = true
	meshPart.MeshId = meshPath
	meshPart.Size = size
	meshPart.Color = color
	meshPart.Material = Enum.Material.SmoothPlastic
	meshPart:SetAttribute("rbxsim_mesh", meshPath)
	meshPart:SetAttribute("MeshSource", "ExternalFile")
	return meshPart
end

function MeshHook.buildTempleLantern(opts: { externalPath: string?, size: Vector3?, color: Color3? }?): MeshPart
	local cfg = opts or {}
	local size = cfg.size or Vector3.new(2.6, 3.8, 2.6)
	local color = cfg.color or Color3.fromRGB(96, 234, 255)
	local ext = cfg.externalPath or ""
	if type(ext) == "string" and ext ~= "" then
		return MeshHook.loadExternalMesh(ext, size, color)
	end
	return MeshHook.createSculptedLantern(size, color)
end

return MeshHook
