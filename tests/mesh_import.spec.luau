--!nonstrict
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

local SimWorld = require("../src/engine/SimWorld")
local MeshLoader = require("../src/engine/MeshLoader")
local Snapshot = require("../src/visual/Snapshot")
local Vector3 = require("../src/core/Datatypes").Vector3

local function normalize(path: string): string
	return (string.gsub(path, "\\", "/"))
end

local ROOT = normalize(process.env.RBXSIM_ROOT or "")
if ROOT == "" then
	local source = normalize(debug.info(1, "s"))
	ROOT = string.match(string.match(source, "^(.*)/[^/]*$") or ".", "^(.*)/[^/]*$") or "."
end
if not (string.match(ROOT, "^%a:") or string.sub(ROOT, 1, 1) == "/") then
	ROOT = normalize(process.cwd) .. "/" .. ROOT
end

local function quad(a, b, c, d)
	return `f {a} {b} {c} {d}`
end

local function boxObj(name: string, material: string, sx: number, sy: number, sz: number, offset: number, first: number)
	local lines = { `o {name}` }
	for _, x in { -0.5, 0.5 } do
		for _, y in { -0.5, 0.5 } do
			for _, z in { -0.5, 0.5 } do
				table.insert(lines, `v {x * sx + offset} {y * sy} {z * sz}`)
			end
		end
	end
	table.insert(lines, `usemtl {material}`)
	for _, f in { { 1, 2, 4, 3 }, { 5, 7, 8, 6 }, { 1, 5, 6, 2 }, { 3, 4, 8, 7 }, { 1, 3, 7, 5 }, { 2, 6, 8, 4 } } do
		table.insert(lines, quad(f[1] + first, f[2] + first, f[3] + first, f[4] + first))
	end
	return table.concat(lines, "\n") .. "\n"
end

local TWO = "mtllib two.mtl\n" .. boxObj("base", "red", 4, 1, 4, 0, 0) .. boxObj("tip", "blue", 1, 2, 1, 6, 8)
local MTL = "newmtl red\nKd 1 0 0\nnewmtl blue\nKd 0 0 1\n"

local function gltf()
	local data = buffer.create(42)
	for i, v in { 0, 0, 0, 2, 0, 0, 0, 3, 0 } do
		buffer.writef32(data, (i - 1) * 4, v)
	end
	for i, v in { 0, 1, 2 } do
		buffer.writeu16(data, 36 + (i - 1) * 2, v)
	end
	local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	local bytes, encoded = buffer.tostring(data), {}
	for i = 1, #bytes, 3 do
		local a, b, c = string.byte(bytes, i, i + 2)
		local n = a * 65536 + (b or 0) * 256 + (c or 0)
		for j = 3, 0, -1 do
			local digit = bit32.band(bit32.rshift(n, j * 6), 63) + 1
			table.insert(encoded, string.sub(alphabet, digit, digit))
		end
	end
	return serde.encode("json", {
		asset = { version = "2.0" },
		scene = 0,
		scenes = { { nodes = { 0 } } },
		nodes = { { name = "flag", mesh = 0, translation = { 0, 5, 0 }, scale = { 2, 1, 1 } } },
		meshes = { { primitives = { { attributes = { POSITION = 0 }, indices = 1 } } } },
		buffers = { { byteLength = 42, uri = "data:application/octet-stream;base64," .. table.concat(encoded) } },
		bufferViews = { { buffer = 0, byteOffset = 0, byteLength = 36 }, { buffer = 0, byteOffset = 36, byteLength = 6 } },
		accessors = {
			{ bufferView = 0, componentType = 5126, count = 3, type = "VEC3" },
			{ bufferView = 1, componentType = 5123, count = 3, type = "SCALAR" },
		},
	})
end

local SETUP = [==[
local AssetService = game:GetService("AssetService")
local em = AssetService:CreateEditableMesh()
local a, b, c, d = em:AddVertex(Vector3.new(0, 0, 0)), em:AddVertex(Vector3.new(4, 0, 0)),
	em:AddVertex(Vector3.new(0, 6, 0)), em:AddVertex(Vector3.new(0, 0, 2))
em:AddTriangle(a, c, b)
em:AddTriangle(a, b, d)
em:AddTriangle(a, d, c)
em:AddTriangle(b, c, d)
local made = AssetService:CreateMeshPartAsync(Content.fromObject(em))
made.Name, made.Anchored, made.Position = "Made", true, Vector3.new(0, 4, -6)
made.Parent = workspace
made:Clone().Parent = workspace
workspace:FindFirstChild("Made").Name = "First"

local holder = Instance.new("Part")
holder.Name, holder.Anchored, holder.Size, holder.Position = "Holder", true, Vector3.new(1, 1, 1), Vector3.new(-9, 3, 0)
local special = Instance.new("SpecialMesh")
special.MeshType = Enum.MeshType.FileMesh
special.MeshId = "assets/two.obj"
special.Scale = Vector3.new(2, 2, 2)
special.Parent = holder
holder.Parent = workspace

local stand = Instance.new("MeshPart")
stand.Name, stand.Anchored, stand.Size, stand.Position = "Stand", true, Vector3.new(2, 2, 2), Vector3.new(9, 3, 0)
stand:SetAttribute("rbxsim_mesh", "assets/flag.gltf")
stand.Parent = workspace

local inline = Instance.new("Part")
inline.Name, inline.Anchored, inline.Position = "Inline", true, Vector3.new(12, 3, 0)
inline:SetAttribute("rbxsim_mesh", '{"verts":[[0,0,0],[1,0,0],[0,1,0]],"faces":[[0,1,2]]}')
inline.Parent = workspace

local asset = Instance.new("MeshPart")
asset.Name, asset.Anchored, asset.Position = "Asset", true, Vector3.new(15, 3, 0)
asset.Parent = workspace
]==]

local CLIENT = [[
local gui = Instance.new("ScreenGui")
gui.Parent = game.Players.LocalPlayer:WaitForChild("PlayerGui")
local frame = Instance.new("ViewportFrame")
frame.Name, frame.Size = "View", UDim2.fromOffset(200, 200)
local camera = Instance.new("Camera")
camera.CFrame = CFrame.lookAt(Vector3.new(0, 3, 14), Vector3.new(0, 0, 0))
camera.Parent = frame
frame.CurrentCamera = camera
local part = Instance.new("MeshPart")
part.Size, part.Position = Vector3.new(6, 6, 6), Vector3.new(0, 0, 0)
part:SetAttribute("rbxsim_mesh", "assets/two.obj")
part.Parent = frame
frame.Parent = gui
]]

local function project(): (string, () -> ())
	local base = normalize(process.env.TEMP or process.env.TMP or ".")
	local root = `{base}/rbxsim_mesh_{os.time()}_{math.random(1, 1e9)}`
	local files = {
		["default.project.json"] = [[{"name":"MeshSpec","tree":{"$className":"DataModel",
			"Workspace":{"$className":"Workspace","Assets":{"$path":"assets"}},
			"ServerScriptService":{"$className":"ServerScriptService","$path":"server"},
			"ReplicatedFirst":{"$className":"ReplicatedFirst","$path":"client"}}}]],
		["assets/two.obj"] = TWO,
		["assets/two.mtl"] = MTL,
		["assets/flag.gltf"] = gltf(),
		["assets/kept.obj"] = boxObj("kept", "", 1, 1, 1, 0, 0),
		["assets/kept.model.json"] = [[{"className":"MeshPart","properties":{"MeshId":"kept.obj","Size":[3,3,3]}}]],
		["assets/renamed.model.json"] = [[{"className":"MeshPart","properties":{"MeshId":"other.obj","Size":[1,2,3]}}]],
		["assets/other.obj"] = boxObj("other", "", 1, 1, 1, 0, 0),
		["assets/xml.rbxmx"] = [[<roblox version="4"><Item class="MeshPart" referent="A"><Properties>
			<string name="Name">xml</string><Content name="MeshId"><url>sub/deep.obj</url></Content>
			</Properties></Item></roblox>]],
		["assets/sub/deep.obj"] = boxObj("deep", "", 1, 1, 1, 0, 0),
		["server/Setup.server.luau"] = SETUP,
		["client/View.client.luau"] = CLIENT,
	}
	for rel, content in files do
		local full = root .. "/" .. rel
		fs.writeDir((string.match(full, "^(.*)/[^/]+$")))
		fs.writeFile(full, content)
	end
	return root, function()
		pcall(fs.removeDir, root)
	end
end

local function withSim(run: (any, string) -> ())
	local root, cleanup = project()
	local ok, err = pcall(function()
		local sim = SimWorld.boot(root, { players = 1 })
		local good, problem = pcall(function()
			sim:step(0.1)
			run(sim, root)
		end)
		sim:destroy()
		assert(good, problem)
	end)
	cleanup()
	assert(ok, err)
end

local function partsByName(frame): { [string]: any }
	local out = {}
	for _, part in frame.parts do
		out[part.name] = part
	end
	return out
end

local function viewportParts(frame)
	for _, item in frame.gui do
		if item.viewport3d then
			return item.viewport3d.parts
		end
	end
	return {}
end

return function(t)
	t.test("mesh files in a project become MeshParts of their own bounds and colours", function()
		withSim(function(sim, root)
			local errors = sim:getErrors()
			t.eq(#errors, 0, errors[1] and errors[1].text)
			local assets = sim.server.workspace.Assets
			local two = assets.two
			t.eq(two.ClassName, "Model")
			t.vec(two.base.Size, 4, 1, 4)
			t.vec(two.tip.Size, 1, 2, 1)
			t.vec(two.tip.Position, 6, 0, 0)
			t.near(two.base.Color.R, 1)
			t.near(two.tip.Color.B, 1)
			t.eq(two.tip:GetAttribute("rbxsim_submesh"), "tip/blue")
			t.eq(two.tip.MeshId, root .. "/assets/two.obj")
			t.eq(assets.flag.ClassName, "MeshPart")
			t.vec(assets.flag.Size, 4, 3, 0.001)
			t.vec(assets.flag.Position, 2, 6.5, 0)
		end)
	end)

	t.test("model files keep their mesh files from loading twice and resolve them beside themselves", function()
		withSim(function(sim, root)
			local assets = sim.server.workspace.Assets
			local names = {}
			for _, child in assets:GetChildren() do
				table.insert(names, child.Name)
			end
			table.sort(names)
			t.eq(names, { "flag", "kept", "renamed", "sub", "two", "xml" })
			t.eq(assets.kept.MeshId, root .. "/assets/kept.obj")
			t.eq(assets.renamed.MeshId, root .. "/assets/other.obj")
			t.eq(assets.xml.MeshId, root .. "/assets/sub/deep.obj")
		end)
	end)

	t.test("snapshots carry meshes for EditableMesh, SpecialMesh, attributes and inline data", function()
		withSim(function(sim, root)
			local made = sim.server.workspace.First
			t.vec(made.Size, 4, 6, 2)
			t.vec(made.MeshSize, 4, 6, 2)
			sim:setCamera(Vector3.new(0, 8, 30), Vector3.new(0, 3, 0), 60)
			local frame = Snapshot.capture(sim, "server")
			local parts = partsByName(frame)
			t.eq(parts.First.mesh.kind, "EditableMesh")
			t.eq(#parts.First.mesh.faces, 4)
			t.eq(parts.First.visualSize, { 4, 6, 2 })
			t.eq(parts.Made.mesh.kind, "EditableMesh", "a clone keeps its mesh")
			t.eq(parts.Holder.mesh.kind, "FileMesh")
			t.eq(parts.Holder.mesh.file, root .. "/assets/two.obj")
			t.eq(parts.Holder.visualSize, { 17, 4, 8 })
			t.near(parts.Holder.pos[1], -9 + 2.25 * 2)
			t.eq(parts.Stand.mesh.file, root .. "/assets/flag.gltf")
			t.eq(parts.Inline.mesh.kind, "Inline")
			t.eq(parts.Asset.mesh, nil)
			t.eq(parts.tip.mesh.submesh, "tip/blue")

			local json = serde.decode("json", Snapshot.captureJson(sim, "server"))
			local packed = Snapshot.capturePacked(sim, "server")
			local body = string.sub(packed, 1, (string.find(packed, "\n", 1, true)) - 1)
			local details = serde.decode("json", body).parts.details
			local packedMeshes, plainMeshes = {}, {}
			for _, detail in details do
				if detail.mesh then
					table.insert(packedMeshes, serde.encode("json", detail.mesh.kind))
				end
			end
			for _, part in json.parts do
				if part.mesh then
					table.insert(plainMeshes, serde.encode("json", part.mesh.kind))
				end
			end
			table.sort(packedMeshes)
			table.sort(plainMeshes)
			t.eq(packedMeshes, plainMeshes)

			made.Size = Vector3.new(8, 6, 2)
			t.eq(partsByName(serde.decode("json", Snapshot.captureJson(sim, "server"))).First.visualSize, { 8, 6, 2 })
			sim.server.workspace.Stand:SetAttribute("rbxsim_mesh", "assets/two.obj")
			local after = partsByName(serde.decode("json", Snapshot.captureJson(sim, "server")))
			t.eq(after.Stand.mesh.file, root .. "/assets/two.obj")
			t.eq(viewportParts(Snapshot.capture(sim, "client:1"))[1].mesh.kind, "FileMesh")
		end)
	end)

	t.slow("Luau and the renderer agree on every group's bounds", function()
		local root, cleanup = project()
		local ok, err = pcall(function()
			local code = "import json,sys; sys.path.insert(0, sys.argv[1]); import mesh_loader; "
				.. "print(json.dumps([[g.key, g.corners.reshape(-1,3).min(0).tolist(), g.corners.reshape(-1,3).max(0).tolist()]"
				.. " for g in mesh_loader.load_groups(sys.argv[2])]))"
			for _, name in { "assets/two.obj", "assets/flag.gltf" } do
				local result = process.exec("python", { "-c", code, ROOT .. "/renderer", root .. "/" .. name })
				t.ok(result.ok, string.sub(result.stderr, -900))
				local expected = serde.decode("json", result.stdout)
				local groups = MeshLoader.parse(root .. "/" .. name)
				t.eq(#groups, #expected)
				for i, group in groups do
					t.eq(group.key, expected[i][1])
					for axis = 1, 3 do
						t.near(group.min[axis], expected[i][2][axis])
						t.near(group.max[axis], expected[i][3][axis])
					end
				end
			end
		end)
		cleanup()
		assert(ok, err)
	end)

	t.slow("packed and JSON snapshots draw the same mesh picture", function()
		withSim(function(sim, root)
			sim:setCamera(Vector3.new(4, 10, 26), Vector3.new(0, 3, 0), 60)
			local pictures = {}
			for name, content in {
				packed = Snapshot.PACKED .. Snapshot.capturePacked(sim, "client:1"),
				plain = Snapshot.captureJson(sim, "client:1"),
			} do
				local input = `{root}/{name}.snapshot.json`
				fs.writeFile(input, content)
				local result = process.exec("python", { ROOT .. "/renderer/render.py", "--input", input,
					"--png", `{root}/{name}.png`, "--no-telemetry" })
				t.ok(result.ok, string.sub(result.stderr, -900))
				t.eq(result.stderr, "")
				pictures[name] = fs.readFile(`{root}/{name}.png`)
			end
			t.ok(pictures.packed == pictures.plain, "the pictures differ")
		end)
	end)

	t.test("cold-cache CreateMeshPartAsync inside scheduled, isolated, and coroutine.resume threads resolves real bounds", function()
		local root, cleanup = project()
		local ok, err = pcall(function()
			local objSrc = table.concat({
				"v 0 0 0", "v 12 0 0", "v 12 7 0", "v 0 7 0",
				"v 0 0 3", "v 12 0 3", "v 12 7 3", "v 0 7 3",
				"f 1 2 3 4", "f 5 8 7 6",
			}, "\n") .. "\n"
			fs.writeDir(root .. "/uncached")
			local sim = SimWorld.boot(root, { players = 1 })
			fs.writeFile(root .. "/uncached/cold_spawn.obj", objSrc)
			fs.writeFile(root .. "/uncached/cold_co.obj", objSrc)
			fs.writeFile(root .. "/uncached/cold_wrap.obj", objSrc)
			sim:evalServer([[
				_G.coldDone = false
				task.spawn(function()
					local p = game:GetService("AssetService"):CreateMeshPartAsync("uncached/cold_spawn.obj")
					_G.coldSize = p.Size
					_G.coldDone = true
				end)
			]])
			sim:step(1 / 30)
			t.eq(sim:evalServer("return _G.coldDone"), true)
			t.eq(sim:evalServer("return { _G.coldSize.X, _G.coldSize.Y, _G.coldSize.Z }"), { 12, 7, 3 })
			local coOk, coX, coStatus = sim:evalServer([[
				local co = coroutine.create(function()
					return game:GetService("AssetService"):CreateMeshPartAsync("uncached/cold_co.obj").Size.X
				end)
				local ok2, x = coroutine.resume(co)
				return ok2, x, coroutine.status(co)
			]])
			t.eq(coOk, true)
			t.eq(coX, 12)
			t.eq(coStatus, "dead")
			local wrapX = sim:evalServer([[
				local f = coroutine.wrap(function()
					return game:GetService("AssetService"):CreateMeshPartAsync("uncached/cold_wrap.obj").Size.X
				end)
				return f()
			]])
			t.eq(wrapX, 12)
			local frozenOk, wrapCount, missingErr = sim:evalServer([[
				local okMut = pcall(function() coroutine.tag = 1 end)
				local f = coroutine.wrap(function() coroutine.yield(nil, "middle", nil) end)
				local r = table.pack(f())
				local _, msg = pcall(function() return coroutine.wrap() end)
				return not okMut, r.n, tostring(msg)
			]])
			t.eq(frozenOk, true)
			t.eq(wrapCount, 2)
			t.contains(missingErr, "missing argument #1")
			local iso = SimWorld.boot(root, { players = 1, breadcrumbPath = root .. "/crumb.json" })
			fs.writeFile(root .. "/uncached/cold_iso.obj", objSrc)
			local isoX = iso:evalServer([[
				return game:GetService("AssetService"):CreateMeshPartAsync("uncached/cold_iso.obj").Size.X
			]])
			t.eq(isoX, 12)
		end)
		cleanup()
		assert(ok, err)
	end)

	t.test("server EditableMesh edits replicate geometry changes to connected clients", function()
		withSim(function(sim)
			sim:evalServer([[
				local assets = game:GetService("AssetService")
				local em = assets:CreateEditableMesh()
				local v1 = em:AddVertex(Vector3.new(0, 0, 0))
				local v2 = em:AddVertex(Vector3.new(4, 0, 0))
				local v3 = em:AddVertex(Vector3.new(0, 4, 0))
				em:AddTriangle(v1, v2, v3)
				local p = assets:CreateMeshPartAsync(Content.fromObject(em))
				p.Name = "LiveEditable"
				p.Anchored = true
				p.Parent = workspace
				_G.liveEm = em
			]])
			sim:step(1 / 30)
			local function widthOf(view)
				local snap = Snapshot.capture(sim, view)
				for _, part in snap.parts do
					if part.name == "LiveEditable" then
						return part.visualSize and part.visualSize[1] or part.size[1]
					end
				end
				return nil
			end
			t.eq(widthOf("server"), 4)
			t.eq(widthOf("client:1"), 4)
			sim:evalServer("_G.liveEm:SetPosition(2, Vector3.new(8, 0, 0))")
			sim:step(1 / 30)
			t.eq(widthOf("server"), 8)
			t.eq(widthOf("client:1"), 8)
		end)
	end)

	t.slow("rbxsim import-mesh writes a model and reports it", function()
		local root, cleanup = project()
		local ok, err = pcall(function()
			local result = process.exec("lune", { "run", ROOT .. "/src/cli.luau", "--", "import-mesh",
				"assets/two.obj", "--out", "out/two.model.json", "--scale", "2", "--anchored" }, { cwd = root })
			t.ok(result.ok, result.stdout .. result.stderr)
			local summary = serde.decode("json", result.stdout)
			t.eq(summary.parts, 2)
			t.eq(summary.triangles, 24)
			local model = serde.decode("json", fs.readFile(root .. "/out/two.model.json"))
			t.eq(model.children[2].properties.Size, { 2, 4, 2 })
		end)
		cleanup()
		assert(ok, err)
	end)
end
