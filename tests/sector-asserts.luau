-- Assertions appended to the assembled smoke script. Upvalues available:
-- SectorMapBuilder, SectorMap, SectorRaycaster, FlatData, StepData, GauntletData.
local failed = false
local function check(cond, msg)
	if cond then
		print("PASS  " .. msg)
	else
		print("FAIL  " .. msg)
		failed = true
	end
end

local flat = SectorMap.new(FlatData)
local step = SectorMap.new(StepData)
local g    = SectorMap.new(GauntletData)
for _, m in ipairs({ flat, step, g }) do
	print(string.format("%s: %d sectors, %d linedefs, %d vertices",
		m.name, #m.sectors, #m.lines, #m.vertices))
end

-- SectorFlat: Room01 replica geometry.
check(flat:GetSectorAt(480, 272) == 1, "flat: spawn is in sector 1")
check(flat:GetSectorAt(400, 100) == nil, "flat: pillar interior is void")
check(flat:GetSectorAt(8, 8) == nil, "flat: border region is void")
check(flat:GetSectorAt(760, 224) == 1, "flat: gap in horizontal wall is walkable")
check(flat:GetSectorAt(700, 224) == nil, "flat: horizontal wall is solid")
local ff, fc = flat:GetHeightsAt(480, 272)
check(ff == 0 and fc == 16, "flat: heights are 0/16")
check(#flat.lines == 44, "flat: 44 linedefs (outline 4 + 10 holes x 4)")
local flatPortals = 0
for _, L in ipairs(flat.lines) do
	if L.twoSided then flatPortals += 1 end
end
check(flatPortals == 0, "flat: no portals (single sector)")

-- SectorStep: three rooms, two welded portals.
check(step:GetSectorAt(160, 160) == 1, "step: A lookup")
check(step:GetSectorAt(400, 160) == 2, "step: B lookup")
check(step:GetSectorAt(700, 160) == 3, "step: C lookup")
local sf, sc = step:GetHeightsAt(400, 160)
check(sf == 8 and sc == 40, "step: B heights 8/40")
local stepPortals = 0
for _, L in ipairs(step.lines) do
	if L.twoSided then stepPortals += 1 end
end
check(stepPortals == 2, "step: exactly 2 portals")

-- SectorGauntlet: every feature case.
check(g:GetSectorAt(96, 96) == 1, "gauntlet: spawn in hall")
check(g:GetSectorAt(160, 128) == nil, "gauntlet: pillar island is void")
check(g:GetSectorAt(40, 260) == 1, "gauntlet: inside the 45-degree corner")
check(g:GetSectorAt(40, 280) == nil, "gauntlet: outside the diagonal cut")
check(g:GetSectorAt(300, 200) == nil, "gauntlet: concave notch is void")
check(g:GetSectorAt(400, 96) == 3, "gauntlet: second stair tread")
check(g:GetSectorAt(500, 60) == 6, "gauntlet: platform")
local pf, pc = g:GetHeightsAt(576, 208)
check(pf == 8 and pc == 72, "gauntlet: pit heights 8/72")
check(g:GetSectorAt(576, 320) == 8, "gauntlet: low corridor")
check(g:GetSectorAt(656, 320) == 9, "gauntlet: alcove")
check(g:GetSectorAt(592, 16) == 10, "gauntlet: high ledge")
local gPortals = 0
for _, L in ipairs(g.lines) do
	if L.twoSided then gPortals += 1 end
end
check(gPortals == 12, "gauntlet: 12 portals (hall+3 stairs+platform+4 pit+corridor+alcove+ledge)")
local near = g:GetLinesNear(140, 110, 180, 150)
check(#near >= 4, "gauntlet: GetLinesNear finds the pillar's linedefs")

-- Overlapping identical sectors must fail at compile (same-side edge claim).
local bad = SectorMapBuilder.new("Bad")
bad:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
bad:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
local okBad = pcall(function() return bad:Compile() end)
check(not okBad, "builder: overlapping sectors error at compile")

-- Partial edge overlap without a split: loads, but must warn about the T-junction.
local tj = SectorMapBuilder.new("TJunction")
tj:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
tj:Sector({ floorZ = 8, ceilZ = 16, points = { {64,16}, {128,16}, {128,48}, {64,48} } })
local okTj = pcall(function() return SectorMap.new(tj:Compile()) end)
check(okTj, "T-junction map loads (expect [warn] T-junction lines above)")

-- ============================================================
-- SectorRaycaster (phase 2a): single centered ray per cast (numCols = 1 aims
-- straight down the view axis, so perpendicular distance = euclidean).
-- ============================================================
local function castOne(map, px, py, angle, maxDist)
	local rc = SectorRaycaster.new(map, 1, math.rad(1))
	return rc:Cast(px, py, angle, maxDist)[1]
end

-- Flat: facing +Y from spawn, the bottom border wall is 256 px = 16 tiles away.
local r1 = castOne(flat, 480, 272, math.pi / 2, 20)
check(math.abs(r1.distance - 16) < 0.01, "ray: flat bottom border at 16 tiles")
check(r1.texId ~= nil, "ray: hit carries the sidedef texture id")
check(r1.side == 1, "ray: horizontal wall face is side 1")
check(math.abs(r1.wx - 30) < 0.01 and math.abs(r1.wy - 33) < 0.01, "ray: hit point in tile units")
-- u = px along the linedef / 16: hit at x=480 on the 16..1904 border is 464 px
-- from one end or 1424 from the other, depending on weld direction.
check(r1.u and (math.abs(r1.u - 29) < 0.01 or math.abs(r1.u - 89) < 0.01),
	"ray: u tiles once per 16 px along the linedef")

-- Flat: +X from spawn threads the wall gaps; nearest solid wall (x=1392) is 57
-- tiles out, beyond maxDist -> fog slice, same contract as the DDA.
local r2 = castOne(flat, 480, 272, 0, 20)
check(r2.distance == 20 and r2.texId == nil, "ray: out-of-range hit falls back to fog")

-- Flat: vertical pillar face (west side of the 384..432 x 80..160 pillar).
local r3 = castOne(flat, 300, 120, 0, 20)
check(math.abs(r3.distance - (384 - 300) / 16) < 0.01, "ray: pillar west face distance")
check(r3.side == 0, "ray: vertical wall face is side 0")

-- Step: +X from spawn crosses BOTH portals and stops at C's east wall (x=800).
local r4 = castOne(step, 160, 160, 0, 100)
check(math.abs(r4.distance - (800 - 160) / 16) < 0.01, "ray: marched through two portals")

-- Gauntlet: the 45-degree diagonal. From spawn toward (48, 272) the hit is at
-- euclidean |(-48, 176)| px (verified against y = x + 224 by hand).
local ddx, ddy = 48 - 96, 272 - 96
local r5 = castOne(g, 96, 96, math.atan2(ddy, ddx), 100)
check(math.abs(r5.distance - math.sqrt(ddx * ddx + ddy * ddy) / 16) < 0.01,
	"ray: 45-degree wall hit at the exact euclidean distance")

-- Gauntlet: pillar island from the west (hole loops are sector boundary too).
local r6 = castOne(g, 100, 128, 0, 100)
check(math.abs(r6.distance - (144 - 100) / 16) < 0.01, "ray: pillar island west face")

-- Void start (noclip outside the map): all fog, no error.
local r7 = castOne(g, -100, -100, 0, 20)
check(r7.distance == 20 and r7.texId == nil, "ray: void start casts to fog")

-- Sector light override plumbs through to the slice (used as tileAmbient).
local lit = SectorMapBuilder.new("Lit")
lit:Sector({ floorZ = 0, ceilZ = 16, light = 0.25, wallTex = "t",
	points = { {0, 0}, {64, 0}, {64, 64}, {0, 64} } })
local litMap = SectorMap.new(lit:Compile({ spawnX = 32, spawnY = 32 }))
local r8 = castOne(litMap, 32, 32, 0, 20)
check(r8.light == 0.25 and r8.texId == "t", "ray: sector light + wallTex reach the slice")

-- ============================================================
-- CastColumns (phase 2b): full portal event lists per column.
-- ============================================================
-- Step map, +X from spawn: portal into B at 8 tiles, portal into C at 24,
-- solid east wall of C at 40.
local rcs = SectorRaycaster.new(step, 1, math.rad(1))
local ev = rcs:CastColumns(160, 160, 0, 100)
check(ev.count[1] == 3, "events: step +X yields 3 events")
check(ev.from[1] == 1 and ev.from[2] == 2 and ev.from[3] == 3, "events: from-sector chain 1,2,3")
check(ev.to[1] == 2 and ev.to[2] == 3 and ev.to[3] == 0, "events: portal, portal, solid")
check(math.abs(ev.d[1] - 8) < 0.01 and math.abs(ev.d[2] - 24) < 0.01
	and math.abs(ev.d[3] - 40) < 0.01, "events: crossing distances 8, 24, 40")
check(ev.final[1] == 0, "events: column closed by a solid wall")
check(math.abs(ev.u[1] - 8) < 0.01, "events: portal u = 128 px from either endpoint / 16")

-- Range-capped ray: only the first portal is within 12 tiles; the column stays
-- open in sector 2 (renderer extends its flats to the fog limit).
local ev2 = rcs:CastColumns(160, 160, 0, 12)
check(ev2.count[1] == 1 and ev2.to[1] == 2, "events: range cap records only the first portal")
check(ev2.final[1] == 2, "events: range-capped column stays open in sector 2")

-- Gauntlet stair run, +X from spawn at y=96: hall -> 4 stair treads ->
-- platform (5 portals), solid at the platform's east wall x=672 (36 tiles).
local rcg = SectorRaycaster.new(g, 1, math.rad(1))
local ev3 = rcg:CastColumns(96, 96, 0, 100)
check(ev3.count[1] == 6 and ev3.to[6] == 0, "events: stair run = 5 portals + solid")
check(ev3.from[6] == 6 and math.abs(ev3.d[6] - 36) < 0.01, "events: solid from platform at 36 tiles")

-- Void start: no events, closed final.
local ev4 = rcg:CastColumns(-100, -100, 0, 20)
check(ev4.count[1] == 0 and ev4.final[1] == 0, "events: void start yields an empty closed column")

if failed then
	error("SECTOR SMOKE TESTS FAILED")
end
print("ALL SECTOR SMOKE TESTS PASSED")
