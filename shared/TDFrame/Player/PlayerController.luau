-- PlayerController: moves the player in 2-D top-down mode with sub-pixel accumulation,
-- grid snapping, bounds clamping, and four-corner tile collision.
-- Sub-pixel accumulation prevents movement loss from truncation at low frame rates;
-- grid snapping ensures the player always lands on tile-aligned positions;
-- four-corner checking catches cases where the sprite center is in a floor tile
-- but a corner overlaps a wall.
local GRID_SIZE      = 2   -- snap granularity matches tile size so player aligns to tile grid
local MOVE_SPEED     = 120 -- pixels per second
local SPRITE_HALF    = 14  -- player half-size for sprite AABB overlap; pairs with per-collider hw/hh

local PlayerController = {}
PlayerController.__index = PlayerController

-- Dominant-axis rule: whichever component has greater magnitude determines facing.
-- Ties (equal X and Y) default to horizontal (X branch) by using >=.
local function directionFromVector(v: Vector2): string
	if math.abs(v.X) >= math.abs(v.Y) then
		return if v.X > 0 then "right" else "left"
	else
		return if v.Y > 0 then "down" else "up"
	end
end

-- AABB overlap test between the player box (half-size SPRITE_HALF) at (x, y) and
-- every sprite collider. Each collider carries its own half-extents (c.hw, c.hh)
-- and a center offset (c.ox, c.oy) resolved by SpriteManager from the sprite's
-- optional collider table.
local function isClearOfColliders(spriteManager, x: number, y: number): boolean
	if not spriteManager then return true end
	for _, c in ipairs(spriteManager:GetColliders()) do
		local cx = c.x + c.ox
		local cy = c.y + c.oy
		if math.abs(x - cx) < (SPRITE_HALF + c.hw) and math.abs(y - cy) < (SPRITE_HALF + c.hh) then
			return false
		end
	end
	return true
end

function PlayerController.new(entity, roomManager, spriteManager)
	local self = setmetatable({}, PlayerController)
	self._entity        = entity
	self._roomManager   = roomManager
	self._spriteManager = spriteManager
	self._lastFacing    = "down"
	local x, y = entity:GetPosition()
	-- _accumX/_accumY: sub-pixel accumulator. Fractional pixel movement accumulates here
	-- each frame before being rounded to the nearest grid boundary.
	self._accumX    = x
	self._accumY    = y
	-- _snappedX/_snappedY: last grid-aligned position confirmed to be walkable.
	-- Used to roll back the accumulator if the next position is blocked.
	self._snappedX  = x
	self._snappedY  = y
	return self
end

function PlayerController:Step(dt: number, moveVector: Vector2)
	if moveVector == Vector2.zero then
		self._entity:SetDirection("idle_" .. self._lastFacing)
		return
	end

	-- Normalize diagonal inputs so speed is consistent in all 8 directions.
	-- Magnitude > 1 only when both X and Y are non-zero (diagonal); single-axis
	-- inputs have magnitude exactly 1 and don't need normalization.
	local normalized = moveVector.Magnitude > 1
		and moveVector.Unit
		or  moveVector

	-- Update facing direction and walk sprite
	local facing = directionFromVector(normalized)
	self._lastFacing = facing
	self._entity:SetDirection(facing)

	-- Accumulate sub-pixel movement
	self._accumX += normalized.X * MOVE_SPEED * dt
	self._accumY += normalized.Y * MOVE_SPEED * dt

	-- Snap to grid
	local snappedX = math.round(self._accumX / GRID_SIZE) * GRID_SIZE
	local snappedY = math.round(self._accumY / GRID_SIZE) * GRID_SIZE

	-- Clamp to room bounds (treating player center as the reference point)
	local bounds = self._roomManager:GetBounds()
	local half = 16  -- half of sprite display size (32px/2), keeps the center inside room bounds

	local minX = bounds.Min.X + half
	local maxX = bounds.Max.X - half
	local minY = bounds.Min.Y + half
	local maxY = bounds.Max.Y - half

	local clampedX = math.clamp(snappedX, minX, maxX)
	local clampedY = math.clamp(snappedY, minY, maxY)

	-- When hitting a wall, pin the accumulator to the nearest grid position inside the bound.
	-- Writing back raw clamped pixels causes a snap-overshoot loop: if maxY=524, round(524/16)*16=528,
	-- which exceeds maxY, gets clamped again, and writes 524 (not grid-aligned), repeating forever.
	-- floor(maxX/GRID)*GRID gives the last grid line safely inside the upper bound.
	if clampedX ~= snappedX then
		self._accumX = if snappedX > maxX
			then math.floor(maxX / GRID_SIZE) * GRID_SIZE
			else math.ceil(minX / GRID_SIZE) * GRID_SIZE
	end
	if clampedY ~= snappedY then
		self._accumY = if snappedY > maxY
			then math.floor(maxY / GRID_SIZE) * GRID_SIZE
			else math.ceil(minY / GRID_SIZE) * GRID_SIZE
	end

	-- Tile collision: check all four corners of the bounding box.
	-- Center-only checking misses corners: the center can sit in a floor tile
	-- while a corner already overlaps a wall tile.
	-- SPRITE_HALF=14 (not 16) leaves a 2px gap so standing flush against a wall
	-- doesn't inadvertently sample the wall tile due to rounding.
	local SPRITE_HALF    = 14
	local walkable =
		self._roomManager:IsWalkable(clampedX - SPRITE_HALF,        clampedY - SPRITE_HALF) and
		self._roomManager:IsWalkable(clampedX + SPRITE_HALF - 0.01, clampedY - SPRITE_HALF) and
		self._roomManager:IsWalkable(clampedX - SPRITE_HALF,        clampedY + SPRITE_HALF - 0.01) and
		self._roomManager:IsWalkable(clampedX + SPRITE_HALF - 0.01, clampedY + SPRITE_HALF - 0.01) and
		isClearOfColliders(self._spriteManager, clampedX, clampedY)

	if not walkable then
		self._accumX = self._snappedX
		self._accumY = self._snappedY
	else
		self._snappedX = clampedX
		self._snappedY = clampedY
		self._entity:SetPosition(clampedX, clampedY)
	end
end

function PlayerController:SetSpriteManager(spriteManager)
	self._spriteManager = spriteManager
end

-- Returns a sprite-collider-free position near (x, y), or (x, y) unchanged.
-- Used after exiting FP mode: the FP capsule (radius 14) and 2-D box (half 14) match,
-- but float drift or geometry edge cases can still leave the 2-D player flush against
-- a collider. Expanding ring search nudges the player out by GRID_SIZE steps along
-- each cardinal axis. Tile walkability is intentionally not re-checked here — the
-- FP position was already validated against tiles, and pushing at most MAX_PUSH
-- pixels stays well inside the room bounds the FP controller respected.
function PlayerController:FindSafePosition(x: number, y: number): (number, number)
	local sm = self._spriteManager
	if isClearOfColliders(sm, x, y) then
		return x, y
	end
	local MAX_PUSH = 32
	for d = GRID_SIZE, MAX_PUSH, GRID_SIZE do
		if isClearOfColliders(sm, x + d, y) then return x + d, y end
		if isClearOfColliders(sm, x - d, y) then return x - d, y end
		if isClearOfColliders(sm, x, y + d) then return x, y + d end
		if isClearOfColliders(sm, x, y - d) then return x, y - d end
	end
	return x, y
end

function PlayerController:Teleport(x: number, y: number)
	self._accumX   = x
	self._accumY   = y
	self._snappedX = x
	self._snappedY = y
	self._entity:SetPosition(x, y)
end

function PlayerController:GetFacing(): string
	return self._lastFacing
end

return PlayerController
