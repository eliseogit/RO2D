-- RoomManager: runtime authority on room geometry.
-- Stores the tile grid loaded from a room data table and exposes IsWalkable(),
-- which is the single collision primitive used by PlayerController, FPController,
-- and RaycastEngine. Returning false for out-of-bounds positions means callers
-- never need their own bounds checks.
local RoomManager = {}
RoomManager.__index = RoomManager

function RoomManager.new()
	local self = setmetatable({}, RoomManager)
	-- Default bounds match the 960x540 canvas so pre-load queries don't crash.
	self._bounds    = Rect.new(0, 0, 960, 540)
	self._tiles     = nil  -- 2-D array [row][col]; nil until a room is loaded
	self._tileSize  = 16   -- pixel width/height of one tile cell
	self._tileTypes = nil  -- set via SetTileTypes(); enables walkable lookup via TileTypes flag
	return self
end

-- Provides the global TileTypes table. Once set, IsWalkable resolves walkability via
-- tileTypes[tile].walkable rather than the legacy tile == 1 check.
function RoomManager:SetTileTypes(tileTypes)
	self._tileTypes = tileTypes
end

function RoomManager:LoadRoom(roomData)
	self._tiles    = roomData.tiles
	self._tileSize = roomData.tileSize
	-- Total pixel dimensions: tiles are square, so cols*tileSize = pixel width.
	local w = roomData.cols * roomData.tileSize
	local h = roomData.rows * roomData.tileSize
	self._bounds = Rect.new(0, 0, w, h)
end

function RoomManager:GetBounds(): Rect
	return self._bounds
end

-- Returns true if the pixel position (x, y) falls on a walkable tile.
-- Defaults to true when no room is loaded.
function RoomManager:IsWalkable(x: number, y: number): boolean
	if not self._tiles then return true end
	-- floor(x/tileSize) gives a 0-based tile index; +1 converts to Lua's 1-based arrays.
	local col = math.floor(x / self._tileSize) + 1
	local row = math.floor(y / self._tileSize) + 1
	-- The 'and' short-circuit guards out-of-bounds rows: if row > #tiles, _tiles[row]
	-- is nil and we skip the column lookup, so tile becomes nil.
	local tile = self._tiles[row] and self._tiles[row][col]
	if tile == nil then return false end  -- out-of-bounds is never walkable
	-- Prefer the TileTypes walkable flag when available so custom tile types beyond {1,2}
	-- behave correctly. Falls back to the legacy tile == 1 check if SetTileTypes was not called.
	if self._tileTypes then
		local def = self._tileTypes[tile]
		return def ~= nil and def.walkable == true
	end
	return tile == 1
end

return RoomManager
