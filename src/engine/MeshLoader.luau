--!nonstrict
local fs = require("@lune/fs")
local serde = require("@lune/serde")
local r = require("@lune/roblox")
local D = require("../core/Datatypes")
local Instance = require("../core/Instance")

local V, CF = D.Vector3, D.CFrame
local MeshLoader = {}

local PRIORITY = { glb = 3, gltf = 2, obj = 1 }
local TEXTURES = { png = true, jpg = true, jpeg = true, webp = true }
local TEXTURE_FIELDS = {
	MeshPart = { "TextureID" },
	SpecialMesh = { "TextureId" },
	SurfaceAppearance = { "ColorMap", "NormalMap", "MetalnessMap", "RoughnessMap" },
}

local function extension(path: string): string
	return string.lower(string.match(path, "%.(%w+)$") or "")
end

function MeshLoader.isMeshPath(path: any): boolean
	return type(path) == "string" and PRIORITY[extension(path)] ~= nil
end

function MeshLoader.shadowed(item: string, names: { [string]: boolean }, read: (string) -> string?): boolean
	local stem = string.match(item, "^(.*)%.%w+$")
	if names[stem .. ".model.json"] or names[stem .. ".rbxmx"] or names[stem .. ".rbxm"] then
		return true
	end
	for other, priority in PRIORITY do
		if priority > PRIORITY[extension(item)] and names[stem .. "." .. other] then
			return true
		end
	end
	for other in names do
		if string.match(other, "%.model%.json$") or string.match(other, "%.rbxmx$") then
			local text = read(other)
			if text and (string.find(text, '"' .. item .. '"', 1, true) or string.find(text, ">" .. item .. "<", 1, true)) then
				return true
			end
		end
	end
	return false
end

local function directory(path: string): string
	return string.match(path, "^(.*)/[^/]*$") or "."
end

local function isAbsolute(path: string): boolean
	return string.match(path, "^%a:/") ~= nil or string.sub(path, 1, 1) == "/"
end

local function beside(dir: string, reference: string): string?
	reference = string.gsub(string.gsub(reference, "\\", "/"), "%%20", " ")
	if isAbsolute(reference) or string.find("/" .. reference .. "/", "/../", 1, true) then
		return nil
	end
	return dir .. "/" .. reference
end

local function toSrgb(c: number): number
	c = math.clamp(c, 0, 1)
	return if c <= 0.0031308 then c * 12.92 else 1.055 * c ^ (1 / 2.4) - 0.055
end

local function newGroup(groups, byKey, object: string, material: string, color)
	local key = object .. "/" .. material
	local group = byKey[key]
	if not group then
		group = { key = key, object = object, material = material, color = color,
			min = { math.huge, math.huge, math.huge }, max = { -math.huge, -math.huge, -math.huge } }
		byKey[key] = group
		table.insert(groups, group)
	end
	return group
end

local function grow(group, x: number, y: number, z: number)
	local lo, hi = group.min, group.max
	if x < lo[1] then lo[1] = x end
	if y < lo[2] then lo[2] = y end
	if z < lo[3] then lo[3] = z end
	if x > hi[1] then hi[1] = x end
	if y > hi[2] then hi[2] = y end
	if z > hi[3] then hi[3] = z end
end

local function readMtl(path: string, colors)
	local name, linear = nil, false
	for line in string.gmatch(fs.readFile(path), "[^\r\n]+") do
		local tag, rest = string.match(line, "^%s*(%S+)%s*(.-)%s*$")
		if not tag then
			continue
		elseif string.sub(tag, 1, 1) == "#" then
			linear = linear or string.find(line, "Blender", 1, true) ~= nil
		elseif tag == "newmtl" then
			name = rest
		elseif tag == "map_Kd" and name and not colors[name] then
			colors[name] = { 1, 1, 1 }
		elseif tag == "Kd" and name then
			local r, g, b = string.match(rest, "^(%S+)%s+(%S+)%s+(%S+)")
			if r then
				r, g, b = tonumber(r), tonumber(g), tonumber(b)
				colors[name] = if linear then { toSrgb(r), toSrgb(g), toSrgb(b) } else { r, g, b }
			end
		end
	end
end

local function parseObj(path: string)
	local xs, ys, zs, tints = {}, {}, {}, {}
	local materials, groups, byKey = {}, {}, {}
	local object = string.match(path, "([^/]+)%.%w+$")
	local material = ""
	for line in string.gmatch(fs.readFile(path), "[^\r\n]+") do
		local tag, rest = string.match(line, "^%s*(%S+)%s*(.-)%s*$")
		if tag == "v" then
			local x, y, z, tail = string.match(rest, "^(%S+)%s+(%S+)%s+(%S+)(.*)$")
			table.insert(xs, tonumber(x))
			table.insert(ys, tonumber(y))
			table.insert(zs, tonumber(z))
			local r, g, b = string.match(tail, "^%s+(%S+)%s+(%S+)%s+(%S+)")
			if r then tints[#xs] = { tonumber(r), tonumber(g), tonumber(b) } end
		elseif tag == "f" then
			local corners = {}
			for word in string.gmatch(rest, "%S+") do
				local v = tonumber(string.match(word, "^-?%d+"))
				if v < 0 then v = #xs + 1 + v end
				assert(xs[v], `{path}: face refers to vertex {word} which does not exist`)
				table.insert(corners, v)
			end
			if #corners >= 3 then
				local group = newGroup(groups, byKey, object, material, materials[material])
				for _, v in corners do
					grow(group, xs[v], ys[v], zs[v])
					local tint = tints[v]
					if tint then
						local sum = group.tint or { 0, 0, 0, 0 }
						sum[1] += tint[1]
						sum[2] += tint[2]
						sum[3] += tint[3]
						sum[4] += 1
						group.tint = sum
					end
				end
			end
		elseif (tag == "o" or tag == "g") and rest ~= "" then
			object = rest
		elseif tag == "usemtl" and rest ~= "" then
			material = rest
		elseif tag == "mtllib" and rest ~= "" then
			local library = beside(directory(path), rest)
			if library and fs.isFile(library) then
				readMtl(library, materials)
			end
		end
	end
	for _, group in groups do
		local sum = group.tint
		if sum then
			group.color = { sum[1] / sum[4], sum[2] / sum[4], sum[3] / sum[4] }
		end
	end
	return groups
end

local function decodeBase64(text: string): buffer
	local values = {}
	local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	for i = 1, 64 do values[string.byte(alphabet, i)] = i - 1 end
	local out = buffer.create(#text * 3 // 4 + 3)
	local bits, held, n = 0, 0, 0
	for i = 1, #text do
		local value = values[string.byte(text, i)]
		if value then
			held = bit32.band(held * 64 + value, 0xFFFFFF)
			bits += 6
			if bits >= 8 then
				bits -= 8
				buffer.writeu8(out, n, bit32.band(bit32.rshift(held, bits), 0xFF))
				n += 1
			end
		end
	end
	local exact = buffer.create(n)
	buffer.copy(exact, 0, out, 0, n)
	return exact
end

local readers = {
	[5120] = { 1, buffer.readi8, 127 },
	[5121] = { 1, buffer.readu8, 255 },
	[5122] = { 2, buffer.readi16, 32767 },
	[5123] = { 2, buffer.readu16, 65535 },
	[5125] = { 4, buffer.readu32, 4294967295 },
	[5126] = { 4, buffer.readf32, 1 },
}

local function readGltf(path: string)
	local data = fs.readFile(path)
	local json, binary = data, nil
	if string.sub(data, 1, 4) == "glTF" then
		local raw = buffer.fromstring(data)
		local at = 12
		json = nil
		while at + 8 <= #data do
			local size, kind = buffer.readu32(raw, at), buffer.readu32(raw, at + 4)
			if kind == 0x4E4F534A then
				json = buffer.readstring(raw, at + 8, size)
			elseif kind == 0x004E4942 and not binary then
				binary = buffer.create(size)
				buffer.copy(binary, 0, raw, at + 8, size)
			end
			at += 8 + size
		end
		assert(json, `{path}: GLB without a JSON chunk`)
	elseif string.sub(data, 1, 3) == "\239\187\191" then
		json = string.sub(data, 4)
	end
	local document = serde.decode("json", json)
	local buffers = {}
	for i, entry in document.buffers or {} do
		local uri = entry.uri
		if not uri then
			buffers[i] = binary or buffer.create(0)
		elseif string.sub(uri, 1, 5) == "data:" then
			buffers[i] = decodeBase64(string.sub(uri, (string.find(uri, ",", 1, true)) + 1))
		else
			local file = assert(beside(directory(path), uri), `{path}: {uri} lies outside the model's folder`)
			buffers[i] = buffer.fromstring(fs.readFile(file))
		end
	end
	return document, buffers
end

local function accessorReader(document, buffers, number: number)
	local accessor = document.accessors[number + 1]
	assert(not accessor.sparse, "sparse glTF accessors are not supported")
	local kind = readers[accessor.componentType]
	local width = if accessor.type == "VEC3" then 3 elseif accessor.type == "SCALAR" then 1 else 4
	local view = document.bufferViews[(accessor.bufferView or -1) + 1]
	if not view then
		return function() return 0 end, accessor.count
	end
	local data = buffers[view.buffer + 1]
	local start = (view.byteOffset or 0) + (accessor.byteOffset or 0)
	local stride = view.byteStride or kind[1] * width
	local scale = if accessor.normalized and accessor.componentType ~= 5126 then 1 / kind[3] else 1
	return function(element: number, component: number): number
		return kind[2](data, start + element * stride + component * kind[1]) * scale
	end, accessor.count
end

local function nodeMatrix(node)
	local m = node.matrix
	if m then
		return { m[1], m[5], m[9], m[13], m[2], m[6], m[10], m[14], m[3], m[7], m[11], m[15] }
	end
	local q, s, t = node.rotation or { 0, 0, 0, 1 }, node.scale or { 1, 1, 1 }, node.translation or { 0, 0, 0 }
	local x, y, z, w = q[1], q[2], q[3], q[4]
	return {
		(1 - 2 * (y * y + z * z)) * s[1], 2 * (x * y - z * w) * s[2], 2 * (x * z + y * w) * s[3], t[1],
		2 * (x * y + z * w) * s[1], (1 - 2 * (x * x + z * z)) * s[2], 2 * (y * z - x * w) * s[3], t[2],
		2 * (x * z - y * w) * s[1], 2 * (y * z + x * w) * s[2], (1 - 2 * (x * x + y * y)) * s[3], t[3],
	}
end

local function multiply(a, b)
	local out = {}
	for row = 0, 2 do
		for col = 1, 4 do
			local sum = a[row * 4 + 1] * b[col] + a[row * 4 + 2] * b[4 + col] + a[row * 4 + 3] * b[8 + col]
			out[row * 4 + col] = if col == 4 then sum + a[row * 4 + 4] else sum
		end
	end
	return out
end

local function parseGltf(path: string)
	local document, buffers = readGltf(path)
	local nodes = document.nodes or {}
	local roots
	if document.scenes then
		roots = document.scenes[(document.scene or 0) + 1].nodes or {}
	else
		local children = {}
		for _, node in nodes do
			for _, child in node.children or {} do children[child] = true end
		end
		roots = {}
		for i = 0, #nodes - 1 do
			if not children[i] then table.insert(roots, i) end
		end
	end
	local groups, byKey = {}, {}
	local function addMesh(node, number, m)
		local mesh = document.meshes[node.mesh + 1]
		local object = node.name or mesh.name or ("node" .. number)
		for _, primitive in mesh.primitives or {} do
			local mode, attributes = primitive.mode or 4, primitive.attributes or {}
			if (mode ~= 4 and mode ~= 5 and mode ~= 6) or not attributes.POSITION then
				continue
			end
			assert(not (primitive.extensions or {}).KHR_draco_mesh_compression,
				`{path}: Draco compressed meshes are not supported`)
			local read, count = accessorReader(document, buffers, attributes.POSITION)
			local index, used = nil, count
			if primitive.indices then
				index, used = accessorReader(document, buffers, primitive.indices)
			end
			if mode == 4 then used -= used % 3 end
			if used < 3 then continue end
			local material = if primitive.material then document.materials[primitive.material + 1] else nil
			local label, color = "", nil
			if material then
				label = material.name or ("material" .. primitive.material)
				local factor = (material.pbrMetallicRoughness or {}).baseColorFactor
				color = if factor then { toSrgb(factor[1]), toSrgb(factor[2]), toSrgb(factor[3]) } else { 1, 1, 1 }
			end
			local group = newGroup(groups, byKey, object, label, color)
			local tint = if attributes.COLOR_0 then accessorReader(document, buffers, attributes.COLOR_0) else nil
			local factor = material and (material.pbrMetallicRoughness or {}).baseColorFactor or { 1, 1, 1 }
			local red, green, blue = 0, 0, 0
			for i = 0, used - 1 do
				local v = if index then index(i, 0) else i
				assert(v >= 0 and v < count, `{path}: face index out of range`)
				local x, y, z = read(v, 0), read(v, 1), read(v, 2)
				grow(group, m[1] * x + m[2] * y + m[3] * z + m[4], m[5] * x + m[6] * y + m[7] * z + m[8],
					m[9] * x + m[10] * y + m[11] * z + m[12])
				if tint then
					red += toSrgb(tint(v, 0) * factor[1])
					green += toSrgb(tint(v, 1) * factor[2])
					blue += toSrgb(tint(v, 2) * factor[3])
				end
			end
			if tint then
				group.color = { red / used, green / used, blue / used }
			end
		end
	end
	local function visit(number, parent, depth)
		assert(depth <= 64, `{path}: glTF node tree is too deep or has a cycle`)
		local node = nodes[number + 1]
		local matrix = if parent then multiply(parent, nodeMatrix(node)) else nodeMatrix(node)
		if node.mesh then
			addMesh(node, number, matrix)
		end
		for _, child in node.children or {} do
			visit(child, matrix, depth + 1)
		end
	end
	for _, root in roots do
		visit(root, nil, 0)
	end
	return groups
end

local cache = {}

local parsedCache: { [string]: any } = {}
local parseUncached

function MeshLoader.parse(path: string)
	local groups = parseUncached(path)
	parsedCache[path] = groups
	return groups
end

function parseUncached(path: string): { any }
	local modified = fs.metadata(path).modifiedAt
	local stamp = if modified then modified.unixTimestampMillis else 0
	local hit = cache[path]
	if hit and hit.stamp == stamp then
		return hit.groups
	end
	local groups = if extension(path) == "obj" then parseObj(path) else parseGltf(path)
	assert(#groups > 0, `{path}: no triangles`)
	cache[path] = { stamp = stamp, groups = groups }
	return groups
end

local function select(groups, submesh: string?): { any }
	if not submesh or submesh == "" then
		return groups
	end
	local chosen = {}
	for _, group in groups do
		if group.key == submesh then table.insert(chosen, group) end
	end
	if #chosen == 0 then
		for _, group in groups do
			if group.object == submesh then table.insert(chosen, group) end
		end
	end
	return chosen
end

local function union(groups): (any, any)
	local total = { min = { math.huge, math.huge, math.huge }, max = { -math.huge, -math.huge, -math.huge } }
	for _, group in groups do
		grow(total, table.unpack(group.min))
		grow(total, table.unpack(group.max))
	end
	local lo, hi = V.new(table.unpack(total.min)), V.new(table.unpack(total.max))
	return (lo + hi) * 0.5, hi - lo
end

local function atLeast(size)
	return V.new(math.max(size.X, 0.001), math.max(size.Y, 0.001), math.max(size.Z, 0.001))
end

local function meshPart(ctx, name: string, path: string, group)
	local part = Instance.new("MeshPart", ctx)
	part.Name = name
	local center, size = union({ group })
	part.Size = atLeast(size)
	part.CFrame = D.CFrame.new(center)
	if group.color then
		part.Color = r.Color3.new(table.unpack(group.color))
	end
	part.Anchored = true
	part:_rawSet("MeshSize", atLeast(size), true)
	part:_rawSet("MeshId", path, true)
	part:SetAttribute("rbxsim_mesh", path)
	part:SetAttribute("rbxsim_submesh", group.key)
	return part
end

function MeshLoader.build(ctx: any, parent: any, name: string, path: string)
	local groups = MeshLoader.parse(path)
	if #groups == 1 then
		local part = meshPart(ctx, name, path, groups[1])
		part.Parent = parent
		return part
	end
	local model = Instance.new("Model", ctx)
	model.Name = name
	model.WorldPivot = CF.identity
	local used = {}
	for _, group in groups do
		used[group.object] = (used[group.object] or 0) + 1
	end
	for _, group in groups do
		local label = if used[group.object] > 1 then group.object .. "_" .. group.material else group.object
		meshPart(ctx, label, path, group).Parent = model
	end
	model.Parent = parent
	return model
end

function MeshLoader.anchor(obj: any, dir: string)
	local class = obj.ClassName
	if class == "Model" and not rawget(obj, "__pivotSet") then
		local pivot = obj:_rawGet("WorldPivotData")
		if pivot then obj:_rawSet("WorldPivot", pivot, true) end
	end
	local fields = TEXTURE_FIELDS[class]
	if fields then
		for _, key in fields do
			local ref = obj:_rawGet(key)
			if not ref or ref == "" then
				local content = obj:_rawGet(if key == "TextureID" then "TextureContent" else key .. "Content")
				if content and D.typeof(content) == "Content" then ref = content.Uri end
			end
			if type(ref) == "string" and TEXTURES[extension(ref)] and not string.find(ref, "://", 1, true) then
				local path = if isAbsolute(ref) then ref else beside(dir, ref)
				if path and fs.isFile(path) then obj:_rawSet(key, path, true) end
			end
		end
	end
	if class ~= "MeshPart" and class ~= "SpecialMesh" and obj:GetAttribute("rbxsim_mesh") == nil then
		return
	end
	local function absolute(reference)
		if not MeshLoader.isMeshPath(reference) or string.find(reference, "://", 1, true) then
			return nil
		end
		local path = beside(dir, reference)
		return if path and fs.isFile(path) then path else nil
	end
	if class == "MeshPart" or class == "SpecialMesh" then
		local path = absolute(obj:_rawGet("MeshId"))
		if path then obj:_rawSet("MeshId", path, true) end
	end
	local path = absolute(obj:GetAttribute("rbxsim_mesh"))
	if path then obj:SetAttribute("rbxsim_mesh", path) end
end

local function projectOf(ctx: any): (string?, any)
	if not ctx then return nil, nil end
	local server = ctx.world and ctx.world.server and ctx.world.server.ctx
	return ctx.projectRoot or (server and server.projectRoot), ctx.meshOverlays or (server and server.meshOverlays)
end

local function localPath(reference: any, projectRoot: string?, overlays: any?, extensions): string?
	if type(reference) ~= "string" then return nil end
	local path = string.gsub(reference, "\\", "/")
	if string.sub(path, 1, 7) == "file://" then
		path = string.gsub(string.sub(path, 8), "^/(%a:)", "%1")
		path = string.gsub(path, "%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
	end
	if not extensions[extension(path)] or string.find(path, "://", 1, true) or string.find(path, "\0", 1, true) then
		return nil
	end
	if not isAbsolute(path) then
		if not projectRoot then return nil end
		path = string.gsub(projectRoot, "\\", "/"):gsub("/$", "") .. "/" .. string.gsub(path, "^%./", "")
	end
	return (overlays and overlays[string.lower(path)]) or path
end

function MeshLoader.resolve(reference: any, projectRoot: string?, overlays: any?): string?
	local path = localPath(reference, projectRoot, overlays, PRIORITY)
	if not path then return nil end
	return if fs.isFile(path) then path else nil
end

function MeshLoader.resolveTexture(reference: any, projectRoot: string?, overlays: any?, scheduler: any?): string?
	local path = localPath(reference, projectRoot, overlays, TEXTURES)
	if not path then return nil end
	local exists = if scheduler and scheduler.running > 0 then scheduler:hostCall(fs.isFile, path) else fs.isFile(path)
	return if exists then path else nil
end

function MeshLoader.snapshotTexture(inst: any, reference: any): string?
	if type(reference) ~= "string" or reference == "" then return nil end
	local ctx = rawget(inst, "__ctx")
	local root, overlays = projectOf(ctx)
	local project = ctx and ctx.world and ctx.world.project
	if root and project and project.overlayResolution then
		if not project.textureOverlays then
			local textures = {}
			for _, entry in project.overlayResolution.files do
				if entry.inProject and TEXTURES[extension(entry.logicalPath)] then
					textures[string.lower(root .. "/" .. entry.logicalPath)] = entry.physicalPath
				end
			end
			project.textureOverlays = textures
		end
		overlays = project.textureOverlays
	end
	return MeshLoader.resolveTexture(reference, root, overlays, ctx and ctx.scheduler)
end

local function editableData(editable: any)
	local verts, faces, slot = {}, {}, {}
	local lo, hi = { math.huge, math.huge, math.huge }, { -math.huge, -math.huge, -math.huge }
	local bounds = { min = lo, max = hi }
	for _, face in editable.faces or {} do
		local corners = {}
		for i = 1, 3 do
			local id = face[i]
			local position = editable.vertices[id]
			if not position then break end
			if not slot[id] then
				table.insert(verts, { position.X, position.Y, position.Z })
				slot[id] = #verts - 1
				grow(bounds, position.X, position.Y, position.Z)
			end
			corners[i] = slot[id]
		end
		if #corners == 3 then table.insert(faces, corners) end
	end
	if #faces == 0 then return nil end
	local min, max = V.new(table.unpack(lo)), V.new(table.unpack(hi))
	return verts, faces, (min + max) * 0.5, max - min
end

function MeshLoader.adopt(part: any, editable: any?)
	local center, size
	if editable and editable.ClassName == "EditableMesh" then
		local verts, _, c, s = editableData(editable)
		if verts then center, size = c, s end
	else
		local ctx = rawget(part, "__ctx")
		local root, overlays = projectOf(ctx)
		local ref = part:_rawGet("MeshId")
		local function loadBounds()
			local path = MeshLoader.resolve(ref, root, overlays)
			if path then
				return { union(MeshLoader.parse(path)) }
			end
			return nil
		end
		local result
		local inScheduler = ctx and ctx.scheduler and ctx.scheduler.running and ctx.scheduler.running > 0
		if inScheduler then
			if type(ref) == "string" and MeshLoader.isMeshPath(ref) then
				local p = localPath(ref, root, overlays, PRIORITY)
				local cached = parsedCache[p]
				if cached then
					center, size = union(cached)
				elseif type(ctx.scheduler.hostCall) == "function" then
					result = ctx.scheduler:hostCall(loadBounds)
				end
			end
		else
			result = loadBounds()
		end
		if result then
			center, size = result[1], result[2]
		end
	end
	if not size then return end
	part.__meshBounds = { center = center, size = size }
	part.Size = atLeast(size)
	part:_rawSet("MeshSize", atLeast(size), true)
end

local function ratio(a: number, b: number): number
	return if b > 1e-9 then a / b else 1
end

local function fileSnapshot(inst, projectRoot, special, attributes, named)
	local root, overlays = projectOf(rawget(inst, "__ctx"))
	root = projectRoot or root
	local holder = special or inst
	local path = MeshLoader.resolve(holder:_rawGet("MeshId"), root, overlays) or MeshLoader.resolve(named, root, overlays)
	if not path then
		if type(named) == "string" and string.sub(named, 1, 1) == "{" then
			local ok, data = pcall(serde.decode, "json", named)
			if ok and type(data) == "table" and data.verts and data.faces then
				return { kind = "Inline", verts = data.verts, faces = data.faces, faceColors = data.faceColors }
			end
		end
		return nil
	end
	local ok, groups = pcall(MeshLoader.parse, path)
	local submesh = attributes and attributes.rbxsim_submesh
	local chosen = if ok then select(groups, submesh) else {}
	if #chosen == 0 then
		submesh, chosen = nil, if ok then groups else {}
	end
	local entry = { kind = "FileMesh", file = path, submesh = submesh }
	if inst:_rawGet("DoubleSided") == true then entry.doubleSided = true end
	if not special or #chosen == 0 then
		return entry
	end
	local scale = special.Scale
	local center, extent = union(chosen)
	entry.scale = { scale.X, scale.Y, scale.Z }
	return entry, V.new(math.abs(extent.X * scale.X), math.abs(extent.Y * scale.Y), math.abs(extent.Z * scale.Z)),
		center * scale + special.Offset
end

function MeshLoader.snapshotMesh(inst: any, size: any, projectRoot: string?, special: any?): (any, any, any)
	local attributes = rawget(inst, "__attributes")
	local named = attributes and attributes.rbxsim_mesh
	local class = rawget(inst, "__className")
	if not (class == "MeshPart" or named or special) then
		return nil
	end
	local editable = rawget(inst, "__contentObject")
	if not special and editable and editable.ClassName == "EditableMesh" then
		local verts, faces, center, extent = editableData(editable)
		if not verts then return nil end
		local entry = { kind = "EditableMesh", verts = verts, faces = faces }
		local created = rawget(inst, "__meshBounds")
		if not created then return entry end
		local scale = V.new(ratio(size.X, created.size.X), ratio(size.Y, created.size.Y), ratio(size.Z, created.size.Z))
		return entry, extent * scale, (center - created.center) * scale
	end
	local ctx = rawget(inst, "__ctx")
	local scheduler = ctx and ctx.scheduler
	if scheduler and scheduler.running > 0 then
		local result = scheduler:hostCall(function()
			return table.pack(fileSnapshot(inst, projectRoot, special, attributes, named))
		end)
		return table.unpack(result, 1, result.n)
	end
	return fileSnapshot(inst, projectRoot, special, attributes, named)
end

return MeshLoader
