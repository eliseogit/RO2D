-- SectorEditPicking2D: pure hit-testing for the top-down level editor. No
-- Roblox APIs — headless-testable like the rest of the sector pipeline.
--
-- Works against a LIVE SectorDocument directly (not a compiled SectorMap), so
-- sector/vertex/edge picking works mid-edit, before any recompile. Screen
-- coordinates are canvas-space px, matching the 960x540 convention every 2-D
-- UI element in this framework is authored against (Renderer.CANVAS_WIDTH/
-- HEIGHT); camX/camY/zoom are the same three numbers SectorTopDown:GetCamera
-- returns and SetEditCamera consumes, so a picker built from the live edit
-- camera and one built from the normal follow camera behave identically.
local SectorEditPicking2D = {}

function SectorEditPicking2D.ScreenToWorld(camX, camY, zoom, sx, sy): (number, number)
	return camX + sx / zoom, camY + sy / zoom
end

function SectorEditPicking2D.WorldToScreen(camX, camY, zoom, wx, wy): (number, number)
	return (wx - camX) * zoom, (wy - camY) * zoom
end

-- The world-space rect currently visible on a canvasW x canvasH screen, as
-- (minX, minY, maxX, maxY).
--
-- The edit camera is TOP-LEFT anchored, not centered: ScreenToWorld above maps
-- screen (0,0) to world (camX, camY), so the visible span runs from camX
-- FORWARD by one viewport, not outward by half a viewport in each direction.
-- That distinction is easy to get backwards — assuming a centered camera here
-- shifts the rect half a screen up-left, which culls anything past the middle
-- of the view while still drawing correctly-positioned things in the top-left
-- corner (the symptom looks like "it only renders in one quadrant", not like a
-- transform bug). Given as a named, tested function so viewport culling has one
-- answer instead of each caller re-deriving it.
function SectorEditPicking2D.ViewBounds(camX, camY, zoom, canvasW, canvasH): (number, number, number, number)
	return camX, camY, camX + canvasW / zoom, camY + canvasH / zoom
end

-- Nearest entry in an id-keyed {id -> {x=, y=, ...}} table to (wx, wy) within
-- maxDist world px. Returns id, distance — or nil if nothing is close enough.
-- Generic over vertices, objects, emitters, interactables, exits — anything
-- with plain top-level x/y. O(entries): fine for a click-driven pick against
-- maps this small, the same "cheap enough for interactive use" precedent
-- SectorMapViewer's per-pixel debug fill already set.
function SectorEditPicking2D.NearestFlat(entities, wx: number, wy: number, maxDist: number)
	local bestId, bestDist2 = nil, nil
	local maxDist2 = maxDist * maxDist
	for id, e in pairs(entities) do
		local dx, dy = e.x - wx, e.y - wy
		local d2 = dx * dx + dy * dy
		if d2 <= maxDist2 and (not bestDist2 or d2 < bestDist2) then
			bestId, bestDist2 = id, d2
		end
	end
	if not bestId then return nil end
	return bestId, math.sqrt(bestDist2)
end

-- Nearest vertex to world point (wx, wy) within maxDist world px.
function SectorEditPicking2D.NearestVertex(doc, wx: number, wy: number, maxDist: number)
	return SectorEditPicking2D.NearestFlat(doc:Vertices(), wx, wy, maxDist)
end

-- Resolves ANY decal record (floor/ceiling: direct x,y; wall: edge-relative
-- via edgePos/u/v, resolved to the CENTER of its placed quad) to a world
-- (x,y) point — the one place both 2-D icon rendering AND 2-D click-picking
-- read a decal's on-screen position from, so they can never drift apart.
-- Wall resolution mirrors SectorGeometry.DecalQuad's wall branch (unit
-- vector along the edge, offset by u), just against the live document
-- instead of a compiled map's already-resolved x1/y1/x2/y2.
function SectorEditPicking2D.DecalPosition(doc, decal): (number, number)
	if decal.surface ~= "wall" then
		return decal.x, decal.y
	end
	local sec = doc:GetSector(decal.sectorId)
	local loop = if decal.holeIndex then sec.holes[decal.holeIndex] else sec.loop
	local vertices = doc:Vertices()
	local n = #loop
	local v1 = vertices[loop[decal.edgePos]]
	local v2 = vertices[loop[decal.edgePos % n + 1]]
	local dx, dy = v2.x - v1.x, v2.y - v1.y
	local len = math.sqrt(dx * dx + dy * dy)
	if len < 1e-6 then return v1.x, v1.y end
	local centerU = decal.u + decal.width / 2
	return v1.x + dx / len * centerU, v1.y + dy / len * centerU
end

-- Nearest decal of EITHER surface to (wx,wy), within maxDist world px —
-- built by resolving every decal's on-screen position via DecalPosition
-- above, then reusing the generic NearestFlat scan. Builds a scratch table
-- each call — decal counts are small, same "cheap enough for interactive
-- use" precedent as the rest of this module.
function SectorEditPicking2D.NearestDecal(doc, wx: number, wy: number, maxDist: number)
	local flat = {}
	for id, d in pairs(doc:Decals()) do
		local x, y = SectorEditPicking2D.DecalPosition(doc, d)
		flat[id] = { x = x, y = y }
	end
	return SectorEditPicking2D.NearestFlat(flat, wx, wy, maxDist)
end

-- Closest point on segment (x1,y1)-(x2,y2) to (wx,wy), clamped to the
-- segment's extent — the same closest-point-on-segment formula SectorMover
-- already uses for wall pushout. Returns cx, cy.
local function closestPointOnSegment(wx, wy, x1, y1, x2, y2)
	local dx, dy = x2 - x1, y2 - y1
	local len2 = dx * dx + dy * dy
	local t = if len2 > 1e-9 then ((wx - x1) * dx + (wy - y1) * dy) / len2 else 0
	if t < 0 then t = 0 elseif t > 1 then t = 1 end
	return x1 + t * dx, y1 + t * dy
end

-- Squared perpendicular distance from (wx,wy) to segment (x1,y1)-(x2,y2).
local function pointSegmentDist2(wx, wy, x1, y1, x2, y2)
	local cx, cy = closestPointOnSegment(wx, wy, x1, y1, x2, y2)
	local ox, oy = wx - cx, wy - cy
	return ox * ox + oy * oy
end

-- Nearest edge to world point (wx, wy) within maxDist world px. Returns
-- sectorId, holeIndex (nil = outer loop), edgePos, distance — exactly the
-- (sectorId, edgePos, holeIndex) addressing SetEdgeTexture/SetEdgeOffset
-- already use, so a picked edge is immediately editable with no translation.
function SectorEditPicking2D.NearestEdge(doc, wx: number, wy: number, maxDist: number)
	local bestSectorId, bestHoleIndex, bestPos, bestDist2 = nil, nil, nil, nil
	local maxDist2 = maxDist * maxDist
	local vertices = doc:Vertices()

	local function scanLoop(sectorId, loop, holeIndex)
		local n = #loop
		for i = 1, n do
			local v1 = vertices[loop[i]]
			local v2 = vertices[loop[i % n + 1]]
			local d2 = pointSegmentDist2(wx, wy, v1.x, v1.y, v2.x, v2.y)
			if d2 <= maxDist2 and (not bestDist2 or d2 < bestDist2) then
				bestSectorId, bestHoleIndex, bestPos, bestDist2 = sectorId, holeIndex, i, d2
			end
		end
	end

	for sectorId, sec in pairs(doc:Sectors()) do
		scanLoop(sectorId, sec.loop, nil)
		if sec.holes then
			for hi, hloop in ipairs(sec.holes) do
				scanLoop(sectorId, hloop, hi)
			end
		end
	end
	if not bestDist2 then return nil end
	return bestSectorId, bestHoleIndex, bestPos, math.sqrt(bestDist2)
end

-- Nearest edge belonging to ONE specific sector. Returns holeIndex (nil = outer
-- loop), edgePos, distance — or nil when nothing of that sector is close enough.
--
-- NearestEdge above scans every sector and returns whichever edge is nearest
-- overall, which is exactly wrong for surface painting a wall: a shared boundary
-- is TWO coincident edges, one in each sector's loop, both at distance zero from
-- a hit on it. Which one NearestEdge returns depends on pairs() order over the
-- sector table — so the same click could paint the near room's face or the far
-- room's, unpredictably and differently between runs. Wall painting resolves the
-- sector FIRST (from which side of the linedef the camera is on) and then asks
-- this for the edge, which has exactly one answer.
function SectorEditPicking2D.NearestEdgeOfSector(doc, sectorId: number, wx: number, wy: number, maxDist: number)
	local sec = doc:GetSector(sectorId)
	if not sec then return nil end
	local vertices = doc:Vertices()
	local bestHoleIndex, bestPos, bestDist2 = nil, nil, nil

	local function scanLoop(loop, holeIndex)
		local n = #loop
		for i = 1, n do
			local v1 = vertices[loop[i]]
			local v2 = vertices[loop[i % n + 1]]
			local d2 = pointSegmentDist2(wx, wy, v1.x, v1.y, v2.x, v2.y)
			if d2 <= maxDist * maxDist and (not bestDist2 or d2 < bestDist2) then
				bestHoleIndex, bestPos, bestDist2 = holeIndex, i, d2
			end
		end
	end

	scanLoop(sec.loop, nil)
	for hi, hloop in ipairs(sec.holes or {}) do
		scanLoop(hloop, hi)
	end
	if not bestDist2 then return nil end
	return bestHoleIndex, bestPos, math.sqrt(bestDist2)
end

-- The sector on the OTHER side of one edge, or nil when the edge is solid (no
-- sector shares it). Matches by the edge's two endpoint COORDINATES, in either
-- direction — the same weld-by-coordinate rule SectorMapBuilder uses to fuse two
-- authored loop edges into one two-sided linedef, restated against the live
-- document so the editor can answer the question before any recompile.
--
-- Surface painting needs it to classify a wall into its "lower"/"upper"/"mid"
-- parts: those exist only because the neighbour's floor or ceiling sits at a
-- different height, and the document alone knows nothing of neighbours until
-- asked. Returns nil for a hole loop's edge that nothing matches, which is the
-- ordinary case for a solid pillar.
function SectorEditPicking2D.NeighborAcrossEdge(doc, sectorId: number, holeIndex: number?, edgePos: number)
	local sec = doc:GetSector(sectorId)
	if not sec then return nil end
	local loop = if holeIndex then sec.holes and sec.holes[holeIndex] else sec.loop
	if not loop or not loop[edgePos] then return nil end
	local vertices = doc:Vertices()
	local n = #loop
	local a = vertices[loop[edgePos]]
	local b = vertices[loop[edgePos % n + 1]]

	local function matches(loop2, i)
		local m = #loop2
		local c = vertices[loop2[i]]
		local d = vertices[loop2[i % m + 1]]
		return (c.x == a.x and c.y == a.y and d.x == b.x and d.y == b.y)
			or (c.x == b.x and c.y == b.y and d.x == a.x and d.y == a.y)
	end

	for otherId, other in pairs(doc:Sectors()) do
		if otherId ~= sectorId then
			for i = 1, #other.loop do
				if matches(other.loop, i) then return otherId end
			end
			for _, hloop in ipairs(other.holes or {}) do
				for i = 1, #hloop do
					if matches(hloop, i) then return otherId end
				end
			end
		end
	end
	return nil
end

-- Closest point on a specific edge (sectorId, edgePos, holeIndex — the exact
-- addressing NearestEdge/SetEdgeTexture/SplitEdge already share) to world
-- point (wx, wy). Returns px, py — the point SectorDocument:SplitEdge should
-- actually insert its new vertex at, so a wall-split lands exactly on the
-- wall instead of at an arbitrary offset toward the cursor.
function SectorEditPicking2D.ClosestPointOnEdge(doc, sectorId: number, holeIndex: number?, pos: number, wx: number, wy: number): (number, number)
	local sec = doc:GetSector(sectorId)
	local loop = if holeIndex then sec.holes[holeIndex] else sec.loop
	local vertices = doc:Vertices()
	local n = #loop
	local v1 = vertices[loop[pos]]
	local v2 = vertices[loop[pos % n + 1]]
	return closestPointOnSegment(wx, wy, v1.x, v1.y, v2.x, v2.y)
end

-- World-px distance along a specific edge (same addressing as
-- ClosestPointOnEdge) from its first vertex to the closest point to (wx,
-- wy), clamped to the edge's own length — the "u" coordinate a wall decal's
-- SectorDocument def expects (see AddDecal's surface="wall" doc comment).
-- Also returns the edge's total length, since callers placing a decal need
-- it to know how much room they actually have. Zero-length (degenerate)
-- edges return 0, 0 rather than dividing by zero.
function SectorEditPicking2D.EdgeProjection(doc, sectorId: number, holeIndex: number?, pos: number, wx: number, wy: number): (number, number)
	local sec = doc:GetSector(sectorId)
	local loop = if holeIndex then sec.holes[holeIndex] else sec.loop
	local vertices = doc:Vertices()
	local n = #loop
	local v1 = vertices[loop[pos]]
	local v2 = vertices[loop[pos % n + 1]]
	local dx, dy = v2.x - v1.x, v2.y - v1.y
	local len2 = dx * dx + dy * dy
	if len2 < 1e-9 then return 0, 0 end
	local len = math.sqrt(len2)
	local t = ((wx - v1.x) * dx + (wy - v1.y) * dy) / len2
	if t < 0 then t = 0 elseif t > 1 then t = 1 end
	return t * len, len
end

-- Sector containing world point (wx, wy), or nil. Even-odd ray-cast over the
-- sector's boundary edge SET, mirroring SectorMap:PointInSector's technique
-- but run directly against the LIVE document (no compile needed) so
-- sector-click-select works mid-edit.
function SectorEditPicking2D.SectorAt(doc, wx: number, wy: number)
	local vertices = doc:Vertices()

	local function loopCrossings(loop)
		local n = #loop
		local crossings = 0
		for i = 1, n do
			local v1 = vertices[loop[i]]
			local v2 = vertices[loop[i % n + 1]]
			if (v1.y > wy) ~= (v2.y > wy) then
				local t = (wy - v1.y) / (v2.y - v1.y)
				local cx = v1.x + t * (v2.x - v1.x)
				if cx > wx then
					crossings += 1
				end
			end
		end
		return crossings
	end

	for sectorId, sec in pairs(doc:Sectors()) do
		local inside = loopCrossings(sec.loop) % 2 == 1
		if inside and sec.holes then
			for _, hloop in ipairs(sec.holes) do
				if loopCrossings(hloop) % 2 == 1 then
					inside = false
					break
				end
			end
		end
		if inside then return sectorId end
	end
	return nil
end

-- The sector a world point belongs to for PURPOSES OF ANCHORING: the sector
-- containing it if there is one, otherwise the sector owning the nearest
-- boundary edge. Never nil unless the document has no sectors at all.
--
-- Surface painting uses it for UNCLIPPED cells, which may legitimately sit over
-- open void: such a cell still needs a sector to borrow a floor height and a
-- light level from, and "the room it is nearest to" is both what an author
-- means by painting just outside a wall and, crucially, STABLE — paint and
-- erase must resolve the same void point to the same cell, or art would become
-- unerasable.
--
-- Determinism is guarded TWICE, on purpose. The scan walks SectorOrder() — an
-- array — rather than pairs() over the id-keyed sector table, so iteration order
-- is fixed rather than left to the hash layout; and an exact distance tie then
-- resolves to the lowest sectorId, so the answer does not depend on iteration
-- order even if that array is ever reordered. Either alone would be enough
-- today; together the result is a property of the geometry and nothing else,
-- which is what "paint and erase resolve the same cell" actually needs.
function SectorEditPicking2D.AnchorSectorAt(doc, wx: number, wy: number): number?
	local inside = SectorEditPicking2D.SectorAt(doc, wx, wy)
	if inside then return inside end

	local vertices = doc:Vertices()
	local bestId, bestDist2 = nil, nil
	local function scanLoop(sectorId, loop)
		local n = #loop
		for i = 1, n do
			local v1 = vertices[loop[i]]
			local v2 = vertices[loop[i % n + 1]]
			local d2 = pointSegmentDist2(wx, wy, v1.x, v1.y, v2.x, v2.y)
			if not bestDist2 or d2 < bestDist2 or (d2 == bestDist2 and sectorId < bestId) then
				bestId, bestDist2 = sectorId, d2
			end
		end
	end
	for _, sectorId in ipairs(doc:SectorOrder()) do
		local sec = doc:GetSector(sectorId)
		if sec then
			scanLoop(sectorId, sec.loop)
			for _, hloop in ipairs(sec.holes or {}) do
				scanLoop(sectorId, hloop)
			end
		end
	end
	return bestId
end

-- Signed area x2 of triangle (a,b,c) — positive/negative/zero tells which
-- side c is on relative to directed edge a->b. Shared by pointInTriangle.
local function cross2(ax, ay, bx, by, cx, cy)
	return (bx - ax) * (cy - ay) - (by - ay) * (cx - ax)
end

-- True if (px,py) is inside-or-on triangle (ax,ay)-(bx,by)-(cx,cy), winding-
-- agnostic (checks the three signed areas all agree in sign, or are zero).
local function pointInTriangle(px, py, ax, ay, bx, by, cx, cy)
	local d1 = cross2(px, py, ax, ay, bx, by)
	local d2 = cross2(px, py, bx, by, cx, cy)
	local d3 = cross2(px, py, cx, cy, ax, ay)
	local hasNeg = d1 < 0 or d2 < 0 or d3 < 0
	local hasPos = d1 > 0 or d2 > 0 or d3 > 0
	return not (hasNeg and hasPos)
end

-- Finds a point strictly inside a simple polygon (world-space {x,y} pairs,
-- loop order) — the seed step of ear-clipping triangulation. Standard
-- computational-geometry technique: the vertex with the minimum y (ties
-- broken by minimum x) is PROVABLY convex for any simple polygon — every
-- other vertex has y >= it, so the interior can only open away from that
-- tie line. The triangle formed with its two loop neighbors is a valid "ear"
-- (guaranteed entirely inside the polygon) as long as no OTHER vertex falls
-- inside that candidate triangle; if one does (possible for a very concave
-- shape), advance to the next vertex around the loop and retry — every
-- simple polygon has at least one valid ear, so this always terminates.
-- The resulting centroid is strictly interior — never coincident with any
-- of the polygon's OWN edges/vertices — which is the whole point: earlier
-- approaches (see PolygonOverlapsExisting below) tested points that COULD
-- land exactly on the polygon's own boundary, which is also frequently
-- exactly where it touches/shares geometry with an EXISTING sector, hitting
-- an inherent ray-casting tie in SectorAt.
local function findInteriorPoint(points: { { number } }): (number, number)
	local n = #points
	local startI = 1
	for i = 2, n do
		local p, best = points[i], points[startI]
		if p[2] < best[2] or (p[2] == best[2] and p[1] < best[1]) then
			startI = i
		end
	end
	for k = 0, n - 1 do
		local i = (startI - 1 + k) % n + 1
		local prevI, nextI = (i - 2) % n + 1, i % n + 1
		local prev, cur, nxt = points[prevI], points[i], points[nextI]
		local isEar = true
		for j = 1, n do
			if j ~= prevI and j ~= i and j ~= nextI then
				local p = points[j]
				if pointInTriangle(p[1], p[2], prev[1], prev[2], cur[1], cur[2], nxt[1], nxt[2]) then
					isEar = false
					break
				end
			end
		end
		if isEar then
			return (prev[1] + cur[1] + nxt[1]) / 3, (prev[2] + cur[2] + nxt[2]) / 3
		end
	end
	-- Unreachable for any valid simple polygon (n >= 3 always has an ear) —
	-- degenerate/self-intersecting input falls back to a plain vertex
	-- average rather than erroring.
	local cx, cy = 0, 0
	for _, p in ipairs(points) do
		cx += p[1]
		cy += p[2]
	end
	return cx / n, cy / n
end

-- True if a candidate new sector polygon (world-space {x,y} point pairs, in
-- loop order — same shape SectorDocument:Sector's `points` takes) overlaps
-- any EXISTING sector's area. Cheap safety net for the gap SectorMapBuilder's
-- welder doesn't cover: it only catches SHARED-EDGE conflicts, not two
-- boundaries with no common vertex/edge at all whose interiors overlap.
--
-- Tests ONE point: a genuine interior point of the new polygon found via
-- findInteriorPoint above. Three earlier approaches (whole-polygon vertex-
-- average centroid; the polygon's own vertices; inset points along each
-- edge) all eventually tested a point that could land exactly ON the new
-- polygon's own boundary — which, whenever the new polygon shares a vertex,
-- edge, or an entire wall with the sector it's connecting to (the ENTIRE
-- POINT of drawing a connecting sector), is also exactly where SectorAt's
-- ray-cast has an inherent boundary tie and can misclassify the point as
-- "inside." A genuinely interior point can never coincide with the new
-- polygon's own boundary, so it can't hit that tie. Not a fully general
-- polygon-overlap test: a new sector that fully ENCLOSES an existing one,
-- where the existing one happens to sit entirely inside every ear tried,
-- would still slip through — an unusual enough mistake to leave as a known
-- gap rather than implementing full polygon-clip intersection.
function SectorEditPicking2D.PolygonOverlapsExisting(doc, points: { { number } }): boolean
	local ix, iy = findInteriorPoint(points)
	return SectorEditPicking2D.SectorAt(doc, ix, iy) ~= nil
end

-- Grid-snap quality-of-life setting: rounds (x, y) to the nearest multiple of
-- gridSize (world px). gridSize <= 0 means "off" (returns x, y unchanged) —
-- the level editor's own convention for disabling snapping entirely, per the
-- property panel's "0 = no snapping" field. Same round-half-up convention as
-- SectorDocument's own roundPx (math.floor(v + 0.5)), just against an
-- arbitrary step instead of a fixed 1px grain.
function SectorEditPicking2D.SnapToGrid(x: number, y: number, gridSize: number): (number, number)
	if gridSize <= 0 then
		return x, y
	end
	return math.floor(x / gridSize + 0.5) * gridSize, math.floor(y / gridSize + 0.5) * gridSize
end

-- Which EXISTING sector a candidate hole polygon belongs inside, or nil if
-- it doesn't land inside exactly one — the level editor's "Draw Hole" tool
-- uses this to find the target sector for SectorDocument:AddHole. Reuses
-- the same genuine-interior-point technique as PolygonOverlapsExisting (see
-- its header) rather than a vertex/centroid sample, for the same reason: a
-- hole often touches/welds onto the parent sector's own walls, which is
-- exactly where a boundary-exact sample point could hit SectorAt's ray-cast
-- tie. SectorAt already excludes area covered by an EXISTING hole, so a new
-- hole drawn overlapping one naturally returns nil here too, with no extra
-- logic needed.
function SectorEditPicking2D.SectorAtInteriorOf(doc, points: { { number } }): number?
	local ix, iy = findInteriorPoint(points)
	return SectorEditPicking2D.SectorAt(doc, ix, iy)
end

-- Returns a NEW points array with every point's x,y (indices 1,2) shifted by
-- (dx,dy); any other point-table fields (wallTex/upperTex/lowerTex/offsetU/
-- offsetV) are preserved unchanged. Pure — used by the level editor's paste
-- to reposition a copied pillar/room shape (from SectorDocument:GetLoopPoints)
-- without losing its per-edge overrides.
function SectorEditPicking2D.TranslatePoints(points: { { number } }, dx: number, dy: number): { { number } }
	local out = table.create(#points)
	for i, p in ipairs(points) do
		local np = table.clone(p)
		np[1], np[2] = p[1] + dx, p[2] + dy
		out[i] = np
	end
	return out
end

return SectorEditPicking2D
