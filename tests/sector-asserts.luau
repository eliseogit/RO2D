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
-- Heights come from the sector record rather than a literal: the map's authored
-- ceiling moved 16 -> 24 in 681ed66, which says nothing about the engine.
-- Linedef/wall/area counts for all three maps live in the shipped-map
-- structural-invariant block further down, derived from the authored loops.
do
	local si = flat:GetSectorAt(480, 272)
	local ff, fc = flat:GetHeightsAt(480, 272)
	check(ff == flat.sectors[si].floorZ and fc == flat.sectors[si].ceilZ,
		"flat: spawn heights match the sector the spawn resolves to")
end
-- SectorFlat gained a raised octagonal alcove (sector 2) in 681ed66, welded into
-- the host sector's matching hole loop. An inner sector is fully enclosed by its
-- host, so EVERY one of its linedefs must be a portal — if any came back
-- one-sided the welder failed to pair that edge and the alcove would be sealed.
do
	local total, solid = 0, 0
	for _, li in ipairs(flat.sectors[2].lines) do
		total += 1
		if not flat.lines[li].twoSided then solid += 1 end
	end
	check(total > 0 and solid == 0,
		"flat: the inner alcove sector is welded to its host on every edge")
end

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
-- The hall's pillar was re-authored in e7c7d79 from a 32x32 block at
-- (144,112)-(176,144) into a C-shape spanning (96,80)-(192,208), so the probe
-- points below moved with it. The map's own spawn is checked in the
-- shipped-map integrity block; these two test the hall/pillar distinction.
check(g:GetSectorAt(88, 96) == 1, "gauntlet: hall floor west of the pillar")
check(g:GetSectorAt(104, 150) == nil, "gauntlet: pillar island is void")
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

-- Gauntlet: the 45-degree diagonal, cast from open hall floor west of the
-- pillar toward (48, 272) — the ray must reach the diagonal without clipping
-- the pillar on the way, so the origin moved with the pillar in e7c7d79.
local ddx, ddy = 48 - 88, 272 - 96
local r5 = castOne(g, 88, 96, math.atan2(ddy, ddx), 100)
check(math.abs(r5.distance - math.sqrt(ddx * ddx + ddy * ddy) / 16) < 0.01,
	"ray: 45-degree wall hit at the exact euclidean distance")

-- Gauntlet: pillar island from the west (hole loops are sector boundary too).
-- The C-shaped pillar's west face is x=96 at this y.
local r6 = castOne(g, 60, 150, 0, 100)
check(math.abs(r6.distance - (96 - 60) / 16) < 0.01, "ray: pillar island west face")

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

-- Gauntlet stair run, +X at y=100 from hall floor east of the pillar's inner
-- notch: hall -> 4 stair treads -> platform (5 portals), then solid at the
-- platform's east wall x=672. The origin sits east of the re-authored pillar
-- (e7c7d79) so the run still starts in the hall; the expected distance is
-- derived from that wall rather than restated as a literal.
local rcg = SectorRaycaster.new(g, 1, math.rad(1))
local ev3 = rcg:CastColumns(120, 100, 0, 100)
check(ev3.count[1] == 6 and ev3.to[6] == 0, "events: stair run = 5 portals + solid")
check(ev3.from[6] == 6 and math.abs(ev3.d[6] - (672 - 120) / 16) < 0.01,
	"events: solid at the platform's east wall")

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

-- Pillar island (gauntlet): head-on block at the west face, which the e7c7d79
-- re-author moved from x=144 to x=96. Expected stop is derived from that face
-- and the mover's radius rather than restated as a literal.
local gm = SectorMover.new(g)
gm:Teleport(60, 150)
sim(gm, 2, 100, 0)
mx = gm:GetPosition()
check(math.abs(mx - (96 - 14)) < 0.5, "mover: pillar blocks at face minus radius")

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

-- SectorFlat's own floor area and wall-quad count are checked in the
-- shipped-map structural-invariant block, derived from its authored loops —
-- both were hard-coded literals here until 2026-08-08 and went stale when the
-- map gained an octagonal alcove. The fixed-geometry maps below keep their
-- literals: they are authored IN this file, so they cannot drift.
local geoFlat = SectorGeometry.Build(flat)

local geoStep = SectorGeometry.Build(step)
for si = 1, 3 do
	check(math.abs(triAreaSum(geoStep.sectors[si].tris) - 65536) < 1,
		"geometry: step sector " .. si .. " area 256x256")
end
-- 10 lines: 8 one-sided + portal A|B (floors 0/8 -> lower) + portal B|C
-- (floors 8/16 -> lower AND ceils 40/56 -> upper) = 8 + 1 + 2 = 11 quads.
check(#geoStep.walls == 11, "geometry: step emits 11 wall quads (incl. lower+upper steps)")

local geoG = SectorGeometry.Build(g)
-- Sector 1 (the hall) was re-authored in e7c7d79 and its area now comes from
-- the shipped-map structural-invariant block. These three keep their literals:
-- they are the cases that most directly exercise hole bridging and are still
-- the original authored geometry.
local expectedAreas = {
	[6] = 45056,  -- platform: 192x256 minus the pit opening (4096)
	[7] = 4096,   -- pit
	[10] = 3072,  -- ledge 96x32
}
for si, area in pairs(expectedAreas) do
	check(math.abs(triAreaSum(geoG.sectors[si].tris) - area) < 1,
		"geometry: gauntlet sector " .. si .. " area")
end
check(#geoG.sectors[7].tris == 2, "geometry: pit rectangle is exactly 2 triangles")
-- Total wall-quad count is derived per map in the structural-invariant block;
-- what is specific to this map is WHICH portals produce steps, so assert the
-- split instead of the total.
do
	local lower, upper = 0, 0
	for _, L in ipairs(g.lines) do
		if L.twoSided then
			local f = g.sectors[g.sidedefs[L.front].sector]
			local b = g.sectors[g.sidedefs[L.back].sector]
			if f.floorZ ~= b.floorZ then lower += 1 end
			if f.ceilZ ~= b.ceilZ then upper += 1 end
		end
	end
	-- 9 lower steps (hall+3 stairs, 4 pit sides, ledge) + 3 upper steps
	-- (hall|stair1, platform|corridor, corridor|alcove).
	check(lower == 9 and upper == 3, "geometry: gauntlet portals yield 9 lower + 3 upper steps")
end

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
-- The hall and SectorFlat's main sector are covered per-sector by the
-- shipped-map structural-invariant block (trapezoid sum vs shoelace of the
-- authored loops); both carried stale literals here before 2026-08-08. The
-- platform keeps its literal — an inner-PIT sector is the case most likely to
-- expose a bad hole bridge, and its geometry has not been re-authored.
check(math.abs(trapAreaSum(SectorGeometry.Trapezoids(g, 6)) - 45056) < 1,
	"trapezoids: platform area minus the pit opening")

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
-- Tileset (surface painting, stage 0): atlas rect/UV resolution and world<->cell
-- math. Asserted against FIXTURE tilesets declared right here, never against
-- Config/Tilesets.luau — a test bound to live config reports "an artist added a
-- tile" as a failure, which is the exact trap the shipped-map magic numbers
-- fell into (see the shipped-map structural invariants section).
--
-- Wrapped in the `run` form: everything below the SectorAcoustics banner is at
-- the 200-local ceiling, and a function body is a separate compilation unit
-- with a fresh register frame.
-- ============================================================
do
	local run = function()
		-- 8x8 grid of 16px tiles in a 128x128 atlas.
		local SET = {
			name = "Fixture", image = "rbxassetid://1", imageW = 128, imageH = 128,
			tiles = {
				origin = { col = 0, row = 0 },
				second = { col = 1, row = 0 },
				lastly = { col = 7, row = 7 },
			},
		}
		-- Non-default tile size, and a non-square atlas: 4 cols x 2 rows.
		local BIG = {
			name = "Big", image = "rbxassetid://2", imageW = 128, imageH = 64,
			tileW = 32, tileH = 32,
			tiles = { a = { col = 0, row = 0 }, d = { col = 3, row = 1 } },
		}

		check(Tileset.DEFAULT_TILE_PX == 16, "tileset: default tile size matches the engine's TILE_PX")

		local tw, th = Tileset.TileSize(SET)
		check(tw == 16 and th == 16, "tileset: an undeclared tile size defaults to 16")
		local bw, bh = Tileset.TileSize(BIG)
		check(bw == 32 and bh == 32, "tileset: a declared tile size overrides the default")

		local cols, rows = Tileset.Grid(SET)
		check(cols == 8 and rows == 8, "tileset: grid is derived from imageW/tileW, not stored")
		local bc, br = Tileset.Grid(BIG)
		check(bc == 4 and br == 2, "tileset: a non-square atlas derives independent cols/rows")

		-- PixelRect: exact integers, no inset (the blit depends on this).
		local px, py, pw, ph = Tileset.PixelRect(SET, "origin")
		check(px == 0 and py == 0 and pw == 16 and ph == 16, "tileset: PixelRect of the origin tile")
		px, py = Tileset.PixelRect(SET, "lastly")
		check(px == 112 and py == 112, "tileset: PixelRect of the far-corner tile")
		px, py, pw, ph = Tileset.PixelRect(BIG, "d")
		check(px == 96 and py == 32 and pw == 32 and ph == 32, "tileset: PixelRect honours a 32px tile size")
		check(Tileset.PixelRect(SET, "nope") == nil, "tileset: an unknown tile key resolves to nil")
		check(Tileset.PixelRect(SET, nil) == nil, "tileset: a nil tile key resolves to nil")

		-- UVRect: normalized AND inset by half a texel on every side.
		local uv = Tileset.UVRect(SET, "origin")
		local halfTexelU = 0.5 / 128
		check(math.abs(uv[1][1] - halfTexelU) < 1e-9 and math.abs(uv[1][2] - halfTexelU) < 1e-9,
			"tileset: UVRect insets the top-left corner by half a texel")
		check(math.abs(uv[3][1] - (16 - 0.5) / 128) < 1e-9,
			"tileset: UVRect insets the bottom-right corner inward, not outward")
		-- The inset must shrink the rect, never grow it past the tile boundary —
		-- this is the whole atlas-bleed defense.
		local inside = true
		for _, c in ipairs(Tileset.UVRect(SET, "second")) do
			if c[1] <= 16 / 128 or c[1] >= 32 / 128 then inside = false end
			if c[2] <= 0 or c[2] >= 16 / 128 then inside = false end
		end
		check(inside, "tileset: every UV corner lies STRICTLY inside its own atlas tile")
		check(Tileset.UVRect(SET, "nope") == nil, "tileset: UVRect of an unknown key is nil")

		-- Rotation/flip permute the corner list; they must never invent or drop
		-- a corner, so all 8 orientations are a permutation of the same 4 UVs.
		local base = Tileset.UVRect(SET, "second")
		local function sortedKey(corners)
			local parts = {}
			for _, c in ipairs(corners) do
				parts[#parts + 1] = string.format("%.6f,%.6f", c[1], c[2])
			end
			table.sort(parts)
			return table.concat(parts, "|")
		end
		local baseKey = sortedKey(base)
		local permsOk, distinct, seen = true, 0, {}
		for _, rot in ipairs({ 0, 90, 180, 270 }) do
			for _, fx in ipairs({ false, true }) do
				local c = Tileset.UVRect(SET, "second", rot, fx, false)
				if sortedKey(c) ~= baseKey then permsOk = false end
				local order = string.format("%.6f,%.6f;%.6f,%.6f", c[1][1], c[1][2], c[2][1], c[2][2])
				if not seen[order] then seen[order] = true; distinct += 1 end
			end
		end
		check(permsOk, "tileset: all 8 rot/flip orientations are permutations of the same 4 UVs")
		check(distinct == 8, "tileset: all 8 rot/flip orientations are distinct from each other")

		-- Concrete orientation checks, so a permutation bug that merely reshuffles
		-- can't pass the set-equality test above.
		local r0  = Tileset.UVRect(SET, "origin", 0)
		local r90 = Tileset.UVRect(SET, "origin", 90)
		check(r90[1][1] == r0[4][1] and r90[1][2] == r0[4][2],
			"tileset: rotating 90 clockwise puts the tile's bottom-left texel at the quad's top-left")
		local r360 = Tileset.UVRect(SET, "origin", 360)
		check(r360[1][1] == r0[1][1] and r360[3][2] == r0[3][2], "tileset: 360 degrees is identity")
		local r45 = Tileset.UVRect(SET, "origin", 45)
		check(r45[1][1] == r0[1][1] and r45[2][2] == r0[2][2],
			"tileset: a non-quarter-turn rotation floors to 0 rather than shearing")
		local fx = Tileset.UVRect(SET, "origin", 0, true, false)
		check(fx[1][1] == r0[2][1] and fx[2][1] == r0[1][1], "tileset: flipX mirrors the corner list horizontally")
		local fy = Tileset.UVRect(SET, "origin", 0, false, true)
		check(fy[1][2] == r0[4][2] and fy[4][2] == r0[1][2], "tileset: flipY mirrors the corner list vertically")

		-- World <-> cell.
		local cx, cy = Tileset.WorldToCell(SET, 0, 0)
		check(cx == 0 and cy == 0, "tileset: the origin lands in cell (0, 0)")
		cx, cy = Tileset.WorldToCell(SET, 15.9, 16)
		check(cx == 0 and cy == 1, "tileset: WorldToCell is floor, exclusive at the upper edge")
		cx, cy = Tileset.WorldToCell(SET, -1, -17)
		check(cx == -1 and cy == -2, "tileset: negative world coordinates give negative cells, not folded ones")
		cx, cy = Tileset.WorldToCell(BIG, 100, 40)
		check(cx == 3 and cy == 1, "tileset: WorldToCell honours a 32px tile size")

		local x0, y0, x1, y1 = Tileset.CellBounds(SET, 2, 3)
		check(x0 == 32 and y0 == 48 and x1 == 48 and y1 == 64, "tileset: CellBounds returns world px, upper bound exclusive")
		local ccx, ccy = Tileset.CellCenter(SET, 2, 3)
		check(ccx == 40 and ccy == 56, "tileset: CellCenter is the middle of the cell, not a corner")
		-- Round-trip: any point inside a cell must map back to that cell.
		local roundTrip = true
		for tx = -3, 5 do
			for ty = -3, 5 do
				local mx, my = Tileset.CellCenter(SET, tx, ty)
				local bx, by = Tileset.WorldToCell(SET, mx, my)
				if bx ~= tx or by ~= ty then roundTrip = false end
			end
		end
		check(roundTrip, "tileset: CellCenter -> WorldToCell round-trips across negative and positive cells")

		-- TileKeys is sorted (deterministic palette order and test expectations).
		local keys = Tileset.TileKeys(SET)
		check(#keys == 3 and keys[1] == "lastly" and keys[2] == "origin" and keys[3] == "second",
			"tileset: TileKeys is sorted, not pairs() order")

		-- Auto-grid: every atlas cell addressable as r<row>c<col> without
		-- hand-authoring an entry per tile. Shaped after the real Grass_Tiles_1
		-- sheet: 256x160 at 16px = a 16x10 grid, 160 cells.
		local AUTO = { image = "rbxassetid://1", imageW = 256, imageH = 160, autoGrid = true, tiles = {} }
		local ac, ar = Tileset.Grid(AUTO)
		check(ac == 16 and ar == 10, "autogrid: a 256x160 sheet at 16px derives a 16x10 grid")
		check(#Tileset.TileKeys(AUTO) == 160, "autogrid: all 160 cells are addressable")
		local apx, apy, apw, aph = Tileset.PixelRect(AUTO, "r0c0")
		check(apx == 0 and apy == 0 and apw == 16 and aph == 16, "autogrid: r0c0 is the top-left cell")
		apx, apy = Tileset.PixelRect(AUTO, "r9c15")
		check(apx == 240 and apy == 144, "autogrid: r9c15 is the bottom-right cell")
		apx, apy = Tileset.PixelRect(AUTO, "r2c5")
		check(apx == 80 and apy == 32, "autogrid: r<row>c<col> maps row to Y and col to X, not the reverse")
		check(Tileset.PixelRect(AUTO, "r10c0") == nil, "autogrid: a row past the grid does not resolve")
		check(Tileset.PixelRect(AUTO, "r0c16") == nil, "autogrid: a column past the grid does not resolve")
		check(Tileset.PixelRect(AUTO, "nonsense") == nil, "autogrid: a non-matching key does not resolve")
		check(Tileset.PixelRect(SET, "r0c0") == nil,
			"autogrid: a set WITHOUT autoGrid does not accept positional keys")
		-- Reading order, not string order: "r0c2" must precede "r0c10".
		local akeys = Tileset.TileKeys(AUTO)
		local i2, i10
		for i, k in ipairs(akeys) do
			if k == "r0c2" then i2 = i end
			if k == "r0c10" then i10 = i end
		end
		check(i2 and i10 and i2 < i10, "autogrid: keys sort in reading order, not lexically")
		check(akeys[1] == "r0c0" and akeys[160] == "r9c15", "autogrid: first and last keys bookend the sheet")
		-- Named aliases override the auto cell and sort to the front.
		local MIXED = { image = "rbxassetid://1", imageW = 256, imageH = 160, autoGrid = true,
			tiles = { grass_plain = { col = 3, row = 1 } } }
		check(Tileset.TileKeys(MIXED)[1] == "grass_plain",
			"autogrid: hand-named tiles sort ahead of positional ones")
		check(#Tileset.TileKeys(MIXED) == 160,
			"autogrid: an alias for an existing cell does not add a duplicate entry")
		local mx, my = Tileset.PixelRect(MIXED, "grass_plain")
		check(mx == 48 and my == 16, "autogrid: a named alias resolves to its own col/row")
		check(select(1, Tileset.PixelRect(MIXED, "r1c3")) == 48,
			"autogrid: the aliased cell is still reachable by its positional key")
		check(Tileset.Validate(AUTO, "Auto"), "autogrid: an autoGrid set with no named tiles validates")
		check(not Tileset.Validate({ imageW = 32, imageH = 32, tiles = {} }, "Neither"),
			"autogrid: a set with neither named tiles nor autoGrid still fails validation")

		-- Atlas resolution vs WORLD cell size are independent. Roblox exposes no
		-- texture filtering on 3-D surfaces, so the remedy for blurry pixel art
		-- is upscaling the source atlas — which must not move anything already
		-- painted. A 4x re-export is tileW = 64 with cellW still 16.
		local ONE_X  = { image = "x", imageW = 256,  imageH = 160, tileW = 16, tileH = 16,
			autoGrid = true, tiles = {} }
		local FOUR_X = { image = "x", imageW = 1024, imageH = 640, tileW = 64, tileH = 64,
			cellW = 16, cellH = 16, autoGrid = true, tiles = {} }

		local g1c, g1r = Tileset.Grid(ONE_X)
		local g4c, g4r = Tileset.Grid(FOUR_X)
		check(g1c == g4c and g1r == g4r, "upscale: a 4x atlas exposes the same tile grid")
		check(#Tileset.TileKeys(ONE_X) == #Tileset.TileKeys(FOUR_X),
			"upscale: the same cells stay addressable, so painted maps keep resolving")

		-- The world must not move: same cell coords, same world bounds.
		local ax0, ay0, ax1, ay1 = Tileset.CellBounds(ONE_X, 3, 2)
		local bx0, by0, bx1, by1 = Tileset.CellBounds(FOUR_X, 3, 2)
		check(ax0 == bx0 and ay0 == by0 and ax1 == bx1 and ay1 == by1,
			"upscale: cellW keeps world cell bounds identical at 4x atlas resolution")
		check(select(1, Tileset.WorldToCell(ONE_X, 40, 40)) == select(1, Tileset.WorldToCell(FOUR_X, 40, 40)),
			"upscale: a world point still lands in the same cell")

		-- The atlas rect DOES scale — that's the whole point.
		check(select(1, Tileset.PixelRect(FOUR_X, "r2c3")) == 192
			and select(3, Tileset.PixelRect(FOUR_X, "r2c3")) == 64,
			"upscale: the atlas sub-rect scales with tileW, giving 4x the source pixels")
		-- ...and normalized UVs stay put, so the art lands identically.
		local u1 = Tileset.UVRect(ONE_X, "r2c3")
		local u4 = Tileset.UVRect(FOUR_X, "r2c3")
		local uvClose = true
		for i = 1, 4 do
			-- Half-texel inset shrinks proportionally at 4x, so compare loosely.
			if math.abs(u1[i][1] - u4[i][1]) > 0.003 then uvClose = false end
			if math.abs(u1[i][2] - u4[i][2]) > 0.003 then uvClose = false end
		end
		check(uvClose, "upscale: normalized UVs are equivalent, so the art lands in the same place")
		check(select(1, Tileset.CellSize(ONE_X)) == 16 and select(1, Tileset.TileSize(FOUR_X)) == 64,
			"upscale: CellSize and TileSize are genuinely independent")
		check(select(1, Tileset.CellSize(ONE_X)) == select(1, Tileset.TileSize(ONE_X)),
			"upscale: CellSize defaults to TileSize, so a 1:1 atlas is unchanged")

		-- Placeholder colour: deterministic (same tile, same colour, in the
		-- palette AND the overlay AND the raster) and well-spread (blocking out
		-- a level is pointless if every stand-in tile is the same swatch).
		local h1, s1, v1 = Tileset.PlaceholderHSV("carpet_c")
		local h2 = Tileset.PlaceholderHSV("carpet_c")
		check(h1 == h2, "tileset: PlaceholderHSV is deterministic for a given tile key")
		check(h1 >= 0 and h1 <= 1 and s1 > 0 and v1 > 0, "tileset: PlaceholderHSV returns sane 0..1 HSV")
		local hues, distinctHues = {}, 0
		for _, k in ipairs({ "a", "b", "carpet_c", "wood_v", "stone_rough", "floor_plain" }) do
			local hh = Tileset.PlaceholderHSV(k)
			if not hues[hh] then hues[hh] = true; distinctHues += 1 end
		end
		check(distinctHues >= 5, "tileset: different tile keys get visibly different placeholder hues")

		-- Placeholder detection.
		check(Tileset.IsPlaceholder({ image = "rbxassetid://YOUR_ATLAS_HERE" }),
			"tileset: a YOUR_..._HERE id reads as a placeholder")
		check(Tileset.IsPlaceholder({}), "tileset: a missing image reads as a placeholder")
		check(Tileset.IsPlaceholder({ image = "" }), "tileset: an empty image id reads as a placeholder")
		check(not Tileset.IsPlaceholder(SET), "tileset: a real asset id is not a placeholder")

		-- Validate: structural only, and placeholders are explicitly NOT errors.
		local ok, errs = Tileset.Validate(SET, "Fixture")
		check(ok and #errs == 0, "tileset: a well-formed tileset validates clean")
		ok = Tileset.Validate({ name = "P", imageW = 32, imageH = 32,
			tiles = { a = { col = 0, row = 0 } } }, "P")
		check(ok, "tileset: a placeholder image is not a validation error")
		ok, errs = Tileset.Validate({ imageW = 32, imageH = 32,
			tiles = { off = { col = 9, row = 0 } } }, "OOR")
		check(not ok and #errs == 1, "tileset: a tile outside the derived grid fails validation")
		ok, errs = Tileset.Validate({ imageW = 0, imageH = 32, tiles = {} }, "BadDims")
		check(not ok and #errs == 1,
			"tileset: bad atlas dimensions fail once, without cascading per-tile noise")
		ok = Tileset.Validate({ imageW = 32, imageH = 32, tiles = {} }, "Empty")
		check(not ok, "tileset: a tileset with no tiles fails validation")
		ok = Tileset.Validate({ imageW = 8, imageH = 8, tiles = { a = { col = 0, row = 0 } } }, "Tiny")
		check(not ok, "tileset: an atlas smaller than one tile fails validation")
	end
	run()
end

-- ============================================================
-- Surface tiles in SectorDocument (surface painting, stage 1): sparse floor
-- cells must paint/erase/query, normalize away defaults, emit deterministically,
-- and stay COMPLETELY invisible to a map that has none — the backward-
-- compatibility guarantee this whole feature rests on.
-- ============================================================
do
	local run = function()
		local FIX = {
			imageW = 128, imageH = 128,
			tiles = { a = { col = 0, row = 0 }, b = { col = 1, row = 0 } },
		}
		local getFix = function(name) return name == "fix" and FIX or nil end

		local d = SectorDocument.new("Tiles")
		local s1 = d:Sector({
			floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} },
		})

		check(not d:HasFloorTiles(), "tiles: a fresh document has no painted cells")
		check(d:GetFloorTile(s1, 0, 0) == nil, "tiles: an unpainted cell queries as nil")
		check(d:EraseFloorTile(s1, 0, 0) == false, "tiles: erasing an unpainted cell reports no change")

		d:PaintFloorTile(s1, 1, 2, { set = "fix", tile = "a" })
		local rec = d:GetFloorTile(s1, 1, 2)
		check(rec ~= nil and rec.set == "fix" and rec.tile == "a", "tiles: a painted cell queries back")
		check(rec.sectorId == s1 and rec.cx == 1 and rec.cy == 2, "tiles: the record carries its own address")
		check(d:HasFloorTiles(), "tiles: HasFloorTiles flips once something is painted")

		-- Defaults are normalized AWAY at the single write point.
		check(rec.rot == nil and rec.flipX == nil and rec.flipY == nil,
			"tiles: an unrotated, unflipped cell stores no rot/flip fields at all")
		d:PaintFloorTile(s1, 3, 0, { set = "fix", tile = "a", rot = 0, flipX = false, flipY = false })
		local plain = d:GetFloorTile(s1, 3, 0)
		check(plain.rot == nil and plain.flipX == nil and plain.flipY == nil,
			"tiles: explicitly-default rot/flip are normalized away, not stored as 0/false")
		d:PaintFloorTile(s1, 4, 0, { set = "fix", tile = "a", rot = 450, flipY = true })
		local spun = d:GetFloorTile(s1, 4, 0)
		check(spun.rot == 90, "tiles: rotation is normalized into 0..359")
		check(spun.flipY == true and spun.flipX == nil, "tiles: only the flip that was set is stored")

		-- Fractional cell indices are floored, like vertex coords are rounded.
		d:PaintFloorTile(s1, 5.7, 6.2, { set = "fix", tile = "b" })
		check(d:GetFloorTile(s1, 5, 6) ~= nil, "tiles: a fractional cell index floors to a real cell")

		-- Repaint overwrites in place rather than accumulating.
		local before = #d:FloorTiles()
		d:PaintFloorTile(s1, 1, 2, { set = "fix", tile = "b" })
		check(#d:FloorTiles() == before, "tiles: repainting a cell overwrites instead of duplicating")
		check(d:GetFloorTile(s1, 1, 2).tile == "b", "tiles: the repaint actually took")

		check(d:EraseFloorTile(s1, 1, 2) == true, "tiles: erasing a painted cell reports the change")
		check(d:GetFloorTile(s1, 1, 2) == nil, "tiles: an erased cell queries as nil again")

		-- Two sectors may own the same (cx, cy) — a cell straddling a boundary.
		local s2 = d:Sector({
			floorZ = 8, ceilZ = 32, floorTex = "f2", wallTex = "w",
			points = { {64,0}, {128,0}, {128,64}, {64,64} },
		})
		d:PaintFloorTile(s1, 9, 9, { set = "fix", tile = "a" })
		d:PaintFloorTile(s2, 9, 9, { set = "fix", tile = "b" })
		check(d:GetFloorTile(s1, 9, 9).tile == "a" and d:GetFloorTile(s2, 9, 9).tile == "b",
			"tiles: two sectors can own the same cell coordinate independently")

		-- Deterministic ordering: sectorId, then cy, then cx (row-major).
		-- These two cells are the ones that actually PIN the cy-before-cx
		-- priority: every other cell in this fixture has cx and cy increasing
		-- together, so row-major and column-major would agree on them and the
		-- ordering assertion would pass either way (found by mutation testing —
		-- swapping the comparator's cy/cx priority went undetected until these
		-- were added).
		d:PaintFloorTile(s1, 0, 5, { set = "fix", tile = "a" })
		d:PaintFloorTile(s1, 5, 0, { set = "fix", tile = "a" })
		local rowMajor = d:FloorTiles()
		local iLow, iHigh
		for i, t in ipairs(rowMajor) do
			if t.sectorId == s1 and t.cx == 5 and t.cy == 0 then iLow = i end
			if t.sectorId == s1 and t.cx == 0 and t.cy == 5 then iHigh = i end
		end
		check(iLow and iHigh and iLow < iHigh,
			"tiles: ordering is row-major — (5,0) sorts before (0,5), so cy outranks cx")

		local list = d:FloorTiles()
		local ordered = true
		for i = 2, #list do
			local p, q = list[i - 1], list[i]
			local ok = p.sectorId < q.sectorId
				or (p.sectorId == q.sectorId and p.cy < q.cy)
				or (p.sectorId == q.sectorId and p.cy == q.cy and p.cx < q.cx)
			if not ok then ordered = false end
		end
		check(ordered, "tiles: FloorTiles is sorted by (sectorId, cy, cx)")
		local a1, a2 = d:FloorTiles(), d:FloorTiles()
		local same = #a1 == #a2
		for i = 1, #a1 do
			if a1[i].cx ~= a2[i].cx or a1[i].cy ~= a2[i].cy or a1[i].sectorId ~= a2[i].sectorId then
				same = false
			end
		end
		check(same, "tiles: FloorTiles order is stable across calls, not pairs() order")
		-- Returned records are clones — mutating one must not corrupt storage.
		a1[1].tile = "MUTATED"
		check(d:GetFloorTile(a1[1].sectorId, a1[1].cx, a1[1].cy).tile ~= "MUTATED",
			"tiles: FloorTiles hands out clones, not live records")

		-- Compile: present when painted, carrying DOCUMENT sector ids.
		-- Guarded rather than indexed straight through: if this ever regresses to
		-- nil, the suite must report ONE failure and keep going, not crash here
		-- and silently take every later assertion with it.
		local compiled = d:Compile()
		local cTiles = compiled.surfaceTiles and compiled.surfaceTiles.floor
		check(cTiles ~= nil and #cTiles == #d:FloorTiles(),
			"tiles: Compile carries every painted cell through SectorMapBuilder's verbatim key merge")
		check(cTiles ~= nil and cTiles[1].sectorId ~= nil and cTiles[1].sectorIndex ~= nil,
			"tiles: compiled cells carry BOTH the document id (editor) and the compiled index (renderers)")
		-- The compiled index must be the sector's authored ORDER, which is what
		-- map.sectors[] is indexed by — the same resolution floor decals get.
		local s2Cells = 0
		for _, c in ipairs(cTiles or {}) do
			if c.sectorId == s2 then
				s2Cells += 1
				check(c.sectorIndex == 2, "tiles: a second-authored sector's cells compile to sector index 2")
			end
		end
		check(s2Cells == 1, "tiles: the second sector contributed exactly its one painted cell")
		check(SectorMap.new(compiled).data.surfaceTiles ~= nil,
			"tiles: painted cells survive SectorMap.new into map.data")

		-- THE backward-compatibility guarantee: a document with nothing painted
		-- must be indistinguishable from one that has never heard of tiles.
		local clean = SectorDocument.new("Clean")
		clean:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {32,0}, {32,32}, {0,32} } })
		check(clean:Compile().surfaceTiles == nil,
			"tiles: an unpainted document compiles with NO surfaceTiles key at all")
		check(not string.find(clean:Serialize(), "surfaceTiles", 1, true),
			"tiles: an unpainted document serializes without mentioning surfaceTiles")
		for _, m in ipairs({ { "flat", FlatData }, { "step", StepData }, { "gauntlet", GauntletData } }) do
			check(m[2].surfaceTiles == nil,
				"tiles: shipped map " .. m[1] .. " compiles with no surfaceTiles key")
		end

		-- Bulk load through Compile(extra) — the path a re-imported world file
		-- takes — must normalize identically to interactive painting.
		local reload = SectorDocument.new("Reload")
		local rs = reload:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		reload:Compile({ surfaceTiles = { floor = {
			{ sectorId = rs, cx = 2, cy = 1, set = "fix", tile = "a", rot = 0, flipX = false },
			{ sectorId = rs, cx = 0, cy = 0, set = "fix", tile = "b", rot = 270 },
		} } })
		check(#reload:FloorTiles() == 2, "tiles: Compile(extra) bulk-loads painted cells")
		check(reload:GetFloorTile(rs, 2, 1).rot == nil,
			"tiles: bulk-loaded default rot/flip normalize away, so a re-export doesn't churn")
		check(reload:GetFloorTile(rs, 0, 0).rot == 270, "tiles: bulk-loaded rotation survives")
		check(reload:FloorTiles()[1].cx == 0, "tiles: bulk-loaded cells come back in sorted order")

		-- ValidateTiles: orphan detection after the geometry moves out from
		-- under painted art. Cells are reported, never deleted.
		local v = SectorDocument.new("Orphan")
		local vs = v:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		v:PaintFloorTile(vs, 2, 2, { set = "fix", tile = "a" })  -- center (40,40), inside
		local sectorAt = function(x, y) return SectorEditPicking2D.SectorAt(v, x, y) end
		check(#v:ValidateTiles(sectorAt, getFix) == 0, "tiles: a cell inside its sector is not an orphan")
		-- Shrink the sector so (40,40) falls outside it.
		local shrunk = v:GetSector(vs)
		for _, vid in ipairs(shrunk.loop) do
			local px, py = v:GetVertex(vid)
			if px == 64 then v:MoveVertex(vid, 32, py) end
		end
		local orphans = v:ValidateTiles(sectorAt, getFix)
		check(#orphans == 1 and orphans[1].cx == 2, "tiles: reshaping a sector reports its stranded cells")
		check(v:GetFloorTile(vs, 2, 2) ~= nil,
			"tiles: an orphaned cell is REPORTED, never deleted — the drag stays reversible")
		check(#v:ValidateTiles(sectorAt, getFix) == 1, "tiles: ValidateTiles does not mutate the document")
		-- Unknown tileset: skipped rather than reported as an orphan, since its
		-- cell size is unknowable.
		v:PaintFloorTile(vs, 0, 0, { set = "missing", tile = "a" })
		check(#v:ValidateTiles(sectorAt, getFix) == 1,
			"tiles: a cell in an unknown tileset is skipped, not miscounted as an orphan")

		-- Every layer is validated, and each orphan says which layer it came
		-- from — a bare list of records would be unactionable, since the same
		-- (sectorId, cx, cy) can legitimately exist on both flat layers.
		check(orphans[1].layer == "floor", "tiles: an orphan record names the layer it came from")
		v:PaintCeilingTile(vs, 2, 2, { set = "fix", tile = "a" })  -- same stranded cell, other layer
		local both = v:ValidateTiles(sectorAt, getFix)
		local sawFloor, sawCeiling = false, false
		for _, o in ipairs(both) do
			if o.layer == "floor" then sawFloor = true end
			if o.layer == "ceiling" then sawCeiling = true end
		end
		check(#both == 2 and sawFloor and sawCeiling,
			"tiles: ceiling cells are validated too, and reported separately from the floor's")

		-- Wall cells can't be checked by cell centre — they are orphaned by
		-- their EDGE going away or shrinking out from under them. The fixture's
		-- edge 1 was shortened from 64 px to 32 above, so a cell starting at 48
		-- has nothing left to sit on while one starting at 0 is untouched.
		v:PaintWallTile(vs, nil, 1, "mid", 0, 0, { set = "fix", tile = "a" })
		check(#v:ValidateTiles(sectorAt, getFix) == 2,
			"tiles: a wall cell still within its edge's length is not an orphan")
		v:PaintWallTile(vs, nil, 1, "mid", 3, 0, { set = "fix", tile = "a" })
		v:PaintWallTile(vs, nil, 99, "mid", 0, 0, { set = "fix", tile = "a" })
		local walls = v:ValidateTiles(sectorAt, getFix)
		local wallOrphans = 0
		for _, o in ipairs(walls) do
			if o.layer == "wall" then wallOrphans += 1 end
		end
		check(wallOrphans == 2,
			"tiles: a wall cell past its shortened edge, and one on an edge that no longer exists, both report")
		check(v:GetWallTile(vs, nil, 1, "mid", 3, 0) ~= nil,
			"tiles: an orphaned WALL cell is reported, never deleted — same reversible-drag policy")
	end
	run()
end

-- ============================================================
-- Shared floor shading: the 2-D raster and the 3-D mesh must agree on how
-- bright a given floor is. They used to disagree — the raster ramped by height
-- while the mesh applied the sector's `light` alone — so both now resolve
-- through SectorGeometry.FloorShade against Config/LightingConfig.
-- ============================================================
do
	local run = function()
		local doc = SectorDocument.new("Shade")
		doc:Sector({ floorZ = 0,  ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		doc:Sector({ floorZ = 32, ceilZ = 64, floorTex = "f", wallTex = "w",
			points = { {64,0}, {128,0}, {128,64}, {64,64} }, light = 0.5 })
		local map = SectorMap.new(doc:Compile())

		-- Defaults reproduce the constants the raster used before this was
		-- configurable, so a caller that never sets lighting is unchanged.
		local d = SectorGeometry.FloorShade(map, nil)
		check(math.abs(d(1) - 0.75) < 1e-9, "shade: with no config the lowest floor gets the legacy 0.75")
		check(math.abs(d(2) - 1.0 * 0.5) < 1e-9, "shade: the highest floor gets shadeHi, times its own light")

		-- The ramp multiplies the sector's authored light, never replaces it.
		local cfg = { sectorShading = { shadeLo = 0.5, shadeHi = 1.0, heightRamp = true } }
		local s = SectorGeometry.FloorShade(map, cfg)
		check(math.abs(s(1) - 0.5) < 1e-9, "shade: shadeLo is configurable")
		check(math.abs(s(2) - 0.5) < 1e-9, "shade: a dim high floor and a lit low floor can coincide")

		-- heightRamp = false flattens to the authored light alone.
		local flat = SectorGeometry.FloorShade(map, { sectorShading = { heightRamp = false } })
		check(flat(1) == 1 and flat(2) == 0.5, "shade: heightRamp=false yields the sector's light alone")

		-- The mesh opts in separately, because each distinct shade costs a
		-- MeshPart against the live-EditableMesh budget.
		local meshOff = SectorGeometry.FloorShade(map, cfg, true)
		check(meshOff(1) == 1 and meshOff(2) == 0.5,
			"shade: the mesh ignores the ramp unless meshHeightRamp is set")
		local onCfg = { sectorShading = { shadeLo = 0.5, shadeHi = 1.0,
			meshHeightRamp = true, meshShadeSteps = 0 } }
		local meshOn = SectorGeometry.FloorShade(map, onCfg, true)
		check(math.abs(meshOn(1) - 0.5) < 1e-9, "shade: meshHeightRamp=true applies the ramp in 3-D")

		-- Quantization collapses near shades onto shared groups — the thing
		-- that makes the 3-D ramp affordable at all.
		local qCfg = { sectorShading = { shadeLo = 0.75, shadeHi = 1.0,
			meshHeightRamp = true, meshShadeSteps = 2 } }
		local q = SectorGeometry.FloorShade(map, qCfg, true)
		local qv = q(1)
		check(math.abs(qv * 2 - math.floor(qv * 2 + 0.5)) < 1e-9,
			"shade: meshShadeSteps quantizes onto its bucket grid")

		-- A single-height map must not divide by zero on an empty ramp range.
		local one = SectorDocument.new("Flat1")
		one:Sector({ floorZ = 8, ceilZ = 24, floorTex = "f", wallTex = "w",
			points = { {0,0}, {32,0}, {32,32}, {0,32} } })
		local om = SectorMap.new(one:Compile())
		local os = SectorGeometry.FloorShade(om, cfg)
		check(os(1) == os(1) and math.abs(os(1) - 0.5) < 1e-9,
			"shade: a map with one floor height resolves to shadeLo, not NaN")

		-- Both renderers resolve through the SAME function, so a config change
		-- moves them together. This is the regression that matters.
		local both = { sectorShading = { shadeLo = 0.6, shadeHi = 1.0,
			heightRamp = true, meshHeightRamp = true, meshShadeSteps = 0 } }
		local raster = SectorGeometry.FloorShade(map, both)
		local mesh   = SectorGeometry.FloorShade(map, both, true)
		check(math.abs(raster(1) - mesh(1)) < 1e-9 and math.abs(raster(2) - mesh(2)) < 1e-9,
			"shade: with both ramps on and no quantization, 2-D and 3-D agree exactly")
	end
	run()
end

-- ============================================================
-- Cell-to-sector clipping and atlas UVs (surface painting, stage 4): the
-- first-person path. Two properties carry the whole design:
--   1. clipped area == the true cell-and-sector intersection (no spill past a
--      wall, into a hole, or across a concave notch), and
--   2. every emitted UV lies strictly inside its own atlas tile — which is
--      what makes an atlas safe when the engine's normal flat UVs are
--      unbounded planar coordinates that rely on wrapping.
-- ============================================================
do
	local run = function()
		local SET = {
			image = "rbxassetid://atlas", imageW = 64, imageH = 64,
			tiles = { a = { col = 0, row = 0 }, b = { col = 1, row = 0 } },
		}

		-- 64x64 room with a 16x16 hole at (16,16)-(32,32).
		local doc = SectorDocument.new("ClipFix")
		local sid = doc:Sector({
			floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} },
			holes = { { {16,16}, {32,16}, {32,32}, {16,32} } },
		})
		local map = SectorMap.new(doc:Compile())

		local function area(tris)
			local a = 0
			for _, t in ipairs(tris) do
				a += math.abs((t[3]-t[1])*(t[6]-t[2]) - (t[4]-t[2])*(t[5]-t[1])) / 2
			end
			return a
		end

		-- Fully interior cell: the whole 16x16.
		check(math.abs(area(SectorGeometry.ClipCellToSector(map, 1, 0, 0, 16, 16)) - 256) < 0.5,
			"clip: a cell fully inside the sector keeps its whole area")
		-- Cell entirely inside the HOLE: nothing.
		check(area(SectorGeometry.ClipCellToSector(map, 1, 16, 16, 32, 32)) < 0.5,
			"clip: a cell inside a hole contributes no area")
		-- Cell straddling the hole's left edge: exactly half.
		check(math.abs(area(SectorGeometry.ClipCellToSector(map, 1, 8, 16, 24, 32)) - 128) < 0.5,
			"clip: a cell half-covered by a hole keeps exactly half its area")
		-- Cell straddling the outer wall: exactly half.
		check(math.abs(area(SectorGeometry.ClipCellToSector(map, 1, 56, 0, 72, 16)) - 128) < 0.5,
			"clip: a cell straddling the outer boundary is cut at the wall")
		-- Cell entirely outside: nothing.
		check(area(SectorGeometry.ClipCellToSector(map, 1, 128, 128, 144, 144)) < 0.5,
			"clip: a cell outside the sector contributes nothing")
		-- Every clipped triangle must stay within the cell's own bounds.
		local inside = true
		for _, t in ipairs(SectorGeometry.ClipCellToSector(map, 1, 8, 16, 24, 32)) do
			for _, p in ipairs({ {t[1],t[2]}, {t[3],t[4]}, {t[5],t[6]} }) do
				if p[1] < 8 - 0.001 or p[1] > 24 + 0.001 or p[2] < 16 - 0.001 or p[2] > 32 + 0.001 then
					inside = false
				end
			end
		end
		check(inside, "clip: no clipped triangle escapes its own cell — the atlas-safety precondition")

		-- Tiling the sector cell-by-cell must reconstruct its exact area:
		-- 64x64 minus the 16x16 hole.
		local total = 0
		for cx = 0, 3 do
			for cy = 0, 3 do
				total += area(SectorGeometry.ClipCellToSector(map, 1, cx*16, cy*16, cx*16+16, cy*16+16))
			end
		end
		check(math.abs(total - (4096 - 256)) < 1,
			"clip: cells tile the sector exactly — summed area equals outer minus hole")

		-- A diagonal sector, where the x-clamp band split actually matters: a
		-- naive clamp cuts the corner and loses area.
		local dd = SectorDocument.new("ClipDiag")
		dd:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {0,64} } })
		local dmap = SectorMap.new(dd:Compile())
		local dTotal = 0
		for cx = 0, 3 do
			for cy = 0, 3 do
				dTotal += area(SectorGeometry.ClipCellToSector(dmap, 1, cx*16, cy*16, cx*16+16, cy*16+16))
			end
		end
		check(math.abs(dTotal - 2048) < 4,
			"clip: cells tile a DIAGONAL sector exactly")

		-- PER-CELL check on a STEEP edge, which is what actually pins the
		-- y-band split. A summed-area check can't: clamping errors over-count
		-- one cell and under-count its neighbour, and the total still lands on
		-- the right number (mutation testing caught exactly that — removing the
		-- split left every area assertion above still passing).
		--
		-- Triangle (0,0)-(64,0)-(64,16): the hypotenuse is x = 4y, so it
		-- traverses four cells' worth of x inside ONE 16px band. For the cell
		-- x=16..32, the true intersection is 96 sq px; clamping the band's
		-- endpoints without splitting cuts the corner and yields 128.
		local st = SectorDocument.new("ClipSteep")
		st:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,16} } })
		local smap = SectorMap.new(st:Compile())
		local steepArea = area(SectorGeometry.ClipCellToSector(smap, 1, 16, 0, 32, 16))
		check(math.abs(steepArea - 96) < 1,
			"clip: a steep edge crossing a cell mid-band is split, not corner-cut")

		-- Cell bounds must clip the trapezoid's y range, not just its x range —
		-- a cell strictly inside one tall band must not inherit the band's
		-- full height.
		local pl = SectorDocument.new("ClipPlain")
		pl:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		local plmap = SectorMap.new(pl:Compile())
		check(math.abs(area(SectorGeometry.ClipCellToSector(plmap, 1, 16, 16, 32, 32)) - 256) < 0.5,
			"clip: a cell inside one tall band is cut to the CELL's y range, not the band's")

		-- --- Atlas UVs through the real mesh builder ---
		local pd = SectorDocument.new("TileMesh")
		local ps = pd:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		pd:PaintFloorTile(ps, 0, 0, { set = "fixture", tile = "a" })
		pd:PaintFloorTile(ps, 1, 0, { set = "fixture", tile = "b", rot = 90 })
		local pmap = SectorMap.new(pd:Compile())
		-- Inject the fixture tileset: the module resolves names through the
		-- live registry, which tests must never depend on.
		local realGet = Tileset.Get
		Tileset.Get = function(name) return name == "fixture" and SET or nil end
		local plan = SectorMeshBuilder.BuildPlan(pmap)
		Tileset.Get = realGet

		local atlasGroup
		for _, g in ipairs(plan.groups) do
			if g.tex == SET.image then atlasGroup = g end
		end
		check(atlasGroup ~= nil, "tilemesh: painted cells emit into a group keyed on the ATLAS texture")
		check(atlasGroup and #atlasGroup.tris == 4,
			"tilemesh: two fully-interior cells emit 2 triangles each into ONE shared group")

		-- Alpha marking drives whether Build() attaches a SurfaceAppearance, and
		-- that is the ONLY thing making a tile's transparent margin (cliff edges,
		-- corners) cut out instead of rendering opaque black in 3-D. The Roblox
		-- half can't run headless; the marking can.
		check(atlasGroup and atlasGroup.alpha == true,
			"tilemesh: a painted-tile group is marked as needing alpha")
		-- The tileset KEY is what Build() looks up in TDFrame/TileSurfaces to
		-- find the SurfaceAppearance template it must clone (the property is
		-- Plugin-security, so it can never be written at runtime). Without this
		-- the lookup has no name and transparent margins render opaque.
		check(atlasGroup and atlasGroup.tilesetKey == "fixture",
			"tilemesh: the group carries its tileset key for the surface-template lookup")
		local opaqueOk = true
		for _, g in ipairs(plan.groups) do
			-- Walls and flats must NOT be marked: an alpha surface would change
			-- their shading for no benefit, and they carry no transparency.
			if g ~= atlasGroup and g.alpha then opaqueOk = false end
		end
		check(opaqueOk, "tilemesh: wall/flat groups are NOT marked for alpha")

		-- THE atlas-safety assertion: every UV inside its tile's rect, inset
		-- included. Tile "a" is atlas px 0..16 of 64, tile "b" is 16..32.
		local allInside = true
		for _, quv in ipairs(atlasGroup and atlasGroup.uvs or {}) do
			for i = 1, 5, 2 do
				local u, v = quv[i], quv[i + 1]
				local inA = u >= 0 and u <= 16/64 and v >= 0 and v <= 16/64
				local inB = u >= 16/64 and u <= 32/64 and v >= 0 and v <= 16/64
				if not (inA or inB) then allInside = false end
			end
		end
		check(allInside, "tilemesh: EVERY emitted UV lies inside its own atlas tile — no wrap, no bleed")

		-- Containment alone does not pin the MAPPING — dropping the bilinear v
		-- term keeps every UV inside the rect while collapsing the tile
		-- vertically (found by mutation testing). So check that specific cell
		-- corners carry the specific atlas corners they should.
		--
		-- Cell (0,0) is the unrotated tile "a", so world (0,0) must sample the
		-- tile's top-left UV and world (16,16) its bottom-right. Vertices are in
		-- world STUDS (map px x SCALE), hence the conversion.
		-- All FOUR corners, not just two: a mutation that drops only the u term
		-- or only the v term still maps two opposite corners correctly, so a
		-- two-corner check passes while the tile is sheared or collapsed.
		local wantA = Tileset.UVRect(SET, "a")
		local scale = 0.25  -- SectorWorldBuilder.SCALE
		local corners = {
			{ 0,  0,  wantA[1], "top-left" },
			{ 16, 0,  wantA[2], "top-right" },
			{ 16, 16, wantA[3], "bottom-right" },
			{ 0,  16, wantA[4], "bottom-left" },
		}
		local seenCorner = {}
		for ti, tri in ipairs(atlasGroup and atlasGroup.tris or {}) do
			local quv = atlasGroup.uvs[ti]
			for c = 1, 3 do
				local vtx = atlasGroup.verts[tri[c]]
				local u, v = quv[(c - 1) * 2 + 1], quv[(c - 1) * 2 + 2]
				for _, want in ipairs(corners) do
					if math.abs(vtx[1] - want[1] * scale) < 1e-6
						and math.abs(vtx[3] - want[2] * scale) < 1e-6
						and math.abs(u - want[3][1]) < 1e-6
						and math.abs(v - want[3][2]) < 1e-6 then
						seenCorner[want[4]] = true
					end
				end
			end
		end
		local allCorners = true
		for _, want in ipairs(corners) do
			if not seenCorner[want[4]] then allCorners = false end
		end
		check(allCorners,
			"tilemesh: all four cell corners sample their matching atlas corners (pins u AND v)")

		-- Painted cells sit just above the sector floor so they win the depth
		-- test against the base floorTex underneath.
		local aboveFloor = true
		for _, vtx in ipairs(atlasGroup and atlasGroup.verts or {}) do
			-- Y_OFFSET 50 + floorZ 0 * SCALE; must be strictly greater.
			if vtx[2] <= 50 then aboveFloor = false end
		end
		check(aboveFloor, "tilemesh: tile vertices sit above the floor they cover, not coplanar with it")

		-- And strictly inside, i.e. the half-texel inset survives to the mesh.
		local strict = true
		for _, quv in ipairs(atlasGroup and atlasGroup.uvs or {}) do
			for i = 1, 5, 2 do
				if quv[i] <= 0 or quv[i + 1] <= 0 then strict = false end
			end
		end
		check(strict, "tilemesh: the half-texel inset reaches the mesh, so filtering can't sample a neighbour")

		-- Unresolvable cells are skipped, not fatal.
		local bad = SectorDocument.new("BadTile")
		local bs = bad:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {32,0}, {32,32}, {0,32} } })
		bad:PaintFloorTile(bs, 0, 0, { set = "nonexistent", tile = "a" })
		-- Stubbed like the case above: the harness strips Tileset's own
		-- Config/Tilesets require, so the real Get would fault on a nil
		-- registry — an artifact of inlining, not the behavior under test.
		Tileset.Get = function() return nil end
		local badPlan
		local okBad = pcall(function()
			badPlan = SectorMeshBuilder.BuildPlan(SectorMap.new(bad:Compile()))
		end)
		Tileset.Get = realGet
		check(okBad, "tilemesh: a cell referencing an unknown tileset is skipped, not fatal")
		check(okBad and badPlan ~= nil and badPlan.liveGroups ~= nil,
			"tilemesh: the rest of the map still builds around an unresolvable cell")

		-- Budget accounting is reported so a map can be checked without Studio.
		check(plan.liveGroups ~= nil and plan.liveGroups <= SectorMeshBuilder.EDITABLE_BUDGET,
			"tilemesh: BuildPlan reports its live-group count, within the editable budget")
	end
	run()
end

-- ============================================================
-- Ceiling tiles (surface painting, stage 6a). The ceiling layer is the floor
-- layer with exactly two things changed — which z a cell is stamped at, and
-- which way it faces — so it runs through ONE parameterized implementation
-- rather than a copy. Most of what is asserted here is therefore that the
-- layers are genuinely INDEPENDENT storage: a shared-state bug would show up as
-- one layer's paint appearing on, or being erased by, the other.
-- ============================================================
do
	local run = function()
		local SET = {
			image = "rbxassetid://ceilatlas", imageW = 64, imageH = 64,
			tiles = { a = { col = 0, row = 0 } },
		}
		local d = SectorDocument.new("Ceil")
		local s = d:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", ceilTex = "c", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })

		check(not d:HasCeilingTiles(), "ceiling: a fresh document has no painted ceiling cells")
		d:PaintCeilingTile(s, 1, 1, { set = "fixture", tile = "a" })
		check(d:GetCeilingTile(s, 1, 1) ~= nil, "ceiling: a painted ceiling cell queries back")
		check(d:GetFloorTile(s, 1, 1) == nil,
			"ceiling: painting the ceiling leaves the floor cell at the same coordinate untouched")
		check(d:HasCeilingTiles() and not d:HasFloorTiles(),
			"ceiling: the two layers report their emptiness independently")
		d:PaintFloorTile(s, 1, 1, { set = "fixture", tile = "a" })
		check(d:EraseCeilingTile(s, 1, 1) == true and d:GetFloorTile(s, 1, 1) ~= nil,
			"ceiling: erasing a ceiling cell does not erase the floor cell beneath it")
		check(d:EraseCeilingTile(s, 1, 1) == false,
			"ceiling: erasing an already-empty ceiling cell reports no change")

		-- Normalization is the SHARED write path, so it must behave identically.
		d:PaintCeilingTile(s, 2, 2, { set = "fixture", tile = "a", rot = 450, flipX = false })
		check(d:GetCeilingTile(s, 2, 2).rot == 90 and d:GetCeilingTile(s, 2, 2).flipX == nil,
			"ceiling: rot/flip normalize exactly as they do on floors")

		-- Compile carries both layers, each resolving its own sector index.
		local compiled = d:Compile()
		local ct = compiled.surfaceTiles and compiled.surfaceTiles.ceiling
		check(ct ~= nil and #ct == 1 and ct[1].sectorIndex == 1,
			"ceiling: compiled ceiling cells carry the compiled sector index renderers key on")
		check(ct ~= nil and ct[1].rot == 90, "ceiling: rotation survives Compile")
		check(compiled.surfaceTiles.floor ~= nil and #compiled.surfaceTiles.floor == 1,
			"ceiling: the floor layer compiles alongside it, unchanged")

		-- An empty layer is OMITTED, not emitted empty — otherwise every
		-- floor-only map already in the repo would start re-exporting two new
		-- keys, breaking the byte-identical guarantee stage 1 was built on.
		local fo = SectorDocument.new("FloorOnly")
		local fs = fo:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {32,0}, {32,32}, {0,32} } })
		fo:PaintFloorTile(fs, 0, 0, { set = "fixture", tile = "a" })
		local foc = fo:Compile().surfaceTiles
		check(foc ~= nil and foc.ceiling == nil and foc.wall == nil,
			"ceiling: layers with nothing painted are omitted from the payload entirely")
		local foSer = fo:Serialize()
		check(not string.find(foSer, "ceiling", 1, true) and not string.find(foSer, "wall =", 1, true),
			"ceiling: a floor-only map never mentions the new layers when it serializes")

		-- Mesh: stamped at ceilZ, facing DOWN, nudged BELOW the ceiling rather
		-- than above it (above would put the art inside the void, invisible).
		local map = SectorMap.new(compiled)
		local realGet = Tileset.Get
		Tileset.Get = function(n) return n == "fixture" and SET or nil end
		local plan = SectorMeshBuilder.BuildPlan(map)
		Tileset.Get = realGet

		local ag
		for _, g in ipairs(plan.groups) do
			if g.tex == SET.image then ag = g end
		end
		check(ag ~= nil and #ag.tris == 4,
			"ceiling: floor and ceiling cells of one atlas share ONE mesh group, 2 triangles each")
		check(ag ~= nil and ag.alpha == true and ag.tilesetKey == "fixture",
			"ceiling: the shared group still carries its alpha marking and tileset key")

		-- Y_OFFSET 50, SCALE 0.25: floor z=0 -> 50, ceiling z=32 -> 58. Each
		-- tile must sit just INSIDE the room from its own surface.
		local down, up, ceilOk, floorOk = 0, 0, true, true
		for ti, tri in ipairs(ag and ag.tris or {}) do
			local facingDown = ag.norms[ti][2] < 0
			if facingDown then down += 1 else up += 1 end
			for c = 1, 3 do
				local y = ag.verts[tri[c]][2]
				if facingDown then
					if not (y < 58 and y > 57.9) then ceilOk = false end
				else
					if not (y > 50 and y < 50.1) then floorOk = false end
				end
			end
		end
		check(down == 2 and up == 2,
			"ceiling: ceiling triangles face down (-Y), floor triangles still face up (+Y)")
		check(ceilOk, "ceiling: ceiling tiles hang just BELOW the ceiling, not above it into the void")
		check(floorOk, "ceiling: floor tiles are untouched and still sit just above their floor")
	end
	run()
end

-- ============================================================
-- Unclipped cells (surface painting): detail that hangs PAST a sector edge, or
-- sits over open void entirely.
--
-- The default clip is right for flooring and wrong for decoration — a cliff lip
-- or a grass tuft straddling a wall gets sliced in half mid-tile. `unclipped`
-- renders the cell whole and lets it be painted where no sector reaches; the
-- cell's sector then supplies only a height and a light to draw it at.
--
-- Backward compatibility is the load-bearing property here: the flag is absent
-- on every cell painted before it existed, and absent must mean exactly today's
-- behaviour.
-- ============================================================
do
	local run = function()
		local SET = {
			image = "rbxassetid://loose", imageW = 64, imageH = 64,
			tiles = { a = { col = 0, row = 0 } },
		}
		-- 60x64 room, 16px cells. Cell (3,0) spans x 48..64 and so STRADDLES the
		-- x=60 wall (centre 56 is inside); cell (4,0) spans 64..80 and is outside
		-- entirely. Deliberately not a multiple of the cell size — a wall that
		-- lands on a cell boundary would hide exactly the bug this guards.
		local doc = SectorDocument.new("Loose")
		local s = doc:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {60,0}, {60,64}, {0,64} } })

		-- --- Anchoring: a void point still resolves, stably ---
		check(SectorEditPicking2D.AnchorSectorAt(doc, 30, 30) == s,
			"loose: a point inside a sector anchors to that sector")
		check(SectorEditPicking2D.AnchorSectorAt(doc, 200, 30) == s,
			"loose: a point over open void anchors to the NEAREST sector, not nil")
		check(SectorEditPicking2D.AnchorSectorAt(doc, 200, 30)
				== SectorEditPicking2D.AnchorSectorAt(doc, 200, 30),
			"loose: anchoring is stable, so paint and erase resolve the same cell")
		check(SectorEditPicking2D.SectorAt(doc, 200, 30) == nil,
			"loose: the plain containment test still reports void as void")
		-- FOUR rooms placed symmetrically around a gap, all exactly equidistant
		-- from its centre — so which one wins is decided purely by the tie rule.
		local far = SectorDocument.new("LooseTie")
		local ids = {}
		for _, o in ipairs({ {0,0}, {48,0}, {0,48}, {48,48} }) do
			ids[#ids + 1] = far:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
				points = { {o[1],o[2]}, {o[1]+32,o[2]}, {o[1]+32,o[2]+32}, {o[1],o[2]+32} } })
		end
		local lowest = math.min(table.unpack(ids))
		check(SectorEditPicking2D.AnchorSectorAt(far, 40, 40) == lowest,
			"loose: an exact distance tie resolves to the lowest sector id")

		-- ...and it must STILL be the lowest id when the scan meets them in the
		-- opposite order. Asserted through a stub document that reverses
		-- SectorOrder(), because the natural iteration order happens to agree
		-- with id order — which means the real document alone cannot tell a
		-- working tie-break from a missing one. Everything else delegates to the
		-- real document, so only the ordering is under test.
		local reversed = {}
		for i = #ids, 1, -1 do
			reversed[#reversed + 1] = ids[i]
		end
		local shuffled = {
			SectorOrder = function() return reversed end,
			Sectors     = function() return far:Sectors() end,
			Vertices    = function() return far:Vertices() end,
			GetSector   = function(_, id) return far:GetSector(id) end,
		}
		check(SectorEditPicking2D.AnchorSectorAt(shuffled, 40, 40) == lowest,
			"loose: the tie still resolves to the lowest id when the sectors are scanned in reverse")

		-- Containment must WIN over nearest-edge, not merely agree with it. The
		-- two only ever disagree next to a shared wall, where both rooms have an
		-- edge at the same place and the distance ties — so a point just inside
		-- the HIGHER-id room resolves to the lower one unless containment is
		-- checked first.
		local adj = SectorDocument.new("LooseAdjacent")
		local roomA = adj:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		local roomB = adj:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {64,0}, {128,0}, {128,64}, {64,64} } })
		check(roomB > roomA, "loose: the adjacency fixture's second room really does have the higher id")
		check(SectorEditPicking2D.AnchorSectorAt(adj, 66, 32) == roomB,
			"loose: a point INSIDE a room anchors to that room even when a neighbour's wall is just as close")
		check(SectorEditPicking2D.AnchorSectorAt(adj, 62, 32) == roomA,
			"loose: and symmetrically from the other side of the same wall")

		check(SectorEditPicking2D.AnchorSectorAt(SectorDocument.new("Empty"), 0, 0) == nil,
			"loose: a document with no sectors anchors to nothing")

		-- --- Storage: absent unless asked for ---
		doc:PaintFloorTile(s, 0, 0, { set = "fixture", tile = "a" })
		check(doc:GetFloorTile(s, 0, 0).unclipped == nil,
			"loose: an ordinary cell stores no unclipped field at all")
		doc:PaintFloorTile(s, 1, 0, { set = "fixture", tile = "a", unclipped = false })
		check(doc:GetFloorTile(s, 1, 0).unclipped == nil,
			"loose: an explicit false normalizes away, so exports don't churn")
		doc:PaintFloorTile(s, 4, 0, { set = "fixture", tile = "a", unclipped = true })
		check(doc:GetFloorTile(s, 4, 0).unclipped == true, "loose: the flag round-trips when set")

		-- --- Orphan policy: an unclipped cell is outside ON PURPOSE ---
		local sectorAt = function(x, y) return SectorEditPicking2D.SectorAt(doc, x, y) end
		local getSet = function(n) return n == "fixture" and SET or nil end
		check(#doc:ValidateTiles(sectorAt, getSet) == 0,
			"loose: a cell painted over void is not reported as an orphan when it is unclipped")
		doc:PaintFloorTile(s, 5, 0, { set = "fixture", tile = "a" })  -- clipped, over void
		check(#doc:ValidateTiles(sectorAt, getSet) == 1,
			"loose: a CLIPPED cell in the same place still is an orphan — the flag is what changes it")
		doc:EraseFloorTile(s, 5, 0)

		-- --- Mesh: whole cell vs cut cell ---
		local function areaOf(plan)
			local a = 0
			for _, g in ipairs(plan.groups) do
				if g.tex == SET.image then
					for _, tri in ipairs(g.tris) do
						local p, q, r = g.verts[tri[1]], g.verts[tri[2]], g.verts[tri[3]]
						-- Studs back to world px: SCALE 0.25, so area scales by 16.
						a += math.abs((q[1]-p[1]) * (r[3]-p[3]) - (q[3]-p[3]) * (r[1]-p[1])) / 2 * 16
					end
				end
			end
			return a
		end
		local function planFor(d)
			local realGet = Tileset.Get
			Tileset.Get = function(n) return n == "fixture" and SET or nil end
			local p = SectorMeshBuilder.BuildPlan(SectorMap.new(d:Compile()))
			Tileset.Get = realGet
			return p
		end

		-- Cell (4,0) is entirely over void. Unclipped it is a whole 16x16.
		local void = SectorDocument.new("LooseVoid")
		local vs = void:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {60,0}, {60,64}, {0,64} } })
		void:PaintFloorTile(vs, 4, 0, { set = "fixture", tile = "a", unclipped = true })
		local voidPlan = planFor(void)
		check(math.abs(areaOf(voidPlan) - 256) < 1,
			"loose: an unclipped cell over void renders its whole 16x16 square")
		local voidGroup
		for _, g in ipairs(voidPlan.groups) do
			if g.tex == SET.image then voidGroup = g end
		end
		check(voidGroup ~= nil and #voidGroup.tris == 2,
			"loose: it is two triangles, like every other quad here")
		-- Positioned where it was painted (x 64..80 world px = 16..20 studs) and
		-- at its ANCHOR sector's floor, not at some default height.
		local xMin, xMax, yWrong = math.huge, -math.huge, 0
		for _, v in ipairs(voidGroup and voidGroup.verts or {}) do
			xMin, xMax = math.min(xMin, v[1]), math.max(xMax, v[1])
			if v[2] <= 50 or v[2] > 50.1 then yWrong += 1 end  -- Y_OFFSET 50 + floorZ 0
		end
		check(xMin == 16 and xMax == 20,
			"loose: the cell renders at the coordinates it was painted at, not clamped to the sector")
		check(yWrong == 0, "loose: it sits at its anchor sector's floor height")

		-- The SAME cell without the flag renders nothing — the clip is genuinely
		-- what is being bypassed, not some other difference.
		local clipped = SectorDocument.new("LooseClipped")
		local cs = clipped:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {60,0}, {60,64}, {0,64} } })
		clipped:PaintFloorTile(cs, 4, 0, { set = "fixture", tile = "a" })
		check(areaOf(planFor(clipped)) < 1,
			"loose: the same cell WITHOUT the flag is clipped away to nothing, as before")

		-- And a cell straddling the wall: cut to 192 sq px clipped (x 48..60 of
		-- 48..64), whole at 256 unclipped.
		local edgeCut = SectorDocument.new("LooseCut")
		local es = edgeCut:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {60,0}, {60,64}, {0,64} } })
		edgeCut:PaintFloorTile(es, 3, 0, { set = "fixture", tile = "a" })
		check(math.abs(areaOf(planFor(edgeCut)) - 192) < 1,
			"loose: a boundary cell is still sliced at the wall by default")
		edgeCut:PaintFloorTile(es, 3, 0, { set = "fixture", tile = "a", unclipped = true })
		check(math.abs(areaOf(planFor(edgeCut)) - 256) < 1,
			"loose: the same boundary cell renders WHOLE once unclipped — the point of the feature")

		-- Ceilings get it too; walls do not (a wall cell clips to its quad, which
		-- is a different question, and is left alone deliberately).
		local ceil = SectorDocument.new("LooseCeil")
		local ls = ceil:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", ceilTex = "c", wallTex = "w",
			points = { {0,0}, {60,0}, {60,64}, {0,64} } })
		ceil:PaintCeilingTile(ls, 4, 0, { set = "fixture", tile = "a", unclipped = true })
		check(math.abs(areaOf(planFor(ceil)) - 256) < 1,
			"loose: ceilings honour the flag the same way floors do")
	end
	run()
end

-- ============================================================
-- Wall tiles (surface painting, stage 6b), part 1: addressing and storage.
--
-- A wall cell cannot use the global (cx, cy) scheme the flat layers do — a wall
-- has no map-plane area, two walls can share an (x, y) at different heights,
-- and a wall runs at an arbitrary angle. So it is addressed in the wall's own
-- frame, and these assertions pin every component of that address being load-
-- bearing: change any one and it must be a DIFFERENT cell.
-- ============================================================
do
	local run = function()
		local d = SectorDocument.new("WallStore")
		local s = d:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })

		check(not d:HasWallTiles(), "walltiles: a fresh document has no painted wall cells")
		check(d:EraseWallTile(s, nil, 1, "mid", 0, 0) == false,
			"walltiles: erasing an unpainted wall cell reports no change")

		d:PaintWallTile(s, nil, 1, "mid", 2, 1, { set = "fix", tile = "a" })
		local rec = d:GetWallTile(s, nil, 1, "mid", 2, 1)
		check(rec ~= nil and rec.set == "fix" and rec.tile == "a", "walltiles: a painted wall cell queries back")
		check(rec.sectorId == s and rec.edgePos == 1 and rec.part == "mid" and rec.cu == 2 and rec.cv == 1,
			"walltiles: the record carries its own full address")
		check(rec.holeIndex == nil, "walltiles: an outer-loop cell stores no holeIndex, keeping exports compact")
		check(d:HasWallTiles(), "walltiles: HasWallTiles flips once something is painted")

		-- Every component of the address distinguishes cells. Without `part`, a
		-- stepped portal's floor step and ceiling step would collide on one key.
		d:PaintWallTile(s, nil, 1, "lower", 2, 1, { set = "fix", tile = "b" })
		d:PaintWallTile(s, nil, 1, "upper", 2, 1, { set = "fix", tile = "c" })
		d:PaintWallTile(s, nil, 2, "mid",   2, 1, { set = "fix", tile = "d" })
		d:PaintWallTile(s, 1,   1, "mid",   2, 1, { set = "fix", tile = "e" })
		d:PaintWallTile(s, nil, 1, "mid",   3, 1, { set = "fix", tile = "f" })
		d:PaintWallTile(s, nil, 1, "mid",   2, 2, { set = "fix", tile = "g" })
		check(#d:WallTiles() == 7, "walltiles: part, edgePos, holeIndex, cu and cv each address a DISTINCT cell")
		check(d:GetWallTile(s, nil, 1, "mid", 2, 1).tile == "a",
			"walltiles: the original cell is untouched by its six near-neighbours")
		check(d:GetWallTile(s, 1, 1, "mid", 2, 1).tile == "e",
			"walltiles: a hole loop's edge is addressed separately from the outer loop's")

		-- Repaint overwrites; defaults normalize; fractional indices floor.
		local before = #d:WallTiles()
		d:PaintWallTile(s, nil, 1, "mid", 2, 1, { set = "fix", tile = "z", rot = 0, flipY = false })
		check(#d:WallTiles() == before and d:GetWallTile(s, nil, 1, "mid", 2, 1).tile == "z",
			"walltiles: repainting a wall cell overwrites in place")
		check(d:GetWallTile(s, nil, 1, "mid", 2, 1).rot == nil,
			"walltiles: explicitly-default rot/flip normalize away, same as every other layer")
		d:PaintWallTile(s, nil, 3, "mid", 1.8, 0.4, { set = "fix", tile = "a" })
		check(d:GetWallTile(s, nil, 3, "mid", 1, 0) ~= nil,
			"walltiles: fractional cu/cv floor to a real cell")

		check(d:EraseWallTile(s, nil, 1, "lower", 2, 1) == true,
			"walltiles: erasing a painted wall cell reports the change")
		check(d:GetWallTile(s, nil, 1, "lower", 2, 1) == nil,
			"walltiles: an erased wall cell queries as nil again")
		check(d:GetWallTile(s, nil, 1, "upper", 2, 1) ~= nil,
			"walltiles: erasing one part leaves the other parts of the same edge alone")

		local okPart = pcall(function()
			d:PaintWallTile(s, nil, 1, "sideways", 0, 0, { set = "fix", tile = "a" })
		end)
		check(not okPart, "walltiles: an unknown part is rejected loudly, not stored as a dead address")

		-- Deterministic ordering, so exports diff cleanly and the round-trip
		-- suite has something stable to compare.
		local list = d:WallTiles()
		local ordered = true
		for i = 2, #list do
			local p, q = list[i - 1], list[i]
			local ph, qh = p.holeIndex or 0, q.holeIndex or 0
			local ok = p.sectorId < q.sectorId
				or (p.sectorId == q.sectorId and ph < qh)
				or (p.sectorId == q.sectorId and ph == qh and p.edgePos < q.edgePos)
				or (p.sectorId == q.sectorId and ph == qh and p.edgePos == q.edgePos and p.part < q.part)
				or (p.sectorId == q.sectorId and ph == qh and p.edgePos == q.edgePos and p.part == q.part
					and p.cv < q.cv)
				or (p.sectorId == q.sectorId and ph == qh and p.edgePos == q.edgePos and p.part == q.part
					and p.cv == q.cv and p.cu < q.cu)
			if not ok then ordered = false end
		end
		check(ordered, "walltiles: WallTiles is sorted by (sectorId, holeIndex, edgePos, part, cv, cu)")
		list[1].tile = "MUTATED"
		local probe = d:GetWallTile(list[1].sectorId, list[1].holeIndex, list[1].edgePos,
			list[1].part, list[1].cu, list[1].cv)
		check(probe ~= nil and probe.tile ~= "MUTATED", "walltiles: WallTiles hands out clones, not live records")
	end
	run()
end

-- ============================================================
-- Wall tiles, part 2: compiled geometry and mesh emission.
--
-- Fixture: A is an ALCOVE (floor raised to 8, ceiling dropped to 24) opening
-- east into the big room B. Both step faces of the shared boundary therefore
-- look into B and neither is visible from A — which is exactly what makes
-- "painted from the side that cannot see it" a testable case rather than a
-- hypothetical.
-- ============================================================
do
	local run = function()
		local SET = {
			image = "rbxassetid://wallatlas", imageW = 64, imageH = 64,
			tiles = { a = { col = 0, row = 0 }, b = { col = 1, row = 0 } },
		}
		local doc = SectorDocument.new("WallMesh")
		local A = doc:Sector({ floorZ = 8, ceilZ = 24, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		local B = doc:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {64,0}, {128,0}, {128,64}, {64,64} } })

		-- --- The document-side resolution wall painting depends on ---
		check(SectorEditPicking2D.NeighborAcrossEdge(doc, A, nil, 2) == B,
			"walledge: the sector across a shared boundary resolves from the live document")
		check(SectorEditPicking2D.NeighborAcrossEdge(doc, B, nil, 4) == A,
			"walledge: the same boundary resolves symmetrically from the other side")
		check(SectorEditPicking2D.NeighborAcrossEdge(doc, A, nil, 1) == nil,
			"walledge: a solid outer wall has no neighbour")
		local hi, ep = SectorEditPicking2D.NearestEdgeOfSector(doc, A, 64, 32, 12)
		check(hi == nil and ep == 2, "walledge: NearestEdgeOfSector answers for the sector it was asked about")
		local hi2, ep2 = SectorEditPicking2D.NearestEdgeOfSector(doc, B, 64, 32, 12)
		check(hi2 == nil and ep2 == 4,
			"walledge: the SAME point resolves to the other sector's own edge when asked about that sector")
		check(SectorEditPicking2D.NearestEdgeOfSector(doc, A, 400, 400, 12) == nil,
			"walledge: nothing within tolerance resolves to nil")

		-- --- part on the compiled wall quads ---
		local map0 = SectorMap.new(doc:Compile())
		local geo0 = SectorGeometry.Build(map0)
		local mids, lowers, uppers = 0, 0, 0
		for _, w in ipairs(geo0.walls) do
			if w.part == "mid" then mids += 1
			elseif w.part == "lower" then lowers += 1
			elseif w.part == "upper" then uppers += 1 end
		end
		check(mids + lowers + uppers == #geo0.walls, "wallpart: every emitted wall quad names its part")
		check(lowers == 1 and uppers == 1,
			"wallpart: the stepped portal contributes exactly one lower and one upper quad")
		check(mids == 6, "wallpart: the six solid faces are all mid quads")

		-- --- ClipCellToWallQuad: plain rect-vs-rect, and honestly so ---
		local cu0, cu1, cz0, cz1 = SectorGeometry.ClipCellToWallQuad(0, 64, 0, 32, 16, 32, 0, 16)
		check(cu0 == 16 and cu1 == 32 and cz0 == 0 and cz1 == 16,
			"wallclip: a cell fully inside the quad passes through unchanged")
		cu0, cu1 = SectorGeometry.ClipCellToWallQuad(0, 64, 0, 32, 56, 72, 0, 16)
		check(cu0 == 56 and cu1 == 64, "wallclip: a cell overhanging the end of the wall is cut at the end")
		local _, _, z0, z1 = SectorGeometry.ClipCellToWallQuad(0, 64, 0, 8, 0, 16, 0, 16)
		check(z0 == 0 and z1 == 8, "wallclip: a cell taller than a short step is cut at the step's top")
		check(SectorGeometry.ClipCellToWallQuad(0, 64, 0, 32, 80, 96, 0, 16) == nil,
			"wallclip: a cell entirely past the wall clips to nothing")
		check(SectorGeometry.ClipCellToWallQuad(0, 64, 0, 32, 0, 16, 40, 56) == nil,
			"wallclip: a cell entirely above the quad clips to nothing")
		check(SectorGeometry.ClipCellToWallQuad(0, 64, 0, 32, 64, 80, 0, 16) == nil,
			"wallclip: a cell merely TOUCHING the end contributes no area")

		-- --- Compile resolution ---
		-- Four cells chosen so each exercises a different clip outcome, and so
		-- every emitted triangle is identifiable by its highest vertex alone:
		--   A edge 1 mid   cv 0  z  8..24  uncut          -> top y 56
		--   B edge 4 lower cv 0  z  0..16  cut at the TOP -> top y 52
		--   B edge 4 upper cv 1  z 16..32  cut at the BOTTOM -> top y 58
		--   A edge 2 lower cv 0  entirely below A's floor -> nothing at all
		doc:PaintWallTile(A, nil, 1, "mid",   0, 0, { set = "fixture", tile = "b" })
		doc:PaintWallTile(B, nil, 4, "lower", 0, 0, { set = "fixture", tile = "a" })
		doc:PaintWallTile(B, nil, 4, "upper", 0, 1, { set = "fixture", tile = "a" })
		doc:PaintWallTile(A, nil, 2, "lower", 0, 0, { set = "fixture", tile = "a" })
		local compiled = doc:Compile()
		local wt = compiled.surfaceTiles and compiled.surfaceTiles.wall
		check(wt ~= nil and #wt == 4, "wallmesh: every painted wall cell compiles through")
		local byEdge = {}
		for _, c in ipairs(wt or {}) do byEdge[c.sectorId .. ":" .. c.edgePos] = c end
		local ca = byEdge[A .. ":2"]
		check(ca ~= nil and ca.sectorIndex == 1 and ca.floorZ == 8,
			"wallmesh: a compiled wall cell carries its compiled sector index and that sector's floorZ")
		check(ca ~= nil and ca.x1 == 64 and ca.y1 == 0 and ca.x2 == 64 and ca.y2 == 64,
			"wallmesh: the edge resolves to world endpoints in the DOCUMENT loop's direction")
		local cb = byEdge[B .. ":4"]
		check(cb ~= nil and cb.x1 == 64 and cb.y1 == 64 and cb.x2 == 64 and cb.y2 == 0,
			"wallmesh: the other sector's record runs the same edge the OTHER way, as its own loop does")
		check(cb ~= nil and cb.floorZ == 0,
			"wallmesh: cv's origin is the painting sector's own floor, not the neighbour's")

		-- --- Mesh emission ---
		local map = SectorMap.new(compiled)
		local realGet = Tileset.Get
		Tileset.Get = function(n) return n == "fixture" and SET or nil end
		local plan = SectorMeshBuilder.BuildPlan(map)
		Tileset.Get = realGet
		local ag
		for _, g in ipairs(plan.groups) do
			if g.tex == SET.image then ag = g end
		end
		check(ag ~= nil and #ag.tris == 6,
			"wallmesh: three visible cells emit 2 triangles each; the cell on the invisible side emits none")
		check(plan.liveGroups <= SectorMeshBuilder.EDITABLE_BUDGET,
			"wallmesh: painting walls stays inside the live-editable budget")

		-- Classify every triangle by its highest vertex — see the paint block
		-- above for why that is unambiguous here.
		local function topY(ti)
			local m = -math.huge
			for c = 1, 3 do
				local y = ag.verts[ag.tris[ti][c]][2]
				if y > m then m = y end
			end
			return m
		end
		local nLower, nMid, nUpper, nOther = 0, 0, 0, 0
		for ti = 1, #ag.tris do
			local t = topY(ti)
			if math.abs(t - 52) < 1e-6 then nLower += 1
			elseif math.abs(t - 56) < 1e-6 then nMid += 1
			elseif math.abs(t - 58) < 1e-6 then nUpper += 1
			else nOther += 1 end
		end
		check(nLower == 2 and nMid == 2 and nUpper == 2 and nOther == 0,
			"wallmesh: each of the three visible cells lands on its own quad at its own height")

		-- Each face's normal must match the base wall quad's own convention for
		-- that side, or the tile faces away from the surface it decorates.
		local frontOk, backOk = false, false
		for ti, n in ipairs(ag and ag.norms or {}) do
			check(math.abs(n[2]) < 1e-9, "wallmesh: wall tile " .. ti .. " has a purely horizontal normal")
			-- A's outer wall at y=0 faces +map-y (into A); the shared boundary
			-- at x=64 faces +map-x (into B, the back sector of that linedef).
			if math.abs(n[3] - 1) < 1e-9 then frontOk = true end
			if math.abs(n[1] - 1) < 1e-9 then backOk = true end
		end
		check(frontOk, "wallmesh: a cell on a one-sided wall faces INTO the sector that owns it")
		check(backOk, "wallmesh: a cell painted from a linedef's BACK sector faces into that sector, mirrored")

		-- The offset must push the tile off the wall TOWARD its own face.
		local offOk = true
		for ti, tri in ipairs(ag and ag.tris or {}) do
			local n = ag.norms[ti]
			for c = 1, 3 do
				local v = ag.verts[tri[c]]
				-- Walls sit at map x=64 (studs 16) and map y=0 (studs 0); a tile
				-- on either must be displaced along its normal, never behind it.
				if math.abs(n[1]) > 0.5 and v[1] * n[1] <= 16 * n[1] then offOk = false end
				if math.abs(n[3]) > 0.5 and v[3] * n[3] <= 0 then offOk = false end
			end
		end
		check(offOk, "wallmesh: tiles are nudged off the wall along their own normal, not into it")

		-- THE atlas-safety assertion, restated for walls.
		local inside, strict = true, true
		for _, quv in ipairs(ag and ag.uvs or {}) do
			for i = 1, 5, 2 do
				local u, v = quv[i], quv[i + 1]
				local inA = u >= 0 and u <= 16/64 and v >= 0 and v <= 16/64
				local inB = u >= 16/64 and u <= 32/64 and v >= 0 and v <= 16/64
				if not (inA or inB) then inside = false end
				if u <= 0 or v <= 0 then strict = false end
			end
		end
		check(inside, "wallmesh: every wall UV lies inside its own atlas tile — no wrap, no bleed")
		check(strict, "wallmesh: the half-texel inset reaches wall tiles too")

		-- An UNCUT cell must sample all four of its tile's corners at the four
		-- matching corners of the quad. Containment alone does not pin the
		-- mapping: collapsing the u term keeps every UV legally inside the tile
		-- while squashing the art into a stripe (found by mutation testing, the
		-- same way the floor version's four-corner check was).
		--
		-- The mid cell runs u 0..16 along (0,0)->(64,0) at z 8..24, so in world
		-- studs its corners are x 0..4 (SCALE 0.25) and y 52..56.
		local wantB = Tileset.UVRect(SET, "b")
		local corners = {
			{ 0, 56, wantB[1], "top-left" },
			{ 4, 56, wantB[2], "top-right" },
			{ 4, 52, wantB[3], "bottom-right" },
			{ 0, 52, wantB[4], "bottom-left" },
		}
		local seen = {}
		for ti, tri in ipairs(ag and ag.tris or {}) do
			for c = 1, 3 do
				local vtx = ag.verts[tri[c]]
				local u, v = ag.uvs[ti][c * 2 - 1], ag.uvs[ti][c * 2]
				for _, want in ipairs(corners) do
					if math.abs(vtx[1] - want[1]) < 1e-6 and math.abs(vtx[2] - want[2]) < 1e-6
						and math.abs(u - want[3][1]) < 1e-6 and math.abs(v - want[3][2]) < 1e-6 then
						seen[want[4]] = true
					end
				end
			end
		end
		local allCorners = true
		for _, want in ipairs(corners) do
			if not seen[want[4]] then allCorners = false end
		end
		check(allCorners,
			"wallmesh: an uncut wall cell maps all four tile corners to the matching quad corners (pins u AND v)")

		-- Cells CUT by a step must sample the matching FRACTION of their tile
		-- rather than stretching the whole tile into whatever survived. The two
		-- step cells are cut from opposite ends of the same 16px cell: the lower
		-- one keeps its tile's bottom half, the upper one its top half. Checked
		-- together because either alone passes with the clip ignoring one bound.
		local wantA = Tileset.UVRect(SET, "a")
		local topV, botV = wantA[1][2], wantA[4][2]
		local midV = (topV + botV) / 2
		local lowerVs, upperVs = {}, {}
		for ti, tri in ipairs(ag and ag.tris or {}) do
			local bucket = if math.abs(topY(ti) - 52) < 1e-6 then lowerVs
				elseif math.abs(topY(ti) - 58) < 1e-6 then upperVs
				else nil
			if bucket then
				for c = 1, 3 do
					bucket[string.format("%.6f", ag.uvs[ti][c * 2])] = true
				end
			end
		end
		local function only(set, a, b)
			local n = 0
			for k in pairs(set) do
				n += 1
				if k ~= string.format("%.6f", a) and k ~= string.format("%.6f", b) then return false end
			end
			return n == 2
		end
		check(only(lowerVs, midV, botV),
			"wallmesh: a cell cut at its TOP samples its tile's midpoint down to its bottom edge, nothing else")
		check(only(upperVs, topV, midV),
			"wallmesh: a cell cut at its BOTTOM samples its tile's top edge down to its midpoint, nothing else")

		-- An unresolvable cell (tileset gone) must be skipped, not fatal.
		Tileset.Get = function() return nil end
		local okBad, badPlan = pcall(function() return SectorMeshBuilder.BuildPlan(map) end)
		Tileset.Get = realGet
		check(okBad and badPlan ~= nil,
			"wallmesh: wall cells whose tileset is missing are skipped, and the rest of the map still builds")
	end
	run()
end

-- ============================================================
-- Wall tiles, part 3: handedness against authored winding.
--
-- A cell's POSITION along a wall counts from its sector's own loop direction,
-- but whether that direction reads left-to-right for someone standing in the
-- room depends on which way the sector was WOUND. The compiler normalizes
-- winding; a hand-authored document is not obliged to. Left alone, tiles come
-- out mirrored on exactly the walls whose authored loop runs against the
-- convention — correct on every map you happen to test, wrong on one you don't.
--
-- Two identical rooms with OPPOSITE winding, painted on the wall each one looks
-- north at. A viewer in either has +x on their right, so the invariant is the
-- same for both and does not depend on the winding at all: further right on
-- screen must mean further right in the atlas.
-- ============================================================
do
	local run = function()
		local SET = {
			image = "rbxassetid://windatlas", imageW = 64, imageH = 64,
			tiles = { a = { col = 0, row = 0 } },
		}
		local d = SectorDocument.new("Winding")
		-- N is wound the way every shipped map is; R is the same room authored
		-- the other way round, so its north wall is edge 4 running -x.
		local N = d:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		local R = d:Sector({ floorZ = 0, ceilZ = 16, floorTex = "f", wallTex = "w",
			points = { {0,128}, {0,192}, {64,192}, {64,128} } })
		d:PaintWallTile(N, nil, 1, "mid", 0, 0, { set = "fixture", tile = "a" })
		d:PaintWallTile(R, nil, 4, "mid", 0, 0, { set = "fixture", tile = "a" })

		local map = SectorMap.new(d:Compile())
		local realGet = Tileset.Get
		Tileset.Get = function(n) return n == "fixture" and SET or nil end
		local plan = SectorMeshBuilder.BuildPlan(map)
		Tileset.Get = realGet
		local ag
		for _, g in ipairs(plan.groups) do
			if g.tex == SET.image then ag = g end
		end
		check(ag ~= nil and #ag.tris == 4,
			"wallwind: both rooms emit their cell regardless of authored winding")

		-- Both walls run along x at a constant map y, so within one triangle any
		-- two corners at the same HEIGHT differ only in x — and the one further
		-- +x must carry the larger atlas u, in both rooms.
		local pairsChecked, agree = 0, true
		for ti, tri in ipairs(ag and ag.tris or {}) do
			for i = 1, 3 do
				for j = i + 1, 3 do
					local a, b = ag.verts[tri[i]], ag.verts[tri[j]]
					if math.abs(a[2] - b[2]) < 1e-6 and math.abs(a[1] - b[1]) > 1e-6 then
						local ua = ag.uvs[ti][i * 2 - 1]
						local ub = ag.uvs[ti][j * 2 - 1]
						pairsChecked += 1
						if (b[1] - a[1]) * (ub - ua) <= 0 then agree = false end
					end
				end
			end
		end
		check(pairsChecked >= 4, "wallwind: the fixture actually produced same-height corner pairs to compare")
		check(agree,
			"wallwind: atlas u increases with the viewer's right on BOTH windings — a reversed loop mirrors "
				.. "the tile back rather than rendering the art backwards")

		-- And the two rooms genuinely disagree about direction, or the check
		-- above would be vacuous: N's cell runs +x from x=0, R's runs -x from
		-- x=64, yet both land the tile the same way up.
		local nMin, rMax = math.huge, -math.huge
		for _, v in ipairs(ag and ag.verts or {}) do
			if v[3] < 1 and v[1] < nMin then nMin = v[1] end          -- N's wall, map y ~0
			if v[3] > 31 and v[1] > rMax then rMax = v[1] end         -- R's wall, map y ~128
		end
		check(nMin == 0 and rMax == 16,
			"wallwind: the two cells really do start from opposite ends of their walls")
	end
	run()
end

-- ============================================================
-- SplitEdge vs painted wall cells (surface painting, stage 6b).
--
-- THE hazard of the whole stage. Inserting a vertex renumbers every subsequent
-- edgePos on that loop, and a wall cell IS an edgePos — so without this,
-- splitting a wall silently relocates art onto a different wall, with no error
-- and nothing on screen to suggest what happened. That is why the renumbering
-- lives inside SplitEdge itself and why these assertions are the priority of
-- the stage rather than a nicety.
-- ============================================================
do
	local run = function()
		local SET = { imageW = 64, imageH = 64, tiles = { a = { col = 0, row = 0 } } }
		local realGet = Tileset.Get
		Tileset.Get = function(n) return n == "fixture" and SET or nil end

		-- 64x64 room; edge 1 runs (0,0)->(64,0), so its four 16px cells are
		-- cu 0..3 and a split at x=32 falls exactly on the cu1/cu2 boundary.
		local d = SectorDocument.new("SplitWall")
		local s = d:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		-- A second, untouched sector: nothing of its paint may move.
		local other = d:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,128}, {64,128}, {64,192}, {0,192} } })
		for cu = 0, 3 do
			d:PaintWallTile(s, nil, 1, "mid", cu, 0, { set = "fixture", tile = "a" })
		end
		d:PaintWallTile(s, nil, 2, "mid", 0, 0, { set = "fixture", tile = "a" })
		d:PaintWallTile(other, nil, 1, "mid", 3, 0, { set = "fixture", tile = "a" })
		local total = #d:WallTiles()

		d:SplitEdge(s, 1, 32, 0)
		check(#d:WallTiles() == total, "splitwall: splitting an edge neither loses nor duplicates painted cells")

		-- Cells before the split point stay exactly where they were.
		check(d:GetWallTile(s, nil, 1, "mid", 0, 0) ~= nil and d:GetWallTile(s, nil, 1, "mid", 1, 0) ~= nil,
			"splitwall: cells before the split stay on the original edge at the same cu")
		-- Cells past it move onto the new half with cu rebased to its origin.
		check(d:GetWallTile(s, nil, 2, "mid", 0, 0) ~= nil,
			"splitwall: the first cell past the split becomes cu 0 of the NEW edge")
		check(d:GetWallTile(s, nil, 2, "mid", 1, 0) ~= nil,
			"splitwall: the second cell past the split rebases to cu 1, keeping their spacing")
		check(d:GetWallTile(s, nil, 1, "mid", 2, 0) == nil and d:GetWallTile(s, nil, 1, "mid", 3, 0) == nil,
			"splitwall: nothing is left behind on the original edge past the split")
		-- Every LATER edge shifts up by one — the bug this whole function exists
		-- to prevent.
		check(d:GetWallTile(s, nil, 3, "mid", 0, 0) ~= nil,
			"splitwall: art on a later edge follows its edge's renumbering (edge 2 -> 3)")
		check(d:GetWallTile(s, nil, 2, "mid", 0, 0).cu == 0,
			"splitwall: the shifted cell did not also land on the split edge's new half")
		-- And a different sector's loop is untouched.
		check(d:GetWallTile(other, nil, 1, "mid", 3, 0) ~= nil,
			"splitwall: another sector's painted walls are not renumbered")

		-- A split that does NOT land on a cell boundary rounds — art can shift
		-- by up to half a cell, which is inherent (the new edge's grid genuinely
		-- starts elsewhere) and far better than pointing at the wrong wall.
		local r = SectorDocument.new("SplitRound")
		local rs = r:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		r:PaintWallTile(rs, nil, 1, "mid", 2, 0, { set = "fixture", tile = "a" })  -- spans u 32..48
		r:SplitEdge(rs, 1, 24, 0)  -- splitU 24, mid-cell
		check(r:GetWallTile(rs, nil, 2, "mid", 1, 0) ~= nil,
			"splitwall: an off-grid split rebases by rounding, landing the cell on the nearest new cell")

		-- A cell whose tileset is unknown cannot be measured, so it stays put
		-- rather than being rebased against a guessed cell size.
		local u = SectorDocument.new("SplitUnknown")
		local us = u:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		u:PaintWallTile(us, nil, 1, "mid", 3, 0, { set = "gone", tile = "a" })
		u:SplitEdge(us, 1, 32, 0)
		check(u:GetWallTile(us, nil, 1, "mid", 3, 0) ~= nil,
			"splitwall: a cell whose tileset is missing stays put instead of being rebased on a guess")

		-- Splitting a wall with nothing painted on it must still work.
		local e = SectorDocument.new("SplitEmpty")
		local es = e:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		local okEmpty = pcall(function() e:SplitEdge(es, 1, 32, 0) end)
		check(okEmpty, "splitwall: splitting an unpainted edge is unaffected by the renumbering pass")

		Tileset.Get = realGet
	end
	run()
end

-- ============================================================
-- Scanline cell coverage (surface painting, stage 3): SectorTopDown's raster
-- blits painted cells as a SOURCE SWAP over the trapezoid span it already
-- computed for the floor, walking that span in cell-sized runs via
-- Tileset.CellRange. The property that has to hold is exact tiling: iterating
-- the returned range and clamping each cell to the span must cover every pixel
-- ONCE — a gap shows as an unpainted seam, an overlap as a doubled edge texel.
-- This is the actual function the raster calls, not a replica of it.
-- ============================================================
do
	local run = function()
		local S16 = { imageW = 64, imageH = 64, tiles = { t = { col = 0, row = 0 } } }
		local S32 = { imageW = 64, imageH = 64, tileW = 32, tileH = 32,
			tiles = { t = { col = 0, row = 0 } } }

		-- Exhaustive coverage check over many spans and both tile sizes,
		-- including spans that start and end mid-cell and spans crossing zero.
		local function coversExactly(set, a, b)
			local cw = Tileset.TileSize(set)
			local seen = {}
			local cxA, cxB = Tileset.CellRange(set, a, b)
			for cx = cxA, cxB do
				local cellX0 = cx * cw
				local runA = math.max(cellX0, a)
				local runB = math.min(cellX0 + cw - 1, b)
				for px = runA, runB do
					if seen[px] then return false, "doubled pixel " .. px end
					seen[px] = true
				end
			end
			for px = a, b do
				if not seen[px] then return false, "gap at pixel " .. px end
			end
			return true
		end

		local allOk, firstErr = true, nil
		for _, set in ipairs({ S16, S32 }) do
			for a = -40, 40 do
				for len = 0, 40 do
					local ok, err = coversExactly(set, a, a + len)
					if not ok and allOk then
						allOk, firstErr = false, string.format("a=%d len=%d: %s", a, len, err)
					end
				end
			end
		end
		check(allOk, "scanline: cell runs tile a span exactly — no gaps, no doubled pixels"
			.. (firstErr and (" [" .. firstErr .. "]") or ""))

		-- Concrete boundary cases, so a wholesale regression can't hide behind
		-- the sweep above passing vacuously.
		local a1, b1 = Tileset.CellRange(S16, 0, 15)
		check(a1 == 0 and b1 == 0, "scanline: a span inside one cell yields exactly that cell")
		a1, b1 = Tileset.CellRange(S16, 0, 16)
		check(a1 == 0 and b1 == 1, "scanline: a span reaching the next cell's first px includes it")
		a1, b1 = Tileset.CellRange(S16, 15, 16)
		check(a1 == 0 and b1 == 1, "scanline: a span straddling a cell boundary yields both cells")
		a1, b1 = Tileset.CellRange(S16, -1, -1)
		check(a1 == -1 and b1 == -1, "scanline: negative world px map to negative cells")
		a1, b1 = Tileset.CellRange(S32, 0, 63)
		check(a1 == 0 and b1 == 1, "scanline: a 32px tileset halves the cell count over the same span")

		-- Viewport culling for the editor's painted-cell layer. The edit camera
		-- is TOP-LEFT anchored, and assuming a centered one culls everything
		-- past the middle of the screen while still drawing the top-left corner
		-- correctly — a shipped bug (2026-08-11), reported as "tiles only render
		-- in the top-left to the middle". These pin the convention.
		local vx0, vy0, vx1, vy1 = SectorEditPicking2D.ViewBounds(0, 0, 1, 960, 540)
		check(vx0 == 0 and vy0 == 0 and vx1 == 960 and vy1 == 540,
			"viewbounds: at origin/zoom 1 the visible rect is the whole canvas, anchored at the camera")
		vx0, vy0, vx1, vy1 = SectorEditPicking2D.ViewBounds(100, 50, 2, 960, 540)
		check(vx0 == 100 and vy0 == 50, "viewbounds: the rect STARTS at the camera, not centered on it")
		check(vx1 == 100 + 480 and vy1 == 50 + 270, "viewbounds: the rect extends one full viewport forward")
		-- The corner round-trip: screen (0,0) and (W,H) must map to the rect's
		-- corners, which is the property the cull actually depends on.
		local wx, wy = SectorEditPicking2D.ScreenToWorld(100, 50, 2, 0, 0)
		check(wx == vx0 and wy == vy0, "viewbounds: screen top-left maps to the rect's min corner")
		wx, wy = SectorEditPicking2D.ScreenToWorld(100, 50, 2, 960, 540)
		check(wx == vx1 and wy == vy1, "viewbounds: screen bottom-right maps to the rect's max corner")
		-- A cell at the far bottom-right of the view must survive the cull.
		local farX, farY = vx1 - 8, vy1 - 8
		check(farX >= vx0 and farX <= vx1 and farY >= vy0 and farY <= vy1,
			"viewbounds: a cell near the bottom-right of the view is inside the cull rect")

		-- CellRange and CellBounds must agree — the raster derives each run's
		-- x0 from CellBounds and its index from CellRange, so a disagreement
		-- would offset the art by a cell.
		local agree = true
		for cx = -4, 8 do
			local x0 = Tileset.CellBounds(S16, cx, 0)
			local ra = Tileset.CellRange(S16, x0, x0)
			if ra ~= cx then agree = false end
		end
		check(agree, "scanline: CellRange and CellBounds agree on which cell a world px belongs to")
	end
	run()
end

-- ============================================================
-- Paint-decision composition (surface painting, stage 2): the rule
-- SectorEditOverlay._paintCell applies — resolve the cell, take the sector
-- under its CENTER, then paint/erase — exercised against the same modules the
-- overlay composes. The overlay itself is Roblox UI and stays untested (as with
-- every other editor UI module); what is worth pinning is that these pieces
-- compose to the intended clipping and no-op behavior, which is where a real
-- bug would actually live.
-- ============================================================
do
	local run = function()
		local SET16 = { imageW = 64, imageH = 64, tiles = { t = { col = 0, row = 0 } } }
		local SET32 = { imageW = 64, imageH = 64, tileW = 32, tileH = 32,
			tiles = { t = { col = 0, row = 0 } } }

		local d = SectorDocument.new("Paint")
		-- One 64x64 room at the origin; everything outside it is void.
		local sid = d:Sector({
			floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
			points = { {0,0}, {64,0}, {64,64}, {0,64} },
		})

		-- The overlay's rule, replicated exactly.
		local function paintAt(set, wx, wy, erase)
			local cx, cy = Tileset.WorldToCell(set, wx, wy)
			local ccx, ccy = Tileset.CellCenter(set, cx, cy)
			local sector = SectorEditPicking2D.SectorAt(d, ccx, ccy)
			if not sector then return false, nil end
			if erase then return d:EraseFloorTile(sector, cx, cy), sector end
			d:PaintFloorTile(sector, cx, cy, { set = "s", tile = "t" })
			return true, sector
		end

		-- Inside the room: paints, and lands in the cell the click was in.
		local ok, sector = paintAt(SET16, 20, 20)
		check(ok and sector == sid, "paint: a click inside a sector paints into that sector")
		check(d:GetFloorTile(sid, 1, 1) ~= nil, "paint: (20,20) at 16px lands in cell (1,1)")

		-- Outside the room: clipped, nothing painted.
		local before = #d:FloorTiles()
		ok = paintAt(SET16, 200, 200)
		check(not ok, "paint: a click over void paints nothing")
		check(#d:FloorTiles() == before, "paint: a clipped click leaves the document untouched")

		-- Center-based ownership: a click just INSIDE the room but in a cell
		-- whose center falls outside is rejected, and vice versa. This is the
		-- property that makes a cell's owner stable no matter where in the cell
		-- you click — clicking anywhere in a cell must agree.
		local a1 = select(2, paintAt(SET16, 33, 33))
		local a2 = select(2, paintAt(SET16, 46, 46))
		check(a1 == a2 and a1 == sid,
			"paint: two clicks in the same cell resolve to the same owning sector")
		check(#d:FloorTiles() == before + 1,
			"paint: two clicks in one cell produce ONE record, not two")

		-- A cell straddling the boundary: center at (72,8) is outside the room.
		ok = paintAt(SET16, 66, 8)
		check(not ok, "paint: a cell whose CENTER is outside the sector is not painted")

		-- Erase only reports a change when something was there.
		local erased = paintAt(SET16, 20, 20, true)
		check(erased, "paint: erasing a painted cell reports a change")
		erased = paintAt(SET16, 20, 20, true)
		check(not erased, "paint: erasing an already-empty cell reports no change")

		-- Non-default tile size: the same world point resolves to a different
		-- cell, so the tileset's own size drives the grid (not the editor's
		-- _gridSize preference).
		local c16x = Tileset.WorldToCell(SET16, 40, 40)
		local c32x = Tileset.WorldToCell(SET32, 40, 40)
		check(c16x == 2 and c32x == 1, "paint: cell resolution follows the TILESET's tile size")
		ok, sector = paintAt(SET32, 40, 40)
		check(ok and d:GetFloorTile(sector, 1, 1) ~= nil,
			"paint: a 32px tileset paints a 32px cell in the same sector")
	end
	run()
end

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

-- Flat-entity read accessors (editor Phase 11): mirror Vertices()/Sectors()/
-- SectorOrder() for objects/emitters/interactables/exits/decals — live
-- tables, no defensive copy, so a mutation via Set* is visible without
-- re-fetching. External picking code (SectorEditPicking2D's NearestFlat,
-- SectorPicking3D's entity ray-test) reads these directly.
check(doc4:Objects()[objId].type == "test_object", "document: Objects() exposes the live object store")
check(doc4:Emitters()[next(doc4:Emitters())].radius == 4, "document: Emitters() exposes the live emitter store")
check(doc4:Interactables()[next(doc4:Interactables())].dialogue[1] == "hi",
	"document: Interactables() exposes the live interactable store")
check(doc4:Exits()[next(doc4:Exits())].targetMap == "Other", "document: Exits() exposes the live exit store")
check(doc4:Decals()[next(doc4:Decals())].tex == "d", "document: Decals() exposes the live decal store")
doc4:SetObject(objId, { x = 99, y = 99 })
check(doc4:Objects()[objId].x == 99, "document: Objects() reflects a SetObject mutation without re-fetching")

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
do
	-- Frame-wrapped (see the register-ceiling note at the SectorAcoustics
	-- banner): this section declares ~29 top-level locals, and chunk-level
	-- locals are never freed before end-of-chunk. Moving it into a function
	-- body gives it a fresh register frame and hands those registers back to
	-- the rest of the file — which is what made room for the surface-tile
	-- sections without any of them having to be squeezed.
	local run = function()

		-- Floor decal, no rotation: a 16x16 quad centered at (32,32) on floorZ 0.
		local docD = SectorDocument.new("DocDecal")
		local secD = docD:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		docD:AddDecal({ surface = "floor", sectorId = secD, x = 32, y = 32, width = 16, height = 16, tex = "d" })
		local mapD = SectorMap.new(docD:Compile())
		local qFloor = SectorGeometry.DecalQuad(mapD, mapD.data.decals[1])
		check(qFloor ~= nil, "decal geometry: floor decal resolves")
		check(math.abs(qFloor.corners[1][1] - 40) < 0.01 and math.abs(qFloor.corners[1][2] - 40) < 0.01
			and qFloor.corners[1][3] == 0, "decal geometry: floor decal corner 1 at (40,40,floorZ=0)")
		check(math.abs(qFloor.corners[3][1] - 24) < 0.01 and math.abs(qFloor.corners[3][2] - 24) < 0.01,
			"decal geometry: floor decal corner 3 at (24,24)")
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
		check(math.abs(qRot.corners[1][1] - 24) < 0.01 and math.abs(qRot.corners[1][2] - 40) < 0.01,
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
		-- Center of this quad (u=8,width=16 -> center u=16; v=2,height=8,floorZ=0 ->
		-- center z=6): corner 1 = center + (hw,hh) = (u=24, z=10), the image's
		-- top-right (near the ceiling, per the shared v-fix; near u1, per the u-fix).
		check(math.abs(qWall.corners[1][1] - 24) < 0.01 and qWall.corners[1][3] == 10,
			"decal geometry: wall decal corner 1 at (u=24, z=10) — top-right of the quad")
		check(math.abs(qWall.corners[2][1] - 8) < 0.01 and qWall.corners[2][3] == 10
			and math.abs(qWall.corners[3][1] - 8) < 0.01 and qWall.corners[3][3] == 2,
			"decal geometry: wall decal spans u=8..24, z=2..10")
		check(qWall.normal[1] == 0 and qWall.normal[2] == 0 and qWall.normal[3] == -1,
			"decal geometry: wall decal normal matches the wall-quad convention")

		-- Wall decal, rotated 90 degrees: a SEPARATE square (16x16, unlike the
		-- 16x8 rectangle above) fixture, so a 90-degree turn cleanly cycles corner 1
		-- to the UNROTATED corner 2's position, exactly the same "square rotation"
		-- property the floor-decal rotation test above already exercises — a
		-- rectangular decal's corners don't map onto each other's ORIGINAL positions
		-- under a 90-degree turn (its footprint's u/v extents swap instead), so a
		-- square keeps this assertion simple and directly comparable to the floor
		-- case. Confirms rotation turns the image within the wall's own (u = along
		-- edge, v = world height) plane, the same 2-D-rotation code path as
		-- floor/ceiling, just in this different local basis.
		local docWR = SectorDocument.new("DocDecalWallRot")
		local secWR = docWR:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
		docWR:AddDecal({ surface = "wall", sectorId = secWR, edgePos = 1, u = 8, v = 2, width = 16, height = 16, tex = "d" })
		local mapWUnrot = SectorMap.new(docWR:Compile())
		local qWallUnrot = SectorGeometry.DecalQuad(mapWUnrot, mapWUnrot.data.decals[1])
		check(math.abs(qWallUnrot.corners[2][1] - 8) < 0.01 and math.abs(qWallUnrot.corners[2][3] - 18) < 0.01,
			"decal geometry: wall-decal-rotation fixture's unrotated corner 2 is at (u=8, z=18) — the target position below")

		docWR:SetDecal(next(docWR:Decals()), { rotation = 90 })
		local mapWRot = SectorMap.new(docWR:Compile())
		local qWallRot = SectorGeometry.DecalQuad(mapWRot, mapWRot.data.decals[1])
		check(math.abs(qWallRot.corners[1][1] - 8) < 0.01 and math.abs(qWallRot.corners[1][3] - 18) < 0.01,
			"decal geometry: a 90-degree wall-decal rotation cycles corner 1 to corner 2's original position (u=8, z=18)")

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

	end
	run()
end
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
-- SectorEditPicking2D.NearestFlat/NearestDecal/DecalPosition (editor Phase
-- 13, broadened): generic point-entity picking for objects/emitters/
-- interactables/exits and BOTH decal surfaces — the same mechanism
-- NearestVertex is now a thin wrapper over.
-- ============================================================
-- Scoped in a do-block (not flat top-level like this region originally was)
-- per the established 200-local-register-ceiling convention — the extra
-- locals this broadened NearestDecal/DecalPosition coverage needed tipped
-- the previously-flat section over the limit.
do
	local docE = SectorDocument.new("DocEntityPicking")
	local secE = docE:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {128,0}, {128,128}, {0,128} } })
	local objE = docE:AddObject({ type = "test_object", x = 20, y = 20 })
	docE:AddEmitter({ x = 100, y = 100, radius = 4, intensity = 0.5 })
	local floorDecalE = docE:AddDecal({ surface = "floor", sectorId = secE, x = 64, y = 10, width = 8, height = 8, tex = "d" })
	-- Edge 1 is (0,0)->(128,0); u=8,width=8 centers this decal's icon at (12,0).
	local wallDecalE = docE:AddDecal({ surface = "wall", sectorId = secE, edgePos = 1, u = 8, v = 2, width = 8, height = 8, tex = "d" })

	local foundObj, objDist = SectorEditPicking2D.NearestFlat(docE:Objects(), 21, 21, 5)
	check(foundObj == objE and math.abs(objDist - math.sqrt(2)) < 0.001,
		"picking2d: NearestFlat finds the object within tolerance")
	check(SectorEditPicking2D.NearestFlat(docE:Objects(), 21, 21, 0.5) == nil,
		"picking2d: NearestFlat finds nothing outside tolerance")
	local foundEmitter = SectorEditPicking2D.NearestFlat(docE:Emitters(), 100, 100, 1)
	check(foundEmitter ~= nil, "picking2d: NearestFlat finds the emitter at its exact position")

	local foundFloorDecal = SectorEditPicking2D.NearestDecal(docE, 64, 11, 5)
	check(foundFloorDecal == floorDecalE, "picking2d: NearestDecal finds the floor decal")
	local foundWallDecal = SectorEditPicking2D.NearestDecal(docE, 12, 1, 5)
	check(foundWallDecal == wallDecalE,
		"picking2d: NearestDecal ALSO finds the wall decal now, at its resolved edge-center icon position")
	check(SectorEditPicking2D.NearestDecal(docE, 64, 64, 5) == nil,
		"picking2d: NearestDecal finds nothing far from every decal")

	local ux, uy = SectorEditPicking2D.DecalPosition(docE, docE:GetDecal(floorDecalE))
	check(ux == 64 and uy == 10, "decalposition: a floor decal passes its own x,y through unchanged")
	local wx, wy = SectorEditPicking2D.DecalPosition(docE, docE:GetDecal(wallDecalE))
	check(math.abs(wx - 12) < 0.001 and math.abs(wy - 0) < 0.001,
		"decalposition: a wall decal (edge 1, u=8, width=8) resolves to its quad's center (12,0)")
end

-- ============================================================
-- SectorDocument.SplitEdge / CanRemoveVertex, SectorEditPicking2D.ClosestPointOnEdge
-- (level-editor creation tooling): the primitives a "split this wall" UI
-- action needs — insert a new vertex exactly on an edge, splitting it into
-- two half-edges that both keep the original's texture, without corrupting
-- vertex-ref bookkeeping or requiring special-case handling at the wrap
-- (last edge -> first vertex) boundary.
-- ============================================================
local docSE = SectorDocument.new("DocSplitEdge")
local secSE = docSE:Sector({
	floorZ = 0, ceilZ = 16, wallTex = "base",
	points = { {0,0}, {64,0}, {64,64}, {0,64} },
})
-- Deterministic ids: secSE == 1, then vertices 2 (0,0), 3 (64,0), 4 (64,64), 5 (0,64).
docSE:SetEdgeTexture(secSE, 1, "wall", "special")
local origV3Refs = docSE:VertexRefs(3)
check(origV3Refs[1].pos == 2, "splitedge: vertex 3 (64,0) starts at loop pos 2 (sanity baseline)")

local newV1 = docSE:SplitEdge(secSE, 1, 32, 0)
local loopAfter1 = docSE:GetSector(secSE).loop
check(#loopAfter1 == 5 and loopAfter1[2] == newV1, "splitedge: new vertex inserted right after edgePos in the loop array")
local nvx, nvy = docSE:GetVertex(newV1)
check(nvx == 32 and nvy == 0, "splitedge: new vertex lands at the exact (x,y) passed in")
check(docSE:VertexRefs(3)[1].pos == 3,
	"splitedge: an existing vertex-ref past the split point is renumbered (2 -> 3)")
local secAfter1 = docSE:GetSector(secSE)
check(type(secAfter1.edgeOverrides[1]) == "table" and secAfter1.edgeOverrides[1].wallTex == "special",
	"splitedge: the first half-edge keeps the original edge's texture override")
check(type(secAfter1.edgeOverrides[2]) == "table" and secAfter1.edgeOverrides[2].wallTex == "special",
	"splitedge: the second half-edge ALSO inherits the original edge's texture override")
check(not docSE:CanRemoveVertex(newV1), "splitedge: the freshly-split-in vertex is in use, not removable")

-- Wrap-around: after the first split the loop has 5 entries, so the true
-- wrap edge (last vertex -> first vertex) is now edgePos 5, not 4.
local newV2 = docSE:SplitEdge(secSE, 5, 0, 32)
local loopAfter2 = docSE:GetSector(secSE).loop
check(#loopAfter2 == 6 and loopAfter2[6] == newV2 and loopAfter2[5] == 5,
	"splitedge: a split at the wrap edge (last->first) appends the new vertex at the very end, no shift needed")

local okCompile, mapOrErr = pcall(function() return SectorMap.new(docSE:Compile()) end)
check(okCompile, "splitedge: the post-split document still compiles cleanly: " .. tostring(mapOrErr))

local orphanV = docSE:AddVertex(999, 999)
check(docSE:CanRemoveVertex(orphanV), "splitedge: a freshly-AddVertex'd orphan has no refs and is removable")
docSE:RemoveVertex(orphanV)  -- would hard-error if CanRemoveVertex were wrong; asserts the guard's truthfulness end-to-end

-- Vertex-coordinate rounding: every vertex in this engine is conventionally
-- a whole world pixel (hand-authored maps are always integers, and the 2-D
-- top-down rasterizer's EditableImage buffer allocation breaks outright on
-- a non-integer map bounds) — but the level editor's mouse-to-world
-- conversion produces arbitrary floats. AddVertex/MoveVertex/SplitEdge/
-- :Sector() all round through roundPx so a fractional editor-placed vertex
-- can never reach the document.
do
	local roundV = docSE:AddVertex(10.4, 20.6)
	local rx, ry = docSE:GetVertex(roundV)
	check(rx == 10 and ry == 21, "rounding: AddVertex rounds fractional coordinates to the nearest whole pixel")
	docSE:MoveVertex(roundV, 5.5, 5.4)
	local mx, my = docSE:GetVertex(roundV)
	check(mx == 6 and my == 5, "rounding: MoveVertex rounds fractional coordinates to the nearest whole pixel")
	docSE:RemoveVertex(roundV)

	local docRound = SectorDocument.new("Rounding")
	local secRound = docRound:Sector({ floorZ = 0, ceilZ = 16, points = { {0.4, 0.6}, {100,0}, {100,100}, {0,100} } })
	local loopRound = docRound:GetSector(secRound).loop
	local frx, fry = docRound:GetVertex(loopRound[1])
	check(frx == 0 and fry == 1, "rounding: :Sector() rounds fractional authored points through internVertex")

	local newVidRound = docRound:SplitEdge(secRound, 1, 50.4, 0.6)
	local srx, sry = docRound:GetVertex(newVidRound)
	check(srx == 50 and sry == 1, "rounding: SplitEdge rounds a fractional split position")
end

local cpx, cpy = SectorEditPicking2D.ClosestPointOnEdge(docSE, secSE, nil, 1, 16, 5)
check(math.abs(cpx - 16) < 0.001 and math.abs(cpy - 0) < 0.001,
	"closestpointonedge: an interior point projects straight onto the edge")
local ccx, ccy = SectorEditPicking2D.ClosestPointOnEdge(docSE, secSE, nil, 1, -10, 5)
check(math.abs(ccx - 0) < 0.001 and math.abs(ccy - 0) < 0.001,
	"closestpointonedge: a point past the segment's start clamps to that endpoint")

-- EdgeProjection (level-editor wall-decal creation): the "u" world-px
-- distance along an edge that a wall decal's def needs, scoped in its own
-- do-block per the established 200-local-register ceiling.
do
	local docEP = SectorDocument.new("DocEdgeProjection")
	local secEP = docEP:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
	-- Deterministic ids: secEP == 1, vertices 2 (0,0), 3 (64,0), 4 (64,64), 5 (0,64).
	local uMid, lenMid = SectorEditPicking2D.EdgeProjection(docEP, secEP, nil, 1, 32, 5)
	check(math.abs(uMid - 32) < 0.001 and math.abs(lenMid - 64) < 0.001,
		"edgeprojection: a point above the middle of a horizontal edge projects to u=32 of a 64-long edge")
	local uStart = SectorEditPicking2D.EdgeProjection(docEP, secEP, nil, 1, -10, 5)
	check(math.abs(uStart - 0) < 0.001, "edgeprojection: a point past the edge's start clamps to u=0")
	local uEnd = SectorEditPicking2D.EdgeProjection(docEP, secEP, nil, 1, 90, 5)
	check(math.abs(uEnd - 64) < 0.001, "edgeprojection: a point past the edge's end clamps to u=edgeLength")
	-- Edge 2 (vertex 3 (64,0) -> vertex 4 (64,64)) is vertical.
	local uVert, lenVert = SectorEditPicking2D.EdgeProjection(docEP, secEP, nil, 2, 70, 40)
	check(math.abs(uVert - 40) < 0.001 and math.abs(lenVert - 64) < 0.001,
		"edgeprojection: a vertical edge projects along its own y-span correctly")
end

-- ============================================================
-- Map integrity: invariants every SHIPPED map must satisfy, checked against
-- the maps themselves rather than against hard-coded coordinates. These
-- replace the per-map magic-number fixtures that silently went stale when
-- SectorFlat (681ed66) and SectorGauntlet (e7c7d79) were re-authored in the
-- level editor — the point of a shipped-map test is to catch a map that is
-- BROKEN, not one that merely changed.
--
-- The spawn check is not hypothetical: SectorGauntlet shipped with a spawn at
-- (96, 96) that its re-authored pillar had grown over, so entering the map
-- (including through SectorStep's east exit) put the player in the void.
--
-- Wrapper form per the register-ceiling note below.
-- ============================================================
do
	local run = function()
	local shipped = {
		{ name = "SectorFlat", map = flat, data = FlatData },
		{ name = "SectorStep", map = step, data = StepData },
		{ name = "SectorGauntlet", map = g, data = GauntletData },
	}
	local byName = {}
	for _, m in ipairs(shipped) do byName[m.name] = m end

	for _, m in ipairs(shipped) do
		-- A spawn in the void leaves the player ungrounded with no sector.
		check(m.map:GetSectorAt(m.data.spawnX, m.data.spawnY) ~= nil,
			m.name .. ": declared spawn resolves to a sector")
		-- Every exit must name a real map AND land inside it.
		for i, e in ipairs(m.data.exits or {}) do
			local dest = byName[e.targetMap]
			check(dest ~= nil,
				string.format("%s: exit %d targets a known map (%s)", m.name, i, tostring(e.targetMap)))
			if dest and e.spawnX then
				check(dest.map:GetSectorAt(e.spawnX, e.spawnY or 0) ~= nil,
					string.format("%s: exit %d lands inside %s", m.name, i, e.targetMap))
			end
		end
		-- GetHeightsAt must agree with the sector record it resolves through.
		local si = m.map:GetSectorAt(m.data.spawnX, m.data.spawnY)
		if si then
			local fz, cz = m.map:GetHeightsAt(m.data.spawnX, m.data.spawnY)
			local sec = m.map.sectors[si]
			check(fz == sec.floorZ and cz == sec.ceilZ,
				m.name .. ": GetHeightsAt agrees with the resolved sector record")
		end
	end
	end
	run()
end

-- ============================================================
-- Shipped-map structural invariants: properties that must hold for ANY valid
-- map, derived from the map's own authored geometry instead of hard-coded per
-- map. These replace a set of magic-number fixtures (44 linedefs, 930304 px²,
-- 49 wall quads, ...) that were correct when written and became noise the
-- moment SectorFlat and SectorGauntlet were re-authored in the level editor —
-- they reported "the map changed", which is not a bug, while a genuinely
-- broken weld or triangulation would look exactly the same.
--
-- Each rule below is an independent restatement of an engine contract, not a
-- copy of the implementation, so a real defect still fails loudly:
--   welder     every portal fuses TWO directed loop edges into ONE linedef
--   wall quads one per solid face, plus one per portal step in floor or ceiling
--   area       triangulated and trapezoid areas both equal the shoelace area
--              of (outer loop minus holes) — a bad bridge or ear shows up here
-- ============================================================
do
	local run = function()
	local function polyArea(pts)
		local s, n = 0, #pts
		for i = 1, n do
			local a, b = pts[i], pts[i % n + 1]
			s += a[1] * b[2] - b[1] * a[2]
		end
		return math.abs(s) / 2
	end

	for _, entry in ipairs({
		{ name = "SectorFlat", map = flat, data = FlatData },
		{ name = "SectorStep", map = step, data = StepData },
		{ name = "SectorGauntlet", map = g, data = GauntletData },
	}) do
		local name, m, doc = entry.name, entry.map, entry.data._document
		local geo = SectorGeometry.Build(m)
		local sd = m.sidedefs

		-- Linedef sanity, then the two counting rules.
		local portals, oneSided, floorSteps, ceilSteps, structural = 0, 0, 0, 0, 0
		for _, L in ipairs(m.lines) do
			local fs = sd[L.front] and sd[L.front].sector
			local bs = L.back and sd[L.back] and sd[L.back].sector
			if not fs or (L.back and not bs) or L.twoSided ~= (L.back ~= nil)
				or (bs and bs == fs) or L.v1 > #m.vertices or L.v2 > #m.vertices then
				structural += 1
			end
			if L.twoSided then
				portals += 1
				local f, b = m.sectors[fs], m.sectors[bs]
				if f.floorZ ~= b.floorZ then floorSteps += 1 end
				if f.ceilZ ~= b.ceilZ then ceilSteps += 1 end
			else
				oneSided += 1
			end
		end
		check(structural == 0, name .. ": every linedef has valid sidedefs, vertices and twoSided flag")

		local loopEdges = 0
		for _, sid in ipairs(doc:SectorOrder()) do
			local s = doc:GetSector(sid)
			loopEdges += #s.loop
			for _, h in ipairs(s.holes or {}) do loopEdges += #h end
		end
		check(#m.lines == loopEdges - portals,
			string.format("%s: linedef count obeys the weld rule (%d loop edges - %d portals)",
				name, loopEdges, portals))
		check(#geo.walls == oneSided + floorSteps + ceilSteps,
			string.format("%s: wall quads = %d solid + %d floor steps + %d ceiling steps",
				name, oneSided, floorSteps, ceilSteps))

		-- Areas, per sector, against an independent shoelace of the document loops.
		local triBad, trapBad = 0, 0
		for si, sid in ipairs(doc:SectorOrder()) do
			local s = doc:GetSector(sid)
			local function pts(loop)
				local o = {}
				for _, vid in ipairs(loop) do
					local vx, vy = doc:GetVertex(vid)
					o[#o + 1] = { vx, vy }
				end
				return o
			end
			local expected = polyArea(pts(s.loop))
			for _, h in ipairs(s.holes or {}) do expected -= polyArea(pts(h)) end

			local triSum = 0
			for _, t in ipairs(geo.sectors[si].tris) do
				triSum += math.abs((t[3] - t[1]) * (t[6] - t[2]) - (t[4] - t[2]) * (t[5] - t[1])) / 2
			end
			if math.abs(triSum - expected) > 1 then triBad += 1 end

			local trapSum = 0
			for _, tz in ipairs(SectorGeometry.Trapezoids(m, si)) do
				trapSum += ((tz.xT1 - tz.xT0) + (tz.xB1 - tz.xB0)) * 0.5 * (tz.y1 - tz.y0)
			end
			if math.abs(trapSum - expected) > 1 then trapBad += 1 end
		end
		check(triBad == 0, name .. ": every sector triangulates to its exact polygon area")
		check(trapBad == 0, name .. ": every sector's trapezoids sum to its exact polygon area")
	end
	end
	run()
end

-- ============================================================
-- GameStateMachine transition contract. Not a sector module, but pure and
-- inlined by the harness for exactly this reason: the failure it guards against
-- is silent. Enter() must validate the destination BEFORE exiting the current
-- state, or an unknown name tears down the running state and leaves nothing to
-- drive onUpdate — a frozen client with no error. Two live paths can supply an
-- unregistered name: ForceStateTransition (server-supplied string) and the
-- Studio-only "editing" state.
-- ============================================================
do
	local run = function()
	local log = {}
	local function state(tag)
		return {
			onEnter = function(data) log[#log + 1] = tag .. ":enter:" .. tostring(data) end,
			onExit  = function() log[#log + 1] = tag .. ":exit" end,
			onUpdate = function(dt) log[#log + 1] = tag .. ":update:" .. tostring(dt) end,
		}
	end

	local sm = GameStateMachine.new()
	sm:Register("a", state("a"))
	sm:Register("b", state("b"))

	-- First Enter: no current state, so nothing may be exited.
	check(sm:Enter("a") == true, "statemachine: entering a registered state returns true")
	check(#log == 1 and log[1] == "a:enter:nil", "statemachine: first Enter fires onEnter only, no onExit")

	-- Valid transition: onExit of the old state strictly before onEnter of the new.
	log = {}
	check(sm:Enter("b", "payload") == true, "statemachine: a second valid transition returns true")
	check(log[1] == "a:exit" and log[2] == "b:enter:payload",
		"statemachine: onExit runs before onEnter, and data reaches onEnter")

	-- The regression under test: an unknown name must change NOTHING.
	log = {}
	check(sm:Enter("nonexistent") == false, "statemachine: an unregistered state returns false")
	check(#log == 0, "statemachine: a rejected transition fires no callback at all")
	check(sm:GetCurrent() == "b", "statemachine: a rejected transition leaves the current state intact")

	-- And the machine must still be alive afterwards — this is the actual
	-- user-visible symptom the old contract produced (a frozen client).
	sm:Update(0.25)
	check(#log == 1 and log[1] == "b:update:0.25",
		"statemachine: Update still drives the old state after a rejected transition")

	-- A state may register only some callbacks.
	local partial = GameStateMachine.new()
	partial:Register("bare", {})
	check(partial:Enter("bare") == true, "statemachine: a state with no callbacks is still enterable")
	partial:Update(0.1)
	check(partial:GetCurrent() == "bare", "statemachine: Update on a callback-less state is a no-op")
	end
	run()
end

-- SectorMap:NearestSectorPoint — the spawn-recovery helper behind the warning
-- GameManager prints when a map's authored spawn has fallen into the void.
do
	local run = function()
	local doc = SectorDocument.new("DocNearest")
	doc:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {128,0}, {128,128}, {0,128} } })
	local m = SectorMap.new(doc:Compile({ spawnX = 64, spawnY = 64 }))

	local ix, iy = m:NearestSectorPoint(64, 64)
	check(ix == 64 and iy == 64, "nearest: a point already inside a sector is returned unchanged")

	-- 20 px west of the x=0 wall: the ring scan must step back east into the room.
	local ox, oy = m:NearestSectorPoint(-20, 64)
	check(ox ~= nil and m:GetSectorAt(ox, oy) ~= nil, "nearest: a void point resolves to a real sector")
	check(ox ~= nil and math.abs(ox - (-20)) <= 24 and oy == 64,
		"nearest: the recovered point is the near one, not an arbitrary sector")

	-- Far outside with a tight budget: must give up rather than search forever.
	local fx = m:NearestSectorPoint(-5000, -5000, 64)
	check(fx == nil, "nearest: returns nil when nothing is within maxPx")
	end
	run()
end

-- ============================================================
-- SectorAcoustics (spatial audio): pure portal-adjacency / occlusion-ray /
-- reverb-classification math against compiled SectorMaps. Compiled sector
-- indices in every fixture follow :Sector() call order (fresh documents),
-- so index 1 = first-authored room, etc.
--
-- Each region's body lives in a `local run = function() ... end run()`
-- wrapper, NOT a plain do-block: a function body is a SEPARATE compilation
-- unit with its own fresh 200-register frame, costing the enclosing chunk
-- just the one `run` local (freed at the do-block's end). This section
-- originally sat at the very END of the chunk, where the accumulated
-- top-level locals had already consumed the ENTIRE frame — even allocating
-- one `run` local crashed the luau CLI ("Out of local registers"), which is
-- why it now lives mid-file AND keeps the function-frame wrapper. Top-level
-- locals are never freed before end-of-chunk, so the tail of this file has
-- ZERO register headroom: anything appended after the picking3d section
-- must use this wrapper form, and may need to insert earlier like this did.
-- ============================================================

-- Adjacency + depths: three rooms in a row A-B-C (full-height portals at
-- x=128 and x=256) plus an isolated room D that touches nothing.
do
	local run = function()
	local docAc = SectorDocument.new("DocAcoustics")
	docAc:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {128,0}, {128,128}, {0,128} } })     -- A = 1
	docAc:Sector({ floorZ = 0, ceilZ = 16, points = { {128,0}, {256,0}, {256,128}, {128,128} } }) -- B = 2
	docAc:Sector({ floorZ = 0, ceilZ = 16, points = { {256,0}, {384,0}, {384,128}, {256,128} } }) -- C = 3
	docAc:Sector({ floorZ = 0, ceilZ = 16, points = { {0,256}, {128,256}, {128,384}, {0,384} } }) -- D = 4
	local mapAc = SectorMap.new(docAc:Compile())
	local adj = SectorAcoustics.BuildAdjacency(mapAc)
	check(#adj[1] == 1 and adj[1][1].to == 2, "acoustics: room A's only portal edge leads to B")
	check(adj[1][1].openBot == 0 and adj[1][1].openTop == 16,
		"acoustics: the A-B portal opening spans the full shared height 0..16")
	check(math.abs(adj[1][1].cost - 1.5) < 0.001,
		"acoustics: a 16px-tall opening costs 1.5 (1 + (32-16)/32)")
	check(#adj[2] == 2, "acoustics: middle room B has portal edges to both neighbors")
	check(#adj[4] == 0, "acoustics: isolated room D has no portal edges")

	local depths = SectorAcoustics.SectorDepths(adj, 1)
	check(depths[1].cost == 0 and depths[1].hops == 0, "acoustics: the listener's own sector is depth 0")
	check(math.abs(depths[2].cost - 1.5) < 0.001 and depths[2].hops == 1,
		"acoustics: one portal away costs one edge")
	check(math.abs(depths[3].cost - 3.0) < 0.001 and depths[3].hops == 2,
		"acoustics: two portals away accumulates both edge costs")
	check(depths[4] == nil, "acoustics: an isolated room is absent from the depth table")
	end
	run()
end

-- Sealed portal: two rooms whose shared edge has zero opening (A's ceiling
-- meets B's floor at z=12) — the welded two-sided linedef exists, but it is
-- acoustically sealed and must be omitted from the adjacency entirely.
do
	local run = function()
	local docSeal = SectorDocument.new("DocAcousticsSealed")
	docSeal:Sector({ floorZ = 0, ceilZ = 12, points = { {0,0}, {128,0}, {128,128}, {0,128} } })
	docSeal:Sector({ floorZ = 12, ceilZ = 24, points = { {128,0}, {256,0}, {256,128}, {128,128} } })
	local mapSeal = SectorMap.new(docSeal:Compile())
	local adjSeal = SectorAcoustics.BuildAdjacency(mapSeal)
	check(#adjSeal[1] == 0 and #adjSeal[2] == 0,
		"acoustics: a zero-height shared opening is acoustically sealed (no adjacency edge)")
	end
	run()
end

-- Occlusion ray: same A-B-C-D layout rebuilt (fresh doc keeps each block's
-- register footprint small).
do
	local run = function()
	local docRay = SectorDocument.new("DocAcousticsRay")
	docRay:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {128,0}, {128,128}, {0,128} } })
	docRay:Sector({ floorZ = 0, ceilZ = 16, points = { {128,0}, {256,0}, {256,128}, {128,128} } })
	docRay:Sector({ floorZ = 0, ceilZ = 16, points = { {256,0}, {384,0}, {384,128}, {256,128} } })
	docRay:Sector({ floorZ = 0, ceilZ = 16, points = { {0,256}, {128,256}, {128,384}, {0,384} } })
	local mapRay = SectorMap.new(docRay:Compile())

	local s1, p1 = SectorAcoustics.OcclusionRay(mapRay, 64, 64, 8, 100, 64, 8)
	check(s1 == 0 and p1 == 0, "acoustics: a same-room ray is clear")

	local s2, p2 = SectorAcoustics.OcclusionRay(mapRay, 64, 64, 8, 320, 64, 8)
	check(s2 == 0 and p2 == 0, "acoustics: a ray through two open portals at a valid height is clear")

	local s3, p3 = SectorAcoustics.OcclusionRay(mapRay, 64, 64, 20, 320, 64, 20)
	check(s3 == 0 and p3 >= 1, "acoustics: the same path above the portal openings is blocked by lintels")

	local s4, p4 = SectorAcoustics.OcclusionRay(mapRay, 64, 64, 8, 64, 320, 8)
	check(s4 >= 1, "acoustics: a ray into the isolated room crosses solid walls")

	-- Endpoint epsilon: a source sitting exactly ON a wall must not
	-- self-block on that wall (crossing param t = 0 is excluded).
	local s5, p5 = SectorAcoustics.OcclusionRay(mapRay, 0, 64, 8, 64, 64, 8)
	check(s5 == 0 and p5 == 0, "acoustics: a source exactly on a wall does not self-block")
	end
	run()
end

-- Reverb classification: proxy = bbox area x height, monotonic across
-- growing rooms, classed by the tunable thresholds.
do
	local run = function()
	local docRev = SectorDocument.new("DocAcousticsReverb")
	docRev:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })          -- 64x64x16   = 65k  -> tiny
	docRev:Sector({ floorZ = 0, ceilZ = 16, points = { {0,128}, {192,128}, {192,320}, {0,320} } })  -- 192x192x16 = 589k -> room
	docRev:Sector({ floorZ = 0, ceilZ = 24, points = { {256,0}, {640,0}, {640,384}, {256,384} } })  -- 384x384x24 = 3.5M -> hall
	local mapRev = SectorMap.new(docRev:Compile())
	local c1, x1 = SectorAcoustics.RoomAcoustics(mapRev, 1)
	local c2, x2 = SectorAcoustics.RoomAcoustics(mapRev, 2)
	local c3, x3 = SectorAcoustics.RoomAcoustics(mapRev, 3)
	check(c1 == "tiny", "acoustics: a closet classes tiny")
	check(c2 == "room", "acoustics: a standard room classes room")
	check(c3 == "hall", "acoustics: a large space classes hall")
	check(x1 < x2 and x2 < x3, "acoustics: the reverb size proxy grows monotonically with room volume")
	end
	run()
end

-- Evaluate end-to-end: L-shaped 3-room path (L1 east to L2, L2 south to L3)
-- plus isolated D. Listener in L1; a source in L3 has NO line of sight (the
-- direct ray crosses L1's south wall and L3's west wall) but a 2-hop portal
-- path — the exact "hear it through the doorways, muffled" case.
do
	local run = function()
	local docEv = SectorDocument.new("DocAcousticsEval")
	docEv:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {128,0}, {128,128}, {0,128} } })       -- L1 = 1
	docEv:Sector({ floorZ = 0, ceilZ = 16, points = { {128,0}, {256,0}, {256,128}, {128,128} } })   -- L2 = 2
	docEv:Sector({ floorZ = 0, ceilZ = 16, points = { {128,128}, {256,128}, {256,256}, {128,256} } }) -- L3 = 3
	docEv:Sector({ floorZ = 0, ceilZ = 16, points = { {0,384}, {128,384}, {128,512}, {0,512} } })   -- D = 4
	local mapEv = SectorMap.new(docEv:Compile())
	local adjEv = SectorAcoustics.BuildAdjacency(mapEv)
	local depthsEv = SectorAcoustics.SectorDepths(adjEv, 1)

	local gClear, mClear = SectorAcoustics.Evaluate(mapEv, depthsEv, 64, 64, 8, 100, 100, 8, 1)
	check(gClear == 1 and mClear == 0, "acoustics: a clear same-room source evaluates to full gain, no muffle")

	local gPath, mPath = SectorAcoustics.Evaluate(mapEv, depthsEv, 64, 64, 8, 192, 224, 8, 3)
	check(gPath > 0.05 and gPath < 1, "acoustics: a wall-blocked source with a portal path lands between the floors")
	check(mPath > 0 and mPath < 1, "acoustics: the portal-path source is partially muffled")

	local gIso, mIso = SectorAcoustics.Evaluate(mapEv, depthsEv, 64, 64, 8, 64, 448, 8, 4)
	check(gIso == 0.05 and mIso == 1, "acoustics: an unreachable source floors out at minimum gain, full muffle")
	end
	run()
end

-- Sound entities + per-map music through the document/compile pipeline
-- (spatial audio): the generic flat-entity passthrough plus the new scalar
-- music key. Same function-frame wrapper convention as the acoustics
-- section above.
do
	local run = function()
	local docSnd = SectorDocument.new("DocSounds")
	local secSnd = docSnd:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
	check(secSnd ~= nil, "sounds: fixture sector builds")
	local sndId = docSnd:AddSound({ x = 20, y = 20, sound = "test_loop", volume = 0.8, radius = 6 })
	docSnd:SetMusic("music_theme_a")
	check(docSnd:GetSound(sndId).sound == "test_loop", "sounds: AddSound/GetSound round-trip the config key")
	check(docSnd:GetMusic() == "music_theme_a", "sounds: SetMusic/GetMusic round-trip the key")

	local dataSnd = docSnd:Compile()
	check(#dataSnd.sounds == 1 and dataSnd.sounds[1]._docId == sndId,
		"sounds: Compile passes the sound list through with _docId attached")
	check(dataSnd.sounds[1].radius == 6 and dataSnd.sounds[1].volume == 0.8,
		"sounds: a compiled sound record keeps its authored fields")
	check(dataSnd.music == "music_theme_a", "sounds: Compile passes the music key through verbatim")

	local dataSnd2 = docSnd:Compile()
	check(#dataSnd2.sounds == 1, "sounds: a bare re-Compile does not duplicate sound entities")

	docSnd:SetSound(sndId, { volume = 0.4 })
	check(docSnd:Compile().sounds[1].volume == 0.4, "sounds: SetSound edits flow through the next Compile")
	docSnd:RemoveSound(sndId)
	check(#docSnd:Compile().sounds == 0, "sounds: RemoveSound empties the compiled list")
	end
	run()
end


-- PolygonOverlapsExisting (level-editor sector-drawing safety net): scoped in
-- a do-block, see the earlier note on the 200-local-register ceiling. Now
-- implemented via a genuine interior-point (ear-clipping seed) rather than
-- any point-sampling heuristic — three earlier point-sampling approaches
-- (whole-polygon centroid, own vertices, inset edge points) each
-- false-positived on a different ordinary "connect two sectors" shape,
-- because every one of them could test a point exactly ON the new polygon's
-- own boundary, which is also exactly where it touches the sector it's
-- connecting to. These 8 cases cover every false-positive found across that
-- investigation, so this bug class can't silently regress again.
do
	local docOv = SectorDocument.new("PolygonOverlap")
	docOv:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {100,0}, {100,100}, {0,100} } })
	-- L-shaped connector wrapping the existing sector's bottom-right corner —
	-- an ordinary non-overlapping "connect two rooms with a bend" shape.
	-- Its vertex-average centroid (73.3, 73.3) falsely lands INSIDE the
	-- existing sector — the first false-positive this check had.
	check(not SectorEditPicking2D.PolygonOverlapsExisting(docOv,
		{ {100,0}, {120,0}, {120,120}, {0,120}, {0,100}, {100,100} }),
		"polygonoverlap: an L-shaped connector wrapping an existing sector's corner is not a false-positive overlap")
	-- Fully inside the existing sector, no shared vertices at all.
	check(SectorEditPicking2D.PolygonOverlapsExisting(docOv,
		{ {20,20}, {80,20}, {80,80}, {20,80} }),
		"polygonoverlap: a sector fully inside an existing one is caught")
	-- Partial overlap — genuinely overlaps but none of ITS OWN edge
	-- midpoints happen to fall inside the existing sector (they land exactly
	-- on ITS boundary lines instead).
	check(SectorEditPicking2D.PolygonOverlapsExisting(docOv,
		{ {50,50}, {150,50}, {150,150}, {50,150} }),
		"polygonoverlap: a partial overlap is caught even when no edge midpoint lands inside")
	-- Simple adjacent room sharing a full wall — the ordinary case.
	check(not SectorEditPicking2D.PolygonOverlapsExisting(docOv,
		{ {100,0}, {200,0}, {200,100}, {100,100} }),
		"polygonoverlap: a simple adjacent room sharing a wall is not flagged")
	-- Two rooms touching only at a shared CORNER (diagonal) — testing a
	-- polygon's own vertex directly hits SectorAt's ray-cast tie at that
	-- exact point (confirmed empirically that a rectangle's own first
	-- vertex can misclassify as "inside itself"), which used to refuse
	-- EVERY connection sharing so much as a single corner.
	check(not SectorEditPicking2D.PolygonOverlapsExisting(docOv,
		{ {100,100}, {200,100}, {200,200}, {100,200} }),
		"polygonoverlap: two rooms sharing only a corner vertex is not a false-positive overlap")
end
do
	-- Realistic single-giant-sector map (mirrors SectorFlat's actual shape:
	-- one huge outer rectangle) — the specific repro reported this round:
	-- extending the map by drawing a shape whose base runs exactly along an
	-- existing wall false-positived for one wall direction (top, y=16) but
	-- not another (right, x=1904) with the inset-edge-point approach, since
	-- an entire new EDGE running along an axis-aligned existing wall keeps
	-- every sampled point exactly on that boundary line regardless of inset.
	local docFlat = SectorDocument.new("FlatLike")
	docFlat:Sector({ floorZ = 0, ceilZ = 16, points = { {16,16}, {1904,16}, {1904,528}, {16,528} } })
	check(not SectorEditPicking2D.PolygonOverlapsExisting(docFlat,
		{ {500,16}, {600,16}, {550,-50} }),
		"polygonoverlap: a triangle extending past the map's top wall is not flagged (this round's exact repro)")
	check(not SectorEditPicking2D.PolygonOverlapsExisting(docFlat,
		{ {1904,16}, {2000,16}, {2000,116}, {1904,116} }),
		"polygonoverlap: extending past the right wall is not flagged")
	check(SectorEditPicking2D.PolygonOverlapsExisting(docFlat,
		{ {200,200}, {250,200}, {250,250}, {200,250} }),
		"polygonoverlap: a box genuinely on open interior floor is still caught")
end

-- ============================================================
-- SnapToGrid (level-editor grid-snap quality-of-life setting): scoped in a
-- do-block, see the earlier note on the 200-local-register ceiling.
-- ============================================================
do
	local sx, sy = SectorEditPicking2D.SnapToGrid(5, 5, 0)
	check(sx == 5 and sy == 5, "snaptogrid: gridSize <= 0 means off, returns the input unchanged")

	local nx, ny = SectorEditPicking2D.SnapToGrid(5, 5, -16)
	check(nx == 5 and ny == 5, "snaptogrid: a negative gridSize is also treated as off")

	local ax, ay = SectorEditPicking2D.SnapToGrid(5, 11, 16)
	check(ax == 0 and ay == 16, "snaptogrid: rounds each axis independently to the nearest multiple of gridSize")

	local bx, by = SectorEditPicking2D.SnapToGrid(24, 24, 16)
	check(bx == 32 and by == 32, "snaptogrid: rounds UP when exactly at the midpoint (floor(v+0.5) round-half-up, matches roundPx's own convention)")

	local cx, cy = SectorEditPicking2D.SnapToGrid(-5, -11, 16)
	check(cx == 0 and cy == -16, "snaptogrid: negative coordinates snap correctly too")

	local dx, dy = SectorEditPicking2D.SnapToGrid(33, 33, 16)
	check(dx == 32 and dy == 32, "snaptogrid: a point already near a grid line snaps to it, not past it")
end

-- ============================================================
-- AddHole / SectorAtInteriorOf (level-editor "Draw Hole" tool — solid
-- pillars/columns, or room-within-a-room if a matching sector is separately
-- authored over the same points): scoped in a do-block, see the earlier
-- note on the 200-local-register ceiling.
-- ============================================================
do
	local docHole = SectorDocument.new("HoleTest")
	local secHole = docHole:Sector({
		floorZ = 0, ceilZ = 16, wallTex = "roomwall",
		points = { {0,0}, {200,0}, {200,200}, {0,200} },
	})

	check(SectorEditPicking2D.SectorAtInteriorOf(docHole, { {80,80}, {120,80}, {120,120}, {80,120} }) == secHole,
		"sectoratinteriorof: a shape inside the existing sector resolves to its id")
	check(SectorEditPicking2D.SectorAtInteriorOf(docHole, { {500,500}, {540,500}, {540,540}, {500,540} }) == nil,
		"sectoratinteriorof: a shape outside every sector resolves to nil")

	local hi = docHole:AddHole(secHole, { {80,80}, {120,80}, {120,120}, {80,120} })
	check(hi == 1, "addhole: first hole on a sector gets index 1")
	local secRec = docHole:GetSector(secHole)
	check(secRec.holes ~= nil and #secRec.holes == 1 and #secRec.holes[1] == 4,
		"addhole: the hole loop is recorded on the sector with 4 vertices")

	check(SectorEditPicking2D.SectorAtInteriorOf(docHole, { {90,90}, {110,90}, {110,110}, {90,110} }) == nil,
		"sectoratinteriorof: a shape overlapping an EXISTING hole resolves to nil (SectorAt already excludes hole area)")

	local okHoleCompile, mapOrErrHole = pcall(function() return SectorMap.new(docHole:Compile()) end)
	check(okHoleCompile, "addhole: a sector with a bare hole (no matching sector) still compiles cleanly: " .. tostring(mapOrErrHole))
	if okHoleCompile then
		local geoHole = SectorGeometry.Build(mapOrErrHole)
		check(#geoHole.walls == 8, "addhole: 4 outer walls + 4 pillar walls, all one-sided")
		local totalArea = 0
		for _, tri in ipairs(geoHole.sectors[secHole].tris) do
			local x1, y1, x2, y2, x3, y3 = tri[1], tri[2], tri[3], tri[4], tri[5], tri[6]
			totalArea += math.abs((x2 - x1) * (y3 - y1) - (x3 - x1) * (y2 - y1)) / 2
		end
		check(math.abs(totalArea - (200 * 200 - 40 * 40)) < 0.01,
			"addhole: floor triangulation excludes the hole's area exactly (200x200 - 40x40)")
	end
end

-- ============================================================
-- SectorEditDefaults (level-editor creation tooling): pure default-field
-- builders, one per creation kind — the single source of truth both the 2-D
-- overlay and FP creation call sites read from.
-- ============================================================
local defObj = SectorEditDefaults.Object(10, 20)
check(defObj.type == "test_object" and defObj.x == 10 and defObj.y == 20,
	"defaults: Object defaults to the only Sprites entry with a real asset")
local defEmit = SectorEditDefaults.Emitter(5, 6)
check(defEmit.x == 5 and defEmit.y == 6 and defEmit.radius == 6 and defEmit.intensity == 1,
	"defaults: Emitter matches GameManager's own (radius or 6)/(intensity or 1) fallback constants")
local defInt = SectorEditDefaults.Interactable(1, 2)
check(defInt.x == 1 and defInt.y == 2 and type(defInt.dialogue) == "table" and #defInt.dialogue >= 1,
	"defaults: Interactable includes a non-empty placeholder dialogue array")
local defExit = SectorEditDefaults.Exit(3, 4)
check(defExit.x == 3 and defExit.y == 4 and defExit.spawnX == 3 and defExit.spawnY == 4 and defExit.targetMap == nil,
	"defaults: Exit spawns at its own placement point with targetMap left for the panel to fill in")
local defDecal = SectorEditDefaults.Decal(6, 7, 42)
check(defDecal.surface == "floor" and defDecal.sectorId == 42 and defDecal.width == 16 and defDecal.height == 16
	and defDecal.tex == nil,
	"defaults: Decal defaults to a floor decal one tile square, tex nil when the caller doesn't supply one")
do
	-- Scoped in a do-block (not another top-level local) — the flat test
	-- chunk was already at Luau's 200-local-register ceiling; every
	-- top-level `local` here lives for the rest of the file since nothing
	-- ever closes its scope, so a bare `local defDecalTex = ...` tipped the
	-- whole script over the limit ("Out of local registers"). Locals
	-- declared inside a do/end free their register when the block ends.
	local defDecalTex = SectorEditDefaults.Decal(6, 7, 42, "rbxassetid://123")
	check(defDecalTex.tex == "rbxassetid://123",
		"defaults: Decal carries a caller-supplied tex through (e.g. the containing sector's own floorTex)")
end
local defSecFresh = SectorEditDefaults.Sector({ {0,0}, {1,1} }, nil)
check(defSecFresh.floorZ == 0 and defSecFresh.ceilZ == 16 and defSecFresh.points ~= nil,
	"defaults: Sector with no inheritance falls back to the codebase's own 0/16 baseline")
local defSecInherit = SectorEditDefaults.Sector({ {0,0} }, { floorZ = 10, ceilZ = 50, floorTex = "f", ceilTex = "c", wallTex = "w", light = 0.5 })
check(defSecInherit.floorZ == 10 and defSecInherit.ceilZ == 50 and defSecInherit.floorTex == "f"
	and defSecInherit.wallTex == "w" and defSecInherit.light == 0.5,
	"defaults: Sector inherits floorZ/ceilZ/textures/light from the currently-selected sector when given one")

-- ============================================================
-- "Draw Room" composition (level-editor R tool: a hole PAIRED with a second
-- sector authored over the identical points, so the interior is
-- independently selectable/editable — unlike a bare hole (H), which has no
-- selectable entity of its own). AddHole, :Sector(), and
-- SectorEditDefaults.Sector's inherit path are each already exercised
-- individually above; this verifies the SPECIFIC composition the R keybind
-- performs (SectorEditOverlay:_toggleDrawRoom) actually welds into a proper
-- two-sided room-within-a-room instead of, say, two independent
-- nearly-coincident loops (the T-junction failure mode _resolveDrawPoint's
-- own header warns about). Scoped in a do-block, see the earlier note on the
-- 200-local-register ceiling.
-- ============================================================
do
	local docRoom = SectorDocument.new("RoomTest")
	local parentId = docRoom:Sector({
		floorZ = 0, ceilZ = 64, wallTex = "roomwall", floorTex = "roomfloor", light = 2,
		points = { {0,0}, {200,0}, {200,200}, {0,200} },
	})
	local roomPoints = { {80,80}, {120,80}, {120,120}, {80,120} }

	docRoom:AddHole(parentId, roomPoints)
	local parentRec = docRoom:GetSector(parentId)
	local innerId = docRoom:Sector(SectorEditDefaults.Sector(roomPoints, parentRec))

	check(innerId ~= parentId, "draw room: the paired sector gets its own distinct sector id, separate from the parent")
	local innerRec = docRoom:GetSector(innerId)
	check(innerRec.wallTex == "roomwall" and innerRec.floorTex == "roomfloor" and innerRec.light == 2,
		"draw room: the paired sector inherits the parent's texture/light fields at creation time")

	-- Freshly created, same floorZ/ceilZ as the parent — should compile to a
	-- fully OPEN boundary (no wall geometry at the shared edges at all), the
	-- same "invisible until you edit it" starting point every sector created
	-- via SectorEditDefaults' inherit path already has.
	do
		local ok, mapOrErr = pcall(function() return SectorMap.new(docRoom:Compile()) end)
		check(ok, "draw room: hole + matching-height paired sector compiles cleanly: " .. tostring(mapOrErr))
		if ok then
			local geo = SectorGeometry.Build(mapOrErr)
			check(#geo.walls == 4, "draw room: matching heights on both sides of the shared boundary produce zero step walls (4 outer walls only)")
			-- geo.sectors is indexed by COMPILED order, not document sector id
			-- (they only coincide by luck for a single-sector document) —
			-- parentId/innerId were authored in that order (:Sector() calls in
			-- sequence), and SectorMapBuilder assigns compiled indices in call
			-- order (docToCompiledIndex's own established convention), so the
			-- paired sector is compiled index 2 here, not innerId itself.
			local innerArea = 0
			for _, tri in ipairs(geo.sectors[2].tris) do
				local x1, y1, x2, y2, x3, y3 = tri[1], tri[2], tri[3], tri[4], tri[5], tri[6]
				innerArea += math.abs((x2 - x1) * (y3 - y1) - (x3 - x1) * (y2 - y1)) / 2
			end
			check(math.abs(innerArea - 40 * 40) < 0.01, "draw room: the paired sector's own floor triangulates to exactly its authored 40x40 area")
		end
	end

	-- Now edit the paired sector's height — exactly what the property
	-- panel's floorZ field does once selected — the actual "pit"/"short
	-- wall"/"raised pedestal" use case this tool exists for: raising its
	-- floor above the parent's creates a step wall around it.
	docRoom:SetSectorHeights(innerId, 32, 64)
	do
		local ok, mapOrErr = pcall(function() return SectorMap.new(docRoom:Compile()) end)
		check(ok, "draw room: paired sector with an edited (raised) floor still compiles cleanly: " .. tostring(mapOrErr))
		if ok then
			local geo = SectorGeometry.Build(mapOrErr)
			check(#geo.walls == 8, "draw room: a raised floor produces exactly 4 lower step walls (4 outer + 4 step)")
			for _, w in ipairs(geo.walls) do
				if w.two then
					check(w.z0 == 0 and w.z1 == 32, "draw room: the step wall spans exactly the floor-height difference between the two sectors")
				end
			end
		end
	end
end

-- ============================================================
-- TranslatePoints (level-editor copy/paste): scoped in its own do-block, see
-- the earlier note on the 200-local-register ceiling — split into several
-- SMALL top-level do-blocks rather than one big one so each fully frees its
-- locals before the next starts (a single large block with several nested
-- fixtures tipped the whole file over the ceiling even though every local in
-- it was already do-scoped).
-- ============================================================
do
	local basic = SectorEditPicking2D.TranslatePoints({ {0, 0}, {10, 10} }, 5, -5)
	check(basic[1][1] == 5 and basic[1][2] == -5 and basic[2][1] == 15 and basic[2][2] == 5,
		"translatepoints: shifts every plain point by (dx,dy)")

	local shifted = SectorEditPicking2D.TranslatePoints(
		{ { 0, 0, wallTex = "brick", offsetU = 3, offsetV = 4 } }, 100, 200)
	check(shifted[1][1] == 100 and shifted[1][2] == 200,
		"translatepoints: shifts x,y even when the point also carries override fields")
	check(shifted[1].wallTex == "brick" and shifted[1].offsetU == 3 and shifted[1].offsetV == 4,
		"translatepoints: preserves wallTex/offsetU/offsetV untouched through translation")
end

-- ============================================================
-- GetLoopPoints (level-editor copy/paste): own do-block, see above.
-- ============================================================
do
	local docLoop = SectorDocument.new("LoopPointsTest")
	local secLoop = docLoop:Sector({
		floorZ = 0, ceilZ = 16, wallTex = "roomwall",
		points = { {0,0}, {100,0}, {100,100}, {0,100} },
	})
	docLoop:SetEdgeTexture(secLoop, 2, "wall", "special", nil)
	docLoop:SetEdgeOffset(secLoop, 2, 7, 9, nil)
	local outerPts = docLoop:GetLoopPoints(secLoop, nil)
	check(#outerPts == 4 and outerPts[1][1] == 0 and outerPts[1][2] == 0,
		"getlooppoints: outer loop resolves to plain {x,y} points in loop order")
	check(outerPts[2].wallTex == "special" and outerPts[2].offsetU == 7 and outerPts[2].offsetV == 9,
		"getlooppoints: a SetEdgeTexture/SetEdgeOffset override lands on the correct point index")
	check(outerPts[1].wallTex == nil, "getlooppoints: a point with no override carries no override fields")

	local hi = docLoop:AddHole(secLoop, { {20,20}, {40,20}, {40,40}, {20,40} })
	docLoop:SetEdgeTexture(secLoop, 1, "wall", "pillarside", hi)
	local holePts = docLoop:GetLoopPoints(secLoop, hi)
	check(#holePts == 4 and holePts[1][1] == 20 and holePts[1][2] == 20,
		"getlooppoints: a hole loop resolves the same way via the holeIndex argument")
	check(holePts[1].wallTex == "pillarside", "getlooppoints: a hole's own edge override round-trips too")
end

-- ============================================================
-- Paste-equivalence sanity check (level-editor copy/paste): the actual
-- copy/paste code path (build a fresh sector+hole from GetLoopPoints/
-- TranslatePoints output) produces geometry matching the original shifted by
-- (dx,dy) — the closest a headless test gets to validating copy/paste
-- without SectorEditOverlay's Roblox-only input plumbing. Self-contained
-- (rebuilds its own fixture rather than reusing the previous block's locals,
-- which are already out of scope) — own do-block, see above.
-- ============================================================
do
	local docOrig = SectorDocument.new("PasteEquivOrig")
	local origId = docOrig:Sector({
		floorZ = 0, ceilZ = 16, wallTex = "roomwall",
		points = { {0,0}, {100,0}, {100,100}, {0,100} },
	})
	docOrig:AddHole(origId, { {20,20}, {40,20}, {40,40}, {20,40} })
	local outerPts = docOrig:GetLoopPoints(origId, nil)
	local holePts = docOrig:GetLoopPoints(origId, 1)

	local dx, dy = 500, 300
	local docPaste = SectorDocument.new("PasteEquivTest")
	local pastedId = docPaste:Sector({
		floorZ = 0, ceilZ = 16, wallTex = "roomwall",
		points = SectorEditPicking2D.TranslatePoints(outerPts, dx, dy),
	})
	docPaste:AddHole(pastedId, SectorEditPicking2D.TranslatePoints(holePts, dx, dy))
	local okPaste, mapOrErrPaste = pcall(function() return SectorMap.new(docPaste:Compile()) end)
	check(okPaste, "paste-equivalence: a fresh sector+hole built from translated GetLoopPoints output compiles cleanly: "
		.. tostring(mapOrErrPaste))
	if okPaste then
		local geoPaste = SectorGeometry.Build(mapOrErrPaste)
		check(#geoPaste.walls == 8, "paste-equivalence: pasted sector+hole compiles to the same 8-wall shape as the original")
		local totalArea = 0
		for _, tri in ipairs(geoPaste.sectors[1].tris) do
			totalArea += math.abs((tri[3] - tri[1]) * (tri[6] - tri[2]) - (tri[5] - tri[1]) * (tri[4] - tri[2])) / 2
		end
		check(math.abs(totalArea - (100 * 100 - 20 * 20)) < 0.01,
			"paste-equivalence: the pasted sector's floor area matches the original exactly (100x100 - 20x20)")
	end
end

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
-- SectorPicking3D entity/decal picking (editor Phase 14): objects/emitters/
-- interactables/exits via a ray-sphere test, decals (floor AND wall) by
-- reusing SectorGeometry.DecalQuad — both report the live document id as
-- `docId` (SectorDocument:Compile()'s _docId passthrough), so editor
-- selection needs no further correlation step.
-- ============================================================
local doc3e = SectorDocument.new("Doc3DEntities")
-- Two adjacent same-height sectors sharing edge x=64 — a matched-height
-- two-sided portal generates NO wall quad there (SectorGeometry.Build only
-- emits a wall entry when floorZ/ceilZ differ), so a wall decal anchored to
-- that edge can be hit without a competing bare-wall triangle at the same
-- distance.
local secA = doc3e:Sector({ floorZ = 0, ceilZ = 64, points = { {0,0}, {64,0}, {64,128}, {0,128} } })
doc3e:Sector({ floorZ = 0, ceilZ = 64, points = { {64,0}, {128,0}, {128,128}, {64,128} } })
local objId3d = doc3e:AddObject({ type = "test_object", x = 32, y = 64 })
local emitterId3d = doc3e:AddEmitter({ x = 100, y = 64, radius = 4, intensity = 0.5 })
doc3e:AddDecal({ surface = "floor", sectorId = secA, x = 20, y = 20, width = 8, height = 8, tex = "d" })
-- Wall decal anchored to secA's edge 2 ((64,0)->(64,128), the shared
-- portal), placed well clear of the object/emitter (both at y=64):
-- u=10,width=8 -> spans y=10..18; v=2,height=8 -> spans z=2..10.
doc3e:AddDecal({ surface = "wall", sectorId = secA, edgePos = 2, u = 10, v = 2, width = 8, height = 8, tex = "d" })
local map3e = SectorMap.new(doc3e:Compile())
local floorDecalId, wallDecalId = map3e.data.decals[1]._docId, map3e.data.decals[2]._docId

-- Object at (32,64), floorZ=0 -> sphere center (32,64,8), radius 6. A
-- straight-down ray through its exact x,y hits the TOP of the sphere first
-- (distance = 12 - 6 = 6), well before the floor 12 px further down.
local hitObj = SectorPicking3D.Cast(map3e, 32, 64, 20, 0, 0, -1, 100)
check(hitObj ~= nil and hitObj.kind == "object" and hitObj.docId == objId3d
	and math.abs(hitObj.distance - 6) < 0.01,
	"picking3d: straight-down ray hits the object sphere before the floor")

-- Entity closer than the far wall wins over it (object at x=32 inside a
-- sector whose east wall is at x=128; a horizontal ray from x=0 at the
-- object's own height hits the object at t~32, well short of the wall at
-- t~128 — confirms the shared nearest-t-wins resolution correctly prefers
-- a genuinely closer hit regardless of kind).
local hitObjVsWall = SectorPicking3D.Cast(map3e, 0, 64, 8, 1, 0, 0, 200)
check(hitObjVsWall ~= nil and hitObjVsWall.kind == "object" and hitObjVsWall.docId == objId3d,
	"picking3d: an entity closer than a farther wall wins on distance")

-- Emitter at (100,64) in the east sector — same sphere test, different kind.
local hitEmitter = SectorPicking3D.Cast(map3e, 100, 64, 20, 0, 0, -1, 100)
check(hitEmitter ~= nil and hitEmitter.kind == "emitter" and hitEmitter.docId == emitterId3d,
	"picking3d: straight-down ray hits the emitter sphere")

-- Floor decal at (20,20): ties with the bare floor triangle at the same
-- distance (20) — decals are tested first, so the tie resolves in its favor.
local hitFloorDecal = SectorPicking3D.Cast(map3e, 20, 20, 20, 0, 0, -1, 100)
check(hitFloorDecal ~= nil and hitFloorDecal.kind == "decal" and hitFloorDecal.docId == floorDecalId,
	"picking3d: a floor decal wins its exact tie against the bare floor beneath it")

-- Wall decal anchored to the CLEAN portal at x=64 (no competing wall quad
-- exists there at all, matched-height sectors) — a ray at y=12,z=8 (inside
-- the decal's y=10..18, z=2..10 footprint, offset off-center so it doesn't
-- land exactly on the quad's a->c triangle-split diagonal, and well clear of
-- the object/emitter at y=64) hits only the decal.
local hitWallDecal = SectorPicking3D.Cast(map3e, 32, 12, 8, 1, 0, 0, 100)
check(hitWallDecal ~= nil and hitWallDecal.kind == "decal" and hitWallDecal.docId == wallDecalId
	and math.abs(hitWallDecal.distance - 32) < 0.01,
	"picking3d: a wall decal on a clean (no-wall-quad) portal is hit directly")

-- ============================================================
-- Commit-pipeline safety (editor Phase 7): a document mutation that leaves
-- geometry transiently invalid must fail Compile()+SectorMap.new() inside a
-- pcall — exactly the mechanism GameManager.commitDocumentEdit relies on to
-- never blank the world on a bad in-progress edit (a ghost preview never
-- mutates the document at all; only release does, via this same path).
--
-- Frame-wrapped (see the register-ceiling note above): this is the LAST section
-- in the chunk, where top-level headroom is exhausted. It ran flat until
-- 2026-08-08, when inlining a 13th module (GameStateMachine) into the harness
-- consumed the final register and this section stopped compiling.
-- ============================================================
do
	local run = function()
	local docBad = SectorDocument.new("DocCommitSafety")
	local sBad = docBad:Sector({ floorZ = 0, ceilZ = 16, points = { {0,0}, {64,0}, {64,64}, {0,64} } })
	local secBad = docBad:GetSector(sBad)
	-- Collapse an edge to zero length by dragging one vertex onto its neighbor.
	docBad:MoveVertex(secBad.loop[1], docBad:GetVertex(secBad.loop[2]))
	local okBadCommit = pcall(function() return SectorMap.new(docBad:Compile()) end)
	check(not okBadCommit, "document: a degenerate mid-edit state fails Compile()+SectorMap.new() inside a pcall")
	end
	run()
end

-- ============================================================
-- CameraDirector (scripted camera control): pure blend/easing state
-- machine backing PanTo/Follow, both duration-based smoothstep eases that
-- land EXACTLY on target (not asymptotic), never touching a Roblox
-- instance. Frame-wrapped per the register-ceiling convention above.
-- ============================================================
do
	local run = function()
	local dir = CameraDirector.new()

	-- Idle passthrough: no PanTo yet, Update just returns the live pose.
	local ix, iy, izoom, _, _, _, iactive = dir:Update(1 / 60, 10, 20, 2, nil)
	check(ix == 10 and iy == 20 and izoom == 2 and iactive == false,
		"cameradirector: idle Update passes the live pose through unchanged")

	-- duration = 0 lands exactly on target in ONE Update call.
	dir:PanTo(100, 200, 0)
	local x0, y0, _, _, _, _, active0 = dir:Update(1 / 60, 10, 20)
	check(active0 == true, "cameradirector: PanTo makes the director active")
	check(x0 == 100 and y0 == 200,
		"cameradirector: duration=0 PanTo lands exactly on target in one Update call")
	local _, _, _, _, noLaX, noLaY = dir:Update(1 / 60, 10, 20)
	check(noLaX == nil and noLaY == nil,
		"cameradirector: a PanTo with no opts.lookAt never reports a lookAt target")

	-- An eased PanTo reaches partway, then exactly the target, and stays
	-- active (held there) rather than auto-releasing.
	local dir2 = CameraDirector.new()
	dir2:PanTo(100, 0, 1)
	local xa = dir2:Update(0.5, 0, 0)
	check(xa > 0 and xa < 100, "cameradirector: a mid-duration PanTo is strictly between start and target")
	local xb, _, _, _, _, _, activeB = dir2:Update(0.5, 0, 0)
	check(math.abs(xb - 100) < 1e-6 and activeB == true,
		"cameradirector: an eased PanTo lands exactly on target once elapsed >= duration, and stays active (held)")

	-- Locks in the smoothstep SHAPE, not just its endpoints — at t=0.25,
	-- smoothstep(0.25)=0.15625 diverges from a plain linear ease (0.25),
	-- so this catches an easing curve that only happens to agree with
	-- smoothstep at t=0/0.5/1 but not elsewhere.
	local dirEase = CameraDirector.new()
	dirEase:PanTo(100, 0, 1)
	local xEase = dirEase:Update(0.25, 0, 0)
	check(math.abs(xEase - 15.625) < 1e-6,
		"cameradirector: PanTo follows a smoothstep ease, not a linear one (t=0.25 -> x=15.625)")

	-- Interrupting a mid-blend PanTo with a new PanTo restarts from the
	-- CURRENT blended pose (~2.8), not the live pose (999) and not the
	-- original target (100) — this is what makes re-triggering a cue
	-- mid-pan smooth instead of a teleport.
	local dir3 = CameraDirector.new()
	dir3:PanTo(100, 0, 10)
	local xmid = dir3:Update(1, 0, 0)
	check(xmid > 0 and xmid < 20, "cameradirector: (setup) first pan is only slightly underway")
	dir3:PanTo(0, 0, 10)
	local xres = dir3:Update(0.01, 999, 999)
	check(xres > 0 and xres < 50,
		"cameradirector: an interrupting PanTo captures its start from the current blended pose, not the live pose or the original target")

	-- Follow blends onto a MOVING live target and lands exactly on it —
	-- the live value keeps changing across the two Update calls below,
	-- simulating the player walking during the release.
	local dir5 = CameraDirector.new()
	dir5:PanTo(0, 0, 0)
	dir5:Update(1 / 60, 500, 500)  -- settle at (0,0), far from the live player
	dir5:Follow(1)
	local fx1 = dir5:Update(0.5, 10, 0)   -- live target already moved to (10,0)
	check(fx1 > 0 and fx1 < 10, "cameradirector: Follow blends partway toward the live target mid-release")
	local fx2, fy2, _, _, _, _, activeF = dir5:Update(0.5, 20, 0)  -- live target moved again, to (20,0)
	check(math.abs(fx2 - 20) < 1e-6 and fy2 == 0 and activeF == false,
		"cameradirector: Follow lands exactly on the live target at t=1, even though it moved during the release")

	-- Follow() while idle is a no-op (nothing to release).
	local dir6 = CameraDirector.new()
	dir6:Follow(1)
	local _, _, _, _, _, _, activeIdle = dir6:Update(1 / 60, 5, 5)
	check(activeIdle == false, "cameradirector: Follow() while idle is a no-op")

	-- opts.zoom blends the zoom channel exactly like x/y when the caller
	-- supplies a live zoom (a 2-D call) ...
	local dir7 = CameraDirector.new()
	dir7:PanTo(0, 0, 0, { zoom = 5 })
	local _, _, zoomOut = dir7:Update(1 / 60, 0, 0, 1)
	check(zoomOut == 5, "cameradirector: opts.zoom blends the zoom channel exactly like x/y")
	-- ... and stays nil for a call that never had a live zoom to begin with
	-- (an FP-only call) — a zoom-only cue never invents an FP eye height.
	local dir7b = CameraDirector.new()
	dir7b:PanTo(0, 0, 0, { zoom = 5 })
	local _, _, zoomFp = dir7b:Update(1 / 60, 0, 0, nil, 8)
	check(zoomFp == nil, "cameradirector: a zoom-only PanTo leaves an FP-only call's (nil) zoom untouched")

	-- lookAt is reported verbatim while active, and hard-stops to nil the
	-- instant Follow() releases — that's exactly when look control hands
	-- back to the player, so the override must not keep fighting the mouse.
	local dir8 = CameraDirector.new()
	dir8:PanTo(50, 50, 1, { lookAtX = 99, lookAtY = 99 })
	local _, _, _, _, laX, laY = dir8:Update(1 / 60, 0, 0)
	check(laX == 99 and laY == 99, "cameradirector: PanTo's lookAt target is reported while the pan is active")
	dir8:Follow(1)
	local _, _, _, _, laX2, laY2 = dir8:Update(1 / 60, 0, 0)
	check(laX2 == nil and laY2 == nil, "cameradirector: lookAt hard-stops to nil the instant Follow() releases")

	-- A PARTIAL lookAt (only one axis given, e.g. a caller forgot lookAtY)
	-- must not leak a meaningless half-target — _hasLookAt requires BOTH.
	local dir8b = CameraDirector.new()
	dir8b:PanTo(0, 0, 0, { lookAtX = 42 })
	local _, _, _, _, laXp, laYp = dir8b:Update(1 / 60, 0, 0)
	check(laXp == nil and laYp == nil,
		"cameradirector: a partial lookAt (only lookAtX given) is treated as no lookAt at all")

	-- Reset clears active state AND the captured last-pose, so a fresh
	-- PanTo afterward captures from the live value again, not a stale
	-- pre-Reset target — this is what keeps a map switch from bleeding a
	-- mid-pan override into the new map's coordinate space.
	local dir9 = CameraDirector.new()
	dir9:PanTo(1000, 1000, 5)
	dir9:Update(1 / 60, 0, 0)
	dir9:Reset()
	local _, _, _, _, _, _, activeR = dir9:Update(1 / 60, 7, 7)
	check(activeR == false, "cameradirector: Reset fully deactivates the director")
	dir9:PanTo(7, 7, 0)
	local xr9 = dir9:Update(1 / 60, 999, 999)
	check(math.abs(xr9 - 7) < 1e-6,
		"cameradirector: after Reset, a fresh PanTo captures its start from the live pose, not a pre-Reset target")
	end
	run()
end

-- ============================================================
-- CameraCues (automatic zone triggers for the camcue entity kind): pure
-- circle-membership + enter/exit edge detection, nearest-center-wins on
-- overlap, and the holdSeconds release threshold. Frame-wrapped per the
-- register-ceiling convention above.
-- ============================================================
do
	local run = function()
	local cues = {
		{ x = 0,   y = 0, radiusPx = 32, holdSeconds = 0, _docId = 1 },
		{ x = 200, y = 0, radiusPx = 16, holdSeconds = 2, _docId = 2 },
		{ x = 10,  y = 0, radiusPx = 8,  holdSeconds = 0, _docId = 3 },  -- overlaps cue 1, smaller/closer
	}

	local id1, entered1, exited1 = CameraCues.Evaluate(cues, 5, 0, nil)
	check(id1 == 1 and entered1 ~= nil and entered1._docId == 1 and exited1 == nil,
		"cameracues: entering a lone cue's radius reports it as entered")

	local id1b, entered1b, exited1b = CameraCues.Evaluate(cues, 5, 0, id1)
	check(id1b == 1 and entered1b == nil and exited1b == nil,
		"cameracues: staying inside the same cue reports neither enter nor exit")

	-- Player at x=9 is inside BOTH cue 1 (radius 32 @ 0,0, distance 9) and
	-- cue 3 (radius 8 @ 10,0, distance 1) — nearest-center wins, like
	-- SectorPicking3D's tie-break.
	local idNear, enteredNear = CameraCues.Evaluate(cues, 9, 0, nil)
	check(idNear == 3 and enteredNear._docId == 3,
		"cameracues: overlapping radii resolve to the nearest-center cue")

	-- Exactly ON the radius boundary counts as inside (<=, not <).
	local idEdge, enteredEdge = CameraCues.Evaluate(
		{ { x = 0, y = 0, radiusPx = 10, holdSeconds = 0, _docId = 9 } }, 10, 0, nil)
	check(idEdge == 9 and enteredEdge ~= nil,
		"cameracues: a player exactly on the radius boundary is inside the cue")

	local idOut, enteredOut, exitedOut = CameraCues.Evaluate(cues, 1000, 1000, id1)
	check(idOut == nil and enteredOut == nil and exitedOut ~= nil and exitedOut._docId == 1,
		"cameracues: leaving every cue's radius reports the exit and no new entry")

	-- Crossing directly from one cue into a non-overlapping one in a single
	-- frame reports BOTH the exit and the new entry together.
	local idCross, enteredCross, exitedCross = CameraCues.Evaluate(cues, 200, 0, 1)
	check(idCross == 2 and enteredCross._docId == 2 and exitedCross ~= nil and exitedCross._docId == 1,
		"cameracues: crossing straight from one cue into another fires exit AND enter the same frame")

	local cueNoHold = { holdSeconds = 0 }
	local cueHold = { holdSeconds = 3 }
	check(CameraCues.ShouldRelease(cueNoHold, 999) == false,
		"cameracues: holdSeconds=0 never asks for a release on its own — the exit edge drives it")
	check(CameraCues.ShouldRelease(cueHold, 2.9) == false and CameraCues.ShouldRelease(cueHold, 3) == true,
		"cameracues: holdSeconds>0 releases once elapsed reaches the threshold, not before")

	-- REGRESSION (user-reported): holdSeconds=0 relies on the player walking
	-- out to release — but freezePlayer zeroes their movement every frame, so
	-- they physically cannot walk out. Without a fallback this deadlocks the
	-- player forever. A frozen cue must release on its own after duration+1.
	local cueFrozenNoHold = { holdSeconds = 0, freezePlayer = true, duration = 1 }
	check(CameraCues.ShouldRelease(cueFrozenNoHold, 1.9) == false
		and CameraCues.ShouldRelease(cueFrozenNoHold, 2) == true,
		"cameracues: a FROZEN cue with holdSeconds=0 releases on its own after duration+1, never deadlocking")
	-- Explicit holdSeconds>0 still wins over the fallback even when frozen —
	-- the fallback only ever applies to the <=0 case.
	local cueFrozenExplicitHold = { holdSeconds = 5, freezePlayer = true, duration = 1 }
	check(CameraCues.ShouldRelease(cueFrozenExplicitHold, 2) == false
		and CameraCues.ShouldRelease(cueFrozenExplicitHold, 5) == true,
		"cameracues: an explicit holdSeconds still governs a frozen cue, ignoring the duration+1 fallback")
	end
	run()
end

-- ============================================================
-- Floor-tile background layer (per-cell, for unclipped cells):
-- PaintFloorBackground/EraseFloorBackground, PaintSurfaceTile's def.bg
-- passthrough (both the bulk-load path and preserve-on-repaint), and
-- SurfaceTiles()'s clone covering the nested bg table too. Frame-wrapped
-- per the register-ceiling convention above.
-- ============================================================
do
	local run = function()
	local d = SectorDocument.new("FloorBg")
	local s1 = d:Sector({
		floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
		points = { {0,0}, {64,0}, {64,64}, {0,64} },
	})

	-- No foreground yet: PaintFloorBackground refuses, no mutation.
	check(d:PaintFloorBackground(s1, 0, 0, { set = "fix", tile = "a" }) == false,
		"floorbg: painting a background with no foreground tile there is refused")
	check(d:GetFloorTile(s1, 0, 0) == nil,
		"floorbg: a refused background paint creates no cell at all")

	-- Paint a foreground, then a background.
	d:PaintFloorTile(s1, 0, 0, { set = "fix", tile = "a" })
	check(d:PaintFloorBackground(s1, 0, 0, { set = "fix", tile = "b" }) == true,
		"floorbg: painting a background over an existing foreground succeeds")
	local rec = d:GetFloorTile(s1, 0, 0)
	check(rec.bg ~= nil and rec.bg.set == "fix" and rec.bg.tile == "b",
		"floorbg: the background is stored on the SAME cell record, under .bg")
	check(rec.set == "fix" and rec.tile == "a",
		"floorbg: the foreground is untouched by painting a background")

	-- Orientation normalizes the same way the foreground already does.
	d:PaintFloorBackground(s1, 0, 0, { set = "fix", tile = "b", rot = 450, flipY = true })
	local bg2 = d:GetFloorTile(s1, 0, 0).bg
	check(bg2.rot == 90 and bg2.flipY == true and bg2.flipX == nil,
		"floorbg: a repainted background normalizes rot/flip exactly like a foreground tile does")

	-- Erasing the background leaves the foreground intact.
	check(d:EraseFloorBackground(s1, 0, 0) == true,
		"floorbg: erasing an existing background reports the change")
	check(d:GetFloorTile(s1, 0, 0).bg == nil,
		"floorbg: the background is gone after erasing it")
	check(d:GetFloorTile(s1, 0, 0).set == "fix" and d:GetFloorTile(s1, 0, 0).tile == "a",
		"floorbg: the foreground survives erasing just the background")
	check(d:EraseFloorBackground(s1, 0, 0) == false,
		"floorbg: erasing an already-clear background reports no change")

	-- Repainting the FOREGROUND preserves a pre-existing background — an
	-- unrelated foreground touch-up shouldn't silently destroy it.
	d:PaintFloorBackground(s1, 0, 0, { set = "fix", tile = "b" })
	d:PaintFloorTile(s1, 0, 0, { set = "fix", tile = "a" })  -- foreground repaint, no bg in def
	check(d:GetFloorTile(s1, 0, 0).bg ~= nil and d:GetFloorTile(s1, 0, 0).bg.tile == "b",
		"floorbg: repainting the foreground preserves the existing background")

	-- Erasing the WHOLE cell (foreground erase) takes the background with it
	-- — no orphaned .bg reachable through the normal erase path.
	check(d:EraseFloorTile(s1, 0, 0) == true, "floorbg: (setup) erase the whole cell")
	check(d:GetFloorTile(s1, 0, 0) == nil,
		"floorbg: erasing the foreground removes the background too, nothing orphaned")

	-- A bulk-loaded def.bg (as Compile(extra)'s world-file path supplies) is
	-- accepted directly AND normalized, even with no pre-existing record.
	d:PaintFloorTile(s1, 1, 0, {
		set = "fix", tile = "a",
		bg = { set = "fix", tile = "b", rot = 0, flipX = false },
	})
	local bulkRec = d:GetFloorTile(s1, 1, 0)
	check(bulkRec.bg ~= nil and bulkRec.bg.set == "fix" and bulkRec.bg.tile == "b",
		"floorbg: a bulk-loaded def.bg is adopted directly")
	check(bulkRec.bg.rot == nil and bulkRec.bg.flipX == nil,
		"floorbg: a bulk-loaded def.bg with explicit default rot/flip normalizes away, same as a foreground tile")

	-- SurfaceTiles()'s clone protects the nested .bg too, not just the outer
	-- record.
	d:PaintFloorTile(s1, 2, 0, { set = "fix", tile = "a" })
	d:PaintFloorBackground(s1, 2, 0, { set = "fix", tile = "b" })
	local cloned = d:FloorTiles()
	for _, c in ipairs(cloned) do
		if c.cx == 2 and c.cy == 0 then
			c.bg.tile = "MUTATED"
		end
	end
	check(d:GetFloorTile(s1, 2, 0).bg.tile == "b",
		"floorbg: mutating a cloned cell's .bg does not reach back into stored state")
	end
	run()
end

-- ============================================================
-- Wall-tile background layer: PaintWallBackground/EraseWallBackground,
-- PaintWallTile's def.bg passthrough (both the bulk-load path and
-- preserve-on-repaint — PaintWallTile did not even fetch the OLD record
-- before this feature, unlike PaintSurfaceTile, so this also covers that
-- restructure), and WallTiles()'s clone covering the nested bg table too.
-- Mirrors the floorbg suite above exactly, wall-addressed. Frame-wrapped
-- per the register-ceiling convention above.
-- ============================================================
do
	local run = function()
	local d = SectorDocument.new("WallBg")
	local s1 = d:Sector({
		floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
		points = { {0,0}, {64,0}, {64,64}, {0,64} },
	})

	-- No foreground yet: PaintWallBackground refuses, no mutation.
	check(d:PaintWallBackground(s1, nil, 1, "mid", 0, 0, { set = "fix", tile = "a" }) == false,
		"wallbg: painting a background with no foreground tile there is refused")
	check(d:GetWallTile(s1, nil, 1, "mid", 0, 0) == nil,
		"wallbg: a refused background paint creates no cell at all")

	-- Paint a foreground, then a background.
	d:PaintWallTile(s1, nil, 1, "mid", 0, 0, { set = "fix", tile = "a" })
	check(d:PaintWallBackground(s1, nil, 1, "mid", 0, 0, { set = "fix", tile = "b" }) == true,
		"wallbg: painting a background over an existing foreground succeeds")
	local rec = d:GetWallTile(s1, nil, 1, "mid", 0, 0)
	check(rec.bg ~= nil and rec.bg.set == "fix" and rec.bg.tile == "b",
		"wallbg: the background is stored on the SAME cell record, under .bg")
	check(rec.set == "fix" and rec.tile == "a",
		"wallbg: the foreground is untouched by painting a background")

	-- Orientation normalizes the same way the foreground already does.
	d:PaintWallBackground(s1, nil, 1, "mid", 0, 0, { set = "fix", tile = "b", rot = 450, flipY = true })
	local bg2 = d:GetWallTile(s1, nil, 1, "mid", 0, 0).bg
	check(bg2.rot == 90 and bg2.flipY == true and bg2.flipX == nil,
		"wallbg: a repainted background normalizes rot/flip exactly like a foreground tile does")

	-- Erasing the background leaves the foreground intact.
	check(d:EraseWallBackground(s1, nil, 1, "mid", 0, 0) == true,
		"wallbg: erasing an existing background reports the change")
	check(d:GetWallTile(s1, nil, 1, "mid", 0, 0).bg == nil,
		"wallbg: the background is gone after erasing it")
	check(d:GetWallTile(s1, nil, 1, "mid", 0, 0).set == "fix" and d:GetWallTile(s1, nil, 1, "mid", 0, 0).tile == "a",
		"wallbg: the foreground survives erasing just the background")
	check(d:EraseWallBackground(s1, nil, 1, "mid", 0, 0) == false,
		"wallbg: erasing an already-clear background reports no change")

	-- Repainting the FOREGROUND preserves a pre-existing background — the
	-- exact restructure PaintWallTile needed (fetch the old record before
	-- overwriting), not just an added branch.
	d:PaintWallBackground(s1, nil, 1, "mid", 0, 0, { set = "fix", tile = "b" })
	d:PaintWallTile(s1, nil, 1, "mid", 0, 0, { set = "fix", tile = "a" })  -- foreground repaint, no bg in def
	check(d:GetWallTile(s1, nil, 1, "mid", 0, 0).bg ~= nil and d:GetWallTile(s1, nil, 1, "mid", 0, 0).bg.tile == "b",
		"wallbg: repainting the foreground preserves the existing background")

	-- Erasing the WHOLE cell (foreground erase) takes the background with it
	-- — no orphaned .bg reachable through the normal erase path.
	check(d:EraseWallTile(s1, nil, 1, "mid", 0, 0) == true, "wallbg: (setup) erase the whole cell")
	check(d:GetWallTile(s1, nil, 1, "mid", 0, 0) == nil,
		"wallbg: erasing the foreground removes the background too, nothing orphaned")

	-- A bulk-loaded def.bg (as Compile(extra)'s world-file path supplies) is
	-- accepted directly AND normalized, even with no pre-existing record —
	-- this is the fix that keeps a re-exported world file's wall background
	-- from being silently dropped on the next load.
	d:PaintWallTile(s1, nil, 1, "mid", 1, 0, {
		set = "fix", tile = "a",
		bg = { set = "fix", tile = "b", rot = 0, flipX = false },
	})
	local bulkRec = d:GetWallTile(s1, nil, 1, "mid", 1, 0)
	check(bulkRec.bg ~= nil and bulkRec.bg.set == "fix" and bulkRec.bg.tile == "b",
		"wallbg: a bulk-loaded def.bg is adopted directly")
	check(bulkRec.bg.rot == nil and bulkRec.bg.flipX == nil,
		"wallbg: a bulk-loaded def.bg with explicit default rot/flip normalizes away, same as a foreground tile")

	-- WallTiles()'s clone protects the nested .bg too, not just the outer
	-- record.
	d:PaintWallTile(s1, nil, 1, "mid", 2, 0, { set = "fix", tile = "a" })
	d:PaintWallBackground(s1, nil, 1, "mid", 2, 0, { set = "fix", tile = "b" })
	local cloned = d:WallTiles()
	for _, c in ipairs(cloned) do
		if c.cu == 2 and c.cv == 0 and c.edgePos == 1 then
			c.bg.tile = "MUTATED"
		end
	end
	check(d:GetWallTile(s1, nil, 1, "mid", 2, 0).bg.tile == "b",
		"wallbg: mutating a cloned cell's .bg does not reach back into stored state")
	end
	run()
end

-- ============================================================
-- Tileset.FromTexture: synthesizes a REAL single-tile tileset from a
-- Config/Textures.luau-shaped entry, for painting a raw texture as a whole
-- tile. Pure — takes the entry table directly rather than a registry key,
-- so it's testable with a plain fixture, same as every other Tileset
-- function (this suite never binds to live Config data). Frame-wrapped per
-- the register-ceiling convention above.
-- ============================================================
do
	local run = function()
	check(Tileset.FromTexture(nil) == nil, "fromtexture: a nil entry resolves to nil")
	check(Tileset.FromTexture({ name = "X", asset = "rbxassetid://1" }) == nil,
		"fromtexture: an entry with no declared imageW/imageH is not paintable yet")
	check(Tileset.FromTexture({ name = "X", asset = "rbxassetid://1", imageW = 64 }) == nil,
		"fromtexture: imageW alone (no imageH) is still not enough")

	local ts = Tileset.FromTexture({ name = "Brick", asset = "rbxassetid://42", imageW = 64, imageH = 32 })
	check(ts ~= nil, "fromtexture: a fully-declared entry synthesizes a real tileset")
	check(ts.image == "rbxassetid://42" and ts.name == "Brick",
		"fromtexture: image/name pass through from the entry")
	check(ts.tileW == 64 and ts.tileH == 32,
		"fromtexture: tileW/tileH are the texture's REAL dimensions, not a fake 1x1")
	check(ts.imageW == 64 and ts.imageH == 32, "fromtexture: imageW/imageH match tileW/tileH exactly (one whole tile)")
	check(ts.cellW == 16 and ts.cellH == 16, "fromtexture: cellW/cellH default to the standard 16px world footprint")

	local px, py, pw, ph = Tileset.PixelRect(ts, Tileset.TEXTURE_TILE_KEY)
	check(px == 0 and py == 0 and pw == 64 and ph == 32,
		"fromtexture: PixelRect on the synthesized tile covers the WHOLE real image, not one pixel")
	local uv = Tileset.UVRect(ts, Tileset.TEXTURE_TILE_KEY)
	local nonDegenerate = false
	for i = 1, 4 do
		for j = i + 1, 4 do
			if uv[i][1] ~= uv[j][1] or uv[i][2] ~= uv[j][2] then
				nonDegenerate = true
			end
		end
	end
	check(nonDegenerate,
		"fromtexture: UVRect's four corners are NOT all collapsed to one point (the exact way the fake-1x1 approach broke FP)")

	-- Explicit cellW/cellH override the 16px default (a raw texture painted
	-- at a larger footprint).
	local big = Tileset.FromTexture({ name = "Rug", asset = "rbxassetid://7", imageW = 128, imageH = 128, cellW = 32, cellH = 32 })
	check(big.cellW == 32 and big.cellH == 32, "fromtexture: explicit cellW/cellH override the 16px default")
	check(big.tileW == 128, "fromtexture: tileW still tracks the real image size regardless of cellW")

	check(Tileset.TEXTURE_PREFIX == "@texture_", "fromtexture: the texture-tileset prefix is the documented constant")
	check(not Tileset.TEXTURE_PREFIX:find(":"), "fromtexture: the prefix must stay filename-safe (no colon) — it doubles as a TileSurfaces .model.json filename")

	-- SPRITE_PREFIX: the same "@texture_"-style namespace, one config table
	-- over, so a decal-eligible Config/Sprites.luau entry can be painted as a
	-- whole tile too (SectorTilePalette's Decals tab). Same constant shape,
	-- same filename-safety requirement.
	check(Tileset.SPRITE_PREFIX == "@sprite_", "fromsprite: the sprite-tileset prefix is the documented constant")
	check(not Tileset.SPRITE_PREFIX:find(":"), "fromsprite: the prefix must stay filename-safe (no colon) — it doubles as a TileSurfaces .model.json filename")
	check(Tileset.SPRITE_PREFIX ~= Tileset.TEXTURE_PREFIX, "fromsprite: the two prefixes are distinct — no collision between the Textures.luau and Sprites.luau namespaces")

	-- FromTexture is already generic (any {name,asset,imageW,imageH}-shaped
	-- table, regardless of which config it came from) — confirm a
	-- Sprites.luau-SHAPED entry (extra sprite-only fields alongside the
	-- paint-relevant ones) synthesizes identically to a Textures.luau one.
	local spriteSet = Tileset.FromTexture({
		name = "Test Object", asset = "rbxassetid://88883333",
		imageW = 256, imageH = 256,
		width = 1.5, height = 1.5, collision = true, interactable = true,
	})
	check(spriteSet ~= nil, "fromsprite: a Sprites.luau-shaped entry (extra sprite-only fields) still synthesizes")
	check(spriteSet.tileW == 256 and spriteSet.tileH == 256, "fromsprite: tileW/tileH are still the real image size, unaffected by the sprite-only width/height fields")
	end
	run()
end

-- ============================================================
-- Tileset.FromColor: synthesizes a REAL single-tile tileset from a plain
-- 6-hex-digit color string, no Config lookup at all — a color is
-- self-describing. Pure, same headless-testable discipline as FromTexture.
-- ============================================================
do
	local run = function()
	check(Tileset.FromColor(nil) == nil, "fromcolor: a nil hex resolves to nil")
	check(Tileset.FromColor("") == nil, "fromcolor: an empty hex resolves to nil")
	check(Tileset.FromColor("ABC") == nil, "fromcolor: a too-short hex resolves to nil")
	check(Tileset.FromColor("ABCDEFF") == nil, "fromcolor: a too-long hex resolves to nil")
	check(Tileset.FromColor("GGGGGG") == nil, "fromcolor: non-hex characters resolve to nil")

	local red = Tileset.FromColor("FF0000")
	check(red ~= nil, "fromcolor: a well-formed hex synthesizes")
	check(red.colorR == 1 and red.colorG == 0 and red.colorB == 0, "fromcolor: colorR/G/B decode the hex correctly")
	check(red.image == nil, "fromcolor: image is nil — there is no real texture")

	local lower = Tileset.FromColor("ff0000")
	check(lower ~= nil and lower.colorR == 1 and lower.colorG == 0 and lower.colorB == 0,
		"fromcolor: hex parsing is case-insensitive")
	check(lower.name == red.name, "fromcolor: name normalizes to the same uppercase form regardless of input case")

	local mid = Tileset.FromColor("336699")
	check(math.abs(mid.colorR - 0x33 / 255) < 1e-9
		and math.abs(mid.colorG - 0x66 / 255) < 1e-9
		and math.abs(mid.colorB - 0x99 / 255) < 1e-9,
		"fromcolor: a mixed-channel hex decodes each byte independently")

	-- imageW/imageH must be REAL numbers, not nil: Tileset.UVRect divides by
	-- them unconditionally with no nil-guard, and SectorMeshBuilder calls
	-- UVRect for every painted floor/ceiling cell before checking anything
	-- else — nil here would crash the first-person mesh compiler the instant
	-- a color cell exists in a map. Caught by direct trace before shipping,
	-- not assumed; this assertion pins the fix down.
	check(type(red.imageW) == "number" and red.imageW > 0
		and type(red.imageH) == "number" and red.imageH > 0,
		"fromcolor: imageW/imageH are real positive dummy numbers, never nil")
	local uv = Tileset.UVRect(red, Tileset.TEXTURE_TILE_KEY)
	check(uv ~= nil, "fromcolor: UVRect does not crash/nil-out on a color tileset's dummy dimensions")

	check(red.cellW == Tileset.DEFAULT_TILE_PX and red.cellH == Tileset.DEFAULT_TILE_PX,
		"fromcolor: cellW/cellH default to the standard 16px world footprint")
	local big = Tileset.FromColor("00FF00", 32, 32)
	check(big.cellW == 32 and big.cellH == 32, "fromcolor: explicit cellW/cellH override the 16px default")

	check(Tileset.COLOR_PREFIX == "@color_", "fromcolor: the color-tileset prefix is the documented constant")
	check(not Tileset.COLOR_PREFIX:find(":"), "fromcolor: the prefix must stay filename-safe (no colon)")
	check(Tileset.COLOR_PREFIX ~= Tileset.TEXTURE_PREFIX and Tileset.COLOR_PREFIX ~= Tileset.SPRITE_PREFIX,
		"fromcolor: the color prefix is distinct from the other two synthetic namespaces")
	end
	run()
end

-- ============================================================
-- Sheets: one virtual tileset over several uploaded pieces (Tileset SHEETS).
-- Fixtures are registered into the harness's empty Tilesets registry and
-- removed at the end, so nothing here depends on the shipped config.
-- ============================================================
do
	local run = function()
	-- An 8x4 sheet: a 2x2 hi-res piece over the top-left of a 4x4 piece, and a
	-- second 4x4 piece to its right. Listing order is priority.
	Tilesets.fx_hi = { image = "rbxassetid://1", imageW = 128, imageH = 128,
		tileW = 64, tileH = 64, cellW = 16, cellH = 16, autoGrid = true, tiles = {} }
	Tilesets.fx_lo = { image = "rbxassetid://2", imageW = 128, imageH = 128,
		tileW = 32, tileH = 32, cellW = 16, cellH = 16, autoGrid = true, tiles = {} }
	Tilesets.fx_b = { image = "rbxassetid://3", imageW = 128, imageH = 128,
		tileW = 32, tileH = 32, cellW = 16, cellH = 16, autoGrid = true, tiles = {} }
	Tilesets.fx_sheet = { name = "Fixture Sheet", cellW = 16, cellH = 16, sheet = {
		cols = 8, rows = 4,
		pieces = {
			{ set = "fx_hi", col = 0, row = 0 },
			{ set = "fx_lo", col = 0, row = 0 },
			{ set = "fx_b",  col = 4, row = 0 },
		},
		used = { "########", "#######.", "########", "........" },
		regions = { { name = "Left \"wall\"", col = 0, row = 0, cols = 4, rows = 3 } },
	} }
	local sheet = Tilesets.fx_sheet

	check(Tileset.IsSheet(sheet) and not Tileset.IsSheet(Tilesets.fx_lo),
		"sheet: IsSheet tells a sheet from an ordinary tileset")
	local okV, errsV = Tileset.Validate(sheet, "fx_sheet")
	check(okV, "sheet: a well-formed sheet validates (" .. tostring(errsV[1]) .. ")")

	local p, k = Tileset.SheetPiece(sheet, 1, 1)
	check(p == "fx_hi" and k == "r1c1", "sheet: an earlier-listed piece wins where pieces overlap")
	p, k = Tileset.SheetPiece(sheet, 2, 1)
	check(p == "fx_lo" and k == "r1c2", "sheet: past the hi-res piece, the next piece covers")
	p, k = Tileset.SheetPiece(sheet, 5, 3)
	check(p == "fx_b" and k == "r3c1", "sheet: a piece's key is LOCAL to it (sheet col 5 = piece col 1)")
	check(Tileset.SheetPiece(sheet, 8, 0) == nil, "sheet: a cell no piece covers resolves to nil")

	local rset, rname, rkey = Tileset.ResolveTile("fx_sheet", "r2c6")
	check(rset == Tilesets.fx_b and rname == "fx_b" and rkey == "r2c2",
		"sheet: ResolveTile returns the covering piece's set, name and local key")
	rset, rname, rkey = Tileset.ResolveTile("fx_lo", "r0c0")
	check(rset == Tilesets.fx_lo and rname == "fx_lo" and rkey == "r0c0",
		"sheet: ResolveTile passes an ordinary tileset straight through")
	check(Tileset.ResolveTile("fx_sheet", "notakey") == nil,
		"sheet: a non-positional key on a sheet resolves to nil")

	local sn, sk = Tileset.ToSheetKey("fx_b", "r0c1")
	check(sn == "fx_sheet" and sk == "r0c5", "sheet: ToSheetKey maps old piece paint back onto the sheet grid")
	sn, sk = Tileset.ToSheetKey("fx_lo", "r0c0")
	check(sn == "fx_sheet" and sk == "r0c0",
		"sheet: ToSheetKey maps by the piece's OWN offset even where a hi-res piece now wins")
	sn, sk = Tileset.ToSheetKey("fixture_unrelated", "r0c0")
	check(sn == "fixture_unrelated" and sk == "r0c0", "sheet: ToSheetKey passes a non-piece through unchanged")

	check(Tileset.SheetUsed(sheet, 0, 0) and not Tileset.SheetUsed(sheet, 7, 1)
		and not Tileset.SheetUsed(sheet, 0, 3), "sheet: the used mask hides exactly its '.' cells")

	-- Validate: each structural fault is reported, by name.
	local function firstErr(mut)
		local s = { cellW = 16, cellH = 16, sheet = table.clone(sheet.sheet) }
		mut(s.sheet)
		local ok, errs = Tileset.Validate(s, "bad")
		return not ok and errs[1] or nil
	end
	check(firstErr(function(s) s.pieces = { { set = "nope", col = 0, row = 0 } } end) ~= nil,
		"sheet: Validate reports a piece missing from the registry")
	check(firstErr(function(s) s.pieces = { { set = "fx_b", col = 6, row = 0 } } end) ~= nil,
		"sheet: Validate reports a piece overhanging the sheet")
	check(firstErr(function(s) s.used = { "########" } end) ~= nil,
		"sheet: Validate reports a used mask with the wrong row count")
	check(firstErr(function(s) s.regions = { { name = "x", col = 6, row = 0, cols = 4, rows = 1 } } end) ~= nil,
		"sheet: Validate reports a region overhanging the sheet")
	Tilesets.fx_big = { image = "rbxassetid://4", imageW = 128, imageH = 128,
		tileW = 32, tileH = 32, cellW = 32, cellH = 32, autoGrid = true, tiles = {} }
	check(firstErr(function(s) s.pieces = { { set = "fx_big", col = 0, row = 0 } } end) ~= nil,
		"sheet: Validate reports a piece whose world cell size disagrees with the sheet")

	-- Regions print as a pasteable config block that rebuilds the same list.
	local text = Tileset.SerializeSheetRegions("fx_sheet", sheet)
	local f = loadstring("local Tilesets = ...\n" .. text .. "\nreturn Tilesets")
	local rebuilt = f and f({ fx_sheet = { sheet = {} } })
	local r1 = rebuilt and rebuilt.fx_sheet.sheet.regions[1]
	check(r1 ~= nil and r1.name == "Left \"wall\"" and r1.col == 0 and r1.cols == 4 and r1.rows == 3,
		"sheet: SerializeSheetRegions round-trips through Lua, quotes in names included")

	-- Compile translates sheet cells to pieces; the DOCUMENT keeps sheet keys.
	local d = SectorDocument.new("SheetFixture")
	local s = d:Sector({ floorZ = 0, ceilZ = 32, floorTex = "f", wallTex = "w",
		points = { {0,0}, {64,0}, {64,64}, {0,64} } })
	d:PaintFloorTile(s, 0, 0, { set = "fx_sheet", tile = "r1c1" })
	d:PaintFloorTile(s, 1, 0, { set = "fx_sheet", tile = "r2c6", bg = { set = "fx_sheet", tile = "r0c2" } })
	d:PaintFloorTile(s, 2, 0, { set = "fx_sheet", tile = "r0c9" })  -- no piece covers col 9
	d:PaintFloorTile(s, 3, 0, { set = "fx_lo", tile = "r3c3" })     -- old piece paint, untouched
	d:PaintWallTile(s, nil, 1, "mid", 0, 0, { set = "fx_sheet", tile = "r0c5" })
	local compiled = d:Compile()
	local byCx = {}
	for _, c in ipairs(compiled.surfaceTiles.floor) do byCx[c.cx] = c end
	check(byCx[0] and byCx[0].set == "fx_hi" and byCx[0].tile == "r1c1",
		"sheet compile: a floor cell leaves as its covering piece")
	check(byCx[1] and byCx[1].set == "fx_b" and byCx[1].tile == "r2c2"
		and byCx[1].bg and byCx[1].bg.set == "fx_lo" and byCx[1].bg.tile == "r0c2",
		"sheet compile: a cell's background is translated independently of its foreground")
	check(byCx[2] == nil, "sheet compile: a cell no piece covers is dropped from the compiled map")
	check(byCx[3] and byCx[3].set == "fx_lo" and byCx[3].tile == "r3c3",
		"sheet compile: paint stored against a piece directly is left alone")
	local wall = compiled.surfaceTiles.wall and compiled.surfaceTiles.wall[1]
	check(wall and wall.set == "fx_b" and wall.tile == "r0c1", "sheet compile: wall cells translate too")
	local kept = d:GetSurfaceTile("floor", s, 1, 0)
	check(kept.set == "fx_sheet" and kept.tile == "r2c6" and kept.bg.set == "fx_sheet",
		"sheet compile: the document itself still stores sheet keys")
	check(d:GetSurfaceTile("floor", s, 2, 0) ~= nil,
		"sheet compile: an uncovered cell survives in the document (report, don't destroy)")
	local ser = d:Serialize()
	check(string.find(ser, "\"fx_sheet\"", 1, true) and not string.find(ser, "\"fx_hi\"", 1, true),
		"sheet compile: Serialize exports sheet keys, never the pieces they resolved to")

	-- Mesh grouping still keys on the PIECE texture — sheets add no groups.
	local plan = SectorMeshBuilder.BuildPlan(SectorMap.new(compiled))
	local texes = {}
	for _, g in ipairs(plan.groups) do
		if g.tex then texes[g.tex] = (texes[g.tex] or 0) + 1 end
	end
	check(texes["rbxassetid://1"] == 1 and texes["rbxassetid://3"] == 1,
		"sheet mesh: compiled sheet cells group by their piece's atlas texture")

	for _, key in ipairs({ "fx_hi", "fx_lo", "fx_b", "fx_big", "fx_sheet" }) do
		Tilesets[key] = nil
	end
	end
	run()
end

if failed then
	error("SECTOR SMOKE TESTS FAILED")
end
print("ALL SECTOR SMOKE TESTS PASSED")
