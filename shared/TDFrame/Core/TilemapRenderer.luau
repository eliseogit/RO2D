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
		return
	end

	local computeBrightness = Lighting.computeBrightness
	local tileSize = self._tileSizePx
	local posX = playerX / tileSize
	local posY = playerY / tileSize

	-- Floor + walls: render the light field into the darkness overlay for the current viewport. The
	-- overlay is positioned/sized (in room-fraction space) to cover exactly the visible world rect, so
	-- its content lines up with the world-space floor and wall tiles. Alpha = 1-b multiplies the
	-- surfaces beneath (floor + walls) by b.
	if self._floorImg and camX and zoom then
		local bufW = self._floorBufW
		local bufH = self._floorBufH
		local buf  = self._floorBuf
		local viewW = 960 / zoom  -- visible world px (matches CameraController)
		local viewH = 540 / zoom

		self._floorOverlay.Position = UDim2.fromScale(camX / self._roomWpx, camY / self._roomHpx)
		self._floorOverlay.Size     = UDim2.fromScale(viewW / self._roomWpx, viewH / self._roomHpx)
		self._floorOverlay.Visible  = true

		-- Static emitters: additive on top of ambient + player light, sampled from the baked per-tile
		-- lightmap by world position (nil map = room has no emitters, skipped per pixel).
		local emap = self._emitterMap
		local sampleEmitters = Lighting.sampleEmitters
		local maxDist = Lighting.MAX_DIST  -- fog the emitter like FP so both views match; drop to un-fog top-down

		local stepX = viewW / bufW
		local stepY = viewH / bufH
		for by = 0, bufH - 1 do
			local wy = (camY + (by + 0.5) * stepY) / tileSize
			local rowOff = by * bufW
			for bx = 0, bufW - 1 do
				local wx = (camX + (bx + 0.5) * stepX) / tileSize
				local dx = wx - posX
				local dy = wy - posY
				local dist = math.sqrt(dx * dx + dy * dy)
				local b = computeBrightness(playerX, playerY, wx, wy, dist, 0, facing, cfg, nil)
				if emap then
					-- Fog the emitter by player→point distance (same fog computeBrightness uses) so both
					-- views render a torch identically. Remove `math.clamp(...) *` to un-fog top-down.
					b = b + math.clamp(1 - dist / maxDist, 0, 1) * sampleEmitters(emap, wx, wy)
					if b > 1 then b = 1 end
				end
				local off = (rowOff + bx) * 4
				buffer.writeu8(buf, off,     0)
				buffer.writeu8(buf, off + 1, 0)
				buffer.writeu8(buf, off + 2, 0)
				buffer.writeu8(buf, off + 3, math.floor((1 - b) * 255 + 0.5))
			end
		end
		self._floorImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(bufW, bufH), buf)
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