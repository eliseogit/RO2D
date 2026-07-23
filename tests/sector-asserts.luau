-- Assertions appended to the assembled smoke script. Upvalues available:
-- SectorMapBuilder, SectorDocument, SectorMap, SectorRaycaster, FlatData, StepData, GauntletData.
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

-- ============================================================
-- SectorMover (phase 3): movement physics scenarios, simulated at 60 Hz.
-- Defaults under test: radius 14, height 12, stepHeight 8, jump apex ~20 px.
-- ============================================================
local function sim(mover, seconds, velX, velY, jumpFirstFrame)
	local frames = math.floor(seconds * 60 + 0.5)
	for i = 1, frames do
		mover:Move(1 / 60, velX, velY, jumpFirstFrame == true and i == 1)
	end
end

-- Stairs up (step map): +X from spawn auto-steps both 8 px rises and stops
-- against C's east wall (x = 800) at exactly radius distance.
local mv = SectorMover.new(step)
mv:Teleport(160, 160)
sim(mv, 8, 100, 0)
local mx, my = mv:GetPosition()
check(math.abs(mx - 786) < 0.5, "mover: blocked at east wall minus radius")
check(mv:GetSector() == 3 and mv:GetZ() == 16 and mv:IsGrounded(),
	"mover: auto-stepped up to sector 3 floor 16")

-- Stairs down: walking back snaps down each 8 px drop (no airborne micro-falls
-- by the end) and rests on A's floor against the west wall.
sim(mv, 8, -100, 0)
mx = mv:GetPosition()
check(math.abs(mx - 46) < 0.5, "mover: blocked at west wall minus radius")
check(mv:GetSector() == 1 and mv:GetZ() == 0 and mv:IsGrounded(),
	"mover: stepped back down to sector 1 floor 0")

-- Pillar island (gauntlet): head-on block at the west face x=144.
local gm = SectorMover.new(g)
gm:Teleport(100, 128)
sim(gm, 2, 100, 0)
mx = gm:GetPosition()
check(math.abs(mx - 130) < 0.5, "mover: pillar blocks at face minus radius")

-- 45-degree wall slide: pure -X motion has a tangential component along the
-- diagonal, so the mover slides down it into the SW corner pocket instead of
-- sticking. It must never penetrate closer than the radius.
gm:Teleport(80, 240)
sim(gm, 2, -100, 0)
mx, my = gm:GetPosition()
local distDiag = (mx - 32) * 0.70710678 - (my - 256) * 0.70710678
check(math.abs(mx - 46) < 0.5, "mover: slid along the diagonal into the west wall")
check(distDiag >= 13.9, "mover: never penetrates the diagonal (dist >= radius)")
check(gm:GetSector() == 1, "mover: still inside the hall after the slide")

-- Headroom: the alcove portal (6 px opening < 12 px player height) blocks even
-- though it is a two-sided linedef.
gm:Teleport(576, 320)
sim(gm, 3, 100, 0)
mx = gm:GetPosition()
check(math.abs(mx - 626) < 0.5 and gm:GetSector() == 8,
	"mover: 6 px alcove headroom blocks in the corridor")

-- Pit: walking over the edge falls in (16 px drop > stepHeight); the far pit
-- wall then blocks climbing out on foot.
gm:Teleport(576, 150)
sim(gm, 2, 0, 100)
mx, my = gm:GetPosition()
check(gm:GetSector() == 7 and gm:GetZ() == 8 and gm:IsGrounded(),
	"mover: fell into the pit (floor 8)")
check(math.abs(my - 226) < 0.5, "mover: 16 px pit wall blocks walking out")

-- Jump escape: a jump raises the feet enough that the same wall's step check
-- passes mid-air; the mover lands on the platform. (0.5 s: long enough to land,
-- short enough not to keep walking off into the corridor.)
sim(gm, 0.5, 0, 100, true)
check(gm:GetSector() == 6 and gm:GetZ() == 24 and gm:IsGrounded(),
	"mover: jumped out of the pit onto the platform")

-- Ceiling clamp: jumping in the low corridor (ceil 40, height 12) caps the feet
-- at 28 instead of the open-air apex (~44).
gm:Teleport(576, 320)
local maxZ = 0
gm:Move(1 / 60, 0, 0, true)
for _ = 1, 120 do
	gm:Move(1 / 60, 0, 0, false)
	if gm:GetZ() > maxZ then maxZ = gm:GetZ() end
end
check(maxZ <= 28.001, "mover: corridor ceiling clamps the jump at ceil - height")
check(gm:GetZ() == 24 and gm:IsGrounded(), "mover: landed back on the corridor floor")

-- Jump-only ledge: 16 px above the platform, unreachable on foot, reachable
-- with a running jump.
gm:Teleport(592, 60)
sim(gm, 1, 0, -100)
check(gm:GetSector() == 6, "mover: ledge is not reachable on foot")
gm:Teleport(592, 60)
sim(gm, 1.5, 0, -100, true)
check(gm:GetSector() == 10 and gm:GetZ() == 40 and gm:IsGrounded(),
	"mover: running jump lands on the ledge (floor 40)")

-- Fly-to-walk handoff: teleporting in mid-air falls to the ground beneath.
gm:Teleport(560, 60, 60)
check(not gm:IsGrounded(), "mover: airborne teleport starts falling")
sim(gm, 1, 0, 0)
check(gm:GetZ() == 24 and gm:IsGrounded(), "mover: landed on the platform after the drop")

-- Sprite collider AABB: blocks at box half-extent + radius, and clears.
local cm = SectorMover.new(step)
cm:Teleport(100, 160)
cm:SetColliders({ { x = 160, y = 160, hw = 5, hh = 5, ox = 0, oy = 0 } })
sim(cm, 2, 100, 0)
mx = cm:GetPosition()
check(math.abs(mx - 141) < 0.5, "mover: sprite collider blocks at hw + radius")
cm:SetColliders(nil)
sim(cm, 1, 100, 0)
mx = cm:GetPosition()
check(mx > 200, "mover: clearing colliders unblocks movement")

-- ============================================================
-- SectorGeometry (native-3D pipeline): triangulation area invariants.
-- The sum of triangle areas must equal the sector's polygon area (outer minus
-- holes) — a wrong bridge or bad ear shows up as a mismatch here.
-- ============================================================
local function triAreaSum(tris)
	local sum = 0
	for _, t in ipairs(tris) do
		sum += math.abs((t[3] - t[1]) * (t[6] - t[2]) - (t[4] - t[2]) * (t[5] - t[1])) / 2
	end
	return sum
end

local geoFlat = SectorGeometry.Build(flat)
-- Outer 1888 x 512 minus the ten pillar holes (36352 total).
check(math.abs(triAreaSum(geoFlat.sectors[1].tris) - 930304) < 1, "geometry: flat floor area (rect minus 10 holes)")
check(#geoFlat.walls == 44, "geometry: flat emits 44 one-sided wall quads")

local geoStep = SectorGeometry.Build(step)
for si = 1, 3 do
	check(math.abs(triAreaSum(geoStep.sectors[si].tris) - 65536) < 1,
		"geometry: step sector " .. si .. " area 256x256")
end
-- 10 lines: 8 one-sided + portal A|B (floors 0/8 -> lower) + portal B|C
-- (floors 8/16 -> lower AND ceils 40/56 -> upper) = 8 + 1 + 2 = 11 quads.
check(#geoStep.walls == 11, "geometry: step emits 11 wall quads (incl. lower+upper steps)")

local geoG = SectorGeometry.Build(g)
local expectedAreas = {
	[1] = 68096,  -- hall: 320x256 minus notch (12288), diagonal corner (512), pillar (1024)
	[6] = 45056,  -- platform: 192x256 minus the pit opening (4096)
	[7] = 4096,   -- pit
	[10] = 3072,  -- ledge 96x32
}
for si, area in pairs(expectedAreas) do
	check(math.abs(triAreaSum(geoG.sectors[si].tris) - area) < 1,
		"geometry: gauntlet sector " .. si .. " area")
end
check(#geoG.sectors[7].tris == 2, "geometry: pit rectangle is exactly 2 triangles")
-- 37 one-sided + 9 lower steps (hall+3 stairs, 4 pit sides, ledge) + 3 upper
-- steps (hall|stair1, platform|corridor, corridor|alcove) = 49 quads.
check(#geoG.walls == 49, "geometry: gauntlet emits 49 wall quads")

-- ============================================================
-- SectorMeshBuilder.BuildPlan (native-3D compiler): winding, counts, UVs.
-- ============================================================
-- Every triangle must be wound consistently with the module's exported
-- convention (FLIP_WINDING=true: cross(b-a, c-a) points AGAINST the stated
-- normal, matching Roblox's observed front-face rule — Studio 2026-07-17,
-- where the opposite winding culled the entire world from inside). A mixed
-- bag means real corruption; zero cross products mean degenerate triangles.
local function checkPlanWinding(plan, label)
	local wantNegative = SectorMeshBuilder.FLIP_WINDING
	local total, bad = 0, 0
	for _, grp in ipairs(plan.groups) do
		for ti, tri in ipairs(grp.tris) do
			total += 1
			local a, b, c = grp.verts[tri[1]], grp.verts[tri[2]], grp.verts[tri[3]]
			local abx, aby, abz = b[1] - a[1], b[2] - a[2], b[3] - a[3]
			local acx, acy, acz = c[1] - a[1], c[2] - a[2], c[3] - a[3]
			local n = grp.norms[ti]
			local dot = (aby * acz - abz * acy) * n[1]
				+ (abz * acx - abx * acz) * n[2]
				+ (abx * acy - aby * acx) * n[3]
			if dot == 0 or ((dot < 0) ~= wantNegative) then bad += 1 end
		end
	end
	check(total > 0 and bad == 0, label .. " (" .. bad .. "/" .. total .. " bad)")
	return total
end

local planStep = SectorMeshBuilder.BuildPlan(step)
check(#planStep.groups == 2, "meshplan: step groups one-per-unique-texture")
local totalStep = checkPlanWinding(planStep, "meshplan: step winding matches normals")
-- 6 floor + 6 ceiling tris, 8 one-sided walls x2, 3 two-sided step quads x4.
check(totalStep == 40, "meshplan: step triangle count 40")

-- Up-facing (floor) triangles must carry planar map-coordinate UVs: one repeat
-- per 16 px tile means u = studsX / 4, v = studsZ / 4 at SCALE 0.25.
local uvBad = 0
for _, grp in ipairs(planStep.groups) do
	for ti, tri in ipairs(grp.tris) do
		if grp.norms[ti][2] > 0.5 then
			local uv = grp.uvs[ti]
			for k = 1, 3 do
				local v = grp.verts[tri[k]]
				if math.abs(uv[k * 2 - 1] - v[1] / 4) > 1e-6
					or math.abs(uv[k * 2] - v[3] / 4) > 1e-6 then
					uvBad += 1
				end
			end
		end
	end
end
check(uvBad == 0, "meshplan: floor UVs are planar map coordinates")

-- Trapezoids export (the top-down rasterizer's direct input): summed areas
-- must equal the known sector areas, same invariant as the triangulation.
local function trapAreaSum(traps)
	local sum = 0
	for _, tz in ipairs(traps) do
		sum += ((tz.xT1 - tz.xT0) + (tz.xB1 - tz.xB0)) * 0.5 * (tz.y1 - tz.y0)
	end
	return sum
end
check(math.abs(trapAreaSum(SectorGeometry.Trapezoids(g, 1)) - 68096) < 1,
	"trapezoids: hall area (concave + diagonal + hole)")
check(math.abs(trapAreaSum(SectorGeometry.Trapezoids(g, 6)) - 45056) < 1,
	"trapezoids: platform area minus the pit opening")
check(math.abs(trapAreaSum(SectorGeometry.Trapezoids(flat, 1)) - 930304) < 1,
	"trapezoids: flat rect minus 10 holes")

local planG = SectorMeshBuilder.BuildPlan(g)
local totalG = checkPlanWinding(planG, "meshplan: gauntlet winding matches normals")
local sumT, oneSided, twoSided = 0, 0, 0
for _, s in pairs(geoG.sectors) do
	sumT += #s.tris
end
for _, w in ipairs(geoG.walls) do
	if w.two then twoSided += 1 else oneSided += 1 end
end
check(twoSided == 12, "meshplan: gauntlet has 12 two-sided step quads")
check(totalG == 2 * sumT + oneSided * 2 + twoSided * 4,
	"meshplan: gauntlet triangle count = flats x2 + walls")

-- Sector light plumbing: the pit (light 0.55) must split its own mesh groups,
-- and its step quads must carry the pit's light on the pit-facing face.
local litGroups = 0
for _, grp in ipairs(planG.groups) do
	if grp.light and math.abs(grp.light - 0.55) < 0.001 then
		litGroups += 1
	end
end
check(litGroups > 0, "meshplan: pit light 0.55 produces its own (texture, light) groups")
local pitWalls = 0
for _, w in ipairs(geoG.walls) do
	if w.two and w.light2 and math.abs(w.light2 - 0.55) < 0.001 then
		pitWalls += 1
	end
end
check(pitWalls == 4, "geometry: all 4 pit step quads carry the pit's light on the back face")

-- ============================================================
-- SectorDocument (editor Phase 1): Compile() must produce output SectorMap.new
-- accepts identically to an equivalent hand-built SectorMapBuilder map, and
-- shared vertices must actually be ONE document id (not two coincident ones)
-- so a live drag moves every sector that references it — the entire reason
-- this module exists.
-- ============================================================

-- Equivalence: a room with a pillar hole, built once via SectorMapBuilder and
-- once via SectorDocument from identical points, must compile to matching
-- counts and agree on every sampled query.
local mb = SectorMapBuilder.new("DocEquivMB")
mb:Sector({
	floorZ = 0, ceilZ = 16, floorTex = "f", ceilTex = "c", wallTex = "w",
	points = { {0,0}, {128,0}, {128,128}, {0,128} },
	holes = { { {48,48}, {80,48}, {80,80}, {48,80} } },
})
local mbMap = SectorMap.new(mb:Compile({ spawnX = 16, spawnY = 16 }))

local doc = SectorDocument.new("DocEquivDoc")
doc:Sector({
	floorZ = 0, ceilZ = 16, floorTex = "f", ceilTex = "c", wallTex = "w",
	points = { {0,0}, {128,0}, {128,128}, {0,128} },
	holes = { { {48,48}, {80,48}, {80,80}, {48,80} } },
})
doc:SetSpawn(16, 16)
local docMap = SectorMap.new(doc:Compile())

check(#docMap.vertices == #mbMap.vertices, "document: vertex count matches an equivalent builder map")
check(#docMap.lines == #mbMap.lines, "document: linedef count matches an equivalent builder map")
check(#docMap.sectors == #mbMap.sectors, "document: sector count matches an equivalent builder map")
check(docMap:GetSectorAt(16, 16) == mbMap:GetSectorAt(16, 16), "document: interior point-in-sector matches")
check(docMap:GetSectorAt(64, 64) == mbMap:GetSectorAt(64, 64), "document: pillar-interior void matches")
local ddf, ddc = docMap:GetHeightsAt(16, 16)
local mbf, mbc = mbMap:GetHeightsAt(16, 16)
check(ddf == mbf and ddc == mbc, "document: heights match an equivalent builder map")

-- Shared vertex identity: two sectors authored with an identical shared
-- boundary must resolve to the SAME document vertex ids.
local doc2 = SectorDocument.new("DocShared")
local sA = doc2:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
local sB = doc2:Sector({ floorZ = 0, ceilZ = 16, points = { {64,0}, {128,0}, {128,64}, {64,64} } })
local secA, secB = doc2:GetSector(sA), doc2:GetSector(sB)
-- A's shared edge is loop[2]->loop[3] = (64,0)->(64,64); B's is loop[1]->loop[4]
-- = (64,0)->(64,64) (same physical edge, same direction since B was authored
-- to also wind CCW-from-outside — SectorMapBuilder auto-orients both, but the
-- document interns purely by coordinate, so matching coordinates weld
-- regardless of authored winding).
check(secA.loop[2] == secB.loop[1] and secA.loop[3] == secB.loop[4],
	"document: sectors sharing a boundary intern the SAME vertex ids")
local sharedRefs = doc2:VertexRefs(secA.loop[2])
check(#sharedRefs == 2, "document: a shared vertex is referenced by both sectors")

-- Dragging that shared vertex must move BOTH sectors' compiled geometry.
local beforeMap = SectorMap.new(doc2:Compile())
check(beforeMap:GetSectorAt(70, 32) == 2, "document: before the drag, that point belongs to sector B")
doc2:MoveVertex(secA.loop[2], 96, 0)
doc2:MoveVertex(secA.loop[3], 96, 64)
local dragMap = SectorMap.new(doc2:Compile())
check(dragMap:GetSectorAt(70, 32) == 1,
	"document: dragging the shared edge grows sector A into former sector-B territory")
check(dragMap:GetSectorAt(120, 32) == 2,
	"document: sector B still holds territory unaffected by the drag")

-- Mutators: SetSectorHeights/SetSectorLight/SetSectorTexture/SetEdgeTexture
-- take effect on the next Compile().
local doc3 = SectorDocument.new("DocMutate")
local s1 = doc3:Sector({
	floorZ = 0, ceilZ = 16, floorTex = "f1", ceilTex = "c1", wallTex = "w1",
	points = { {0,0}, {64,0}, {64,64}, {0,64} },
})
doc3:SetSectorHeights(s1, 4, 20)
doc3:SetSectorLight(s1, 0.5)
doc3:SetSectorTexture(s1, "floor", "f2")
doc3:SetEdgeTexture(s1, 1, "wall", "edgeTex")
local m3 = doc3:Compile()
check(m3.sectors[1].floorZ == 4 and m3.sectors[1].ceilZ == 20, "document: SetSectorHeights takes effect")
check(math.abs(m3.sectors[1].light - 0.5) < 0.001, "document: SetSectorLight takes effect")
check(m3.sectors[1].floorTex == "f2", "document: SetSectorTexture takes effect")
check(m3.sidedefs[1].midTex == "edgeTex", "document: SetEdgeTexture overrides the edge's sidedef")

-- Flat entities (objects/emitters/interactables/exits/decals) round-trip
-- through Compile() with their document id preserved as _docId, so editor
-- picking can re-associate a compiled entry with its document entity after a
-- rebuild. Decals additionally resolve sectorId to the compiled sector index
-- (see the geometry/meshplan decal tests further down for the render path).
local doc4 = SectorDocument.new("DocFlat")
local secId4 = doc4:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
local objId = doc4:AddObject({ type = "test_object", x = 10, y = 10 })
doc4:AddEmitter({ x = 5, y = 5, radius = 4, intensity = 0.8 })
doc4:AddInteractable({ x = 8, y = 8, dialogue = { "hi" } })
doc4:AddExit({ x = 1, y = 1, targetMap = "Other", spawnX = 2, spawnY = 2 })
doc4:AddDecal({ surface = "floor", sectorId = secId4, x = 3, y = 3, width = 8, height = 8, tex = "d" })
local m4 = doc4:Compile()
check(#m4.objects == 1 and m4.objects[1]._docId == objId, "document: objects round-trip with _docId")
check(#m4.emitters == 1 and m4.emitters[1].radius == 4, "document: emitters round-trip")
check(#m4.interactables == 1 and m4.interactables[1].dialogue[1] == "hi", "document: interactables round-trip")
check(#m4.exits == 1 and m4.exits[1].targetMap == "Other", "document: exits round-trip")
check(#m4.decals == 1 and m4.decals[1].tex == "d" and m4.decals[1].sectorIndex == 1,
	"document: decals round-trip with sectorId resolved to the compiled sector index")

-- ============================================================
-- offsetU/offsetV wiring (editor Phase 3): a document-authored per-edge
-- texture offset must survive Compile() into the sidedef, through
-- SectorGeometry into the wall record, and shift the actual UVs
-- SectorMeshBuilder emits for that wall's quad. Winding auto-correction may
-- flip an edge's stored endpoint direction, so the offset wall is found by
-- its offset value, not an assumed x1/y1/x2/y2 orientation.
-- ============================================================
local doc5 = SectorDocument.new("DocOffset")
local s5 = doc5:Sector({
	floorZ = 0, ceilZ = 16, floorTex = "f", ceilTex = "c", wallTex = "w",
	points = { {0,0}, {64,0}, {64,64}, {0,64} },
})
doc5:SetEdgeOffset(s5, 1, 16, 8)  -- edge 1: (0,0)->(64,0), shift U one tile, V half a tile
local m5 = doc5:Compile()
check(m5.sidedefs[1].offsetU == 16 and m5.sidedefs[1].offsetV == 8,
	"document: SetEdgeOffset survives Compile() onto the sidedef")

local map5 = SectorMap.new(m5)
local geo5 = SectorGeometry.Build(map5)
local offsetWall
for _, w in ipairs(geo5.walls) do
	if w.offsetU == 16 then offsetWall = w end
end
check(offsetWall ~= nil and offsetWall.offsetV == 8, "geometry: offsetU/offsetV reach the wall record")

-- Compare against an identical, unoffset map to isolate the shift in the
-- compiled UVs. Both maps author points/winding identically, so their wall
-- arrays land in the same order — the offset wall is still the first two
-- triangles of the "w" group in both.
local doc6 = SectorDocument.new("DocNoOffset")
doc6:Sector({
	floorZ = 0, ceilZ = 16, floorTex = "f", ceilTex = "c", wallTex = "w",
	points = { {0,0}, {64,0}, {64,64}, {0,64} },
})
local plan5 = SectorMeshBuilder.BuildPlan(map5)
local plan6 = SectorMeshBuilder.BuildPlan(SectorMap.new(doc6:Compile()))

local function findWallGroup(plan)
	for _, g in ipairs(plan.groups) do
		if g.tex == "w" then return g end
	end
	return nil
end
local gOff, gBase = findWallGroup(plan5), findWallGroup(plan6)
check(gOff ~= nil and gBase ~= nil, "meshplan: both maps produced a wall texture group")
check(math.abs(gOff.uvs[1][1] - (gBase.uvs[1][1] + 1)) < 0.001
	and math.abs(gOff.uvs[1][2] - (gBase.uvs[1][2] + 0.5)) < 0.001,
	"meshplan: offsetU/offsetV shift the wall quad's UVs by exactly offset/16")

-- ============================================================
-- Decal engine capability (editor Phase 3): SectorGeometry.DecalQuad resolves
-- a compiled decal to exact world-space corners, and SectorMeshBuilder rides
-- decal triangles into the SAME per-(texture,light) group as co-textured
-- geometry rather than spending a live EditableMesh per decal.
-- ============================================================

-- Floor decal, no rotation: a 16x16 quad centered at (32,32) on floorZ 0.
local docD = SectorDocument.new("DocDecal")
local secD = docD:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
docD:AddDecal({ surface = "floor", sectorId = secD, x = 32, y = 32, width = 16, height = 16, tex = "d" })
local mapD = SectorMap.new(docD:Compile())
local qFloor = SectorGeometry.DecalQuad(mapD, mapD.data.decals[1])
check(qFloor ~= nil, "decal geometry: floor decal resolves")
check(math.abs(qFloor.corners[1][1] - 24) < 0.01 and math.abs(qFloor.corners[1][2] - 24) < 0.01
	and qFloor.corners[1][3] == 0, "decal geometry: floor decal corner 1 at (24,24,floorZ=0)")
check(math.abs(qFloor.corners[3][1] - 40) < 0.01 and math.abs(qFloor.corners[3][2] - 40) < 0.01,
	"decal geometry: floor decal corner 3 at (40,40)")
check(qFloor.normal[1] == 0 and qFloor.normal[2] == 1 and qFloor.normal[3] == 0,
	"decal geometry: floor decal normal points world +Y")

-- Floor decal, rotated 90 degrees: corner 1 should land where the UNROTATED
-- corner 2 was, since a 90-degree turn of a square about its center cycles
-- each corner to the next corner's position.
local docR = SectorDocument.new("DocDecalRot")
local secR = docR:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
docR:AddDecal({ surface = "floor", sectorId = secR, x = 32, y = 32, width = 16, height = 16, rotation = 90, tex = "d" })
local mapR = SectorMap.new(docR:Compile())
local qRot = SectorGeometry.DecalQuad(mapR, mapR.data.decals[1])
check(math.abs(qRot.corners[1][1] - 40) < 0.01 and math.abs(qRot.corners[1][2] - 24) < 0.01,
	"decal geometry: a 90-degree rotation cycles corner 1 to corner 2's original position")

-- Wall decal: anchored to edge 1 (0,0)->(64,0) of a one-sector map, u=8
-- v=2 width=16 height=8. Document-level edge resolution reads straight from
-- this document's own vertex/loop data (untouched by the scratch builder's
-- internal winding correction), so x1/y1/x2/y2 land exactly as authored.
local docW = SectorDocument.new("DocDecalWall")
local secW = docW:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
docW:AddDecal({ surface = "wall", sectorId = secW, edgePos = 1, u = 8, v = 2, width = 16, height = 8, tex = "d" })
local mapW = SectorMap.new(docW:Compile())
local wallDecal = mapW.data.decals[1]
check(wallDecal.x1 == 0 and wallDecal.y1 == 0 and wallDecal.x2 == 64 and wallDecal.y2 == 0,
	"decal geometry: wall decal resolves its edge to exact document-authored endpoints")
check(wallDecal.z0 == 0 and wallDecal.z1 == 16, "decal geometry: wall decal inherits its sector's floor/ceil heights")
local qWall = SectorGeometry.DecalQuad(mapW, wallDecal)
check(math.abs(qWall.corners[1][1] - 8) < 0.01 and qWall.corners[1][3] == 2,
	"decal geometry: wall decal corner 1 at (u=8, z=floorZ+v=2)")
check(math.abs(qWall.corners[2][1] - 24) < 0.01 and qWall.corners[3][3] == 10,
	"decal geometry: wall decal spans u=8..24, z=2..10")
check(qWall.normal[1] == 0 and qWall.normal[2] == 0 and qWall.normal[3] == -1,
	"decal geometry: wall decal normal matches the wall-quad convention")

-- Mesh grouping: a floor decal sharing its sector's floor texture must land
-- in the SAME (texture,light) group as the floor triangles, not a new one —
-- the whole point of not spending a live EditableMesh per decal.
local docG = SectorDocument.new("DocDecalGroup")
local secG = docG:Sector({
	floorZ = 0, ceilZ = 16, floorTex = "f", ceilTex = "c",
	points = { {0,0}, {64,0}, {64,64}, {0,64} },
})
local planNoDecal = SectorMeshBuilder.BuildPlan(SectorMap.new(docG:Compile()))
local function findGroup(plan, tex)
	for _, g in ipairs(plan.groups) do
		if g.tex == tex then return g end
	end
	return nil
end
local floorGroupBefore = findGroup(planNoDecal, "f")
local countBefore = #floorGroupBefore.tris
local groupCountBefore = #planNoDecal.groups

docG:AddDecal({ surface = "floor", sectorId = secG, x = 32, y = 32, width = 16, height = 16, tex = "f" })
local planWithDecal = SectorMeshBuilder.BuildPlan(SectorMap.new(docG:Compile()))
check(#planWithDecal.groups == groupCountBefore,
	"meshplan: a same-texture decal adds no new group (rides the existing floor group)")
local floorGroupAfter = findGroup(planWithDecal, "f")
check(#floorGroupAfter.tris == countBefore + 2,
	"meshplan: the decal contributes exactly 2 triangles to the shared group")

-- A decal with its OWN unique texture still gets exactly one (small) group,
-- proving decals aren't silently dropped when they don't share a texture.
docG:AddDecal({ surface = "floor", sectorId = secG, x = 16, y = 16, width = 8, height = 8, tex = "unique_decal_tex" })
local planTwoDecals = SectorMeshBuilder.BuildPlan(SectorMap.new(docG:Compile()))
check(#planTwoDecals.groups == groupCountBefore + 1,
	"meshplan: a decal with a new texture adds exactly one new group")

-- ============================================================
-- SectorEditPicking2D (editor Phase 5): pure hit-testing against a live
-- SectorDocument (no compile needed — sector/vertex/edge picking must work
-- mid-edit). Vertex ids for a fresh document's first :Sector() call are
-- deterministic (sector id first, then vertex ids in point order), so exact
-- ids are asserted directly rather than just "found something".
-- ============================================================
local wx0, wy0 = SectorEditPicking2D.ScreenToWorld(100, 50, 2, 40, 20)
check(wx0 == 120 and wy0 == 60, "picking2d: ScreenToWorld converts canvas px through camera + zoom")
local sx, sy = SectorEditPicking2D.WorldToScreen(100, 50, 2, 120, 60)
check(sx == 40 and sy == 20, "picking2d: WorldToScreen is ScreenToWorld's exact inverse")

local docP = SectorDocument.new("DocPicking")
local secP = docP:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
-- Deterministic ids: secP == 1 (sector allocated first), then vertices 2..5
-- for the 4 points in authored order.
local vId, vDist = SectorEditPicking2D.NearestVertex(docP, 0.5, 0.5, 5)
check(vId == 2 and math.abs(vDist - math.sqrt(0.5)) < 0.001,
	"picking2d: NearestVertex finds the (0,0) corner (document vertex id 2)")
check(SectorEditPicking2D.NearestVertex(docP, 32, 32, 5) == nil,
	"picking2d: NearestVertex finds nothing at the sector's empty center")

local eSector, eHole, ePos, eDist = SectorEditPicking2D.NearestEdge(docP, 32, 0.5, 5)
check(eSector == secP and eHole == nil and ePos == 1 and math.abs(eDist - 0.5) < 0.001,
	"picking2d: NearestEdge finds edge 1 (the top edge) of sector 1, addressable by SetEdgeTexture")

check(SectorEditPicking2D.SectorAt(docP, 32, 32) == secP, "picking2d: SectorAt finds the sector at its center")
check(SectorEditPicking2D.SectorAt(docP, 200, 200) == nil, "picking2d: SectorAt is nil outside every sector")

-- Holes must exclude, not just the outer loop include: a point inside the
-- outer square but inside the hole is void, matching SectorMap's own rule.
local docH = SectorDocument.new("DocPickingHole")
local secH = docH:Sector({
	floorZ = 0, ceilZ = 16,
	points = { {0,0}, {128,0}, {128,128}, {0,128} },
	holes = { { {48,48}, {80,48}, {80,80}, {48,80} } },
})
check(SectorEditPicking2D.SectorAt(docH, 16, 16) == secH, "picking2d: SectorAt finds the sector outside the hole")
check(SectorEditPicking2D.SectorAt(docH, 64, 64) == nil, "picking2d: SectorAt excludes the hole interior")

-- ============================================================
-- SectorPicking3D (editor Phase 6): pure ray-vs-geometry picking against
-- compiled SectorGeometry — floor/ceiling triangles and wall quads, without
-- touching CanQuery on any Roblox instance.
-- ============================================================
local doc3d = SectorDocument.new("Doc3DPicking")
doc3d:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
local map3d = SectorMap.new(doc3d:Compile())

local hitDown = SectorPicking3D.Cast(map3d, 32, 32, 8, 0, 0, -1, 100)
check(hitDown ~= nil and hitDown.kind == "floor" and math.abs(hitDown.z - 0) < 0.01
	and math.abs(hitDown.distance - 8) < 0.01,
	"picking3d: straight-down ray hits the floor at the expected distance")

local hitUp = SectorPicking3D.Cast(map3d, 32, 32, 8, 0, 0, 1, 100)
check(hitUp ~= nil and hitUp.kind == "ceiling" and math.abs(hitUp.z - 16) < 0.01
	and math.abs(hitUp.distance - 8) < 0.01,
	"picking3d: straight-up ray hits the ceiling at the expected distance")

local hitEast = SectorPicking3D.Cast(map3d, 32, 32, 8, 1, 0, 0, 100)
check(hitEast ~= nil and hitEast.kind == "wall" and math.abs(hitEast.x - 64) < 0.01
	and math.abs(hitEast.distance - 32) < 0.01,
	"picking3d: ray toward the east wall hits it at x=64, distance=32")

check(SectorPicking3D.Cast(map3d, 32, 32, 8, 1, 0, 0, 10) == nil,
	"picking3d: a ray shorter than the distance to the wall finds nothing")

local hitNorth = SectorPicking3D.Cast(map3d, 32, 32, 8, 0, 1, 0, 100)
check(hitNorth ~= nil and hitNorth.kind == "wall" and math.abs(hitNorth.y - 64) < 0.01,
	"picking3d: ray toward the south wall hits it at y=64")
check(hitEast.linedefIndex ~= hitNorth.linedefIndex,
	"picking3d: two different walls report two different linedefIndex values")

-- ============================================================
-- Commit-pipeline safety (editor Phase 7): a document mutation that leaves
-- geometry transiently invalid must fail Compile()+SectorMap.new() inside a
-- pcall — exactly the mechanism GameManager.commitDocumentEdit relies on to
-- never blank the world on a bad in-progress edit (a ghost preview never
-- mutates the document at all; only release does, via this same path).
-- ============================================================
local docBad = SectorDocument.new("DocCommitSafety")
local sBad = docBad:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
local secBad = docBad:GetSector(sBad)
-- Collapse an edge to zero length by dragging one vertex onto its neighbor.
docBad:MoveVertex(secBad.loop[1], docBad:GetVertex(secBad.loop[2]))
local okBadCommit = pcall(function() return SectorMap.new(docBad:Compile()) end)
check(not okBadCommit, "document: a degenerate mid-edit state fails Compile()+SectorMap.new() inside a pcall")

if failed then
	error("SECTOR SMOKE TESTS FAILED")
end
print("ALL SECTOR SMOKE TESTS PASSED")
