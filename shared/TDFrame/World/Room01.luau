-- Room01 the starting room. 120 cols × 34 rows = 1920×544 px total.
-- The room is wider than the 960px canvas so the camera must scroll horizontally.
-- Interior geometry is defined procedurally via isObstacle() to keep tile data compact.
local COLS     = 120
local ROWS     = 34
local TILE_SIZE = 16

-- Returns true for hand-authored interior wall regions.
-- Coordinates are 1-based tile indices (not pixels).
local function isObstacle(r, c)
	-- Pillars flanking the left corridor
	if c >= 25 and c <= 27 and r >= 6  and r <= 10 then return true end
	if c >= 25 and c <= 27 and r >= 25 and r <= 29 then return true end
	-- Horizontal wall with a 6-tile gap in the centre
	if c >= 40 and c <= 56 and (r == 14 or r == 15) and not (c >= 47 and c <= 52) then return true end
	-- Staggered pillars in the mid section
	if c >= 65 and c <= 67 and r >= 10 and r <= 15 then return true end
	if c >= 65 and c <= 67 and r >= 20 and r <= 25 then return true end
	-- Vertical wall creating a narrow corridor (gap at rows 19-20)
	if c == 88 and r >= 5  and r <= 18 then return true end
	if c == 88 and r >= 21 and r <= 30 then return true end
	-- Scattered pillars near the exit
	if c >= 100 and c <= 102 and r >= 8  and r <= 12 then return true end
	if c >= 100 and c <= 102 and r >= 23 and r <= 27 then return true end
	return false
end

-- Builds the full 2-D tile grid. Priority: border > obstacle > floor.
-- Tile values: 1 = floor (walkable), 2 = wall (blocks movement and casts in raycasting).
local function buildTiles()
	local tiles = {}
	for r = 1, ROWS do
		tiles[r] = {}
		for c = 1, COLS do
			if r == 1 or r == ROWS or c == 1 or c == COLS then
				tiles[r][c] = 2  -- border wall (outermost row/col forms the room envelope)
			elseif isObstacle(r, c) then
				tiles[r][c] = 2  -- interior obstacle
			else
				tiles[r][c] = 1  -- floor
			end
		end
	end
	return tiles
end

return {
	name     = "Room01",
	cols     = COLS,
	rows     = ROWS,
	tileSize = TILE_SIZE,
	spawnX   = 480,
	spawnY   = 272,
	tiles    = buildTiles(),
	displayScale = 1,
	defaultZoom  = 2,
	textureSet   = "default",
	ceiling = {
		textures    = { face = "rbxassetid://92767799073559" },
		textureSize = Vector2.new(64, 64),
	},
	tileMeta = {},
	interactables = {
		{ x = 480, y = 8,   dialogue = { "...", "..." } },
		{ x = 8,   y = 272, dialogue = { "TEST1", "TEST2", "\"TEST3\"" } },
	},
	exits = {
		{ x = 1902, y = 272, targetRoom = script.Parent.Room02, spawnX = 32, spawnY = 272 },
	},
	objects = {
		{ type = "test_object", x = 480, y = 208 },
	},
	-- Static light emitters (torches / lamps). Fixed world positions in PIXELS (like spawnX/objects).
	-- radius is in tile units, intensity in [0,1]. mode defaults to "radial"; add mode="cone" with a
	-- fixed `facing` (radians) + coneAngle/coneEdge for a directional sconce. Baked into a per-tile
	-- lightmap at room load (Lighting.bakeEmitters) and added on top of ambient + player light.
	emitters = {
		{ x = 400,  y = 200, radius = 6, intensity = 0.9 },
		{ x = 720,  y = 320, radius = 6, intensity = 0.9 },
		{ x = 1100, y = 240, radius = 7, intensity = 1.0 },
		-- Directional sconce: cone pointing down (+Y), ~35° half-angle with a 10° soft edge.
		{ x = 560, y = 100, radius = 8, intensity = 1.0,
		  mode = "cone", facing = math.rad(90), coneAngle = math.rad(35), coneEdge = math.rad(10) },
	},
}