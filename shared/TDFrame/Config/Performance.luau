-- Performance: client rendering performance knobs.
return {
	-- Actor-banded parallel rendering of the FP floor/ceiling pass (ParallelSurfaces +
	-- SurfaceBandWorker). Production clients run Luau interpreted — native codegen is
	-- server-only — and the single-threaded surface pass dominates the FP frame there;
	-- splitting it across worker actors divides the cost by roughly the worker count.
	-- Set false to fall back to the single-threaded RenderSurfaces path.
	parallelSurfaces = true,

	-- Worker/band count. More workers than the device has cores just timeslices;
	-- 4-6 is the desktop sweet spot.
	surfaceWorkers = 4,

	-- Actor-stripped parallel rendering of the FP wall+sprite pass (ParallelWalls +
	-- WallStripWorker). The close-up worst case (hugging a wall / standing in a sprite with
	-- the flashlight on) is ~130K interpreted pixels on the main thread — the soft beam rim
	-- can cover the whole screen (coneEdge is an art knob), so per-column strip workers are
	-- the distance- and lighting-independent fix. Set false for the single-threaded path.
	parallelWalls = true,

	-- Wall strip count. These share cores with the surface workers; the wall pass is
	-- lighter than surfaces, so fewer strips than bands.
	wallWorkers = 4,

	-- Actor-banded parallel rendering of the top-down darkness overlay (ParallelOverlay +
	-- OverlayBandWorker). Buys a higher-resolution light field than the single-threaded
	-- 240x135 pass can afford — whose 4x4-screen-pixel cells make the 2D flashlight pool
	-- read blocky — and evaluates remote-player beams analytically instead of through the
	-- quantized emitter lightmap. Set false for the single-threaded fallback.
	parallelOverlay = true,
	overlayWorkers = 4,

	-- Overlay light-field resolution (parallel path only; the fallback stays 240x135).
	-- 480x270 halves every quantization artifact at ~2-3ms of parallel wall-clock; 960x540
	-- is pixel-perfect at roughly 4x that cost.
	overlayResW = 480,
	overlayResH = 270,

	-- Wall/floor/ceiling textures are box-filter downscaled to this max dimension at load,
	-- BEFORE their brightness LUTs are built. Uploads decode at their true size (256-512px
	-- in this project), which would cost LUT_LEVELS x that in memory per texture (a 512px
	-- texture = 64MB, copied into every surface worker) and collapse the run lengths the
	-- close-up wall path depends on. 128 is indistinguishable at a <=240-column render.
	textureCap = 128,
}
