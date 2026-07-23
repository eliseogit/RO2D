-- SectorFlat: Room01 rebuilt as a sector map — the REGRESSION BASELINE for the
-- sector engine. One flat sector (floorZ 0, ceilZ 16 = the tile renderer's implied
-- one-tile-tall walls) whose outline and pillar holes reproduce Room01's walkable
-- region exactly, so phase-2 renderer output and performance can be A/B'd against
-- the tile engine on identical geometry. Keep in sync with Room01's isObstacle().
--
-- Coordinate mapping from Room01's 1-based inclusive tile ranges (16 px tiles):
-- tiles c0..c1 x r0..r1 -> px rect ((c0-1)*16, (r0-1)*16) to (c1*16, r1*16).
-- The border wall ring occupies the outermost tile row/col, so the floor outline
-- is (16, 16)-(1904, 528).
local SectorDocument = require(script.Parent.Parent.Core.SectorDocument)

local WALL_TEX  = "rbxassetid://92767799073559"   -- TileTypes[2] wall texture
local FLOOR_TEX = "rbxassetid://120460518749172"  -- TileTypes[1] floor texture
local CEIL_TEX  = "rbxassetid://92767799073559"   -- Room01.ceiling texture

-- Axis-aligned hole loop helper: obstacle rects from Room01, already in px.
local function rect(x0, y0, x1, y1)
	return { {x0, y0}, {x1, y0}, {x1, y1}, {x0, y1} }
end

local B = SectorDocument.new("SectorFlat")

B:Sector({
	floorZ = 0, ceilZ = 16,
	floorTex = FLOOR_TEX, ceilTex = CEIL_TEX, wallTex = WALL_TEX,
	points = { {16, 16}, {1904, 16}, {1904, 528}, {16, 528} },
	holes = {
		rect(384, 80, 432, 160),      -- pillars flanking the left corridor (c25-27, r6-10)
		rect(384, 384, 432, 464),     -- (c25-27, r25-29)
		rect(624, 208, 736, 240),     -- horizontal wall, left of the gap (c40-46, r14-15)
		rect(832, 208, 896, 240),     -- horizontal wall, right of the gap (c53-56, r14-15)
		rect(1024, 144, 1072, 240),   -- staggered mid pillars (c65-67, r10-15)
		rect(1024, 304, 1072, 400),   -- (c65-67, r20-25)
		rect(1392, 64, 1408, 288),    -- vertical corridor wall, above the gap (c88, r5-18)
		rect(1392, 320, 1408, 480),   -- below the gap (c88, r21-30)
		rect(1584, 112, 1632, 192),   -- exit pillars (c100-102, r8-12)
		rect(1584, 352, 1632, 432),   -- (c100-102, r23-27)
	},
})

local compiled = B:Compile({
	spawnX     = 480,
	spawnY     = 272,
	spawnAngle = 0,  -- radians; 0 faces +X, matching FPController's convention
	-- Face the east wall and press Z to travel (the "one tile ahead" check).
	exits = {
		{ x = 1900, y = 272, targetMap = "SectorStep", spawnX = 64, spawnY = 160 },
	},
	interactables = {
		{ x = 480, y = 24, dialogue = { "The old Room01, for those who know :)", "Please speed I need this" } },
	},
})
compiled._document = B  -- the live SectorDocument, for the in-game level
	-- editor — attached to the single returned table (not a second return
	-- value): Roblox's require() enforces exactly one return value.
return compiled
