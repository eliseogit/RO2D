#!/bin/sh
# SectorDocument:Serialize() round-trip test (editor Phase 8): the CLI's
# Luau has no load()/io/os (matches Roblox's actual sandboxed runtime — a
# published game can't loadstring either), so a generated Luau *string*
# can't be executed from within the SAME process that generated it. This
# runs two genuinely separate `luau` invocations instead: the first builds a
# test document exercising sectors/holes/edge-overrides/offsetU-V/objects/
# emitters/interactables/exits/decals/spawn and prints ONLY its Serialize()
# output; the second splices that CAPTURED TEXT in as a real inlined module
# (the same "local X = (function() ... end)()" convention sector-smoke.sh
# already uses for world files) and asserts the reloaded compiled table
# matches what the first pass's document was built to produce. This is a
# genuine round trip through the real toolchain, not a same-process shortcut.
#
# Run from anywhere: sh src/tests/sector-serialize-roundtrip.sh
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TD="$ROOT/shared/TDFrame"
GEN="$(mktemp /tmp/sector-serialize-gen.XXXXXX.luau)"
OUT="$(mktemp /tmp/sector-serialize-check.XXXXXX.luau)"
trap 'rm -f "$GEN" "$OUT"' EXIT

{
	echo 'local SectorMapBuilder = (function()'
	grep -v '^--!' "$TD/Core/SectorMapBuilder.luau"
	echo 'end)()'
	# SectorDocument requires Tileset (surface tiles need its cell math), so it
	# must be inlined FIRST — a stripped require resolves to the harness local of
	# the same name, which has to already be in scope. Compile resolves SHEET
	# cells through Tileset.Get, so its stripped Config/Tilesets require gets an
	# empty registry to index (see sector-smoke.sh).
	echo 'local Tilesets = {}'
	echo 'local Tileset = (function()'
	grep -v "require(script" "$TD/Core/Tileset.luau"
	echo 'end)()'
	echo 'local SectorDocument = (function()'
	grep -v "require(script" "$TD/Core/SectorDocument.luau"
	echo 'end)()'
	cat <<'LUAU'
local doc = SectorDocument.new("RoundTripFixture")
local sid = doc:Sector({
	floorZ = 0, ceilZ = 16, floorTex = "f", ceilTex = "c", wallTex = "w",
	points = { {0,0}, {64,0}, {64,64}, {0,64} },
	holes = { { {16,16}, {32,16}, {32,32}, {16,32} } },
})
doc:SetEdgeTexture(sid, 1, "wall", "edgeTex")
doc:SetEdgeOffset(sid, 1, 8, 4)
doc:SetSpawn(10, 10, 0.5)
doc:AddObject({ type = "test_object", x = 5, y = 5 })
doc:AddEmitter({ x = 8, y = 8, radius = 4, intensity = 0.7 })
doc:AddInteractable({ x = 2, y = 2, dialogue = { "hi", "there" } })
doc:AddExit({ x = 1, y = 1, targetMap = "Other", spawnX = 3, spawnY = 3 })
doc:AddDecal({ surface = "floor", sectorId = sid, x = 20, y = 20, width = 8, height = 8, tex = "d" })
doc:AddSound({ x = 30, y = 30, sound = "test_loop", volume = 0.8, radius = 6 })
doc:AddCamCue({ x = 40, y = 40, radius = 4, targetX = 50, targetY = 50, duration = 1.5,
	zoom = 3, holdSeconds = 2, returnDuration = 0.6, freezePlayer = true })
doc:SetMusic("music_theme_a")
doc:SetDefaultCameraPose(12, 14, 2.5)
-- Painted surface tiles, deliberately authored OUT of sorted order and with a
-- default-valued rot/flip on one of them: the round trip has to prove both the
-- deterministic re-ordering and the default-normalization survive a real
-- Serialize -> reload cycle, not just an in-process call.
doc:PaintFloorTile(sid, 3, 1, { set = "interior", tile = "carpet_c", rot = 90, flipX = true })
doc:PaintFloorTile(sid, 0, 0, { set = "interior", tile = "floor_plain", rot = 0, flipY = false })
doc:PaintFloorTile(sid, 1, 0, { set = "interior", tile = "wood_v" })
-- Ceiling and wall layers, same out-of-order/default-valued treatment. The wall
-- pair specifically covers the two fields the flat layers have no equivalent of:
-- `part` (which of a linedef's quads) and an explicit holeIndex, whose ABSENCE
-- on the outer-loop cell has to survive too — a nil that came back as 0 would
-- silently re-address the cell onto a hole loop.
doc:PaintFloorTile(sid, 4, 1, { set = "interior", tile = "wood_h", unclipped = true })
-- Background layer on that same unclipped cell — the case it exists for.
doc:PaintFloorBackground(sid, 4, 1, { set = "interior", tile = "wood_v", rot = 180 })
doc:PaintCeilingTile(sid, 2, 0, { set = "interior", tile = "stone_rough", flipY = true })
doc:PaintCeilingTile(sid, 0, 0, { set = "interior", tile = "floor_tiled", rot = 0 })
doc:PaintWallTile(sid, nil, 2, "mid", 1, 0, { set = "interior", tile = "wood_h", rot = 180 })
-- Background layer on that same wall cell — the explicit-alternate-texture
-- case it exists for.
doc:PaintWallBackground(sid, nil, 2, "mid", 1, 0, { set = "interior", tile = "wood_v", rot = 90 })
doc:PaintWallTile(sid, 1, 1, "lower", 0, 2, { set = "interior", tile = "wood_h" })
print(doc:Serialize())
LUAU
} > "$GEN"

SERIALIZED="$(luau "$GEN")"

{
	echo 'local SectorMapBuilder = (function()'
	grep -v '^--!' "$TD/Core/SectorMapBuilder.luau"
	echo 'end)()'
	# SectorDocument requires Tileset (surface tiles need its cell math), so it
	# must be inlined FIRST — a stripped require resolves to the harness local of
	# the same name, which has to already be in scope. Compile resolves SHEET
	# cells through Tileset.Get, so its stripped Config/Tilesets require gets an
	# empty registry to index (see sector-smoke.sh).
	echo 'local Tilesets = {}'
	echo 'local Tileset = (function()'
	grep -v "require(script" "$TD/Core/Tileset.luau"
	echo 'end)()'
	echo 'local SectorDocument = (function()'
	grep -v "require(script" "$TD/Core/SectorDocument.luau"
	echo 'end)()'
	echo 'local RoundTripData = (function()'
	echo "$SERIALIZED"
	echo 'end)()'
	cat <<'LUAU'
local failed = false
local function check(cond, msg)
	if cond then
		print("PASS  " .. msg)
	else
		print("FAIL  " .. msg)
		failed = true
	end
end

check(#RoundTripData.vertices == 8, "roundtrip: 8 vertices (4 outer + 4 hole)")
check(#RoundTripData.linedefs == 8, "roundtrip: 8 linedefs (4 outer + 4 hole)")
check(#RoundTripData.sectors == 1, "roundtrip: 1 sector")
check(RoundTripData.spawnX == 10 and RoundTripData.spawnY == 10 and RoundTripData.spawnAngle == 0.5,
	"roundtrip: spawn survives Serialize()")
check(RoundTripData.sidedefs[1].midTex == "edgeTex", "roundtrip: SetEdgeTexture survives Serialize()")
check(RoundTripData.sidedefs[1].offsetU == 8 and RoundTripData.sidedefs[1].offsetV == 4,
	"roundtrip: SetEdgeOffset survives Serialize()")
check(#RoundTripData.objects == 1 and RoundTripData.objects[1].type == "test_object"
	and RoundTripData.objects[1].x == 5, "roundtrip: objects survive Serialize()")
check(#RoundTripData.emitters == 1 and RoundTripData.emitters[1].radius == 4,
	"roundtrip: emitters survive Serialize()")
check(#RoundTripData.interactables == 1 and RoundTripData.interactables[1].dialogue[2] == "there",
	"roundtrip: interactables (incl. nested dialogue array) survive Serialize()")
check(#RoundTripData.exits == 1 and RoundTripData.exits[1].targetMap == "Other",
	"roundtrip: exits survive Serialize()")
check(#RoundTripData.decals == 1 and RoundTripData.decals[1].tex == "d",
	"roundtrip: decals survive Serialize()")
check(#RoundTripData.sounds == 1 and RoundTripData.sounds[1].sound == "test_loop"
	and RoundTripData.sounds[1].volume == 0.8 and RoundTripData.sounds[1].radius == 6,
	"roundtrip: sound entities survive Serialize()")
check(RoundTripData.music == "music_theme_a", "roundtrip: the per-map music key survives Serialize()")
check(#RoundTripData.camcues == 1 and RoundTripData.camcues[1].targetX == 50
	and RoundTripData.camcues[1].duration == 1.5 and RoundTripData.camcues[1].holdSeconds == 2
	and RoundTripData.camcues[1].freezePlayer == true,
	"roundtrip: camera cue entities survive Serialize()")
check(RoundTripData.camDefaultX == 12 and RoundTripData.camDefaultY == 14 and RoundTripData.camDefaultZoom == 2.5,
	"roundtrip: the default camera pose survives Serialize()")

local tiles = RoundTripData.surfaceTiles and RoundTripData.surfaceTiles.floor
check(tiles ~= nil and #tiles == 4, "roundtrip: painted floor tiles survive Serialize()")
check(tiles and tiles[4].unclipped == true and tiles[4].cx == 4,
	"roundtrip: the unclipped flag survives a real reload")
check(tiles and tiles[4].bg ~= nil and tiles[4].bg.set == "interior"
	and tiles[4].bg.tile == "wood_v" and tiles[4].bg.rot == 180,
	"roundtrip: a floor cell's background layer survives a real reload")
check(tiles and tiles[1].bg == nil,
	"roundtrip: a cell with no background carries no bg field at all")
check(tiles and tiles[1].unclipped == nil,
	"roundtrip: ordinary cells still carry no unclipped field, so old maps re-export unchanged")
check(tiles and tiles[1].cx == 0 and tiles[1].cy == 0
	and tiles[2].cx == 1 and tiles[3].cx == 3,
	"roundtrip: tiles come back in (sectorId, cy, cx) order regardless of paint order")
check(tiles and tiles[1].set == "interior" and tiles[1].tile == "floor_plain",
	"roundtrip: a tile's set/tile KEYS survive (not resolved to asset ids)")
check(tiles and tiles[3].rot == 90 and tiles[3].flipX == true,
	"roundtrip: rotation and flip survive Serialize()")
check(tiles and tiles[1].rot == nil and tiles[1].flipY == nil,
	"roundtrip: default rot/flip stay absent through a real reload, so re-export is stable")

local ceil = RoundTripData.surfaceTiles and RoundTripData.surfaceTiles.ceiling
check(ceil ~= nil and #ceil == 2, "roundtrip: painted ceiling tiles survive Serialize()")
check(ceil and ceil[1].cx == 0 and ceil[2].cx == 2,
	"roundtrip: ceiling tiles come back sorted, independently of the floor layer")
check(ceil and ceil[2].flipY == true and ceil[1].rot == nil,
	"roundtrip: ceiling orientation survives, and its defaults still normalize away")
check(#tiles == 4 and #ceil == 2,
	"roundtrip: the two flat layers stay separate through a real reload, not merged")

local walls = RoundTripData.surfaceTiles and RoundTripData.surfaceTiles.wall
check(walls ~= nil and #walls == 2, "roundtrip: painted wall tiles survive Serialize()")
check(walls and walls[1].holeIndex == nil and walls[1].edgePos == 2 and walls[1].part == "mid"
	and walls[1].cu == 1 and walls[1].cv == 0,
	"roundtrip: an outer-loop wall cell's full address survives, holeIndex still absent")
check(walls and walls[1].rot == 180, "roundtrip: wall tile rotation survives Serialize()")
check(walls and walls[1].bg ~= nil and walls[1].bg.set == "interior"
	and walls[1].bg.tile == "wood_v" and walls[1].bg.rot == 90,
	"roundtrip: a wall cell's background layer survives a real reload")
check(walls and walls[2].bg == nil,
	"roundtrip: a wall cell with no background carries no bg field at all")
check(walls and walls[2].holeIndex == 1 and walls[2].part == "lower" and walls[2].cv == 2,
	"roundtrip: a hole-loop wall cell keeps its holeIndex and part, and sorts after the outer loop's")

if failed then
	error("SECTOR SERIALIZE ROUND-TRIP TEST FAILED")
end
print("SECTOR SERIALIZE ROUND-TRIP TEST PASSED")
LUAU
} > "$OUT"

luau "$OUT"
