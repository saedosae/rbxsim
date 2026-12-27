local D = require("../core/Datatypes")
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local stdio = require("@lune/stdio")
local r = require("@lune/roblox")
local Instance = require("../core/Instance")
local Types = require("../core/Types")
local MeshLoader = require("./MeshLoader")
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

local function mappedPath(root, sub, overlayManifest)
	if type(sub) == "table" then sub = sub.optional end
	if not sub then return nil end
	sub = sub:gsub("\\", "/")
	if sub:match("^%a:/") or sub:sub(1,1) == "/" then
		-- An overlay manifest must never redirect a mapping outside the project.
		return if overlayManifest then assertContained(root, sub) else Loader.normalize(sub)
	end
	return assertContained(root, root.."/"..sub)
end

function Loader.resolveProjectManifest(projectPath)
	local path=toAbsolute(projectPath)
	if fs.isDir(path) then path=Loader.normalize(path.."/default.project.json") end
	return path,dirname(path)
end

function Loader.resolveOverlays(projectPath,overlays)
	local manifest,root=Loader.resolveProjectManifest(projectPath)
	local result={files={},skippedNonProject={},conflicts={},manifest=manifest,root=root}
	local dirs={}
	for _,path in overlays or {} do
		local dir=toAbsolute(path)
		assert(path~="" and (fs.isDir(dir) or fs.isFile(dir)), "overlay path does not exist: "..path)
		table.insert(dirs,dir)
		local candidate=if fs.isDir(dir) then dir.."/"..relativeTo(root,manifest) else dir
		if fs.isFile(candidate) and pathKey(candidate:match("[^/]+$"))==pathKey(relativeTo(root,manifest)) then
			result.manifest=candidate
		end
	end
	if #dirs==0 then return result end
	local roots={}
	local function collect(node)
		local sub=mappedPath(root,node["$path"],result.manifest~=manifest)
		if sub then table.insert(roots,sub) end
		for key,child in node do
			if key:sub(1,1)~="$" and type(child)=="table" then collect(child) end
		end
	end
	if pathKey(manifest):match("%.json$") then collect(serde.decode("json",fs.readFile(result.manifest)).tree) end
	local function mapped(rel)
		local absolute=Loader.normalize(root.."/"..rel)
		if pathKey(absolute)==pathKey(manifest) then return true end
		for _,base in roots do
			if relativeTo(base,absolute)~=nil then return true end
		end
		return false
	end
	local winners={}
	for _,dir in dirs do
		local function visit(path,rel)
			if fs.isDir(path) then
				local names=fs.readDir(path)
				table.sort(names)
				for _,name in names do
					if name:sub(1,1)~="." then visit(path.."/"..name,if rel=="" then name else rel.."/"..name) end
				end
				return
			end
			local canonical=pathKey(rel):sub(1,4)=="src/"
			if not canonical and not mapped(rel) and mapped("src/"..rel) then rel="src/"..rel end
			local entry={logicalPath=rel,physicalPath=path,overlayDir=dir,inProject=mapped(rel)}
			local key=pathKey(rel)
			local old=winners[key]
			if old then
				if old.overlayDir==dir and not canonical and pathKey(relativeTo(dir,old.physicalPath) or ""):sub(1,4)=="src/" then
					entry,old=old,entry
				end
				table.insert(result.conflicts,{logicalPath=rel,winner=entry.physicalPath,loser=old.physicalPath})
			end
			winners[key]=entry
		end
		if fs.isDir(dir) then
			visit(dir,"")
		else
			-- A single-file overlay keeps the project root suffix, preferring an existing
			-- target in the project before falling back to mapped-root or well-known suffixes.
			local rel=dir:match("[^/]+$")
			local existingMatch, mappedMatch = nil, nil
			local suffix=dir
			while suffix:find("/",1,true) do
				suffix=suffix:match("^[^/]*/(.*)$")
				if mapped(suffix) and fs.isFile(root.."/"..suffix) then
					existingMatch = suffix
					break
				elseif mapped("src/"..suffix) and fs.isFile(root.."/src/"..suffix) then
					existingMatch = "src/"..suffix
					break
				elseif not mappedMatch and (mapped(suffix) or mapped("src/"..suffix)) then
					mappedMatch = suffix
				end
			end
			local tail = nil
			for _, seg in { "/src/", "/server/", "/client/", "/shared/" } do
				local pos = nil
				local searchFrom = 1
				while true do
					local found = string.find(dir, seg, searchFrom, true)
					if not found then break end
					pos = found
					searchFrom = found + 1
				end
				if pos then
					tail = string.sub(dir, pos + 1)
					break
				end
			end
			local usableTail = if tail and (mapped(tail) or mapped("src/"..tail)) then tail else nil
			rel = existingMatch or usableTail or mappedMatch or tail or rel
			visit(dir,rel)
		end
	end
	for _,key in sorted(winners) do
		local entry=winners[key]
		table.insert(result.files,entry)
		if not entry.inProject then table.insert(result.skippedNonProject,entry.logicalPath) end
	end
	return result
end

-- Index the winners once, including virtual directories introduced by a patch.
local function filesystem(root,resolution)
	local files,children={},{}
	for _,entry in resolution.files do
		if not entry.inProject then continue end
		local path=Loader.normalize(root.."/"..entry.logicalPath)
		files[pathKey(path)]=entry.physicalPath
		while pathKey(path)~=pathKey(root) do
			local parent,name=dirname(path),path:match("[^/]+$")
			local key=pathKey(parent)
			children[key]=children[key] or {}
			children[key][pathKey(name)]=name
			path=parent
		end
	end
	local function file(path,read,listing)
		local key=pathKey(path)
		if files[key]==nil and listing and not listing[key:match("[^/]+$")] then return nil end
		if files[key]==nil and read and process.os=="windows" then
			local ok,data=pcall(fs.readFile,path)
			if ok then files[key]=path return path,data end
		end
		if files[key]==nil then files[key]=if fs.isFile(path) then path else false end
		return files[key] or nil
	end
	local function list(path)
		local added=children[pathKey(path)]
		local exists=fs.isDir(path)
		if not added and not exists then return nil end
		local entries,seenKeys,nonAscii={},{},false
		if exists then
			for _,name in fs.readDir(path) do
				entries[name]=true
				seenKeys[pathKey(name)]=true
				if name:find("[\128-\255]") then nonAscii=true end
			end
		end
		for key,name in added or {} do
			if not seenKeys[key] then entries[name]=true end
		end
		return sorted(entries),if nonAscii or process.os~="windows" then nil else seenKeys
	end
	return file,list
end

local latestMetrics={}
function Loader.getChunkMetrics() return table.clone(latestMetrics) end

local descriptors = {}
local function properties(class)
	if descriptors[class] then return descriptors[class] end
	local map,desc = {},db:GetClass(class)
	while desc do
		for k,p in desc.Properties do map[k]=p.Datatype end
		desc = desc.Superclass and db:GetClass(desc.Superclass)
	end
	for k,kind in Types.newerProperties(class) do map[k]=kind end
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
local classify
function Loader.load(projectPath, game, ctx, opts)
	opts=opts or {}
	local path,root=Loader.resolveProjectManifest(projectPath)
	local resolution=Loader.resolveOverlays(path,opts.overlays)
	local file,list=filesystem(root,resolution)
	latestMetrics={}
	local result={root=root,overlayResolution=resolution,chunkMetrics=latestMetrics,dataModel=game,projectName=opts.projectName or root:match("[^/]+$"),placeId=game.PlaceId,scripts={},sourceMap={},byPath={}}
	local function source(obj,logical,physical)
		obj.__sourceFile=physical
		obj.__logicalFile=logical
		result.sourceMap[obj]=physical
		result.byPath[logical]=obj
		local code=obj.Source or ""
		local lines,pos=0,0
		repeat
			lines+=1
			pos=code:find("\n",pos+1,true)
		until not pos or pos==#code
		local large=lines>=(opts.chunkLineThreshold or 10000) or #code>=(opts.chunkByteThreshold or 512*1024)
		local topTable=large and (code:find("^return%s*{") or code:find("\nreturn%s*{")
			or code:find("^local%s+[%w_]+%s*=%s*{") or code:find("\nlocal%s+[%w_]+%s*=%s*{"))~=nil
		table.insert(result.chunkMetrics,{logicalPath=logical,physicalPath=physical,bytes=#code,lines=lines,
			large=large,largeTopLevelTable=topTable,
			warning=if large then "Large chunk: isolate large tables in builder functions for Lune 0.10.4 stability" else nil})
	end
	local function readNative(native,key) return native[key] end
	local function writeProperty(obj,key,value) obj:_rawSet(key,value) end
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
				local ok,value=pcall(readNative,native,key)
				if not ok or value==nil then continue end
				if typeof(value)=="Instance" then
					local target
					for origin,copy in mapped do if origin==value then target=copy break end end
					value=target
				end
				-- Values from a model file are already typed, so skip the script-assignment checks.
				if value~=nil then pcall(writeProperty,obj,key,value) end
			end
			for k,v in native:GetAttributes() do obj:SetAttribute(k,D.fromRoblox(v)) end
			for _,tag in native:GetTags() do obj:AddTag(tag) end
			if obj.ClassName=="MeshPart" then
				local ok,uri=pcall(function() return native.MeshContent.Uri end)
				if ok and MeshLoader.isMeshPath(uri) and not uri:find("://",1,true) then obj:_rawSet("MeshId",uri,true) end
			end
			MeshLoader.anchor(obj,dirname(physical))
			if obj:IsA("LuaSourceContainer") then source(obj,logical.."#"..obj:GetFullName(),physical.."#"..obj:GetFullName()) end
		end
		return first
	end

	local function json(filename) return serde.decode("json",fs.readFile(filename)) end
	-- Rojo JSON models: {className, name, properties, attributes, tags, children}, either key case.
	local function jsonModel(parent,name,node,logical,physical)
		local class=assert(node.className or node.ClassName,"JSON model without className: "..logical)
		local obj=Instance.new(class,ctx)
		obj.Name=name or node.name or node.Name or class
		metadata(obj,{properties=node.properties or node.Properties,attributes=node.attributes or node.Attributes,tags=node.tags or node.Tags})
		MeshLoader.anchor(obj,dirname(physical))
		if obj:IsA("LuaSourceContainer") then source(obj,logical.."#"..obj.Name,physical) end
		for _,child in node.children or node.Children or {} do jsonModel(obj,nil,child,logical,physical) end
		obj.Parent=parent
		return obj
	end
	local function walk(parent,name,node,logical,data,siblings)
		local children,physical,class,meta,init,listing
		if logical then
			physical=file(logical)
			if not physical then children,listing=list(logical) end
			assert(children or physical,"Missing project path "..logical)
			if children then
				for _,item in children do
					local stem,kind=classify(item)
					if stem=="init" and item:match("%.lua[u]?$") then
						init,class=item,kind
						physical=file(logical.."/"..item)
					end
				end
				meta=file(logical.."/init.meta.json",false,listing)
			else
				local stem,kind=classify(logical)
				class=kind
				if stem then meta=file(stem..".meta.json",false,siblings) end
			end
		end
		local info=if meta then json(meta) else {}
		class=node["$className"] or info.className or class or "Folder"
		local obj
		if physical and physical:match("%.model%.json$") then
			obj=jsonModel(parent,name,json(physical),logical,physical)
		elseif physical and physical:match("%.rbxmx?$") then
			obj=hydrate(r.deserializeModel(fs.readFile(physical)),parent,logical,physical,if node["$path"] then name else nil)
			if not obj then return end
		elseif physical and MeshLoader.isMeshPath(physical) then
			obj=MeshLoader.build(ctx,parent,name,physical)
		else
			obj=if not parent then game else parent:FindFirstChild(name)
			if not obj and parent==game then
				if Types.isService(name) then obj=game:GetService(name) end
			end
			if not obj then
				obj=Instance.new(class,ctx)
				obj.Name=name
				obj.Parent=parent
			end
			if physical then
				local contents=data or fs.readFile(physical)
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
			local names={}
			for _,item in children do names[item]=true end
			local function sibling(other)
				local found=file(logical.."/"..other)
				return found and fs.readFile(found)
			end
			for _,item in children do
				if MeshLoader.isMeshPath(item) then
					if MeshLoader.shadowed(item,names,sibling) then continue end
					local found=file(logical.."/"..item)
					local ok,problem=true,nil
					if found then ok,problem=pcall(MeshLoader.parse,found) end
					if not ok then
						stdio.ewrite("[rbxsim] mesh file skipped: "..item..": "..tostring(problem):match("^[^\n]*").."\n")
						continue
					end
				end
				if item==init or item:sub(1,1)=="." or item:match("%.meta%.json$") or item:match("%.project%.json$") then continue end
				local sub,stem,kind=logical.."/"..item,classify(item)
				local found,contents=file(sub,kind and item:match("%.lua[u]?$"))
				if not found then walk(obj,item,{},sub)
				elseif kind then walk(obj,stem,{},sub,contents,listing) end
			end
		end
		metadata(obj,node)
		for _,key in sorted(node) do
			if key:sub(1,1)=="$" then continue end
			local child=node[key]
			local sub=mappedPath(root,child["$path"],resolution.manifest~=path)
			if type(child["$path"])=="table" and not file(sub) and not list(sub) then continue end
			walk(obj,key,child,sub)
		end
	end
	ctx.projectRoot,ctx.meshOverlays=root,{}
	for _,entry in resolution.files do
		if entry.inProject and MeshLoader.isMeshPath(entry.logicalPath) then
			ctx.meshOverlays[Loader.normalize(root.."/"..entry.logicalPath):lower()]=entry.physicalPath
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
		walk(nil,"game",project.tree,mappedPath(root,project.tree["$path"],resolution.manifest~=path))
		game.PlaceId=opts.placeId or project.placeId or (project.placeIds or {})[1] or game.PlaceId
	end
	result.placeId=game.PlaceId
	for _,obj in game:_rawDescendants() do
		if obj:IsA("LuaSourceContainer") then table.insert(result.scripts,obj) end
	end
	return result
end

local scriptSuffixes={[".server.luau"]="Script",[".client.luau"]="LocalScript",[".server.lua"]="Script",[".client.lua"]="LocalScript"}
local classes={lua="ModuleScript",luau="ModuleScript",txt="StringValue",json="ModuleScript",rbxm="Model",rbxmx="Model",obj="MeshFile",glb="MeshFile",gltf="MeshFile"}
function classify(name)
	for suffix,class in scriptSuffixes do
		if name:sub(-#suffix)==suffix then return name:sub(1,-#suffix-1),class end
	end
	local model=name:match("^(.+)%.model%.json$")
	if model then return model,"JsonModel" end
	local stem,ext=name:match("^(.+)%.(%w+)$")
	return stem,classes[ext]
end
return Loader
