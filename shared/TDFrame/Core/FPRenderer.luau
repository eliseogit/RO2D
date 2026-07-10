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
-- values. computeBrightness lives here; FPRenderer keeps a local flashlightTerm for its per-pixel
-- hot loops (see below) to avoid any cross-module call overhead on the hottest path.
local Lighting = require(script.Parent.Lighting)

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

-- Radial angular taper for the "flashlight" mode, evaluated in SQUARED angle-space so the
-- per-pixel hot loops stay sqrt-free. relH2/relV2 are the squared horizontal/vertical view-relative
-- angles of the shaded point (their sum is theta^2, the squared angle off the beam axis).
--   theta <= coneAngle              -> 1.0        (full brightness inside the pool)
--   coneAngle < theta <= +coneEdge  -> linear-ish taper across the soft rim
--   else                            -> 0
-- The taper is linear in theta^2 rather than theta; the difference across the thin rim is not
-- perceptible and it avoids a per-pixel sqrt. coneEdge <= 0 degrades to a hard cutoff.
local function flashlightTerm(relH2, relV2, coneAngle, coneEdge)
	local theta2 = relH2 + relV2
	local inner2 = coneAngle * coneAngle
	local outer  = coneAngle + coneEdge
	local outer2 = outer * outer
	if theta2 <= inner2 then
		return 1.0
	elseif theta2 >= outer2 or outer2 <= inner2 then
		return 0.0
	else
		return (outer2 - theta2) / (outer2 - inner2)
	end
end

-- Whole-surface brightness (ambient + fog + radial/cone/flashlight-wedge player light) lives in the
-- shared Lighting module so the top-down renderers compute identical values. Bound to a local upvalue
-- here; FP calls it per-column (walls) and per-sprite, never per-pixel, so the call cost is negligible.
-- The per-pixel round-beam paths below use the local flashlightTerm directly, not this.
local computeBrightness = Lighting.computeBrightness
-- Additive world-space emitter contribution, used per-SPRITE (not per-pixel) to sum other players'
-- moving flashlights excluding the sprite's own — so cross-module call cost is negligible here.
local emitterContrib = Lighting.emitterContrib

-- Bilinear sample of a baked static-emitter lightmap at world (wx, wy) in tile units. A module-local
-- copy of Lighting.sampleEmitters (same rationale as flashlightTerm above): RenderSurfaces samples this
-- per-pixel, so it avoids any cross-module call on the hottest path. Keep in sync with Lighting.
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
	local o0 = (r0c - 1) * cols
	local o1 = (r1c - 1) * cols
	local v00 = data[o0 + c0c]
	local v10 = data[o0 + c1c]
	local v01 = data[o1 + c0c]
	local v11 = data[o1 + c1c]
	local top = v00 + (v10 - v00) * tx
	local bot = v01 + (v11 - v01) * tx
	return top + (bot - top) * ty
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
	self._floorTexPixels   = nil
	self._floorTexW        = 0
	self._floorTexH        = 0
	self._ceilingTexPixels = nil
	self._ceilingTexW      = 0
	self._ceilingTexH      = 0
	self._wallCanvas       = wallCanvas
	self._wallEditImg      = nil
	self._wallTexCache     = {}
	self._wallBuffer       = nil
	self._depthBuffer      = nil  -- per-column wall distance for sprite occlusion; allocated in InitWallTextures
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
	return self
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

	-- Zero the buffer so columns with no wall hit are fully transparent.
	buffer.fill(outBuf, 0, 0, wallW * wallH * 4)

	-- Reset depth buffer to infinity so columns with no wall hit don't occlude sprites.
	local depthBuffer = self._depthBuffer
	if depthBuffer then
		for i = 1, wallW do
			depthBuffer[i] = math.huge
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

		-- Resolve wall appearance for this column first so the per-tile ambient override
		-- (appearance.light) can feed the brightness computation below.
		local hasRoomTile = self._roomData and slice.tileX and slice.tileX >= 0 and slice.tileY >= 0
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
		local tileAmbient = appearance and appearance.light  -- nil if no override
		local wx = (slice.tileX or 0) + 0.5
		local wy = (slice.tileY or 0) + 0.5

		-- Static-emitter contribution for this column's world point (constant down the column). Fogged
		-- by the column's ray distance so a far wall beyond the fog stays dark (matches the surfaces).
		local emitterAdd = if emap then sampleEmitters(emap, wx, wy) * math.clamp(1 - dist / MAX_DIST, 0, 1) else 0

		-- radial/cone resolve to a single brightness for the whole column. flashlight instead
		-- splits it into an ambient/fog/side base plus a player-light magnitude (plPart), which
		-- the per-row loops shape by the round beam via flashlightTerm(relH2col, relV2[row]).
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
		if hasRoomTile then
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
						bb = baseB + plPart * flashlightTerm(relH2col, wallRelV2[row], coneAngle, coneEdge)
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
		else
			-- No roomData: grey fog fallback.
			for row = drawStart, drawEnd do
				local bb = b
				if flashMode then
					bb = baseB + plPart * flashlightTerm(relH2col, wallRelV2[row], coneAngle, coneEdge)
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

		-- Textured wall column: sample V coordinate per pixel.
		local texPixels = texData.pixels
		local texW      = texData.w
		local texH      = texData.h
		-- texX: horizontal texture coordinate from U.
		local texX = math.floor(u * texW) % texW

		for row = drawStart, drawEnd do
			-- V coordinate: maps screen pixel to texture row.
			-- (row - (horizonPx - halfH)) / wallHeightPx gives [0,1] within the wall.
			local v    = (row - (horizonPx - halfH)) / wallHeightPx
			local texY = math.floor(v * texH) % texH

			local bb = b
			if flashMode then
				bb = baseB + plPart * flashlightTerm(relH2col, wallRelV2[row], coneAngle, coneEdge)
				if bb > 1 then bb = 1 end
			end

			local srcIdx = (texY * texW + texX) * 4 + 1
			local r  = math.floor(texPixels[srcIdx]     * bb)
			local g  = math.floor(texPixels[srcIdx + 1] * bb)
			local bv = math.floor(texPixels[srcIdx + 2] * bb)
			local a  = texPixels[srcIdx + 3]

			local dstOff = ((row - 1) * wallW + (col - 1)) * 4
			buffer.writeu8(outBuf, dstOff, r)
			buffer.writeu8(outBuf, dstOff + 1, g)
			buffer.writeu8(outBuf, dstOff + 2, bv)
			buffer.writeu8(outBuf, dstOff + 3, a)
		end
	end

	self._wallEditImg:WritePixelsBuffer(
		Vector2.new(0, 0), Vector2.new(wallW, wallH), outBuf
	)
end

-- Called once after construction (and again on room transitions) to load all unique wall
-- textures from TileTypes for the room's textureSet and create the wall render target and
-- reusable buffer. Runs async so the caller is not blocked.
function FPRenderer:InitWallTextures(roomData, tileTypes)
	local AssetService = game:GetService("AssetService")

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

	-- Visible once the render target is linked; grey fog works even without textures.
	self._wallCanvas.Visible = true

	self._wallTexCache = {}
	if not tileTypes or not roomData then return end

	local setName = roomData.textureSet
	if not setName then return end

	-- Load all unique textures from TileTypes for the room's texture set.
	for _, tileDef in pairs(tileTypes) do
		local textureSet = tileDef.textureSets and tileDef.textureSets[setName]
		local texId      = textureSet and textureSet.textures and textureSet.textures.face
		if texId and not self._wallTexCache[texId] then
			local ok, result = pcall(function()
				return AssetService:CreateEditableImageAsync(texId)
			end)
			if ok then
				local texSize = result.Size
				local texW    = texSize.X
				local texH    = texSize.Y
				-- Pre-cache entire texture as a flat byte table [0-255].
				-- Per-frame ReadPixelsBuffer calls would stall the render thread.
				-- Layout: pixel (x,y) starts at 1-based index (y*texW + x)*4 + 1.
				local rawBuf = result:ReadPixelsBuffer(
					Vector2.new(0, 0), Vector2.new(texW, texH)
				)
				local pixels = table.create(texW * texH * 4)
				for i = 1, texW * texH * 4 do
					pixels[i] = buffer.readu8(rawBuf, i - 1)
				end
				self._wallTexCache[texId] = { pixels = pixels, w = texW, h = texH }
			else
				warn("FPRenderer: failed to load wall texture:", texId, result)
			end
		end
	end
end

-- Called once after construction (and again on room transitions) to load both the floor and
-- ceiling textures and create the unified render target. Runs async; surfaceCanvas stays
-- hidden until the render target is linked. Floor texture is resolved from TileTypes[1] using
-- the room's textureSet; ceiling still comes from roomData.ceiling. Either may resolve to nil.
function FPRenderer:InitSurfaceTextures(roomData, tileTypes, ceilingTexId)
	local AssetService = game:GetService("AssetService")

	-- Resolve floor texture from TileTypes using room's textureSet.
	local setName    = roomData and roomData.textureSet
	local floorDef   = tileTypes and tileTypes[1]
	local floorSet   = floorDef and setName and floorDef.textureSets and floorDef.textureSets[setName]
	local floorTexId = floorSet and floorSet.textures and floorSet.textures.face

	local renderTarget = AssetService:CreateEditableImage({
		Size = Vector2.new(self._surfaceW, self._surfaceH)
	})
	self._surfaceEditImg             = renderTarget
	self._surfaceCanvas.ImageContent = Content.fromObject(renderTarget)
	self._surfaceCanvas.Visible      = true
	-- Pre-allocate reusable buffer — avoids 1MB allocation per frame in RenderSurfaces.
	self._surfaceBuffer              = buffer.create(self._surfaceW * self._surfaceH * 4)
	-- Pre-allocate per-column lighting scratch (see FPRenderer.new for rationale).
	self._surfaceRayLen              = table.create(self._surfaceW, 1)
	self._surfaceConeTerm            = table.create(self._surfaceW, 1)
	self._surfaceRelH2               = table.create(self._surfaceW, 0)

	if floorTexId then
		local ok, result = pcall(function()
			return AssetService:CreateEditableImageAsync(floorTexId)
		end)
		if ok then
			local texSize = result.Size
			local texW    = texSize.X
			local texH    = texSize.Y
			local rawBuf    = result:ReadPixelsBuffer(Vector2.new(0, 0), Vector2.new(texW, texH))
			local texPixels = table.create(texW * texH * 4)
			for i = 1, texW * texH * 4 do
				texPixels[i] = buffer.readu8(rawBuf, i - 1)
			end
			self._floorTexPixels = texPixels
			self._floorTexW      = texW
			self._floorTexH      = texH
		else
			warn("FPRenderer: failed to load floor texture:", result)
			self._floorTexPixels = nil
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
			local rawBuf    = result:ReadPixelsBuffer(Vector2.new(0, 0), Vector2.new(texW, texH))
			local texPixels = table.create(texW * texH * 4)
			for i = 1, texW * texH * 4 do
				texPixels[i] = buffer.readu8(rawBuf, i - 1)
			end
			self._ceilingTexPixels = texPixels
			self._ceilingTexW      = texW
			self._ceilingTexH      = texH
		else
			warn("FPRenderer: failed to load ceiling texture:", result)
			self._ceilingTexPixels = nil
		end
	end
end

-- Renders floor and ceiling into the unified surface EditableImage in a single scanline pass.
-- Scanlines above horizonPx → ceiling; below → floor; at horizon → transparent.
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

	local floorTexPixels   = self._floorTexPixels
	local floorTexW        = self._floorTexW
	local floorTexH        = self._floorTexH
	local ceilingTexPixels = self._ceilingTexPixels
	local ceilingTexW      = self._ceilingTexW
	local ceilingTexH      = self._ceilingTexH

	local outBuf = self._surfaceBuffer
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

		if p > 0 and floorTexPixels then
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

			for screenX = 1, surfaceW do
				local plDist = rowDistance * rayLen[screenX]
				local f = 1 - plDist * invRadius
				if f < 0 then f = 0 end
				f = f * f
				local angTerm = if flashMode
					then flashlightTerm(relH2[screenX], relV2, coneAngle, coneEdge)
					else coneTerm[screenX]
				local b = ambientFog + f * angTerm * plIntensity
				-- Fog the emitter like the surface (fog->0 at the horizon) so it never paints light on
				-- the far, fogged-to-black floor — which otherwise shows as a phantom band at the horizon.
				if emap then b = b + fog * sampleEmitters(emap, floorX, floorY) end
				if b > 1 then b = 1 end

				local tx = math.floor(floorTexW * (floorX - math.floor(floorX))) % floorTexW
				local ty = math.floor(floorTexH * (floorY - math.floor(floorY))) % floorTexH
				local srcIdx = (ty * floorTexW + tx) * 4 + 1
				local dstOff = ((screenY - 1) * surfaceW + (screenX - 1)) * 4
				buffer.writeu8(outBuf, dstOff,     math.floor(floorTexPixels[srcIdx]     * b))
				buffer.writeu8(outBuf, dstOff + 1, math.floor(floorTexPixels[srcIdx + 1] * b))
				buffer.writeu8(outBuf, dstOff + 2, math.floor(floorTexPixels[srcIdx + 2] * b))
				buffer.writeu8(outBuf, dstOff + 3, floorTexPixels[srcIdx + 3])
				floorX += stepX
				floorY += stepY
			end
		elseif p < 0 and ceilingTexPixels then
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

			for screenX = 1, surfaceW do
				local plDist = rowDistance * rayLen[screenX]
				local f = 1 - plDist * invRadius
				if f < 0 then f = 0 end
				f = f * f
				local angTerm = if flashMode
					then flashlightTerm(relH2[screenX], relV2, coneAngle, coneEdge)
					else coneTerm[screenX]
				local b = ambientFog + f * angTerm * plIntensity
				-- Fog the emitter like the surface (see floor branch): kills the horizon phantom band.
				if emap then b = b + fog * sampleEmitters(emap, floorX, floorY) end
				if b > 1 then b = 1 end

				local tx = math.floor(ceilingTexW * (floorX - math.floor(floorX))) % ceilingTexW
				local ty = math.floor(ceilingTexH * (floorY - math.floor(floorY))) % ceilingTexH
				local srcIdx = (ty * ceilingTexW + tx) * 4 + 1
				local dstOff = ((screenY - 1) * surfaceW + (screenX - 1)) * 4
				buffer.writeu8(outBuf, dstOff,     math.floor(ceilingTexPixels[srcIdx]     * b))
				buffer.writeu8(outBuf, dstOff + 1, math.floor(ceilingTexPixels[srcIdx + 1] * b))
				buffer.writeu8(outBuf, dstOff + 2, math.floor(ceilingTexPixels[srcIdx + 2] * b))
				buffer.writeu8(outBuf, dstOff + 3, ceilingTexPixels[srcIdx + 3])
				floorX += stepX
				floorY += stepY
			end
		else
			-- Horizon row or no texture: buffer.fill already zeroed this row, skip it.
			continue
		end
	end

	self._surfaceEditImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(surfaceW, surfaceH), outBuf)
end

-- Loads all unique sprite textures referenced by spriteStates into _spriteTexCache.
-- Mirrors the InitWallTextures pattern: pcall + ReadPixelsBuffer + flat byte table per texture.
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
				local rawBuf  = result:ReadPixelsBuffer(
					Vector2.new(0, 0), Vector2.new(texW, texH)
				)
				local pixels = table.create(texW * texH * 4)
				for i = 1, texW * texH * 4 do
					pixels[i] = buffer.readu8(rawBuf, i - 1)
				end
				self._spriteTexCache[assetId] = { pixels = pixels, w = texW, h = texH }
			else
				warn("FPRenderer: failed to load sprite texture:", assetId, result)
			end
		end
	end
end

-- Renders billboard sprites into the wall buffer with per-column depth testing.
-- Sprites overdraw walls where they are closer than the wall distance recorded by RenderWalls.
-- Painter's algorithm: sprites are sorted back-to-front so closer sprites correctly overwrite farther.
-- Commits the wall buffer at the end — RenderWalls' earlier commit is harmlessly overwritten.
function FPRenderer:RenderSprites(spriteStates, px, py, angle, fov, pitchOffset)
	if not self._wallEditImg or not self._wallBuffer then return end
	if not spriteStates or #spriteStates == 0 then return end
	if not self._depthBuffer then return end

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
	local wallRelV2   = self._wallRelV2
	local ambientCfg  = cfg.roomAmbient or cfg.ambientLight or 1.0
	local invRadius   = if plEnabled then 1 / pl.radius else 0
	local plIntensity = if plEnabled then pl.intensity  else 0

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

		-- Resolve texture data.
		local assetData = state.asset
		if not assetData then continue end

		local assetId = if assetData.kind == "sheet" then assetData.sheet else assetData.asset
		if not assetId or assetId == "" then continue end

		local texData = self._spriteTexCache[assetId]
		if not texData then continue end

		local texPixels = texData.pixels
		local texW      = texData.w
		local texH      = texData.h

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

		-- Draw sprite columns.
		for scrX = drawStartX, drawEndX do
			-- Depth test: only draw if sprite is closer than wall at this column.
			if transformY >= depthBuffer[scrX] then continue end

			-- This column's horizontal view-relative angle drives the angular term. cone → a linear
			-- taper reused for every row in the column (same formula as computeBrightness/surfaces);
			-- flashlight → relH2col, combined per pixel with the vertical term (wallRelV2) for a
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

			for scrY = drawStartY, drawEndY do
				-- V coordinate within the sprite [0, srcH).
				local v = math.floor(
					(scrY - (horizonPx - spriteH / 2)) / spriteH * srcH
				)
				v = math.clamp(v, 0, srcH - 1)

				-- Map source V to texture pixel Y.
				local texY = (srcOffsetY + v) % texH

				local srcIdx = (texY * texW + texX) * 4 + 1
				local a = texPixels[srcIdx + 3]

				-- Skip transparent pixels.
				if a < 128 then continue end

				-- Angular term: flashlight combines the column's horizontal angle with this row's
				-- vertical term for a round beam; radial/cone use the per-column value (1 / taper).
				local angTerm = if flashMode
					then flashlightTerm(relH2col, wallRelV2[scrY], coneAngle, coneEdge)
					else angCol
				local bb = spriteBase + spritePL * angTerm
				if bb > 1 then bb = 1 end

				local dstOff = ((scrY - 1) * wallW + (scrX - 1)) * 4
				buffer.writeu8(outBuf, dstOff,     math.floor(texPixels[srcIdx]     * bb))
				buffer.writeu8(outBuf, dstOff + 1, math.floor(texPixels[srcIdx + 1] * bb))
				buffer.writeu8(outBuf, dstOff + 2, math.floor(texPixels[srcIdx + 2] * bb))
				buffer.writeu8(outBuf, dstOff + 3, a)
			end
		end
	end

	-- Commit updated buffer — sprites and walls are now composited together.
	self._wallEditImg:WritePixelsBuffer(
		Vector2.new(0, 0), Vector2.new(wallW, wallH), outBuf
	)
end

function FPRenderer:Show() self._container.Visible = true  end
function FPRenderer:Hide() self._container.Visible = false end

return FPRenderer
