--!native
-- SectorAcoustics: pure map-space acoustic queries for the spatial-audio
-- system — wall occlusion, portal-graph propagation, and room-size reverb
-- classification, all computed against a compiled SectorMap. No Roblox APIs
-- (headless-testable under the luau CLI like the rest of the sector
-- pipeline); every distance/coordinate is world px, matching SectorMover/
-- SectorPicking3D.
--
-- WHY NOT Roblox's native Acoustic Simulation: it senses geometry through
-- BasePart.AudioCanCollide on real Parts — but this framework's 3-D world
-- only exists while the FP view is active (worldFolder is destroyed on every
-- state exit and never built during 2-D play), so native simulation would be
-- deaf in the 2-D view and make the two views SOUND different. This module
-- computes the same effects (occlusion muffle, through-the-doorway
-- propagation, room reverb) from the sector map itself, so both views hear
-- the identical world. AudioManager is the consumer.
--
-- WHY NOT SectorPicking3D.Cast for the occlusion ray: Cast is nearest-hit
-- (occlusion needs "is there ANY blocking wall", not the closest thing),
-- tests entities/decals (noise here), and does 3-D triangle math where this
-- geometry is exactly solvable in 2-D — every wall is vertical, so a 2-D
-- segment-crossing test plus an interpolated-z check against the portal
-- opening is precise, and the map's blockmap (GetLinesNear) prefilters
-- candidates for free.
--
-- CACHING CONTRACT (the caller's job — this module holds no state):
--   BuildAdjacency(map)  valid until the map object is replaced (enterMap /
--                        commitDocumentEdit both produce a new map).
--   SectorDepths(...)    valid until the LISTENER's sector changes.
--   OcclusionRay(...)    stateless per call; stagger across frames as needed.
local SectorAcoustics = {}

-- Tunables. PORTAL_REF_H: opening height (px) at/above which a portal hop
-- costs the minimum (1.0); shorter openings cost up to 2.0 — a crawl-gap
-- passes less sound than a full doorway. One standard tile = 16 px, standard
-- ceilings = 16-24, so 32 means "a comfortably tall opening sounds open."
local PORTAL_REF_H     = 32
local DEFAULT_MAX_COST = 8
local UNREACHABLE_GAIN = 0.05  -- floor gain: walls leak a LITTLE, never zero
local GAIN_PER_COST    = 0.7   -- gain = GAIN_PER_COST ^ pathCost
local MUFFLE_BASE      = 0.35  -- muffle the moment the direct ray is blocked
local MUFFLE_PER_COST  = 0.18  -- plus this much per unit of portal-path cost
local RAY_EPS          = 1e-3  -- param-space endpoint clamp: a listener or
                               -- source standing 1px from a wall must not
                               -- self-block on that wall

-- Reverb class thresholds on proxy = bbox area x room height (px^3).
local REVERB_TINY = 400000     -- below: "tiny" (closet/corridor nook)
local REVERB_ROOM = 2500000    -- below: "room"
local REVERB_HALL = 12000000   -- below: "hall"; above: "cavern"

-- ============================================================
-- Portal adjacency
-- ============================================================
-- Per-sector list of acoustically-open neighbor edges, derived from
-- two-sided linedefs. Opening math matches SectorMover's blocks():
-- openBot = max(floorZs), openTop = min(ceilZs); openH <= 0 means the
-- "portal" is sealed (a floor meeting a ceiling — e.g. a Draw Room paired
-- sector edited into a solid step) and is omitted entirely. Multiple
-- linedefs joining the same sector pair (a doorway split into segments)
-- keep only the cheapest edge — cost, not count, is what matters.
--
-- Returns { [si] = { { to, openBot, openTop, cost }, ... } } for EVERY
-- sector index (empty list = acoustically sealed room).
function SectorAcoustics.BuildAdjacency(map)
	local best = {}  -- best[fromSi][toSi] = edge record (cheapest)
	for si in ipairs(map.sectors) do
		best[si] = {}
	end
	for _, L in ipairs(map.lines) do
		if L.twoSided then
			local fs = map.sidedefs[L.front].sector
			local bs = map.sidedefs[L.back].sector
			if fs ~= bs then
				local sf, sb = map.sectors[fs], map.sectors[bs]
				local openBot = math.max(sf.floorZ, sb.floorZ)
				local openTop = math.min(sf.ceilZ, sb.ceilZ)
				local openH = openTop - openBot
				if openH > 0 then
					local cost = 1 + math.clamp((PORTAL_REF_H - openH) / PORTAL_REF_H, 0, 1)
					local prev = best[fs][bs]
					if not prev or cost < prev.cost then
						local edge = { to = bs, openBot = openBot, openTop = openTop, cost = cost }
						best[fs][bs] = edge
						best[bs][fs] = { to = fs, openBot = openBot, openTop = openTop, cost = cost }
					end
				end
			end
		end
	end
	local adjacency = {}
	for si in ipairs(map.sectors) do
		local list = {}
		for _, edge in pairs(best[si]) do
			list[#list + 1] = edge
		end
		adjacency[si] = list
	end
	return adjacency
end

-- ============================================================
-- Portal-path costs from one sector (Dijkstra)
-- ============================================================
-- Cheapest accumulated portal cost from fromSector to every reachable
-- sector, pruned at maxCost. O(n^2) selection — sector counts in this
-- engine are tens, not thousands, so a heap would be noise. Returns
-- { [si] = { cost, hops } }; fromSector itself is { cost = 0, hops = 0 };
-- unreachable sectors are simply absent.
function SectorAcoustics.SectorDepths(adjacency, fromSector: number, maxCost: number?)
	maxCost = maxCost or DEFAULT_MAX_COST
	local depths = { [fromSector] = { cost = 0, hops = 0 } }
	local done = {}
	while true do
		local bestSi, bestCost = nil, nil
		for si, d in pairs(depths) do
			if not done[si] and (not bestCost or d.cost < bestCost) then
				bestSi, bestCost = si, d.cost
			end
		end
		if not bestSi then
			break
		end
		done[bestSi] = true
		local fromDepth = depths[bestSi]
		for _, edge in ipairs(adjacency[bestSi] or {}) do
			local nc = fromDepth.cost + edge.cost
			if nc <= maxCost then
				local cur = depths[edge.to]
				if not cur or nc < cur.cost then
					depths[edge.to] = { cost = nc, hops = fromDepth.hops + 1 }
				end
			end
		end
	end
	return depths
end

-- ============================================================
-- Straight-path blockage
-- ============================================================
-- Counts blocking crossings on the straight segment (x1,y1,z1)-(x2,y2,z2):
-- one-sided linedef crossings are solid hits; two-sided crossings check the
-- interpolated z against the portal opening — inside [openBot, openTop] is a
-- free pass through the doorway, outside is a hit on the step face below or
-- the lintel above (portalBlocks). Candidates come from the blockmap.
-- (0, 0) means the path is acoustically clear.
function SectorAcoustics.OcclusionRay(map, x1: number, y1: number, z1: number, x2: number, y2: number, z2: number): (number, number)
	local rdx, rdy = x2 - x1, y2 - y1
	local candidates = map:GetLinesNear(
		math.min(x1, x2), math.min(y1, y2),
		math.max(x1, x2), math.max(y1, y2))
	local solidHits, portalBlocks = 0, 0
	for _, li in ipairs(candidates) do
		local L = map.lines[li]
		local denom = rdx * L.dy - rdy * L.dx
		if math.abs(denom) > 1e-9 then
			local qpx, qpy = L.x1 - x1, L.y1 - y1
			local t = (qpx * L.dy - qpy * L.dx) / denom
			local u = (qpx * rdy - qpy * rdx) / denom
			if t > RAY_EPS and t < 1 - RAY_EPS and u >= 0 and u <= 1 then
				if not L.twoSided then
					solidHits += 1
				else
					local z = z1 + t * (z2 - z1)
					local sf = map.sectors[map.sidedefs[L.front].sector]
					local sb = map.sectors[map.sidedefs[L.back].sector]
					local openBot = math.max(sf.floorZ, sb.floorZ)
					local openTop = math.min(sf.ceilZ, sb.ceilZ)
					if z < openBot or z > openTop then
						portalBlocks += 1
					end
				end
			end
		end
	end
	return solidHits, portalBlocks
end

-- ============================================================
-- Room-size reverb classification
-- ============================================================
-- proxy = sector bbox area x room height (px^3) — a cheap stand-in for
-- acoustic volume. bbox overestimates concave rooms; fine for picking a
-- reverb preset. Returns class ("tiny"|"room"|"hall"|"cavern"), proxy.
function SectorAcoustics.RoomAcoustics(map, si: number): (string, number)
	local sec = map.sectors[si]
	local bb = sec.bbox
	local proxy = (bb.maxX - bb.minX) * (bb.maxY - bb.minY) * (sec.ceilZ - sec.floorZ)
	local class
	if proxy < REVERB_TINY then
		class = "tiny"
	elseif proxy < REVERB_ROOM then
		class = "room"
	elseif proxy < REVERB_HALL then
		class = "hall"
	else
		class = "cavern"
	end
	return class, proxy
end

-- ============================================================
-- Combined per-source answer
-- ============================================================
-- The one call AudioManager staggers per source. Returns gain, muffle (both
-- 0..1 plain numbers; muffle drives a low-pass, gain a volume multiplier):
--   direct ray clear                -> 1, 0 (regardless of sector — LOS wins)
--   ray blocked, portal path cost c -> max(floor, 0.7^c), 0.35 + 0.18*c
--   no portal path within budget    -> floor gain, full muffle
-- A same-sector source blocked by a pillar lands in the middle naturally:
-- its ray hits the pillar's one-sided walls but its path cost is 0, giving
-- full volume with a mild muffle — a cheap diffraction impression.
-- depths must be SectorDepths(...) from the LISTENER's current sector;
-- sourceSector may be nil (source dragged into the void) -> unreachable.
function SectorAcoustics.Evaluate(map, depths, lx: number, ly: number, lz: number, sx: number, sy: number, sz: number, sourceSector: number?): (number, number)
	local solidHits, portalBlocks = SectorAcoustics.OcclusionRay(map, lx, ly, lz, sx, sy, sz)
	if solidHits == 0 and portalBlocks == 0 then
		return 1, 0
	end
	local d = sourceSector and depths[sourceSector]
	if not d then
		return UNREACHABLE_GAIN, 1
	end
	local gain = math.max(UNREACHABLE_GAIN, GAIN_PER_COST ^ d.cost)
	local muffle = math.clamp(MUFFLE_BASE + MUFFLE_PER_COST * d.cost, 0, 1)
	return gain, muffle
end

return SectorAcoustics
