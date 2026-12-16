local D = require("../core/Datatypes")
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local r = require("@lune/roblox")
local Instance = require("../core/Instance")
local db = r.getReflectionDatabase()
local Loader = {}

function Loader.normalize(path)
	path = path:gsub("\\", "/")
	local prefix = path:match("^%a:/") or (if path:sub(1, 2) == "//" then "//" else path:match("^/")) or ""
	local parts = {}
	for part in path:sub(#prefix + 1):gmatch("[^/]+") do
		if part == ".." and #parts > 0 and parts[#parts] ~= ".." then
			table.remove(parts)
		elseif part ~= "." then
			table.insert(parts, part)
		end
	end
	if prefix == "" and #parts == 0 then return "." end
	return prefix .. table.concat(parts, "/")
end

local function toAbsolute(path)
	path = path:gsub("\\", "/")
	if not path:match("^%a:/") and path:sub(1, 1) ~= "/" then
		path = process.cwd .. "/" .. path
	end
	return Loader.normalize(path)
end

local function dirname(path)
	local dir = path:match("^(.*)/[^/]+$")
	if dir == "" or (dir and dir:match("^%a:$")) then return dir .. "/" end
	return dir or "."
end

local function pathKey(path)
	return if process.os == "windows" then path:lower() else path
end

local function relativeTo(base, target)
	local b, t = pathKey(base), pathKey(target)
	if b == t then return "" end
	if b == "." then
		if t ~= ".." and t:sub(1, 3) ~= "../" and t:sub(1, 1) ~= "/" and not t:match("^%a:") then return target end
		return nil
	end
	local prefix = if b:sub(-1) == "/" then b else b .. "/"
	if t:sub(1, #prefix) == prefix then
		local relative = target:sub(#prefix + 1)
		if relative ~= ".." and relative:sub(1, 3) ~= "../" then return relative end
	end
	return nil
end
local function sorted(set)
	local names = {}
	for name in set do table.insert(names,name) end
	table.sort(names)
	return names
end

local function assertContained(base, target)
	local b = Loader.normalize(base)
	local t = Loader.normalize(target)
	assert(relativeTo(b, t) ~= nil, "Path escapes project root: " .. tostring(target))
	return t
end

-- Merge physical directories at lookup time so even entirely new overlay subtrees work.
local function filesystem(root, overlays)
	local function candidates(path)
		local normPath = Loader.normalize(path)
		local choices = {normPath}
		local relative = relativeTo(root, normPath)
		if not relative then return choices end
		for _,dir in overlays do
			if pathKey(relative):sub(1,4) == "src/" then
				local c = Loader.normalize(dir.."/"..relative:sub(5))
				if pcall(assertContained, dir, c) then table.insert(choices, c) end
			end
			local c = Loader.normalize(dir.."/"..relative)
			if pcall(assertContained, dir, c) then table.insert(choices, c) end
		end
		return choices
	end
	local files, listings = {}, {}
	local function file(path)
		if files[path] ~= nil then return files[path] or nil end
		local choices = candidates(path)
		for i=#choices,1,-1 do
			if fs.isFile(choices[i]) then
				files[path] = choices[i]
				return choices[i]
			end
		end
		files[path] = false
	end
	local function list(path)
		if listings[path] ~= nil then return listings[path] or nil end
		local entries
		for _,dir in candidates(path) do
			if fs.isDir(dir) then
				entries = entries or {}
				for _,name in fs.readDir(dir) do entries[name]=true end
			end
		end
		if pathKey(path)==pathKey(Loader.normalize(root.."/src")) then
			for _,dir in overlays do
				for _,folder in {"server","client","shared"} do
					if fs.isDir(dir.."/"..folder) then
						entries=entries or {}
						entries[folder]=true
					end
				end
			end
		end
		listings[path] = entries or false
		return entries
	end
	return file,list
end

local descriptors = {}
local function properties(class)
	if descriptors[class] then return descriptors[class] end
	local map,desc = {},db:GetClass(class)
	while desc do
		for k,p in desc.Properties do map[k]=p.Datatype end
		desc = desc.Superclass and db:GetClass(desc.Superclass)
	end
	descriptors[class]=map
	return map
end

-- Lune throws for computed members (Position, AssemblyMass, etc.) on
-- deserialized parts. Resolve the persisted property set once per class.
local hydrationKeys = {}
local function keysFor(obj)
	local name = obj.ClassName
	if hydrationKeys[name] then return hydrationKeys[name] end
	local keys = {}
	local defaults = if name=="Part" then db:GetClass(name).DefaultProperties else nil
	for key,kind in properties(name) do
		if key=="Parent" or key=="Name" or key=="ClassName" or key=="Tags" or key=="Attributes" then continue end
		if defaults and defaults[key]==nil and kind~="Ref" and kind:sub(1,5)~="Enum."
			and key~="CustomPhysicalProperties" then
			continue
		end
		table.insert(keys,key)
	end
	hydrationKeys[name] = keys
	return keys
end

local function decode(value,kind)
	if type(value)=="table" then
		for k,v in value do
			if type(k)=="string" and r[k] then kind,value=k,v break end
		end
	end
	if kind and kind:sub(1,5)=="Enum." and type(value)=="string" then return r.Enum[kind:sub(6)][value] end
	if type(value)~="table" then return value end
	if kind=="UDim2" and type(value[1])=="table" then
		return r.UDim2.new(value[1][1],value[1][2],value[2][1],value[2][2])
	end
	if kind and r[kind] and r[kind].new then return D.fromRoblox(r[kind].new(table.unpack(value))) end
	return value
end

local function metadata(inst,node)
	for k,v in node["$properties"] or node.properties or {} do
		if k~="Tags" then inst[k]=decode(v,properties(inst.ClassName)[k]) end
	end
	for k,v in node["$attributes"] or node.attributes or {} do inst:SetAttribute(k,decode(v)) end
	local tags=node["$collectionService"] or node["$tags"] or node.tags or (node["$properties"] or node.properties or {}).Tags or {}
	for _,tag in tags.tags or tags do inst:AddTag(tag) end
	local ignore=node["$ignoreUnknownInstances"]
	if ignore==nil then ignore=node.ignoreUnknownInstances end
	if ignore~=nil then inst.__ignoreUnknownInstances=ignore end
end

function Loader.load(projectPath, game, ctx, opts)
	opts=opts or {}
	local path=toAbsolute(projectPath)
	if fs.isDir(path) then path=Loader.normalize(path.."/default.project.json") end
	local root=dirname(path)
	local overlays={}
	for _,dir in opts.overlays or {} do table.insert(overlays,toAbsolute(dir)) end
	local file,list=filesystem(root,overlays)
	local result={dataModel=game,projectName=opts.projectName or root:match("[^/]+$"),placeId=game.PlaceId,scripts={},sourceMap={},byPath={}}
	local function source(obj,logical,physical)
		obj.__sourceFile=physical
		obj.__logicalFile=logical
		result.sourceMap[obj]=physical
		result.byPath[logical]=obj
	end
	local function hydrate(roots,parent,logical,physical,rename)
		local mapped,ordered={},{}
		local function build(native,dest)
			local obj
			if dest==game then
				local descriptor=db:GetClass(native.ClassName)
				if descriptor and table.find(descriptor.Tags,"Service") then obj=game:GetService(native.ClassName) end
			end
			if dest==game.Workspace and (native.ClassName=="Camera" or native.ClassName=="Terrain") then
				obj=dest:FindFirstChildOfClass(native.ClassName)
			end
			obj=obj or Instance.new(native.ClassName,ctx)
			obj.Name=native.Name
			obj.Parent=dest
			mapped[native]=obj
			table.insert(ordered,native)
			for _,child in native:GetChildren() do build(child,obj) end
			return obj
		end
		local first
		for _,native in roots do
			local obj=build(native,parent)
			first=first or obj
			if rename and #roots==1 then obj.Name=rename end
		end
		-- Native reference wrappers can differ in identity. Compare using native equality.
		for _,native in ordered do
			local obj=mapped[native]
			for _,key in keysFor(obj) do
				if type(obj:_rawGet(key))=="function" then continue end
				pcall(function()
					local value=native[key]
					if typeof(value)=="Instance" then
						for origin,target in mapped do if origin==value then obj[key]=target break end end
					elseif value~=nil then obj[key]=D.fromRoblox(value) end
				end)
			end
			for k,v in native:GetAttributes() do obj:SetAttribute(k,D.fromRoblox(v)) end
			for _,tag in native:GetTags() do obj:AddTag(tag) end
			if obj:IsA("LuaSourceContainer") then source(obj,logical.."#"..obj:GetFullName(),physical.."#"..obj:GetFullName()) end
		end
		return first
	end

	local function json(filename) return serde.decode("json",fs.readFile(filename)) end
	local function classify(name)
		for suffix,class in {[".server.luau"]="Script",[".client.luau"]="LocalScript",[".server.lua"]="Script",[".client.lua"]="LocalScript"} do
			if name:sub(-#suffix)==suffix then return name:sub(1,-#suffix-1),class end
		end
		local stem,ext=name:match("^(.+)%.(%w+)$")
		return stem,({lua="ModuleScript",luau="ModuleScript",txt="StringValue",json="ModuleScript",rbxm="Model",rbxmx="Model"})[ext]
	end
	local function walk(parent,name,node,logical)
		local children,physical,class,meta,init
		if logical then
			physical=file(logical)
			if not physical then children=list(logical) end
			assert(children or physical,"Missing project path "..logical)
			if children then
				for _,item in sorted(children) do
					local stem,kind=classify(item)
					if stem=="init" and item:match("%.lua[u]?$") then
						init,class=item,kind
						physical=file(logical.."/"..item)
					end
				end
				meta=file(logical.."/init.meta.json")
			else
				local stem,kind=classify(logical)
				class=kind
				if stem then meta=file(stem..".meta.json") end
			end
		end
		local info=if meta then json(meta) else {}
		class=node["$className"] or info.className or class or "Folder"
		local obj
		if physical and physical:match("%.rbxmx?$") then
			obj=hydrate(r.deserializeModel(fs.readFile(physical)),parent,logical,physical,if node["$path"] then name else nil)
			if not obj then return end
		else
			obj=if not parent then game else parent:FindFirstChild(name)
			if not obj and parent==game then
				local descriptor=db:GetClass(name)
				if descriptor and table.find(descriptor.Tags,"Service") then obj=game:GetService(name) end
			end
			if not obj then
				obj=Instance.new(class,ctx)
				obj.Name=name
				obj.Parent=parent
			end
			if physical then
				local contents=fs.readFile(physical)
				if obj:IsA("LuaSourceContainer") then
					if physical:match("%.json$") then
						obj.Source='return game:GetService("HttpService"):JSONDecode('..string.format("%q",contents)..')'
					else obj.Source=contents end
					source(obj,if init then logical.."/"..init else logical,physical)
				elseif obj:IsA("StringValue") then obj.Value=contents end
			end
		end
		metadata(obj,info)
		if children then
			for _,item in sorted(children) do
				if item==init or item:sub(1,1)=="." or item:match("%.meta%.json$") or item:match("%.project%.json$") then continue end
				local sub=logical.."/"..item
				local stem,kind=classify(item)
				if not file(sub) then walk(obj,item,{},sub)
				elseif kind then walk(obj,stem,{},sub) end
			end
		end
		metadata(obj,node)
		for _,key in sorted(node) do
			if key:sub(1,1)=="$" then continue end
			local child=node[key]
			local sub=child["$path"]
			if type(sub)=="table" then sub=sub.optional end
			if sub then sub=assertContained(root, Loader.normalize(root.."/"..sub)) end
			if type(child["$path"])=="table" and not file(sub) and not list(sub) then continue end
			walk(obj,key,child,sub)
		end
	end
	local actual=assert(file(path),"Missing project "..path)
	if path:match("%.rbxlx?$") then
		local place=r.deserializePlace(fs.readFile(actual))
		hydrate(place:GetChildren(),game,path,actual)
		result.projectName=opts.projectName or path:match("([^/]+)%.rbxlx?$")
	else
		local project=json(actual)
		result.projectName=opts.projectName or project.name or result.projectName
		walk(nil,"game",project.tree,project.tree["$path"] and assertContained(root, Loader.normalize(root.."/"..project.tree["$path"])))
		game.PlaceId=opts.placeId or project.placeId or (project.placeIds or {})[1] or game.PlaceId
	end
	result.placeId=game.PlaceId
	for _,obj in game:_rawDescendants() do
		if obj:IsA("LuaSourceContainer") then table.insert(result.scripts,obj) end
	end
	return result
end
return Loader
