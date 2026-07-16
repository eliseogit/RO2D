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

return SectorRaycaster
