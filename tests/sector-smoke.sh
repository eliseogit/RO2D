#!/bin/sh
# Sector-engine smoke test: runs the pure-logic sector modules (SectorMapBuilder,
# SectorMap, the three test maps) under the luau CLI with tiny Roblox-global shims,
# then executes tests/sector-asserts.luau against them. No Studio needed.
#
# Requires the `luau` CLI (brew install luau). Run from anywhere:
#   sh src/tests/sector-smoke.sh
#
# Map/module sources are inlined as function expressions with their
# script-relative require lines stripped (the CLI has no Instance tree); the
# harness's own locals stand in for the requires.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TD="$ROOT/shared/TDFrame"
OUT="$(mktemp /tmp/sector-smoke.XXXXXX.luau)"
trap 'rm -f "$OUT"' EXIT

{
	echo 'warn = function(...) print("[warn]", ...) end'
	echo 'Rect = { new = function(x0, y0, x1, y1) return { Min = {X = x0, Y = y0}, Max = {X = x1, Y = y1} } end }'
	echo 'local SectorMapBuilder = (function()'
	grep -v '^--!' "$TD/Core/SectorMapBuilder.luau"
	echo 'end)()'
	# Surface-painting atlas math. Inlined BEFORE SectorDocument, which requires
	# it: a stripped require resolves to the harness local of the same name, and
	# a local declared LATER would not be in scope inside this function body.
	# Its own Config/Tilesets require is stripped like every other module's —
	# nothing here calls Tileset.Get (the one function that needs it), because
	# the assertions run against FIXTURE tilesets declared in
	# sector-asserts.luau rather than the shipped config: a test bound to live
	# config goes stale every time an artist adds a tile, which is the same trap
	# the shipped-map magic numbers fell into.
	# One exception: SectorDocument:Compile resolves SHEET cells through
	# Tileset.Get, so the stripped Config/Tilesets require needs SOMETHING to
	# index. An empty registry stands in; sheet tests register fixtures into it.
	echo 'local Tilesets = {}'
	echo 'local Tileset = (function()'
	grep -v "require(script" "$TD/Core/Tileset.luau"
	echo 'end)()'
	echo 'local SectorDocument = (function()'
	grep -v "require(script" "$TD/Core/SectorDocument.luau"
	echo 'end)()'
	echo 'local SectorEditPicking2D = (function()'
	cat "$TD/Core/SectorEditPicking2D.luau"
	echo 'end)()'
	echo 'local SectorEditDefaults = (function()'
	cat "$TD/Core/SectorEditDefaults.luau"
	echo 'end)()'
	echo 'local SectorMap = (function()'
	grep -v '^--!' "$TD/Core/SectorMap.luau"
	echo 'end)()'
	echo 'local SectorMover = (function()'
	grep -v '^--!' "$TD/Core/SectorMover.luau"
	echo 'end)()'
	echo 'local SectorAcoustics = (function()'
	grep -v '^--!' "$TD/Core/SectorAcoustics.luau"
	echo 'end)()'
	echo 'local CameraDirector = (function()'
	cat "$TD/Core/CameraDirector.luau"
	echo 'end)()'
	echo 'local CameraCues = (function()'
	cat "$TD/Core/CameraCues.luau"
	echo 'end)()'
	# Not a sector module, but pure Luau with no requires and no Roblox globals
	# beyond the `warn` shim above — so its transition contract is testable here.
	echo 'local GameStateMachine = (function()'
	grep -v '^--!' "$TD/Core/GameStateMachine.luau"
	echo 'end)()'
	echo 'local SectorGeometry = (function()'
	grep -v '^--!' "$TD/Core/SectorGeometry.luau"
	echo 'end)()'
	echo 'local SectorPicking3D = (function()'
	grep -v "require(script" "$TD/Core/SectorPicking3D.luau"
	echo 'end)()'
	echo 'local SectorWorldBuilder = (function()'
	grep -v "require(script" "$TD/Core/SectorWorldBuilder.luau"
	echo 'end)()'
	echo 'local SectorMeshBuilder = (function()'
	grep -v "require(script" "$TD/Core/SectorMeshBuilder.luau"
	echo 'end)()'
	echo 'local SectorRaycaster = (function()'
	grep -v '^--!' "$TD/Core/SectorRaycaster.luau"
	echo 'end)()'
	echo 'local FlatData = (function()'
	grep -v 'SectorDocument = require' "$TD/World/SectorFlat.luau"
	echo 'end)()'
	echo 'local StepData = (function()'
	grep -v 'SectorDocument = require' "$TD/World/SectorStep.luau"
	echo 'end)()'
	echo 'local GauntletData = (function()'
	grep -v 'SectorDocument = require' "$TD/World/SectorGauntlet.luau"
	echo 'end)()'
	cat "$ROOT/tests/sector-asserts.luau"
} > "$OUT"

luau "$OUT"
