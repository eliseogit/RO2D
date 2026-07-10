-- LightingConfig: global lighting defaults for the FP raycaster renderer.
-- Consumed by FPRenderer via GameManager (fpRenderer:SetLightingConfig). Per-room
-- overrides live on roomData.lighting and win over these globals (shallow, top-level
-- keys only). Per-tile ambient overrides live on tileMeta[row][col].light.
return {
	-- Master switch. When false, lighting is flat full-bright (no player light, no side shading,
	-- per-tile ambient overrides ignored). Top-down shows the whole visible map with no dimness. FP
	-- is full-bright too, except it fogs to black over the last Lighting.FAR_FADE tiles before the max
	-- render distance so the far horizon reads as black instead of aliased texture. Defaults on.
	enabled = true,

	-- Ambient light scalar [0, 1]. 1.0 = full brightness (default, existing rooms unchanged).
	ambientLight = 0.2,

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
