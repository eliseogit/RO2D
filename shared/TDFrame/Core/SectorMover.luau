--!native
-- SectorMover: sector-map player movement and physics — the collision layer the
-- sector engine replaces four-corner tile checks with. Pure logic over a
-- SectorMap (no Roblox APIs beyond math), so movement behavior is exercised
-- headless by tests/sector-smoke.sh before it ever runs in Studio.
--
-- Horizontal: circle-vs-linedef with penetration pushout. Each substep moves the
-- center, then pushes it out of every BLOCKING linedef it overlaps (blockmap
-- candidates), iterating a few times so corners converge. Pushing out along the
-- contact normal is what produces wall sliding at any angle — no axis-separated
-- special cases. Substeps cap displacement at half the radius, so the center can
-- never pass a wall's midline while overlapping it (no tunneling).
--
-- Blocking (mirrors Doom's line opening): one-sided linedefs always block; a
-- two-sided linedef blocks when the shared opening is too short for the player
-- (min ceiling - max floor < height), the far floor is more than stepHeight
-- above the CURRENT feet z (jump required), or the player's head is above the
-- opening top (mid-air against a low doorway). Passable portals are simply
-- ignored — standing on one is fine.
--
-- Vertical: gravity + jump with floor snap and ceiling clamp from the current
-- sector's heights. Grounded movement auto-steps up onto floors the blocking
-- check admitted (<= stepHeight) and snaps DOWN drops of <= stepHeight so stairs
-- walk smoothly instead of micro-falling; bigger drops become real falls. The
-- eye height is smoothed toward the feet while grounded (masking step snaps)
-- and tracks exactly while airborne (jumps/falls stay crisp).
--
-- Units: world pixels throughout, matching SectorMap.

local SectorMover = {}
SectorMover.__index = SectorMover

-- All tunables; override any subset via the constructor's second argument.
-- stepHeight is THE playtest knob for auto-step vs jump (the gauntlet's stairs
-- rise 6, its pit and ledge 16).
local DEFAULTS = {
	radius     = 14,   -- collision circle radius; matches the tile-engine player half-size
	height     = 12,   -- body height for headroom checks (walls are 16 in flat maps)
	eyeHeight  = 8,    -- eye above the feet; 8 = the tile engine's implied mid-wall eye
	stepHeight = 8,    -- max floor rise crossed without a jump
	gravity    = 480,  -- px/s^2
	jumpSpeed  = 140,  -- px/s up; apex ~20 px, enough for a 16 px ledge
	viewLerp   = 14,   -- grounded eye smoothing rate (1/s); airborne tracks exactly
}

function SectorMover.new(map, overrides)
	local cfg = {}
	for k, v in pairs(DEFAULTS) do
		cfg[k] = if overrides and overrides[k] ~= nil then overrides[k] else v
	end
	local self = setmetatable({
		_map = map,
		_cfg = cfg,
		_x = 0, _y = 0,
		_z = 0,          -- feet height
		_vz = 0,
		_sector = nil,
		_grounded = true,
		_viewZ = 0,      -- smoothed feet height driving the eye
	}, SectorMover)
	return self
end

-- Places the mover at (x, y). With z omitted the mover stands on the floor
-- there; with z given it starts at that height (clamped into the sector) and
-- falls if airborne — the fly-to-walk handoff. In the void the position is
-- taken as-is with no sector (Move then skips vertical physics).
function SectorMover:Teleport(x: number, y: number, z: number?)
	local map = self._map
	self._x, self._y = x, y
	local si = map:GetSectorAt(x, y)
	self._sector = si
	if si then
		local sec = map.sectors[si]
		local nz = if z then math.clamp(z, sec.floorZ, math.max(sec.floorZ, sec.ceilZ - self._cfg.height)) else sec.floorZ
		self._z = nz
		self._grounded = nz <= sec.floorZ
	else
		self._z = z or 0
		self._grounded = false
	end
	self._vz = 0
	self._viewZ = self._z
end

function SectorMover:GetPosition(): (number, number)
	return self._x, self._y
end

function SectorMover:GetZ(): number
	return self._z
end

-- Smoothed eye height (world px): step snaps ease in, jumps/falls track exactly.
function SectorMover:GetEyeZ(): number
	return self._viewZ + self._cfg.eyeHeight
end

function SectorMover:GetSector()
	return self._sector
end

function SectorMover:IsGrounded(): boolean
	return self._grounded
end

-- Sprite collider AABBs (the SpriteManager:GetColliders shape: x/y center plus
-- hw/hh half-extents and ox/oy offsets). nil clears. Colliders are 2-D like the
-- rest of the sprite system — they block regardless of z until entities learn
-- heights (deferred with the object-system rework).
function SectorMover:SetColliders(list)
	self._colliders = list
end

-- True when linedef L stops the player whose feet are at z. See the header.
local function blocks(self, L, z)
	if not L.twoSided then
		return true
	end
	local map = self._map
	local sf = map.sectors[map.sidedefs[L.front].sector]
	local sb = map.sectors[map.sidedefs[L.back].sector]
	local openBot = math.max(sf.floorZ, sb.floorZ)
	local openTop = math.min(sf.ceilZ, sb.ceilZ)
	local cfg = self._cfg
	if openTop - openBot < cfg.height then return true end
	if openBot - z > cfg.stepHeight then return true end
	if z + cfg.height > openTop then return true end
	return false
end

-- One horizontal substep: displace, then push the circle out of every blocking
-- linedef it overlaps. Segment closest-point handles arbitrary angles; endpoint
-- contacts push radially, which rounds corners instead of snagging on them.
local function moveStep(self, dx, dy)
	local map = self._map
	local r = self._cfg.radius
	local z = self._z
	local x0, y0 = self._x, self._y
	local x, y = x0 + dx, y0 + dy

	-- Candidates over the swept region, padded so pushout displacement (<= r
	-- per contact) cannot escape the queried cells.
	local pad = r * 2
	local cand = map:GetLinesNear(
		math.min(x0, x) - pad, math.min(y0, y) - pad,
		math.max(x0, x) + pad, math.max(y0, y) + pad
	)
	local lines = map.lines
	local r2 = r * r

	for _ = 1, 3 do
		local pushed = false
		for _, li in ipairs(cand) do
			local L = lines[li]
			if not blocks(self, L, z) then
				continue
			end
			-- Closest point on the segment to the (moved) center.
			local t = ((x - L.x1) * L.dx + (y - L.y1) * L.dy) / (L.len * L.len)
			if t < 0 then t = 0 elseif t > 1 then t = 1 end
			local cx = L.x1 + t * L.dx
			local cy = L.y1 + t * L.dy
			local ox = x - cx
			local oy = y - cy
			local d2 = ox * ox + oy * oy
			if d2 < r2 then
				local d = math.sqrt(d2)
				if d > 1e-6 then
					local push = (r - d) / d
					x += ox * push
					y += oy * push
				else
					-- Center exactly on the line: push toward the side the
					-- player came from.
					local side = (x0 - L.x1) * L.nx + (y0 - L.y1) * L.ny
					local s = if side >= 0 then 1 else -1
					x += L.nx * s * r
					y += L.ny * s * r
				end
				pushed = true
			end
		end
		-- Sprite collider boxes: same pushout idea against the closest point on
		-- the AABB (circle-vs-box rounds the corners, which slides nicer than
		-- the old square AABB-sum test).
		local colliders = self._colliders
		if colliders then
			for _, c in ipairs(colliders) do
				local bx = c.x + c.ox
				local by = c.y + c.oy
				local qx = math.clamp(x, bx - c.hw, bx + c.hw)
				local qy = math.clamp(y, by - c.hh, by + c.hh)
				local ox = x - qx
				local oy = y - qy
				local d2 = ox * ox + oy * oy
				if d2 < r2 then
					if d2 > 1e-12 then
						local d = math.sqrt(d2)
						local push = (r - d) / d
						x += ox * push
						y += oy * push
					else
						-- Center inside the box: exit along the shallower axis.
						local pox = (c.hw + r) - math.abs(x - bx)
						local poy = (c.hh + r) - math.abs(y - by)
						if pox < poy then
							x = bx + (if x >= bx then c.hw + r else -(c.hw + r))
						else
							y = by + (if y >= by then c.hh + r else -(c.hh + r))
						end
					end
					pushed = true
				end
			end
		end
		if not pushed then break end
	end

	self._x, self._y = x, y
end

-- Advances one frame. velX/velY: desired horizontal velocity in px/s (already
-- direction-and-speed resolved by the caller); jump: true on the PRESS edge
-- (holding should not auto-hop — the caller edges it).
function SectorMover:Move(dt: number, velX: number, velY: number, jump: boolean?)
	if dt > 0.1 then dt = 0.1 end  -- hitch guard: cap the physics step
	local cfg = self._cfg
	local map = self._map

	if jump and self._grounded then
		self._vz = cfg.jumpSpeed
		self._grounded = false
	end

	-- Horizontal, substepped to half the radius so overlap resolution stays on
	-- the correct side of every wall.
	local dx = velX * dt
	local dy = velY * dt
	if dx ~= 0 or dy ~= 0 then
		local dist = math.sqrt(dx * dx + dy * dy)
		local steps = math.ceil(dist / (cfg.radius * 0.5))
		if steps < 1 then steps = 1 end
		local sx = dx / steps
		local sy = dy / steps
		for _ = 1, steps do
			moveStep(self, sx, sy)
		end
	end

	-- Sector tracking: cheap membership check on the current sector first, full
	-- scan only after actually crossing a boundary.
	local si = self._sector
	if not (si and map:PointInSector(si, self._x, self._y)) then
		si = map:GetSectorAt(self._x, self._y) or si
	end
	self._sector = si
	if not si then
		-- Void (teleported outside the map): no planes to resolve against.
		self._viewZ = self._z
		return
	end
	local sec = map.sectors[si]
	local floorZ = sec.floorZ
	local ceilZ  = sec.ceilZ

	-- Vertical: grounded step/snap first, then gravity for the airborne.
	local z = self._z
	local vz = self._vz
	if self._grounded then
		if floorZ > z then
			z = floorZ  -- auto-step up (blocking already gated this by stepHeight)
		elseif floorZ < z then
			if z - floorZ <= cfg.stepHeight then
				z = floorZ  -- snap small drops so stairs walk instead of micro-fall
			else
				self._grounded = false  -- walked off a ledge
			end
		end
	end
	if not self._grounded then
		vz -= cfg.gravity * dt
		z += vz * dt
		if z <= floorZ then
			z = floorZ
			vz = 0
			self._grounded = true
		end
	end
	if z + cfg.height > ceilZ then
		z = ceilZ - cfg.height
		if vz > 0 then vz = 0 end
		if z < floorZ then z = floorZ end  -- degenerate sector: pin to the floor
	end
	self._z = z
	self._vz = vz

	-- Eye smoothing: grounded snaps (steps, landings) ease; airborne is exact.
	if self._grounded then
		local a = cfg.viewLerp * dt
		if a > 1 then a = 1 end
		self._viewZ += (z - self._viewZ) * a
		if math.abs(z - self._viewZ) > 24 then
			self._viewZ = z  -- teleports and giant snaps: don't glide across the map
		end
	else
		self._viewZ = z
	end
end

return SectorMover
