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

function SectorMeshBuilder.BuildPlan(map)
	local geo = SectorGeometry.Build(map)
	local plan = { groups = {}, _byTex = {} }

	-- Flats: planar UVs straight from map coordinates — adjacent triangles
	-- share the same mapping, so textures tile seamlessly across a sector.
	for si, sec in pairs(geo.sectors) do
		local floorTex = map.sectors[si].floorTex
		local ceilTex  = map.sectors[si].ceilTex
		local light    = map.sectors[si].light or 1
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
	for _, g in ipairs(plan.groups) do
		g._vkey = nil
	end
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

function SectorMeshBuilder.Build(map)
	local AssetService = game:GetService("AssetService")
	local plan = SectorMeshBuilder.BuildPlan(map)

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
