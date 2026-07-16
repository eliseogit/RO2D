--!native
-- FPRenderer: renders 3-D view.
-- The unified surface canvas (floor + ceiling) and wall canvas are allocated once in the
-- constructor. Render methods only mutate existing properties — no Instance.new in the hot path.
-- roomData is optional. When present, wall colors/textures are driven by GetWallAppearance
-- using the tileX/tileY coords returned by RaycastEngine slices. When absent (or when the
-- room has no matching texture set in TileTypes) the renderer falls back to the grey fog formula.

-- IMPORTANT NOTE FOR TEXTURE: 
-- Ensure textures are uploaded by YOU
-- Roblox will fail to fetch any textures that you do not have ownership over.
local GetWallAppearance = require(script.Parent.GetWallAppearance)
-- Shared brightness math (also used by the top-down renderers) so both views produce identical
-- values. computeBrightness lives here; the per-pixel hot loops below inline the flashlight
-- taper (see the fOuter2/fInvRim note further down) so no call crosses the hottest path.
local Lighting = require(script.Parent.Lighting)
-- Frame-time instrumentation. Only the per-pass WritePixelsBuffer commits are tagged here
-- (nested inside the fp.* pass labels GameManager wraps around the render calls), so the
-- printed report can split CPU loop cost from engine upload cost. Never used per-pixel.
local Profiler = require(script.Parent.Profiler)
local Performance = require(script.Parent.Parent.Config.Performance)

-- Max texture dimension for wall/floor/ceiling textures (see Performance.textureCap).
local TEX_CAP = Performance.textureCap or 128

local FPRenderer = {}
FPRenderer.__index = FPRenderer

local CANVAS_H  = 540   -- canvas height in pixels
local CANVAS_W  = 960   -- canvas width in pixels; must match Renderer's 16:9 canvas
-- Screen aspect correction for the flashlight beam. Horizontal and vertical view-relative angles
-- are each normalized over the FULL screen dimension, but the canvas is 16:9, so equal angle-per-
-- normalized-unit would render as a horizontally stretched ellipse. Scaling the vertical angle by
-- CANVAS_H/CANVAS_W makes coneAspect = 1.0 render as a round pool on screen.
local SCREEN_ASPECT = CANVAS_H / CANVAS_W
-- Sourced from the shared Lighting module so FP and top-down use identical values.
local MAX_DIST  = Lighting.MAX_DIST   -- tile units beyond which walls darken to black
local SIDE_DARK = Lighting.SIDE_DARK  -- brightness multiplier for Y-axis wall faces (side=1)
local TILE_SIZE = Lighting.TILE_SIZE  -- world pixels per tile; must match RaycastEngine
local FAR_FADE  = Lighting.FAR_FADE   -- disabled-mode fog-to-black width near MAX_DIST (FP horizon)
local WALL_H    = 540   -- wall buffer height; never changes
-- Emitter-lightmap sampling stride for RenderSurfaces: one exact bilinear sample every
-- EM_STRIDE pixels along a scanline, linearly interpolated between. The lightmap is already
-- bilinear-smooth at LIGHTMAP_RES cell scale, so a few pixels of linear approximation is
-- invisible; raise for speed, lower toward 1 for exactness.
local EM_STRIDE     = 4
local INV_EM_STRIDE = 1 / EM_STRIDE
-- Extended brightness-chunk length for the wall/sprite flashlight paths where the taper is
-- flat (clamped to 1 inside the pool core, to the base outside the beam). Only the rim needs
-- EM_STRIDE-fine lerp chunks; flat spans this long let runs reach their full texel length.
local EM_FLAT = 32
-- "Flat" tolerance for the extension: a quarter of one LUT level. bCur is lerp-accumulated
-- (bCur += bStep * run) so it never exactly equals a fresh exact eval — strict equality
-- would disable the extension everywhere. Differences under half a level can't change the
-- quantized LUT pick, so this is visually exact.
local FLAT_EPS = 0.25 / 63
-- Brightness levels in the texture colormap LUTs (see buildLUT). More levels = smoother
-- shading gradients but proportionally more memory per texture (LUT_LEVELS x texture size).
-- 64 keeps banding subtle; Doom shipped with 32.
local LUT_LEVELS = 64
local LUT_MAX    = LUT_LEVELS - 1

-- Flashlight beam taper: every render path here inlines the formula
--   term = clamp((fOuter2 - theta2) * fInvRim, 0, 1)
-- with per-call constants fOuter2 = (coneAngle+coneEdge)^2 and
-- fInvRim = 1/(fOuter2 - coneAngle^2) (or a huge value for the coneEdge <= 0 hard cutoff),
-- where theta2 = relH2 + relV2 is the squared angle off the beam axis. It is the same
-- piecewise-linear-in-theta^2 taper as Lighting.flashlightTerm — inlined because a per-pixel
-- function CALL is what the interpreter on production clients pays for. Keep the constants
-- in sync with Lighting.flashlightTerm if that shape ever changes.

-- Whole-surface brightness (ambient + fog + radial/cone/flashlight-wedge player light) lives in the
-- shared Lighting module so the top-down renderers compute identical values. Bound to a local upvalue
-- here; FP calls it per-column (walls) and per-sprite, never per-pixel, so the call cost is negligible.
local computeBrightness = Lighting.computeBrightness
-- Additive world-space emitter contribution, used per-SPRITE (not per-pixel) to sum other players'
-- moving flashlights excluding the sprite's own — so cross-module call cost is negligible here.
local emitterContrib = Lighting.emitterContrib

-- Bilinear sample of a baked static-emitter lightmap at world (wx, wy) in tile units. A module-local
-- copy of Lighting.sampleEmitters (same avoid-cross-module-calls rationale as the inlined flashlight
-- taper above): the render loops sample this at chunk boundaries. Keep in sync with Lighting.
local function sampleEmitters(map, wx, wy)
	local cols = map.cols
	local rows = map.rows
	local res  = map.res or 1
	local data = map.data
	local fx = wx * res + 0.5
	local fy = wy * res + 0.5
	local c0 = math.floor(fx)
	local r0 = math.floor(fy)
	local tx = fx - c0
	local ty = fy - r0
	local c0c = math.clamp(c0,     1, cols)
	local c1c = math.clamp(c0 + 1, 1, cols)
	local r0c = math.clamp(r0,     1, rows)
	local r1c = math.clamp(r0 + 1, 1, rows)
	-- Byte offsets into the f32 buffer (see Lighting.newLightmap): cell (r,c) lives at
	-- ((r-1)*cols + (c-1)) * 4; the column -1 is folded into o0/o1 so each read is o + c*4.
	local o0 = ((r0c - 1) * cols - 1) * 4
	local o1 = ((r1c - 1) * cols - 1) * 4
	local v00 = buffer.readf32(data, o0 + c0c * 4)
	local v10 = buffer.readf32(data, o0 + c1c * 4)
	local v01 = buffer.readf32(data, o1 + c0c * 4)
	local v11 = buffer.readf32(data, o1 + c1c * 4)
	local top = v00 + (v10 - v00) * tx
	local bot = v01 + (v11 - v01) * tx
	return top + (bot - top) * ty
end

-- Builds a brightness colormap LUT for a texture (the classic Doom "colormap" trick): the
-- texture pre-multiplied at LUT_LEVELS brightness levels in one flat buffer. Level L
-- (0..LUT_MAX; LUT_MAX = full brightness) starts at byte offset L*w*h*4; within a level,
-- pixel (x,y) is at (y*w + x)*4. The hot loops then shade a texel with a single
-- readu32→writeu32 copy — picking the level index IS the brightness multiply, so the
-- per-channel multiply+floor work disappears from the per-pixel path. Alpha is copied
-- unscaled. Costs LUT_LEVELS x the texture's memory (1MB for 64x64 at 64 levels) in plain
-- Luau memory — this does NOT count against the EditableImage budget.
local function buildLUT(rawBuf, w, h)
	local px  = w * h
	local lut = buffer.create(LUT_LEVELS * px * 4)
	for level = 0, LUT_MAX do
		local scale = level / LUT_MAX
		local base  = level * px * 4
		for i = 0, px - 1 do
			local src = i * 4
			local dst = base + src
			buffer.writeu8(lut, dst,     math.floor(buffer.readu8(rawBuf, src)     * scale))
			buffer.writeu8(lut, dst + 1, math.floor(buffer.readu8(rawBuf, src + 1) * scale))
			buffer.writeu8(lut, dst + 2, math.floor(buffer.readu8(rawBuf, src + 2) * scale))
			buffer.writeu8(lut, dst + 3, buffer.readu8(rawBuf, src + 3))
		end
	end
	return lut
end

-- Box-filter halving (2x2 average), repeated until both dimensions fit `cap`. Used to bound
-- texture resolution at load: LUT memory scales with texture area (LUT_LEVELS x w x h x 4)
-- and RenderWalls' run lengths scale inversely with texture height, so unbounded uploads
-- would wreck both. Returns (buffer, w, h); already-small textures pass through untouched.
local function downscaleToCap(buf, w, h, cap)
	while w > cap or h > cap do
		local nw = math.max(1, math.floor(w / 2))
		local nh = math.max(1, math.floor(h / 2))
		local nbuf = buffer.create(nw * nh * 4)
		for y = 0, nh - 1 do
			local y2   = y * 2
			local rowA = y2 * w
			local rowB = math.min(y2 + 1, h - 1) * w
			for x = 0, nw - 1 do
				local x2  = x * 2
				local x2b = math.min(x2 + 1, w - 1)
				local a0 = (rowA + x2) * 4
				local a1 = (rowA + x2b) * 4
				local b0 = (rowB + x2) * 4
				local b1 = (rowB + x2b) * 4
				local o  = (y * nw + x) * 4
				for c = 0, 3 do
					local sum = buffer.readu8(buf, a0 + c) + buffer.readu8(buf, a1 + c)
						+ buffer.readu8(buf, b0 + c) + buffer.readu8(buf, b1 + c)
					buffer.writeu8(nbuf, o + c, math.floor(sum * 0.25 + 0.5))
				end
			end
		end
		buf, w, h = nbuf, nw, nh
	end
	return buf, w, h
end

-- True when every texel is fully opaque (alpha 255). Scanned once at load so RenderWalls can
-- decide occlusion-band eligibility per COLUMN instead of checking alpha per pixel.
local function isOpaque(rawBuf, w, h)
	for i = 0, w * h - 1 do
		if buffer.readu8(rawBuf, i * 4 + 3) < 255 then
			return false
		end
	end
	return true
end

-- roomData may be nil; pass it in (or call :SetRoomData later) to enable appearance colors.
function FPRenderer.new(canvas, roomData)
	local self = setmetatable({}, FPRenderer)
	self._roomData  = roomData  -- may be nil; updated via SetRoomData on room transitions
	self._tileTypes = nil       -- set via SetTileTypes(); required for wall appearance lookup
	self._lightingConfig = nil  -- set via SetLightingConfig(); falls back to defaults inline
	self._roomLighting   = roomData and roomData.lighting  -- roomData.lighting override table; set via SetRoomData
	self._emitterMap     = nil  -- set via SetEmitters(); combined static+dynamic lightmap for SURFACES
	self._spriteBaseMap  = nil  -- set via SetSpriteEmitters(); STATIC-only lightmap for sprite lighting
	self._dynamicEmitters = nil -- set via SetSpriteEmitters(); live dynamic emitters, summed per-sprite (skip self)

	local container = Instance.new("Frame")
	container.Name = "FPContainer"
	container.Size = UDim2.fromScale(1, 1)
	container.BackgroundTransparency = 1
	container.ZIndex = 30
	container.Visible = false
	container.ClipsDescendants = false
	container.Parent = canvas

	-- Single ImageLabel backed by a unified EditableImage that renders both floor and ceiling
	-- in one pass. Eliminates horizon synchronization between two separate canvases.
	-- Hidden until InitSurfaceTextures() links the render target successfully.
	local surfaceCanvas = Instance.new("ImageLabel")
	surfaceCanvas.Name                   = "SurfaceCanvas"
	surfaceCanvas.Size                   = UDim2.fromScale(1, 1)
	surfaceCanvas.Position               = UDim2.fromScale(0, 0)
	surfaceCanvas.BackgroundTransparency = 1
	surfaceCanvas.ScaleType              = Enum.ScaleType.Stretch
	surfaceCanvas.ZIndex                 = 31
	surfaceCanvas.Visible                = false
	surfaceCanvas.Parent                 = container

	-- Single ImageLabel backed by a wall EditableImage at WALL_W × WALL_H.
	-- Hidden until InitWallTextures() links the render target successfully.
	local wallCanvas = Instance.new("ImageLabel")
	wallCanvas.Name                   = "WallCanvas"
	wallCanvas.Size                   = UDim2.fromScale(1, 1)
	wallCanvas.Position               = UDim2.fromScale(0, 0)
	wallCanvas.BackgroundTransparency = 1
	wallCanvas.ScaleType              = Enum.ScaleType.Stretch
	wallCanvas.ZIndex                 = 33
	wallCanvas.Visible                = false
	wallCanvas.Parent                 = container

	self._surfaceW         = 240     -- Medium default
	self._surfaceH         = 135     -- Medium default
	self._wallW            = 180     -- Medium default
	self._wallH            = WALL_H  -- wall height never changes
	self._surfaceRate      = 2       -- Medium default: render every 2 frames
	self._container        = container
	self._surfaceCanvas    = surfaceCanvas
	self._surfaceEditImg   = nil
	self._surfaceBuffer    = nil
	self._floorTexBuf      = nil  -- raw RGBA byte buffer (see InitWallTextures cache note)
	self._floorTexLUT      = nil  -- brightness colormap of the floor texture (see buildLUT)
	self._floorTexW        = 0
	self._floorTexH        = 0
	self._ceilingTexBuf    = nil
	self._ceilingTexLUT    = nil
	self._ceilingTexW      = 0
	self._ceilingTexH      = 0
	self._wallCanvas       = wallCanvas
	self._wallEditImg      = nil
	self._wallTexCache     = {}
	self._wallBuffer       = nil
	self._depthBuffer      = nil  -- per-column wall distance for sprite occlusion; allocated in InitWallTextures
	self._wallTop          = nil  -- per-column opaque wall draw extents (wall-buffer rows); RenderWalls fills
	self._wallBot          = nil  --   them each frame, RenderSurfaces skips floor/ceiling pixels behind them
	self._surfSkipTop      = nil  -- per-surface-column occlusion band (surface rows); rebuilt per RenderSurfaces
	self._surfSkipBot      = nil
	self._spriteTexCache   = {}   -- keyed by asset ID string; same pattern as _wallTexCache
	self._surfaceFrame     = 0  -- incremented each RenderSurfaces call; odd frames skip the render
	-- Per-column lighting scratch for RenderSurfaces. For a floor/ceiling pixel the angle to
	-- the player and the ray length depend only on the column (and FOV), not the row/distance,
	-- so these are computed once per frame and reused across all scanlines — keeping sqrt/atan
	-- out of the per-pixel loop. Allocated in InitSurfaceTextures; resized in SetQuality.
	self._surfaceRayLen    = nil  -- per-column |rayDir| (secant of the column's view-relative angle)
	self._surfaceConeTerm  = nil  -- per-column cone angular term [0,1]; 1.0 in radial mode
	self._surfaceRelH2     = nil  -- per-column squared horizontal view-relative angle (flashlight mode)
	self._wallRelV2        = nil  -- per-row squared vertical view-relative angle over WALL_H (flashlight mode)
	self._surfaceBScratch  = nil  -- per-row brightness samples at EM_STRIDE boundaries (see RenderSurfaces)
	self._parallel         = nil  -- ParallelSurfaces manager; set via SetParallelSurfaces (nil = single-thread)
	self._parallelWalls    = nil  -- ParallelWalls manager; set via SetParallelWalls (nil = single-thread)
	self._pwCols           = nil  -- packed per-column frame packet for the wall strip workers
	self._pwPacked         = false -- true once RenderWalls has packed the current frame's packet
	self._wallTexIdx       = nil  -- texId -> wall texture packet index (parallel walls)
	self._spriteTexIdx     = nil  -- assetId -> sprite texture packet index (parallel walls)
	-- Sector engine (RenderSectorView): its own canvas/buffer above the tile
	-- layers, plus the per-map scene and per-column scratch. All created lazily
	-- by _ensureSectorTarget / SetSectorMap; nil while in tile mode.
	self._sectorMode       = false
	self._sectorScene      = nil
	self._sectorCanvas     = nil
	self._sectorEditImg    = nil
	self._sectorBuffer     = nil
	self._sectorW          = 0
	self._secRayLen        = nil
	self._secConeTerm      = nil
	self._secRelH2         = nil
	self._secRelV2         = nil
	return self
end

-- Attaches the ParallelSurfaces manager: RenderSurfaces then dispatches frames to the actor
-- band workers instead of rendering on this thread, and the single surface canvas stays
-- hidden (the workers' strip labels replace it).
function FPRenderer:SetParallelSurfaces(mgr)
	self._parallel = mgr
	self._surfaceCanvas.Visible = false
	-- If textures were already loaded before the manager attached, configure immediately.
	if self._floorTexLUT or self._ceilingTexLUT then
		self:_configureParallel()
	end
end

-- The container Frame FP visuals live under; ParallelSurfaces parents its band strips here
-- so Show/Hide and ZIndex layering keep working unchanged.
function FPRenderer:GetContainer(): Frame
	return self._container
end

-- Pushes the current surface dimensions + texture LUTs to the band workers. Called whenever
-- either changes (InitSurfaceTextures, SetQuality). No-op without a parallel manager.
function FPRenderer:_configureParallel()
	if not self._parallel then return end
	self._parallel:Configure(
		self._surfaceW, self._surfaceH, LUT_MAX,
		self._floorTexLUT, self._floorTexW, self._floorTexH,
		self._ceilingTexLUT, self._ceilingTexW, self._ceilingTexH
	)
end

-- Attaches the ParallelWalls manager: RenderWalls then packs per-column lighting/appearance
-- data and RenderSprites dispatches the frame to the strip workers instead of drawing on this
-- thread, and the single wall canvas stays hidden (the workers' strip labels replace it).
function FPRenderer:SetParallelWalls(mgr)
	self._parallelWalls = mgr
	self._wallCanvas.Visible = false
	self:_configureParallelWalls()
end

-- Pushes the wall dimensions + texture payloads to the wall strip workers and rebuilds the
-- id -> packet-index maps the pack loops write. Called whenever either changes
-- (InitWallTextures, InitSpriteTextures, SetQuality). No-op without a parallel manager.
function FPRenderer:_configureParallelWalls()
	local mgr = self._parallelWalls
	if not mgr then return end
	local wallList, wallIdx = {}, {}
	for texId, data in pairs(self._wallTexCache) do
		wallList[#wallList + 1] = { lut = data.lut, w = data.w, h = data.h }
		wallIdx[texId] = #wallList
	end
	local sprList, sprIdx = {}, {}
	for assetId, data in pairs(self._spriteTexCache) do
		sprList[#sprList + 1] = { buf = data.buf, w = data.w, h = data.h }
		sprIdx[assetId] = #sprList
	end
	self._wallTexIdx   = wallIdx
	self._spriteTexIdx = sprIdx
	self._pwCols   = buffer.create(self._wallW * 16)
	self._pwPacked = false
	mgr:Configure(self._wallW, WALL_H, LUT_MAX, wallList, sprList)
end

-- Call this when the active room changes so wall colors/textures reflect the new room's textureSet.
function FPRenderer:SetRoomData(roomData)
	self._roomData = roomData
	self._roomLighting = roomData and roomData.lighting  -- may be nil
end

-- Stores the LightingConfig table (or a live-edited copy from the debug panel).
-- Called once at startup and whenever the debug panel mutates a value.
function FPRenderer:SetLightingConfig(cfg)
	self._lightingConfig = cfg
end

-- Stores the baked static-emitter lightmap for the current room (from Lighting.bakeEmitters). nil = the
-- room has no emitters, so the render paths skip emitter sampling. Re-pushed on room transitions.
function FPRenderer:SetEmitters(map)
	self._emitterMap = map
end

-- Sprite lighting sources (kept separate from the surface map so a player is NOT lit by their own
-- flashlight). staticMap = the room's baked static emitters; dynamicList = the live remote-player
-- emitters (each tagged with `id`), summed per sprite excluding the sprite's own id. Either may be nil.
function FPRenderer:SetSpriteEmitters(staticMap, dynamicList)
	self._spriteBaseMap   = staticMap
	self._dynamicEmitters = dynamicList
end

-- Provides the global TileTypes table used by GetWallAppearance. Call once after construction;
-- TileTypes is room-independent so it does not need to be updated on room transitions.
function FPRenderer:SetTileTypes(tileTypes)
	self._tileTypes = tileTypes
end

function FPRenderer:SetQuality(tier, raycastEngine)
	local QUALITY_PRESETS = {
		Low    = { surfaceW = 120, surfaceH = 68,  surfaceRate = 3, wallW = 120 },
		Medium = { surfaceW = 240, surfaceH = 135, surfaceRate = 2, wallW = 180 },
		High   = { surfaceW = 480, surfaceH = 270, surfaceRate = 1, wallW = 240 },
		Ultra  = { surfaceW = 480, surfaceH = 540, surfaceRate = 1, wallW = 240 },
	}
	local preset = QUALITY_PRESETS[tier]
	if not preset then
		warn("FPRenderer:SetQuality — unknown tier:", tier)
		return
	end
	self._surfaceW     = preset.surfaceW
	self._surfaceH     = preset.surfaceH
	self._surfaceRate  = preset.surfaceRate
	self._wallW        = preset.wallW
	self._surfaceFrame = 0  -- reset frame counter so new rate takes effect immediately

	if raycastEngine then
		raycastEngine:RebuildRays(self._wallW, raycastEngine._fov)
	end

	if self._surfaceEditImg then
		self._surfaceEditImg:Destroy()
		local AssetService = game:GetService("AssetService")
		local newSurface = AssetService:CreateEditableImage({
			Size = Vector2.new(self._surfaceW, self._surfaceH)
		})
		self._surfaceEditImg             = newSurface
		self._surfaceCanvas.ImageContent = Content.fromObject(newSurface)
		self._surfaceBuffer              = buffer.create(self._surfaceW * self._surfaceH * 4)
		-- Resize per-column lighting scratch to match the new surface width.
		self._surfaceRayLen              = table.create(self._surfaceW, 1)
		self._surfaceConeTerm            = table.create(self._surfaceW, 1)
		self._surfaceRelH2               = table.create(self._surfaceW, 0)
		self._surfSkipTop                = table.create(self._surfaceW, math.huge)
		self._surfSkipBot                = table.create(self._surfaceW, -1)
		self._surfaceBScratch            = table.create(math.floor((self._surfaceW - 1) * INV_EM_STRIDE) + 2, 0)
		self:_configureParallel()  -- band workers must re-init for the new dimensions
	end
	if self._wallEditImg then
		self._wallEditImg:Destroy()
		local AssetService = game:GetService("AssetService")
		local newWall = AssetService:CreateEditableImage({
			Size = Vector2.new(self._wallW, WALL_H)
		})
		self._wallEditImg             = newWall
		self._wallCanvas.ImageContent = Content.fromObject(newWall)
		self._wallBuffer              = buffer.create(self._wallW * WALL_H * 4)
		self._depthBuffer             = table.create(self._wallW, math.huge)
		self._wallRelV2               = table.create(WALL_H, 0)
		self._wallTop                 = table.create(self._wallW, math.huge)
		self._wallBot                 = table.create(self._wallW, -math.huge)
		self:_configureParallelWalls()  -- strip workers must re-init for the new wall width
	end
end

function FPRenderer:GetWallW()
	return self._wallW
end

-- Renders wall geometry into the wall EditableImage per-pixel with correct V coordinate mapping.
-- px, py: player world position in pixels; angle: player view angle in radians. Both feed the
-- player-attached dynamic light in computeBrightness. fov (radians) is only used by the
-- "flashlight" mode to map columns/rows into view-relative angles; nil is tolerated (no rounding).
function FPRenderer:RenderWalls(slices, pitchOffset, px, py, angle, fov)
	if not self._wallEditImg or not self._wallBuffer then return end

	local wallW  = self._wallW
	local wallH  = WALL_H
	local outBuf = self._wallBuffer

	-- Resolve the effective lighting config once. Room-level overrides win over global.
	-- Merge shallowly — only top-level keys.
	local baseCfg = self._lightingConfig or {}
	local roomLt  = self._roomLighting or {}
	local cfg = {
		ambientLight = roomLt.ambientLight or baseCfg.ambientLight or 1.0,
		roomAmbient  = roomLt.ambientLight,  -- used inside computeBrightness
		playerLight  = roomLt.playerLight  or baseCfg.playerLight,
	}
	-- Master disable: behave as ambientLight=1.0 with no player light. Neutralize the resolved cfg so
	-- computeBrightness AND the inline surface/wall/sprite paths all read the full-bright state.
	local lightingOn = if roomLt.enabled ~= nil then roomLt.enabled else baseCfg.enabled
	if lightingOn == false then
		cfg.ambientLight, cfg.roomAmbient, cfg.playerLight, cfg.enabled = 1.0, nil, nil, false
	end
	-- Static emitters: additive per COLUMN (one world point = the hit tile center). nil when the room
	-- has no emitters or lighting is disabled (full-bright must stay flat), so the loop skips it.
	local emap = if lightingOn == false then nil else self._emitterMap
	px    = px or 0
	py    = py or 0
	angle = angle or 0

	-- Reset depth buffer to infinity so columns with no wall hit don't occlude sprites.
	local depthBuffer = self._depthBuffer
	if depthBuffer then
		for i = 1, wallW do
			depthBuffer[i] = math.huge
		end
	end

	-- Reset the per-column opaque extents to "empty" (top=huge, bot=-huge) so columns with
	-- no wall hit never occlude the surfaces behind them.
	local wallTop = self._wallTop
	local wallBot = self._wallBot
	if wallTop then
		for i = 1, wallW do
			wallTop[i] = math.huge
			wallBot[i] = -math.huge
		end
	end

	local appearanceCache = {}

	-- po is trusted: FPController clamps _pitchAngle so |pitchOffset| <= CANVAS_H * 0.75.
	-- horizonPx matches the RenderSurfaces formula: scale pitch from canvas pixels
	-- into wall-buffer pixels and offset from the buffer's vertical centre.
	local po        = pitchOffset or 0
	local horizonPx = wallH / 2 - po * (wallH / CANVAS_H)

	-- Flashlight-mode setup: round the beam by combining a per-column horizontal angle with a
	-- per-row vertical angle. relV2[row] is precomputed once here (constant across columns; only
	-- horizonPx/pitch changes it); relH2 for each column is computed inline in the loop below.
	-- radial/cone keep the single-b-per-column path via computeBrightness.
	local pl         = cfg.playerLight
	local flashMode  = pl and pl.enabled and pl.mode == "flashlight" and fov ~= nil
	local planeScale = if fov then math.tan(fov * 0.5) else 0
	local coneAngle  = if flashMode then pl.coneAngle else 0
	local coneEdge   = if flashMode then pl.coneEdge  else 0
	-- Inlined flashlightTerm constants: term = clamp((fOuter2 - theta2) * fInvRim, 0, 1) is
	-- the same piecewise-linear taper, but inlining avoids a per-pixel function call — which
	-- the interpreter (production clients get no native codegen) pays dearly for. The
	-- coneEdge <= 0 degenerate case collapses to a hard cutoff via the huge fInvRim.
	local fOuter  = coneAngle + coneEdge
	local fOuter2 = fOuter * fOuter
	local fInner2 = coneAngle * coneAngle
	local fInvRim = if fOuter2 > fInner2 then 1 / (fOuter2 - fInner2) else 1e30

	-- Parallel-walls path: resolve everything room/world-dependent per column (appearance,
	-- fog/side/emitter lighting, texture index + X) into the 16-byte-per-column packet (see
	-- WallStripWorker's layout doc); the strip workers do all pixel work. The lighting and
	-- appearance resolution here MIRRORS the draw loop below — keep them in sync. Depth and
	-- occlusion extents are still maintained for the single-thread fallbacks.
	local pwalls = self._parallelWalls
	if pwalls and pwalls:IsConfigured() and self._pwCols then
		local pb         = self._pwCols
		local wallTexIdx = self._wallTexIdx
		for col = 1, wallW do
			local off   = (col - 1) * 16
			local slice = slices[col]
			if not slice then
				buffer.writeu8(pb, off + 14, 0)
				continue
			end

			local dist = slice.distance
			local side = slice.side
			local u    = slice.u or 0
			if depthBuffer then depthBuffer[col] = dist end

			local wallHeightPx = math.clamp(wallH / dist, 0, wallH * 4)
			local halfH        = wallHeightPx / 2
			local drawStart = math.max(1,     math.floor(horizonPx - halfH))
			local drawEnd   = math.min(wallH, math.floor(horizonPx + halfH))
			if wallTop then
				wallTop[col] = drawStart
				wallBot[col] = drawEnd
			end

			-- Sector-engine slices (SectorRaycaster; texId ~= nil) carry their own
			-- appearance and an exact lighting world point — no tile to look up.
			local sectorTexId = slice.texId
			local hasRoomTile = not sectorTexId and self._roomData and slice.tileX and slice.tileX >= 0 and slice.tileY >= 0
			local appearance = nil
			if hasRoomTile then
				local cacheKey = slice.tileY * 10000 + slice.tileX
				appearance = appearanceCache[cacheKey]
				if not appearance then
					appearance = GetWallAppearance(
						self._roomData, self._tileTypes, slice.tileY + 1, slice.tileX + 1
					)
					appearanceCache[cacheKey] = appearance
				end
			end
			local tileAmbient = if sectorTexId then slice.light else appearance and appearance.light
			local wx = if sectorTexId then slice.wx else (slice.tileX or 0) + 0.5
			local wy = if sectorTexId then slice.wy else (slice.tileY or 0) + 0.5
			local emitterAdd = if emap then sampleEmitters(emap, wx, wy) * math.clamp(1 - dist / MAX_DIST, 0, 1) else 0

			local bA, plPart
			if flashMode then
				local ambient = tileAmbient or (cfg.roomAmbient or cfg.ambientLight or 1.0)
				local fogF    = math.clamp(1 - dist / MAX_DIST, 0, 1)
				local shade   = if side == 1 then SIDE_DARK else 1.0
				bA = ambient * fogF * shade + emitterAdd
				local dx = wx - px / TILE_SIZE
				local dy = wy - py / TILE_SIZE
				local falloff = math.clamp(1 - math.sqrt(dx*dx + dy*dy) / pl.radius, 0, 1)
				plPart = (falloff * falloff) * pl.intensity
			else
				bA = computeBrightness(px, py, wx, wy, dist, side, angle, cfg, tileAmbient) + emitterAdd
				if bA > 1 then bA = 1 end
				plPart = 0
			end

			buffer.writef32(pb, off,     dist)
			buffer.writef32(pb, off + 4, bA)
			buffer.writef32(pb, off + 8, plPart)

			-- Texture / solid-color / grey-fog resolution mirrors the draw loop's fallback
			-- order. A cache entry without a packet index (texture loaded after the last
			-- configure) falls back to solid color for the frames until the re-configure.
			-- Sector slices have no solid-color appearance, so an unloaded (async init)
			-- sector texture packs as grey fog until it lands in the cache.
			local packed = false
			if sectorTexId then
				local texData = self._wallTexCache[sectorTexId]
				local texIdx  = if texData and wallTexIdx then wallTexIdx[sectorTexId] else nil
				if texData and texIdx then
					buffer.writeu16(pb, off + 12, math.floor(u * texData.w) % texData.w)
					buffer.writeu8(pb, off + 14, texIdx)
					if wallTop and not texData.opaque then
						wallTop[col] = math.huge
					end
					packed = true
				end
			elseif hasRoomTile then
				local texId   = appearance.textures and appearance.textures.face
				local texData = if texId then self._wallTexCache[texId] else nil
				local texIdx  = if texData and wallTexIdx then wallTexIdx[texId] else nil
				if texData and texIdx then
					buffer.writeu16(pb, off + 12, math.floor(u * texData.w) % texData.w)
					buffer.writeu8(pb, off + 14, texIdx)
					if wallTop and not texData.opaque then
						wallTop[col] = math.huge
					end
					packed = true
				else
					local c = appearance.color
					buffer.writeu8(pb, off + 12, math.floor(c.R * 255))
					buffer.writeu8(pb, off + 13, math.floor(c.G * 255))
					buffer.writeu8(pb, off + 15, math.floor(c.B * 255))
					buffer.writeu8(pb, off + 14, 254)
					packed = true
				end
			end
			if not packed then
				buffer.writeu8(pb, off + 14, 255)  -- grey fog fallback
			end
		end
		self._pwPacked = true
		return  -- RenderSprites dispatches the packet (walls + sprites go in one message)
	end

	-- Zero the buffer so columns with no wall hit are fully transparent.
	buffer.fill(outBuf, 0, 0, wallW * wallH * 4)

	local wallRelV2  = self._wallRelV2
	if flashMode then
		local coneAspect = pl.coneAspect or 1.0
		local vScale     = (fov * 0.5) * SCREEN_ASPECT / coneAspect
		local invHalfH   = 1 / (wallH * 0.5)
		-- Vertical beam center: blend between the horizon (coneFollow 0, glued to the horizon)
		-- and the fixed screen center / crosshair (coneFollow 1, tracks vertical look).
		local coneFollow = pl.coneFollow or 1.0
		local vCenter    = horizonPx + coneFollow * (wallH * 0.5 - horizonPx)
		for row = 1, wallH do
			local relV = (row - vCenter) * invHalfH * vScale
			wallRelV2[row] = relV * relV
		end
	end

	for col = 1, wallW do
		local slice = slices[col]
		if not slice then continue end

		local dist = slice.distance
		local side = slice.side
		local u    = slice.u or 0

		-- Store wall distance for sprite depth testing.
		if depthBuffer then
			depthBuffer[col] = dist
		end

		-- Projected wall height in buffer pixels.
		local wallHeightPx = math.clamp(wallH / dist, 0, wallH * 4)
		local halfH        = wallHeightPx / 2
		-- drawStart/drawEnd in buffer pixel space, clamped to buffer bounds.
		local drawStart = math.max(1,     math.floor(horizonPx - halfH))
		local drawEnd   = math.min(wallH, math.floor(horizonPx + halfH))

		-- Record the opaque band this column will draw; RenderSurfaces (which runs after
		-- RenderWalls each frame) skips the floor/ceiling pixels the band covers. The
		-- textured path below un-records the column if it writes any non-opaque texel.
		if wallTop then
			wallTop[col] = drawStart
			wallBot[col] = drawEnd
		end

		-- Off-buffer column (extreme pitch): nothing to draw, and the extents above already
		-- encode an empty band. Also guards the flashlight row-lerp below from indexing
		-- wallRelV2 past WALL_H (drawStart can exceed the buffer when the range is empty).
		if drawEnd < drawStart then continue end

		-- Resolve wall appearance for this column first so the per-tile ambient override
		-- (appearance.light) can feed the brightness computation below.
		-- Sector-engine slices (SectorRaycaster; texId ~= nil) carry their own
		-- appearance and an exact lighting world point — no tile to look up.
		local sectorTexId = slice.texId
		local hasRoomTile = not sectorTexId and self._roomData and slice.tileX and slice.tileX >= 0 and slice.tileY >= 0
		local appearance = nil
		if hasRoomTile then
			local cacheKey = slice.tileY * 10000 + slice.tileX
			appearance = appearanceCache[cacheKey]
			if not appearance then
				appearance = GetWallAppearance(
					self._roomData, self._tileTypes, slice.tileY + 1, slice.tileX + 1
				)
				appearanceCache[cacheKey] = appearance
			end
		end

		-- Ambient (fog) + side shading + player light. The wall hit world point in tile
		-- units is the center of the hit tile (precise enough for lighting at this fidelity).
		-- tileX/tileY may be nil/negative on the grey-fog fallback path; default to 0.
		local tileAmbient = if sectorTexId then slice.light else appearance and appearance.light  -- nil if no override
		local wx = if sectorTexId then slice.wx else (slice.tileX or 0) + 0.5
		local wy = if sectorTexId then slice.wy else (slice.tileY or 0) + 0.5

		-- Static-emitter contribution for this column's world point (constant down the column). Fogged
		-- by the column's ray distance so a far wall beyond the fog stays dark (matches the surfaces).
		local emitterAdd = if emap then sampleEmitters(emap, wx, wy) * math.clamp(1 - dist / MAX_DIST, 0, 1) else 0

		-- radial/cone resolve to a single brightness for the whole column. flashlight instead
		-- splits it into an ambient/fog/side base plus a player-light magnitude (plPart), which
		-- the per-row loops shape by the round beam (inlined taper of relH2col + relV2[row]).
		local b, baseB, plPart, relH2col
		if flashMode then
			local ambient = tileAmbient or (cfg.roomAmbient or cfg.ambientLight or 1.0)
			local fog     = math.clamp(1 - dist / MAX_DIST, 0, 1)
			local shade   = if side == 1 then SIDE_DARK else 1.0
			-- Fold emitter light into the base; the per-row loop re-clamps after adding the beam.
			baseB = ambient * fog * shade + emitterAdd
			local dx = wx - px / TILE_SIZE
			local dy = wy - py / TILE_SIZE
			local falloff = math.clamp(1 - math.sqrt(dx*dx + dy*dy) / pl.radius, 0, 1)
			plPart = (falloff * falloff) * pl.intensity
			local a  = math.atan((2 * (col - 1) / wallW - 1) * planeScale)  -- column's horizontal angle
			relH2col = a * a
		else
			b = computeBrightness(px, py, wx, wy, dist, side, angle, cfg, tileAmbient) + emitterAdd
			if b > 1 then b = 1 end
		end

		local texData = nil
		if sectorTexId then
			-- Sector slice: texture comes straight from the hit sidedef. Unloaded
			-- (async init) or untextured falls to the grey fog loop below.
			texData = self._wallTexCache[sectorTexId]
		elseif hasRoomTile then
			local texId = appearance.textures and appearance.textures.face
			if texId then
				texData = self._wallTexCache[texId]
			end
			-- If no texture found in cache, fall back to solid colored pixels.
			if not texData then
				local c  = appearance.color
				local cr = c.R * 255
				local cg = c.G * 255
				local cb = c.B * 255
				for row = drawStart, drawEnd do
					local bb = b
					if flashMode then
						local t = (fOuter2 - relH2col - wallRelV2[row]) * fInvRim
						if t > 1 then t = 1 elseif t < 0 then t = 0 end
						bb = baseB + plPart * t
						if bb > 1 then bb = 1 end
					end
					local dstOff = ((row - 1) * wallW + (col - 1)) * 4
					buffer.writeu8(outBuf, dstOff,     math.floor(cr * bb))
					buffer.writeu8(outBuf, dstOff + 1, math.floor(cg * bb))
					buffer.writeu8(outBuf, dstOff + 2, math.floor(cb * bb))
					buffer.writeu8(outBuf, dstOff + 3, 255)
				end
				continue
			end
		end
		if not texData then
			-- No roomData, or a sector texture that has not finished its async
			-- load: grey fog fallback.
			for row = drawStart, drawEnd do
				local bb = b
				if flashMode then
					local t = (fOuter2 - relH2col - wallRelV2[row]) * fInvRim
					if t > 1 then t = 1 elseif t < 0 then t = 0 end
					bb = baseB + plPart * t
					if bb > 1 then bb = 1 end
				end
				local g = math.floor(bb * 140)
				local dstOff = ((row - 1) * wallW + (col - 1)) * 4
				buffer.writeu8(outBuf, dstOff,     g)
				buffer.writeu8(outBuf, dstOff + 1, g)
				buffer.writeu8(outBuf, dstOff + 2, g)
				buffer.writeu8(outBuf, dstOff + 3, 255)
			end
			continue
		end

		-- Textured wall column: LUT-shaded texel copy per pixel (see buildLUT).
		local texLUT      = texData.lut
		local texW        = texData.w
		local texH        = texData.h
		local levelStride = texW * texH * 4
		-- texX: horizontal texture coordinate from U.
		local texX = math.floor(u * texW) % texW

		-- A non-opaque wall texture means the surfaces behind this column can show through,
		-- so the occlusion band must not claim it (opacity is scanned once at load).
		if wallTop and not texData.opaque then
			wallTop[col] = math.huge
		end

		-- V stepping: (row - top) / wallHeightPx * texH advances by a constant per row, so
		-- accumulate it instead of recomputing the division per pixel. floor+mod on the
		-- accumulator produces the same texel the old per-pixel formula did.
		local tyStep = texH / wallHeightPx
		local ty     = (drawStart - (horizonPx - halfH)) * tyStep

		-- Destination walks straight down the column; one add per row replaces the
		-- recomputed ((row-1)*wallW + col-1)*4 per pixel.
		local dstOff  = ((drawStart - 1) * wallW + (col - 1)) * 4
		local dstStep = wallW * 4

		-- Rows are drawn in RUNS sharing one texel + LUT level: when the wall is magnified
		-- (hugging it — the full-height 240x540 worst case) tyStep << 1, so floor(ty) holds
		-- for many consecutive rows and each run costs one shaded-texel fetch plus a bare
		-- writeu32 per row. radial/cone: the level is fixed for the whole column. flashlight:
		-- brightness is evaluated exactly every EM_STRIDE rows and lerped between (runs also
		-- break there); the level is held per run, which is within the LUT's own step size.
		-- Fold the column's horizontal term into the taper. relH2col is only assigned in
		-- flashlight mode (radial/cone leave it nil), and relH2A is only read there too —
		-- the chunk-refresh block never runs when bCount seeds to huge.
		local relH2A = if flashMode then fOuter2 - relH2col else 0
		local lvlOff = 0
		local bCur, bStep, bCount = 0, 0, math.huge  -- huge = "never refresh" (radial/cone)
		if flashMode then
			local t0 = (relH2A - wallRelV2[drawStart]) * fInvRim
			if t0 > 1 then t0 = 1 elseif t0 < 0 then t0 = 0 end
			bCur = baseB + plPart * t0
			if bCur > 1 then bCur = 1 end
			bCount = 0  -- force the first chunk refresh
		else
			lvlOff = levelStride * math.floor(b * LUT_MAX + 0.5)
		end

		local row = drawStart
		while row <= drawEnd do
			if bCount == 0 then
				local nr = row + EM_STRIDE
				if nr > drawEnd then nr = drawEnd end
				local t = (relH2A - wallRelV2[nr]) * fInvRim
				if t > 1 then t = 1 elseif t < 0 then t = 0 end
				local bNext = baseB + plPart * t
				if bNext > 1 then bNext = 1 end
				-- Flat chunk: brightness unchanged (within a fraction of a LUT level)
				-- EM_STRIDE ahead means this row is in a clamped region of the taper (pool
				-- core or outside the beam), not the rim. Probe EM_FLAT ahead and take the
				-- long chunk if still flat — the taper is unimodal down a column and the
				-- pool spans far more than EM_FLAT rows, so flat endpoints imply flat
				-- between; texel runs then reach full length.
				local d = bNext - bCur
				if d < FLAT_EPS and d > -FLAT_EPS and nr < drawEnd then
					local fr = row + EM_FLAT
					if fr > drawEnd then fr = drawEnd end
					local tf = (relH2A - wallRelV2[fr]) * fInvRim
					if tf > 1 then tf = 1 elseif tf < 0 then tf = 0 end
					local bFar = baseB + plPart * tf
					if bFar > 1 then bFar = 1 end
					local df = bFar - bCur
					if df < FLAT_EPS and df > -FLAT_EPS then
						nr, bNext = fr, bFar  -- lerp toward the exact far sample: no drift
					end
				end
				if nr > row then
					bStep  = (bNext - bCur) / (nr - row)
					bCount = nr - row
				else
					bStep, bCount = 0, 1
				end
			end
			if flashMode then
				lvlOff = levelStride * math.floor(bCur * LUT_MAX + 0.5)
			end

			local tyF  = math.floor(ty)
			local texY = tyF % texH
			-- Rows until the texel row advances (always >= 1); clamp to the column end and
			-- the brightness-chunk boundary.
			local run = math.ceil((tyF + 1 - ty) / tyStep)
			local rem = drawEnd - row + 1
			if run > rem then run = rem end
			if run > bCount then run = bCount end

			local val = buffer.readu32(texLUT, lvlOff + (texY * texW + texX) * 4)
			for _ = 1, run do
				buffer.writeu32(outBuf, dstOff, val)
				dstOff += dstStep
			end

			ty += tyStep * run
			row += run
			bCur += bStep * run
			bCount -= run
		end
	end

	Profiler.Begin("fp.walls.commit")
	self._wallEditImg:WritePixelsBuffer(
		Vector2.new(0, 0), Vector2.new(wallW, wallH), outBuf
	)
	Profiler.End("fp.walls.commit")
end

-- (Re)creates the wall render target, reusable buffers, and per-column scratch,
-- and empties the wall texture cache. Shared by both wall texture loaders below.
function FPRenderer:_resetWallTargets()
	local AssetService = game:GetService("AssetService")

	-- Destroy any previous render target before creating anew: EditableImages count against
	-- a hard client memory budget, so room swaps must not leak the old image until GC.
	if self._wallEditImg then
		self._wallEditImg:Destroy()
	end
	local renderTarget = AssetService:CreateEditableImage({
		Size = Vector2.new(self._wallW, WALL_H)
	})
	self._wallEditImg = renderTarget
	self._wallCanvas.ImageContent = Content.fromObject(renderTarget)

	-- Pre-allocate reusable buffer — avoids 1MB+ allocation per frame.
	self._wallBuffer = buffer.create(self._wallW * WALL_H * 4)

	-- Pre-allocate depth buffer matching wall width.
	-- Stores wall distance per column for sprite occlusion testing.
	self._depthBuffer = table.create(self._wallW, math.huge)

	-- Pre-allocate per-row vertical-angle scratch for flashlight mode (WALL_H is constant, so
	-- this is sized once; contents are recomputed per RenderWalls call as the pitch changes).
	self._wallRelV2 = table.create(WALL_H, 0)

	-- Pre-allocate per-column opaque wall extents for the surface occlusion skip.
	self._wallTop = table.create(self._wallW, math.huge)
	self._wallBot = table.create(self._wallW, -math.huge)

	-- Visible once the render target is linked; grey fog works even without textures.
	-- In parallel-walls mode the workers' strip labels replace this canvas.
	self._wallCanvas.Visible = self._parallelWalls == nil

	self._wallTexCache = {}
end

-- Loads one wall texture into the cache: raw RGBA buffer + colormap LUT + opacity
-- scan, resolution-capped first. No-op when already cached; a failed fetch warns
-- and that texture's columns fall back to solid color / grey fog.
function FPRenderer:_loadWallTexture(texId)
	if self._wallTexCache[texId] then return end
	local AssetService = game:GetService("AssetService")
	local ok, result = pcall(function()
		return AssetService:CreateEditableImageAsync(texId)
	end)
	if ok then
		local texSize = result.Size
		local texW    = texSize.X
		local texH    = texSize.Y
		-- Pre-cache the entire texture as a raw RGBA byte buffer (per-frame
		-- ReadPixelsBuffer calls would stall the render thread). Layout: pixel (x,y)
		-- starts at 0-based byte offset (y*texW + x)*4. The render path shades via
		-- the colormap `lut` (see buildLUT); `opaque` gates the occlusion band.
		local rawBuf = result:ReadPixelsBuffer(
			Vector2.new(0, 0), Vector2.new(texW, texH)
		)
		result:Destroy()  -- release the source EditableImage's budget immediately
		-- Cap resolution BEFORE the LUT build (see downscaleToCap); uploads decode at
		-- their true size regardless of the declared textureSize in TileTypes.
		local capped, cw, ch = downscaleToCap(rawBuf, texW, texH, TEX_CAP)
		print(string.format(
			"[TDFrame] wall texture %s: %dx%d -> %dx%d", texId, texW, texH, cw, ch
		))
		self._wallTexCache[texId] = {
			buf    = capped,
			lut    = buildLUT(capped, cw, ch),
			opaque = isOpaque(capped, cw, ch),
			w      = cw,
			h      = ch,
		}
	else
		warn("FPRenderer: failed to load wall texture:", texId, result)
	end
end

-- Called once after construction (and again on room transitions) to load all unique wall
-- textures from TileTypes for the room's textureSet and create the wall render target and
-- reusable buffer. Runs async so the caller is not blocked.
function FPRenderer:InitWallTextures(roomData, tileTypes)
	self:_resetWallTargets()

	local setName = if (tileTypes and roomData) then roomData.textureSet else nil
	if not setName then
		self:_configureParallelWalls()
		return
	end

	-- Load all unique WALL textures from TileTypes for the room's texture set. Walkable tile
	-- types (floors) never render as wall columns, so their textures are skipped — caching
	-- them here would cost a full LUT each for nothing (the floor's texture is loaded by
	-- InitSurfaceTextures instead).
	for _, tileDef in pairs(tileTypes) do
		local textureSet = if tileDef.walkable then nil else tileDef.textureSets and tileDef.textureSets[setName]
		local texId      = textureSet and textureSet.textures and textureSet.textures.face
		if texId then
			self:_loadWallTexture(texId)
		end
	end

	-- Ship the (re)loaded wall texture set to the strip workers.
	self:_configureParallelWalls()
end

-- Sector-engine variant: loads an explicit list of wall texture asset ids (the
-- unique sidedef textures of a sector map) instead of resolving through TileTypes.
function FPRenderer:InitWallTexturesFromIds(texIds)
	self:_resetWallTargets()
	for _, texId in ipairs(texIds) do
		self:_loadWallTexture(texId)
	end
	self:_configureParallelWalls()
end

-- Called once after construction (and again on room transitions) to load both the floor and
-- ceiling textures and create the unified render target. Runs async; surfaceCanvas stays
-- hidden until the render target is linked. Floor texture is resolved from TileTypes[1] using
-- the room's textureSet; ceiling still comes from roomData.ceiling. Either may resolve to nil.
-- Thin resolver over InitSurfaceTexturesFromIds, which the sector engine calls directly with
-- its per-sector floor/ceiling texture ids.
function FPRenderer:InitSurfaceTextures(roomData, tileTypes, ceilingTexId)
	local setName    = roomData and roomData.textureSet
	local floorDef   = tileTypes and tileTypes[1]
	local floorSet   = floorDef and setName and floorDef.textureSets and floorDef.textureSets[setName]
	local floorTexId = floorSet and floorSet.textures and floorSet.textures.face
	self:InitSurfaceTexturesFromIds(floorTexId, ceilingTexId)
end

function FPRenderer:InitSurfaceTexturesFromIds(floorTexId, ceilingTexId)
	local AssetService = game:GetService("AssetService")

	-- Destroy any previous render target before creating anew (EditableImage budget; see
	-- InitWallTextures).
	if self._surfaceEditImg then
		self._surfaceEditImg:Destroy()
	end
	local renderTarget = AssetService:CreateEditableImage({
		Size = Vector2.new(self._surfaceW, self._surfaceH)
	})
	self._surfaceEditImg             = renderTarget
	self._surfaceCanvas.ImageContent = Content.fromObject(renderTarget)
	-- In parallel mode the workers' band strips are the visible surface; keep this hidden.
	self._surfaceCanvas.Visible      = self._parallel == nil
	-- Pre-allocate reusable buffer — avoids 1MB allocation per frame in RenderSurfaces.
	self._surfaceBuffer              = buffer.create(self._surfaceW * self._surfaceH * 4)
	-- Pre-allocate per-column lighting scratch (see FPRenderer.new for rationale).
	self._surfaceRayLen              = table.create(self._surfaceW, 1)
	self._surfaceConeTerm            = table.create(self._surfaceW, 1)
	self._surfaceRelH2               = table.create(self._surfaceW, 0)
	self._surfSkipTop                = table.create(self._surfaceW, math.huge)
	self._surfSkipBot                = table.create(self._surfaceW, -1)
	self._surfaceBScratch            = table.create(math.floor((self._surfaceW - 1) * INV_EM_STRIDE) + 2, 0)

	if floorTexId then
		local ok, result = pcall(function()
			return AssetService:CreateEditableImageAsync(floorTexId)
		end)
		if ok then
			local texSize = result.Size
			local texW    = texSize.X
			local texH    = texSize.Y
			-- Raw RGBA byte buffer + colormap LUT, capped like the wall texture cache — this
			-- LUT is also copied into every parallel surface worker, so size matters most here.
			local rawBuf = result:ReadPixelsBuffer(Vector2.new(0, 0), Vector2.new(texW, texH))
			result:Destroy()  -- release the source EditableImage's budget immediately
			local capped, cw, ch = downscaleToCap(rawBuf, texW, texH, TEX_CAP)
			print(string.format("[TDFrame] floor texture: %dx%d -> %dx%d", texW, texH, cw, ch))
			self._floorTexBuf = capped
			self._floorTexLUT = buildLUT(capped, cw, ch)
			self._floorTexW   = cw
			self._floorTexH   = ch
		else
			warn("FPRenderer: failed to load floor texture:", result)
			self._floorTexBuf = nil
			self._floorTexLUT = nil
		end
	end

	if ceilingTexId then
		local ok, result = pcall(function()
			return AssetService:CreateEditableImageAsync(ceilingTexId)
		end)
		if ok then
			local texSize = result.Size
			local texW    = texSize.X
			local texH    = texSize.Y
			local rawBuf = result:ReadPixelsBuffer(Vector2.new(0, 0), Vector2.new(texW, texH))
			result:Destroy()  -- release the source EditableImage's budget immediately
			local capped, cw, ch = downscaleToCap(rawBuf, texW, texH, TEX_CAP)
			print(string.format("[TDFrame] ceiling texture: %dx%d -> %dx%d", texW, texH, cw, ch))
			self._ceilingTexBuf = capped
			self._ceilingTexLUT = buildLUT(capped, cw, ch)
			self._ceilingTexW   = cw
			self._ceilingTexH   = ch
		else
			warn("FPRenderer: failed to load ceiling texture:", result)
			self._ceilingTexBuf = nil
			self._ceilingTexLUT = nil
		end
	end

	-- Push the freshly built LUTs + dimensions to the parallel band workers (no-op without one).
	self:_configureParallel()
end

-- Renders floor and ceiling into the unified surface EditableImage in a single scanline pass.
-- Scanlines above horizonPx → ceiling; below → floor; at horizon → transparent.
-- At surfaceRate 1 this reads the per-column wall extents RenderWalls recorded earlier in the
-- SAME frame (GameManager always calls RenderWalls first) to skip pixels the wall canvas covers.
function FPRenderer:RenderSurfaces(px, py, angle, fov, pitchOffset)
	if not self._surfaceEditImg then return end

	self._surfaceFrame += 1
	if self._surfaceFrame % self._surfaceRate ~= 0 then return end

	local surfaceW = self._surfaceW
	local surfaceH = self._surfaceH

	local posX = px / TILE_SIZE
	local posY = py / TILE_SIZE

	-- Resolve the effective lighting config once (room overrides win over global).
	local baseCfg = self._lightingConfig or {}
	local roomLt  = self._roomLighting or {}
	local cfg = {
		ambientLight = roomLt.ambientLight or baseCfg.ambientLight or 1.0,
		roomAmbient  = roomLt.ambientLight,
		playerLight  = roomLt.playerLight  or baseCfg.playerLight,
	}
	-- Master disable: behave as ambientLight=1.0 with no player light. Neutralize the resolved cfg so
	-- computeBrightness AND the inline surface/wall/sprite paths all read the full-bright state.
	local lightingOn = if roomLt.enabled ~= nil then roomLt.enabled else baseCfg.enabled
	if lightingOn == false then
		cfg.ambientLight, cfg.roomAmbient, cfg.playerLight, cfg.enabled = 1.0, nil, nil, false
	end
	-- Disabled = fully flat (no fog): force the per-row ambient×fog base to 1.0 below.
	local disabled = lightingOn == false

	-- Parallel path: hand this frame to the actor band workers and skip the single-threaded
	-- render below entirely. The config is flattened to scalars because SendMessage copies
	-- payloads across VM boundaries every frame; workers mirror the exact math below.
	if self._parallel and self._parallel:IsConfigured() then
		local plc = cfg.playerLight
		self._parallel:Dispatch(px, py, angle, fov, pitchOffset or 0, {
			disabled   = disabled,
			ambient    = cfg.roomAmbient or cfg.ambientLight or 1.0,
			plEnabled  = (plc and plc.enabled) == true,
			mode       = plc and plc.mode,
			radius     = (plc and plc.radius) or 1,
			intensity  = (plc and plc.intensity) or 0,
			coneAngle  = (plc and plc.coneAngle) or 0,
			coneEdge   = (plc and plc.coneEdge) or 0,
			coneAspect = (plc and plc.coneAspect) or 1.0,
			coneFollow = (plc and plc.coneFollow) or 1.0,
		})
		return
	end

	-- Static emitters: additive per-pixel from the baked lightmap. Suppressed when lighting is
	-- disabled (full-bright / far-fade must stay flat), matching the top-down disabled short-circuit.
	local emap = if disabled then nil else self._emitterMap

	local dirX       = math.cos(angle)
	local dirY       = math.sin(angle)
	local halfFov    = fov / 2
	local planeScale = math.tan(halfFov)
	local planeX     = -dirY * planeScale
	local planeY     =  dirX * planeScale

	local rayDirX0 = dirX - planeX
	local rayDirY0 = dirY - planeY
	local rayDirX1 = dirX + planeX
	local rayDirY1 = dirY + planeY

	local posZ      = surfaceH / 2
	-- Scale pitch offset from canvas pixels to surface-buffer pixels.
	local horizonPx = posZ - (pitchOffset or 0) * (surfaceH / CANVAS_H)

	local floorLUT      = self._floorTexLUT
	local floorTexW     = self._floorTexW
	local floorTexH     = self._floorTexH
	local floorStride   = floorTexW * floorTexH * 4    -- bytes per LUT brightness level
	local ceilingLUT    = self._ceilingTexLUT
	local ceilingTexW   = self._ceilingTexW
	local ceilingTexH   = self._ceilingTexH
	local ceilingStride = ceilingTexW * ceilingTexH * 4

	local outBuf   = self._surfaceBuffer
	local bScratch = self._surfaceBScratch
	buffer.fill(outBuf, 0, 0, surfaceW * surfaceH * 4)

	-- Per-column lighting precompute (once per frame). For a floor/ceiling pixel the
	-- view-relative angle and the ray length depend only on the column and FOV, not the
	-- row/distance — so the cone taper and the radial ray length reduce to per-column
	-- constants. This keeps sqrt/atan out of the per-pixel loop while still evaluating the
	-- cone per column, which the old per-row midpoint sample could not do (it collapsed to
	-- the view axis, rel≡0, so cone mode never darkened floors/ceilings).
	--   rayLen[col]   = |rayDir| = sec(theta), where theta is the column's angle off view.
	--   coneTerm[col] = cone angular taper in [0,1]; 1.0 everywhere in radial mode.
	-- "flashlight" mode additionally stores the squared horizontal angle per column (relH2) and
	-- combines it per pixel with a per-row squared vertical angle (relV2) for a round beam.
	local rayLen    = self._surfaceRayLen
	local coneTerm  = self._surfaceConeTerm
	local relH2     = self._surfaceRelH2
	local pl        = cfg.playerLight
	local plEnabled = pl and pl.enabled
	local coneMode  = plEnabled and pl.mode == "cone"
	local flashMode = plEnabled and pl.mode == "flashlight"
	local usesCone  = coneMode or flashMode
	local coneAngle = if usesCone then pl.coneAngle else 0
	local coneEdge  = if usesCone then pl.coneEdge  else 0
	-- Inlined flashlightTerm constants (see RenderWalls): avoids a per-pixel function call,
	-- which the interpreter on production clients pays dearly for.
	local fOuter  = coneAngle + coneEdge
	local fOuter2 = fOuter * fOuter
	local fInner2 = coneAngle * coneAngle
	local fInvRim = if fOuter2 > fInner2 then 1 / (fOuter2 - fInner2) else 1e30
	for col = 1, surfaceW do
		local camX = 2 * (col - 1) / surfaceW - 1  -- camera-plane coord in [-1, 1)
		local tanT = camX * planeScale             -- tan of the column's view-relative angle
		rayLen[col] = math.sqrt(1 + tanT * tanT)   -- |rayDir| = sec(theta)
		if coneMode then
			local absRel = math.abs(math.atan(tanT))
			local term
			if absRel <= coneAngle then
				term = 1.0
			elseif absRel <= coneAngle + coneEdge then
				term = 1 - (absRel - coneAngle) / coneEdge
			else
				term = 0
			end
			coneTerm[col] = term
		elseif flashMode then
			local a = math.atan(tanT)  -- horizontal view-relative angle of this column
			relH2[col] = a * a
			coneTerm[col] = 1.0        -- unused on the flashlight path; kept defined
		else
			coneTerm[col] = 1.0
		end
	end

	-- Per-column occlusion band: map the wall pass's opaque per-column extents (RenderWalls
	-- always runs earlier in the same frame) into surface-buffer rows so the scanline loops
	-- can skip pixels the wall canvas covers. Both canvases stretch over the same screen, so
	-- rows correspond by surfaceH/WALL_H and columns by wallW/surfaceW. A surface column can
	-- overlap up to two wall columns; intersecting their bands (max top, min bot) plus a
	-- 1-row shrink per side keeps the skip conservative at silhouette edges. Only active at
	-- surfaceRate == 1 (High/Ultra): at lower rates the surface image persists across frames
	-- while the walls move, and stale skipped (transparent) pixels would flash black at wall
	-- edges when turning. skipTop = huge disables a column.
	local skipTop = self._surfSkipTop
	local skipBot = self._surfSkipBot
	local wallTop = self._wallTop
	local wallBot = self._wallBot
	if wallTop and wallBot and self._surfaceRate == 1 then
		local wallW    = self._wallW
		local rowScale = surfaceH / WALL_H
		local colScale = wallW / surfaceW
		for x = 1, surfaceW do
			local w0 = math.floor((x - 1) * colScale) + 1
			local w1 = math.ceil(x * colScale)
			if w1 > wallW then w1 = wallW end
			local T, B = -math.huge, math.huge
			for w = w0, w1 do
				local t = wallTop[w]
				local bt = wallBot[w]
				if t > T then T = t end
				if bt < B then B = bt end
			end
			skipTop[x] = math.floor(T * rowScale) + 2
			skipBot[x] = math.ceil(B * rowScale) - 2
		end
	else
		for x = 1, surfaceW do
			skipTop[x] = math.huge
		end
	end

	-- Ambient is per-frame (surfaces carry no per-tile override); player-light constants too.
	local ambient     = cfg.roomAmbient or cfg.ambientLight or 1.0
	local invRadius   = if plEnabled then 1 / pl.radius else 0
	local plIntensity = if plEnabled then pl.intensity  else 0
	-- Flashlight vertical mapping: normalized screen offset from the beam's vertical center,
	-- scaled into angle-space comparable to the horizontal half-FOV, tunable via coneAspect.
	-- vCenter blends between the horizon (coneFollow 0) and the crosshair / screen center
	-- (coneFollow 1, tracks vertical look); relV is measured from vCenter in the row loops.
	local coneAspect  = if flashMode then (pl.coneAspect or 1.0) else 1.0
	local coneFollow  = if flashMode then (pl.coneFollow or 1.0) else 0.0
	local vScale      = (fov * 0.5) * SCREEN_ASPECT / coneAspect
	local invHalfH    = 1 / (surfaceH * 0.5)
	local vCenter     = horizonPx + coneFollow * (surfaceH * 0.5 - horizonPx)

	for screenY = 1, surfaceH do
		local p = screenY - horizonPx

		if p > 0 and floorLUT then
			-- Floor scanline: perspective row distance from horizon.
			local rowDistance = posZ / p
			local stepX  = rowDistance * (rayDirX1 - rayDirX0) / surfaceW
			local stepY  = rowDistance * (rayDirY1 - rayDirY0) / surfaceW
			local floorX = posX + rowDistance * rayDirX0
			local floorY = posY + rowDistance * rayDirY0

			-- Ambient×fog is constant across the row; the player-light falloff and angular term
			-- are resolved per pixel. Cone/radial use the per-column coneTerm; flashlight combines
			-- the per-column relH2 with this row's relV2 for a round beam. Matches computeBrightness
			-- (ambient*fog + falloff*angTerm*intensity, shade=1).
			local fog        = math.clamp(1 - rowDistance / MAX_DIST, 0, 1)
			local ambientFog = if disabled then math.clamp((MAX_DIST - rowDistance) / FAR_FADE, 0, 1) else ambient * fog
			local relV       = (screenY - vCenter) * invHalfH * vScale
			local relV2      = relV * relV

			-- Incremental UV: floorX*texW advances by a constant per pixel, so accumulate it and
			-- take floor % texW — identical texel to the old double-floor formula (Lua % keeps
			-- negative accumulators in range) with two fewer floors and a multiply per pixel.
			local uAcc  = floorX * floorTexW
			local vAcc  = floorY * floorTexH
			local uStep = stepX * floorTexW
			local vStep = stepY * floorTexH

			-- Phase 1: exact brightness (ambient×fog + player light + fogged emitter) at every
			-- EM_STRIDE-th pixel into bScratch; the pixel loop lerps between boundaries. Every
			-- term varies smoothly along a row (linear fog, quadratic falloff, soft beam rim,
			-- bilinear lightmap), so stride-4 interpolation is visually identical while removing
			-- the per-pixel lighting math — pure interpreter dispatch savings on production
			-- clients, which get no native codegen.
			local stepXs = stepX * EM_STRIDE
			local stepYs = stepY * EM_STRIDE
			local sx, sy = floorX, floorY
			local nB = math.floor((surfaceW - 1) * INV_EM_STRIDE) + 2
			for ci = 1, nB do
				local xi = (ci - 1) * EM_STRIDE + 1
				if xi > surfaceW then xi = surfaceW end
				local f = 1 - rowDistance * rayLen[xi] * invRadius
				if f < 0 then f = 0 end
				f = f * f
				local angTerm
				if flashMode then
					local t = (fOuter2 - relH2[xi] - relV2) * fInvRim
					angTerm = if t > 1 then 1 elseif t < 0 then 0 else t
				else
					angTerm = coneTerm[xi]
				end
				local b = ambientFog + f * angTerm * plIntensity
				-- Fog the emitter (fog->0 at the horizon) so it never paints light on the far,
				-- fogged-to-black floor — which otherwise shows as a phantom horizon band.
				if emap then
					b += fog * sampleEmitters(emap, sx, sy)
				end
				bScratch[ci] = if b > 1 then 1 else b
				sx += stepXs
				sy += stepYs
			end

			-- Phase 2: lerp brightness across each chunk and copy LUT-shaded texels. The lerp
			-- state advances positionally (also across occlusion-skipped pixels), so scratch
			-- values stay exact at every chunk boundary regardless of skips.
			local ci     = 1
			local bCur   = bScratch[1]
			local bStep  = (bScratch[2] - bCur) * INV_EM_STRIDE
			local bCount = EM_STRIDE

			for screenX = 1, surfaceW do
				if bCount == 0 then
					ci += 1
					bCur   = bScratch[ci]
					bStep  = (bScratch[ci + 1] - bCur) * INV_EM_STRIDE
					bCount = EM_STRIDE
				end
				local b = bCur
				bCur += bStep
				bCount -= 1

				-- Occluded by the opaque wall band drawn on the canvas above: leave the pixel
				-- transparent (buffer was zero-filled) and just advance the accumulators.
				if screenY >= skipTop[screenX] and screenY <= skipBot[screenX] then
					uAcc += uStep
					vAcc += vStep
					continue
				end

				-- LUT-shaded texel copy: the brightness picks the pre-multiplied level.
				local tx = math.floor(uAcc) % floorTexW
				local ty = math.floor(vAcc) % floorTexH
				local srcOff = floorStride * math.floor(b * LUT_MAX + 0.5) + (ty * floorTexW + tx) * 4
				local dstOff = ((screenY - 1) * surfaceW + (screenX - 1)) * 4
				buffer.writeu32(outBuf, dstOff, buffer.readu32(floorLUT, srcOff))
				uAcc += uStep
				vAcc += vStep
			end
		elseif p < 0 and ceilingLUT then
			-- Ceiling scanline: mirror of floor with distance from horizon going upward.
			local rowDistance = posZ / math.abs(p)
			local stepX  = rowDistance * (rayDirX1 - rayDirX0) / surfaceW
			local stepY  = rowDistance * (rayDirY1 - rayDirY0) / surfaceW
			local floorX = posX + rowDistance * rayDirX0
			local floorY = posY + rowDistance * rayDirY0

			-- Per-pixel brightness from the per-column precompute (see floor branch for rationale).
			-- relV2 uses |screenY - horizonPx|, so ceiling rows (above the horizon) get the same
			-- symmetric vertical falloff as floor rows.
			local fog        = math.clamp(1 - rowDistance / MAX_DIST, 0, 1)
			local ambientFog = if disabled then math.clamp((MAX_DIST - rowDistance) / FAR_FADE, 0, 1) else ambient * fog
			local relV       = (screenY - vCenter) * invHalfH * vScale
			local relV2      = relV * relV

			-- Incremental UV + two-phase brightness (exact at EM_STRIDE boundaries, lerped
			-- between); see the floor branch for full rationale.
			local uAcc  = floorX * ceilingTexW
			local vAcc  = floorY * ceilingTexH
			local uStep = stepX * ceilingTexW
			local vStep = stepY * ceilingTexH

			-- Phase 1: exact brightness at chunk boundaries.
			local stepXs = stepX * EM_STRIDE
			local stepYs = stepY * EM_STRIDE
			local sx, sy = floorX, floorY
			local nB = math.floor((surfaceW - 1) * INV_EM_STRIDE) + 2
			for ci = 1, nB do
				local xi = (ci - 1) * EM_STRIDE + 1
				if xi > surfaceW then xi = surfaceW end
				local f = 1 - rowDistance * rayLen[xi] * invRadius
				if f < 0 then f = 0 end
				f = f * f
				local angTerm
				if flashMode then
					local t = (fOuter2 - relH2[xi] - relV2) * fInvRim
					angTerm = if t > 1 then 1 elseif t < 0 then 0 else t
				else
					angTerm = coneTerm[xi]
				end
				local b = ambientFog + f * angTerm * plIntensity
				-- Fog the emitter like the surface (see floor branch): kills the horizon phantom band.
				if emap then
					b += fog * sampleEmitters(emap, sx, sy)
				end
				bScratch[ci] = if b > 1 then 1 else b
				sx += stepXs
				sy += stepYs
			end

			-- Phase 2: lerp brightness and copy LUT-shaded texels.
			local ci     = 1
			local bCur   = bScratch[1]
			local bStep  = (bScratch[2] - bCur) * INV_EM_STRIDE
			local bCount = EM_STRIDE

			for screenX = 1, surfaceW do
				if bCount == 0 then
					ci += 1
					bCur   = bScratch[ci]
					bStep  = (bScratch[ci + 1] - bCur) * INV_EM_STRIDE
					bCount = EM_STRIDE
				end
				local b = bCur
				bCur += bStep
				bCount -= 1

				-- Occlusion skip; see the floor branch.
				if screenY >= skipTop[screenX] and screenY <= skipBot[screenX] then
					uAcc += uStep
					vAcc += vStep
					continue
				end

				-- LUT-shaded texel copy (see floor branch).
				local tx = math.floor(uAcc) % ceilingTexW
				local ty = math.floor(vAcc) % ceilingTexH
				local srcOff = ceilingStride * math.floor(b * LUT_MAX + 0.5) + (ty * ceilingTexW + tx) * 4
				local dstOff = ((screenY - 1) * surfaceW + (screenX - 1)) * 4
				buffer.writeu32(outBuf, dstOff, buffer.readu32(ceilingLUT, srcOff))
				uAcc += uStep
				vAcc += vStep
			end
		else
			-- Horizon row or no texture: buffer.fill already zeroed this row, skip it.
			continue
		end
	end

	Profiler.Begin("fp.surfaces.commit")
	self._surfaceEditImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(surfaceW, surfaceH), outBuf)
	Profiler.End("fp.surfaces.commit")
end

-- Loads all unique sprite textures referenced by spriteStates into _spriteTexCache.
-- Mirrors the InitWallTextures pattern: pcall + ReadPixelsBuffer + raw byte buffer per texture.
-- Both kind="asset" (asset ID) and kind="sheet" (sheet ID) entries are loaded.
function FPRenderer:InitSpriteTextures(spriteStates)
	local AssetService = game:GetService("AssetService")
	self._spriteTexCache = {}
	if not spriteStates then return end

	-- Collect all unique asset IDs from sprite states.
	local seen = {}
	for _, state in ipairs(spriteStates) do
		local assetData = state.asset
		if not assetData then continue end

		local assetId = nil
		if assetData.kind == "asset" then
			assetId = assetData.asset
		elseif assetData.kind == "sheet" then
			assetId = assetData.sheet
		end

		if assetId and assetId ~= "" and not seen[assetId] then
			seen[assetId] = true
			local ok, result = pcall(function()
				return AssetService:CreateEditableImageAsync(assetId)
			end)
			if ok then
				local texSize = result.Size
				local texW    = texSize.X
				local texH    = texSize.Y
				-- Raw RGBA byte buffer + colormap LUT, same pattern as the wall texture cache.
				-- `buf` is kept for the per-pixel alpha test (alpha is level-independent).
				local rawBuf  = result:ReadPixelsBuffer(
					Vector2.new(0, 0), Vector2.new(texW, texH)
				)
				result:Destroy()  -- release the source EditableImage's budget immediately
				-- No colormap LUT for sprites: sheets can't be downscaled (frame offsets are
				-- pixel-based) so a LUT would cost LUT_LEVELS x the full sheet size (~56MB for
				-- the 864x256 player sheet). RenderSprites shades per RUN from the raw buffer
				-- instead, which the run amortization makes just as cheap.
				print(string.format("[TDFrame] sprite texture %s: %dx%d", assetId, texW, texH))
				self._spriteTexCache[assetId] = { buf = rawBuf, w = texW, h = texH }
			else
				warn("FPRenderer: failed to load sprite texture:", assetId, result)
			end
		end
	end

	-- Ship the (re)loaded sprite texture set to the wall strip workers.
	self:_configureParallelWalls()
end

-- Renders billboard sprites into the wall buffer with per-column depth testing.
-- Sprites overdraw walls where they are closer than the wall distance recorded by RenderWalls.
-- Painter's algorithm: sprites are sorted back-to-front so closer sprites correctly overwrite farther.
-- Commits the wall buffer at the end — RenderWalls' earlier commit is harmlessly overwritten.
function FPRenderer:RenderSprites(spriteStates, px, py, angle, fov, pitchOffset)
	if not self._wallEditImg or not self._wallBuffer then return end
	if not self._depthBuffer then return end
	-- Parallel-walls path: the wall packet RenderWalls packed this frame ships together with
	-- the sprite setup list in ONE render message (walls then sprites draw into the same
	-- strip, preserving paint order), so this dispatch must run even with zero sprites.
	local pw = if self._parallelWalls and self._parallelWalls:IsConfigured() and self._pwPacked
		then self._parallelWalls else nil
	if not pw and (not spriteStates or #spriteStates == 0) then return end
	spriteStates = spriteStates or {}

	local wallW       = self._wallW
	local wallH       = WALL_H
	local outBuf      = self._wallBuffer
	local depthBuffer = self._depthBuffer

	-- po is trusted: FPController owns the pitch limit. horizonPx mirrors the
	-- RenderSurfaces formula so sprites and floor/ceiling share the same horizon.
	local po        = pitchOffset or 0
	local horizonPx = wallH / 2 - po * (wallH / CANVAS_H)

	-- Camera basis vectors for sprite projection.
	local dirX       = math.cos(angle)
	local dirY       = math.sin(angle)
	local halfFov    = fov / 2
	local planeScale = math.tan(halfFov)
	local planeX     = -dirY * planeScale
	local planeY     =  dirX * planeScale

	-- Convert player position to tile units.
	local posX = px / TILE_SIZE
	local posY = py / TILE_SIZE

	-- Resolve the effective lighting config once (room overrides win over global).
	local baseCfg = self._lightingConfig or {}
	local roomLt  = self._roomLighting or {}
	local cfg = {
		ambientLight = roomLt.ambientLight or baseCfg.ambientLight or 1.0,
		roomAmbient  = roomLt.ambientLight,
		playerLight  = roomLt.playerLight  or baseCfg.playerLight,
	}
	-- Master disable: behave as ambientLight=1.0 with no player light. Neutralize the resolved cfg so
	-- computeBrightness AND the inline surface/wall/sprite paths all read the full-bright state.
	local lightingOn = if roomLt.enabled ~= nil then roomLt.enabled else baseCfg.enabled
	if lightingOn == false then
		cfg.ambientLight, cfg.roomAmbient, cfg.playerLight, cfg.enabled = 1.0, nil, nil, false
	end
	-- Disabled = fully flat (no fog): force each sprite's ambient×fog base to 1.0 below.
	local disabled = lightingOn == false
	-- Emitter light for sprites: STATIC map + live OTHER players' flashlights (a sprite is never lit by
	-- its own emitter — id match is skipped below). nil when disabled. Kept separate from the surface map.
	local spriteMap   = if disabled then nil else self._spriteBaseMap
	local dynEmitters = if disabled then nil else self._dynamicEmitters

	-- Unified per-pixel sprite lighting (mirrors RenderSurfaces). All three modes share one path:
	-- a per-sprite ambient×fog base plus a player-light magnitude, scaled per pixel by an angular
	-- term. radial → 1 (uniform); cone → per-column horizontal taper; flashlight → round beam using
	-- the per-column horizontal angle and the per-row vertical term in self._wallRelV2 (filled by
	-- RenderWalls earlier this frame with matching pitch/fov/coneFollow — GameManager always calls
	-- RenderWalls before RenderSprites, and both draw into this wall buffer's row space).
	local pl          = cfg.playerLight
	local plEnabled   = pl and pl.enabled
	local coneMode    = plEnabled and pl.mode == "cone"
	local flashMode   = plEnabled and pl.mode == "flashlight"
	local usesCone    = coneMode or flashMode
	local coneAngle   = if usesCone then pl.coneAngle else 0
	local coneEdge    = if usesCone then pl.coneEdge  else 0
	-- Inlined flashlightTerm constants (see RenderWalls) — sprites were the last per-pixel
	-- caller of the function form, which the interpreter on production clients pays for.
	local fOuter      = coneAngle + coneEdge
	local fOuter2     = fOuter * fOuter
	local fInner2     = coneAngle * coneAngle
	local fInvRim     = if fOuter2 > fInner2 then 1 / (fOuter2 - fInner2) else 1e30
	local wallRelV2   = self._wallRelV2
	local ambientCfg  = cfg.roomAmbient or cfg.ambientLight or 1.0
	local invRadius   = if plEnabled then 1 / pl.radius else 0
	local plIntensity = if plEnabled then pl.intensity  else 0

	-- Parallel-walls dispatch payloads: the flat lighting-shape table the strip workers
	-- rebuild their taper from, and the pre-sorted sprite setup list (filled in the loop).
	local sendList = if pw then {} else nil
	local cfgFlat = nil
	if pw then
		cfgFlat = {
			flash      = flashMode or false,
			cone       = coneMode or false,
			coneAngle  = coneAngle,
			coneEdge   = coneEdge,
			coneAspect = if flashMode then (pl.coneAspect or 1.0) else 1.0,
			coneFollow = if flashMode then (pl.coneFollow or 1.0) else 0.0,
		}
	end

	-- Sort sprites back-to-front (painter's algorithm) so closer sprites
	-- correctly overwrite farther ones in the same column.
	local sorted = table.create(#spriteStates)
	for i, state in ipairs(spriteStates) do
		local sx  = state.x / TILE_SIZE
		local sy  = state.y / TILE_SIZE
		local dx  = sx - posX
		local dy  = sy - posY
		sorted[i] = { state = state, dist2 = dx*dx + dy*dy }
	end
	table.sort(sorted, function(a, b) return a.dist2 > b.dist2 end)

	for _, entry in ipairs(sorted) do
		local state = entry.state
		local def   = state.spriteDef

		-- Sprite world position in tile units.
		local sx = state.x / TILE_SIZE
		local sy = state.y / TILE_SIZE

		-- Translate sprite relative to player.
		local relX = sx - posX
		local relY = sy - posY

		-- Transform into camera space using inverse camera matrix.
		-- invDet: inverse of the determinant of the camera matrix.
		local invDet = 1 / (planeX * dirY - dirX * planeY)
		local transformX = invDet * ( dirY * relX - dirX * relY)
		local transformY = invDet * (-planeY * relX + planeX * relY)

		-- transformY is the depth in camera space. Skip if behind player.
		if transformY <= 0 then continue end

		-- Ambient×fog base + player-light magnitude, both constant across the billboard (single
		-- depth, side=0, no per-tile ambient). The angular term (radial/cone/flashlight) is applied
		-- per pixel below. relX/relY are the player→sprite offset in tile units (computed above).
		local fog        = math.clamp(1 - transformY / MAX_DIST, 0, 1)
		local spriteBase = if disabled then math.clamp((MAX_DIST - transformY) / FAR_FADE, 0, 1) else ambientCfg * fog
		-- Fold static-emitter light into the base, fogged by sprite depth (matches surfaces/walls); the
		-- per-pixel loop re-clamps after adding the beam.
		if spriteMap or dynEmitters then
				local emitterTotal = if spriteMap then sampleEmitters(spriteMap, sx, sy) else 0
				if dynEmitters then
					for _, e in ipairs(dynEmitters) do
						if e.id ~= state.id then
							emitterTotal = emitterTotal + emitterContrib(
								e.ex, e.ey, sx, sy,
								e.radius, e.intensity, e.mode, e.facing, e.coneAngle, e.coneEdge
							)
						end
					end
				end
				spriteBase = spriteBase + fog * emitterTotal
			end
		local falloff    = math.clamp(1 - math.sqrt(relX*relX + relY*relY) * invRadius, 0, 1)
		local spritePL   = (falloff * falloff) * plIntensity

		-- Screen X center of the sprite.
		local spriteScrX = math.floor((wallW / 2) * (1 + transformX / transformY))

		-- Projected sprite height and width in buffer pixels.
		-- def.height and def.width are in tile units.
		local spriteH = math.abs(math.floor(wallH / transformY * def.height))
		local spriteW = math.abs(math.floor(wallW / transformY * def.width))

		-- Vertical draw range centered on horizon.
		local drawStartY = math.max(1,     math.floor(horizonPx - spriteH / 2))
		local drawEndY   = math.min(wallH, math.floor(horizonPx + spriteH / 2))

		-- Horizontal draw range.
		local drawStartX = math.max(1,     math.floor(spriteScrX - spriteW / 2))
		local drawEndX   = math.min(wallW, math.floor(spriteScrX + spriteW / 2))

		-- Off-buffer sprite (extreme pitch / edge of view): empty draw range. Also guards the
		-- flashlight row-lerp from indexing wallRelV2 past WALL_H.
		if drawEndY < drawStartY or drawEndX < drawStartX then continue end

		-- Resolve texture data.
		local assetData = state.asset
		if not assetData then continue end

		local assetId = if assetData.kind == "sheet" then assetData.sheet else assetData.asset
		if not assetId or assetId == "" then continue end

		local texData = self._spriteTexCache[assetId]
		if not texData then continue end

		local texBuf = texData.buf
		local texW   = texData.w
		local texH   = texData.h

		-- For sprite sheets, calculate source rect offset.
		local srcOffsetX = 0
		local srcOffsetY = 0
		local srcW       = texW
		local srcH       = texH
		if assetData.kind == "sheet" and assetData.frameSize and assetData.offset then
			srcOffsetX = assetData.offset.X
			srcOffsetY = assetData.offset.Y
			srcW       = assetData.frameSize.X
			srcH       = assetData.frameSize.Y
		end

		-- Parallel path: all screen-space work happens in the strip workers; ship the
		-- resolved setup instead of drawing. Skipped if the texture loaded after the last
		-- worker configure (no packet index yet) — it appears once the re-configure lands.
		if pw then
			local texIdx = self._spriteTexIdx and self._spriteTexIdx[assetId]
			if texIdx then
				sendList[#sendList + 1] = {
					d = transformY, scrX = spriteScrX, w = spriteW, h = spriteH,
					base = spriteBase, pl = spritePL, tex = texIdx,
					sx = srcOffsetX, sy = srcOffsetY, sw = srcW, sh = srcH,
				}
			end
			continue
		end

		-- Draw sprite columns.
		local dstStep = wallW * 4
		local vScaleT = srcH / spriteH               -- texture rows advanced per screen row
		local topY    = horizonPx - spriteH / 2

		for scrX = drawStartX, drawEndX do
			-- Depth test: only draw if sprite is closer than wall at this column.
			if transformY >= depthBuffer[scrX] then continue end

			-- This column's horizontal view-relative angle drives the angular term. cone → a linear
			-- taper reused for every row in the column (same formula as computeBrightness/surfaces);
			-- flashlight → relH2col, combined per row with the vertical term (wallRelV2) for a
			-- round pool aligned to the wall beam. radial needs neither (angCol stays 1).
			local angCol   = 1.0
			local relH2col = 0
			if usesCone then
				local a = math.atan((2 * (scrX - 1) / wallW - 1) * planeScale)
				if coneMode then
					local absRel = math.abs(a)
					if absRel <= coneAngle then
						angCol = 1.0
					elseif absRel <= coneAngle + coneEdge then
						angCol = 1 - (absRel - coneAngle) / coneEdge
					else
						angCol = 0
					end
				else
					relH2col = a * a
				end
			end

			-- U coordinate within the sprite [0, srcW).
			local u = math.floor(
				(scrX - (spriteScrX - spriteW / 2)) / spriteW * srcW
			)
			u = math.clamp(u, 0, srcW - 1)

			-- Map source U to texture pixel X.
			local texX = (srcOffsetX + u) % texW

			-- Brightness down the column: radial/cone are constant, so the LUT level offset
			-- hoists out of the row loop; flashlight lerps between exact evals every
			-- EM_STRIDE rows (same scheme as the RenderWalls flashlight path).
			local relH2A = fOuter2 - relH2col
			local bCur, bStep, bCount = 0, 0, math.huge  -- huge = "never refresh" (radial/cone)
			local bCol = 0  -- fixed column brightness for radial/cone
			if flashMode then
				local t0 = (relH2A - wallRelV2[drawStartY]) * fInvRim
				if t0 > 1 then t0 = 1 elseif t0 < 0 then t0 = 0 end
				bCur = spriteBase + spritePL * t0
				if bCur > 1 then bCur = 1 end
				bCount = 0  -- force the first chunk refresh
			else
				bCol = spriteBase + spritePL * angCol
				if bCol > 1 then bCol = 1 end
			end

			-- Rows are drawn in RUNS sharing one texel (see the RenderWalls run rationale):
			-- a magnified sprite holds floor(vAcc) for many consecutive rows, so alpha is
			-- tested once per run and opaque runs become bare writeu32s of a cached texel.
			local vAcc   = (drawStartY - topY) * vScaleT
			local dstOff = ((drawStartY - 1) * wallW + (scrX - 1)) * 4
			local scrY   = drawStartY

			while scrY <= drawEndY do
				if bCount == 0 then
					local nr = scrY + EM_STRIDE
					if nr > drawEndY then nr = drawEndY end
					local t = (relH2A - wallRelV2[nr]) * fInvRim
					if t > 1 then t = 1 elseif t < 0 then t = 0 end
					local bNext = spriteBase + spritePL * t
					if bNext > 1 then bNext = 1 end
					-- Flat chunk extension — see the RenderWalls refresh for the rationale.
					local d = bNext - bCur
					if d < FLAT_EPS and d > -FLAT_EPS and nr < drawEndY then
						local fr = scrY + EM_FLAT
						if fr > drawEndY then fr = drawEndY end
						local tf = (relH2A - wallRelV2[fr]) * fInvRim
						if tf > 1 then tf = 1 elseif tf < 0 then tf = 0 end
						local bFar = spriteBase + spritePL * tf
						if bFar > 1 then bFar = 1 end
						local df = bFar - bCur
						if df < FLAT_EPS and df > -FLAT_EPS then
							nr, bNext = fr, bFar
						end
					end
					if nr > scrY then
						bStep  = (bNext - bCur) / (nr - scrY)
						bCount = nr - scrY
					else
						bStep, bCount = 0, 1
					end
				end
				local bb = if flashMode then bCur else bCol

				-- V coordinate within the sprite [0, srcH), clamped like the old per-pixel form.
				local vF = math.floor(vAcc)
				local v  = vF
				if v < 0 then v = 0 elseif v >= srcH then v = srcH - 1 end
				-- Rows until the texel row advances (always >= 1); clamp to the sprite end
				-- and the brightness-chunk boundary.
				local run = math.ceil((vF + 1 - vAcc) / vScaleT)
				local rem = drawEndY - scrY + 1
				if run > rem then run = rem end
				if run > bCount then run = bCount end

				local texY   = (srcOffsetY + v) % texH
				local srcOff = (texY * texW + texX) * 4

				local a = buffer.readu8(texBuf, srcOff + 3)
				if a >= 128 then
					-- Shade + pack the texel once per RUN (little-endian RGBA u32); the run
					-- amortizes the per-channel multiplies a colormap LUT would avoid, which
					-- is why sprites skip LUTs entirely (see InitSpriteTextures).
					local val = math.floor(buffer.readu8(texBuf, srcOff)     * bb)
						+ math.floor(buffer.readu8(texBuf, srcOff + 1) * bb) * 256
						+ math.floor(buffer.readu8(texBuf, srcOff + 2) * bb) * 65536
						+ a * 16777216
					for _ = 1, run do
						buffer.writeu32(outBuf, dstOff, val)
						dstOff += dstStep
					end
				else
					dstOff += dstStep * run
				end

				vAcc += vScaleT * run
				scrY += run
				bCur += bStep * run
				bCount -= run
			end
		end
	end

	-- Parallel path: one message carries the frame's wall packet + sprite list to every
	-- strip worker (fire-and-forget; strips commit in their own serial phases).
	if pw then
		pw:Dispatch(po, fov, self._pwCols, cfgFlat, sendList)
		self._pwPacked = false
		return
	end

	-- Commit updated buffer — sprites and walls are now composited together.
	Profiler.Begin("fp.sprites.commit")
	self._wallEditImg:WritePixelsBuffer(
		Vector2.new(0, 0), Vector2.new(wallW, wallH), outBuf
	)
	Profiler.End("fp.sprites.commit")
end

-- ============================================================
-- Sector engine: unified column pass (phase 2b)
-- ============================================================
-- RenderSectorView composes the whole first-person frame for a sector map in ONE
-- per-column pass. Each column walks its ray's portal events front to back
-- keeping a [cTop, cBot] clip window: the current sector's ceiling/floor flats
-- fill the window down/up to the projected plane edges, upper/lower step
-- textures draw where the neighbor sector's ceiling/floor cuts into the opening,
-- and a solid wall closes the column. Every pixel is written exactly once — the
-- zero-overdraw property that makes variable heights affordable — which is why
-- this pass replaces BOTH RenderWalls and RenderSurfaces in sector mode.
--
-- Draws into its own opaque-black-backed canvas layered above the tile-engine
-- canvases and worker strips (so stale tile content stays hidden without
-- touching the parallel managers). Single-threaded; the column-strip worker
-- port is phase 4.

-- Shows/hides the sector canvas. The tile-engine canvases/strips underneath are
-- left alone — the sector canvas's opaque background covers them while visible.
function FPRenderer:SetSectorMode(on: boolean)
	self._sectorMode = on
	if self._sectorCanvas then
		self._sectorCanvas.Visible = on
	end
end

-- Builds the compact per-sector scene the column composer reads: heights in
-- TILE units (all projection math is tile-based, matching ray distances) plus
-- flat texture ids and the per-sector light override. Call on map enter/switch.
function FPRenderer:SetSectorMap(map)
	local sectors = table.create(#map.sectors)
	for i, s in ipairs(map.sectors) do
		sectors[i] = {
			fz       = s.floorZ / TILE_SIZE,
			cz       = s.ceilZ / TILE_SIZE,
			floorTex = s.floorTex,
			ceilTex  = s.ceilTex,
			light    = s.light,
		}
	end
	self._sectorScene = { map = map, sectors = sectors }
end

-- Lazily (re)creates the sector render target at the current wall width; also
-- handles SetQuality resizes (called every RenderSectorView, no-ops on match).
function FPRenderer:_ensureSectorTarget()
	local w = self._wallW
	if self._sectorEditImg and self._sectorW == w then return end
	local AssetService = game:GetService("AssetService")
	if self._sectorEditImg then
		self._sectorEditImg:Destroy()
	end
	self._sectorEditImg = AssetService:CreateEditableImage({ Size = Vector2.new(w, WALL_H) })
	if not self._sectorCanvas then
		local label = Instance.new("ImageLabel")
		label.Name = "SectorCanvas"
		label.Size = UDim2.fromScale(1, 1)
		-- Opaque black backing: void columns and the fog limit read as black,
		-- and whatever the tile-mode canvases/strips last showed stays covered.
		label.BackgroundColor3       = Color3.new(0, 0, 0)
		label.BackgroundTransparency = 0
		label.ScaleType              = Enum.ScaleType.Stretch
		label.ZIndex                 = 35  -- above surfaces (31) and walls (33)
		label.Visible                = self._sectorMode == true
		label.Parent                 = self._container
		self._sectorCanvas = label
	end
	self._sectorCanvas.ImageContent = Content.fromObject(self._sectorEditImg)
	self._sectorBuffer = buffer.create(w * WALL_H * 4)
	self._sectorW      = w
	-- Per-column lighting scratch (secant, cone taper, squared horizontal angle)
	-- and the per-row squared vertical angle for the flashlight's round beam.
	self._secRayLen   = table.create(w, 1)
	self._secConeTerm = table.create(w, 1)
	self._secRelH2    = table.create(w, 0)
	self._secRelV2    = table.create(WALL_H, 0)
end

-- ev: the event storage CastColumns returned. px/py world px; eyeZ in TILE
-- units (the camera's absolute height, NOT an offset); pitchOffset in canvas px.
function FPRenderer:RenderSectorView(ev, px, py, eyeZ, angle, fov, pitchOffset)
	local scene = self._sectorScene
	if not scene then return end
	self:_ensureSectorTarget()

	local wallW  = self._sectorW
	local wallH  = WALL_H
	local outBuf = self._sectorBuffer
	local map      = scene.map
	local sectors  = scene.sectors
	local lines    = map.lines
	local sidedefs = map.sidedefs
	local cache    = self._wallTexCache

	local posX = px / TILE_SIZE
	local posY = py / TILE_SIZE

	-- Resolved lighting config (mirrors RenderWalls; sector maps carry no room
	-- lighting table, so only the global config applies).
	local baseCfg = self._lightingConfig or {}
	local cfg = {
		ambientLight = baseCfg.ambientLight or 1.0,
		playerLight  = baseCfg.playerLight,
	}
	local disabled = baseCfg.enabled == false
	if disabled then
		cfg.ambientLight, cfg.playerLight, cfg.enabled = 1.0, nil, false
	end
	local emap       = if disabled then nil else self._emitterMap
	local ambientCfg = cfg.ambientLight or 1.0
	local invMaxDist = 1 / MAX_DIST

	local po        = pitchOffset or 0
	local horizonPx = wallH / 2 - po * (wallH / CANVAS_H)
	-- Projection: screenY = horizonPx + (eyeZ - z) * zScale / d, z in tiles.
	-- zScale = wallH reproduces the tile engine exactly (a 1-tile wall at d=1
	-- spans the full buffer height).
	local zScale = wallH

	-- Camera basis for flat world mapping: the ray through column col is
	-- dir + plane * camX(col), whose length is sec(view-relative angle) — so
	-- worldPos = pos + rayCol * perpDistance, same convention as RenderSurfaces.
	local dirX = math.cos(angle)
	local dirY = math.sin(angle)
	local planeScale = math.tan(fov * 0.5)
	local planeX = -dirY * planeScale
	local planeY =  dirX * planeScale

	-- Player-light mode setup; mirrors RenderWalls/RenderSurfaces.
	local pl          = cfg.playerLight
	local plEnabled   = (pl and pl.enabled) == true
	local coneMode    = plEnabled and pl.mode == "cone"
	local flashMode   = plEnabled and pl.mode == "flashlight"
	local plIntensity = if plEnabled then pl.intensity  else 0
	local invRadius   = if plEnabled then 1 / pl.radius else 0
	local coneAngle   = if (coneMode or flashMode) then pl.coneAngle else 0
	local coneEdge    = if (coneMode or flashMode) then pl.coneEdge  else 0
	local fOuter  = coneAngle + coneEdge
	local fOuter2 = fOuter * fOuter
	local fInner2 = coneAngle * coneAngle
	local fInvRim = if fOuter2 > fInner2 then 1 / (fOuter2 - fInner2) else 1e30

	local rayLen   = self._secRayLen
	local coneTerm = self._secConeTerm
	local relH2    = self._secRelH2
	for col = 1, wallW do
		local camX = 2 * (col - 1) / wallW - 1
		local tanT = camX * planeScale
		rayLen[col] = math.sqrt(1 + tanT * tanT)
		if coneMode then
			local absRel = math.abs(math.atan(tanT))
			coneTerm[col] = if absRel <= coneAngle then 1
				elseif absRel <= fOuter then 1 - (absRel - coneAngle) / coneEdge
				else 0
		elseif flashMode then
			local a = math.atan(tanT)
			relH2[col] = a * a
			coneTerm[col] = 1
		else
			coneTerm[col] = 1
		end
	end
	local relV2 = self._secRelV2
	if flashMode then
		local coneAspect = pl.coneAspect or 1.0
		local vScale     = (fov * 0.5) * SCREEN_ASPECT / coneAspect
		local invHalfH   = 1 / (wallH * 0.5)
		local coneFollow = pl.coneFollow or 1.0
		local vCenter    = horizonPx + coneFollow * (wallH * 0.5 - horizonPx)
		for row = 1, wallH do
			local rv = (row - vCenter) * invHalfH * vScale
			relV2[row] = rv * rv
		end
	end

	buffer.fill(outBuf, 0, 0, wallW * wallH * 4)
	local dstStep = wallW * 4

	-- Exact flat-span brightness at one row (called per EM_STRIDE chunk boundary,
	-- never per pixel). rl = rayLen[col]; angConst = coneTerm[col] (radial/cone);
	-- rh2 = relH2[col] (flashlight); rdxP/rdyP = the column's plane ray.
	local function flatBrightness(y, hK, amb, rl, angConst, rh2, rdxP, rdyP)
		local dist = hK / (y - horizonPx)
		if dist > 64 then dist = 64 end
		if disabled then
			local b = (MAX_DIST - dist) / FAR_FADE
			return if b > 1 then 1 elseif b < 0 then 0 else b
		end
		local fog = 1 - dist * invMaxDist
		if fog < 0 then fog = 0 end
		local b = amb * fog
		if plEnabled then
			local f = 1 - dist * rl * invRadius
			if f < 0 then f = 0 end
			f = f * f
			local ang
			if flashMode then
				local t = (fOuter2 - rh2 - relV2[y]) * fInvRim
				ang = if t > 1 then 1 elseif t < 0 then 0 else t
			else
				ang = angConst
			end
			b += f * ang * plIntensity
		end
		if emap then
			b += fog * sampleEmitters(emap, posX + rdxP * dist, posY + rdyP * dist)
		end
		return if b > 1 then 1 else b
	end

	-- One floor/ceiling span down a column: rows y0..y1 of the plane at planeZ
	-- (tiles). Row distance = hK / (y - horizon); UV = pos + planeRay * dist
	-- (one repeat per tile, like the tile surface pass). Brightness is exact at
	-- EM_STRIDE boundaries and lerped between.
	local function drawFlatSpan(col, texId, planeZ, amb, y0, y1, rdxP, rdyP, rl, angConst, rh2)
		if y1 < y0 or not texId then return end
		local texData = cache[texId]
		if not texData then return end  -- async load pending: stays black
		local hK = (eyeZ - planeZ) * zScale
		-- Trim to rows where dist is positive and inside the 64-tile guard:
		-- dist = hK/(y - h) > 0 needs (y - h) to match hK's sign; |y - h| >=
		-- |hK|/64 bounds dist. Off-side spans happen when noclip puts the eye
		-- past the plane — the plane has no visible face there, so black.
		if hK > 0 then
			local yMin = math.ceil(horizonPx + hK / 64)
			if yMin > y0 then y0 = yMin end
		elseif hK < 0 then
			local yMax = math.floor(horizonPx + hK / 64)
			if yMax < y1 then y1 = yMax end
		else
			return
		end
		if y1 < y0 then return end

		local lut  = texData.lut
		local texW = texData.w
		local texH = texData.h
		local stride = texW * texH * 4
		local dstOff = ((y0 - 1) * wallW + (col - 1)) * 4

		local bCur = flatBrightness(y0, hK, amb, rl, angConst, rh2, rdxP, rdyP)
		local bStep, bCount = 0, 0
		for y = y0, y1 do
			if bCount == 0 then
				local nr = y + EM_STRIDE
				if nr > y1 then nr = y1 end
				if nr > y then
					local bN = flatBrightness(nr, hK, amb, rl, angConst, rh2, rdxP, rdyP)
					bStep  = (bN - bCur) / (nr - y)
					bCount = nr - y
				else
					bStep, bCount = 0, 1
				end
			end
			local dist = hK / (y - horizonPx)
			if dist > 64 then dist = 64 end
			local tx = math.floor((posX + rdxP * dist) * texW) % texW
			local ty = math.floor((posY + rdyP * dist) * texH) % texH
			local srcOff = stride * math.floor(bCur * LUT_MAX + 0.5) + (ty * texW + tx) * 4
			buffer.writeu32(outBuf, dstOff, buffer.readu32(lut, srcOff))
			dstOff += dstStep
			bCur += bStep
			bCount -= 1
		end
	end

	-- One wall band (mid, upper, or lower) at rows r0..r1, texture-pegged to the
	-- band's unclipped top yTopF (v = 0 there, one repeat per tile of height).
	-- bA/plPart are the event's brightness base and beam magnitude; the run-
	-- length LUT loop mirrors RenderWalls.
	local function drawBand(col, texId, u, d, yTopF, r0, r1, bA, plPart, relH2A)
		if r1 < r0 then return end
		local dstOff = ((r0 - 1) * wallW + (col - 1)) * 4
		local texData = if texId then cache[texId] else nil
		if not texData then
			-- Untextured / still loading: fog-grey band (tile-engine fallback).
			for row = r0, r1 do
				local bb = bA
				if flashMode then
					local t = (relH2A - relV2[row]) * fInvRim
					if t > 1 then t = 1 elseif t < 0 then t = 0 end
					bb = bA + plPart * t
					if bb > 1 then bb = 1 end
				end
				local g = math.floor(bb * 140)
				buffer.writeu32(outBuf, dstOff, g + g * 256 + g * 65536 + 4278190080)
				dstOff += dstStep
			end
			return
		end

		local texLUT = texData.lut
		local texW   = texData.w
		local texH   = texData.h
		local levelStride = texW * texH * 4
		local texX   = math.floor(u * texW) % texW
		local tyStep = texH * d / zScale
		local ty     = (r0 - yTopF) * tyStep

		local lvlOff = 0
		local bCur, bStep, bCount = 0, 0, math.huge
		if flashMode then
			local t0 = (relH2A - relV2[r0]) * fInvRim
			if t0 > 1 then t0 = 1 elseif t0 < 0 then t0 = 0 end
			bCur = bA + plPart * t0
			if bCur > 1 then bCur = 1 end
			bCount = 0
		else
			lvlOff = levelStride * math.floor(bA * LUT_MAX + 0.5)
		end

		local row = r0
		while row <= r1 do
			if bCount == 0 then
				local nr = row + EM_STRIDE
				if nr > r1 then nr = r1 end
				local t = (relH2A - relV2[nr]) * fInvRim
				if t > 1 then t = 1 elseif t < 0 then t = 0 end
				local bNext = bA + plPart * t
				if bNext > 1 then bNext = 1 end
				if nr > row then
					bStep  = (bNext - bCur) / (nr - row)
					bCount = nr - row
				else
					bStep, bCount = 0, 1
				end
			end
			if flashMode then
				lvlOff = levelStride * math.floor(bCur * LUT_MAX + 0.5)
			end
			local tyF  = math.floor(ty)
			local texY = tyF % texH
			local run = math.ceil((tyF + 1 - ty) / tyStep)
			local rem = r1 - row + 1
			if run > rem then run = rem end
			if run > bCount then run = bCount end
			local val = buffer.readu32(texLUT, lvlOff + (texY * texW + texX) * 4)
			for _ = 1, run do
				buffer.writeu32(outBuf, dstOff, val)
				dstOff += dstStep
			end
			ty += tyStep * run
			row += run
			bCur += bStep * run
			bCount -= run
		end
	end

	local counts, finals = ev.count, ev.final
	local maxEv = ev.maxEv
	local evD, evU = ev.d, ev.u
	local evFrom, evTo, evSd = ev.from, ev.to, ev.sd
	local evLine = ev.line
	local evWx, evWy = ev.wx, ev.wy

	for col = 1, math.min(ev.n, wallW) do
		local cTop, cBot = 1, wallH
		local cnt  = counts[col]
		local base = (col - 1) * maxEv
		local camX = 2 * (col - 1) / wallW - 1
		local rdxP = dirX + planeX * camX
		local rdyP = dirY + planeY * camX
		local rl       = rayLen[col]
		local angConst = coneTerm[col]
		local rh2      = relH2[col]
		local relH2A   = fOuter2 - rh2

		for e = 1, cnt do
			if cTop > cBot then break end
			local i = base + e
			local d = evD[i]
			local S = sectors[evFrom[i]]
			local invD   = zScale / d
			local yC     = horizonPx + (eyeZ - S.cz) * invD
			local yF     = horizonPx + (eyeZ - S.fz) * invD
			local wCeil  = math.floor(yC)
			local wFloor = math.floor(yF)
			local amb    = S.light or ambientCfg

			-- Flats of the sector the ray crossed to reach this event: ceiling
			-- from the window top down to the projected ceiling edge, floor from
			-- the projected floor edge down to the window bottom.
			drawFlatSpan(col, S.ceilTex, S.cz, amb, cTop, math.min(cBot, wCeil - 1),
				rdxP, rdyP, rl, angConst, rh2)
			drawFlatSpan(col, S.floorTex, S.fz, amb, math.max(cTop, wFloor + 1), cBot,
				rdxP, rdyP, rl, angConst, rh2)

			-- Event lighting, shared by this event's mid/upper/lower bands.
			-- Mirrors RenderWalls: fogged ambient (sector light override wins),
			-- side shade from the wall normal, additive fogged emitter light.
			local L = lines[evLine[i]]
			local side = if L.ny * L.ny > L.nx * L.nx then 1 else 0
			local wxE, wyE = evWx[i], evWy[i]
			local emitterAdd = if emap
				then sampleEmitters(emap, wxE, wyE) * math.clamp(1 - d * invMaxDist, 0, 1)
				else 0
			local bA, plPart
			if flashMode then
				local fogF  = math.clamp(1 - d * invMaxDist, 0, 1)
				local shade = if side == 1 then SIDE_DARK else 1.0
				bA = (S.light or ambientCfg) * fogF * shade + emitterAdd
				local dx = wxE - posX
				local dy = wyE - posY
				local falloff = 1 - math.sqrt(dx * dx + dy * dy) * invRadius
				if falloff < 0 then falloff = 0 end
				plPart = falloff * falloff * plIntensity
			else
				bA = computeBrightness(px, py, wxE, wyE, d, side, angle, cfg, S.light) + emitterAdd
				if bA > 1 then bA = 1 end
				plPart = 0
			end

			local sd = sidedefs[evSd[i]]
			local toIdx = evTo[i]
			if toIdx == 0 then
				-- Solid wall: mid texture fills the remaining window; done.
				drawBand(col, sd.midTex, evU[i], d, yC,
					math.max(cTop, wCeil), math.min(cBot, wFloor), bA, plPart, relH2A)
				cTop = cBot + 1
				break
			end

			-- Portal: upper step where the neighbor's ceiling is lower, lower
			-- step where its floor is higher; the clip window narrows to the
			-- visible opening either way.
			local T = sectors[toIdx]
			if T.cz < S.cz then
				local yCT = horizonPx + (eyeZ - T.cz) * invD
				local uBot = math.floor(yCT)
				drawBand(col, sd.upperTex, evU[i], d, yC,
					math.max(cTop, wCeil), math.min(cBot, uBot), bA, plPart, relH2A)
				if uBot + 1 > cTop then cTop = uBot + 1 end
			elseif wCeil > cTop then
				cTop = wCeil
			end
			if T.fz > S.fz then
				local yFT = horizonPx + (eyeZ - T.fz) * invD
				local lTop = math.floor(yFT)
				drawBand(col, sd.lowerTex, evU[i], d, yFT,
					math.max(cTop, lTop), math.min(cBot, wFloor), bA, plPart, relH2A)
				if lTop - 1 < cBot then cBot = lTop - 1 end
			elseif wFloor < cBot then
				cBot = wFloor
			end
		end

		-- Open ending (range/overflow cap): the final sector's flats run out to
		-- the fog limit; rows at the horizon clamp to fog-black inside the span
		-- drawer, and the horizon row itself stays background-black.
		local fin = finals[col]
		if fin > 0 and cTop <= cBot then
			local S = sectors[fin]
			local amb = S.light or ambientCfg
			local hRow = math.floor(horizonPx)
			drawFlatSpan(col, S.ceilTex, S.cz, amb, cTop, math.min(cBot, hRow - 1),
				rdxP, rdyP, rl, angConst, rh2)
			drawFlatSpan(col, S.floorTex, S.fz, amb, math.max(cTop, hRow + 1), cBot,
				rdxP, rdyP, rl, angConst, rh2)
		end
	end

	Profiler.Begin("fp.sector.commit")
	self._sectorEditImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(wallW, wallH), outBuf)
	Profiler.End("fp.sector.commit")
end

function FPRenderer:Show() self._container.Visible = true  end
function FPRenderer:Hide() self._container.Visible = false end

return FPRenderer
