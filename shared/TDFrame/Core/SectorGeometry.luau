-- SectorGeometry: compiles a SectorMap into renderable 3-D geometry DATA — the
-- pure-logic half of the native-3D pipeline (SectorWorldBuilder turns this data
-- into Roblox instances). Pure Luau over a SectorMap, so the triangulation is
-- exercised headless by tests/sector-smoke.sh with area invariants.
--
-- Sector polygons are triangulated by TRAPEZOIDAL SWEEP rather than ear
-- clipping: split the y-axis at every boundary-vertex y (bands), intersect the
-- sector's boundary edges with each band, sort the crossings left-to-right, and
-- pair them even-odd — each pair is a trapezoid (two horizontal sides), i.e.
-- two triangles. Chosen deliberately over ear clipping, which was tried first
-- and stalled on this data: hole bridging plus heavily collinear vertices
-- (axis-aligned pillar grids share coordinates) is exactly ear clipping's
-- degenerate case, while the sweep needs no hole bridging, no ordered loops
-- (the boundary edge SET suffices — holes just add crossings), and no
-- orientation bookkeeping. It emits more triangles (one pair per band) but this
-- runs once at map load.
--
-- Walls are quads straight from the linedefs: one-sided lines span
-- floor..ceiling; two-sided lines contribute a lower quad where the floors
-- differ and an upper quad where the ceilings differ (the portal opening
-- between them stays open).
--
-- Output (world px everywhere, matching the map):
--   sectors[si] = { tris = { {ax,ay, bx,by, cx,cy}, ... }, floorZ, ceilZ }
--   walls = { { x1, y1, x2, y2, z0, z1, tex, light, offsetU, offsetV,
--               linedefIndex, part, two?, light2?, offsetU2?, offsetV2? }, ... }
--     (linedefIndex is the wall's source index into map.lines — lets 3-D
--     picking (SectorPicking3D) identify which linedef a hit wall came from;
--     `part` is "mid" | "lower" | "upper", naming WHICH of a linedef's quads
--     this is, so surface painting can address one specific face of a linedef
--     that contributes two — a floor step and a ceiling step are separate
--     paintable surfaces and must not share an address;
--     two-sided step quads carry two = true, light2/offsetU2/offsetV2 for
--     the back face; offsetU/offsetV come straight from the sidedef, in
--     world px, consumed by SectorMeshBuilder's wall UV math)
local SectorGeometry = {}

local EPS = 1e-6

-- Trapezoidal-sweep decomposition of one sector's boundary edge set. Public:
-- the 3-D triangulation below AND the top-down rasterizer consume these.
-- Each trapezoid: { y0, y1, xT0, xT1, xB0, xB1 } — the top edge runs
-- xT0..xT1 at y0, the bottom edge xB0..xB1 at y1 (either may pinch to a point
-- next to a diagonal).
function SectorGeometry.Trapezoids(map, si: number)
	local lines = map.lines

	-- Boundary edges + the sorted unique y's that delimit the sweep bands.
	local edges = {}
	local ys, seenY = {}, {}
	for _, li in ipairs(map.sectors[si].lines) do
		local L = lines[li]
		edges[#edges + 1] = L
		for _, y in ipairs({ L.y1, L.y2 }) do
			if not seenY[y] then
				seenY[y] = true
				ys[#ys + 1] = y
			end
		end
	end
	table.sort(ys)

	local traps = {}
	for band = 1, #ys - 1 do
		local y0 = ys[band]
		local y1 = ys[band + 1]
		-- Every band boundary is a vertex y, so an edge either spans the whole
		-- band or misses its interior; horizontal edges span nothing.
		local sides = {}
		for _, L in ipairs(edges) do
			if L.minY <= y0 + EPS and L.maxY >= y1 - EPS and L.maxY - L.minY > EPS then
				local invDy = 1 / (L.y2 - L.y1)
				sides[#sides + 1] = {
					xT = L.x1 + (y0 - L.y1) * invDy * (L.x2 - L.x1),
					xB = L.x1 + (y1 - L.y1) * invDy * (L.x2 - L.x1),
				}
			end
		end
		-- No two boundary edges cross a band's interior (bands are split at
		-- every vertex), so sorting by the midpoint x gives the true left-to-
		-- right crossing order; even-odd pairs are the sector's interior.
		table.sort(sides, function(a, b)
			return a.xT + a.xB < b.xT + b.xB
		end)
		if #sides % 2 ~= 0 then
			error(string.format(
				"[SectorGeometry:%s] sector %d: odd boundary crossing count in band y=%s..%s "
					.. "(unclosed or self-intersecting geometry)",
				map.name, si, tostring(y0), tostring(y1)), 0)
		end
		for i = 1, #sides, 2 do
			local a = sides[i]
			local b = sides[i + 1]
			traps[#traps + 1] = {
				y0 = y0, y1 = y1,
				xT0 = a.xT, xT1 = b.xT,
				xB0 = a.xB, xB1 = b.xB,
			}
		end
	end
	return traps
end

-- Per-sector floor shading, shared by the 2-D raster and the 3-D mesh so both
-- views agree on how bright a given floor is. Lives here rather than in either
-- renderer because it is pure math over the map, and because a copy in each was
-- exactly how they came to disagree: the raster applied a height ramp while the
-- mesh applied the sector's authored `light` alone.
--
-- Returns a function(sectorIndex) -> shade multiplier. The ramp is computed
-- against the MAP's own floorZ range, so the lowest floor in the map gets
-- shadeLo and the highest shadeHi; it multiplies the sector's `light` rather
-- than replacing it. `cfg` is a LightingConfig table (its `sectorShading`
-- block); omitted or partial falls back to the same constants the raster used
-- before this existed, so a caller with no config is unchanged.
local DEFAULT_SHADE_LO, DEFAULT_SHADE_HI = 0.75, 1.0

-- `forMesh` selects the 3-D renderer's own switches instead of the raster's.
-- They are separate for a measured reason, not fussiness: the 3-D builder emits
-- ONE MeshPart per distinct (texture, shade) pair against a hard ~8 live-
-- EditableMesh budget, so every extra shade value costs a mesh group. Measured
-- on SectorGauntlet — 10 sectors, 7 distinct ramped shades — enabling the ramp
-- there takes it from 4 groups to 16 unquantized, or 6 at 2 buckets, before any
-- painted tiles are added. The raster has no such cost: it is a pixel blit and
-- a shade is just a cached palette.
function SectorGeometry.FloorShade(map, cfg, forMesh: boolean?)
	local sh = cfg and cfg.sectorShading
	local lo = (sh and sh.shadeLo) or DEFAULT_SHADE_LO
	local hi = (sh and sh.shadeHi) or DEFAULT_SHADE_HI
	local ramp, steps
	if forMesh then
		-- Opt-IN for the mesh (see the budget note above); off unless asked.
		ramp = (sh ~= nil) and (sh.meshHeightRamp == true)
		steps = (sh and sh.meshShadeSteps) or 0
	else
		ramp = (sh == nil) or (sh.heightRamp ~= false)
		steps = 0
	end

	local minF, maxF = math.huge, -math.huge
	for _, s in ipairs(map.sectors) do
		if s.floorZ < minF then minF = s.floorZ end
		if s.floorZ > maxF then maxF = s.floorZ end
	end
	local invRange = if maxF > minF then 1 / (maxF - minF) else 0

	return function(si: number): number
		local sec = map.sectors[si]
		local light = sec.light or 1
		if not ramp then return light end
		local shade = (lo + (sec.floorZ - minF) * invRange * (hi - lo)) * light
		-- Quantizing collapses near-identical shades onto shared mesh groups,
		-- trading a stepped ramp for part count. Only meaningful for the mesh.
		if steps and steps > 0 then
			shade = math.floor(shade * steps + 0.5) / steps
		end
		return shade
	end
end

-- Intersection of an axis-aligned CELL rect with one sector's interior, as
-- triangles — the geometry half of surface painting's first-person path.
--
-- Rides the existing trapezoidal sweep rather than introducing a polygon
-- clipper: Trapezoids() already decomposes a sector (holes, concavity and all)
-- into y-monotone pieces with a straight left and right edge, so clipping
-- against a rect is a band intersection plus an x clamp. Holes and concave
-- notches need no special case here at all — they are already absent from the
-- trapezoid set.
--
-- WHY THIS MATTERS FOR ATLASES: every emitted triangle lies inside exactly one
-- cell, so its UVs can be generated directly into that tile's atlas rectangle
-- and never leave it. The existing flat UVs are unbounded planar coordinates
-- (t[1]/TILE_PX) that rely on the sampler WRAPPING a whole texture — an atlas
-- cannot survive that, because a u of 32 wraps onto some unrelated tile.
-- Subdivision removes the need to wrap rather than clamping after the fact.
--
-- The y-band split is the subtle part. Clamping a slanted edge's endpoints to
-- the cell's x range is only valid while that edge stays on one side of the
-- range for the whole band; if it crosses x0 or x1 partway, the true clipped
-- shape is a pentagon and interpolating the clamped endpoints would cut the
-- corner. So the band is first split at every y where either edge crosses
-- either vertical cell bound, leaving sub-bands in which the clamp is exact.
function SectorGeometry.ClipCellToSector(map, si: number, cx0: number, cy0: number, cx1: number, cy1: number)
	local tris = {}
	local function emit(ax, ay, bx, by, cx, cy)
		-- Same sliver threshold triangulate() uses — degenerate band corners
		-- carry no visible area and only cost vertices.
		if math.abs((bx - ax) * (cy - ay) - (by - ay) * (cx - ax)) > 1 then
			tris[#tris + 1] = { ax, ay, bx, by, cx, cy }
		end
	end

	for _, tz in ipairs(SectorGeometry.Trapezoids(map, si)) do
		local ya = math.max(tz.y0, cy0)
		local yb = math.min(tz.y1, cy1)
		if yb - ya > EPS then
			local spanY = tz.y1 - tz.y0
			if spanY > EPS then
				local invDy = 1 / spanY
				local function leftAt(y)
					return tz.xT0 + (y - tz.y0) * invDy * (tz.xB0 - tz.xT0)
				end
				local function rightAt(y)
					return tz.xT1 + (y - tz.y0) * invDy * (tz.xB1 - tz.xT1)
				end

				-- Candidate splits: where either edge crosses either cell bound.
				local ys = { ya, yb }
				for _, e in ipairs({ { tz.xT0, tz.xB0 }, { tz.xT1, tz.xB1 } }) do
					local dx = e[2] - e[1]
					if math.abs(dx) > EPS then
						for _, bound in ipairs({ cx0, cx1 }) do
							local y = tz.y0 + (bound - e[1]) / dx * spanY
							if y > ya + EPS and y < yb - EPS then
								ys[#ys + 1] = y
							end
						end
					end
				end
				table.sort(ys)

				for i = 1, #ys - 1 do
					local p, q = ys[i], ys[i + 1]
					if q - p > EPS then
						local lp = math.clamp(leftAt(p), cx0, cx1)
						local rp = math.clamp(rightAt(p), cx0, cx1)
						local lq = math.clamp(leftAt(q), cx0, cx1)
						local rq = math.clamp(rightAt(q), cx0, cx1)
						-- Two triangles per sub-band trapezoid, wound the same
						-- way triangulate() winds its own.
						emit(lp, p, rp, p, rq, q)
						emit(lp, p, rq, q, lq, q)
					end
				end
			end
		end
	end
	return tris
end

-- Intersection of a wall cell's rect with the wall quad it sits on, in the
-- wall's own (u = arc length along the edge, v = world height) frame. Returns
-- the clipped u0, u1, z0, z1 — or nil when the cell falls entirely off the quad.
--
-- Far simpler than the floor case on purpose, and worth saying why rather than
-- leaving it to look like an oversight: a wall quad is a RECTANGLE in (u, v).
-- Floors need the trapezoidal sweep because a sector is an arbitrary polygon
-- with holes and concave notches; a wall has no such freedom — it is bounded by
-- two heights and two arc lengths — so the exact intersection is rect-vs-rect
-- and nothing is lost by saying so.
--
-- Same guarantee the floor clipper provides, and for the same reason: every
-- surviving cell lies inside one atlas tile's rectangle, so its UVs never have
-- to wrap.
function SectorGeometry.ClipCellToWallQuad(quadU0: number, quadU1: number, quadZ0: number, quadZ1: number,
	cellU0: number, cellU1: number, cellZ0: number, cellZ1: number)
	local u0 = math.max(quadU0, cellU0)
	local u1 = math.min(quadU1, cellU1)
	if u1 - u0 <= EPS then return nil end
	local z0 = math.max(quadZ0, cellZ0)
	local z1 = math.min(quadZ1, cellZ1)
	if z1 - z0 <= EPS then return nil end
	return u0, u1, z0, z1
end

-- Triangulation of one sector: two triangles per sweep trapezoid.
local function triangulate(map, si: number)
	local tris = {}
	local function emit(ax, ay, bx, by, cx, cy)
		-- Skip slivers below half a square px — degenerate band corners.
		if math.abs((bx - ax) * (cy - ay) - (by - ay) * (cx - ax)) > 1 then
			tris[#tris + 1] = { ax, ay, bx, by, cx, cy }
		end
	end
	for _, tz in ipairs(SectorGeometry.Trapezoids(map, si)) do
		emit(tz.xT0, tz.y0, tz.xT1, tz.y0, tz.xB1, tz.y1)
		emit(tz.xT0, tz.y0, tz.xB1, tz.y1, tz.xB0, tz.y1)
	end
	return tris
end

function SectorGeometry.Build(map)
	local out = { sectors = {}, walls = {} }

	for si, sec in ipairs(map.sectors) do
		out.sectors[si] = {
			tris   = triangulate(map, si),
			floorZ = sec.floorZ,
			ceilZ  = sec.ceilZ,
		}
	end

	local sidedefs = map.sidedefs
	local sectors = map.sectors
	for li, L in ipairs(map.lines) do
		local fSd = sidedefs[L.front]
		local fSec = sectors[fSd.sector]
		if not L.twoSided then
			out.walls[#out.walls + 1] = {
				x1 = L.x1, y1 = L.y1, x2 = L.x2, y2 = L.y2,
				z0 = fSec.floorZ, z1 = fSec.ceilZ,
				tex = fSd.midTex,
				light = fSec.light or 1,
				offsetU = fSd.offsetU, offsetV = fSd.offsetV,
				linedefIndex = li, part = "mid",
			}
		else
			local bSd = sidedefs[L.back]
			local bSec = sectors[bSd.sector]
			-- `two = true`: the quad is visible from both sectors, so mesh
			-- builders must emit both faces (one-sided walls face only their
			-- front sector and get a single face). Each face carries its own
			-- sector's light level: `light` for the front face, `light2` for
			-- the mirrored back face.
			if fSec.floorZ ~= bSec.floorZ then
				out.walls[#out.walls + 1] = {
					x1 = L.x1, y1 = L.y1, x2 = L.x2, y2 = L.y2,
					z0 = math.min(fSec.floorZ, bSec.floorZ),
					z1 = math.max(fSec.floorZ, bSec.floorZ),
					tex = fSd.lowerTex or bSd.lowerTex,
					two = true,
					light  = fSec.light or 1,
					light2 = bSec.light or 1,
					offsetU = fSd.offsetU, offsetV = fSd.offsetV,
					offsetU2 = bSd.offsetU, offsetV2 = bSd.offsetV,
					linedefIndex = li, part = "lower",
				}
			end
			if fSec.ceilZ ~= bSec.ceilZ then
				out.walls[#out.walls + 1] = {
					x1 = L.x1, y1 = L.y1, x2 = L.x2, y2 = L.y2,
					z0 = math.min(fSec.ceilZ, bSec.ceilZ),
					z1 = math.max(fSec.ceilZ, bSec.ceilZ),
					tex = fSd.upperTex or bSd.upperTex,
					two = true,
					light  = fSec.light or 1,
					light2 = bSec.light or 1,
					offsetU = fSd.offsetU, offsetV = fSd.offsetV,
					offsetU2 = bSd.offsetU, offsetV2 = bSd.offsetV,
					linedefIndex = li, part = "upper",
				}
			end
		end
	end

	return out
end

-- Resolves one compiled decal (map.data.decals[i], already sector-index/
-- world-space resolved by SectorDocument:Compile — see resolveDecalList
-- there) to world-space quad corners + a face normal. Matches the wall-quad
-- convention: 4 corners {mapX, mapY, worldHeightZ} in winding order, and a
-- (0,0)-(1,1) UV mapping is implied by that corner order (decals stamp their
-- whole texture once across the quad — no tiling, unlike wall/floor
-- textures). Returns nil for a degenerate anchor (e.g. a zero-length wall
-- edge), matching the wall-quad loop's own skip-on-degenerate convention.
--
-- Both branches build their 4 local corners from the SAME order,
-- { {hw,hh}, {-hw,hh}, {-hw,-hh}, {hw,-hh} } (relative to the quad's own
-- center, before rotation) — matched to addDecalQuad's fixed UV assignment
-- (corner1->uv(0,0), corner2->uv(1,0), corner3->uv(1,1), corner4->uv(0,1))
-- so that: local +hh (this decal's own "up," before any rotation) pairs
-- with UV v=0 (Roblox's EditableMesh samples v=0 from the TOP of the source
-- image), and local +hw pairs with UV u=0 (the image's left edge). Both
-- reasoned, not Studio-verified (no authoritative doc found for either
-- axis) — same category of Roblox-empirical unknown as SectorMeshBuilder's
-- own flipWinding. The v-orientation half was confirmed correct by the user
-- in Studio; the u-orientation half (originally left unswapped) was
-- reported mirrored and is what this swap fixes. If a decal ever looks
-- wrong again, this shared corner order is the one place to flip either
-- axis back.
local DECAL_LOCAL_CORNERS = { { 1, 1 }, { -1, 1 }, { -1, -1 }, { 1, -1 } }

--   surface = "floor" | "ceiling": { sectorIndex, x, y, width, height, rotation, light }
--   surface = "wall":              { x1, y1, x2, y2, z0, z1, u, v, width, height, rotation, light }
function SectorGeometry.DecalQuad(map, decal)
	if decal.surface == "wall" then
		local dx, dy = decal.x2 - decal.x1, decal.y2 - decal.y1
		local len = math.sqrt(dx * dx + dy * dy)
		if len < EPS then return nil end
		local ux, uy = dx / len, dy / len
		local hw, hh = decal.width / 2, decal.height / 2
		-- Center of the quad in the wall's own local (u = along the edge,
		-- v = world height) plane — decal.u/decal.v remain the quad's
		-- bottom-left corner (unchanged field meaning, matches every
		-- existing caller), the center is only ever derived here.
		local cu = (decal.u or 0) + hw
		local cv = decal.z0 + (decal.v or 0) + hh
		local rot = math.rad(decal.rotation or 0)
		local cos, sin = math.cos(rot), math.sin(rot)
		local corners = table.create(4)
		for i, lc in ipairs(DECAL_LOCAL_CORNERS) do
			local lu, lv = lc[1] * hw, lc[2] * hh
			local ru = lu * cos - lv * sin
			local rv = lu * sin + lv * cos
			local u = cu + ru
			corners[i] = { decal.x1 + ux * u, decal.y1 + uy * u, cv + rv }
		end
		return {
			corners = corners,
			normal = { dy / len, 0, -dx / len },
		}
	end

	local sec = map.sectors[decal.sectorIndex]
	if not sec then return nil end
	local z = if decal.surface == "floor" then sec.floorZ else sec.ceilZ
	local rot = math.rad(decal.rotation or 0)
	local cos, sin = math.cos(rot), math.sin(rot)
	local hw, hh = decal.width / 2, decal.height / 2
	local corners = table.create(4)
	for i, lc in ipairs(DECAL_LOCAL_CORNERS) do
		local lu, lv = lc[1] * hw, lc[2] * hh
		corners[i] = {
			decal.x + lu * cos - lv * sin,
			decal.y + lu * sin + lv * cos,
			z,
		}
	end
	return {
		corners = corners,
		normal = if decal.surface == "floor" then { 0, 1, 0 } else { 0, -1, 0 },
	}
end

return SectorGeometry
