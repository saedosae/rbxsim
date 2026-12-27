--!nonstrict
local Net = {
	Folder = "Remotes",
	Events = {
		"PerformSlash",
		"TriggerSalute",
		"SetLightingPhase",
		"SetRigMode",
	},
	ValidPhases = {
		GoldenHour = true,
		Dusk = true,
		Night = true,
		Cycle = true,
	},
	ValidRigModes = {
		R6 = true,
		R15 = true,
	},
}

function Net.sanitizePhase(value: any): string?
	if type(value) ~= "string" then
		return nil
	end
	if Net.ValidPhases[value] then
		return value
	end
	return nil
end

function Net.sanitizeClock(value: any): number?
	if type(value) ~= "number" or value ~= value or math.abs(value) >= math.huge then
		return nil
	end
	return value % 24
end

function Net.sanitizeRigMode(value: any): string?
	if type(value) ~= "string" then
		return nil
	end
	local upper = string.upper(value)
	if Net.ValidRigModes[upper] then
		return upper
	end
	return nil
end

return Net
