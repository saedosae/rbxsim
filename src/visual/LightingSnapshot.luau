--!nonstrict
local LightingSnapshot = {}

local LEGACY = {
	clockTime = 14, brightness = 2,
	ambient = { 0.27, 0.27, 0.27 }, outdoorAmbient = { 0.5, 0.5, 0.5 },
	fogColor = { 0.75, 0.75, 0.75 }, fogStart = 0, fogEnd = 100000,
}

local function read(inst: any, key: string): any
	local ok, value = pcall(function() return inst[key] end)
	return if ok then value else nil
end

local function num(inst: any, key: string, default: number): number
	local value = read(inst, key)
	return if type(value) == "number" and value - value == 0 then value else default
end

local function flag(inst: any, key: string, default: boolean): boolean
	local value = read(inst, key)
	return if type(value) == "boolean" then value else default
end

local function rgb(inst: any, key: string, default: { number }): { number }
	local value = read(inst, key)
	return if value ~= nil then { value.R, value.G, value.B } else default
end

local function first(lighting: any, className: string, needsEnabled: boolean?): any
	for _, child in lighting:GetChildren() do
		if child.ClassName == className and (not needsEnabled or flag(child, "Enabled", true)) then return child end
	end
	return nil
end

local function lightingOf(vm: any): any
	local services = read(vm, "services")
	local found = services and read(services, "Lighting")
	if found then return found end
	local game = read(vm, "game")
	local ok, child = pcall(function() return game:FindFirstChildOfClass("Lighting") end)
	return if ok then child else nil
end

function LightingSnapshot.capture(vm: any): any
	local lighting = lightingOf(vm)
	if not lighting then return table.clone(LEGACY) end
	local technology = read(lighting, "Technology")
	local out: any = {
		clockTime = num(lighting, "ClockTime", LEGACY.clockTime),
		timeOfDay = tostring(read(lighting, "TimeOfDay") or "14:00:00"),
		brightness = num(lighting, "Brightness", LEGACY.brightness),
		ambient = rgb(lighting, "Ambient", LEGACY.ambient),
		outdoorAmbient = rgb(lighting, "OutdoorAmbient", LEGACY.outdoorAmbient),
		fogColor = rgb(lighting, "FogColor", LEGACY.fogColor),
		fogStart = num(lighting, "FogStart", LEGACY.fogStart),
		fogEnd = num(lighting, "FogEnd", LEGACY.fogEnd),
		exposureCompensation = num(lighting, "ExposureCompensation", 0),
		colorShiftTop = rgb(lighting, "ColorShift_Top", { 0, 0, 0 }),
		colorShiftBottom = rgb(lighting, "ColorShift_Bottom", { 0, 0, 0 }),
		globalShadows = flag(lighting, "GlobalShadows", true),
		shadowSoftness = num(lighting, "ShadowSoftness", 0.2),
		geographicLatitude = num(lighting, "GeographicLatitude", 41.73),
		environmentDiffuseScale = num(lighting, "EnvironmentDiffuseScale", 0),
		environmentSpecularScale = num(lighting, "EnvironmentSpecularScale", 0),
		technology = if technology then technology.Name else "ShadowMap",
	}
	local atmosphere = first(lighting, "Atmosphere")
	if atmosphere then
		out.atmosphere = {
			density = num(atmosphere, "Density", 0.395),
			offset = num(atmosphere, "Offset", 0),
			color = rgb(atmosphere, "Color", { 0.7843, 0.6667, 0.4235 }),
			decay = rgb(atmosphere, "Decay", { 0.3608, 0.2353, 0.0549 }),
			glare = num(atmosphere, "Glare", 0),
			haze = num(atmosphere, "Haze", 0),
		}
	end
	local bloom = first(lighting, "BloomEffect", true)
	if bloom then
		out.bloom = {
			intensity = num(bloom, "Intensity", 0.4),
			size = num(bloom, "Size", 24),
			threshold = num(bloom, "Threshold", 0.95),
		}
	end
	local correction = first(lighting, "ColorCorrectionEffect", true)
	if correction then
		out.colorCorrection = {
			brightness = num(correction, "Brightness", 0),
			contrast = num(correction, "Contrast", 0),
			saturation = num(correction, "Saturation", 0),
			tintColor = rgb(correction, "TintColor", { 1, 1, 1 }),
		}
	end
	local rays = first(lighting, "SunRaysEffect", true)
	if rays then
		out.sunRays = { intensity = num(rays, "Intensity", 0.25), spread = num(rays, "Spread", 1) }
	end
	local sky = first(lighting, "Sky")
	if sky then
		out.sky = {
			celestialBodiesShown = flag(sky, "CelestialBodiesShown", true),
			sunAngularSize = num(sky, "SunAngularSize", 21),
			moonAngularSize = num(sky, "MoonAngularSize", 11),
			starCount = num(sky, "StarCount", 3000),
		}
	end
	return out
end

return LightingSnapshot
