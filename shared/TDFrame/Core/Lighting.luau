--!native
-- Lighting: shared brightness math used by both the FP raycaster (FPRenderer) and the top-down
-- renderers (TilemapRenderer / ObjectRenderer). Keeping computeBrightness in one place guarantees
-- both views produce identical brightness values for the same LightingConfig, so switching between
-- views has no jarring brightness shift.
--
-- NOTE: FPRenderer keeps its OWN module-local copy of flashlightTerm for its per-pixel hot loops
-- (walls/surfaces/sprites) so that path takes no cross-module call overhead. The copy here is only
-- used by computeBrightness (called per-column / per-sprite, not per-pixel). The two flashlightTerm
-- definitions are intentionally identical — keep them in sync.

local Lighting = {}

-- Must match RaycastEngine / FPRenderer.
Lighting.MAX_DIST  = 20    -- tile units beyond which surfaces darken to black (distance fog)
Lighting.SIDE_DARK = 0.7   -- brightness multiplier for FP Y-axis wall faces (side=1); FP-only
Lighting.TILE_SIZE = 16    -- world pixels per tile
-- When lighting is DISABLED, the FP view is otherwise flat full-bright, but the extreme-distance
-- floor/ceiling near the horizon aliases into "weird texture". This is the fade width (tiles) over
-- which the disabled FP view fogs to black just before MAX_DIST, so the horizon reads as black.
-- Smaller = brighter for longer / sharper cutoff; larger = more distance dimming. Top-down ignores it.
Lighting.FAR_FADE  = 5
-- Emitter lightmap resolution: cells PER TILE. 1 = one cell per 16px tile; higher = finer grid =
-- smoother light gradients (less faceting between cell centers) at res² memory / per-frame bake cost.
Lighting.LIGHTMAP_RES = 4

local MAX_DIST  = Lighting.MAX_DIST
local SIDE_DARK  = Lighting.SIDE_DARK
local TILE_SIZE = Lighting.TILE_SIZE
local FAR_FADE  = Lighting.FAR_FADE
local LIGHTMAP_RES = Lighting.LIGHTMAP_RES

-- Radial angular taper for the "flashlight" mode, evaluated in SQUARED angle-space so the
-- per-pixel hot loops stay sqrt-free. relH2/relV2 are the squared horizontal/vertical view-relative
-- angles of the shaded point (their sum is theta^2, the squared angle off the beam axis).
--   theta <= coneAngle              -> 1.0        (full brightness inside the pool)
--   coneAngle < theta <= +coneEdge  -> linear-ish taper across the soft rim
--   else                            -> 0
-- The taper is linear in theta^2 rather than theta; the difference across the thin rim is not
-- perceptible and it avoids a per-pixel sqrt. coneEdge <= 0 degrades to a hard cutoff.
local function flashlightTerm(relH2, relV2, coneAngle, coneEdge)
	local theta2 = relH2 + relV2
	local inner2 = coneAngle * coneAngle
	local outer  = coneAngle + coneEdge
	local outer2 = outer * outer
	if theta2 <= inner2 then
		return 1.0
	elseif theta2 >= outer2 or outer2 <= inner2 then
		return 0.0
	else
		return (outer2 - theta2) / (outer2 - inner2)
	end
end
Lighting.flashlightTerm = flashlightTerm

-- Returns a brightness scalar [0, 1] combining ambient, distance fog, and player light.
-- px, py: player world position in pixels
-- wx, wy: world position of the surface point being shaded, in TILE UNITS
-- dist: distance from player to surface, in tile units (FP passes perpendicular ray distance;
--       top-down passes euclidean player→tile/sprite distance)
-- side: 0 or 1 (wall face vs side; 1 applies SIDE_DARK — FP walls only, top-down always passes 0)
-- angle: player view/facing angle in radians (used for cone/flashlight modes)
-- cfg: the resolved lighting config table (ambientLight/roomAmbient + playerLight)
-- tileAmbient: per-tile ambient override (nil = use room/global default)
-- Note: "flashlight" here reduces to horizontal beam gating (relV=0). In FP that shades whole
-- sprites; in top-down it is the flashlight's wedge approximation. FP walls/floors/ceilings do their
-- own per-pixel round-beam shading and do NOT call this in flashlight mode.
local function computeBrightness(px, py, wx, wy, dist, side, angle, cfg, tileAmbient)
	-- Master disable: flat full-bright, except a short fog-to-black over the last FAR_FADE tiles up to
	-- MAX_DIST so the FP horizon (extreme-distance floor/ceiling) reads as black rather than aliased
	-- texture. b = 1.0 until (MAX_DIST − FAR_FADE), fading to 0 at MAX_DIST and beyond. No side shade,
	-- no player light, per-tile overrides ignored. Top-down callers short-circuit before reaching this.
	if cfg.enabled == false then
		return math.clamp((MAX_DIST - dist) / FAR_FADE, 0, 1)
	end

	-- Ambient: per-tile override wins, else resolved room/global default.
	local ambient = tileAmbient or (cfg.roomAmbient or cfg.ambientLight or 1.0)
	-- Distance fog.
	local fog = math.clamp(1 - dist / MAX_DIST, 0, 1)
	-- Side shading (Y-axis faces are dimmer).
	local shade = if side == 1 then SIDE_DARK else 1.0

	-- Player-attached dynamic light (additive on top of ambient×fog).
	local pl = cfg.playerLight
	local plContrib = 0
	if pl and pl.enabled then
		-- Distance from player to world point (tile units).
		local posX = px / TILE_SIZE
		local posY = py / TILE_SIZE
		local dx = wx - posX
		local dy = wy - posY
		local plDist = math.sqrt(dx*dx + dy*dy)
		local falloff = math.clamp(1 - plDist / pl.radius, 0, 1)
		falloff = falloff * falloff  -- quadratic falloff for more natural feel

		if pl.mode == "cone" then
			-- Angle from player to world point.
			local toPoint = math.atan2(dy, dx)
			-- Relative angle vs player view direction, wrapped to [-pi, pi].
			local rel = ((toPoint - angle) + math.pi) % (2 * math.pi) - math.pi
			local absRel = math.abs(rel)
			-- Inside cone: full contribution. Edge zone: linear taper. Outside: zero.
			local angleTerm
			if absRel <= pl.coneAngle then
				angleTerm = 1.0
			elseif absRel <= pl.coneAngle + pl.coneEdge then
				angleTerm = 1 - (absRel - pl.coneAngle) / pl.coneEdge
			else
				angleTerm = 0
			end
			falloff = falloff * angleTerm
		elseif pl.mode == "flashlight" then
			-- Horizontal beam gating only (relV=0): the round beam's cross-section at the
			-- shaded point's height. Used for whole-sprite shading and the top-down wedge; the
			-- view-relative world angle equals the screen-column angle walls/floors use.
			local toPoint = math.atan2(dy, dx)
			local rel = ((toPoint - angle) + math.pi) % (2 * math.pi) - math.pi
			falloff = falloff * flashlightTerm(rel * rel, 0, pl.coneAngle, pl.coneEdge)
		end

		plContrib = falloff * pl.intensity
	end

	return math.clamp(ambient * fog * shade + plContrib, 0, 1)
end
Lighting.computeBrightness = computeBrightness

-- ============================================================
-- Static emitters (room-authored torches / lamps / glowing objects)
-- ============================================================
-- An emitter is a fixed world light source that adds brightness independently of the player and of
-- the player-distance fog (a torch across the room glows regardless of where the player stands). Its
-- contribution is ADDITIVE on top of whatever a renderer already computed: b = clamp(b + contrib, 0, 1).
--
-- Because emitters don't move, the contribution over world space is static and is baked once per room
-- load into a per-tile scalar lightmap (bakeEmitters), then sampled bilinearly at runtime
-- (sampleEmitters) — so per-frame cost is one lookup per pixel regardless of emitter count.

-- emitterContrib: additive light [0, 1] from one emitter at world (ex, ey) onto world point (wx, wy),
-- all in TILE UNITS. World-space (euclidean distance + atan2 cone), so the same primitive can later be
-- evaluated LIVE per-frame for moving emitters (e.g. remote-player flashlights) — not just baked.
-- Falloff mirrors the player light (quadratic) for visual consistency; mode "cone" applies the same
-- angular taper computeBrightness uses (facing/coneAngle/coneEdge in radians). "radial" ignores angle.
local function emitterContrib(ex, ey, wx, wy, radius, intensity, mode, facing, coneAngle, coneEdge)
	local dx = wx - ex
	local dy = wy - ey
	local d2 = dx * dx + dy * dy
	-- Early-out: beyond the radius the contribution is 0. Skips the sqrt/atan2 for the many
	-- out-of-range tiles in the per-frame dynamic accumulation (identical result for the static bake).
	if d2 >= radius * radius then return 0 end
	local d = math.sqrt(d2)
	local falloff = math.clamp(1 - d / radius, 0, 1)
	falloff = falloff * falloff
	if mode == "cone" then
		local toPoint = math.atan2(dy, dx)
		local rel = ((toPoint - facing) + math.pi) % (2 * math.pi) - math.pi
		local absRel = math.abs(rel)
		local angleTerm
		if absRel <= coneAngle then
			angleTerm = 1.0
		elseif absRel <= coneAngle + coneEdge then
			-- Smoothstep across the rim (t*t*(3-2t)) instead of a linear ramp, for a soft beam edge.
			local t = 1 - (absRel - coneAngle) / coneEdge  -- 1 at the inner edge → 0 at the outer edge
			angleTerm = t * t * (3 - 2 * t)
		else
			angleTerm = 0
		end
		falloff = falloff * angleTerm
	end
	return falloff * intensity
end
Lighting.emitterContrib = emitterContrib

-- newLightmap: allocate a zeroed emitter lightmap for a room at LIGHTMAP_RES cells per tile. Returns
-- { rows, cols, res, data } where rows/cols are CELL counts (roomRows*res, roomCols*res) and data is a
-- zero-initialized f32 BUFFER, 4 bytes per cell, cell (r,c) at byte offset ((r-1)*cols + (c-1)) * 4.
-- Cell (r,c) center is tile-unit ((c-0.5)/res, (r-0.5)/res). A buffer (not a Lua number array) because
-- the per-pixel sampling loops read it with buffer.readf32 — a native fastcall, much cheaper than boxed
-- table indexing — and it's ~8-16x smaller in memory.
local function newLightmap(roomData)
	local res  = LIGHTMAP_RES
	local cols = roomData.cols * res
	local rows = roomData.rows * res
	return { rows = rows, cols = cols, res = res, data = buffer.create(rows * cols * 4) }
end
Lighting.newLightmap = newLightmap

-- accumulateEmitters: fill outMap.data with, per CELL, clamp((baseline at that cell or 0) + Σ emitter
-- contributions). `prepared` is an array of emitters already in TILE UNITS
-- ({ex, ey, radius, intensity, mode, facing, coneAngle, coneEdge}). baselineMap (or nil, same dims as
-- outMap) supplies a per-cell starting value — used to layer moving DYNAMIC emitters on top of the
-- STATIC baked map each frame without re-baking statics. outMap is a caller-provided lightmap (from
-- newLightmap) so the per-frame path reuses one allocation. Returns outMap.
local function accumulateEmitters(prepared, baselineMap, outMap)
	local cols   = outMap.cols
	local rows   = outMap.rows
	local res    = outMap.res or 1
	local invRes = 1 / res
	local outData  = outMap.data
	local baseData = baselineMap and baselineMap.data

	-- Start from the baseline (or darkness) at memcpy speed, then add each emitter only over
	-- its radius bounding box. The previous whole-map scan was O(rows x cols x emitters) in
	-- interpreted Luau — ~6ms/frame per remote-player flashlight in production — and almost
	-- every cell of it lies outside the beam radius where the contribution is exactly 0.
	-- Clamping incrementally per emitter is identical to the old single post-sum clamp:
	-- contributions are non-negative and the baked baseline is already clamped to <= 1.
	if baseData then
		buffer.copy(outData, 0, baseData)
	else
		buffer.fill(outData, 0, 0, rows * cols * 4)
	end

	for _, e in ipairs(prepared) do
		-- Cell (r, c) center is tile-unit ((c - 0.5) / res, (r - 0.5) / res); cover every
		-- cell whose center can be within e.radius of the emitter.
		local r0 = math.max(1,    math.ceil( (e.ey - e.radius) * res + 0.5))
		local r1 = math.min(rows, math.floor((e.ey + e.radius) * res + 0.5))
		local c0 = math.max(1,    math.ceil( (e.ex - e.radius) * res + 0.5))
		local c1 = math.min(cols, math.floor((e.ex + e.radius) * res + 0.5))
		for r = r0, r1 do
			local wy = (r - 0.5) * invRes
			local rowOff = (r - 1) * cols
			for c = c0, c1 do
				local wx = (c - 0.5) * invRes
				local contrib = emitterContrib(
					e.ex, e.ey, wx, wy,
					e.radius, e.intensity, e.mode, e.facing, e.coneAngle, e.coneEdge
				)
				if contrib > 0 then
					local off = (rowOff + c - 1) * 4  -- byte offset in the f32 buffer
					local v = buffer.readf32(outData, off) + contrib
					if v > 1 then v = 1 end
					buffer.writef32(outData, off, v)
				end
			end
		end
	end
	return outMap
end
Lighting.accumulateEmitters = accumulateEmitters

-- bakeEmitters: precompute a lightmap (newLightmap, LIGHTMAP_RES cells/tile) of accumulated STATIC
-- emitter contribution for a room. Returns nil when the room has no emitters (callers then skip sampling
-- entirely — zero cost for rooms without emitters). Emitter positions in roomData are in pixels (like
-- spawnX/objects/exits) and are converted to tile units here. Thin wrapper over accumulateEmitters
-- (no baseline, fresh buffer).
local function bakeEmitters(roomData)
	local emitters = roomData.emitters
	if not emitters or #emitters == 0 then
		return nil
	end
	local tileSize = roomData.tileSize or TILE_SIZE

	-- Precompute emitter positions in tile units once (loop below reuses them per cell).
	local prepared = table.create(#emitters)
	for i, e in ipairs(emitters) do
		prepared[i] = {
			ex        = e.x / tileSize,
			ey        = e.y / tileSize,
			radius    = e.radius or 6,
			intensity = e.intensity or 1.0,
			mode      = e.mode or "radial",
			facing    = e.facing or 0,
			coneAngle = e.coneAngle or 0,
			coneEdge  = e.coneEdge or 0,
		}
	end

	return accumulateEmitters(prepared, nil, newLightmap(roomData))
end
Lighting.bakeEmitters = bakeEmitters

-- sampleEmitters: bilinear sample of a baked lightmap at world point (wx, wy) in TILE UNITS.
-- Cell (r,c)'s value is anchored at its center (tile-unit (c-0.5)/res), so `wx*res + 0.5` turns world
-- tile-unit coords into fractional cell coords whose integer parts index cell centers. Corners are
-- clamped to the grid so points outside the room (or in the outer half-cell) reuse the edge value.
-- Returns 0 for a nil map. Kept as a shared primitive; FPRenderer holds a local copy for its per-pixel
-- hot loops (see the note there) — keep the two in sync.
local function sampleEmitters(map, wx, wy)
	if not map then return 0 end
	local cols = map.cols
	local rows = map.rows
	local res  = map.res or 1
	local data = map.data
	local fx = wx * res + 0.5
	local fy = wy * res + 0.5
	local c0 = math.floor(fx)
	local r0 = math.floor(fy)
	local tx = fx - c0
	local ty = fy - r0
	local c0c = math.clamp(c0,     1, cols)
	local c1c = math.clamp(c0 + 1, 1, cols)
	local r0c = math.clamp(r0,     1, rows)
	local r1c = math.clamp(r0 + 1, 1, rows)
	-- Byte offsets into the f32 buffer: cell (r,c) lives at ((r-1)*cols + (c-1)) * 4.
	-- The -1 for the column term is folded into o0/o1 so each read is o + c*4.
	local o0 = ((r0c - 1) * cols - 1) * 4
	local o1 = ((r1c - 1) * cols - 1) * 4
	local v00 = buffer.readf32(data, o0 + c0c * 4)
	local v10 = buffer.readf32(data, o0 + c1c * 4)
	local v01 = buffer.readf32(data, o1 + c0c * 4)
	local v11 = buffer.readf32(data, o1 + c1c * 4)
	local top = v00 + (v10 - v00) * tx
	local bot = v01 + (v11 - v01) * tx
	return top + (bot - top) * ty
end
Lighting.sampleEmitters = sampleEmitters

return Lighting
