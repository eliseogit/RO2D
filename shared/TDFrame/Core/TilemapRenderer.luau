-- TilemapRenderer: builds the 2-D visual representation of a room from tile data.
-- Strategy: one full-canvas ImageLabel for the floor (cheaper than one per floor tile),
-- then one ImageLabel per non-walkable tile. Tile positions are expressed in [0,1] scale space
-- so the room renders correctly at any canvas size.
-- Appearance (texture + color) is resolved through GetWallAppearance, which falls back
-- to magenta for rooms missing the matching texture set or tile type definition.
local FLOOR_COLOR = Color3.fromRGB(255, 0, 255)  -- magenta fallback matches FALLBACK in GetWallAppearance

local GetWallAppearance = require(script.Parent.GetWallAppearance)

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
				frame.ZIndex                 = 2
				frame.Parent                 = container
			end
		end
	end

	return self
end

function TilemapRenderer:Destroy()
	self._container:Destroy()
end

return TilemapRenderer