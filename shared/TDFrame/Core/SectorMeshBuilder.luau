-- SectorMeshBuilder: the real native-3D compiler — sector maps to EditableMesh
-- geometry. Replaces the SectorWorldBuilder wedge blockout (kept as the runtime
-- FALLBACK: GameManager pcalls this and drops to wedges if any EditableMesh API
-- disagrees with what the docs promised).
--
-- Split in two so the geometry math stays headless-testable:
--   BuildPlan(map)  pure — vertices/triangles/UVs/normals, grouped per TEXTURE
--                   (a MeshPart renders exactly one texture, so one group = one
--                   mesh = one MeshPart; untextured surfaces pool in a plain
--                   gray group)
--   Build(map)      Roblox — applies the plan through AssetService editable-
--                   mesh APIs and returns a Folder of MeshParts
--
-- Face sidedness comes from the sector model: floors face up, ceilings down,
-- one-sided walls face their front sector only, and two-sided step quads
-- (geo.walls[].two) emit both faces. Triangles are wound counter-clockwise as
-- seen from the normal side (cross(b-a, c-a) points along the normal); if
-- Studio shows inside-out geometry, flipWinding below is the one switch.
--
-- UVs tile once per 16 px tile, matching both the software renderer and the
-- wedge blockout's StudsPerTile: flats use planar map coordinates (seamless
-- across triangles — the thing wedges could not do), walls use distance along
-- the wall for U and world height for V (world-pegged, no swimming).
--
-- Editable-mesh budget: one editable per texture group, converted to a MeshPart
-- and destroyed immediately (the client budget counts LIVE editables; a whole
-- map is a few hundred triangles against the 60k-vertex/20k-triangle caps).
local SectorGeometry     = require(script.Parent.SectorGeometry)
local SectorWorldBuilder = require(script.Parent.SectorWorldBuilder)
local Tileset            = require(script.Parent.Tileset)

local SectorMeshBuilder = {}

local SCALE    = SectorWorldBuilder.SCALE     -- studs per world px
local Y_OFFSET = SectorWorldBuilder.Y_OFFSET  -- studs; keeps maps off the Baseplate
local TILE_PX  = 16                           -- texture repeat period in map px

-- false is CORRECT and Studio-verified (2026-07-17): Roblox front faces are
-- counter-clockwise seen from the normal side, exactly the cross-product
-- convention documented above. (It was briefly flipped to true while the
-- editable-lifetime bug made the world invisible — a red herring; with the
-- lifetime fixed, true rendered everything inside-out and false fixed it.)
local flipWinding = false
SectorMeshBuilder.FLIP_WINDING = flipWinding  -- exported so tests assert the same convention

-- Which quarter turn from a wall face's inward normal counts as "the viewer's
-- right" — +1 means the map-space axis (n.y, -n.x), -1 its opposite. It decides
-- which way round painted WALL tiles read; see addWallTileQuad's flipU note.
--
-- +1 is derived, not measured: with map x east / y south mapped to world X / Z
-- and Y up, a viewer facing -n has (n.y, -n.x) on their right. The derivation
-- rests on the same handedness question flipWinding and DecalQuad's corner order
-- both had to settle empirically in Studio, so it is isolated here as ONE
-- constant. If every wall tile renders mirrored, negate this; if only SOME do,
-- the bug is elsewhere, because this makes the handedness uniform by
-- construction.
local WALL_U_SIGN = 1
SectorMeshBuilder.WALL_U_SIGN = WALL_U_SIGN  -- exported so tests assert the same convention

-- Roblox caps LIVE EditableMesh instances per client (8 at the time this was
-- written — see addDecalQuad's header), and a map holds one per group for the
-- world's lifetime. Warned at 8 rather than 7 because the cap is a documented
-- platform number this codebase has never actually asserted in Studio; the
-- warning is the prompt to check, not a hard promise about the limit.
local EDITABLE_BUDGET = 8
-- Well under the 20k-triangle mesh cap, so there is room to react. Measured
-- reference: the shipped maps build 40-408 triangles unpainted.
local TRI_WARN = 15000
SectorMeshBuilder.EDITABLE_BUDGET = EDITABLE_BUDGET  -- exported for tests

-- ============================================================
-- BuildPlan: pure geometry assembly
-- ============================================================
-- plan.groups = array of {
--   tex   = asset id or nil (nil = flat gray),
--   verts = { {x, y, z} in world STUDS, deduped },
--   tris  = { {i1, i2, i3} 1-based into verts },
--   uvs   = { {u1, v1, u2, v2, u3, v3} per tri corner },
--   norms = { {nx, ny, nz} unit face normal per tri },
-- }

local function newGroup(tex, light)
	return { tex = tex, light = light, verts = {}, tris = {}, uvs = {}, norms = {}, _vkey = {} }
end

-- One group per (texture, sector light level): a MeshPart has one texture AND
-- one Color, so the sector light rides on the part tint — no vertex-color API
-- risk, and light levels are few so the part count stays small.
local function groupFor(plan, tex, light)
	light = light or 1
	local key = (tex or "") .. ":" .. math.floor(light * 255 + 0.5)
	local g = plan._byTex[key]
	if not g then
		g = newGroup(tex, light)
		plan._byTex[key] = g
		plan.groups[#plan.groups + 1] = g
	end
	return g
end

-- Deduped vertex insert; (x, y, z) already in world studs.
local function vertId(g, x, y, z)
	local key = math.floor(x * 100 + 0.5) .. ","
		.. math.floor(y * 100 + 0.5) .. ","
		.. math.floor(z * 100 + 0.5)
	local id = g._vkey[key]
	if not id then
		g.verts[#g.verts + 1] = { x, y, z }
		id = #g.verts
		g._vkey[key] = id
	end
	return id
end

-- Adds one triangle, reordering so cross(b - a, c - a) points along `normal`
-- (counter-clockwise seen from the normal side). UV corners follow their
-- vertices through the swap.
local function addTri(g, i1, i2, i3, u1, v1, u2, v2, u3, v3, nx, ny, nz)
	local a = g.verts[i1]
	local b = g.verts[i2]
	local c = g.verts[i3]
	local abx, aby, abz = b[1] - a[1], b[2] - a[2], b[3] - a[3]
	local acx, acy, acz = c[1] - a[1], c[2] - a[2], c[3] - a[3]
	local cx = aby * acz - abz * acy
	local cy = abz * acx - abx * acz
	local cz = abx * acy - aby * acx
	local dot = cx * nx + cy * ny + cz * nz
	if math.abs(dot) < 1e-9 then
		return  -- degenerate sliver
	end
	if (dot < 0) ~= flipWinding then
		i2, i3 = i3, i2
		u2, v2, u3, v3 = u3, v3, u2, v2
	end
	g.tris[#g.tris + 1] = { i1, i2, i3 }
	g.uvs[#g.uvs + 1] = { u1, v1, u2, v2, u3, v3 }
	g.norms[#g.norms + 1] = { nx, ny, nz }
end

-- Wall quad (map px + heights) as two triangles facing `nx, nz` (map-plane
-- normal mapped to world X/Z). U runs along the wall, V with world height.
-- ou/ov (world px, default 0) uniformly shift the whole quad's UVs — the
-- sidedef's offsetU/offsetV, wired through so editor texture-offset edits are
-- actually visible in the 3D view.
local function addWallQuad(g, x1, y1, x2, y2, z0, z1, nx, nz, ou, ov)
	local a = vertId(g, x1 * SCALE, Y_OFFSET + z0 * SCALE, y1 * SCALE)
	local b = vertId(g, x2 * SCALE, Y_OFFSET + z0 * SCALE, y2 * SCALE)
	local c = vertId(g, x2 * SCALE, Y_OFFSET + z1 * SCALE, y2 * SCALE)
	local d = vertId(g, x1 * SCALE, Y_OFFSET + z1 * SCALE, y1 * SCALE)
	local dx, dy = x2 - x1, y2 - y1
	local len = math.sqrt(dx * dx + dy * dy) / TILE_PX  -- U extent in tile repeats
	local u0 = (ou or 0) / TILE_PX
	local u1 = u0 + len
	local v0 = z0 / TILE_PX + (ov or 0) / TILE_PX
	local v1t = z1 / TILE_PX + (ov or 0) / TILE_PX
	addTri(g, a, b, c, u0, v0, u1, v0, u1, v1t, nx, 0, nz)
	addTri(g, a, c, d, u0, v0, u1, v1t, u0, v1t, nx, 0, nz)
end

-- Decal quad: 4 world-space corners (SectorGeometry.DecalQuad's output) land
-- in the SAME per-(texture,light) group as co-textured wall/floor/ceiling
-- geometry — decals do NOT get their own live EditableMesh. Roblox currently
-- caps live EditableMesh instances at 8 per client, and a map's own geometry
-- already spends one per texture+light combination; "one mesh per decal"
-- would exhaust that budget after only a few decals. Riding on the existing
-- per-texture group costs nothing extra when a decal shares a texture already
-- used on a sector/wall, and only one additional group for a texture that
-- isn't otherwise used. Nudged a small distance along the surface normal
-- (DECAL_EPS studs) to avoid z-fighting with the surface it sits on — the
-- same non-coincidence principle already used for two-sided step quads. UVs
-- are a plain 0..1 stamp across the quad (decals don't tile).
local DECAL_EPS = 0.05  -- studs, along the surface normal

-- Painted cells sit just off the surface they cover, for the same z-fighting
-- reason decals do — the base floorTex/ceilTex/wallTex still renders underneath
-- and is simply hidden. Deliberately SMALLER than DECAL_EPS so a decal stamped
-- on a painted surface still wins the depth test against the tile, preserving
-- the layering the design calls for (base texture -> tiles -> decals).
local TILE_EPS = 0.02  -- studs

-- A wall tile's explicit background (SectorDocument:PaintWallBackground) sits
-- BETWEEN the base wall and the painted foreground tile — base wall (0) ->
-- background (WALLBG_EPS) -> foreground (TILE_EPS) -> decal (DECAL_EPS) —
-- so it shows through wherever the foreground's own alpha is 0, the same
-- "each layer reveals the one behind it" stack the flat floor-background
-- composite already establishes in 2-D (SectorTopDown.luau), just built from
-- stacked quads instead of a pixel blit since a MeshPart's SurfaceAppearance
-- can't be composited at runtime. 0.01 studs clears vertId's own 0.01-stud
-- vertex-dedup rounding on both sides (0 and TILE_EPS=0.02) without landing
-- exactly on either — needed, not decorative: two vertices closer than that
-- would dedupe onto ONE, reintroducing the z-fighting this epsilon scheme
-- exists to prevent.
local WALLBG_EPS = 0.01  -- studs

-- Atlas coordinate for a (fu, fv) fraction of one cell, as the BILINEAR blend
-- of the tile's four UV corners.
--
-- `uv` is Tileset.UVRect's 4 corners in cell order — 1 = top-left, 2 = top-
-- right, 3 = bottom-right, 4 = bottom-left — already permuted for the cell's
-- rotation/flip. Going through the corner list rather than lerping a rect is
-- what makes rotation and flipping free here: the permutation already encodes
-- them, so nothing downstream has an orientation branch at all. Shared by the
-- flat and wall emitters so the two can never drift apart on orientation.
local function uvBlend(uv, fu, fv)
	local topU = uv[1][1] + (uv[2][1] - uv[1][1]) * fu
	local topV = uv[1][2] + (uv[2][2] - uv[1][2]) * fu
	local botU = uv[4][1] + (uv[3][1] - uv[4][1]) * fu
	local botV = uv[4][2] + (uv[3][2] - uv[4][2]) * fu
	return topU + (botU - topU) * fv, topV + (botV - topV) * fv
end

-- Flat cell triangles (map px, from SectorGeometry.ClipCellToSector) mapped
-- into one atlas tile's UV rectangle at height z.
--
-- `up` selects floor (normal +Y, nudged UP off the floor) or ceiling (normal
-- -Y, nudged DOWN off the ceiling) — the only difference between the two
-- layers, which is exactly why they share one emitter.
--
-- Because ClipCellToSector guarantees every triangle lies inside the cell, both
-- fractions stay within 0..1 and the sampled UV can never leave this tile's
-- rectangle — no wrapping, no bleeding into a neighbouring atlas entry.
local function addTileTris(g, tris, x0, y0, x1, y1, z, uv, up)
	local invW = 1 / (x1 - x0)
	local invH = 1 / (y1 - y0)
	local function uvAt(px, py)
		return uvBlend(uv, (px - x0) * invW, (py - y0) * invH)
	end
	local ny = if up then 1 else -1
	local wz = Y_OFFSET + z * SCALE + ny * TILE_EPS
	for _, t in ipairs(tris) do
		local u1, v1 = uvAt(t[1], t[2])
		local u2, v2 = uvAt(t[3], t[4])
		local u3, v3 = uvAt(t[5], t[6])
		addTri(g,
			vertId(g, t[1] * SCALE, wz, t[2] * SCALE),
			vertId(g, t[3] * SCALE, wz, t[4] * SCALE),
			vertId(g, t[5] * SCALE, wz, t[6] * SCALE),
			u1, v1, u2, v2, u3, v3,
			0, ny, 0)
	end
end

-- One painted WALL cell, already clipped to its quad by
-- SectorGeometry.ClipCellToWallQuad, as two triangles.
--
-- Coordinates arrive in the wall's own frame: `u` is arc length from
-- (x1, y1) along the unit direction (ux, uy), `z` is world height. `cellU0` and
-- `cellZ1` are the UNCLIPPED cell's origin corner (its start along the wall and
-- its TOP), so a cell cut short by a step or a wall end still samples the
-- correct FRACTION of its tile rather than stretching the whole tile into
-- whatever survived.
--
-- v runs downward from the cell's top to match the flat emitter's convention
-- (v = 0 at the top of the source image, per DecalQuad's Studio-confirmed
-- orientation).
--
-- `flipU` mirrors the tile horizontally. It exists because a cell's POSITION
-- along the wall is fixed by cu, which counts from the document loop's own edge
-- direction — while whether that direction reads left-to-right depends on which
-- way the sector is wound. The compiler normalizes winding; a hand-authored
-- document is not obliged to. Without this, tiles would come out mirrored on
-- exactly those walls whose authored loop runs against the convention, which is
-- the worst kind of bug: correct on every map you test and wrong on one you
-- don't. WALL_U_SIGN below is what decides it; if EVERY wall tile turns out
-- mirrored in Studio, that constant is the single switch — same role
-- flipWinding plays for face orientation, and for the same reason (the
-- underlying question is Roblox-empirical, so it is made consistent first and
-- calibrated once).
-- `eps` (studs, along the wall's normal) is the caller's choice of which
-- depth layer this quad occupies — TILE_EPS for the painted foreground,
-- WALLBG_EPS for an explicit background sitting behind it. Parameterized
-- rather than hardcoded so the same function builds both.
local function addWallTileQuad(g, x1, y1, ux, uy, u0, u1, z0, z1,
	cellU0, cellW, cellZ1, cellH, nx, nz, uv, flipU, eps)
	local invW, invH = 1 / cellW, 1 / cellH
	local function corner(u, z)
		local fu = (u - cellU0) * invW
		if flipU then fu = 1 - fu end
		local wu, wv = uvBlend(uv, fu, (cellZ1 - z) * invH)
		return vertId(g,
			(x1 + ux * u) * SCALE + nx * eps,
			Y_OFFSET + z * SCALE,
			(y1 + uy * u) * SCALE + nz * eps), wu, wv
	end
	local iA, uA, vA = corner(u0, z1)  -- top-left
	local iB, uB, vB = corner(u1, z1)  -- top-right
	local iC, uC, vC = corner(u1, z0)  -- bottom-right
	local iD, uD, vD = corner(u0, z0)  -- bottom-left
	addTri(g, iA, iB, iC, uA, vA, uB, vB, uC, vC, nx, 0, nz)
	addTri(g, iA, iC, iD, uA, vA, uC, vC, uD, vD, nx, 0, nz)
end

-- Identity of ONE wall quad, for matching a painted cell's document edge back
-- to the compiled geometry it belongs on.
--
-- Endpoints are canonicalized into a fixed order because the welder is free to
-- emit a shared boundary in either direction — the document's loop runs one way
-- around sector A and the other way around sector B, and only one of those
-- becomes the linedef. Ordering by (x, y) makes both resolve to the same key,
-- so a cell painted from either room finds its quad.
--
-- Exact integer comparison, no tolerance: every vertex coordinate is a whole
-- world pixel by construction (SectorDocument.roundPx) and the welder carries
-- them through unchanged.
local function wallQuadKey(ax, ay, bx, by, part)
	if bx < ax or (bx == ax and by < ay) then
		ax, ay, bx, by = bx, by, ax, ay
	end
	return string.format("%d,%d,%d,%d,%s",
		math.floor(ax + 0.5), math.floor(ay + 0.5),
		math.floor(bx + 0.5), math.floor(by + 0.5), part)
end

local function addDecalQuad(g, corners, normal)
	local nx, ny, nz = normal[1], normal[2], normal[3]
	local ids = table.create(4)
	for i, c in ipairs(corners) do
		ids[i] = vertId(g,
			c[1] * SCALE + nx * DECAL_EPS,
			Y_OFFSET + c[3] * SCALE + ny * DECAL_EPS,
			c[2] * SCALE + nz * DECAL_EPS)
	end
	addTri(g, ids[1], ids[2], ids[3], 0, 0, 1, 0, 1, 1, nx, ny, nz)
	addTri(g, ids[1], ids[3], ids[4], 0, 0, 1, 1, 0, 1, nx, ny, nz)
end

-- `cfg` is an optional LightingConfig; it drives the per-sector floor shade via
-- the shared SectorGeometry.FloorShade so this renderer and the 2-D raster agree.
-- Omitted (tests, any caller that doesn't care) falls back to the sector's own
-- `light`, which is exactly what this did before shading was configurable.
function SectorMeshBuilder.BuildPlan(map, cfg)
	local geo = SectorGeometry.Build(map)
	local shadeFor = SectorGeometry.FloorShade(map, cfg, true)
	local plan = { groups = {}, _byTex = {} }

	-- Flats: planar UVs straight from map coordinates — adjacent triangles
	-- share the same mapping, so textures tile seamlessly across a sector.
	for si, sec in pairs(geo.sectors) do
		local floorTex = map.sectors[si].floorTex
		local ceilTex  = map.sectors[si].ceilTex
		local light    = shadeFor(si)
		for _, t in ipairs(sec.tris) do
			local gF = groupFor(plan, floorTex, light)
			addTri(gF,
				vertId(gF, t[1] * SCALE, Y_OFFSET + sec.floorZ * SCALE, t[2] * SCALE),
				vertId(gF, t[3] * SCALE, Y_OFFSET + sec.floorZ * SCALE, t[4] * SCALE),
				vertId(gF, t[5] * SCALE, Y_OFFSET + sec.floorZ * SCALE, t[6] * SCALE),
				t[1] / TILE_PX, t[2] / TILE_PX,
				t[3] / TILE_PX, t[4] / TILE_PX,
				t[5] / TILE_PX, t[6] / TILE_PX,
				0, 1, 0)
			local gC = groupFor(plan, ceilTex, light)
			addTri(gC,
				vertId(gC, t[1] * SCALE, Y_OFFSET + sec.ceilZ * SCALE, t[2] * SCALE),
				vertId(gC, t[3] * SCALE, Y_OFFSET + sec.ceilZ * SCALE, t[4] * SCALE),
				vertId(gC, t[5] * SCALE, Y_OFFSET + sec.ceilZ * SCALE, t[6] * SCALE),
				t[1] / TILE_PX, t[2] / TILE_PX,
				t[3] / TILE_PX, t[4] / TILE_PX,
				t[5] / TILE_PX, t[6] / TILE_PX,
				0, -1, 0)
		end
	end

	-- Painted surface tiles: each cell clipped to the surface it sits on, then
	-- mapped into ONE atlas rectangle. See addTileTris' header for the UV story
	-- and SectorGeometry.ClipCellToSector for why subdivision is what makes an
	-- atlas safe here at all.
	--
	-- Every cell of one atlas at one light level lands in a SINGLE group, since
	-- groupFor keys on (texture, light) and the atlas is one texture — so
	-- painting a whole map costs one extra MeshPart per light level, not one
	-- per tile, and floors/ceilings/walls of the same atlas at the same light
	-- share that one group rather than each claiming their own. That is the
	-- property that keeps this inside the live-editable budget (see the cap note
	-- in addDecalQuad's header).
	local tiles = map.data.surfaceTiles
	-- Marks a group as needing real alpha at Build() time, and records which
	-- tileset's SurfaceAppearance template to clone. Tile art routinely covers
	-- only part of its cell (cliff edges, corners, side blocks) and relies on a
	-- transparent margin; a bare MeshPart texture renders those texels as opaque
	-- BLACK. Only tile groups are marked — walls and flats are opaque, and
	-- giving them an alpha surface would change their shading for no reason.
	-- Groups are keyed by (texture, light) and an atlas is one texture, so every
	-- cell in a group shares one tileset.
	local function tileGroup(setName, image, light)
		local g = groupFor(plan, image, light)
		g.alpha = true
		g.tilesetKey = g.tilesetKey or setName
		return g
	end

	-- Floors and ceilings differ only in which z the cell is stamped at and
	-- which way it faces, so one pass covers both.
	for _, layer in ipairs({ "floor", "ceiling" }) do
		for _, cell in ipairs(tiles and tiles[layer] or {}) do
			local set = Tileset.Get(cell.set)
			-- A Tileset.FromColor cell (set.colorR present) is skipped
			-- outright rather than compiled — first-person rendering for
			-- flat colors isn't implemented yet (see Config/Colors.luau's
			-- header), and without this guard it would fold into the shared
			-- untextured-gray group (groupFor keys on `tex or ""`, and a
			-- color tileset's set.image is always nil) purely to render
			-- inert gray, indistinguishable from any other untextured
			-- surface at that light level — a real EditableMesh-budget cost
			-- for zero visual benefit specifically because this feature is
			-- deliberately not FP-implemented yet.
			--
			-- Deliberately NARROWER than Tileset.IsPlaceholder(set): a
			-- genuinely unfinished (real-tileset, no art yet) cell is NOT
			-- skipped here — it keeps the existing gray-checker fallback
			-- Tileset.luau's own IsPlaceholder doc comment promises
			-- ("Painting against a placeholder is legal by design... it is
			-- the RENDERER's job to substitute a checker"), which the
			-- established "block out the level, add art later" workflow
			-- relies on. Colors are the only case with NO renderer-substitute
			-- promise to keep, since the feature doesn't exist in FP yet.
			if set and set.colorR then continue end
			local sec = cell.sectorIndex and map.sectors[cell.sectorIndex]
			-- A cell whose tileset was removed from the config, or whose sector
			-- no longer exists, is skipped rather than crashing the build — the
			-- same "report, don't destroy" stance the document takes.
			if set and sec then
				local uv = Tileset.UVRect(set, cell.tile, cell.rot, cell.flipX, cell.flipY)
				if uv then
					local x0, y0, x1, y1 = Tileset.CellBounds(set, cell.cx, cell.cy)
					-- An UNCLIPPED cell is the whole square, wherever it sits —
					-- its sector supplies only the height and light to draw it
					-- at, not a shape to cut it to (see PaintSurfaceTile). Two
					-- triangles, wound like every other quad here.
					local clipped
					if cell.unclipped then
						clipped = { { x0, y0, x1, y0, x1, y1 }, { x0, y0, x1, y1, x0, y1 } }
					else
						clipped = SectorGeometry.ClipCellToSector(map, cell.sectorIndex, x0, y0, x1, y1)
					end
					if #clipped > 0 then
						local up = layer == "floor"
						local g = tileGroup(cell.set, set.image, shadeFor(cell.sectorIndex))
						addTileTris(g, clipped, x0, y0, x1, y1,
							if up then sec.floorZ else sec.ceilZ, uv, up)
					end
				end
			end
		end
	end

	-- Painted wall tiles. A cell names its linedef indirectly — by the DOCUMENT
	-- edge's world endpoints, resolved at Compile time (see resolveWallTiles) —
	-- because the document's loop positions do not survive the welder, which
	-- renumbers and may reverse every shared edge. Endpoint matching is exact
	-- rather than approximate: every vertex coordinate is a whole world pixel
	-- (SectorDocument.roundPx) and the welder preserves them verbatim, so an
	-- integer key on the unordered endpoint pair identifies the linedef with no
	-- tolerance to tune.
	--
	-- `part` is what disambiguates the two quads a single stepped portal
	-- contributes; without it a floor step and a ceiling step on the same
	-- linedef would collide on one address.
	if tiles and tiles.wall then
		local byEdge = {}
		for _, w in ipairs(geo.walls) do
			byEdge[wallQuadKey(w.x1, w.y1, w.x2, w.y2, w.part)] = w
		end
		for _, cell in ipairs(tiles.wall) do
			local set = Tileset.Get(cell.set)
			-- Same color-only skip-guard as the floor/ceiling loop above —
			-- see its comment for why this is narrower than
			-- Tileset.IsPlaceholder(set) on purpose.
			if set and set.colorR then continue end
			local w = byEdge[wallQuadKey(cell.x1, cell.y1, cell.x2, cell.y2, cell.part)]
			if set and w then
				local uv = Tileset.UVRect(set, cell.tile, cell.rot, cell.flipX, cell.flipY)
				local dx, dy = cell.x2 - cell.x1, cell.y2 - cell.y1
				local len = math.sqrt(dx * dx + dy * dy)
				if uv and len > 1e-6 then
					local cw, ch = Tileset.CellSize(set)
					local cellU0, cellU1 = cell.cu * cw, (cell.cu + 1) * cw
					local cellZ0 = cell.floorZ + cell.cv * ch
					local cellZ1 = cellZ0 + ch
					local u0, u1, z0, z1 = SectorGeometry.ClipCellToWallQuad(
						0, len, w.z0, w.z1, cellU0, cellU1, cellZ0, cellZ1)
					if u0 then
						-- The face this cell was painted on. A two-sided quad
						-- renders BOTH faces; the cell belongs to exactly one of
						-- them — whichever looks into the sector it was painted
						-- from. (dy, -dx)/len is the linedef's FRONT normal by
						-- the SectorMap convention, so the back face is its
						-- negation and the light comes from that side's own
						-- sector, matching the base wall quad underneath.
						local L = map.lines[w.linedefIndex]
						local ldx, ldy = L.x2 - L.x1, L.y2 - L.y1
						local llen = math.sqrt(ldx * ldx + ldy * ldy)
						local front = map.sidedefs[L.front].sector == cell.sectorIndex
						local nx, nz = ldy / llen, -ldx / llen
						local light = w.light
						if not front then
							nx, nz = -nx, -nz
							light = w.light2 or w.light
						end
						-- Canonical left-to-right axis for this face: a quarter
						-- turn from its inward normal, always the same way round.
						-- Derived from the NORMAL rather than from the linedef so
						-- it depends on neither the welder's chosen edge direction
						-- nor the author's winding — see addWallTileQuad's flipU
						-- note for what happens when the document runs against it.
						local ux, uy = dx / len, dy / len
						local flipU = (ux * nz - uy * nx) * WALL_U_SIGN < 0
						addWallTileQuad(tileGroup(cell.set, set.image, light),
							cell.x1, cell.y1, ux, uy,
							u0, u1, z0, z1, cellU0, cw, cellZ1, ch, nx, nz, uv, flipU, TILE_EPS)

						-- Explicit background (SectorDocument:PaintWallBackground):
						-- reuses the FOREGROUND's already-clipped cell geometry
						-- (u0,u1,z0,z1,cellU0,cw,cellZ1,ch) rather than the bg
						-- tileset's own CellSize/a fresh cu,cv — the same
						-- established precedent SectorTopDown.luau's floor
						-- background composite follows (a background rides the
						-- foreground's cell footprint regardless of what cell
						-- size its OWN tileset was designed for). Getting this
						-- wrong would silently misplace/mis-scale the background
						-- the first time someone picks a bg atlas with a
						-- different declared cell size than the foreground's.
						if cell.bg then
							local bgSet = Tileset.Get(cell.bg.set)
							if bgSet then
								local bgUv = Tileset.UVRect(bgSet, cell.bg.tile,
									cell.bg.rot, cell.bg.flipX, cell.bg.flipY)
								if bgUv then
									addWallTileQuad(tileGroup(cell.bg.set, bgSet.image, light),
										cell.x1, cell.y1, ux, uy,
										u0, u1, z0, z1, cellU0, cw, cellZ1, ch, nx, nz, bgUv, flipU, WALLBG_EPS)
								end
							end
						end
					end
				end
			end
		end
	end

	-- Walls: front normal is (dy, -dx)/len in map coordinates (points into the
	-- front sector — the SectorMap convention); two-sided quads add the back
	-- face with everything mirrored.
	for _, w in ipairs(geo.walls) do
		local dx, dy = w.x2 - w.x1, w.y2 - w.y1
		local len = math.sqrt(dx * dx + dy * dy)
		if len < 1e-6 or w.z1 <= w.z0 then continue end
		local nx, nz = dy / len, -dx / len
		-- Each face lights from the sector it faces into.
		addWallQuad(groupFor(plan, w.tex, w.light), w.x1, w.y1, w.x2, w.y2, w.z0, w.z1, nx, nz, w.offsetU, w.offsetV)
		if w.two then
			addWallQuad(groupFor(plan, w.tex, w.light2), w.x2, w.y2, w.x1, w.y1, w.z0, w.z1, -nx, -nz, w.offsetU2, w.offsetV2)
		end
	end

	-- Decals: stamped quads riding in the same per-texture groups as the
	-- geometry they sit on (see addDecalQuad's header note on the live
	-- EditableMesh instance budget).
	if map.data.decals then
		for _, d in ipairs(map.data.decals) do
			local q = SectorGeometry.DecalQuad(map, d)
			if q then
				addDecalQuad(groupFor(plan, d.tex, d.light or 1), q.corners, q.normal)
			end
		end
	end

	-- Drop the build-only lookup tables before handing the plan out.
	plan._byTex = nil
	local live, tris = 0, 0
	for _, g in ipairs(plan.groups) do
		g._vkey = nil
		if #g.tris > 0 then
			live += 1
			tris += #g.tris
		end
	end

	-- Budget guards. Both are WARNINGS, not errors: exceeding either degrades
	-- rendering rather than corrupting the map, and failing a build outright
	-- would be a worse outcome mid-edit than a loud console line.
	--
	-- The editable count is the binding constraint on surface painting (see
	-- addDecalQuad's header for the cap): each (atlas, light level) pair costs
	-- one more group, so a map with several light levels painted from several
	-- tilesets is where this bites. Measured on the shipped maps, painting from
	-- one atlas takes SectorGauntlet from 4 groups to 6.
	if live > EDITABLE_BUDGET then
		warn(string.format(
			"[TDFrame] %s: %d mesh groups exceeds the ~%d live-EditableMesh budget — "
				.. "reduce distinct (texture, light) combinations, or paint from fewer tilesets",
			map.name, live, EDITABLE_BUDGET))
	end
	if tris > TRI_WARN then
		warn(string.format(
			"[TDFrame] %s: %d triangles is approaching the per-mesh cap — "
				.. "consider chunking painted areas",
			map.name, tris))
	end
	plan.liveGroups = live
	plan.triangleCount = tris
	return plan
end

-- ============================================================
-- Build: plan -> EditableMesh -> MeshParts
-- ============================================================
-- Throws on any API mismatch — the caller (GameManager) pcalls and falls back
-- to the SectorWorldBuilder wedge blockout, so a bad assumption degrades to
-- yesterday's visuals instead of a black screen.
--
-- LIFETIME (Studio-learned the hard way, 2026-07-17): the MeshPart RENDERS FROM
-- the live EditableMesh — it is not a snapshot. Destroying the editable right
-- after CreateMeshPartAsync leaves a correctly-sized part that draws nothing
-- (that was the invisible-world bug, after placement and winding were ruled
-- out). So editables stay alive for the world's lifetime and are destroyed by
-- the folder's Destroying hook — map cycling then can't leak them against the
-- strict client editable-memory budget (a map holds one per texture group).

function SectorMeshBuilder.Build(map, cfg)
	local AssetService = game:GetService("AssetService")
	local plan = SectorMeshBuilder.BuildPlan(map, cfg)

	local folder = Instance.new("Folder")
	folder.Name = "SectorMesh_" .. map.name
	local liveEditables = {}
	folder.Destroying:Connect(function()
		for _, em in ipairs(liveEditables) do
			em:Destroy()
		end
		table.clear(liveEditables)
	end)

	for _, g in ipairs(plan.groups) do
		if #g.tris == 0 then continue end
		local em = AssetService:CreateEditableMesh()
		-- CreateEditableMesh returns nil (not an error/throw) when it can't
		-- satisfy the request — Studio-observed 2026-08-26, exactly at
		-- plan.liveGroups == EDITABLE_BUDGET (the pre-build warning above only
		-- fires STRICTLY over budget, so a map sitting exactly at 8 sails
		-- through it with no warning yet can still fail here). Skipping this
		-- ONE group and continuing matches the budget-guard comment's own
		-- stated intent ("degrades rendering rather than corrupting the
		-- map") at the right granularity: previously this was uncaught, so
		-- indexing nil on the next line threw, which unwound the WHOLE
		-- Build() through GameManager's pcall and dropped the ENTIRE map to
		-- the wedge-blockout fallback over the loss of a single texture group.
		if not em then
			warn(string.format(
				"[TDFrame] %s: CreateEditableMesh failed for group %q — likely over the "
					.. "actual live-EditableMesh budget this session (EDITABLE_BUDGET=%d is "
					.. "an estimate, not a promise). Skipping this group; that texture won't "
					.. "appear, but the rest of the map still builds. Reduce distinct "
					.. "(texture, light) combinations if this recurs.",
				map.name, tostring(g.tex or "untextured"), EDITABLE_BUDGET))
			continue
		end

		-- Author mesh vertices RELATIVE to the group's bounds center and place
		-- the part at that center. This is correct under either of the two
		-- possible CreateMeshPartAsync origin semantics (mesh re-centered on
		-- the part vs mesh origin at part origin) — with centered vertices the
		-- two interpretations coincide. Absolute world-space vertices rendered
		-- displaced (invisible world) when this assumption went the other way.
		local minX, minY, minZ = math.huge, math.huge, math.huge
		local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
		for _, v in ipairs(g.verts) do
			if v[1] < minX then minX = v[1] end
			if v[2] < minY then minY = v[2] end
			if v[3] < minZ then minZ = v[3] end
			if v[1] > maxX then maxX = v[1] end
			if v[2] > maxY then maxY = v[2] end
			if v[3] > maxZ then maxZ = v[3] end
		end
		local cx = (minX + maxX) / 2
		local cy = (minY + maxY) / 2
		local cz = (minZ + maxZ) / 2

		local vertIds = table.create(#g.verts)
		for i, v in ipairs(g.verts) do
			vertIds[i] = em:AddVertex(Vector3.new(v[1] - cx, v[2] - cy, v[3] - cz))
		end
		-- UV ids are deduped on the fly; tiling UVs repeat values constantly.
		local uvIds = {}
		local function uvId(u, v)
			local key = math.floor(u * 1000 + 0.5) .. "," .. math.floor(v * 1000 + 0.5)
			local id = uvIds[key]
			if not id then
				id = em:AddUV(Vector2.new(u, v))
				uvIds[key] = id
			end
			return id
		end
		local normIds = {}
		local function normId(nx, ny, nz)
			local key = nx .. "," .. ny .. "," .. nz
			local id = normIds[key]
			if not id then
				id = em:AddNormal(Vector3.new(nx, ny, nz))
				normIds[key] = id
			end
			return id
		end

		for ti, tri in ipairs(g.tris) do
			local faceId = em:AddTriangle(vertIds[tri[1]], vertIds[tri[2]], vertIds[tri[3]])
			local uv = g.uvs[ti]
			em:SetFaceUVs(faceId, { uvId(uv[1], uv[2]), uvId(uv[3], uv[4]), uvId(uv[5], uv[6]) })
			local n = g.norms[ti]
			local nid = normId(n[1], n[2], n[3])
			em:SetFaceNormals(faceId, { nid, nid, nid })
		end

		local part = AssetService:CreateMeshPartAsync(Content.fromObject(em))
		part.Name       = "SectorMesh_" .. (g.tex or "untextured")
		part.Anchored   = true
		part.CanCollide = false  -- SectorMover owns collision
		part.CanQuery   = false
		part.CanTouch   = false
		part.CastShadow = false
		part.Material   = Enum.Material.SmoothPlastic
		-- Single-sided on purpose: two-sided step quads are emitted as TWO
		-- coincident quads (one per facing sector), and DoubleSided rendered
		-- both from every angle — coplanar z-fighting that showed as flicker /
		-- mirrored-texture shimmer on step sides. With culling on, exactly one
		-- of the pair renders from any viewpoint. (If the whole world ever goes
		-- invisible again, winding is wrong: toggle flipWinding, not this.)
		part.DoubleSided = false
		-- Sector light rides on the part tint (multiplies the texture).
		local l = g.light or 1
		if g.tex then
			part.TextureContent = Content.fromUri(g.tex)
			part.Color = Color3.new(l, l, l)
			-- Tile atlases need the texture's ALPHA channel to actually cut out,
			-- which a bare MeshPart texture does not do — a transparent texel
			-- renders as opaque black, so every cliff edge/corner/side block came
			-- out with a black margin. SurfaceAppearance with
			-- AlphaMode.Transparency is the mechanism that honours it.
			--
			-- It has to be CLONED from a pre-authored template, not built here:
			-- SurfaceAppearance.ColorMap/ColorMapContent are Plugin-security, so
			-- a runtime script cannot write them ("lacking capability Plugin").
			-- Cloning carries the already-set property across without ever
			-- assigning it. The templates live in TDFrame/TileSurfaces, one per
			-- tileset key, checked into the repo as Rojo JSON models so no manual
			-- Studio step is involved (see that folder's README note).
			if g.alpha and g.tilesetKey then
				-- NOT named `folder` — that is the mesh Folder this function is
				-- building into, declared above and still live here.
				local surfaces = script.Parent.Parent:FindFirstChild("TileSurfaces")
				local template = surfaces and surfaces:FindFirstChild(g.tilesetKey)
				if template then
					local sa = template:Clone()
					sa.Parent = part
				else
					warn(string.format(
						"[TDFrame] %s: no TileSurfaces template named %q — transparent tile "
							.. "margins will render opaque. Add "
							.. "shared/TDFrame/TileSurfaces/%s.model.json pointing at that "
							.. "tileset's image.",
						map.name, tostring(g.tilesetKey), tostring(g.tilesetKey)))
				end
			end
		else
			part.Color = Color3.fromRGB(150 * l, 150 * l, 150 * l)
		end
		part.CFrame = CFrame.new(cx, cy, cz)
		part.Parent = folder

		-- Placement diagnostics: if the world is invisible or displaced, these
		-- numbers pinpoint whether geometry, size, or position is at fault.
		print(string.format(
			"[TDFrame] mesh group %s: %d tris, center (%.1f, %.1f, %.1f), Size (%.1f, %.1f, %.1f), MeshSize (%.1f, %.1f, %.1f)",
			part.Name, #g.tris, cx, cy, cz,
			part.Size.X, part.Size.Y, part.Size.Z,
			part.MeshSize.X, part.MeshSize.Y, part.MeshSize.Z))

		liveEditables[#liveEditables + 1] = em  -- see the LIFETIME note above
	end

	folder.Parent = workspace
	return folder
end

return SectorMeshBuilder
