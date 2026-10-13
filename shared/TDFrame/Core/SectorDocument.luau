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
local Tileset          = require(script.Parent.Tileset)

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
		_camcues        = {}, _camcueOrder        = {},

		-- Painted surface tiles, sparse, one bucket per LAYER. The two flat
		-- layers are keyed "<sectorId>:<cx>:<cy>"; walls are keyed by their own
		-- (sectorId, holeIndex, edgePos, part, cu, cv) address. Both are keyed
		-- for O(1) paint/erase/query and emitted as SORTED ARRAYS by
		-- Compile/Serialize (see the Surface tiles section below for why the two
		-- shapes differ).
		_surfaceTiles = { floor = {}, ceiling = {}, wall = {} },

		_spawnX = nil, _spawnY = nil, _spawnAngle = nil,
		_music = nil,  -- Config/Sounds.luau KEY for the map's ambient music bed
		_camDefaultX = nil, _camDefaultY = nil, _camDefaultZoom = nil,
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
--
-- PAINTED WALL CELLS RIDE ALONG. A wall tile is addressed by edgePos, so
-- inserting a vertex renumbers the walls out from under any art painted past
-- the split — silently relocating it onto a DIFFERENT wall, with nothing to
-- indicate it happened. _renumberWallTilesForSplit below carries them across in
-- the same call, which is why wall tiles and this renumbering had to land
-- together rather than one after the other.
function SectorDocument:SplitEdge(sectorId: number, edgePos: number, x: number, y: number, holeIndex: number?): number
	local sec = self._sectors[sectorId]
	assert(sec, "SplitEdge: unknown sector " .. tostring(sectorId))
	local loop = if holeIndex then sec.holes and sec.holes[holeIndex] else sec.loop
	assert(loop, "SplitEdge: unknown hole " .. tostring(holeIndex) .. " on sector " .. tostring(sectorId))
	local n = #loop
	assert(edgePos >= 1 and edgePos <= n, "SplitEdge: edgePos out of range")

	-- Measured BEFORE the insert, against the same rounded coordinates the new
	-- vertex will actually get (roundPx below) — so the split distance the cells
	-- are redistributed against is the one the renderer will see, not the raw
	-- click position.
	do
		local v1 = self._vertices[loop[edgePos]]
		local sx, sy = roundPx(x) - v1.x, roundPx(y) - v1.y
		self:_renumberWallTilesForSplit(sectorId, holeIndex, edgePos, math.sqrt(sx * sx + sy * sy))
	end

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
function SectorDocument:CamCues()
	return self._camcues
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

-- def: { x, y, radius (tiles, matches emitter/sound radius convention),
-- targetX, targetY (default = x,y — "look at me" is the common case),
-- duration (seconds the pan takes to reach target; 0 = instant),
-- zoom? (2-D only), holdSeconds (0 = hold exactly as long as the player
-- stays inside radius — but see freezePlayer below, a frozen player can't
-- walk out to trigger that, so Core/CameraCues.ShouldRelease falls back to
-- duration+1 in that case rather than holding forever), returnDuration
-- (seconds CameraDirector:Follow() takes to blend back onto the player),
-- freezePlayer (default true - FP's look direction is normally the mouse;
-- while true, GameManager suspends movement/look input and faces the FP
-- camera at targetX/targetY instead, so the shot actually looks at what
-- it's panning to and there's no post-cue snap when input resumes).
-- Consumed by GameManager via Core/CameraCues.Evaluate against the compiled
-- map.data.camcues list.
function SectorDocument:AddCamCue(def): number
	return addFlat(self, self._camcues, self._camcueOrder, def)
end
function SectorDocument:GetCamCue(id: number) return self._camcues[id] end
function SectorDocument:SetCamCue(id: number, fields) setFlat(self._camcues, id, fields) end
function SectorDocument:RemoveCamCue(id: number) removeFlat(self._camcues, self._camcueOrder, id) end

-- ============================================================
-- Surface tiles: sparse per-cell painted art layered OVER a sector's own
-- floorTex. Not a flat entity — deliberately the one storage shape in this
-- file that is neither id-keyed nor order-tracked.
--
-- WHY NO DOCUMENT ID: a cell is fully identified by (sectorId, cx, cy). The
-- `id`/`_docId` machinery every other entity carries exists so editor picking
-- can re-select a specific record after a rebuild; a painted cell is selected
-- by pointing at a coordinate, so an id would be dead weight on every one of
-- what may be thousands of records.
--
-- WHY TWO SHAPES: keyed internally so paint/erase/query during a brush stroke
-- are O(1) (a stroke touches a cell repeatedly as the mouse moves within it),
-- but emitted as a SORTED ARRAY by Compile/Serialize. pairs() order over a
-- hash table is not stable, and an unstable order would make Serialize()
-- output churn between runs — the round-trip suite depends on determinism, and
-- so does anyone diffing an exported map.
--
-- WHY GLOBAL CELL COORDINATES: cx/cy are floor(worldX / tileW), NOT relative
-- to the sector. A sector-local origin would have to move when the sector is
-- reshaped, silently shifting every painted cell inside it. Global cells stay
-- put when geometry moves, which is what makes the "warn, don't delete"
-- orphan policy possible at all (see ValidateTiles).
--
-- Two records may legitimately share (cx, cy) with different sectorId — a cell
-- straddling a sector boundary is painted independently on each side, and each
-- renders clipped to its own sector.
--
-- THREE LAYERS, TWO ADDRESSING SCHEMES:
--   floor / ceiling  "flat" layers, addressed by (sectorId, cx, cy) exactly as
--                    above. Identical in every respect but which z the renderer
--                    stamps them at, which is why one implementation is
--                    parameterized over the layer name rather than copied.
--   wall             addressed by (sectorId, holeIndex, edgePos, part, cu, cv)
--                    — see the wall section below for what each part means and
--                    why a wall CANNOT reuse the global-cell scheme.
-- ============================================================

local FLAT_LAYERS = { floor = true, ceiling = true }

local function assertFlatLayer(layer: string)
	assert(FLAT_LAYERS[layer], "SectorDocument: unknown flat tile layer " .. tostring(layer))
end

local function flatTileKey(sectorId: number, cx: number, cy: number): string
	return sectorId .. ":" .. cx .. ":" .. cy
end

-- Orientation normalization, shared by every layer's single write point.
--
-- Defaults are OMITTED rather than stored as 0/false so storage, Compile and
-- Serialize can never disagree about what an unrotated tile looks like. Keeps
-- exported maps compact: the overwhelming majority of painted cells are plain.
local function applyOrientation(rec, def)
	local rot = (def.rot or 0) % 360
	if rot ~= 0 then rec.rot = rot end
	if def.flipX then rec.flipX = true end
	if def.flipY then rec.flipY = true end
	return rec
end

-- layer: "floor" | "ceiling".
-- def:   { set, tile, rot?, flipX?, flipY?, unclipped? }
--   set   Config/Tilesets.luau KEY (not an asset id — see that file's header
--         on why a tile stores a name and never a column/row or an id)
--   tile  key into that tileset's `tiles` table
--   rot   degrees clockwise; stored only when it is a non-zero quarter turn
--   flipX/flipY  stored only when true
--   unclipped  stored only when true — see below
--
-- UNCLIPPED CELLS. Normally a cell is cut to its sector's polygon, so painted
-- art can never bleed past a wall, into a hole, or across a concave notch. That
-- is right for FLOORING and wrong for DETAIL: a cliff lip, a grass tuft or an
-- overgrown border wants to hang past the boundary, and a cell straddling a
-- wall gets sliced in half mid-tile instead. `unclipped` renders the cell WHOLE,
-- and lets it be painted over open void entirely — its `sectorId` then supplies
-- only the height and light to draw it at, not a shape to cut it to.
--
-- It stays a per-CELL property rather than a per-map or per-tileset mode so one
-- map can do both, which is the normal case: clipped flooring inside the rooms,
-- unclipped decoration spilling over their edges.
--
-- Purely visual either way. Sector geometry remains authoritative for topology,
-- collision, portals and heights — painting a cell over the void does not create
-- floor there, and the player will fall straight through it.
--
-- Repainting the same cell overwrites in place, matching how a brush behaves.
-- Cell indices are floored for the same reason vertex coordinates are rounded
-- (see roundPx) — the paint path derives them from a float mouse position, and
-- a fractional cell index would produce a key no lookup could ever match.
-- `def.bg` (floor only in practice — see PaintFloorBackground): a bulk-load
-- from a re-exported world file carries a background directly in `def`, and
-- it must go through applyOrientation exactly like the foreground does, or
-- a bulk-loaded bg with an explicit rot=0/flipX=false stores denormalized
-- and never converges to the canonical omitted-when-default shape on the
-- next re-export. Absent that, an interactive repaint of just the
-- foreground (the editor brush never sets def.bg) PRESERVES whatever
-- background was already on this cell instead of silently destroying it —
-- .bg is independently managed (Paint/EraseFloorBackground) and an
-- unrelated foreground touch-up shouldn't wipe it.
function SectorDocument:PaintSurfaceTile(layer: string, sectorId: number, cx: number, cy: number, def)
	assertFlatLayer(layer)
	cx, cy = math.floor(cx), math.floor(cy)
	local key = flatTileKey(sectorId, cx, cy)
	local old = self._surfaceTiles[layer][key]
	local rec = applyOrientation({
		sectorId = sectorId, cx = cx, cy = cy,
		set = def.set, tile = def.tile,
	}, def)
	if def.unclipped then rec.unclipped = true end
	if def.bg then
		rec.bg = applyOrientation({ set = def.bg.set, tile = def.bg.tile }, def.bg)
	elseif old and old.bg then
		rec.bg = old.bg
	end
	self._surfaceTiles[layer][key] = rec
	return rec
end

-- No-op when the cell was never painted, so an erase brush can sweep freely.
-- Returns true when something was actually removed (the palette uses this to
-- skip a pointless recompile for a stroke that erased nothing).
function SectorDocument:EraseSurfaceTile(layer: string, sectorId: number, cx: number, cy: number): boolean
	assertFlatLayer(layer)
	local key = flatTileKey(sectorId, math.floor(cx), math.floor(cy))
	local had = self._surfaceTiles[layer][key] ~= nil
	self._surfaceTiles[layer][key] = nil
	return had
end

function SectorDocument:GetSurfaceTile(layer: string, sectorId: number, cx: number, cy: number)
	assertFlatLayer(layer)
	return self._surfaceTiles[layer][flatTileKey(sectorId, math.floor(cx), math.floor(cy))]
end

-- Sets (or replaces) the tile behind an existing FLOOR cell's own tile —
-- what shows through wherever that tile's own art has a transparent margin.
-- Floor only: ceilings are never rasterized in SectorTopDown at all, so a
-- ceiling background would be structurally unrenderable, and a CLIPPED
-- floor cell already has its own sector's floor as a natural background —
-- this exists specifically for UNCLIPPED cells, which don't. Not
-- restricted to unclipped cells at the data-model level (harmless, just
-- inert, if painted on a clipped one), but that's the intended use.
--
-- Requires the cell to already carry a foreground tile — a background with
-- nothing in front of it isn't the use case this exists for. Returns false
-- (no mutation) when there's no foreground cell yet, matching the "silent
-- refusal, no warning spam during a drag" convention _paintCell already
-- uses elsewhere (e.g. painting outside every sector without the unclipped
-- brush armed).
-- def: { set, tile, rot?, flipX?, flipY? } — same shape as a foreground
-- tile's own def.
function SectorDocument:PaintFloorBackground(sectorId: number, cx: number, cy: number, def): boolean
	local rec = self._surfaceTiles.floor[flatTileKey(sectorId, math.floor(cx), math.floor(cy))]
	if not rec then
		return false
	end
	rec.bg = applyOrientation({ set = def.set, tile = def.tile }, def)
	return true
end

-- Clears ONLY the background — the foreground tile is untouched. No-op
-- (returns false) when there's nothing to clear, mirroring
-- EraseSurfaceTile's own sweep-friendly contract.
function SectorDocument:EraseFloorBackground(sectorId: number, cx: number, cy: number): boolean
	local rec = self._surfaceTiles.floor[flatTileKey(sectorId, math.floor(cx), math.floor(cy))]
	if not rec or not rec.bg then
		return false
	end
	rec.bg = nil
	return true
end

-- Sorted by (sectorId, cy, cx) — row-major within each sector, which is both
-- deterministic and the order a renderer wants to walk. Returns fresh clones,
-- so a caller iterating this list can't accidentally mutate stored records —
-- bg is cloned too (not just the outer record), so a caller mutating a
-- returned cell's bg can't reach back into stored state either.
function SectorDocument:SurfaceTiles(layer: string)
	assertFlatLayer(layer)
	local list = {}
	for _, rec in pairs(self._surfaceTiles[layer]) do
		local clone = table.clone(rec)
		if clone.bg then
			clone.bg = table.clone(clone.bg)
		end
		list[#list + 1] = clone
	end
	table.sort(list, function(a, b)
		if a.sectorId ~= b.sectorId then return a.sectorId < b.sectorId end
		if a.cy ~= b.cy then return a.cy < b.cy end
		return a.cx < b.cx
	end)
	return list
end

function SectorDocument:HasSurfaceTiles(layer: string): boolean
	assertFlatLayer(layer)
	return next(self._surfaceTiles[layer]) ~= nil
end

-- Named per-layer wrappers. Thin on purpose: the floor five are the original
-- public surface (every existing call site, test and world file uses them) and
-- must keep behaving identically, and a named pair per layer reads better at
-- the call sites than threading a string literal through everything.
function SectorDocument:PaintFloorTile(sectorId: number, cx: number, cy: number, def)
	return self:PaintSurfaceTile("floor", sectorId, cx, cy, def)
end
function SectorDocument:EraseFloorTile(sectorId: number, cx: number, cy: number): boolean
	return self:EraseSurfaceTile("floor", sectorId, cx, cy)
end
function SectorDocument:GetFloorTile(sectorId: number, cx: number, cy: number)
	return self:GetSurfaceTile("floor", sectorId, cx, cy)
end
function SectorDocument:FloorTiles()
	return self:SurfaceTiles("floor")
end
function SectorDocument:HasFloorTiles(): boolean
	return self:HasSurfaceTiles("floor")
end

function SectorDocument:PaintCeilingTile(sectorId: number, cx: number, cy: number, def)
	return self:PaintSurfaceTile("ceiling", sectorId, cx, cy, def)
end
function SectorDocument:EraseCeilingTile(sectorId: number, cx: number, cy: number): boolean
	return self:EraseSurfaceTile("ceiling", sectorId, cx, cy)
end
function SectorDocument:GetCeilingTile(sectorId: number, cx: number, cy: number)
	return self:GetSurfaceTile("ceiling", sectorId, cx, cy)
end
function SectorDocument:CeilingTiles()
	return self:SurfaceTiles("ceiling")
end
function SectorDocument:HasCeilingTiles(): boolean
	return self:HasSurfaceTiles("ceiling")
end

-- ---- Wall tiles ----
--
-- WHY WALLS CANNOT REUSE THE GLOBAL-CELL SCHEME: a floor cell is a square of
-- the map plane, so a global (cx, cy) derived from world coordinates addresses
-- it unambiguously. A wall has no map-plane area at all — two walls can occupy
-- the exact same (x, y) at different heights, and a single wall runs at an
-- arbitrary angle. So a wall cell is addressed in the wall's OWN (u, v) frame:
--
--   sectorId   which sector's loop the edge belongs to. Front and back of a
--              shared boundary are SEPARATE surfaces: painting the same
--              physical wall from both rooms produces two records, told apart
--              by which sector's edge addresses it.
--   holeIndex  nil for the outer loop, else which hole loop (pillars).
--   edgePos    1-based index into that loop; the edge runs
--              loop[edgePos] -> loop[edgePos + 1 wrapping]. Same addressing
--              SetEdgeTexture/NearestEdge/SplitEdge already share.
--   part       "mid" | "lower" | "upper" — which of the three quad kinds
--              SectorGeometry.Build emits for a linedef. A one-sided line
--              yields one `mid` spanning floor..ceiling; a two-sided line
--              yields a `lower` step where the floors differ and an `upper`
--              where the ceilings differ. The portal opening between them is
--              not a surface and is not paintable.
--   cu         cell index ALONG the edge from vertex loop[edgePos], stepping
--              by the tileset's cellW. Arc length, so any wall angle works —
--              the same quantity SectorEditPicking2D.EdgeProjection computes.
--   cv         cell index UPWARD from this sector's own floorZ, stepping by
--              cellH. Pegged to floorZ rather than to the quad's own z0 so the
--              origin is a property of the sector you painted from and does not
--              move when the NEIGHBOUR's floor or ceiling is edited.
local WALL_PARTS = { mid = true, lower = true, upper = true }

local function wallTileKey(sectorId: number, holeIndex: number?, edgePos: number,
	part: string, cu: number, cv: number): string
	-- holeIndex nil folds to 0: the outer loop is "hole zero" for keying only.
	-- The stored record keeps it absent, which is what keeps an exported map's
	-- ordinary (outer-loop) wall cells compact.
	return sectorId .. ":" .. (holeIndex or 0) .. ":" .. edgePos .. ":" .. part
		.. ":" .. cu .. ":" .. cv
end

-- `def.bg` (see PaintWallBackground below): a bulk-load from a re-exported
-- world file carries a background directly in `def`, same reasoning
-- PaintSurfaceTile's own def.bg handling documents — it must go through
-- applyOrientation too, and an interactive repaint of just the foreground
-- (the editor brush never sets def.bg) PRESERVES whatever background was
-- already on this cell instead of silently destroying it.
function SectorDocument:PaintWallTile(sectorId: number, holeIndex: number?, edgePos: number,
	part: string, cu: number, cv: number, def)
	assert(WALL_PARTS[part], "SectorDocument: unknown wall part " .. tostring(part))
	cu, cv = math.floor(cu), math.floor(cv)
	local key = wallTileKey(sectorId, holeIndex, edgePos, part, cu, cv)
	local old = self._surfaceTiles.wall[key]
	local rec = applyOrientation({
		sectorId = sectorId, holeIndex = holeIndex, edgePos = edgePos,
		part = part, cu = cu, cv = cv,
		set = def.set, tile = def.tile,
	}, def)
	if def.bg then
		rec.bg = applyOrientation({ set = def.bg.set, tile = def.bg.tile }, def.bg)
	elseif old and old.bg then
		rec.bg = old.bg
	end
	self._surfaceTiles.wall[key] = rec
	return rec
end

function SectorDocument:EraseWallTile(sectorId: number, holeIndex: number?, edgePos: number,
	part: string, cu: number, cv: number): boolean
	local key = wallTileKey(sectorId, holeIndex, edgePos, part, math.floor(cu), math.floor(cv))
	local had = self._surfaceTiles.wall[key] ~= nil
	self._surfaceTiles.wall[key] = nil
	return had
end

function SectorDocument:GetWallTile(sectorId: number, holeIndex: number?, edgePos: number,
	part: string, cu: number, cv: number)
	return self._surfaceTiles.wall[wallTileKey(sectorId, holeIndex, edgePos, part,
		math.floor(cu), math.floor(cv))]
end

-- Sets (or replaces) the texture behind an existing WALL cell's own tile —
-- what shows through wherever that tile's own art has a transparent margin,
-- in FIRST PERSON (the only view a wall ever renders in — see the header
-- above WALL_PARTS). Unlike PaintFloorBackground, a wall tile is NOT already
-- backed by nothing: addWallQuad always renders the wall's own assigned
-- sidedef texture underneath every painted cell, so this exists to let that
-- backing be something OTHER than the wall's own texture, chosen
-- explicitly — not to fix a black/void gap the way floor background does,
-- there isn't one for walls.
--
-- Requires the cell to already carry a foreground tile, same "nothing to
-- layer behind" refusal PaintFloorBackground uses — returns false (no
-- mutation) rather than warning, matching the silent-refusal convention
-- _paintCell already follows elsewhere.
-- def: { set, tile, rot?, flipX?, flipY? } — same shape as a foreground
-- tile's own def.
function SectorDocument:PaintWallBackground(sectorId: number, holeIndex: number?, edgePos: number,
	part: string, cu: number, cv: number, def): boolean
	local rec = self._surfaceTiles.wall[wallTileKey(sectorId, holeIndex, edgePos, part,
		math.floor(cu), math.floor(cv))]
	if not rec then
		return false
	end
	rec.bg = applyOrientation({ set = def.set, tile = def.tile }, def)
	return true
end

-- Clears ONLY the background — the foreground tile is untouched. No-op
-- (returns false) when there's nothing to clear, mirroring
-- EraseFloorBackground's own sweep-friendly contract.
function SectorDocument:EraseWallBackground(sectorId: number, holeIndex: number?, edgePos: number,
	part: string, cu: number, cv: number): boolean
	local rec = self._surfaceTiles.wall[wallTileKey(sectorId, holeIndex, edgePos, part,
		math.floor(cu), math.floor(cv))]
	if not rec or not rec.bg then
		return false
	end
	rec.bg = nil
	return true
end

-- Sorted by (sectorId, holeIndex, edgePos, part, cv, cu) — deterministic for
-- the same reason the flat layers are, with cv before cu so one wall's cells
-- read bottom-up row by row rather than in scattered columns. Returns fresh
-- clones, bg cloned too (not just the outer record) — same isolation
-- SurfaceTiles gives the flat layers, so a caller mutating a returned cell's
-- bg can't reach back into stored state.
function SectorDocument:WallTiles()
	local list = {}
	for _, rec in pairs(self._surfaceTiles.wall) do
		local clone = table.clone(rec)
		if clone.bg then
			clone.bg = table.clone(clone.bg)
		end
		list[#list + 1] = clone
	end
	table.sort(list, function(a, b)
		if a.sectorId ~= b.sectorId then return a.sectorId < b.sectorId end
		local ah, bh = a.holeIndex or 0, b.holeIndex or 0
		if ah ~= bh then return ah < bh end
		if a.edgePos ~= b.edgePos then return a.edgePos < b.edgePos end
		if a.part ~= b.part then return a.part < b.part end
		if a.cv ~= b.cv then return a.cv < b.cv end
		return a.cu < b.cu
	end)
	return list
end

function SectorDocument:HasWallTiles(): boolean
	return next(self._surfaceTiles.wall) ~= nil
end

-- Carries painted wall cells across a :SplitEdge — the one operation in this
-- file that can silently DESTROY art rather than merely hide it, which is why
-- it is called from inside SplitEdge itself rather than left to callers.
--
-- Inserting a vertex after `splitPos` does two things to the loop:
--   1. every edge past the split shifts one position up, so its cells must too;
--   2. the split edge itself becomes two edges, so its own cells have to be
--      DIVIDED between them.
--
-- (2) is decided by the cell's CENTRE against the split point's arc length,
-- the same "a cell has exactly one owner" rule floor cells use for sector
-- ownership. Cells landing on the second half are rebased onto the new edge's
-- origin. When the split does not fall on a cell boundary that rebasing rounds,
-- so art can shift by up to half a cell — unavoidable, since the new edge's
-- cell grid genuinely starts somewhere else, and far better than the
-- alternative of leaving every cell past the split pointing at the wrong wall.
--
-- A cell whose tileset is not in the registry cannot be measured (no cellW), so
-- it stays put on the first half — the same "skip what can't be resolved rather
-- than guess" stance the renderers take.
--
-- `splitU` is the distance from the edge's first vertex to the new one.
function SectorDocument:_renumberWallTilesForSplit(sectorId: number, holeIndex: number?,
	splitPos: number, splitU: number)
	local store = self._surfaceTiles.wall
	if next(store) == nil then return end
	-- Removals happen in-place (legal during pairs), reinserts are DEFERRED:
	-- adding a key mid-traversal is not.
	local moved = {}
	for key, rec in pairs(store) do
		if rec.sectorId == sectorId and rec.holeIndex == holeIndex then
			if rec.edgePos > splitPos then
				store[key] = nil
				rec.edgePos += 1
				moved[#moved + 1] = rec
			elseif rec.edgePos == splitPos then
				local set = Tileset.Get(rec.set)
				local cw = set and Tileset.CellSize(set)
				if cw and (rec.cu + 0.5) * cw > splitU then
					store[key] = nil
					rec.edgePos = splitPos + 1
					rec.cu = math.floor((rec.cu * cw - splitU) / cw + 0.5)
					moved[#moved + 1] = rec
				end
			end
		end
	end
	for _, rec in ipairs(moved) do
		store[wallTileKey(rec.sectorId, rec.holeIndex, rec.edgePos, rec.part, rec.cu, rec.cv)] = rec
	end
end

-- Cells whose CENTER no longer lies inside the sector that owns them (flat
-- layers), or whose edge has been shortened out from under them / deleted
-- entirely (walls) — the result of reshaping geometry after painting it.
-- Returns an array of the offending records, each tagged with the `layer` it
-- came from. Never mutates anything.
--
-- Orphans are reported, never auto-deleted: a vertex drag is a routine,
-- reversible editor gesture, and this editor has no undo. Silently destroying
-- art on every drag would make painted rooms effectively uneditable. The
-- renderers clip orphans away so they are invisible, and pulling the sector
-- back restores them.
--
-- `sectorAt(wx, wy) -> sectorId?` is INJECTED rather than required: the
-- point-in-sector test lives in SectorEditPicking2D (editor code), and a data
-- model that reached upward into the editor would invert this file's
-- dependency direction. `getTileset(setName) -> set?` defaults to the live
-- registry and is injected only by tests, which use fixture tilesets.
function SectorDocument:ValidateTiles(sectorAt, getTileset)
	getTileset = getTileset or Tileset.Get
	local orphans = {}
	for layer in pairs(FLAT_LAYERS) do
		for _, rec in ipairs(self:SurfaceTiles(layer)) do
			local set = getTileset(rec.set)
			-- An UNCLIPPED cell is outside its sector ON PURPOSE (detail hanging
			-- past a boundary, or painted over open void), so the containment
			-- test that defines an orphan does not apply to it at all. Reporting
			-- them here would bury the real orphans — the cells stranded by a
			-- vertex drag — under every deliberately-overhanging one.
			if set and not rec.unclipped then
				local wx, wy = Tileset.CellCenter(set, rec.cx, rec.cy)
				if sectorAt(wx, wy) ~= rec.sectorId then
					rec.layer = layer
					orphans[#orphans + 1] = rec
				end
			end
		end
	end
	for _, rec in ipairs(self:WallTiles()) do
		local set = getTileset(rec.set)
		if set then
			local sec = self._sectors[rec.sectorId]
			local loop = sec and (if rec.holeIndex then sec.holes and sec.holes[rec.holeIndex] else sec.loop)
			if not loop or not loop[rec.edgePos] then
				rec.layer = "wall"
				orphans[#orphans + 1] = rec
			else
				-- A vertex drag can shorten an edge past art already painted on
				-- it. The cell's own START must still be on the wall — a cell
				-- merely overhanging the far end is clipped by the renderer and
				-- is not an orphan.
				local n = #loop
				local v1 = self._vertices[loop[rec.edgePos]]
				local v2 = self._vertices[loop[rec.edgePos % n + 1]]
				local cw = Tileset.CellSize(set)
				local dx, dy = v2.x - v1.x, v2.y - v1.y
				if rec.cu * cw >= math.sqrt(dx * dx + dy * dy) then
					rec.layer = "wall"
					orphans[#orphans + 1] = rec
				end
			end
		end
	end
	return orphans
end

-- The `surfaceTiles` payload, or nil when nothing is painted on any layer. nil
-- is what keeps this whole feature invisible to existing maps: the key is
-- omitted entirely, so a map authored before tiles existed compiles and
-- re-exports byte-identically. An individual EMPTY layer is omitted for the same
-- reason — adding ceilings and walls must not make a floor-only map re-export
-- with two new empty tables in it.
--
-- `docToCompiledIndex` (Compile only, omitted by Serialize) additionally
-- resolves each cell's document sectorId to the COMPILED sector index, exactly
-- as resolveDecalList already does for floor/ceiling decals — and for the same
-- reason: renderers index map.sectors[] by that compiled number, and nothing
-- downstream can recover it from a document id. Both fields are kept, not one:
-- `sectorId` is what the editor addresses cells by, `sectorIndex` is what the
-- renderers match against, and a cell whose sector was deleted resolves to nil
-- here and is simply dropped from the compiled map while surviving in the
-- document (the same "report, don't destroy" stance ValidateTiles takes).
--
-- Wall cells need the extra resolution wall DECALS already get (see
-- resolveDecalList): only this document still knows an edge's vertices, so
-- Compile resolves each cell's edge to concrete world endpoints and carries the
-- painting sector's floorZ — the origin cv counts from. `part` alone then tells
-- SectorMeshBuilder which of the linedef's quads to lay the cell onto.
--
-- SHEET cells (see Tileset.luau's SHEETS section) are translated here too, on
-- the Compile path only: a cell painted as (sheet, sheet-grid key) leaves as
-- (piece, piece-local key), so every renderer keeps seeing plain piece
-- tilesets. `rec` is already a clone (SurfaceTiles/WallTiles), so this never
-- touches the document — Serialize still exports the sheet key. A sheet cell no
-- piece covers returns false and is dropped, like a cell whose sector is gone.
local function resolveSheetRef(ref): boolean
	local set = Tileset.Get(ref.set)
	if not Tileset.IsSheet(set) then return true end
	local _, pieceName, pieceKey = Tileset.ResolveTile(ref.set, ref.tile)
	if not pieceName then return false end
	ref.set, ref.tile = pieceName, pieceKey
	return true
end

local function resolveSheetCell(rec): boolean
	if rec.bg and not resolveSheetRef(rec.bg) then
		rec.bg = nil
	end
	return resolveSheetRef(rec)
end

local function resolveFlatTileLayer(self, layer, docToCompiledIndex)
	if not self:HasSurfaceTiles(layer) then return nil end
	local cells = self:SurfaceTiles(layer)
	if docToCompiledIndex then
		local kept = {}
		for _, rec in ipairs(cells) do
			local si = docToCompiledIndex[rec.sectorId]
			if si and resolveSheetCell(rec) then
				rec.sectorIndex = si
				kept[#kept + 1] = rec
			end
		end
		cells = kept
	end
	if #cells == 0 then return nil end
	return cells
end

local function resolveWallTiles(self, docToCompiledIndex)
	if not self:HasWallTiles() then return nil end
	local cells = self:WallTiles()
	if not docToCompiledIndex then
		return cells
	end
	local kept = {}
	for _, rec in ipairs(cells) do
		local si = docToCompiledIndex[rec.sectorId]
		local sec = self._sectors[rec.sectorId]
		local loop = sec and (if rec.holeIndex then sec.holes and sec.holes[rec.holeIndex] else sec.loop)
		if si and loop and loop[rec.edgePos] and resolveSheetCell(rec) then
			local n = #loop
			local v1 = self._vertices[loop[rec.edgePos]]
			local v2 = self._vertices[loop[rec.edgePos % n + 1]]
			rec.sectorIndex = si
			rec.x1, rec.y1 = v1.x, v1.y
			rec.x2, rec.y2 = v2.x, v2.y
			rec.floorZ = sec.floorZ
			kept[#kept + 1] = rec
		end
	end
	if #kept == 0 then return nil end
	return kept
end

local function surfaceTilesPayload(self, docToCompiledIndex)
	local out, any = {}, false
	for _, layer in ipairs({ "floor", "ceiling" }) do
		local cells = resolveFlatTileLayer(self, layer, docToCompiledIndex)
		if cells then
			out[layer] = cells
			any = true
		end
	end
	local wall = resolveWallTiles(self, docToCompiledIndex)
	if wall then
		out.wall = wall
		any = true
	end
	if not any then return nil end
	return out
end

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

-- Where the 2-D camera starts on map load, instead of always snapping
-- spawn-centered — e.g. an establishing shot the CAM_LERP follow then eases
-- onto the player for free. Scalar like spawn/music, not an entity. No FP
-- equivalent: FP's camera IS the player's eye every frame (no lerp layer to
-- seed), and spawnAngle already covers "which way you start facing" there.
function SectorDocument:SetDefaultCameraPose(x: number, y: number, zoom: number?)
	self._camDefaultX, self._camDefaultY, self._camDefaultZoom = x, y, zoom
end

function SectorDocument:GetDefaultCameraPose(): (number?, number?, number?)
	return self._camDefaultX, self._camDefaultY, self._camDefaultZoom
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
		if extra.camDefaultX ~= nil or extra.camDefaultY ~= nil or extra.camDefaultZoom ~= nil then
			self:SetDefaultCameraPose(extra.camDefaultX, extra.camDefaultY, extra.camDefaultZoom)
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
		if extra.camcues then
			for _, def in ipairs(extra.camcues) do self:AddCamCue(def) end
		end
		-- Routed through the Paint* write paths (not copied verbatim) for the
		-- same reason every other list here goes through its Add*: the write
		-- path normalizes the record, so a hand-edited world file carrying
		-- `rot = 0` or `flipX = false` loads to the same canonical shape the
		-- editor produces, and re-exports identically instead of churning.
		if extra.surfaceTiles then
			for _, layer in ipairs({ "floor", "ceiling" }) do
				for _, t in ipairs(extra.surfaceTiles[layer] or {}) do
					self:PaintSurfaceTile(layer, t.sectorId, t.cx, t.cy, t)
				end
			end
			for _, t in ipairs(extra.surfaceTiles.wall or {}) do
				self:PaintWallTile(t.sectorId, t.holeIndex, t.edgePos, t.part, t.cu, t.cv, t)
			end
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
	if self._camDefaultX ~= nil then scratchExtra.camDefaultX = self._camDefaultX end
	if self._camDefaultY ~= nil then scratchExtra.camDefaultY = self._camDefaultY end
	if self._camDefaultZoom ~= nil then scratchExtra.camDefaultZoom = self._camDefaultZoom end
	scratchExtra.objects       = resolveFlatList(self._objects, self._objectOrder)
	scratchExtra.emitters      = resolveFlatList(self._emitters, self._emitterOrder)
	scratchExtra.interactables = resolveFlatList(self._interactables, self._interactableOrder)
	scratchExtra.exits         = resolveFlatList(self._exits, self._exitOrder)
	scratchExtra.decals        = resolveDecalList(self, self._decalOrder, docToCompiledIndex)
	scratchExtra.sounds        = resolveFlatList(self._sounds, self._soundOrder)
	scratchExtra.camcues       = resolveFlatList(self._camcues, self._camcueOrder)
	-- Rides SectorMapBuilder:Compile(extra)'s verbatim key merge — no builder,
	-- validator or SectorMap change is needed for this to reach the renderers
	-- as map.data.surfaceTiles.
	scratchExtra.surfaceTiles  = surfaceTilesPayload(self, docToCompiledIndex)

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
	if self._camDefaultX ~= nil then extra.camDefaultX = self._camDefaultX end
	if self._camDefaultY ~= nil then extra.camDefaultY = self._camDefaultY end
	if self._camDefaultZoom ~= nil then extra.camDefaultZoom = self._camDefaultZoom end
	if #self._objectOrder > 0 then extra.objects = serializeOrderedList(self._objects, self._objectOrder) end
	if #self._emitterOrder > 0 then extra.emitters = serializeOrderedList(self._emitters, self._emitterOrder) end
	if #self._interactableOrder > 0 then
		extra.interactables = serializeOrderedList(self._interactables, self._interactableOrder)
	end
	if #self._exitOrder > 0 then extra.exits = serializeOrderedList(self._exits, self._exitOrder) end
	if #self._decalOrder > 0 then extra.decals = serializeOrderedList(self._decals, self._decalOrder) end
	if #self._soundOrder > 0 then extra.sounds = serializeOrderedList(self._sounds, self._soundOrder) end
	if #self._camcueOrder > 0 then extra.camcues = serializeOrderedList(self._camcues, self._camcueOrder) end
	-- nil (nothing painted) leaves the key off entirely, so every map authored
	-- before surface tiles existed re-exports byte-identically.
	extra.surfaceTiles = surfaceTilesPayload(self)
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
