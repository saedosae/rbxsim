--!nonstrict
-- Enum.Font and Font values, both ways. Lune's Font.fromEnum lacks the newer fonts.
local roblox = require("@lune/roblox")
local Fonts = {}

local FAMILY = "rbxasset://fonts/families/%s.json"
local NEWER = {
	BuilderSans = { "BuilderSans", "Regular" },
	BuilderSansMedium = { "BuilderSans", "Medium" },
	BuilderSansBold = { "BuilderSans", "Bold" },
	BuilderSansExtraBold = { "BuilderSans", "ExtraBold" },
	Arimo = { "Arimo", "Regular" },
	ArimoBold = { "Arimo", "Bold" },
}

function Fonts.fromEnum(item: any): any
	local newer = NEWER[item.Name]
	if newer then return roblox.Font.new(string.format(FAMILY, newer[1]), roblox.Enum.FontWeight[newer[2]]) end
	return roblox.Font.fromEnum(item)
end

local names
function Fonts.toEnum(font: any): any
	if not names then
		names = {}
		for _, item in roblox.Enum.Font:GetEnumItems() do
			local ok, value = pcall(Fonts.fromEnum, item)
			if ok and item.Name ~= "Unknown" then names[tostring(value)] = names[tostring(value)] or item end
		end
	end
	return names[tostring(font)] or roblox.Enum.Font.Unknown
end

return Fonts
