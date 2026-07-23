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

-- Casts a ray (origin ox,oy,oz; direction dx,dy,dz, need not be normalized —
-- normalized internally, so maxDist is always in world px/height like every
-- other distance in this pipeline) against every floor/ceiling triangle and
-- wall quad in `map`. `geo` is an optional pre-built SectorGeometry.Build(map)
-- result, for a caller that wants to cache it across frames instead of
-- re-triangulating the whole map on every cast (the map only changes after a
-- commit); defaults to building it fresh. Returns the nearest hit:
-- { kind = "floor"|"ceiling"|"wall", sectorIndex?, linedefIndex?, distance,
--   x, y, z (map-space hit point) } or nil.
function SectorPicking3D.Cast(map, ox, oy, oz, dx, dy, dz, maxDist, geo)
	local len = math.sqrt(dx * dx + dy * dy + dz * dz)
	if len < EPS then return nil end
	dx, dy, dz = dx / len, dy / len, dz / len

	geo = geo or SectorGeometry.Build(map)
	local best = nil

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
