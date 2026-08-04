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
doc:SetMusic("music_theme_a")
print(doc:Serialize())
LUAU
} > "$GEN"

SERIALIZED="$(luau "$GEN")"

{
	echo 'local SectorMapBuilder = (function()'
	grep -v '^--!' "$TD/Core/SectorMapBuilder.luau"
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

if failed then
	error("SECTOR SERIALIZE ROUND-TRIP TEST FAILED")
end
print("SECTOR SERIALIZE ROUND-TRIP TEST PASSED")
LUAU
} > "$OUT"

luau "$OUT"
