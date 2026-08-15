-- LightingConfig: global lighting defaults.
--
-- HISTORY: this file predates the sector engine and its header used to describe
-- an `FPRenderer` and `tileMeta[row][col].light` — both from the tile raycaster
-- that the sector migration deleted. Only `enabled`, `ambientLight` and
-- `playerLight` are actually read today (GameManager -> SectorTopDown:SetLighting,
-- driving emitters and the player light in the 2-D view); `sectorShading` below
-- is the one part the 3-D renderers also consume.
return {
	-- Height-based shading of sector floors, shared by BOTH renderers so the
	-- 2-D top-down raster and the 3-D mesh agree on how bright a given floor is.
	-- They used to disagree: the raster applied this ramp while the mesh applied
	-- the sector's own `light` alone, so the same floor read differently
	-- depending on which view you were in.
	--
	-- The ramp spans the map's own floorZ range — the LOWEST floor in the map
	-- gets `shadeLo`, the HIGHEST gets `shadeHi` — so height reads at a glance
	-- even in an untextured blockout. It multiplies the sector's authored
	-- `light`, it does not replace it.
	--
	-- Deliberately NOT multiplied by `ambientLight` below: that scalar drives
	-- the dynamic/emitter lighting layer, and folding it into sector shading
	-- would darken the entire world by that factor (0.2 = a fifth as bright).
	sectorShading = {
		shadeLo = 1.00,  -- multiplier at the map's lowest floor
		shadeHi = 1.00,  -- multiplier at the map's highest floor

		-- 2-D top-down raster. false = flat: every floor at its authored
		-- `light`, no height cue. Free either way — the raster is a pixel blit
		-- and each shade is just another cached palette.
		heightRamp = true,

		-- 3-D mesh. On, so a floor reads at the same brightness in both views.
		--
		-- This one is NOT free, which is why it has its own switch: the mesh
		-- builder emits one MeshPart per distinct (texture, shade) pair against
		-- a hard ~8 live-EditableMesh budget per client — the same budget
		-- surface painting spends. Measured on SectorGauntlet (10 sectors, 7
		-- distinct ramped shades, the most height-varied shipped map):
		--
		--        unpainted   every sector painted
		--   off      4                6
		--   on       5                7      (budget 8)
		--
		-- So the ramp costs +1 group and the worst realistic case still fits.
		-- It is affordable because meshShadeSteps collapses near-identical
		-- shades onto shared groups — unquantized it is 16 groups on that map,
		-- far over budget. If you raise meshShadeSteps, re-check the console for
		-- the mesh-group budget warning.
		meshHeightRamp = true,
		-- Quantization buckets for the mesh ramp (0 = none, and 0 WILL blow the
		-- budget on a height-varied map). Lower = fewer mesh groups, steppier
		-- shading. Ignored while meshHeightRamp is false.
		meshShadeSteps = 2,
	},

	-- FIRST-PERSON world lighting: Roblox `Lighting` service values, applied on
	-- entering the 3-D view and restored on leaving (so the title/pause shell
	-- keeps normal lighting). This is what actually decides how bright the 3-D
	-- map looks — `sectorShading` above only tints surfaces RELATIVE to each
	-- other, and `ambientLight` below scales this block.
	--
	-- These were hardcoded in GameManager until 2026-08-12, which is why raising
	-- ambientLight or the shade ramp brightened the top-down view and left first
	-- person unchanged.
	--
	-- The defaults below are a NEUTRAL, well-lit world. The engine originally
	-- shipped a dim flashlight-driven look, kept here as a preset:
	--
	--   dungeon:  brightness 0.2, ambient (25,25,30),
	--             outdoorAmbient (45,45,50), fogEnd 80
	--
	-- Fog is black and fogEnd is in STUDS (SectorWorldBuilder.SCALE = 0.25, so
	-- 4 studs per world px tile — 80 studs is the old 20-tile fade).
	native = {
		brightness           = 2,
		ambient              = Color3.fromRGB(120, 120, 128),
		outdoorAmbient       = Color3.fromRGB(140, 140, 150),
		fogColor             = Color3.fromRGB(0, 0, 0),
		fogStart             = 0,
		fogEnd               = 400,
		-- The player's SpotLight. Its shape comes from playerLight below; this
		-- is only its intensity. Set playerLight.enabled = false to drop it.
		flashlightBrightness = 2,
	},

	-- Master switch. When false, lighting is flat full-bright (no player light, no side shading,
	-- per-tile ambient overrides ignored). Top-down shows the whole visible map with no dimness. FP
	-- is full-bright too, except it fogs to black over the last Lighting.FAR_FADE tiles before the max
	-- render distance so the far horizon reads as black instead of aliased texture. Defaults on.
	enabled = true,

	-- Ambient light scalar [0, 1] — the one master dimmer over BOTH views.
	-- 1.0 = full brightness (the `native` values above, and the 2-D emitter
	-- layer at full strength); lower dims the whole world in first person and
	-- top-down together. Used to affect the 2-D view only.
	ambientLight = 1,

	-- Whether the LOCAL player's sprite is shaded by environmental light in the top-down view:
	-- ambient + static emitters + other players' flashlights. Their OWN light is deliberately excluded
	-- so they don't self-glow (same rule remote players follow). false = sprite always full-bright.
	-- Ignored when `enabled` is false (everything is full-bright then). FP never draws the local sprite.
	litPlayerSprite = true,

	-- Player-attached dynamic light.
	playerLight = {
		enabled   = true,
		mode      = "flashlight",   -- "radial" | "cone" | "flashlight"
		radius    = 8.0,        -- falloff distance in tile units
		intensity = 1.0,        -- peak light contribution [0, 1]
		-- Cone / flashlight parameters (ignored in radial mode):
		coneAngle = math.rad(5),  -- half-angle of the cone in radians (pool half-size)
		coneEdge  = math.rad(32),  -- soft-edge falloff width in radians
		-- Flashlight-only: vertical roundness of the beam. 1.0 ≈ round; >1 taller/narrower,
		-- <1 wider/flatter. Calibrates the round pool against the buffer→canvas stretch.
		coneAspect = 1.0,
		-- Flashlight-only: how much the beam tracks vertical look (pitch). 1.0 = pool stays on
		-- the crosshair (screen center) so looking up/down lights what you aim at; 0.0 = pool
		-- stays glued to the horizon line (does not follow pitch). Values between blend the two.
		coneFollow = 1.0,
		-- Remote-player flashlights render as a WORLD-space cone on the surfaces (not the local
		-- screen-space pool), so they use their own half-angle/soft-edge here rather than the tight
		-- coneAngle above (which is calibrated for the local pool). Wider reads as a flashlight cone;
		-- coneEdge softens the rim (smoothstep). Tune these to taste for how others' beams look.
		worldConeAngle = math.rad(5),
		worldConeEdge  = math.rad(32),
	},
}
