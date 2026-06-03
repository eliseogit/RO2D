-- ObjectRenderer: renders billboard sprite instances in the 2D topdown view.
-- One ImageLabel per sprite instance, allocated in LoadRoom and mutated each
-- Update() call — no Instance.new() in the hot path.
-- Y-sorting: ZIndex is recalculated each frame from world Y position so sprites
-- closer to the bottom of the screen render in front of sprites higher up,
-- matching how RPG games like Undertale/Omori handle depth.
-- Sprites scale with tileSize * displayScale to stay proportional to the tile grid.

local ObjectRenderer = {}
ObjectRenderer.__index = ObjectRenderer

-- Base ZIndex for sprites. Player is at ZIndex 10; sprites sort around it via Y offset.
local BASE_ZINDEX = 5

-- Converts a world Y position to a ZIndex offset for Y-sorting.
-- Higher Y (lower on screen) = higher ZIndex = renders in front.
local function yToZIndex(worldY, tileSize)
	return BASE_ZINDEX + math.floor(worldY / tileSize)
end

function ObjectRenderer.new(worldContainer, roomData, spriteStates)
	local self = setmetatable({}, ObjectRenderer)
	self._container    = worldContainer
	self._labels       = {}  -- map of spriteState.id -> ImageLabel
	self._roomW        = 0
	self._roomH        = 0
	self._tileSize     = 16
	self._displayScale = 1
	self:LoadRoom(roomData, spriteStates)
	return self
end

-- Destroys all existing sprite labels and creates new ones for the new room.
function ObjectRenderer:LoadRoom(roomData, spriteStates)
	-- Destroy existing labels.
	for _, label in pairs(self._labels) do
		label:Destroy()
	end
	self._labels = {}

	-- Store room dimensions for world-to-scale conversion.
	self._tileSize     = roomData.tileSize or 16
	self._displayScale = roomData.displayScale or 1
	self._roomW        = roomData.cols * self._tileSize
	self._roomH        = roomData.rows * self._tileSize

	-- Allocate one ImageLabel per sprite instance.
	for _, state in ipairs(spriteStates) do
		local def = state.spriteDef
		-- Sprite display size in pixels: tile units * tileSize * displayScale.
		local pxW = def.width  * self._tileSize * self._displayScale
		local pxH = def.height * self._tileSize * self._displayScale

		local label = Instance.new("ImageLabel")
		label.Name                   = "Sprite_" .. state.id
		-- AnchorPoint (0.5, 1) = center bottom: sprite stands on its world position.
		label.AnchorPoint            = Vector2.new(0.5, 1)
		label.Size                   = UDim2.fromScale(pxW / self._roomW, pxH / self._roomH)
		label.Position               = UDim2.fromScale(state.x / self._roomW, state.y / self._roomH)
		label.BackgroundTransparency = 1
		label.BorderSizePixel        = 0
		label.ZIndex                 = yToZIndex(state.y, self._tileSize)
		label.Parent                 = self._container

		-- Apply initial visual state.
		self:_applyAsset(label, state.asset, def)

		self._labels[state.id] = label
	end
end

-- Applies asset data to a label — handles both single asset and sprite sheet patterns.
function ObjectRenderer:_applyAsset(label, assetData, def)
	if not assetData then
		label.Image = ""
		return
	end

	if assetData.kind == "sheet" then
		label.Image           = assetData.sheet     or ""
		label.ImageRectSize   = assetData.frameSize or Vector2.new(0, 0)
		label.ImageRectOffset = assetData.offset    or Vector2.new(0, 0)
		label.ScaleType       = Enum.ScaleType.Stretch
	else
		label.Image           = assetData.asset or ""
		label.ImageRectSize   = Vector2.new(0, 0)
		label.ImageRectOffset = Vector2.new(0, 0)
		label.ScaleType       = Enum.ScaleType.Stretch
	end
end

-- Called every Heartbeat from GameManager with fresh sprite states from SpriteManager.
-- Mutates existing labels — no allocation in this path.
function ObjectRenderer:Update(spriteStates)
	for _, state in ipairs(spriteStates) do
		local label = self._labels[state.id]
		if not label then continue end

		-- Update position.
		label.Position = UDim2.fromScale(
			state.x / self._roomW,
			state.y / self._roomH
		)

		-- Update Y-sort ZIndex.
		label.ZIndex = yToZIndex(state.y, self._tileSize)

		-- Update visual asset (frame/direction may have changed).
		self:_applyAsset(label, state.asset, state.spriteDef)
	end
end

-- Hides all sprite labels — called when entering FP mode.
function ObjectRenderer:Hide()
	for _, label in pairs(self._labels) do
		label.Visible = false
	end
end

-- Shows all sprite labels — called when returning to 2D mode.
function ObjectRenderer:Show()
	for _, label in pairs(self._labels) do
		label.Visible = true
	end
end

-- Destroys all labels — call when tearing down the renderer entirely.
function ObjectRenderer:Destroy()
	for _, label in pairs(self._labels) do
		label:Destroy()
	end
	self._labels    = {}
	self._container = nil
end

return ObjectRenderer
