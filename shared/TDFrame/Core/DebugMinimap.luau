-- DebugMinimap: top-down debug overlay anchored bottom-right of the canvas.
-- Shows the tile grid (walkable vs wall), the player position, a facing line,
-- and red dots for sprite colliders. Toggled by the T key (handled in GameManager).
-- The whole room is scaled to fit within MAP_SIZE on the longest axis, so the
-- overlay stays compact regardless of room dimensions.

local DebugMinimap = {}
DebugMinimap.__index = DebugMinimap

local MAP_SIZE     = 160   -- target overlay side length in canvas pixels
local PLAYER_DOT   = 4
local SPRITE_DOT   = 3
local FACING_LEN   = 10
local FACING_THICK = 2
local CANVAS_W     = 960
local CANVAS_H     = 540
local Z            = 50    -- above HUD indicator (20), below pause (85) and fade (100)

local COLOR_BG     = Color3.fromRGB(0, 0, 0)
local COLOR_WALK   = Color3.fromRGB(40, 40, 50)
local COLOR_WALL   = Color3.fromRGB(140, 140, 160)
local COLOR_PLAYER = Color3.fromRGB(255, 255, 255)
local COLOR_FACING = Color3.fromRGB(255, 230, 60)
local COLOR_SPRITE = Color3.fromRGB(255, 60, 60)

-- Mirrors RoomManager:IsWalkable but operates directly on tile ids so the minimap
-- can be built without going through the runtime manager.
local function tileWalkable(tileTypes, tile): boolean
	if tile == nil then return false end
	if tileTypes then
		local def = tileTypes[tile]
		return def ~= nil and def.walkable == true
	end
	return tile == 1
end

function DebugMinimap.new(canvas, roomData, tileTypes)
	local self = setmetatable({}, DebugMinimap)

	local container = Instance.new("Frame")
	container.Name                   = "DebugMinimap"
	container.AnchorPoint            = Vector2.new(1, 1)
	container.Position               = UDim2.fromScale(1, 1)
	container.Size                   = UDim2.fromScale(MAP_SIZE / CANVAS_W, MAP_SIZE / CANVAS_H)
	container.BackgroundColor3       = COLOR_BG
	container.BackgroundTransparency = 0.4
	container.BorderSizePixel        = 0
	container.ZIndex                 = Z
	container.Visible                = false
	container.Parent                 = canvas
	self._container  = container
	self._tileFrames = {}
	self._spriteDots = {}

	-- Player dot: AnchorPoint centred so Position is interpreted as the dot's centre.
	local dot = Instance.new("Frame")
	dot.Name             = "Player"
	dot.AnchorPoint      = Vector2.new(0.5, 0.5)
	dot.Size             = UDim2.fromOffset(PLAYER_DOT, PLAYER_DOT)
	dot.BackgroundColor3 = COLOR_PLAYER
	dot.BorderSizePixel  = 0
	dot.ZIndex           = Z + 2
	dot.Parent           = container
	self._playerDot = dot

	-- Facing line: AnchorPoint (0, 0.5) puts the rotation pivot at the line's
	-- left-middle, so the line always extends outward from the player position.
	local facing = Instance.new("Frame")
	facing.Name             = "Facing"
	facing.AnchorPoint      = Vector2.new(0, 0.5)
	facing.Size             = UDim2.fromOffset(FACING_LEN, FACING_THICK)
	facing.BackgroundColor3 = COLOR_FACING
	facing.BorderSizePixel  = 0
	facing.ZIndex           = Z + 1
	facing.Parent           = container
	self._facingLine = facing

	self:LoadRoom(roomData, tileTypes)
	return self
end

local function rebuildTiles(self, roomData, tileTypes)
	for _, f in ipairs(self._tileFrames) do
		f:Destroy()
	end
	self._tileFrames = {}

	local roomW = roomData.cols * roomData.tileSize
	local roomH = roomData.rows * roomData.tileSize
	-- Uniform scale fits the longest axis; the shorter axis is centred via offset.
	local scale = math.min(MAP_SIZE / roomW, MAP_SIZE / roomH)
	local cellPx = roomData.tileSize * scale
	-- ceil+1 prevents hairline gaps between adjacent tiles when cellPx is fractional.
	local cellSide = math.ceil(cellPx) + 1

	self._scale   = scale
	self._offsetX = (MAP_SIZE - roomW * scale) / 2
	self._offsetY = (MAP_SIZE - roomH * scale) / 2

	for row = 1, roomData.rows do
		local tilesRow = roomData.tiles[row]
		if tilesRow then
			for col = 1, roomData.cols do
				local tile = tilesRow[col]
				local f = Instance.new("Frame")
				f.Size             = UDim2.fromOffset(cellSide, cellSide)
				f.Position         = UDim2.fromOffset(
					self._offsetX + (col - 1) * cellPx,
					self._offsetY + (row - 1) * cellPx
				)
				f.BackgroundColor3 = if tileWalkable(tileTypes, tile) then COLOR_WALK else COLOR_WALL
				f.BorderSizePixel  = 0
				f.ZIndex           = Z
				f.Parent           = self._container
				table.insert(self._tileFrames, f)
			end
		end
	end
end

function DebugMinimap:LoadRoom(roomData, tileTypes)
	rebuildTiles(self, roomData, tileTypes)
	-- Drop sprite dots; the next Update rebuilds them with the new room's ids.
	for _, dot in pairs(self._spriteDots) do
		dot:Destroy()
	end
	self._spriteDots = {}
end

function DebugMinimap:SetVisible(v: boolean)
	self._container.Visible = v
end

function DebugMinimap:IsVisible(): boolean
	return self._container.Visible
end

function DebugMinimap:Update(playerX: number, playerY: number, facingAngle: number, spriteStates)
	if not self._container.Visible then return end

	local scale = self._scale
	local ox, oy = self._offsetX, self._offsetY

	local px = UDim2.fromOffset(ox + playerX * scale, oy + playerY * scale)
	self._playerDot.Position  = px
	self._facingLine.Position = px
	-- Roblox UI Rotation is clockwise in screen space, matching the angle convention
	-- (0=right, pi/2=down, pi=left, 3pi/2=up). Direct radian→degree conversion works.
	self._facingLine.Rotation = math.deg(facingAngle)

	-- Pool sprite dots by id: reuse existing frames, create on first sight, hide stragglers.
	local seen = {}
	if spriteStates then
		for _, s in ipairs(spriteStates) do
			if s.spriteDef and s.spriteDef.collision then
				local dot = self._spriteDots[s.id]
				if not dot then
					dot = Instance.new("Frame")
					dot.AnchorPoint      = Vector2.new(0.5, 0.5)
					dot.Size             = UDim2.fromOffset(SPRITE_DOT, SPRITE_DOT)
					dot.BackgroundColor3 = COLOR_SPRITE
					dot.BorderSizePixel  = 0
					dot.ZIndex           = Z + 1
					dot.Parent           = self._container
					self._spriteDots[s.id] = dot
				end
				dot.Position = UDim2.fromOffset(ox + s.x * scale, oy + s.y * scale)
				dot.Visible  = true
				seen[s.id]   = true
			end
		end
	end
	for id, dot in pairs(self._spriteDots) do
		if not seen[id] then
			dot.Visible = false
		end
	end
end

return DebugMinimap
