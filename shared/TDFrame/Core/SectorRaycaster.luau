--!native
-- SectorRaycaster: per-column ray casting against sector-map linedefs — the
-- sector engine's replacement for RaycastEngine's grid DDA. Instead of a spatial
-- grid, each ray walks the SECTOR ADJACENCY GRAPH: starting in the camera's
-- sector, it tests only that sector's boundary linedefs, takes the nearest
-- forward intersection (for any closed region — convex or not — that is the exit
-- edge), and either stops (one-sided linedef = solid wall) or hops through the
-- portal into the neighbor sector and repeats. Typical cost per ray is a few
-- dozen segment tests, the same order as the DDA's grid steps.
--
-- Phase 2a scope: two-sided linedefs are traversed WITHOUT drawing — upper/lower
-- step rendering at height changes arrives with the column-composition pass
-- (phase 2b). A ray that exhausts maxDist or MAX_PORTALS returns a fog slice.
--
-- Slice contract (consumed by FPRenderer:RenderWalls; `texId ~= nil` is what
-- marks a slice as sector-engine rather than tile-DDA):
--   distance  perpendicular distance in TILE units (fisheye-corrected)
--   side      0 or 1, matching the tile engine's convention (1 = the wall face's
--             normal is mostly vertical) so SIDE_DARK shades axis-aligned sector
--             walls identically to the tile engine
--   u         texture U, unclamped: world distance along the linedef / TILE_SIZE,
--             plus the sidedef's offsetU (in texture-widths). One texture repeat
--             per 16 world px — the renderer's floor(u*texW) % texW wraps it.
--   texId     wall texture asset id from the hit sidedef (nil = untextured; the
--             renderer falls back to grey fog)
--   wx, wy    exact hit point in TILE units (lighting + emitter sampling)
--   light     the hit sector's per-sector ambient override (may be nil)
--   line      linedef index (debugging, future decals)
local SectorRaycaster = {}
SectorRaycaster.__index = SectorRaycaster

local TILE_SIZE = 16   -- world px per tile; must match Lighting.TILE_SIZE

-- Hard cap on portal hops per ray: generous for real maps (a ray crossing 64
-- sectors is degenerate authoring), prevents runaway loops on bad geometry.
local MAX_PORTALS = 64

-- Minimum ray-parameter advance (px) between crossings. Guards against re-hitting
-- the portal just crossed when float error puts the intersection marginally
-- behind the accumulated lower bound.
local T_EPS = 1e-3

-- Segment-parameter slack: intersections within this margin outside [0, 1] still
-- count, so rays passing through a shared vertex can't slip between the two
-- segments that meet there.
local S_EPS = 1e-4

-- Portal-event capacity per column for CastColumns. A ray crossing 16 sectors
-- before hitting a wall is already extreme authoring; overflow degrades to an
-- open (fog) ending, never an error.
local MAX_EV = 16

function SectorRaycaster:RebuildRays(numCols, fov)
	local halfFov = fov / 2
	local rayDirs = table.create(numCols)
	local cosRel  = table.create(numCols)
	for col = 1, numCols do
		-- Single-column casts (tests) take the view axis; the tile engine's
		-- (col-1)/(numCols-1) would divide 0/0.
		local t     = if numCols > 1 then (col - 1) / (numCols - 1) else 0.5
		local angle = -halfFov + t * fov
		rayDirs[col] = { dx = math.cos(angle), dy = math.sin(angle) }
		-- Perpendicular = euclidean * cos(column's view-relative angle). The DDA
		-- got this correction structurally; here it's one multiply per hit.
		cosRel[col] = math.cos(angle)
	end
	self._rayDirs = rayDirs
	self._cosRel  = cosRel
	self._numCols = numCols
	self._fov     = fov

	-- Reusable per-frame event storage for CastColumns (phase 2b): flat parallel
	-- arrays, column col's events at indices (col-1)*MAX_EV + 1 .. + count[col].
	-- Preallocated once per RebuildRays so casting allocates nothing per frame.
	local n = numCols * MAX_EV
	self._ev = {
		n     = numCols,
		maxEv = MAX_EV,
		count = table.create(numCols, 0),
		-- Sector the column's ray ended in WITHOUT hitting a solid wall (range/
		-- overflow cap): the renderer extends that sector's flats to the fog
		-- limit. 0 = the column was closed by a solid wall (or started in void).
		final = table.create(numCols, 0),
		d     = table.create(n, 0),  -- perpendicular distance, tile units
		line  = table.create(n, 0),  -- linedef index
		u     = table.create(n, 0),  -- texture U (see Cast's slice contract)
		from  = table.create(n, 0),  -- sector the ray was in before this crossing
		to    = table.create(n, 0),  -- sector beyond the portal; 0 = solid wall
		sd    = table.create(n, 0),  -- sidedef index FACING the ray (textures)
		wx    = table.create(n, 0),  -- hit point, tile units (lighting/emitters)
		wy    = table.create(n, 0),
	}
end

function SectorRaycaster.new(sectorMap, numCols, fov)
	local self = setmetatable({ _map = sectorMap }, SectorRaycaster)
	self:RebuildRays(numCols, fov)
	return self
end

-- Swaps the active map (dev map cycling). Ray tables are map-independent.
function SectorRaycaster:SetMap(sectorMap)
	self._map = sectorMap
end

function SectorRaycaster:GetMap()
	return self._map
end

-- Marches one ray from (px, py) along unit direction (rdx, rdy), starting inside
-- sector `startSector`, up to maxDistPx. Returns (t, lineIdx, s, sector) for a
-- solid hit — t = ray parameter in px, s = normalized position along the linedef,
-- sector = the sector the ray was in when it hit — or nil for fog/no-hit.
local function marchRay(map, px, py, rdx, rdy, startSector, maxDistPx)
	local lines   = map.lines
	local sectors = map.sectors
	local sidedefs = map.sidedefs
	local cur  = startSector
	local tMin = 0

	for _ = 1, MAX_PORTALS do
		-- Nearest forward boundary crossing of the current sector.
		local bestT, bestS, bestLine = math.huge, 0, nil
		for _, li in ipairs(sectors[cur].lines) do
			local L = lines[li]
			-- denom = cross(rayDir, edgeDir); parallel edges never cross.
			local denom = rdx * L.dy - rdy * L.dx
			if denom > -1e-9 and denom < 1e-9 then
				continue
			end
			local qx = L.x1 - px
			local qy = L.y1 - py
			local invDenom = 1 / denom
			-- t: distance along the ray to the intersection (px units).
			local t = (qx * L.dy - qy * L.dx) * invDenom
			if t <= tMin + T_EPS or t >= bestT then
				continue
			end
			-- s: position along the segment, in [0, 1] (with vertex slack).
			local s = (qx * rdy - qy * rdx) * invDenom
			if s >= -S_EPS and s <= 1 + S_EPS then
				bestT, bestS, bestLine = t, s, li
			end
		end

		-- No exit found: float edge case or the start point was on a boundary.
		-- Treat as fog rather than erroring — this is a per-column render query.
		if not bestLine or bestT > maxDistPx then
			return nil
		end

		local L = lines[bestLine]
		if not L.twoSided then
			return bestT, bestLine, bestS, cur
		end

		-- Portal: hop to whichever side is not the sector we came from. The
		-- normal-sign fallback covers float drift where `cur` matches neither
		-- (n points into the front sector, so moving along -n means entering back).
		local fs = sidedefs[L.front].sector
		local bs = sidedefs[L.back].sector
		if cur == fs then
			cur = bs
		elseif cur == bs then
			cur = fs
		else
			cur = if (rdx * L.nx + rdy * L.ny) < 0 then bs else fs
		end
		tMin = bestT
	end
	return nil
end

-- Casts one ray per column. px, py in world px; angle = view yaw in radians;
-- maxDist in TILE units (matches RaycastEngine:Cast). Slices with no solid hit
-- within range mirror the tile engine's fog fallback (distance = maxDist).
function SectorRaycaster:Cast(px, py, angle, maxDist)
	local map     = self._map
	local numCols = self._numCols
	local rayDirs = self._rayDirs
	local cosRel  = self._cosRel
	local slices  = table.create(numCols)
	local maxDistPx = maxDist * TILE_SIZE

	local cosA = math.cos(angle)
	local sinA = math.sin(angle)

	-- One point-in-sector lookup per frame; every column marches from here. In
	-- the void (noclip outside the map) there is nothing to march — full fog.
	local startSector = map:GetSectorAt(px, py)
	if not startSector then
		for col = 1, numCols do
			slices[col] = { distance = maxDist, side = 0, u = 0 }
		end
		return slices
	end

	local lines    = map.lines
	local sidedefs = map.sidedefs
	local sectors  = map.sectors

	for col = 1, numCols do
		local rd = rayDirs[col]
		local rdx = rd.dx * cosA - rd.dy * sinA
		local rdy = rd.dx * sinA + rd.dy * cosA

		local t, lineIdx, s, hitSector = marchRay(map, px, py, rdx, rdy, startSector, maxDistPx)
		if not t then
			slices[col] = { distance = maxDist, side = 0, u = 0 }
			continue
		end

		local L = lines[lineIdx]
		-- The sidedef facing the ray: the ray was inside `hitSector` when it hit,
		-- so that side's textures/offsets apply. One-sided lines only have front.
		local sd = sidedefs[L.front]
		if sd.sector ~= hitSector and L.back then
			sd = sidedefs[L.back]
		end

		local perp = math.clamp(t * cosRel[col] / TILE_SIZE, 0.001, maxDist)
		slices[col] = {
			distance = perp,
			-- Tile-engine side convention: faces whose normal is mostly vertical
			-- (horizontal walls) get SIDE_DARK, so axis-aligned sector maps shade
			-- identically to their tile twins. Diagonals pick the nearer class.
			side = if L.ny * L.ny > L.nx * L.nx then 1 else 0,
			u    = s * L.len / TILE_SIZE + (sd.offsetU or 0),
			texId = sd.midTex,
			wx   = (px + rdx * t) / TILE_SIZE,
			wy   = (py + rdy * t) / TILE_SIZE,
			light = sectors[hitSector].light,
			line = lineIdx,
		}
	end
	return slices
end

-- Casts one ray per column recording EVERY crossing (phase 2b): each two-sided
-- linedef the ray passes becomes a portal event, the closing one-sided linedef a
-- solid event (to = 0). FPRenderer:RenderSectorView walks these front-to-back
-- with a clip window to draw steps and per-sector flats. Fills and returns the
-- reusable event storage allocated by RebuildRays — nothing is allocated here.
-- The march core mirrors marchRay above; keep the two in sync.
function SectorRaycaster:CastColumns(px, py, angle, maxDist)
	local map = self._map
	local ev  = self._ev
	local numCols = self._numCols
	local maxEv   = ev.maxEv
	local counts, finals = ev.count, ev.final
	local evD, evLine, evU = ev.d, ev.line, ev.u
	local evFrom, evTo, evSd = ev.from, ev.to, ev.sd
	local evWx, evWy = ev.wx, ev.wy
	local maxDistPx = maxDist * TILE_SIZE

	local cosA = math.cos(angle)
	local sinA = math.sin(angle)

	local start = map:GetSectorAt(px, py)
	if not start then
		for col = 1, numCols do
			counts[col] = 0
			finals[col] = 0
		end
		return ev
	end

	local lines    = map.lines
	local sectors  = map.sectors
	local sidedefs = map.sidedefs
	local rayDirs  = self._rayDirs
	local cosRel   = self._cosRel

	for col = 1, numCols do
		local rd  = rayDirs[col]
		local rdx = rd.dx * cosA - rd.dy * sinA
		local rdy = rd.dx * sinA + rd.dy * cosA
		local base = (col - 1) * maxEv
		local n    = 0
		local cur  = start
		local tMin = 0
		local final = 0

		while true do
			-- Nearest forward boundary crossing of the current sector (see
			-- marchRay for the intersection math rationale).
			local bestT, bestS, bestLine = math.huge, 0, nil
			for _, li in ipairs(sectors[cur].lines) do
				local L = lines[li]
				local denom = rdx * L.dy - rdy * L.dx
				if denom > -1e-9 and denom < 1e-9 then
					continue
				end
				local qx = L.x1 - px
				local qy = L.y1 - py
				local invDenom = 1 / denom
				local t = (qx * L.dy - qy * L.dx) * invDenom
				if t <= tMin + T_EPS or t >= bestT then
					continue
				end
				local s = (qx * rdy - qy * rdx) * invDenom
				if s >= -S_EPS and s <= 1 + S_EPS then
					bestT, bestS, bestLine = t, s, li
				end
			end

			if not bestLine or bestT > maxDistPx then
				final = cur  -- open ending: flats run out to the fog limit
				break
			end

			local L = lines[bestLine]
			-- Facing sidedef (its textures apply) + the sector beyond.
			local sdIdx = L.front
			local nxt = 0
			if L.twoSided then
				local fs = sidedefs[L.front].sector
				local bs = sidedefs[L.back].sector
				if cur == fs then
					nxt = bs
				elseif cur == bs then
					nxt = fs
					sdIdx = L.back
				else
					-- Float-drift fallback: n points into the front sector, so a
					-- ray moving against it is leaving front for back.
					if (rdx * L.nx + rdy * L.ny) < 0 then
						nxt = bs
					else
						nxt = fs
						sdIdx = L.back
					end
				end
			end

			n += 1
			local i  = base + n
			local sd = sidedefs[sdIdx]
			evD[i]    = math.clamp(bestT * cosRel[col] / TILE_SIZE, 0.001, maxDist)
			evLine[i] = bestLine
			evU[i]    = bestS * L.len / TILE_SIZE + (sd.offsetU or 0)
			evFrom[i] = cur
			evTo[i]   = nxt
			evSd[i]   = sdIdx
			evWx[i]   = (px + rdx * bestT) / TILE_SIZE
			evWy[i]   = (py + rdy * bestT) / TILE_SIZE

			if nxt == 0 then
				break  -- solid wall closes the column (final stays 0)
			end
			if n >= maxEv then
				final = nxt  -- overflow: render the rest as the far sector's flats
				break
			end
			cur  = nxt
			tMin = bestT
		end

		counts[col] = n
		finals[col] = final
	end
	return ev
end

return SectorRaycaster
