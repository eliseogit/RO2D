--!native
-- TilemapRenderer: builds the 2-D visual representation of a room from tile data.
-- Strategy: one full-canvas ImageLabel for the floor (cheaper than one per floor tile),
-- then one ImageLabel per non-walkable tile. Tile positions are expressed in [0,1] scale space
-- so the room renders correctly at any canvas size.
-- Appearance (texture + color) is resolved through GetWallAppearance, which falls back
-- to magenta for rooms missing the matching texture set or tile type definition.
local FLOOR_COLOR = Color3.fromRGB(255, 0, 255)  -- magenta fallback matches FALLBACK in GetWallAppearance

local GetWallAppearance = require(script.Parent.GetWallAppearance)
-- Shared brightness math (same module FPRenderer uses) so the top-down view lights wall tiles with
-- identical values to the FP view — no jarring shift when switching views.
local Lighting = require(script.Parent.Lighting)
-- Frame-time instrumentation: tags the darkness-overlay WritePixelsBuffer commit (nested
-- inside the 2d.overlay label GameManager wraps around Update) to split loop vs upload cost.
local Profiler = require(script.Parent.Profiler)

-- Horizontal sampling stride for the darkness overlay: exact lighting eval every OV_STRIDE
-- buffer pixels, linear interpolation between (the light field is smooth at this scale).
-- Same technique as FPRenderer's EM_STRIDE. Production clients get no native codegen, so
-- per-pixel math is the entire cost of this pass.
local OV_STRIDE     = 4
local INV_OV_STRIDE = 1 / OV_STRIDE

-- Shared empty dynamic-emitter list for parallel dispatches (SendMessage tuples must not
-- contain nil holes, and reusing one table avoids a per-frame allocation).
local EMPTY_DYN = {}

local TilemapRenderer = {}
TilemapRenderer.__index = TilemapRenderer

function TilemapRenderer.new(canvas: Frame, roomData, tileTypes, zoom: number?)
	local self = setmetatable({}, TilemapRenderer)

	local container = Instance.new("Frame")
	container.Name                   = "TilemapContainer"
	container.Size                   = UDim2.fromScale(1, 1)
	container.BackgroundTransparency = 1
	container.BorderSizePixel        = 0
	container.Parent                 = canvas
	self._container = container

	-- Lighting: floor AND walls are shaded per-pixel by the darkness overlay (see below), so wall
	-- tiles need no per-tile brightness state — they render as full-bright textured labels and the
	-- overlay (layered above them) does the darkening.
	self._lightingCfg  = nil   -- set via SetLightingConfig(); nil = no lighting applied (uniform)
	self._emitterMap   = nil   -- set via SetEmitters(); baked static-emitter lightmap (nil = none)
	self._tileSizePx   = roomData.tileSize   -- world pixels per tile, for player→tile conversion
	self._roomCols     = roomData.cols       -- room size in tiles, for the parallel overlay's
	self._roomRows     = roomData.rows       --   room-fraction strip placement
	self._parallelOverlay = nil   -- ParallelOverlay manager; set via SetParallelOverlay (nil = single-thread)
	self._dynamicEmitters = nil   -- prepared remote-beam list; set via SetDynamicEmitters (nil = none)
	self._povHidden       = false -- avoids re-sending "hide" every disabled frame

	-- Layer 1: single full-canvas floor background.
	-- Floor appearance comes from TileTypes[1] resolved through the room's textureSet.
	local setName      = roomData.textureSet
	local floorDef     = tileTypes and tileTypes[1]
	local floorSet     = floorDef and setName and floorDef.textureSets and floorDef.textureSets[setName]
	local floorTexture = floorSet and floorSet.textures and floorSet.textures.face
	local floorColor   = (floorSet and floorSet.color) or FLOOR_COLOR

	-- displayScale enlarges tiles visually without affecting collision or camera logic,
	-- which both use the raw tileSize. Falls back to 1 for rooms that omit the field.
	-- zoom mirrors the camera's room zoom so texture tiling stays aligned at any zoom level.
	local displayScale   = roomData.displayScale or 1
	local tileSize       = roomData.tileSize
	local visualTileSize = tileSize * displayScale * (zoom or 1)

	local floor = Instance.new("ImageLabel")
	floor.Name                   = "Floor"
	floor.Size                   = UDim2.fromScale(1, 1)
	floor.Position               = UDim2.fromOffset(0, 0)
	floor.BackgroundColor3       = floorColor
	floor.BackgroundTransparency = if floorTexture then 1 else 0
	floor.Image                  = floorTexture or ""
	floor.ScaleType              = Enum.ScaleType.Tile
	floor.TileSize               = UDim2.fromOffset(visualTileSize, visualTileSize)
	floor.BorderSizePixel        = 0
	floor.ZIndex                 = 1
	floor.Parent                 = container

	-- Layer 2: one ImageLabel per wall tile.
	-- roomW/roomH use the true unscaled dimensions so UDim2 scale fractions map correctly
	-- to the container. The visual tile size only controls how textures are sampled/tiled.
	local roomW = roomData.cols * tileSize  -- total pixel width of the room
	local roomH = roomData.rows * tileSize  -- total pixel height of the room
	-- tileW/tileH: one tile's size as a fraction of the total room dimensions.
	-- UDim2.fromScale expects [0,1], so every tile position and size is expressed
	-- as (pixelValue / roomDimension). For a 16px tile in a 1920px-wide room: 16/1920 ≈ 0.00833.
	local tileW = tileSize / roomW
	local tileH = tileSize / roomH

	for r = 1, roomData.rows do
		for c = 1, roomData.cols do
			local tileType = roomData.tiles[r][c]
			local tileDef  = tileTypes and tileTypes[tileType]
			if tileDef and not tileDef.walkable then
				local appearance = GetWallAppearance(roomData, tileTypes, r, c)
				local texture    = appearance.textures.face

				local frame = Instance.new("ImageLabel")
				frame.Size                   = UDim2.fromScale(tileW, tileH)
				-- (c-1) converts 1-based column to 0-based offset; multiplying by tileW
				-- gives the left edge of this tile as a fraction of the room width.
				frame.Position               = UDim2.fromScale((c - 1) * tileW, (r - 1) * tileH)
				frame.BackgroundColor3       = appearance.color
				frame.BackgroundTransparency = if texture then 1 else 0
				frame.Image                  = texture or ""
				frame.ScaleType              = Enum.ScaleType.Tile
				frame.TileSize               = UDim2.fromOffset(visualTileSize, visualTileSize)
				frame.BorderSizePixel        = 0
				frame.ZIndex                 = 3   -- below the floor darkness overlay (4), which shades walls too
				frame.Parent                 = container
			end
		end
	end

	-- Floor + wall lighting: a low-res "darkness" EditableImage stretched over the visible viewport.
	-- Each pixel writes RGB=0, Alpha=(1-b)*255, so source-over compositing multiplies whatever is
	-- beneath it by b (result = surface*b). It sits ABOVE both the floor (ZIndex 1) and the wall tiles
	-- (ZIndex 3), so it shades floor AND walls per-pixel by the world position under each pixel — walls
	-- get the same smooth gradient as the floor with no per-tile work. It stays inside this tilemap
	-- container, whose whole band renders below the sprites/player, so those are unaffected (sprites
	-- keep their own ImageColor3). Low-res buffer + Stretch gives a smooth result while keeping the
	-- surface textures crisp (the pass only encodes the light field into the alpha channel).
	self._roomWpx   = roomW
	self._roomHpx   = roomH
	self._floorBufW = 240
	self._floorBufH = 135

	local AssetService = game:GetService("AssetService")
	local floorImg = AssetService:CreateEditableImage({
		Size = Vector2.new(self._floorBufW, self._floorBufH)
	})
	local overlay = Instance.new("ImageLabel")
	overlay.Name                   = "FloorLightOverlay"
	overlay.BackgroundTransparency = 1
	overlay.ScaleType              = Enum.ScaleType.Stretch
	overlay.ZIndex                 = 4   -- above floor (1) and walls (3) so it shades both
	overlay.Visible                = false  -- shown on the first lit Update
	overlay.ImageContent           = Content.fromObject(floorImg)
	overlay.Parent                 = container

	self._floorOverlay = overlay
	self._floorImg     = floorImg
	self._floorBuf     = buffer.create(self._floorBufW * self._floorBufH * 4)
	-- Per-row brightness samples at OV_STRIDE boundaries (see the two-phase pass in Update).
	self._floorBScratch = table.create(math.floor((self._floorBufW - 1) / 4) + 2, 0)

	return self
end

-- Stores the live LightingConfig table (same instance the FP renderer holds). Held by reference so
-- debug-panel edits take effect on the next Update without re-pushing.
function TilemapRenderer:SetLightingConfig(cfg)
	self._lightingCfg = cfg
end

-- Stores the baked static-emitter lightmap for this room (from Lighting.bakeEmitters). nil = the room
-- has no emitters, so the overlay pass skips emitter sampling entirely. Re-pushed by swapRoom.
function TilemapRenderer:SetEmitters(map)
	self._emitterMap = map
	-- Band workers hold the static map too (identity-guarded in the manager, so the per-frame
	-- re-push from applyDynamicEmitters only crosses the VM boundary when the map changes).
	if self._parallelOverlay then
		self._parallelOverlay:SetStaticEmitters(map)
	end
end

-- Stores the prepared dynamic-emitter list (remote-player beams, tile units — the shape
-- applyDynamicEmitters builds). Evaluated ANALYTICALLY at overlay chunk boundaries — in the
-- fallback pass and the band workers alike — instead of being baked into the lightmap, so
-- moving beams render as smoothly as the local player's. nil/empty clears.
function TilemapRenderer:SetDynamicEmitters(list)
	self._dynamicEmitters = if list and #list > 0 then list else nil
end

-- Attaches the ParallelOverlay manager: Update then dispatches the light field to the band
-- workers (at Performance.overlayResW/H) instead of rendering the 240x135 overlay on this
-- thread. Must be re-called on every room swap — this renderer and its container are rebuilt,
-- and Attach re-points the workers' strips at the new container.
function TilemapRenderer:SetParallelOverlay(mgr)
	self._parallelOverlay = mgr
	mgr:Attach(self._container, self._roomCols, self._roomRows)
	self._floorOverlay.Visible = false
end

-- Applies brightness to wall tiles (per-tile ImageColor3) and the floor (a viewport-sized darkness
-- overlay), matching FP's computeBrightness. Called each playing-state frame. side=0 (no FP face
-- shading overhead); dist is the euclidean player→point distance in tile units (FP uses perpendicular
-- ray distance — accepted near-parity). camX/camY (world px) + zoom describe the current viewport for
-- the floor pass. No-op until SetLightingConfig has been called.
function TilemapRenderer:Update(playerX, playerY, facing, camX, camY, zoom)
	local cfg = self._lightingCfg
	if not cfg then return end

	-- Lighting disabled = fully flat, full-bright map. Walls/floor are never tinted (the overlay does
	-- all shading), so this just hides the overlay — floor + walls then render at full brightness — and
	-- skips the per-pixel pass. The pass below re-shows the overlay on re-enable.
	if cfg.enabled == false then
		self._floorOverlay.Visible = false
		if self._parallelOverlay and not self._povHidden then
			self._parallelOverlay:Hide()
			self._povHidden = true
		end
		return
	end

	local tileSize = self._tileSizePx
	local posX = playerX / tileSize
	local posY = playerY / tileSize

	-- Floor + walls: render the light field into the darkness overlay for the current viewport. The
	-- overlay is positioned/sized (in room-fraction space) to cover exactly the visible world rect, so
	-- its content lines up with the world-space floor and wall tiles. Alpha = 1-b multiplies the
	-- surfaces beneath (floor + walls) by b.
	-- The lighting math is inlined (mirrors Lighting.computeBrightness with side=0, no per-tile
	-- ambient) and evaluated exactly only at every OV_STRIDE-th pixel of a row, lerped between —
	-- a cross-module call plus sqrt/atan2 per pixel is what made this pass the top-down
	-- bottleneck on production clients. The cone/flashlight angle uses acos(dot/dist), which is
	-- identical to the wrapped-atan2 |rel| the shared helper computes. Keep in sync with
	-- computeBrightness.
	if self._floorImg and camX and zoom then
		local bufW = self._floorBufW
		local bufH = self._floorBufH
		local buf  = self._floorBuf
		local viewW = 960 / zoom  -- visible world px (matches CameraController)
		local viewH = 540 / zoom

		-- Parallel path: the band workers render the light field at their own (higher)
		-- resolution; this thread only resolves the frame constants and dispatches. The rect
		-- is padded half a tile on every side so the strips' one-frame lag can't expose an
		-- unlit sliver at the screen edge while the camera pans.
		local pov = self._parallelOverlay
		if pov and pov:IsConfigured() then
			local pl        = cfg.playerLight
			local plEnabled = (pl and pl.enabled) == true
			local cfgFlat = {
				ambient   = cfg.roomAmbient or cfg.ambientLight or 1.0,
				plEnabled = plEnabled,
				intensity = if plEnabled then pl.intensity else 0,
				radius    = if plEnabled then pl.radius else 1,
				mode      = if plEnabled then pl.mode else nil,
				coneAngle = if plEnabled then (pl.coneAngle or 0) else 0,
				coneEdge  = if plEnabled then (pl.coneEdge or 0) else 0,
			}
			local pad = 0.5  -- tiles
			pov:Dispatch(
				camX / tileSize - pad, camY / tileSize - pad,
				viewW / tileSize + 2 * pad, viewH / tileSize + 2 * pad,
				posX, posY, facing or 0,
				cfgFlat, self._dynamicEmitters or EMPTY_DYN
			)
			self._povHidden = false
			return
		end

		self._floorOverlay.Position = UDim2.fromScale(camX / self._roomWpx, camY / self._roomHpx)
		self._floorOverlay.Size     = UDim2.fromScale(viewW / self._roomWpx, viewH / self._roomHpx)
		self._floorOverlay.Visible  = true

		-- Static emitters: additive on top of ambient + player light, sampled from the baked
		-- lightmap and fogged by player→point distance so both views render a torch identically.
		local emap = self._emitterMap
		local dyn  = self._dynamicEmitters  -- remote beams, evaluated analytically (no lightmap quantization)
		local sampleEmitters = Lighting.sampleEmitters
		local emitterContrib = Lighting.emitterContrib
		local invMaxDist = 1 / Lighting.MAX_DIST

		-- Per-call lighting constants (resolved once, not per pixel).
		local ambient     = cfg.roomAmbient or cfg.ambientLight or 1.0
		local pl          = cfg.playerLight
		local plEnabled   = pl and pl.enabled
		local plIntensity = if plEnabled then pl.intensity  else 0
		local invRadius   = if plEnabled then 1 / pl.radius else 0
		local mode        = if plEnabled then pl.mode else nil
		local coneMode    = mode == "cone"
		local usesAngle   = coneMode or mode == "flashlight"
		local fxv         = math.cos(facing or 0)
		local fyv         = math.sin(facing or 0)
		local coneAngle   = if usesAngle then pl.coneAngle else 0
		local coneEdge    = if usesAngle then pl.coneEdge  else 0
		local invConeEdge = if coneEdge > 0 then 1 / coneEdge else 1e30
		-- Flashlight taper constants in squared-angle space (see FPRenderer's inlined form).
		local fOuter  = coneAngle + coneEdge
		local fOuter2 = fOuter * fOuter
		local fInner2 = coneAngle * coneAngle
		local fInvRim = if fOuter2 > fInner2 then 1 / (fOuter2 - fInner2) else 1e30

		local stepX    = viewW / bufW
		local stepY    = viewH / bufH
		local stepXt   = stepX / tileSize        -- world step per buffer pixel, in tile units
		local strideXt = stepXt * OV_STRIDE
		local wx0      = (camX + 0.5 * stepX) / tileSize  -- world x of the row's first pixel center
		local nB       = math.floor((bufW - 1) * INV_OV_STRIDE) + 2
		local bScratch = self._floorBScratch

		for by = 0, bufH - 1 do
			local wy  = (camY + (by + 0.5) * stepY) / tileSize
			local dy  = wy - posY
			local dy2 = dy * dy
			local rowOff = by * bufW

			-- Phase 1: exact brightness at chunk boundaries.
			local wx = wx0
			for ci = 1, nB do
				local dx   = wx - posX
				local dist = math.sqrt(dx * dx + dy2)
				local fog  = 1 - dist * invMaxDist
				if fog < 0 then fog = 0 end
				local b = ambient * fog
				if plEnabled then
					local falloff = 1 - dist * invRadius
					if falloff < 0 then falloff = 0 end
					falloff = falloff * falloff
					if usesAngle and falloff > 0 and dist > 1e-9 then
						local cosRel = (dx * fxv + dy * fyv) / dist
						if cosRel > 1 then cosRel = 1 elseif cosRel < -1 then cosRel = -1 end
						local rel = math.acos(cosRel)
						if coneMode then
							if rel <= coneAngle then
								-- full contribution
							elseif rel <= fOuter then
								falloff *= 1 - (rel - coneAngle) * invConeEdge
							else
								falloff = 0
							end
						else
							local t = (fOuter2 - rel * rel) * fInvRim
							if t > 1 then t = 1 elseif t < 0 then t = 0 end
							falloff *= t
						end
					end
					b += falloff * plIntensity
				end
				if emap or dyn then
					local e = if emap then sampleEmitters(emap, wx, wy) else 0
					if dyn then
						for _, dm in ipairs(dyn) do
							e += emitterContrib(
								dm.ex, dm.ey, wx, wy,
								dm.radius, dm.intensity, dm.mode, dm.facing, dm.coneAngle, dm.coneEdge
							)
						end
					end
					b += fog * e
				end
				if b > 1 then b = 1 end
				bScratch[ci] = b
				wx += strideXt
			end

			-- Phase 2: lerp brightness across chunks and write the darkness alpha. RGB stays 0;
			-- alpha is the high byte of the little-endian RGBA u32, so one writeu32 replaces
			-- four writeu8 calls.
			local ci2    = 1
			local bCur   = bScratch[1]
			local bStep  = (bScratch[2] - bCur) * INV_OV_STRIDE
			local bCount = OV_STRIDE
			for bx = 0, bufW - 1 do
				if bCount == 0 then
					ci2 += 1
					bCur   = bScratch[ci2]
					bStep  = (bScratch[ci2 + 1] - bCur) * INV_OV_STRIDE
					bCount = OV_STRIDE
				end
				buffer.writeu32(buf, (rowOff + bx) * 4, (255 - math.floor(bCur * 255 + 0.5)) * 16777216)
				bCur += bStep
				bCount -= 1
			end
		end
		Profiler.Begin("2d.overlay.commit")
		self._floorImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(bufW, bufH), buf)
		Profiler.End("2d.overlay.commit")
	end
end

function TilemapRenderer:Destroy()
	-- Explicitly release the floor lightmap EditableImage; the overlay label is a child of the
	-- container and is destroyed with it. swapRoom rebuilds a fresh TilemapRenderer each transition.
	if self._floorImg then
		self._floorImg:Destroy()
		self._floorImg = nil
	end
	self._container:Destroy()
end

return TilemapRenderer