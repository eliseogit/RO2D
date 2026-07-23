-- SectorMapBuilder: authoring helper for Doom-style sector maps.
-- Maps are described as one polygon per sector (plus optional hole loops for solid
-- islands like pillars); Compile() dedupes vertices, welds edges shared by two
-- sectors into two-sided linedefs, and emits the plain-table runtime format that
-- SectorMap.new consumes. Hand-writing vertex/linedef/sidedef indices directly is
-- error-prone enough that this builder IS the intended authoring format; the
-- compiled output is what the engine loads.
--
-- Units: world PIXELS for x/y AND z (16 px = 1 tile, matching spawnX/objects/
-- emitters in the old room format). The current tile renderer draws walls exactly
-- one tile tall, so floorZ = 0, ceilZ = 16 reproduces its implied geometry.
--
-- Authoring rules the welder depends on:
--   * A boundary shared by two sectors must be authored with the SAME two
--     endpoints in both polygons. If sector A's edge only partially overlaps
--     sector B's edge, split the longer edge by adding the split points to that
--     polygon (T-junctions are not auto-split; SectorMap warns about them).
--   * A sector fully inside another sector (pit, pedestal) = author a hole loop
--     in the outer sector AND a sector whose outer loop has the same points; the
--     welder pairs them into two-sided linedefs like any shared boundary.
--   * Winding does not matter; loops are re-oriented automatically.
--
-- Usage:
--   local B = SectorMapBuilder.new("MyMap")
--   B:Sector({
--       floorZ = 0, ceilZ = 16, light = nil,      -- light: per-sector ambient override [0,1]
--       floorTex = "rbxassetid://...", ceilTex = "rbxassetid://...",
--       wallTex  = "rbxassetid://...",            -- default for this sector's wall faces
--       points = { {32,32}, {224,32}, {224,288}, {32,288} },
--       holes  = { { {96,96}, {128,96}, {128,128}, {96,128} } },  -- solid islands
--   })
--   return B:Compile({ spawnX = 96, spawnY = 96, spawnAngle = 0 })
--
-- Per-edge texture overrides: extra named fields on the point that STARTS the edge
-- (the edge from that point to the next point in the list, in authored order):
--   { 224, 32, wallTex = "...", upperTex = "...", lowerTex = "..." }
-- wallTex overrides the mid texture on a one-sided edge; upperTex/lowerTex override
-- the step textures this sector's side shows where a neighbor's ceiling is lower /
-- floor is higher. offsetU/offsetV (world px) similarly override the sidedef's
-- texture offset, consumed by SectorMeshBuilder's wall UV math; both default to 0.

local SectorMapBuilder = {}
SectorMapBuilder.__index = SectorMapBuilder

-- Vertex dedup tolerance: coordinates are rounded to this grain before keying, so
-- points authored within half a grain of each other weld to one vertex. Fine enough
-- for hand-authored integer/px coordinates, coarse enough to absorb float noise.
local VERTEX_GRAIN = 0.01

function SectorMapBuilder.new(name: string)
	return setmetatable({
		_name    = name,
		_sectors = {},  -- authored defs, in Sector() call order (= final sector indices)
	}, SectorMapBuilder)
end

-- Registers a sector; returns its index (stable — Compile preserves call order).
function SectorMapBuilder:Sector(def)
	assert(type(def) == "table", "Sector: def table expected")
	assert(type(def.points) == "table" and #def.points >= 3,
		string.format("[%s] Sector %d: points must be a list of >= 3 {x, y} entries",
			self._name, #self._sectors + 1))
	assert(type(def.floorZ) == "number" and type(def.ceilZ) == "number",
		string.format("[%s] Sector %d: floorZ and ceilZ are required numbers",
			self._name, #self._sectors + 1))
	self._sectors[#self._sectors + 1] = def
	return #self._sectors
end

-- Twice the signed area of a loop of edge records (shoelace over directed edges).
-- Sign convention derived for SCREEN coordinates (+Y down) with the front normal
-- of a directed edge (dx, dy) defined as (dy, -dx):
--   negative area  -> the loop interior lies on the FRONT side of every edge
--   positive area  -> the interior lies on the back side
-- Outer loops therefore need negative area (sector interior = front side of its
-- own boundary) and hole loops positive area (sector interior is OUTSIDE the hole,
-- still on the front side).
local function signedArea2(edges)
	local a = 0
	for _, e in ipairs(edges) do
		a += e.x1 * e.y2 - e.x2 * e.y1
	end
	return a
end

-- Builds the directed edge list for one loop, oriented so the owning sector's
-- interior ends up on each edge's front side. Per-edge overrides stay attached to
-- their endpoint PAIR when the loop is reversed (the override was authored on the
-- edge, not on a direction).
local function buildLoop(points, wantNegativeArea)
	local n = #points
	local edges = table.create(n)
	for i = 1, n do
		local p1 = points[i]
		local p2 = points[i % n + 1]
		edges[i] = {
			x1 = p1[1], y1 = p1[2],
			x2 = p2[1], y2 = p2[2],
			-- Overrides ride on the edge's authored starting point.
			wallTex  = p1.wallTex,
			upperTex = p1.upperTex,
			lowerTex = p1.lowerTex,
			offsetU  = p1.offsetU,
			offsetV  = p1.offsetV,
		}
	end
	local negative = signedArea2(edges) < 0
	if negative ~= wantNegativeArea then
		for _, e in ipairs(edges) do
			e.x1, e.y1, e.x2, e.y2 = e.x2, e.y2, e.x1, e.y1
		end
	end
	return edges
end

-- extra: table merged into the output verbatim (spawnX/spawnY/spawnAngle, and any
-- passthrough fields like emitters/objects/interactables/exits for later phases).
function SectorMapBuilder:Compile(extra)
	local name = self._name

	-- 1. Collect every loop's directed edges, tagged with the owning sector.
	local allEdges = {}
	for si, def in ipairs(self._sectors) do
		for _, e in ipairs(buildLoop(def.points, true)) do
			e.sector = si
			allEdges[#allEdges + 1] = e
		end
		if def.holes then
			for hi, hole in ipairs(def.holes) do
				assert(#hole >= 3, string.format(
					"[%s] sector %d hole %d: needs >= 3 points", name, si, hi))
				for _, e in ipairs(buildLoop(hole, false)) do
					e.sector = si
					allEdges[#allEdges + 1] = e
				end
			end
		end
	end

	-- 2. Dedup vertices on the rounded-coordinate grain.
	local vertices, vertexKey = {}, {}
	local function vertexId(x, y)
		local kx = math.floor(x / VERTEX_GRAIN + 0.5)
		local ky = math.floor(y / VERTEX_GRAIN + 0.5)
		local key = kx .. "," .. ky
		local id = vertexKey[key]
		if not id then
			vertices[#vertices + 1] = { x = kx * VERTEX_GRAIN, y = ky * VERTEX_GRAIN }
			id = #vertices
			vertexKey[key] = id
		end
		return id
	end

	-- 3. Weld: edges sharing an (unordered) vertex pair merge into one two-sided
	-- linedef. Loop orientation guarantees the two claimants run in opposite
	-- directions, so same-direction duplicates or a third claimant are authoring
	-- errors (overlapping sector interiors), not weldable geometry.
	local linedefs, sidedefs = {}, {}
	local pairOwner = {}  -- pairKey -> linedef index awaiting (or holding) a back side

	local function makeSidedef(edge, sectorDef)
		sidedefs[#sidedefs + 1] = {
			sector   = edge.sector,
			-- midTex only renders on one-sided walls; the welder clears it when a
			-- back side arrives (open portal). upper/lower stay resolved either way
			-- so a step at this boundary has textures without a second lookup.
			midTex   = edge.wallTex or sectorDef.wallTex,
			upperTex = edge.upperTex or sectorDef.wallTex,
			lowerTex = edge.lowerTex or sectorDef.wallTex,
			offsetU  = edge.offsetU or 0,
			offsetV  = edge.offsetV or 0,
		}
		return #sidedefs
	end

	for _, e in ipairs(allEdges) do
		local v1 = vertexId(e.x1, e.y1)
		local v2 = vertexId(e.x2, e.y2)
		if v1 == v2 then
			error(string.format(
				"[%s] sector %d: degenerate zero-length edge at (%.1f, %.1f)",
				name, e.sector, e.x1, e.y1))
		end
		local pairKey = if v1 < v2 then v1 .. ":" .. v2 else v2 .. ":" .. v1
		local existing = pairOwner[pairKey]
		if not existing then
			linedefs[#linedefs + 1] = {
				v1 = v1, v2 = v2,
				front = makeSidedef(e, self._sectors[e.sector]),
				back  = nil,
			}
			pairOwner[pairKey] = #linedefs
		else
			local line = linedefs[existing]
			if line.back then
				error(string.format(
					"[%s] three sectors claim the edge (%.1f, %.1f)-(%.1f, %.1f); "
						.. "sector interiors overlap", name, e.x1, e.y1, e.x2, e.y2))
			end
			if line.v1 == v1 then
				error(string.format(
					"[%s] sectors %d and %d claim the SAME side of edge "
						.. "(%.1f, %.1f)-(%.1f, %.1f); their interiors overlap",
					name, sidedefs[line.front].sector, e.sector, e.x1, e.y1, e.x2, e.y2))
			end
			line.back = makeSidedef(e, self._sectors[e.sector])
			-- Open portal: neither side draws a full-height mid wall.
			sidedefs[line.front].midTex = nil
			sidedefs[line.back].midTex  = nil
		end
	end

	-- 4. Emit sectors in authored order (indices in sidedefs already match).
	local sectors = table.create(#self._sectors)
	for si, def in ipairs(self._sectors) do
		if def.ceilZ <= def.floorZ then
			error(string.format(
				"[%s] sector %d: ceilZ (%.1f) must exceed floorZ (%.1f)",
				name, si, def.ceilZ, def.floorZ))
		end
		sectors[si] = {
			floorZ   = def.floorZ,
			ceilZ    = def.ceilZ,
			light    = def.light,
			floorTex = def.floorTex,
			ceilTex  = def.ceilTex,
		}
	end

	local out = {
		name     = name,
		vertices = vertices,
		linedefs = linedefs,
		sidedefs = sidedefs,
		sectors  = sectors,
	}
	if extra then
		for k, v in pairs(extra) do
			out[k] = v
		end
	end
	return out
end

return SectorMapBuilder
