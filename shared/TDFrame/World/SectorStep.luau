-- SectorStep: the minimal height-transition map — three rooms in a row with two
-- floor steps (0 -> 8 -> 16 px) and one ceiling change (40 -> 56 at the last
-- portal). This is the first map phase 2b should render: each portal exercises a
-- lower step texture, and the last one an upper step as seen looking back from C.
-- Step height 8 px (half a tile) is the intended auto-step size to tune around.
--
-- Authoring note: the shared boundaries are single full-height edges with
-- IDENTICAL endpoints in both polygons — the welder's exact-pair requirement.
local SectorDocument = require(script.Parent.Parent.Core.SectorDocument)

local WALL_TEX  = "rbxassetid://92767799073559"
local FLOOR_TEX = "rbxassetid://120460518749172"
local CEIL_TEX  = "rbxassetid://92767799073559"

local B = SectorDocument.new("SectorStep")

-- A: spawn room, lowest floor.
B:Sector({
	floorZ = 0, ceilZ = 40,
	floorTex = FLOOR_TEX, ceilTex = CEIL_TEX, wallTex = WALL_TEX,
	points = { {32, 32}, {288, 32}, {288, 288}, {32, 288} },
})

-- B: one step up.
B:Sector({
	floorZ = 8, ceilZ = 40,
	floorTex = FLOOR_TEX, ceilTex = CEIL_TEX, wallTex = WALL_TEX,
	points = { {288, 32}, {544, 32}, {544, 288}, {288, 288} },
})

-- C: another step up, taller ceiling (upper step visible looking back at B).
B:Sector({
	floorZ = 16, ceilZ = 56,
	floorTex = FLOOR_TEX, ceilTex = CEIL_TEX, wallTex = WALL_TEX,
	points = { {544, 32}, {800, 32}, {800, 288}, {544, 288} },
})

local compiled = B:Compile({
	spawnX     = 160,
	spawnY     = 160,
	spawnAngle = 0,
	-- One sprite per floor level: their feet must sit on 0 and 8 px floors
	-- respectively in the FP view (implicit sprite z = containing sector floor).
	objects = {
		{ type = "test_object", x = 160, y = 80 },
		{ type = "test_object", x = 400, y = 80 },
	},
	-- One torch in room B (see SectorGauntlet for the emitter field shape).
	emitters = {
		{ x = 400, y = 160, radius = 6, intensity = 0.9 },
	},
	exits = {
		{ x = 34,  y = 160, targetMap = "SectorFlat",     spawnX = 1860, spawnY = 272 },
		-- spawnX was 96 until 2026-08-08: SectorGauntlet's re-authored pillar
		-- grew over that point, so this exit landed the player in the void.
		-- Kept in step with SectorGauntlet's own spawn.
		{ x = 798, y = 160, targetMap = "SectorGauntlet", spawnX = 88,   spawnY = 96 },
	},
})
compiled._document = B  -- the live SectorDocument, for the in-game level
	-- editor — attached to the single returned table (not a second return
	-- value): Roblox's require() enforces exactly one return value.
return compiled
