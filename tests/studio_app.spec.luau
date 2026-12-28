local fs = require("@lune/fs")
local net = require("@lune/net")
local process = require("@lune/process")
local serde = require("@lune/serde")
local Instance = require("../src/core/Instance")
local D = require("../src/core/Datatypes")
local SimWorld = require("../src/engine/SimWorld")
local Server = require("../src/visual/Server")

local function fixture(t, options, run)
	local dir = (process.env.TEMP or process.env.TMP or "/tmp"):gsub("\\", "/")
		.. "/rbxsim-studio-" .. os.time() .. "-" .. math.random(1, 1e9)
	fs.writeDir(dir .. "/_preview")
	fs.writeFile(dir .. "/default.project.json", [[{"name":"Workbench","tree":{"$className":"DataModel"}}]])
	local sim = SimWorld.boot(dir, { players = 1 })
	local handle = Server.start(sim, options)
	local function request(path, body, status)
		local response = net.request({
			url = handle.url .. "/api/" .. path,
			method = if body == nil then "GET" else "POST",
			headers = { ["Content-Type"] = "application/json" },
			body = if body then serde.encode("json", body) else nil,
		})
		t.eq(response.statusCode, status or 200, path .. " " .. response.body:sub(1, 200))
		if response.headers["content-type"] == "image/png" then return response.body end
		return serde.decode("json", response.body)
	end
	local ok, err = pcall(run, request, sim, dir)
	handle.stop()
	sim:destroy()
	fs.removeDir(dir)
	if not ok then error(err, 0) end
end

return function(t)
	t.test("Studio capabilities distinguish serve and optional callbacks", function()
		fixture(t, {}, function(request, _, dir)
			local caps = request("capabilities")
			t.eq(caps.mode, "serve")
			t.eq(caps.project, "Workbench")
			t.ok(type(caps.version) == "string" and caps.version ~= "")
			t.eq(caps.features, { lighting = true, animations = true, pbr = true, importMesh = false, export = false })
			request("export", { kind = "png" }, 400)
			fs.writeFile(dir .. "/scene.obj", "")
			request("import-mesh", { path = dir .. "/scene.obj" }, 400)
		end)
	end)

	t.test("Studio lighting applies complete validated edits to a paused server and client", function()
		fixture(t, {}, function(request, sim)
			local result = request("lighting", {
				ClockTime = 17.2, GlobalShadows = false, Brightness = 3, ExposureCompensation = 0.4,
				ShadowSoftness = 0.6, GeographicLatitude = -30, Ambient = { 0.2, 0.3, 0.4 },
				OutdoorAmbient = { 0.4, 0.2, 0.1 }, FogStart = 20, FogEnd = 500, FogColor = { 1, 0, 0 },
				Atmosphere = { Density = 0.45, Offset = -0.2, Glare = 2, Haze = 1, Color = { 1, 1, 1 }, Decay = { 0, 0, 0 } },
				BloomEffect = { Enabled = true, Intensity = 0.8, Size = 30, Threshold = 0.9 },
				ColorCorrectionEffect = { Enabled = true, Brightness = 0.2, Contrast = 0.1, Saturation = -0.2, TintColor = { 0, 1, 0 } },
				SunRaysEffect = { Enabled = true, Intensity = 0.1, Spread = 0.8 },
				Sky = { CelestialBodiesShown = false, StarCount = 1300 },
			})
			t.ok(result.ok)
			local light = sim.server.services.Lighting
			local atmosphere, bloom = light.Atmosphere, light.BloomEffect
			for _, l in { light, sim.clients[1].services.Lighting } do
				t.near(l.ClockTime, 17.2)
				t.eq(l.GlobalShadows, false)
				t.near(l.Ambient.G, 0.3)
				t.near(l.Atmosphere.Density, 0.45)
				t.near(l.BloomEffect.Intensity, 0.8)
				t.eq(l.ColorCorrectionEffect.TintColor.G, 1)
				t.near(l.SunRaysEffect.Spread, 0.8)
				t.eq(l.Sky.StarCount, 1300)
			end
			request("lighting", { Atmosphere = { Density = 0.2 }, BloomEffect = { Enabled = false } })
			t.eq(light.Atmosphere, atmosphere)
			t.eq(light.BloomEffect, bloom)
			t.near(sim.clients[1].services.Lighting.Atmosphere.Density, 0.2)
			t.eq(sim.clients[1].services.Lighting.BloomEffect.Enabled, false)
			for _, bad in { {}, { ClockTime = 25 }, { ClockTime = "noon" }, { Brightness = -1 }, { Ambient = { 0, 1 } },
				{ GlobalShadows = 1 }, { Sky = {} }, { ClockTime = 6, Atmosphere = { Density = "bad" } }, { ClassName = "Part" } } do
				request("lighting", bad, 400)
			end
			t.near(light.ClockTime, 17.2)
		end)
	end)

	t.test("Studio joint and track inspection resolves client rigs and runs a terrain audit", function()
		fixture(t, {}, function(request, sim)
			local client = sim.clients[1]
			local function add(class, parent)
				local obj = Instance.new(class, client.ctx)
				obj.Parent = parent
				return obj
			end
			local rig = add("Model", client.workspace)
			rig.Name = "ClientRig"
			local a, b = add("Part", rig), add("Part", rig)
			a.Name, b.Name, a.Anchored, b.Anchored = "Root", "Tip", true, true
			local motor = add("Motor6D", a)
			motor.Part0, motor.Part1 = a, b
			motor.Transform = D.CFrame.new(0, 1, 0) * D.CFrame.Angles(math.rad(30), 0, 0)
			local constraint = add("AnimationConstraint", rig)
			constraint.Attachment0 = add("Attachment", a)
			constraint.Attachment1 = add("Attachment", b)
			constraint.Enabled = false
			add("Bone", b)
			local animator = add("Animator", add("AnimationController", rig))
			local anim = add("Animation", rig)
			anim.Name = "InspectClip"
			local track = animator:LoadAnimation(anim)
			track:Play(0, 0.5, 1.5)
			local path = rig:GetFullName()
			local found
			for _, item in request("animations?view=client:1").rigs do
				if item.path == path then found = item end
			end
			t.ok(found)
			local joints = {}
			for _, j in found.joints do joints[j.className] = j end
			t.near(joints.Motor6D.angle, 30)
			t.near(joints.Motor6D.offset[2], 1)
			t.eq(joints.AnimationConstraint.part0, "Root")
			t.eq(joints.AnimationConstraint.enabled, false)
			t.eq(joints.Bone.part0, "Tip")
			t.eq(found.tracks[1].name, "InspectClip")
			t.near(found.tracks[1].speed, 1.5)
			t.ok(found.tracks[1].isPlaying)
			for _, item in request("animations?view=server").rigs do t.ok(item.path ~= path) end
			request("animations?view=client:99", nil, 404)
			request("animations?view=bad", nil, 400)
			local audit = request("anim-audit", { view = "client:1", rigPath = "Player1", terrain = true, preset = "locomotion", frames = 3 })
			t.eq(type(audit.ok), "boolean")
			t.eq(type(audit.issues), "table")
			t.eq(audit.metrics.framesSampled, 3)
			t.ok(audit.metrics.maxFootPenetration ~= nil)
			request("anim-audit", { rigPath = path, view = "server" }, 404)
			request("anim-audit", { rigPath = "UnknownRig" }, 404)
			request("anim-audit", {}, 400)
			request("anim-audit", { rigPath = path, frames = 1.5 }, 400)
		end)
	end)

	t.test("Studio import validates inputs before spawning and replicates the result", function()
		local calls = 0
		fixture(t, {
			mode = "studio",
			onImportMesh = function(sim, input)
				calls += 1
				t.eq(input.anchored, false)
				t.near(input.scale, 2)
				t.eq(input.position, { 1, 2, 3 })
				local model = Instance.new("Model", sim.server.ctx)
				model.Name, model.Parent = "Imported", sim.server.workspace
				return { name = model.Name, parts = 2, triangles = 32, path = input.path }
			end,
		}, function(request, sim, dir)
			local path = dir .. "/scene.OBJ"
			local caps = request("capabilities")
			t.eq(caps.mode, "studio")
			t.ok(caps.features.importMesh)
			request("import-mesh", { path = dir .. "/default.project.json" }, 400)
			request("import-mesh", { path = path }, 404)
			fs.writeFile(path, "o Scene")
			request("import-mesh", { path = path, position = { 1, 2 } }, 400)
			request("import-mesh", { path = path, scale = 0 }, 400)
			request("import-mesh", { path = path, anchored = "yes" }, 400)
			request("import-mesh", { path = path, out = "outside.model.json" }, 400)
			local result = request("import-mesh", { path = path, anchored = false, scale = 2, position = { 1, 2, 3 } })
			t.eq(result, { ok = true, name = "Imported", path = path, parts = 2, triangles = 32 })
			t.ok(sim.clients[1].workspace:FindFirstChild(result.name))
			t.eq(calls, 1)
		end)
	end)

	t.test("Studio mesh geometry is resolved from the requested view and instance", function()
		local meshPath
		fixture(t, {
			mode = "studio",
			onMeshPreview = function(path)
				t.eq(path, meshPath)
				return serde.encode("json", { { key = "Sample/" } })
			end,
		}, function(request, sim, dir)
			meshPath = dir .. "/sample.obj"
			fs.writeFile(meshPath, "o Sample\nv 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n")
			local client = sim.clients[1]
			local part = Instance.new("MeshPart", client.ctx)
			part.MeshId, part.Parent = meshPath, client.workspace
			local id = tostring(part.__simId)
			t.eq(request("mesh-preview?view=client:1&id=" .. id)[1].key, "Sample/")
			request("mesh-preview?view=server&id=" .. id, nil, 404)
			request("mesh-preview?id=../sample.obj", nil, 400)
			request("mesh-preview?file=sample.obj", nil, 400)
		end)
	end)

	t.test("Studio export accepts supported formats and serves only preview PNG basenames", function()
		local calls = 0
		fixture(t, {
			mode = "studio",
			onExport = function(sim, input)
				calls += 1
				if input.kind == "mp4" then error("Encoder failed") end
				t.eq(input.view, "client:1")
				t.vec(input.camera.pos, 2, 3, 4)
				t.vec(input.camera.lookAt, 2, 3, 3)
				return { path = sim.project.root .. "/_preview/frame.png", frames = 4 }
			end,
		}, function(request, _, dir)
			t.ok(request("capabilities").features.export)
			for _, kind in { "png", "map-sheet", "anim-sheet", "viewport-sheet", "vfx-sheet" } do
				local result = request("export", { kind = kind, camera = { pos = { 2, 3, 4 }, look = { 0, 0, -1 } } })
				t.ok(result.ok)
				t.eq(result.kind, kind)
				t.eq(result.frames, 4)
				t.contains(result.path, "/_preview/frame.png")
			end
			t.contains(request("export", { kind = "mp4" }, 500).error, "Encoder failed")
			request("export", { kind = "anim-sheet", follow = "UnknownRig" }, 404)
			for _, bad in { {}, { kind = "jpg" }, { kind = "png", camera = {} }, { kind = "mp4", fps = 0 },
				{ kind = "mp4", fps = 1.5 }, { kind = "png", path = "outside.png" },
				{ kind = "mp4", seconds = -1 }, { kind = "viewport-sheet", view = "server" } } do
				request("export", bad, 400)
			end
			t.eq(calls, 6)
			local png = "\137PNG\r\n\26\n\0\255"
			fs.writeFile(dir .. "/_preview/frame.png", png)
			t.eq(request("preview-file?name=frame.png"), png)
			request("preview-file?name=absent.png", nil, 404)
			for _, bad in { "../frame.png", "..%2Fframe.png", "..%5Cframe.png", "C%3Aframe.png", "nested/frame.png", "frame.json" } do
				request("preview-file?name=" .. bad, nil, 400)
			end
		end)
	end)

	t.test("Studio launcher dry run describes the local window without opening a browser", function()
		local root = (debug.info(1, "s"):gsub("\\", "/"):match("^(.*)/tests/") or ".")
		local url = "http://127.0.0.1:9999/"
		local result = process.exec("python", { root .. "/tools/launch_studio_app.py", "--dry-run", url })
		t.ok(result.ok, result.stderr)
		local data = serde.decode("json", result.stdout)
		t.eq(data.url, url)
		t.ok(type(data.browser) == "string" and type(data.command) == "table")
		if data.browser ~= "default" then
			t.eq(data.command, { data.browser, "--app=" .. url, "--window-size=1440,900" })
		end
	end)
end
