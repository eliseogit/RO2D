-- SectorWorldBuilder: turns SectorGeometry data into real Workspace geometry —
-- the native-3D prototype renderer. Roblox's GPU rasterizes it; TDFrame's role
-- shrinks to scene compilation plus the camera/movement it already owns.
--
-- Blockout fidelity, on purpose: walls are thin textured Parts (one per quad,
-- StudsPerTile sized so the texture repeats once per tile, like the software
-- renderer), floors/ceilings are wedge-pair triangles flat-colored by height
-- (texturing arbitrary triangles seam-free needs EditableMesh UVs — the real
-- compiler's job if the pivot is chosen). Everything is anchored and
-- non-collidable: SectorMover stays the physics authority, geometry is visuals.
--
-- Coordinate mapping (right-handed Roblox, Y up):
--   map x (px, east)  -> world X * SCALE
--   map y (px, south) -> world Z * SCALE   (top-down map reads unmirrored from above)
--   map z (px, up)    -> world Y * SCALE + Y_OFFSET
local SectorGeometry = require(script.Parent.SectorGeometry)

local SectorWorldBuilder = {}

SectorWorldBuilder.SCALE    = 0.25  -- studs per world px: a 16 px tile = 4 studs
SectorWorldBuilder.Y_OFFSET = 50    -- studs; keeps maps clear of the Baseplate at y=0

local SCALE    = SectorWorldBuilder.SCALE
local Y_OFFSET = SectorWorldBuilder.Y_OFFSET

local WALL_THICKNESS = 0.2   -- studs
local FLAT_THICKNESS = 0.15  -- studs; wedge slab thickness for floor/ceiling triangles
local STUDS_PER_TILE = 16 * SCALE  -- texture repeat: one per tile, matching the engine

-- Map px point + height -> world studs.
function SectorWorldBuilder.ToWorld(x: number, y: number, z: number): Vector3
	return Vector3.new(x * SCALE, Y_OFFSET + z * SCALE, y * SCALE)
end

local function basePart(className)
	local p = Instance.new(className)
	p.Anchored      = true
	p.CanCollide    = false  -- SectorMover owns collision; this is visuals only
	p.CanQuery      = false
	p.CanTouch      = false
	p.CastShadow    = false  -- sunlight reaches interiors; good enough for a blockout
	p.Material      = Enum.Material.SmoothPlastic
	p.TopSurface    = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	return p
end

-- One triangle as two right-angle WedgeParts (the classic split at the foot of
-- the altitude from the longest edge). a/b/c in world studs; any 3-D plane.
local function drawTriangle(a: Vector3, b: Vector3, c: Vector3, color, parent)
	local ab, ac, bc = b - a, c - a, c - b
	local abd, acd, bcd = ab:Dot(ab), ac:Dot(ac), bc:Dot(bc)
	if abd > acd and abd > bcd then
		c, a = a, c
	elseif acd > bcd and acd > abd then
		a, b = b, a
	end
	ab, ac, bc = b - a, c - a, c - b
	local normal = ac:Cross(ab)
	if normal.Magnitude < 1e-6 then
		return  -- degenerate sliver
	end
	local right = normal.Unit
	local up    = bc:Cross(right).Unit
	local back  = bc.Unit

	local w1 = basePart("WedgePart")
	w1.Size  = Vector3.new(FLAT_THICKNESS, math.abs(ab:Dot(up)), math.abs(ab:Dot(back)))
	w1.CFrame = CFrame.fromMatrix((a + b) / 2, right, up, back)
	w1.Color  = color
	w1.Parent = parent

	local w2 = basePart("WedgePart")
	w2.Size  = Vector3.new(FLAT_THICKNESS, math.abs(ac:Dot(up)), math.abs(ac:Dot(back)))
	w2.CFrame = CFrame.fromMatrix((a + c) / 2, -right, up, -back)
	w2.Color  = color
	w2.Parent = parent
end

-- Compiles `map` (a SectorMap) into a Folder of anchored parts under Workspace.
-- Caller owns the folder (destroy it to unload the world).
function SectorWorldBuilder.Build(map)
	local geo = SectorGeometry.Build(map)

	local folder = Instance.new("Folder")
	folder.Name = "SectorWorld_" .. map.name

	-- Floor shade ramp over the map's height range (mirrors the map viewer:
	-- dark = low, light = high) so height reads even without textures.
	local minF, maxF = math.huge, -math.huge
	for _, s in ipairs(map.sectors) do
		if s.floorZ < minF then minF = s.floorZ end
		if s.floorZ > maxF then maxF = s.floorZ end
	end
	local invRange = if maxF > minF then 1 / (maxF - minF) else 0

	for si, sec in pairs(geo.sectors) do
		local light = map.sectors[si].light or 1
		local t = (map.sectors[si].floorZ - minF) * invRange
		local shade = math.floor((70 + t * 130) * light)
		local floorColor = Color3.fromRGB(shade, shade, shade)
		local ceilColor  = Color3.fromRGB(45 * light, 45 * light, 55 * light)
		for _, tri in ipairs(sec.tris) do
			drawTriangle(
				SectorWorldBuilder.ToWorld(tri[1], tri[2], sec.floorZ),
				SectorWorldBuilder.ToWorld(tri[3], tri[4], sec.floorZ),
				SectorWorldBuilder.ToWorld(tri[5], tri[6], sec.floorZ),
				floorColor, folder)
			drawTriangle(
				SectorWorldBuilder.ToWorld(tri[1], tri[2], sec.ceilZ),
				SectorWorldBuilder.ToWorld(tri[3], tri[4], sec.ceilZ),
				SectorWorldBuilder.ToWorld(tri[5], tri[6], sec.ceilZ),
				ceilColor, folder)
		end
	end

	for _, w in ipairs(geo.walls) do
		local dx = (w.x2 - w.x1) * SCALE
		local dz = (w.y2 - w.y1) * SCALE
		local len = math.sqrt(dx * dx + dz * dz)
		if len < 1e-4 or w.z1 <= w.z0 then continue end
		local mid = SectorWorldBuilder.ToWorld(
			(w.x1 + w.x2) / 2, (w.y1 + w.y2) / 2, (w.z0 + w.z1) / 2)
		local part = basePart("Part")
		part.Size = Vector3.new(len, (w.z1 - w.z0) * SCALE, WALL_THICKNESS)
		-- X axis along the wall, Y up; fromMatrix derives the facing axis.
		part.CFrame = CFrame.fromMatrix(mid, Vector3.new(dx / len, 0, dz / len), Vector3.yAxis)
		local wl = w.light or 1
		part.Color = Color3.fromRGB(160 * wl, 160 * wl, 160 * wl)
		if w.tex then
			for _, face in ipairs({ Enum.NormalId.Front, Enum.NormalId.Back }) do
				local texture = Instance.new("Texture")
				texture.Texture       = w.tex
				texture.Face          = face
				texture.StudsPerTileU = STUDS_PER_TILE
				texture.StudsPerTileV = STUDS_PER_TILE
				texture.Parent        = part
			end
		end
		part.Parent = folder
	end

	folder.Parent = workspace
	return folder
end

return SectorWorldBuilder
