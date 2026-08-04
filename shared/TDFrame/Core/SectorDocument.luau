-- SectorDocument: mutable, ID-keyed successor to SectorMapBuilder — the live
-- authoring model the level editor edits directly. SectorMapBuilder is a
-- one-shot "call Sector() N times then Compile()" builder with no concept of
-- "this specific vertex" persisting across calls; an editor needs to reference
-- and mutate the SAME vertex/sector/object across many frames (drag a shared
-- corner, retexture a sector, move an object), so every entity here gets a
-- stable generated id instead of relying on array order.
--
-- Compile() does NOT reimplement the weld/orientation/winding algorithm —
-- it resolves this document's ID-based storage back into the exact
-- {points, holes, ...} shape SectorMapBuilder:Sector() already accepts, feeds
-- a scratch SectorMapBuilder instance, and returns ITS :Compile() output
-- verbatim. SectorMapBuilder's own weld/orientation/winding logic is
-- untouched (Phase 3 only extended its point-table override syntax to also
-- carry offsetU/offsetV through, alongside the pre-existing texture
-- overrides — additive, zero risk to the weld/orientation algorithm itself).
-- This means: the proven weld-by-coordinate-grain / auto-orientation /
-- T-junction-warning behavior is inherited for free, and two document
-- vertices that are moved to the same rounded coordinate still weld
-- correctly with no special case, exactly like today's implicit coordinate
-- sharing.
--
-- Shared-vertex identity (dragging one corner moves every sector that shares
-- it) comes from :Sector() interning each authored point through the SAME
-- coordinate-grain dedup SectorMapBuilder uses internally (VERTEX_GRAIN),
-- keyed at the DOCUMENT level: two Sector() calls authoring the same
-- coordinate resolve to one document vertex id. This is why migrating a
-- world file (Phase 2) is a mechanical require-path swap — hand-authored
-- shared boundaries (identical literal coordinates in both sectors) weld into
-- one document vertex exactly as they weld into one compiled linedef today.
-- Interactive editing (later phases) instead uses the explicit AddVertex/
-- MoveVertex primitives, which do NOT dedup — a live-edited vertex is a
-- specific id, not a coordinate to be merged.
--
-- offsetU/offsetV: stored per-edge here (SetEdgeOffset) and threaded straight
-- through to the compiled sidedefs via the same point-table override
-- mechanism as wallTex/upperTex/lowerTex (resolveLoop below carries them onto
-- the reconstructed point tables; SectorMapBuilder's makeSidedef reads them
-- off the edge). World px units, consumed by SectorMeshBuilder's wall UV math.
local SectorMapBuilder = require(script.Parent.SectorMapBuilder)

local SectorDocument = {}
SectorDocument.__index = SectorDocument

-- Matches SectorMapBuilder's own dedup grain, so document-level vertex
-- sharing agrees with what Compile()'s scratch builder would weld anyway.
local VERTEX_GRAIN = 0.01

local function gridKey(x, y)
	local kx = math.floor(x / VERTEX_GRAIN + 0.5)
	local ky = math.floor(y / VERTEX_GRAIN + 0.5)
	return kx .. "," .. ky
end

-- Every vertex coordinate in this engine is conventionally a whole world
-- pixel — every hand-authored world file uses integers, and the 2-D
-- top-down renderer's EditableImage rasterizer (SectorTopDown.buildRaster)
-- allocates its pixel buffer from map.bounds' width/height, which is derived
-- straight from vertex coordinates; a single non-integer vertex anywhere in
-- the map makes that width/height non-integer, which throws
-- "WritePixelsBuffer expects buffer length to equal size.X * size.Y * 4
-- bytes" the next time the map is rasterized. The level editor's mouse-to-
-- world conversion (SectorEditPicking2D.ScreenToWorld) produces arbitrary
-- floats, with nothing rounding them before they become a real vertex —
-- rounded here, at the one place every vertex coordinate must pass through
-- (AddVertex/MoveVertex/SplitEdge/internVertex below), so every current and
-- future caller is protected by construction rather than needing to
-- remember to round at each UI call site. A no-op for hand-authored content,
-- which is already integer-valued.
local function roundPx(x: number): number
	return math.floor(x + 0.5)
end

function SectorDocument.new(name: string)
	return setmetatable({
		_name   = name,
		_nextId = 1,

		_vertices    = {},  -- [id] = {x, y}
		_vertexByKey = {},  -- grain-rounded coord key -> id (Sector()-time dedup only)
		_vertexRefs  = {},  -- [id] = { {sectorId, holeIndex (nil = outer loop), pos}, ... }

		_sectors      = {},  -- [id] = { floorZ, ceilZ, light, floorTex, ceilTex, wallTex,
		                     --          loop = {vid,...}, holes = {{vid,...},...},
		                     --          edgeOverrides = {[pos]={wallTex,upperTex,lowerTex,offsetU,offsetV}},
		                     --          holeEdgeOverrides = {[hi]={[pos]=...}} }
		_sectorOrder  = {},  -- authored order = final compiled sector index

		_objects        = {}, _objectOrder        = {},
		_emitters       = {}, _emitterOrder       = {},
		_interactables  = {}, _interactableOrder  = {},
		_exits          = {}, _exitOrder          = {},
		_decals         = {}, _decalOrder         = {},
		_sounds         = {}, _soundOrder         = {},

		_spawnX = nil, _spawnY = nil, _spawnAngle = nil,
		_music = nil,  -- Config/Sounds.luau KEY for the map's ambient music bed
	}, SectorDocument)
end

local function nextId(self)
	local id = self._nextId
	self._nextId += 1
	return id
end

-- ============================================================
-- Vertices
-- ============================================================

-- Always creates a fresh id, no coordinate dedup — for interactive editing
-- (inserting a new vertex on an edge, splitting a loop). Authoring via
-- :Sector() uses the deduping _internVertex below instead.
function SectorDocument:AddVertex(x: number, y: number): number
	local id = nextId(self)
	self._vertices[id] = { x = roundPx(x), y = roundPx(y) }
	self._vertexRefs[id] = {}
	return id
end

function SectorDocument:GetVertex(id: number): (number, number)
	local v = self._vertices[id]
	return v.x, v.y
end

function SectorDocument:MoveVertex(id: number, x: number, y: number)
	local v = self._vertices[id]
	v.x, v.y = roundPx(x), roundPx(y)
end

-- Every {sectorId, holeIndex, pos} referencing this vertex — the query a live
-- drag uses to find every sector that must re-preview/recompile.
function SectorDocument:VertexRefs(id: number)
	return self._vertexRefs[id]
end

function SectorDocument:RemoveVertex(id: number)
	local refs = self._vertexRefs[id]
	assert(refs and #refs == 0, "SectorDocument: vertex " .. id .. " is still referenced by a sector")
	self._vertices[id] = nil
	self._vertexRefs[id] = nil
end

-- The mandatory pre-check before calling RemoveVertex: it hard-asserts
-- (uncaught, not pcall-guarded) if the vertex is still part of any sector
-- loop, so editor code must never call it unconditionally on a selection.
function SectorDocument:CanRemoveVertex(id: number): boolean
	return #self._vertexRefs[id] == 0
end

-- Inserts a fresh vertex at (x,y) into sectorId's loop (or holes[holeIndex]),
-- immediately after edgePos — i.e. splitting the edge loop[edgePos]->
-- loop[edgePos+1 wrapping] into two. No coordinate dedup (same "explicit id
-- for interactive edits" policy as AddVertex; this is in fact the exact use
-- case AddVertex's own header comment already named). Renumbers every OTHER
-- vertex-ref for this (sectorId, holeIndex) whose pos sits past the split
-- point (their position in the loop array is about to shift by one), and
-- shifts+copies edgeOverrides/holeEdgeOverrides bucket keys so BOTH new
-- half-edges inherit the original edge's texture instead of one going blank.
-- table.insert at edgePos == #loop naturally appends (wraps correctly with no
-- special-casing, since the last edge wraps loop[n]->loop[1] and the new
-- vertex belongs right before that wrap).
--
-- Known limitation: only edits sectorId's own loop. A shared boundary's
-- neighbor sector is NOT auto-split, producing a real T-junction —
-- SectorMapBuilder/SectorMap already degrade on that gracefully (warn, not
-- crash), so this is a known v1 gap, not a correctness bug.
function SectorDocument:SplitEdge(sectorId: number, edgePos: number, x: number, y: number, holeIndex: number?): number
	local sec = self._sectors[sectorId]
	assert(sec, "SplitEdge: unknown sector " .. tostring(sectorId))
	local loop = if holeIndex then sec.holes and sec.holes[holeIndex] else sec.loop
	assert(loop, "SplitEdge: unknown hole " .. tostring(holeIndex) .. " on sector " .. tostring(sectorId))
	local n = #loop
	assert(edgePos >= 1 and edgePos <= n, "SplitEdge: edgePos out of range")

	for _, refs in pairs(self._vertexRefs) do
		for _, ref in ipairs(refs) do
			if ref.sectorId == sectorId and ref.holeIndex == holeIndex and ref.pos > edgePos then
				ref.pos += 1
			end
		end
	end

	local newVid = nextId(self)
	self._vertices[newVid] = { x = roundPx(x), y = roundPx(y) }
	self._vertexRefs[newVid] = {}
	table.insert(loop, edgePos + 1, newVid)
	-- Inlined rather than calling the addRef local (defined further down in
	-- the Sectors section) — same one-line effect, no forward-reference.
	table.insert(self._vertexRefs[newVid], { sectorId = sectorId, holeIndex = holeIndex, pos = edgePos + 1 })

	local bucket = if holeIndex then sec.holeEdgeOverrides and sec.holeEdgeOverrides[holeIndex] else sec.edgeOverrides
	if bucket then
		local shifted = {}
		for pos, ov in pairs(bucket) do
			shifted[if pos > edgePos then pos + 1 else pos] = ov
		end
		if shifted[edgePos] then
			shifted[edgePos + 1] = shifted[edgePos]
		end
		if holeIndex then
			sec.holeEdgeOverrides[holeIndex] = shifted
		else
			sec.edgeOverrides = shifted
		end
	end

	return newVid
end

-- Sector()-time-only: dedup by rounded coordinate so authored shared
-- boundaries (identical literal points in two Sector() calls) resolve to one
-- document vertex, mirroring SectorMapBuilder's own weld-by-coordinate.
local function internVertex(self, x, y)
	local key = gridKey(x, y)
	local id = self._vertexByKey[key]
	if not id then
		id = nextId(self)
		self._vertices[id] = { x = roundPx(x), y = roundPx(y) }
		self._vertexRefs[id] = {}
		self._vertexByKey[key] = id
	end
	return id
end

-- ============================================================
-- Sectors
-- ============================================================

local function addRef(self, vid, ref)
	table.insert(self._vertexRefs[vid], ref)
end

local function removeRefsFor(self, sectorId)
	for vid, refs in pairs(self._vertexRefs) do
		for i = #refs, 1, -1 do
			if refs[i].sectorId == sectorId then
				table.remove(refs, i)
			end
		end
	end
end

-- Interns one authored loop's points into vertex ids, recording edge overrides
-- (wallTex/upperTex/lowerTex/offsetU/offsetV, carried on the point that starts
-- the edge, same convention as SectorMapBuilder) and vertex back-references.
local function internLoop(self, sectorId, points, holeIndex)
	local loop = table.create(#points)
	local overrides = nil
	for i, p in ipairs(points) do
		local vid = internVertex(self, p[1], p[2])
		loop[i] = vid
		addRef(self, vid, { sectorId = sectorId, holeIndex = holeIndex, pos = i })
		if p.wallTex or p.upperTex or p.lowerTex or p.offsetU or p.offsetV then
			overrides = overrides or {}
			overrides[i] = {
				wallTex = p.wallTex, upperTex = p.upperTex, lowerTex = p.lowerTex,
				offsetU = p.offsetU, offsetV = p.offsetV,
			}
		end
	end
	return loop, overrides
end

-- Mirrors SectorMapBuilder:Sector's def shape exactly (floorZ/ceilZ/light/
-- floorTex/ceilTex/wallTex/points/holes, with per-point wallTex/upperTex/
-- lowerTex overrides) so migrating a world file off SectorMapBuilder is a
-- require-path swap, not a rewrite. Returns a stable document sector id.
function SectorDocument:Sector(def): number
	assert(type(def) == "table", "Sector: def table expected")
	assert(type(def.points) == "table" and #def.points >= 3,
		"Sector: points must be a list of >= 3 {x, y} entries")
	assert(type(def.floorZ) == "number" and type(def.ceilZ) == "number",
		"Sector: floorZ and ceilZ are required numbers")

	local id = nextId(self)
	local loop, edgeOverrides = internLoop(self, id, def.points, nil)

	local holes, holeEdgeOverrides = nil, nil
	if def.holes then
		holes = table.create(#def.holes)
		holeEdgeOverrides = {}
		for hi, hpts in ipairs(def.holes) do
			assert(#hpts >= 3, "Sector " .. id .. " hole " .. hi .. ": needs >= 3 points")
			local hloop, hOverrides = internLoop(self, id, hpts, hi)
			holes[hi] = hloop
			holeEdgeOverrides[hi] = hOverrides
		end
	end

	self._sectors[id] = {
		floorZ = def.floorZ, ceilZ = def.ceilZ, light = def.light,
		floorTex = def.floorTex, ceilTex = def.ceilTex, wallTex = def.wallTex,
		loop = loop, holes = holes,
		edgeOverrides = edgeOverrides, holeEdgeOverrides = holeEdgeOverrides,
	}
	self._sectorOrder[#self._sectorOrder + 1] = id
	return id
end

-- Carves a hole into an ALREADY-EXISTING sector — the level editor's "Draw
-- Hole" tool (solid pillars/columns, or a room-within-a-room if a matching
-- sector is separately authored over the same points). Mirrors :Sector()'s
-- own def.holes handling above almost exactly, just appending to a sector
-- that already exists instead of setting holes at initial authoring time.
-- Uses the same coordinate-grain internLoop :Sector() uses (not the
-- explicit-id AddVertex/SplitEdge convention) so a hole corner that exactly
-- matches an existing vertex (e.g. a pillar touching a wall) welds to it for
-- free. Winding doesn't need special handling — SectorMapBuilder's
-- auto-reorientation at Compile() time already handles hole loops
-- regardless of authored order. A hole with nothing else authored against
-- it (no matching sector) compiles into one-sided walls around its
-- perimeter (textured with the parent's own wallTex) with the parent's
-- floor/ceiling triangulation excluding its area — already a fully correct,
-- solid pillar with no further engine work needed.
function SectorDocument:AddHole(sectorId: number, points: { { number } }): number
	local sec = self._sectors[sectorId]
	assert(sec, "AddHole: unknown sector " .. tostring(sectorId))
	assert(type(points) == "table" and #points >= 3,
		"AddHole: points must be a list of >= 3 {x, y} entries")
	sec.holes = sec.holes or {}
	sec.holeEdgeOverrides = sec.holeEdgeOverrides or {}
	local hi = #sec.holes + 1
	local hloop, hOverrides = internLoop(self, sectorId, points, hi)
	sec.holes[hi] = hloop
	sec.holeEdgeOverrides[hi] = hOverrides
	return hi
end

function SectorDocument:GetSector(id: number)
	return self._sectors[id]
end

function SectorDocument:SetSectorHeights(id: number, floorZ: number, ceilZ: number)
	local sec = self._sectors[id]
	sec.floorZ, sec.ceilZ = floorZ, ceilZ
end

function SectorDocument:SetSectorLight(id: number, light: number?)
	self._sectors[id].light = light
end

-- slot: "floor" | "ceil" | "wall" (the sector's default wall texture).
function SectorDocument:SetSectorTexture(id: number, slot: string, tex: string?)
	local sec = self._sectors[id]
	if slot == "floor" then sec.floorTex = tex
	elseif slot == "ceil" then sec.ceilTex = tex
	elseif slot == "wall" then sec.wallTex = tex
	else error("SetSectorTexture: unknown slot " .. tostring(slot)) end
end

-- edgePos: 1-based index into the loop (edge = loop[edgePos] -> loop[edgePos+1
-- wrapping]), matching SectorMapBuilder's own edge-indexing convention.
-- holeIndex: nil for the outer loop, else which hole loop.
-- slot: "wall" | "upper" | "lower".
function SectorDocument:SetEdgeTexture(id: number, edgePos: number, slot: string, tex: string?, holeIndex: number?)
	local sec = self._sectors[id]
	local bucket
	if holeIndex then
		sec.holeEdgeOverrides = sec.holeEdgeOverrides or {}
		sec.holeEdgeOverrides[holeIndex] = sec.holeEdgeOverrides[holeIndex] or {}
		bucket = sec.holeEdgeOverrides[holeIndex]
	else
		sec.edgeOverrides = sec.edgeOverrides or {}
		bucket = sec.edgeOverrides
	end
	bucket[edgePos] = bucket[edgePos] or {}
	if slot == "wall" then bucket[edgePos].wallTex = tex
	elseif slot == "upper" then bucket[edgePos].upperTex = tex
	elseif slot == "lower" then bucket[edgePos].lowerTex = tex
	else error("SetEdgeTexture: unknown slot " .. tostring(slot)) end
end

-- Stored only in this phase — Compile() doesn't thread these through yet.
-- Units match the sidedef convention: world px. See the file header note on
-- offsetU/offsetV wiring landing in Phase 3.
function SectorDocument:SetEdgeOffset(id: number, edgePos: number, offsetU: number, offsetV: number, holeIndex: number?)
	local sec = self._sectors[id]
	local bucket
	if holeIndex then
		sec.holeEdgeOverrides = sec.holeEdgeOverrides or {}
		sec.holeEdgeOverrides[holeIndex] = sec.holeEdgeOverrides[holeIndex] or {}
		bucket = sec.holeEdgeOverrides[holeIndex]
	else
		sec.edgeOverrides = sec.edgeOverrides or {}
		bucket = sec.edgeOverrides
	end
	bucket[edgePos] = bucket[edgePos] or {}
	bucket[edgePos].offsetU = offsetU
	bucket[edgePos].offsetV = offsetV
end

function SectorDocument:RemoveSector(id: number)
	removeRefsFor(self, id)
	self._sectors[id] = nil
	for i, sid in ipairs(self._sectorOrder) do
		if sid == id then
			table.remove(self._sectorOrder, i)
			break
		end
	end
end

-- Read-only accessors for external query/picking code (SectorEditPicking2D,
-- SectorPicking3D) — vertices/sectors here, flat entities (objects/emitters/
-- interactables/exits/decals) just below the flat-entity CRUD section.
-- Callers must not mutate the returned tables — use the Set*/Move*/Add*/
-- Remove* API for that. No defensive copy: these run every frame during
-- interactive picking, and copying a whole map's tables per frame for a
-- convention nothing enforces anyway would be pure waste.
function SectorDocument:Vertices()
	return self._vertices
end
function SectorDocument:Sectors()
	return self._sectors
end
function SectorDocument:SectorOrder()
	return self._sectorOrder
end
function SectorDocument:Objects()
	return self._objects
end
function SectorDocument:Emitters()
	return self._emitters
end
function SectorDocument:Interactables()
	return self._interactables
end
function SectorDocument:Exits()
	return self._exits
end
function SectorDocument:Decals()
	return self._decals
end
function SectorDocument:Sounds()
	return self._sounds
end

-- ============================================================
-- Flat entities: objects, emitters, interactables, exits, decals.
-- Plain id-keyed records with no topology/vertex concerns — every kind shares
-- the same add/set/remove shape, so one generic implementation backs all
-- five public surfaces below.
-- ============================================================

local function addFlat(self, store, order, def)
	local id = nextId(self)
	local rec = table.clone(def)
	rec.id = id
	store[id] = rec
	order[#order + 1] = id
	return id
end

local function setFlat(store, id, fields)
	local rec = store[id]
	for k, v in pairs(fields) do
		rec[k] = v
	end
end

local function removeFlat(store, order, id)
	store[id] = nil
	for i, eid in ipairs(order) do
		if eid == id then
			table.remove(order, i)
			break
		end
	end
end

-- def: { type, x, y, dialogue?, onInteract?, facing? } — same shape SpriteManager
-- reads from map.data.objects today.
function SectorDocument:AddObject(def): number
	return addFlat(self, self._objects, self._objectOrder, def)
end
function SectorDocument:GetObject(id: number) return self._objects[id] end
function SectorDocument:MoveObject(id: number, x: number, y: number) setFlat(self._objects, id, { x = x, y = y }) end
function SectorDocument:SetObject(id: number, fields) setFlat(self._objects, id, fields) end
function SectorDocument:RemoveObject(id: number) removeFlat(self._objects, self._objectOrder, id) end

-- def: { x, y, radius, intensity } — radius in tiles, matching today's emitters.
function SectorDocument:AddEmitter(def): number
	return addFlat(self, self._emitters, self._emitterOrder, def)
end
function SectorDocument:GetEmitter(id: number) return self._emitters[id] end
function SectorDocument:SetEmitter(id: number, fields) setFlat(self._emitters, id, fields) end
function SectorDocument:RemoveEmitter(id: number) removeFlat(self._emitters, self._emitterOrder, id) end

-- def: { x, y, dialogue } — matching today's interactables.
function SectorDocument:AddInteractable(def): number
	return addFlat(self, self._interactables, self._interactableOrder, def)
end
function SectorDocument:GetInteractable(id: number) return self._interactables[id] end
function SectorDocument:SetInteractable(id: number, fields) setFlat(self._interactables, id, fields) end
function SectorDocument:RemoveInteractable(id: number) removeFlat(self._interactables, self._interactableOrder, id) end

-- def: { x, y, targetMap, spawnX, spawnY } — matching today's exits.
function SectorDocument:AddExit(def): number
	return addFlat(self, self._exits, self._exitOrder, def)
end
function SectorDocument:GetExit(id: number) return self._exits[id] end
function SectorDocument:SetExit(id: number, fields) setFlat(self._exits, id, fields) end
function SectorDocument:RemoveExit(id: number) removeFlat(self._exits, self._exitOrder, id) end

-- def: { surface = "floor"|"ceiling"|"wall", sectorId, width, height, tex, light?,
-- -- floor/ceiling: x, y (world px in that sector), rotation? (degrees)
-- -- wall: edgePos (1-based, into sectorId's outer loop unless holeIndex is
-- --   given), holeIndex?, u, v (world px along the edge / above its floor) }
-- sectorId is required on every decal — floor/ceiling decals need it for
-- their z-height and light fallback, wall decals for edge resolution.
-- Resolved into world-space geometry by SectorGeometry.DecalQuad; see
-- resolveDecalList below for how sectorId/edgePos become compiled indices/
-- world coordinates at Compile() time.
function SectorDocument:AddDecal(def): number
	return addFlat(self, self._decals, self._decalOrder, def)
end
function SectorDocument:GetDecal(id: number) return self._decals[id] end
function SectorDocument:SetDecal(id: number, fields) setFlat(self._decals, id, fields) end
function SectorDocument:RemoveDecal(id: number) removeFlat(self._decals, self._decalOrder, id) end

-- def: { x, y, sound (Config/Sounds.luau KEY, not an asset id — same
-- key-indirection as objects' `type` into Sprites), volume (0..1 multiplier
-- on the config entry's own base volume), radius (tiles, drives the
-- distance-attenuation curve — same tile-unit convention as emitters) }.
-- Consumed by AudioManager:LoadRoom from the compiled map.data.sounds list.
function SectorDocument:AddSound(def): number
	return addFlat(self, self._sounds, self._soundOrder, def)
end
function SectorDocument:GetSound(id: number) return self._sounds[id] end
function SectorDocument:SetSound(id: number, fields) setFlat(self._sounds, id, fields) end
function SectorDocument:RemoveSound(id: number) removeFlat(self._sounds, self._soundOrder, id) end

-- ============================================================
-- Spawn + music
-- ============================================================

function SectorDocument:SetSpawn(x: number, y: number, angle: number?)
	self._spawnX, self._spawnY, self._spawnAngle = x, y, angle
end

function SectorDocument:GetSpawn(): (number?, number?, number?)
	return self._spawnX, self._spawnY, self._spawnAngle
end

-- The map's ambient music bed: a Config/Sounds.luau KEY (nil = no music).
-- Scalar like spawn, not an entity — one bed per map, played non-spatially
-- by AudioManager, crossfaded on map switches when the key changes.
function SectorDocument:SetMusic(key: string?)
	self._music = key
end

function SectorDocument:GetMusic(): string?
	return self._music
end

-- ============================================================
-- Compile: resolve ID-based storage back to SectorMapBuilder's authoring
-- shape and delegate entirely to it (see file header).
-- ============================================================

local function resolveLoop(self, loop, overrides)
	local points = table.create(#loop)
	for i, vid in ipairs(loop) do
		local v = self._vertices[vid]
		local pt = { v.x, v.y }
		local ov = overrides and overrides[i]
		if ov then
			pt.wallTex, pt.upperTex, pt.lowerTex = ov.wallTex, ov.upperTex, ov.lowerTex
			pt.offsetU, pt.offsetV = ov.offsetU, ov.offsetV
		end
		points[i] = pt
	end
	return points
end

-- Resolves sectorId's outer loop (holeIndex nil) or one of its holes back
-- into the same {x,y,wallTex?,upperTex?,lowerTex?,offsetU?,offsetV?} point
-- shape :Sector()/:AddHole() already accept as `points` — a thin public
-- wrapper over the private resolveLoop Compile()/Serialize() already trust,
-- so per-edge texture/offset overrides round-trip correctly with zero
-- duplicated logic. The level editor's copy/paste (SectorEditOverlay) uses
-- this to read a pillar/room's full shape before translating it via
-- SectorEditPicking2D.TranslatePoints, so a pasted copy doesn't silently
-- drop its wall textures.
function SectorDocument:GetLoopPoints(sectorId: number, holeIndex: number?): { { number } }
	local sec = self._sectors[sectorId]
	assert(sec, "GetLoopPoints: unknown sector " .. tostring(sectorId))
	local loop = if holeIndex then sec.holes and sec.holes[holeIndex] else sec.loop
	assert(loop, "GetLoopPoints: unknown hole " .. tostring(holeIndex) .. " on sector " .. tostring(sectorId))
	local overrides = if holeIndex then sec.holeEdgeOverrides and sec.holeEdgeOverrides[holeIndex] else sec.edgeOverrides
	return resolveLoop(self, loop, overrides)
end

-- The internal `id` bookkeeping field is renamed to `_docId` on the way out
-- (not stripped) so editor picking can re-associate a compiled entry with its
-- document entity after a rebuild.
local function resolveFlatList(store, order)
	local list = table.create(#order)
	for i, id in ipairs(order) do
		local rec = table.clone(store[id])
		rec.id = nil
		rec._docId = id
		list[i] = rec
	end
	return list
end

-- Decals need extra resolution a plain flat entity doesn't: they reference a
-- document sector id, which floor/ceiling decals resolve to the sector's
-- COMPILED index (docToCompiledIndex, built while feeding the scratch
-- builder — SectorGeometry/SectorMeshBuilder index map.sectors[] by that
-- compiled number, not the document id), and which wall decals resolve all
-- the way to concrete world-space endpoints/heights, since only THIS
-- document still has the edge's vertex/loop data — post-compile, only the
-- welded/renumbered SectorMap remains. Falls back to the containing sector's
-- light when the decal doesn't specify its own.
local function resolveDecalList(self, order, docToCompiledIndex)
	local list = table.create(#order)
	for i, id in ipairs(order) do
		local d = self._decals[id]
		local rec = table.clone(d)
		rec.id = nil
		rec._docId = id
		local sec = self._sectors[d.sectorId]
		if d.surface == "wall" then
			local loop = if d.holeIndex then sec.holes[d.holeIndex] else sec.loop
			local n = #loop
			local v1 = self._vertices[loop[d.edgePos]]
			local v2 = self._vertices[loop[d.edgePos % n + 1]]
			rec.x1, rec.y1 = v1.x, v1.y
			rec.x2, rec.y2 = v2.x, v2.y
			rec.z0, rec.z1 = sec.floorZ, sec.ceilZ
		else
			rec.sectorIndex = docToCompiledIndex[d.sectorId]
		end
		rec.light = rec.light or sec.light or 1
		list[i] = rec
	end
	return list
end

-- `extra` is an OPTIONAL one-time bulk-load convenience matching
-- SectorMapBuilder.Compile(extra)'s exact call shape ({spawnX, spawnY,
-- spawnAngle, objects, emitters, interactables, exits, decals}) — it exists
-- so migrating a world file off SectorMapBuilder is a mechanical require-path
-- swap: `B:Compile({...})` keeps working unchanged. Each array entry is routed
-- through AddObject/AddEmitter/etc. so it gets a real document id like any
-- interactively-added entity.
--
-- IMPORTANT: this is a ONE-TIME load path, not idempotent. A live editor must
-- call bare Compile() (no `extra`) on every recompile-after-edit once entities
-- are already tracked via Add*/Set* — passing the same `extra` bulk table on
-- a second Compile() call would re-add every entry, duplicating it.
function SectorDocument:Compile(extra)
	if extra then
		if extra.spawnX ~= nil or extra.spawnY ~= nil or extra.spawnAngle ~= nil then
			self:SetSpawn(extra.spawnX, extra.spawnY, extra.spawnAngle)
		end
		if extra.objects then
			for _, def in ipairs(extra.objects) do self:AddObject(def) end
		end
		if extra.emitters then
			for _, def in ipairs(extra.emitters) do self:AddEmitter(def) end
		end
		if extra.interactables then
			for _, def in ipairs(extra.interactables) do self:AddInteractable(def) end
		end
		if extra.exits then
			for _, def in ipairs(extra.exits) do self:AddExit(def) end
		end
		if extra.decals then
			for _, def in ipairs(extra.decals) do self:AddDecal(def) end
		end
		if extra.sounds then
			for _, def in ipairs(extra.sounds) do self:AddSound(def) end
		end
		if extra.music ~= nil then
			self:SetMusic(extra.music)
		end
	end

	local scratch = SectorMapBuilder.new(self._name)

	-- Document sector id -> compiled 1-based sector index (== call order,
	-- since scratch:Sector() is called exactly once per sid in this order and
	-- SectorMapBuilder assigns indices in call order). Needed to resolve
	-- floor/ceiling decals' sectorId into the index map.sectors[] actually
	-- uses at runtime.
	local docToCompiledIndex = {}

	for i, sid in ipairs(self._sectorOrder) do
		local sec = self._sectors[sid]
		local points = resolveLoop(self, sec.loop, sec.edgeOverrides)
		local holes = nil
		if sec.holes then
			holes = table.create(#sec.holes)
			for hi, hloop in ipairs(sec.holes) do
				holes[hi] = resolveLoop(self, hloop, sec.holeEdgeOverrides and sec.holeEdgeOverrides[hi])
			end
		end
		scratch:Sector({
			floorZ = sec.floorZ, ceilZ = sec.ceilZ, light = sec.light,
			floorTex = sec.floorTex, ceilTex = sec.ceilTex, wallTex = sec.wallTex,
			points = points, holes = holes,
		})
		docToCompiledIndex[sid] = i
	end

	local scratchExtra = {}
	if self._spawnX ~= nil then scratchExtra.spawnX = self._spawnX end
	if self._spawnY ~= nil then scratchExtra.spawnY = self._spawnY end
	if self._spawnAngle ~= nil then scratchExtra.spawnAngle = self._spawnAngle end
	if self._music ~= nil then scratchExtra.music = self._music end
	scratchExtra.objects       = resolveFlatList(self._objects, self._objectOrder)
	scratchExtra.emitters      = resolveFlatList(self._emitters, self._emitterOrder)
	scratchExtra.interactables = resolveFlatList(self._interactables, self._interactableOrder)
	scratchExtra.exits         = resolveFlatList(self._exits, self._exitOrder)
	scratchExtra.decals        = resolveDecalList(self, self._decalOrder, docToCompiledIndex)
	scratchExtra.sounds        = resolveFlatList(self._sounds, self._soundOrder)

	return scratch:Compile(scratchExtra)
end

-- ============================================================
-- Serialize: emit paste-ready Luau source in the established B:Sector()/
-- B:Compile() authoring style — the editor's persistence bridge (Export),
-- since this revision has no runtime file-write; the developer pastes the
-- result into a world file.
-- ============================================================

-- Generic Lua-table-literal writer: numbers/strings/booleans as themselves,
-- tables recursively, splitting the array part (1..#t contiguous) from the
-- string-keyed part. String keys are emitted in SORTED order for a
-- deterministic, diffable/round-trippable result — this does NOT preserve
-- the hand-authored field order of the original world files (a cosmetic
-- trade, not a correctness one: named-field order is semantically
-- irrelevant to a table constructor). Reused for both the per-sector def
-- tables (points/holes are exactly the array part; floorZ/floorTex/etc are
-- the string-keyed part) and the Compile(extra) passthrough tables
-- (objects/emitters/etc.), since both are just plain nested Lua tables.
-- A "flat array" (every key 1..#v, no elements are themselves tables) prints
-- compact and single-line — {0, 0} instead of exploded across three lines —
-- specifically so points ({x,y}, the overwhelming majority of what this
-- writer emits) read close to the hand-authored convention. A point WITH
-- overrides (extra string keys) no longer qualifies and explodes instead,
-- which is fine — overrides are the rare case.
local function isFlatArray(v, n: number): boolean
	if n == 0 then return false end
	for k in pairs(v) do
		if not (type(k) == "number" and k >= 1 and k <= n and k == math.floor(k)) then
			return false
		end
	end
	for i = 1, n do
		if type(v[i]) == "table" then
			return false
		end
	end
	return true
end

local function serializeValue(v, indent: number): string
	local t = type(v)
	if t == "number" or t == "boolean" then
		return tostring(v)
	elseif t == "string" then
		return string.format("%q", v)
	elseif t == "nil" then
		return "nil"
	elseif t == "table" then
		local n = #v
		if isFlatArray(v, n) then
			local flat = table.create(n)
			for i = 1, n do
				flat[i] = serializeValue(v[i], 0)
			end
			return "{" .. table.concat(flat, ", ") .. "}"
		end
		local pad = string.rep("\t", indent)
		local innerPad = string.rep("\t", indent + 1)
		local parts = {}
		for i = 1, n do
			parts[#parts + 1] = innerPad .. serializeValue(v[i], indent + 1)
		end
		local keys = {}
		for k in pairs(v) do
			if not (type(k) == "number" and k >= 1 and k <= n and k == math.floor(k)) then
				keys[#keys + 1] = k
			end
		end
		table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
		for _, k in ipairs(keys) do
			local keyStr = if type(k) == "string" then k else "[" .. serializeValue(k, 0) .. "]"
			parts[#parts + 1] = innerPad .. keyStr .. " = " .. serializeValue(v[k], indent + 1)
		end
		if #parts == 0 then return "{}" end
		return "{\n" .. table.concat(parts, ",\n") .. ",\n" .. pad .. "}"
	end
	return "nil"
end

-- Strips the internal `id` bookkeeping field — a fresh id is assigned when
-- the exported text is re-authored via Add*, and there is no expectation
-- that ids survive a full text round-trip (only a live session's ids need
-- to stay stable).
local function serializeOrderedList(store, order)
	local list = table.create(#order)
	for i, id in ipairs(order) do
		local rec = table.clone(store[id])
		rec.id = nil
		list[i] = rec
	end
	return list
end

-- Emits Luau source text that, placed in a world file in place of the
-- current B:Sector()/B:Compile() calls, reconstructs an equivalent compiled
-- map. Reuses resolveLoop (the same point-table reconstruction Compile()
-- itself uses) so the authoring-shape points/holes this emits are exactly
-- what SectorDocument:Sector() already accepts.
function SectorDocument:Serialize(): string
	local lines = {}
	local function emit(s: string) lines[#lines + 1] = s end

	emit(string.format("local B = SectorDocument.new(%s)", serializeValue(self._name, 0)))
	emit("")

	for _, sid in ipairs(self._sectorOrder) do
		local sec = self._sectors[sid]
		local def = {
			floorZ = sec.floorZ, ceilZ = sec.ceilZ, light = sec.light,
			floorTex = sec.floorTex, ceilTex = sec.ceilTex, wallTex = sec.wallTex,
			points = resolveLoop(self, sec.loop, sec.edgeOverrides),
		}
		if sec.holes then
			def.holes = table.create(#sec.holes)
			for hi, hloop in ipairs(sec.holes) do
				def.holes[hi] = resolveLoop(self, hloop, sec.holeEdgeOverrides and sec.holeEdgeOverrides[hi])
			end
		end
		emit("B:Sector(" .. serializeValue(def, 0) .. ")")
		emit("")
	end

	local extra = {}
	if self._spawnX ~= nil then extra.spawnX = self._spawnX end
	if self._spawnY ~= nil then extra.spawnY = self._spawnY end
	if self._spawnAngle ~= nil then extra.spawnAngle = self._spawnAngle end
	if #self._objectOrder > 0 then extra.objects = serializeOrderedList(self._objects, self._objectOrder) end
	if #self._emitterOrder > 0 then extra.emitters = serializeOrderedList(self._emitters, self._emitterOrder) end
	if #self._interactableOrder > 0 then
		extra.interactables = serializeOrderedList(self._interactables, self._interactableOrder)
	end
	if #self._exitOrder > 0 then extra.exits = serializeOrderedList(self._exits, self._exitOrder) end
	if #self._decalOrder > 0 then extra.decals = serializeOrderedList(self._decals, self._decalOrder) end
	if #self._soundOrder > 0 then extra.sounds = serializeOrderedList(self._sounds, self._soundOrder) end
	if self._music ~= nil then extra.music = self._music end

	-- Captures the compiled result and attaches `_document` before
	-- returning it (rather than `return B:Compile(...)` directly) — matching
	-- the pattern every world file needs (see GameManager's boot loop,
	-- `mapDocuments[i] = mapData._document`, which the in-game level editor
	-- depends on to find the live document for whatever map is active).
	-- `_document` is attached to the SINGLE returned table, not a second
	-- return value: Roblox's require() enforces exactly one. Export's own
	-- output must match this by construction, not by remembering to
	-- hand-add the line after every paste — a map re-exported and pasted
	-- back in without it silently loses level-editor support for that map
	-- (GameManager's boot loop reads mapData._document to find the live
	-- document; a nil here is what makes Show() receive a nil doc, which
	-- renders as an empty view with no grid/vertices and no error at all).
	emit("local compiled = B:Compile(" .. serializeValue(extra, 0) .. ")")
	emit("compiled._document = B  -- the live SectorDocument, for the in-game level editor")
	emit("return compiled")

	return table.concat(lines, "\n")
end

return SectorDocument
