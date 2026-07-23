-- SectorGauntlet: the feature-coverage map — every geometry case the sector
-- engine must handle, packed into ~700x350 px:
--   * concave (L-shaped) hall with a 45-degree diagonal wall and a pillar island
--   * a 4-step staircase (+6 px per step: auto-step territory)
--   * a raised platform with an inner PIT sector (floor 16 below: jump-only exit)
--   * a high ledge (floor 16 above the platform: jump-only entry)
--   * a low corridor (16 px headroom: passable but visibly tight) with a
--     6-px-headroom alcove (blocked once collision lands)
--   * portals whose splits demonstrate the exact-endpoint weld rule (the hall's
--     right edge and the platform's left/top/bottom edges are split so shared
--     spans have identical endpoints on both sides)
-- Inner-sector idiom: the pit is a HOLE loop in the platform plus a sector with
-- the same four points — the welder pairs them into two-sided linedefs.
local SectorDocument = require(script.Parent.Parent.Core.SectorDocument)

local WALL_TEX  = "rbxassetid://92767799073559"
local FLOOR_TEX = "rbxassetid://120460518749172"
local CEIL_TEX  = "rbxassetid://92767799073559"

local B = SectorDocument.new("SectorGauntlet")

local function sector(floorZ, ceilZ, points, holes)
	return B:Sector({
		floorZ = floorZ, ceilZ = ceilZ,
		floorTex = FLOOR_TEX, ceilTex = CEIL_TEX, wallTex = WALL_TEX,
		points = points, holes = holes,
	})
end

-- 1. Hall: L-shape (concave corner at (256,160)), diagonal wall at the bottom-left
-- corner, pillar island. Right edge split at y=64/128 so the staircase welds.
sector(0, 48, {
	{32, 32}, {352, 32},
	{352, 64}, {352, 128},   -- weld span for step 1
	{352, 160},
	{256, 160}, {256, 288},  -- concave notch
	{64, 288}, {32, 256},    -- 45-degree diagonal
}, {
	{ {144, 112}, {176, 112}, {176, 144}, {144, 144} },  -- pillar
})

-- 2-5. Staircase: four 32-px-deep treads rising 6 px each (0 -> 6 -> 12 -> 18 ->
-- 24). Tall shared ceiling; the hall's lower ceiling (48) puts an upper step at
-- the first portal, visible from the stair side.
sector(6,  72, { {352, 64}, {384, 64}, {384, 128}, {352, 128} })
sector(12, 72, { {384, 64}, {416, 64}, {416, 128}, {384, 128} })
sector(18, 72, { {416, 64}, {448, 64}, {448, 128}, {416, 128} })
sector(24, 72, { {448, 64}, {480, 64}, {480, 128}, {448, 128} })

-- 6. Platform: floor level 24 (top of the stairs). Left edge split for the stair
-- weld, top edge for the ledge, bottom edge for the corridor; pit as a hole.
sector(24, 72, {
	{480, 32}, {544, 32}, {640, 32}, {672, 32},   -- top: ledge weld span
	{672, 288},
	{640, 288}, {512, 288},                        -- bottom: corridor weld span
	{480, 288}, {480, 128}, {480, 64},             -- left: stair weld span
}, {
	{ {544, 176}, {608, 176}, {608, 240}, {544, 240} },  -- pit opening
})

-- 7. Pit: same loop as the platform's hole; floor 16 below the platform, so
-- getting out requires a jump. light = 0.55: the sector-light showcase — the
-- pit reads darker than its surroundings in BOTH views.
B:Sector({
	floorZ = 8, ceilZ = 72, light = 0.55,
	floorTex = FLOOR_TEX, ceilTex = CEIL_TEX, wallTex = WALL_TEX,
	points = { {544, 176}, {608, 176}, {608, 240}, {544, 240} },
})

-- 8. Low corridor south of the platform: 16 px of headroom (floor 24, ceil 40),
-- passable but visibly tight. East edge split at y=304/336 for the alcove.
sector(24, 40, {
	{512, 288}, {640, 288},
	{640, 304}, {640, 336},  -- weld span for the alcove
	{640, 352}, {512, 352},
})

-- 9. Alcove: 6 px of headroom — a portal the renderer draws but collision must
-- reject (ceiling gap smaller than any reasonable player height).
sector(24, 30, { {640, 304}, {672, 304}, {672, 336}, {640, 336} })

-- 10. High ledge north of the platform: floor 16 above it — jump-only entry.
sector(40, 72, { {544, 0}, {640, 0}, {640, 32}, {544, 32} })

local compiled = B:Compile({
	spawnX     = 96,
	spawnY     = 96,
	spawnAngle = 0,
	-- Sprite z/occlusion showcase: hall floor (0), platform (24), and INSIDE the
	-- pit (8) — the pit one must be progressively hidden by the near pit edge as
	-- the viewer backs away (event-window occlusion, not just wall depth).
	objects = {
		{ type = "test_object", x = 200, y = 220 },
		{ type = "test_object", x = 520, y = 64 },
		{ type = "test_object", x = 576, y = 208 },
	},
	-- Static light emitters (torches): world px positions, radius in TILES,
	-- intensity [0,1]. PointLights in 3-D, radial pools in the 2-D overlay.
	emitters = {
		{ x = 120, y = 64,  radius = 6, intensity = 0.9 },
		{ x = 576, y = 48,  radius = 6, intensity = 0.9 },
	},
	exits = {
		{ x = 34, y = 96, targetMap = "SectorStep", spawnX = 760, spawnY = 160 },
	},
})
compiled._document = B  -- the live SectorDocument, for the in-game level
	-- editor — attached to the single returned table (not a second return
	-- value): Roblox's require() enforces exactly one return value.
return compiled
