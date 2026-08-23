-- SectorPicking3D: pure ray-vs-geometry picking for the 3-D level editor.
-- Operates entirely in MAP-space units (world px xy, height z) against
-- SectorGeometry.Build(map)'s output — never touches Roblox instances and
-- never flips CanQuery on compiled MeshParts (a protected invariant;
-- SectorMover owns collision, not Roblox physics, and the codebase
-- deliberately keeps CanQuery=false on the compiled world). Pure math,
-- headless-testable: the same Möller-Trumbore ray-triangle test used by
-- countless raycasters, run two-sided (editor picking should hit backfaces
-- too, unlike rendering, since the free-fly camera can end up behind a wall
-- momentarily).
local SectorGeometry = require(script.Parent.SectorGeometry)

local SectorPicking3D = {}

local EPS = 1e-9
local ENTITY_PICK_RADIUS = 6  -- world px sphere radius around an object/emitter/interactable/exit
local ENTITY_Z_OFFSET = 8     -- world px above the containing sector's floor — a fixed stand-in
                               -- for billboard height, keeping this module dependency-free of
                               -- SpriteManager/billboard config (pure/headless-testable character)

-- Ray-triangle intersection; returns the ray parameter t (a distance, since
-- the caller normalizes direction first) or nil.
local function rayTriangle(ox, oy, oz, dx, dy, dz, ax, ay, az, bx, by, bz, cx, cy, cz)
	local e1x, e1y, e1z = bx - ax, by - ay, bz - az
	local e2x, e2y, e2z = cx - ax, cy - ay, cz - az
	local pvx = dy * e2z - dz * e2y
	local pvy = dz * e2x - dx * e2z
	local pvz = dx * e2y - dy * e2x
	local det = e1x * pvx + e1y * pvy + e1z * pvz
	if det > -EPS and det < EPS then return nil end
	local invDet = 1 / det
	local tvx, tvy, tvz = ox - ax, oy - ay, oz - az
	local u = (tvx * pvx + tvy * pvy + tvz * pvz) * invDet
	if u < 0 or u > 1 then return nil end
	local qvx = tvy * e1z - tvz * e1y
	local qvy = tvz * e1x - tvx * e1z
	local qvz = tvx * e1y - tvy * e1x
	local v = (dx * qvx + dy * qvy + dz * qvz) * invDet
	if v < 0 or u + v > 1 then return nil end
	local t = (e2x * qvx + e2y * qvy + e2z * qvz) * invDet
	if t < EPS then return nil end
	return t
end

-- Ray-sphere intersection; returns the nearest ray parameter t >= 0 that
-- lands ON or inside the sphere, or nil. Standard closest-approach form:
-- project the sphere center onto the ray, check the perpendicular distance
-- against the radius, then step back by the half-chord length. The near
-- root (tca - thc) can still be negative even when tca >= 0 — that happens
-- whenever the ray ORIGIN is already inside the sphere (thc > tca), which
-- puts the "hit" behind the camera; EPS-guard it the same way rayTriangle
-- guards its own t, rather than ever reporting a negative-distance hit.
local function rayAgainstSphere(ox, oy, oz, dx, dy, dz, ex, ey, ez, radius)
	local lx, ly, lz = ex - ox, ey - oy, ez - oz
	local tca = lx * dx + ly * dy + lz * dz
	if tca < 0 then return nil end
	local d2 = lx * lx + ly * ly + lz * lz - tca * tca
	local r2 = radius * radius
	if d2 > r2 then return nil end
	local thc = math.sqrt(r2 - d2)
	local t = tca - thc
	if t < EPS then return nil end
	return t
end

-- Casts a ray (origin ox,oy,oz; direction dx,dy,dz, need not be normalized —
-- normalized internally, so maxDist is always in world px/height like every
-- other distance in this pipeline) against every floor/ceiling triangle, wall
-- quad, flat entity (object/emitter/interactable/exit), and decal (floor/
-- ceiling/wall) in `map`. `geo` is an optional pre-built
-- SectorGeometry.Build(map) result, for a caller that wants to cache it
-- across frames instead of re-triangulating the whole map on every cast (the
-- map only changes after a commit); defaults to building it fresh. Returns
-- the nearest hit:
-- { kind = "floor"|"ceiling"|"wall", sectorIndex?, linedefIndex?, distance, x, y, z }
-- | { kind = "object"|"emitter"|"interactable"|"exit"|"decal", docId, distance, x, y, z }
-- or nil. docId is the live SectorDocument entity id (see resolveFlatList/
-- resolveDecalList in SectorDocument.luau) — editor code can select it
-- directly with no further correlation step.
function SectorPicking3D.Cast(map, ox, oy, oz, dx, dy, dz, maxDist, geo)
	local len = math.sqrt(dx * dx + dy * dy + dz * dz)
	if len < EPS then return nil end
	dx, dy, dz = dx / len, dy / len, dz / len

	geo = geo or SectorGeometry.Build(map)
	local best = nil

	-- Flat entities and decals are tested FIRST, before bare floor/ceiling/
	-- wall geometry, so an exact tie resolves in their favor — a floor/
	-- ceiling decal sits at EXACTLY the same z as the surface it's stamped
	-- on (no epsilon nudge; that only exists in SectorMeshBuilder for
	-- render-time z-fighting, not in DecalQuad's returned world corners), so
	-- a straight-down ray through a decal's footprint hits the decal quad
	-- and the bare floor triangle at the identical distance. Mirrors the
	-- 2-D overlay's own "entities before geometry" precision hierarchy
	-- (SectorEditOverlay.onInputBegan). A genuinely CLOSER wall/floor still
	-- wins on distance alone — this only changes who wins an exact tie.

	-- Sprite-like flat entities (objects/emitters/interactables/exits): a
	-- ray-sphere test around each entity's world position. map.data.<kind>[i]
	-- already carries `_docId` (SectorDocument:Compile()'s resolveFlatList
	-- renames the internal `id` to `_docId` specifically so picking can
	-- re-associate a compiled entry with its document entity) — no new
	-- correlation mechanism needed here.
	for _, kind in ipairs({ "objects", "emitters", "interactables", "exits", "sounds", "camcues" }) do
		local list = map.data[kind]
		if list then
			for _, e in ipairs(list) do
				local floorZ = map:GetHeightsAt(e.x, e.y)
				if floorZ then
					local ez = floorZ + ENTITY_Z_OFFSET
					local t = rayAgainstSphere(ox, oy, oz, dx, dy, dz, e.x, e.y, ez, ENTITY_PICK_RADIUS)
					if t and t <= maxDist and (not best or t < best.distance) then
						best = {
							kind = string.sub(kind, 1, -2), -- "objects" -> "object", etc.
							docId = e._docId, distance = t,
							x = ox + dx * t, y = oy + dy * t, z = oz + dz * t,
						}
					end
				end
			end
		end
	end

	-- Decals (both floor/ceiling AND wall — 2-D click-picking now covers both
	-- too, see SectorEditPicking2D.NearestDecal/DecalPosition).
	-- SectorGeometry.DecalQuad already resolves EITHER decal type to world-
	-- space quad corners, exactly the geometry SectorMeshBuilder uses to
	-- render them — reused here as-is, split into 2 triangles with the same
	-- corner layout convention as the wall-quad test below.
	if map.data.decals then
		for _, d in ipairs(map.data.decals) do
			local quad = SectorGeometry.DecalQuad(map, d)
			if quad then
				local c = quad.corners
				local t1d = rayTriangle(ox, oy, oz, dx, dy, dz,
					c[1][1], c[1][2], c[1][3], c[2][1], c[2][2], c[2][3], c[3][1], c[3][2], c[3][3])
				local t2d = rayTriangle(ox, oy, oz, dx, dy, dz,
					c[1][1], c[1][2], c[1][3], c[3][1], c[3][2], c[3][3], c[4][1], c[4][2], c[4][3])
				local t = t1d
				if t2d and (not t or t2d < t) then
					t = t2d
				end
				if t and t <= maxDist and (not best or t < best.distance) then
					best = {
						kind = "decal", docId = d._docId, distance = t,
						x = ox + dx * t, y = oy + dy * t, z = oz + dz * t,
					}
				end
			end
		end
	end

	for si, sec in pairs(geo.sectors) do
		for _, tri in ipairs(sec.tris) do
			local ax, ay, bx, by, cx, cy = tri[1], tri[2], tri[3], tri[4], tri[5], tri[6]
			for _, kindZ in ipairs({ { "floor", sec.floorZ }, { "ceiling", sec.ceilZ } }) do
				local kind, z = kindZ[1], kindZ[2]
				local t = rayTriangle(ox, oy, oz, dx, dy, dz, ax, ay, z, bx, by, z, cx, cy, z)
				if t and t <= maxDist and (not best or t < best.distance) then
					best = {
						kind = kind, sectorIndex = si, distance = t,
						x = ox + dx * t, y = oy + dy * t, z = oz + dz * t,
					}
				end
			end
		end
	end

	for _, w in ipairs(geo.walls) do
		if w.z1 > w.z0 then
			-- Same corner/triangle layout as SectorMeshBuilder.addWallQuad:
			-- a=(x1,z0) b=(x2,z0) c=(x2,z1) d=(x1,z1); tris (a,b,c),(a,c,d).
			local ax, ay, az = w.x1, w.y1, w.z0
			local bx, by, bz = w.x2, w.y2, w.z0
			local cx, cy, cz = w.x2, w.y2, w.z1
			local ddx, ddy, ddz = w.x1, w.y1, w.z1
			local t1 = rayTriangle(ox, oy, oz, dx, dy, dz, ax, ay, az, bx, by, bz, cx, cy, cz)
			local t2 = rayTriangle(ox, oy, oz, dx, dy, dz, ax, ay, az, cx, cy, cz, ddx, ddy, ddz)
			local t = t1
			if t2 and (not t or t2 < t) then
				t = t2
			end
			if t and t <= maxDist and (not best or t < best.distance) then
				best = {
					kind = "wall", linedefIndex = w.linedefIndex, distance = t,
					x = ox + dx * t, y = oy + dy * t, z = oz + dz * t,
				}
			end
		end
	end

	return best
end

return SectorPicking3D
