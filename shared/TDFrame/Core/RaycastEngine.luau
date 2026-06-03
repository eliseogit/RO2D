--!native
-- RaycastEngine: DDA (Digital Differential Analysis) raycasting.
-- For each screen column a ray is fired from the player's position at a specific angle.
-- The DDA algorithm steps through the tile grid one boundary crossing at a time,
-- always choosing the axis whose next boundary is closer. This is O(tiles hit) and
-- avoids floating-point drift from repeated sin/cos accumulation.
-- All distances are measured in tile units (1 unit = 16 pixels).
local RaycastEngine = {}
RaycastEngine.__index = RaycastEngine

local TILE_SIZE = 16  -- must match RoomManager.tileSize
local MAX_STEPS = 64  -- max tile crossings per ray; caps reach at ~64 tiles to prevent runaway loops

function RaycastEngine:RebuildRays(numCols, fov)
	local halfFov = fov / 2
	local rayDirs = table.create(numCols)
	for col = 1, numCols do
		local t     = (col - 1) / (numCols - 1)
		local angle = -halfFov + t * fov
		rayDirs[col] = { dx = math.cos(angle), dy = math.sin(angle) }
	end
	self._rayDirs = rayDirs
	self._numCols = numCols
	self._fov     = fov
end

function RaycastEngine.new(roomManager, numCols, fov)
	local self = setmetatable({ _room = roomManager }, RaycastEngine)
	self:RebuildRays(numCols, fov)
	return self
end

local function castRay(room, px, py, rdx, rdy, maxDist)
	-- 0-based tile coordinates of the player's current cell.
	local tileX = math.floor(px / TILE_SIZE)
	local tileY = math.floor(py / TILE_SIZE)
	-- Which direction to step in each axis depending on ray sign.
	local stepX = if rdx >= 0 then 1 else -1
	local stepY = if rdy >= 0 then 1 else -1

	-- ddx: ray length (in tile units) needed to cross one tile in the X direction.
	-- Derived from: if the ray direction X-component is rdx, the X-span of one tile
	-- takes |1/rdx| units of ray length. Near-zero rdx -> enormous ddx (ray nearly vertical).
	local ddx = if math.abs(rdx) < 1e-9 then 1e30 else math.abs(1 / rdx)
	local ddy = if math.abs(rdy) < 1e-9 then 1e30 else math.abs(1 / rdy)

	-- fracX: how far along the current tile the player sits in X [0, 1).
	-- Used to find the distance to the very first grid line the ray will cross.
	local fracX = (px / TILE_SIZE) - tileX
	local fracY = (py / TILE_SIZE) - tileY
	-- sdx: ray length to the next X boundary.
	-- Moving right: (1 - fracX) fraction of a tile remains before the next X line.
	-- Moving left:  fracX fraction remains before the previous X line.
	local sdx = if rdx >= 0 then (1 - fracX) * ddx else fracX * ddx
	local sdy = if rdy >= 0 then (1 - fracY) * ddy else fracY * ddy

	-- side=0: last crossing was an X boundary (vertical wall face hit).
	-- side=1: last crossing was a Y boundary (horizontal wall face hit).
	local side = 0
	for _ = 1, MAX_STEPS do
		-- Step toward whichever axis boundary is closer.
		if sdx < sdy then
			sdx += ddx   -- advance accumulated X distance by one tile span
			tileX += stepX
			side = 0
		else
			sdy += ddy
			tileY += stepY
			side = 1
		end
		if not room:IsWalkable(tileX * TILE_SIZE + 0.5, tileY * TILE_SIZE + 0.5) then
			-- Perpendicular (not Euclidean) distance to the wall.
			-- sdx is currently PAST the boundary by one step; sdx-ddx backs up to the hit point.
			-- Using perpendicular distance prevents fisheye: rays at the screen edges would
			-- return longer Euclidean distances, making walls appear curved.
			-- Clamped above 0.001 to prevent division-by-zero in FPRenderer wall-height calc.
			local perp = math.clamp(
				if side == 0 then sdx - ddx else sdy - ddy,
				0.001, maxDist
			)
			-- wallHit: fractional position along the wall face where the ray crossed.
			-- For side=0 (X boundary): Y position at hit = py/TILE_SIZE + perp*rdy.
			-- For side=1 (Y boundary): X position at hit = px/TILE_SIZE + perp*rdx.
			-- math.floor strips the integer tile index, leaving U in [0, 1).
			local wallHit = if side == 0
				then (py / TILE_SIZE) + perp * rdy
				else (px / TILE_SIZE) + perp * rdx
			local u = wallHit - math.floor(wallHit)
			-- tileX/tileY are 0-based grid coords of the wall cell that was hit.
			-- Callers convert to 1-based Lua array indices with +1 when needed.
			return { distance = perp, side = side, tileX = tileX, tileY = tileY, u = u }
		end
		if math.min(sdx, sdy) > maxDist then break end
	end
	return { distance = maxDist, side = 0, tileX = tileX, tileY = tileY, u = 0 }
end

function RaycastEngine:Cast(px, py, angle, maxDist)
	local cosA    = math.cos(angle)
	local sinA    = math.sin(angle)
	local slices  = table.create(self._numCols)
	local rayDirs = self._rayDirs

	for col = 1, self._numCols do
		local rd  = rayDirs[col]
		-- Rotate relative ray direction by player angle using 2D rotation matrix.
		-- This gives the world-space ray direction without per-column trig calls.
		local rdx = rd.dx * cosA - rd.dy * sinA
		local rdy = rd.dx * sinA + rd.dy * cosA
		slices[col] = castRay(self._room, px, py, rdx, rdy, maxDist)
	end
	return slices
end

return RaycastEngine
