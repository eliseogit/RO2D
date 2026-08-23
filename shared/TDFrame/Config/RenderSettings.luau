-- RenderSettings: global switch for how the 2-D top-down view (and its
-- editor/palette UI) resamples GUI images when Roblox stretches them.
--
-- Every top-down ImageLabel/ImageButton is GUI, the ONE place in the engine
-- where texture filtering can be turned off at all — see tools/README.md:
-- there is no ResampleMode on MeshPart/SurfaceAppearance/Decal, so first
-- person can never be un-blurred this way. This is a single switch read by
-- the world raster, sprites, decals, the editor's tile preview, and the
-- palette thumbnails, so the whole top-down view/editor reads consistently
-- instead of some pieces crisp and others smoothed.
return {
	-- true  = Enum.ResamplerMode.Pixelated: hard pixel edges, the old tile
	--         game's native look — tile art never smears when the raster is
	--         stretched to the viewport.
	-- false = Enum.ResamplerMode.Default: Roblox's normal bilinear filtering,
	--         softer/smoother, trading the crisp pixel-art look for less
	--         visible blockiness at low zoom.
	topDownPixelated = true,
}
