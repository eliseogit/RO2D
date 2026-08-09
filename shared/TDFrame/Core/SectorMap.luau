--!native
-- SectorMap: runtime authority on sector-map geometry — the successor to
-- RoomManager for the Doom-style engine. new() validates a compiled map table
-- (from SectorMapBuilder, or hand-written in the same shape), precomputes the
-- derived data every downstream system needs, and exposes the spatial queries the
-- renderer (phase 2) and collision (phase 3) build on.
--
-- Validation is deliberately LOUD: maps are hand-authored with no editor, so a
-- malformed map must fail at load with coordinates in the message, not render
-- garbage three phases later. error() = the map is unusable; warn() = probably an
-- authoring mistake but geometry is still consistent enough to run.
--
-- Derived per linedef (index-matched to data.linedefs):
--   x1,y1,x2,y2   endpoint coordinates (world px)
--   dx,dy,len     direction and length
--   nx,ny         UNIT front normal (dy,-dx)/len — points INTO the front sector
--   minX..maxY    bounding box
--   front,back    sidedef indices (back nil = solid one-sided wall)
--   twoSided      back ~= nil
-- Derived per sector: lines (boundary linedef indices, each listed once even when
-- the sector is on both sides), neighbors (sector index set), bbox.
--
-- Units: world pixels for x/y/z throughout (16 px = 1 tile).

local SectorMap = {}
SectorMap.__index = SectorMap

-- Blockmap cell size (px). Collision queries cover a moving ~28 px player box, so
-- 4-tile cells keep candidate lists short without bloating cell counts on big maps.
local BLOCK_CELL = 64

-- Distance (px) the orientation check probes on each side of a linedef midpoint,
-- and the T-junction tolerance. Sectors thinner than 2*SIDE_EPS would false-fail
-- the orientation check — at 16 px/tile nothing playable is that thin.
local SIDE_EPS = 0.5

-- Even-odd crossing test of point (x, y) against one linedef, for the ray toward
-- +X. The half-open y test ((y1 > y) ~= (y2 > y)) counts each vertex crossing
-- exactly once and skips horizontal edges entirely.
local function crossesRay(L, x, y)
	if (L.y1 > y) == (L.y2 > y) then
		return false
	end
	return x < L.x1 + (y - L.y1) * (L.x2 - L.x1) / (L.y2 - L.y1)
end

-- Point-in-sector over the sector's boundary set. Holes are boundary linedefs too,
-- so a point inside a pillar island crosses them and lands back on "outside".
local function pointInSector(self, si, x, y)
	local sec = self.sectors[si]
	local bb = sec.bbox
	if x < bb.minX or x > bb.maxX or y < bb.minY or y > bb.maxY then
		return false
	end
	local lines = self.lines
	local inside = false
	for _, li in ipairs(sec.lines) do
		if crossesRay(lines[li], x, y) then
			inside = not inside
		end
	end
	return inside
end

function SectorMap.new(data)
	local name = data.name or "?"
	local function fail(fmt, ...)
		error(string.format("[SectorMap:%s] " .. fmt, name, ...), 0)
	end
	local function complain(fmt, ...)
		warn(string.format("[SectorMap:%s] " .. fmt, name, ...))
	end

	local vertices = data.vertices
	local rawLines = data.linedefs
	local sidedefs = data.sidedefs
	local rawSects = data.sectors
	if not (vertices and rawLines and sidedefs and rawSects) then
		fail("map table must have vertices, linedefs, sidedefs, sectors")
	end
	if #rawSects == 0 then fail("map has no sectors") end

	local self = setmetatable({
		name     = name,
		data     = data,      -- raw compiled table (spawn, passthrough fields)
		vertices = vertices,
		sidedefs = sidedefs,
	}, SectorMap)

	-- Sector records first, so sidedef validation can reference them.
	local sectors = table.create(#rawSects)
	for si, s in ipairs(rawSects) do
		if type(s.floorZ) ~= "number" or type(s.ceilZ) ~= "number" then
			fail("sector %d: floorZ/ceilZ must be numbers", si)
		end
		if s.ceilZ <= s.floorZ then
			complain("sector %d: ceilZ (%.1f) <= floorZ (%.1f) — zero or negative headroom",
				si, s.ceilZ, s.floorZ)
		end
		sectors[si] = {
			floorZ   = s.floorZ,
			ceilZ    = s.ceilZ,
			light    = s.light,
			floorTex = s.floorTex,
			ceilTex  = s.ceilTex,
			lines     = {},
			neighbors = {},
			bbox      = nil,  -- filled below once boundary lines are known
		}
	end
	self.sectors = sectors

	for di, sd in ipairs(sidedefs) do
		if not sectors[sd.sector] then
			fail("sidedef %d references missing sector %s", di, tostring(sd.sector))
		end
	end

	-- Derived linedef records + per-sector boundary lists.
	local lines = table.create(#rawLines)
	for li, L in ipairs(rawLines) do
		local a = vertices[L.v1]
		local b = vertices[L.v2]
		if not a or not b then
			fail("linedef %d references missing vertex %s/%s",
				li, tostring(L.v1), tostring(L.v2))
		end
		local front = sidedefs[L.front]
		if not front then
			fail("linedef %d has no front sidedef", li)
		end
		local back = if L.back then sidedefs[L.back] else nil
		if L.back and not back then
			fail("linedef %d references missing back sidedef %s", li, tostring(L.back))
		end

		local dx = b.x - a.x
		local dy = b.y - a.y
		local len = math.sqrt(dx * dx + dy * dy)
		if len < 1e-6 then
			fail("linedef %d is zero-length at (%.1f, %.1f)", li, a.x, a.y)
		end
		local rec = {
			v1 = L.v1, v2 = L.v2,
			front = L.front, back = L.back,
			x1 = a.x, y1 = a.y, x2 = b.x, y2 = b.y,
			dx = dx, dy = dy, len = len,
			nx = dy / len, ny = -dx / len,
			minX = math.min(a.x, b.x), minY = math.min(a.y, b.y),
			maxX = math.max(a.x, b.x), maxY = math.max(a.y, b.y),
			twoSided = back ~= nil,
		}
		lines[li] = rec

		local fs = front.sector
		local bs = back and back.sector
		table.insert(sectors[fs].lines, li)
		if bs and bs ~= fs then
			table.insert(sectors[bs].lines, li)
			sectors[fs].neighbors[bs] = true
			sectors[bs].neighbors[fs] = true
		elseif bs == fs then
			complain("linedef %d (%.1f, %.1f)-(%.1f, %.1f): front and back are both sector %d",
				li, a.x, a.y, b.x, b.y, fs)
		end
	end
	self.lines = lines

	-- Sector bounding boxes + map bounds.
	local mapMinX, mapMinY = math.huge, math.huge
	local mapMaxX, mapMaxY = -math.huge, -math.huge
	for si, sec in ipairs(sectors) do
		if #sec.lines < 3 then
			fail("sector %d has %d boundary linedefs; a closed region needs >= 3",
				si, #sec.lines)
		end
		local bb = { minX = math.huge, minY = math.huge, maxX = -math.huge, maxY = -math.huge }
		for _, li in ipairs(sec.lines) do
			local L = lines[li]
			if L.minX < bb.minX then bb.minX = L.minX end
			if L.minY < bb.minY then bb.minY = L.minY end
			if L.maxX > bb.maxX then bb.maxX = L.maxX end
			if L.maxY > bb.maxY then bb.maxY = L.maxY end
		end
		sec.bbox = bb
		if bb.minX < mapMinX then mapMinX = bb.minX end
		if bb.minY < mapMinY then mapMinY = bb.minY end
		if bb.maxX > mapMaxX then mapMaxX = bb.maxX end
		if bb.maxY > mapMaxY then mapMaxY = bb.maxY end
	end
	self.bounds = Rect.new(mapMinX, mapMinY, mapMaxX, mapMaxY)

	-- Closure check: in a sector's boundary multiset every vertex must be touched
	-- an even number of times (each loop enters and leaves it). Odd degree = a gap
	-- or a stray edge, the classic hand-authoring failure.
	for si, sec in ipairs(sectors) do
		local degree = {}
		for _, li in ipairs(sec.lines) do
			local L = lines[li]
			degree[L.v1] = (degree[L.v1] or 0) + 1
			degree[L.v2] = (degree[L.v2] or 0) + 1
		end
		for vi, d in pairs(degree) do
			if d % 2 ~= 0 then
				local v = vertices[vi]
				fail("sector %d boundary is not closed at vertex (%.1f, %.1f)",
					si, v.x, v.y)
			end
		end
	end

	-- Orientation check: a point nudged off each linedef's midpoint along the
	-- front normal must land in the front sector, and along -normal in the back
	-- sector (when present). Catches flipped loops and mislinked sidedefs — the
	-- renderer and collision both trust these normals.
	for li, L in ipairs(lines) do
		local mx = (L.x1 + L.x2) * 0.5
		local my = (L.y1 + L.y2) * 0.5
		local fs = sidedefs[L.front].sector
		if not pointInSector(self, fs, mx + L.nx * SIDE_EPS, my + L.ny * SIDE_EPS) then
			fail("linedef %d (%.1f, %.1f)-(%.1f, %.1f): front side does not face sector %d"
				.. " — loop wound backwards or sidedefs swapped", li, L.x1, L.y1, L.x2, L.y2, fs)
		end
		if L.back then
			local bs = sidedefs[L.back].sector
			if not pointInSector(self, bs, mx - L.nx * SIDE_EPS, my - L.ny * SIDE_EPS) then
				fail("linedef %d (%.1f, %.1f)-(%.1f, %.1f): back side does not face sector %d",
					li, L.x1, L.y1, L.x2, L.y2, bs)
			end
		end
	end

	-- T-junction sweep: a vertex lying on the interior of another linedef means
	-- two boundaries overlap without sharing endpoints, so the welder could not
	-- pair them — the seam renders/collides one-sided. Warn with coordinates;
	-- the fix is splitting that edge in the authored polygon. O(V * L), load-time.
	for vi, v in ipairs(vertices) do
		for li, L in ipairs(lines) do
			if L.v1 ~= vi and L.v2 ~= vi
				and v.x >= L.minX - SIDE_EPS and v.x <= L.maxX + SIDE_EPS
				and v.y >= L.minY - SIDE_EPS and v.y <= L.maxY + SIDE_EPS then
				-- Perpendicular distance from v to the (infinite) line, then bound
				-- to the segment via the projection parameter.
				local t = ((v.x - L.x1) * L.dx + (v.y - L.y1) * L.dy) / (L.len * L.len)
				if t > 0 and t < 1 then
					local px = L.x1 + t * L.dx
					local py = L.y1 + t * L.dy
					local ddx, ddy = v.x - px, v.y - py
					if ddx * ddx + ddy * ddy < SIDE_EPS * SIDE_EPS then
						complain("T-junction: vertex (%.1f, %.1f) lies on linedef %d "
							.. "(%.1f, %.1f)-(%.1f, %.1f) without splitting it — "
							.. "this seam will not weld", v.x, v.y, li, L.x1, L.y1, L.x2, L.y2)
					end
				end
			end
		end
	end

	-- Blockmap: uniform grid of linedef-index lists over the map bounds, built
	-- from each linedef's bbox (conservative — a diagonal line claims its whole
	-- bbox's cells). Collision's candidate query; the renderer's ray march uses
	-- sector adjacency instead and never touches this.
	local bmCols = math.max(1, math.ceil((mapMaxX - mapMinX) / BLOCK_CELL))
	local bmRows = math.max(1, math.ceil((mapMaxY - mapMinY) / BLOCK_CELL))
	local cells = table.create(bmRows * bmCols)
	for li, L in ipairs(lines) do
		local c0 = math.clamp(math.floor((L.minX - mapMinX) / BLOCK_CELL) + 1, 1, bmCols)
		local c1 = math.clamp(math.floor((L.maxX - mapMinX) / BLOCK_CELL) + 1, 1, bmCols)
		local r0 = math.clamp(math.floor((L.minY - mapMinY) / BLOCK_CELL) + 1, 1, bmRows)
		local r1 = math.clamp(math.floor((L.maxY - mapMinY) / BLOCK_CELL) + 1, 1, bmRows)
		for r = r0, r1 do
			for c = c0, c1 do
				local idx = (r - 1) * bmCols + c
				local cell = cells[idx]
				if not cell then
					cell = {}
					cells[idx] = cell
				end
				cell[#cell + 1] = li
			end
		end
	end
	self._bmCols  = bmCols
	self._bmRows  = bmRows
	self._bmCells = cells

	return self
end

-- Membership test for one known sector — the cheap "am I still here?" query
-- movement code asks every frame before falling back to the global scan.
function SectorMap:PointInSector(si: number, x: number, y: number): boolean
	return pointInSector(self, si, x, y)
end

-- Sector index containing world point (x, y), or nil in the void. Brute scan with
-- bbox prefilter — fine for spawn/teleport/debug lookups. Movement code (phase 3)
-- should check its last sector via PointInSector first, not call this per step.
function SectorMap:GetSectorAt(x: number, y: number)
	for si in ipairs(self.sectors) do
		if pointInSector(self, si, x, y) then
			return si
		end
	end
	return nil
end

-- Nearest point to (x, y) that lies inside SOME sector, or nil if there is none
-- within maxPx. Returns (x, y) unchanged when it is already in a sector.
--
-- Recovery helper for SPAWN placement only — a map whose authored spawn sits in
-- the void (SectorGauntlet did, 2026-08-08: a re-authored pillar swallowed the
-- spawn point) would otherwise drop the player into nothing, ungrounded. Callers
-- should warn when this actually moves a point; silently relocating the player is
-- worse than a loud map bug.
--
-- Deliberately a bounded square-ring scan rather than a nearest-edge projection:
-- it needs no extra geometry and is deterministic. The FIRST ring containing any
-- hit is scanned to completion and its euclidean-closest hit wins — returning the
-- first hit found instead would pick an arbitrary point along that ring (every
-- point on it shares a chebyshev distance, not a euclidean one). Not for
-- per-frame use.
local NEAREST_STEP = 4    -- px between probes; 1/4 tile
function SectorMap:NearestSectorPoint(x: number, y: number, maxPx: number?)
	if self:GetSectorAt(x, y) then
		return x, y
	end
	local limit = maxPx or 256
	for r = NEAREST_STEP, limit, NEAREST_STEP do
		local bestX, bestY, bestD2 = nil, nil, math.huge
		-- Probe the ring at radius r: top and bottom rows, then left and right
		-- columns (the rows already covered the corners).
		for d = -r, r, NEAREST_STEP do
			for _, p in ipairs({
				{ x + d, y - r }, { x + d, y + r },
				{ x - r, y + d }, { x + r, y + d },
			}) do
				local px, py = p[1], p[2]
				if self:GetSectorAt(px, py) then
					local dx, dy = px - x, py - y
					local d2 = dx * dx + dy * dy
					if d2 < bestD2 then
						bestX, bestY, bestD2 = px, py, d2
					end
				end
			end
		end
		if bestX then
			return bestX, bestY
		end
	end
	return nil, nil
end

-- Floor/ceiling heights at a point (nil, nil in the void). The single-height-per-
-- point property of the data model makes this THE height query.
function SectorMap:GetHeightsAt(x: number, y: number)
	local si = self:GetSectorAt(x, y)
	if not si then
		return nil, nil
	end
	local s = self.sectors[si]
	return s.floorZ, s.ceilZ
end

-- Deduped linedef indices whose blockmap cells overlap the query rect. Candidate
-- set for collision sweeps; callers do the exact segment tests.
function SectorMap:GetLinesNear(minX: number, minY: number, maxX: number, maxY: number)
	local bounds = self.bounds
	local bmCols, bmRows = self._bmCols, self._bmRows
	local c0 = math.clamp(math.floor((minX - bounds.Min.X) / BLOCK_CELL) + 1, 1, bmCols)
	local c1 = math.clamp(math.floor((maxX - bounds.Min.X) / BLOCK_CELL) + 1, 1, bmCols)
	local r0 = math.clamp(math.floor((minY - bounds.Min.Y) / BLOCK_CELL) + 1, 1, bmRows)
	local r1 = math.clamp(math.floor((maxY - bounds.Min.Y) / BLOCK_CELL) + 1, 1, bmRows)
	local out, seen = {}, {}
	for r = r0, r1 do
		for c = c0, c1 do
			local cell = self._bmCells[(r - 1) * bmCols + c]
			if cell then
				for _, li in ipairs(cell) do
					if not seen[li] then
						seen[li] = true
						out[#out + 1] = li
					end
				end
			end
		end
	end
	return out
end

function SectorMap:GetBounds(): Rect
	return self.bounds
end

return SectorMap
