local luau = require("@lune/luau")
local Bytecode = {}
local cache: { [string]: string } = {}

function Bytecode.get(source: string): (string?, any)
	local hit = cache[source]
	if hit then return hit, nil end
	local ok, result = pcall(luau.compile, source)
	if not ok then return nil, result end
	cache[source] = result
	return result, nil
end

return Bytecode
