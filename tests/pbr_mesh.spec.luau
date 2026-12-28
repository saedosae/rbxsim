--!nonstrict
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local MeshLoader = require("../src/engine/MeshLoader")
local SimWorld = require("../src/engine/SimWorld")
local Snapshot = require("../src/visual/Snapshot")

local source = string.gsub(debug.info(1, "s"), "\\", "/")
local repo = process.env.RBXSIM_ROOT or string.match(source, "^(.*)/tests/[^/]+$") or "."
local png = string.gsub("89504e470d0a1a0a0000000d4948445200000001000000010802000000907753de0000000c49444154789c63f8ffff3f0005fe02fe0def46b80000000049454e44ae426082",
	"%x%x", function(pair) return string.char(tonumber(pair, 16)) end)

local function fixture(run)
	local temp = string.gsub(process.env.TEMP or process.env.TMP or process.cwd, "\\", "/")
	local root = temp .. "/rbxsim_pbr_" .. os.time() .. "_" .. math.random(1, 1e9)
	local sim
	fs.writeDir(root .. "/assets")
	local ok, err = pcall(function()
		fs.writeFile(root .. "/default.project.json", [[{"name":"PBR","tree":{"$className":"DataModel",
			"Workspace":{"$className":"Workspace","Assets":{"$path":"assets"}}}}]])
		for _, name in { "color map.png", "normal.JPG", "metal.jpeg", "rough.webp", "fallback.png" } do
			fs.writeFile(root .. "/assets/" .. name, png)
		end
		local function boot(opts)
			sim = SimWorld.boot(root, opts or { players = 1 })
			sim:step(1 / 30)
			return sim
		end
		run(root, boot)
	end)
	if sim then sim:destroy() end
	fs.removeDir(root)
	assert(ok, err)
end

local function capture(t, sim, view)
	local frame = serde.decode("json", Snapshot.captureJson(sim, view))
	local packed = Snapshot.capturePacked(sim, view)
	local header = serde.decode("json", string.match(packed, "^[^\n]+"))
	local byName = {}
	t.eq(header.parts.count, #frame.parts)
	for idx, part in frame.parts do
		local details = header.parts.details[tostring(idx - 1)]
		t.eq(details and details.pbr, part.pbr, part.name)
		byName[part.name] = part
	end
	return byName
end

return function(t)
	t.test("SurfaceAppearance and texture overrides match packed snapshots after live edits", function()
		fixture(function(root, boot)
			local sim = boot()
			local done, problem = sim:evalServer([[
				local main = Instance.new("MeshPart")
				main.Name, main.Anchored, main.TextureID = "Main", true, "assets/fallback.png"
				main:SetAttribute("rbxsim_metallic", 0.88)
				main:SetAttribute("rbxsim_roughness", 0.28)
				local surface = Instance.new("SurfaceAppearance")
				surface.Name = "Surface"
				surface.ColorMap, surface.NormalMap = "assets/color map.png", "assets/normal.JPG"
				surface.MetalnessMap, surface.RoughnessMap = "assets/metal.jpeg", "assets/rough.webp"
				surface.Color = Color3.new(0.25, 0.5, 1)
				surface.AlphaMode = Enum.AlphaMode.Transparency
				surface.Parent = main
				main.Parent = workspace
				local special = Instance.new("SpecialMesh")
				special.TextureId = "assets/normal.JPG"
				local holder = Instance.new("Part")
				holder.Name, holder.Anchored, holder.Parent = "Holder", true, workspace
				special.Parent = holder
				local simple = Instance.new("MeshPart")
				simple.Name, simple.Anchored = "Simple", true
				simple.TextureID, simple.Parent = "assets/fallback.png", workspace
				local plain = Instance.new("Part")
				plain.Name, plain.Anchored, plain.Parent = "Plain", true, workspace
				return true
			]])
			t.ok(done, problem)
			sim:step(1 / 30)
			local dir = root .. "/assets/"
			for _, view in { "server", "client:1" } do
				local parts = capture(t, sim, view)
				t.eq(parts.Main.pbr, { colorMap = dir .. "color map.png", normalMap = dir .. "normal.JPG",
					metalnessMap = dir .. "metal.jpeg", roughnessMap = dir .. "rough.webp",
					color = { 0.25, 0.5, 1 }, alphaMode = "Transparency", metallic = 0.88, roughness = 0.28 })
				t.eq(parts.Holder.pbr.colorMap, dir .. "normal.JPG")
				t.eq(parts.Simple.pbr, { colorMap = dir .. "fallback.png" })
				t.eq(parts.Plain.pbr, nil)
			end
			local ws = sim.server.workspace
			ws.Main.Surface.ColorMap = ""
			ws.Main.Surface.NormalMap = "assets/missing.jpg"
			ws.Main:SetAttribute("rbxsim_metallic", 0)
			ws.Simple.TextureID = (if string.sub(dir, 1, 1) == "/" then "file://" else "file:///") .. dir .. "color%20map.png"
			ws.Holder:FindFirstChildOfClass("SpecialMesh").TextureId = dir .. "rough.webp"
			ws.Plain:SetAttribute("rbxsim_roughness", 1.5)
			local edited = capture(t, sim, "server")
			t.eq(edited.Main.pbr.colorMap, dir .. "fallback.png")
			t.eq(edited.Main.pbr.normalMap, nil)
			t.eq(edited.Main.pbr.metallic, 0)
			t.eq(edited.Simple.pbr.colorMap, dir .. "color map.png")
			t.eq(edited.Holder.pbr.colorMap, dir .. "rough.webp")
			t.eq(edited.Plain.pbr, { roughness = 1 })
			local fromTask
			sim.scheduler:spawn(function()
				fromTask = Snapshot.capturePacked(sim, "server")
			end)
			t.ok(fromTask and string.find(fromTask, "fallback.png", 1, true))
			sim:assertNoErrors()
		end)
	end)

	t.test("texture paths resolve through project overlays, absolute paths and file URIs", function()
		fixture(function(root, boot)
			local original = root .. "/assets/fallback.png"
			local replacement = root .. "/overlay/assets/fallback.png"
			fs.writeDir(root .. "/overlay/assets")
			fs.writeFile(replacement, png)
			t.eq(MeshLoader.resolveTexture("assets/fallback.png", root, { [string.lower(original)] = replacement }), replacement)
			t.eq(MeshLoader.resolveTexture(original), original)
			t.eq(MeshLoader.resolveTexture("file://" .. root .. "/assets/color%20map.png"), root .. "/assets/color map.png")
			t.eq(MeshLoader.resolveTexture("assets/missing.png", root), nil)
			t.eq(MeshLoader.resolveTexture("https://example.com/image.jpg", root), nil)
			t.eq(MeshLoader.resolveTexture("default.project.json", root), nil)
			local sim = boot({ players = 0, overlays = { root .. "/overlay" } })
			sim:evalServer([[
				local p = Instance.new("MeshPart")
				p.Name, p.Anchored, p.TextureID, p.Parent = "Paint", true, "assets/fallback.png", workspace
			]])
			t.eq(capture(t, sim, "server").Paint.pbr.colorMap, replacement)
		end)
	end)

	t.slow("import-mesh copies a textured OBJ and SimWorld resolves the imported material beside the model", function()
		fixture(function(root, boot)
			fs.writeFile(root .. "/tile.png", png)
			fs.writeFile(root .. "/tile.mtl", "newmtl Brass\nKd 1 1 1\nPm 0.88\nPr 0.28\nmap_Kd tile.png\n")
			fs.writeFile(root .. "/tile.obj", "mtllib tile.mtl\no Shield\nusemtl Brass\nv 1 1 0\nv 5 1 0\nv 1 3 0\n"
				.. "vt 0 0\nvt 1 0\nvt 0 1\nf 1/1 2/2 3/3\n")
			for _, file in { "shield.model.json", "copy.rbxmx" } do
				local result = process.exec("lune", { "run", repo .. "/src/cli.luau", "--", "import-mesh",
					root .. "/tile.obj", "--out", root .. "/assets/" .. file, "--anchored" })
				t.ok(result.ok, result.stdout .. result.stderr)
			end
			local sim = boot()
			local assets = sim.server.workspace.Assets
			for _, model in { assets.shield, assets.copy } do
				t.vec(model:GetPivot().Position, 0, 0, 0)
				t.eq(model.Shield.TextureID, root .. "/assets/tile.png")
				t.eq(model.Shield:GetAttribute("rbxsim_submesh"), "Shield/Brass")
				t.near(model.Shield:GetAttribute("rbxsim_metallic"), 0.88)
			end
			local item = capture(t, sim, "server").Shield
			t.eq(item.mesh.file, root .. "/assets/tile.obj")
			t.eq(item.pbr, { colorMap = root .. "/assets/tile.png", metallic = 0.88, roughness = 0.28 })
			sim:assertNoErrors()
		end)
	end)
end
