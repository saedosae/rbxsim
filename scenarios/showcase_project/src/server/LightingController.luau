--!nonstrict
local Lighting = game:GetService("Lighting")

local LightingController = {}

type PhasePreset = {
	name: string,
	label: string,
	clockTime: number,
	brightness: number,
	exposure: number,
	ambient: Color3,
	outdoorAmbient: Color3,
	shiftTop: Color3,
	shiftBottom: Color3,
	atmoDensity: number,
	atmoOffset: number,
	atmoColor: Color3,
	atmoDecay: Color3,
	atmoGlare: number,
	atmoHaze: number,
	bloomIntensity: number,
	bloomSize: number,
	bloomThreshold: number,
	ccBrightness: number,
	ccContrast: number,
	ccSaturation: number,
	ccTint: Color3,
	raysIntensity: number,
	raysSpread: number,
	lanternBrightness: number,
}

local PRESETS: { [string]: PhasePreset } = {
	GoldenHour = {
		name = "GoldenHour",
		label = "GOLDEN HOUR",
		clockTime = 17.2,
		brightness = 2.45,
		exposure = 0.18,
		ambient = Color3.fromRGB(76, 64, 58),
		outdoorAmbient = Color3.fromRGB(168, 128, 96),
		shiftTop = Color3.fromRGB(82, 46, 18),
		shiftBottom = Color3.fromRGB(24, 28, 44),
		atmoDensity = 0.32,
		atmoOffset = 0.12,
		atmoColor = Color3.fromRGB(248, 178, 112),
		atmoDecay = Color3.fromRGB(132, 74, 68),
		atmoGlare = 0.45,
		atmoHaze = 1.6,
		bloomIntensity = 1.1,
		bloomSize = 24,
		bloomThreshold = 0.92,
		ccBrightness = 0.02,
		ccContrast = 0.10,
		ccSaturation = 0.14,
		ccTint = Color3.fromRGB(255, 244, 228),
		raysIntensity = 0.24,
		raysSpread = 0.75,
		lanternBrightness = 1.8,
	},
	Dusk = {
		name = "Dusk",
		label = "DUSK",
		clockTime = 18.1,
		brightness = 1.65,
		exposure = 0.10,
		ambient = Color3.fromRGB(58, 52, 78),
		outdoorAmbient = Color3.fromRGB(118, 88, 124),
		shiftTop = Color3.fromRGB(96, 44, 58),
		shiftBottom = Color3.fromRGB(22, 26, 52),
		atmoDensity = 0.38,
		atmoOffset = 0.16,
		atmoColor = Color3.fromRGB(224, 118, 96),
		atmoDecay = Color3.fromRGB(76, 52, 98),
		atmoGlare = 0.32,
		atmoHaze = 2.1,
		bloomIntensity = 1.35,
		bloomSize = 28,
		bloomThreshold = 0.85,
		ccBrightness = 0.01,
		ccContrast = 0.14,
		ccSaturation = 0.18,
		ccTint = Color3.fromRGB(244, 228, 250),
		raysIntensity = 0.16,
		raysSpread = 0.65,
		lanternBrightness = 2.5,
	},
	Night = {
		name = "Night",
		label = "NIGHT",
		clockTime = 22.0,
		brightness = 0.85,
		exposure = 0.22,
		ambient = Color3.fromRGB(36, 44, 68),
		outdoorAmbient = Color3.fromRGB(52, 66, 98),
		shiftTop = Color3.fromRGB(16, 28, 56),
		shiftBottom = Color3.fromRGB(12, 16, 32),
		atmoDensity = 0.34,
		atmoOffset = 0.18,
		atmoColor = Color3.fromRGB(58, 82, 134),
		atmoDecay = Color3.fromRGB(28, 36, 68),
		atmoGlare = 0.08,
		atmoHaze = 1.4,
		bloomIntensity = 1.65,
		bloomSize = 32,
		bloomThreshold = 0.78,
		ccBrightness = 0.02,
		ccContrast = 0.16,
		ccSaturation = 0.10,
		ccTint = Color3.fromRGB(218, 232, 255),
		raysIntensity = 0.04,
		raysSpread = 0.4,
		lanternBrightness = 3.2,
	},
}

local ORDER = { "GoldenHour", "Dusk", "Night" }

local function ensureChild(className: string, name: string): any
	local existing = Lighting:FindFirstChildOfClass(className)
	if existing then
		existing.Name = name
		return existing
	end
	local inst = Instance.new(className)
	inst.Name = name
	inst.Parent = Lighting
	return inst
end

function LightingController.init(templeRefs: any?)
	Lighting.GlobalShadows = true
	Lighting.ShadowSoftness = 0.22
	Lighting.GeographicLatitude = 28
	Lighting.EnvironmentDiffuseScale = 0.85
	Lighting.EnvironmentSpecularScale = 0.90
	Lighting.FogStart = 45
	Lighting.FogEnd = 420

	local atmosphere = ensureChild("Atmosphere", "TempleAtmosphere")
	local bloom = ensureChild("BloomEffect", "TempleBloom")
	local cc = ensureChild("ColorCorrectionEffect", "TempleColorGrade")
	local sunRays = ensureChild("SunRaysEffect", "TempleSunRays")
	local sky = ensureChild("Sky", "TempleSky")

	bloom.Enabled = true
	cc.Enabled = true
	sunRays.Enabled = true
	sky.CelestialBodiesShown = true
	sky.SunAngularSize = 14
	sky.MoonAngularSize = 12
	sky.StarCount = 4200

	local ctrl = {
		currentPhase = "GoldenHour",
		phaseIndex = 1,
		atmosphere = atmosphere,
		bloom = bloom,
		colorCorrection = cc,
		sunRays = sunRays,
		sky = sky,
		templeRefs = templeRefs,
	}

	local function lerpNum(a: number, b: number, t: number): number
		return a + (b - a) * t
	end

	local function applyBlended(a: PhasePreset, b: PhasePreset, alpha: number, customClock: number?)
		local t = math.clamp(alpha, 0, 1)
		local clock = if customClock ~= nil then customClock else lerpNum(a.clockTime, b.clockTime, t)
		Lighting.ClockTime = clock
		Lighting.Brightness = lerpNum(a.brightness, b.brightness, t)
		Lighting.ExposureCompensation = lerpNum(a.exposure, b.exposure, t)
		Lighting.Ambient = a.ambient:Lerp(b.ambient, t)
		Lighting.OutdoorAmbient = a.outdoorAmbient:Lerp(b.outdoorAmbient, t)
		Lighting.ColorShift_Top = a.shiftTop:Lerp(b.shiftTop, t)
		Lighting.ColorShift_Bottom = a.shiftBottom:Lerp(b.shiftBottom, t)
		Lighting.FogColor = a.atmoColor:Lerp(b.atmoColor, t)

		atmosphere.Density = lerpNum(a.atmoDensity, b.atmoDensity, t)
		atmosphere.Offset = lerpNum(a.atmoOffset, b.atmoOffset, t)
		atmosphere.Color = a.atmoColor:Lerp(b.atmoColor, t)
		atmosphere.Decay = a.atmoDecay:Lerp(b.atmoDecay, t)
		atmosphere.Glare = lerpNum(a.atmoGlare, b.atmoGlare, t)
		atmosphere.Haze = lerpNum(a.atmoHaze, b.atmoHaze, t)

		bloom.Intensity = lerpNum(a.bloomIntensity, b.bloomIntensity, t)
		bloom.Size = lerpNum(a.bloomSize, b.bloomSize, t)
		bloom.Threshold = lerpNum(a.bloomThreshold, b.bloomThreshold, t)

		cc.Brightness = lerpNum(a.ccBrightness, b.ccBrightness, t)
		cc.Contrast = lerpNum(a.ccContrast, b.ccContrast, t)
		cc.Saturation = lerpNum(a.ccSaturation, b.ccSaturation, t)
		cc.TintColor = a.ccTint:Lerp(b.ccTint, t)

		sunRays.Intensity = lerpNum(a.raysIntensity, b.raysIntensity, t)
		sunRays.Spread = lerpNum(a.raysSpread, b.raysSpread, t)

		local lanternB = lerpNum(a.lanternBrightness, b.lanternBrightness, t)
		if ctrl.templeRefs then
			for _, pl in ctrl.templeRefs.pointLights or {} do
				pl.Brightness = lanternB
			end
			if ctrl.templeRefs.phaseLabel then
				local labelName = if t < 0.5 then a.label else b.label
				ctrl.templeRefs.phaseLabel.Text = string.format("PHASE: %s (%.1fh)", labelName, clock)
			end
		end
	end

	function ctrl:setPhase(phaseName: string)
		if phaseName == "Cycle" then
			self.phaseIndex = (self.phaseIndex % #ORDER) + 1
			phaseName = ORDER[self.phaseIndex]
		end
		local preset = PRESETS[phaseName]
		if not preset then
			return
		end
		for i, name in ORDER do
			if name == phaseName then
				self.phaseIndex = i
				break
			end
		end
		self.currentPhase = phaseName
		Lighting:SetAttribute("LightingPhase", phaseName)
		applyBlended(preset, preset, 0, preset.clockTime)
	end

	function ctrl:setClockSmooth(clockValue: number)
		local c = clockValue % 24
		if c <= 17.2 then
			self.currentPhase = "GoldenHour"
			applyBlended(PRESETS.GoldenHour, PRESETS.GoldenHour, 0, c)
		elseif c <= 18.1 then
			self.currentPhase = "Dusk"
			local alpha = (c - 17.2) / (18.1 - 17.2)
			applyBlended(PRESETS.GoldenHour, PRESETS.Dusk, alpha, c)
		elseif c <= 22.0 then
			self.currentPhase = if c < 19.5 then "Dusk" else "Night"
			local alpha = (c - 18.1) / (22.0 - 18.1)
			applyBlended(PRESETS.Dusk, PRESETS.Night, alpha, c)
		else
			self.currentPhase = "Night"
			applyBlended(PRESETS.Night, PRESETS.Night, 0, c)
		end
		Lighting:SetAttribute("LightingPhase", self.currentPhase)
	end

	ctrl:setPhase("GoldenHour")
	return ctrl
end

return LightingController
