-- Assertions appended to the assembled smoke script. Upvalues available:
-- SectorMapBuilder, SectorMap, FlatData, StepData, GauntletData.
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

if failed then
	error("SECTOR SMOKE TESTS FAILED")
end
print("ALL SECTOR SMOKE TESTS PASSED")
