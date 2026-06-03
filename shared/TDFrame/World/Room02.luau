-- Room02 data module: a simple rectangular room with only border walls, no interior obstacles.
-- Pixel dimensions: 60 × 16 = 960px wide,  34 × 16 = 544px tall.
-- The single exit at x=16 (left border wall) leads back to Room01.
-- spawnX=1836 in Room01 places the returning player at column ~115 of 120 (near the right side),
-- matching the direction they originally walked in from.
local COLS      = 60
local ROWS      = 34
local TILE_SIZE = 16

local function buildTiles()
	local tiles = {}
	for r = 1, ROWS do
		tiles[r] = {}
		for c = 1, COLS do
			if r == 1 or r == ROWS or c == 1 or c == COLS then
				tiles[r][c] = 2
			else
				tiles[r][c] = 1
			end
		end
	end
	return tiles
end

return {
	name     = "Room02",
	cols     = COLS,
	rows     = ROWS,
	tileSize = TILE_SIZE,
	spawnX   = 480,
	spawnY   = 272,
	tiles    = buildTiles(),
	interactables = {
		{ x = 480, y = 8, dialogue = { "Another room.", "Darker this time." } },
	},
	exits = {
		{ x = 16, y = 272, targetRoom = script.Parent.Room01, spawnX = 1836, spawnY = 272 },
	},
}