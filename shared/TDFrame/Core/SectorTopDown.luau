--!native
-- SectorTopDown: the 2-D top-down presentation of a sector map — the other half
-- of the framework's signature 2-D <-> first-person switch. Deliberately
-- reproduces the old tile game's look (16 px world, zoom-scrolled camera,
-- bottom-anchored Y-sorted sprites, the shared player walk-cycle sheet) on top
-- of sector maps and the SHARED SectorMover position, so switching views never
-- moves the player.
--
-- World visual: the whole map rasterized ONCE per load into EditableImage
-- slices (the 1024 px per-dimension EditableImage cap forces slicing) parented
-- to a zoom-scaled scrolling container — the same container/camera math the
-- old CameraController used. Rasterization walks each sector's sweep
-- trapezoids (SectorGeometry.Trapezoids — no per-pixel point-in-sector),
-- sampling the sector's floor texture tiled once per 16 px tile and shaded
-- subtly by floor height so stairs and pits read in 2-D. Pixels in no sector
-- (solid regions, pillar interiors, the outside) fill with the map's wall
-- texture, which is what the old tile walls looked like from above.
--
-- Textures load via CreateEditableImageAsync (owned-asset rule, same as the
-- old engine); a failed fetch falls back to flat colors, never a blank map.
local AssetService = game:GetService("AssetService")

local SectorGeometry   = require(script.Parent.SectorGeometry)
local Tileset          = require(script.Parent.Tileset)
local PlayerAnimations = require(script.Parent.Parent.Player.PlayerAnimations)
local RenderSettings   = require(script.Parent.Parent.Config.RenderSettings)

local SectorTopDown = {}
SectorTopDown.__index = SectorTopDown

local TILE_PX    = 16    -- world px per tile (texture repeat period)
local SLICE_MAX  = 1024  -- EditableImage per-dimension cap
local CANVAS_W   = 960   -- canvas coordinate space (16:9, matches Renderer)
local CANVAS_H   = 540
local CAM_LERP   = 8     -- camera exponential follow rate (old CameraController)
local PLAYER_PX  = 32    -- player sprite display size (old 2-tile footprint)
local PLAYER_Z   = 10    -- old ZIndex convention: player above Y-sorted sprites' base
local SPRITE_Z   = 5     -- sprite base ZIndex; + world row for Y-sorting
local DECAL_Z    = 2     -- above the world raster (1), below sprites/player (5+)
local TOPDOWN_RESAMPLE = if RenderSettings.topDownPixelated
	then Enum.ResamplerMode.Pixelated
	else Enum.ResamplerMode.Default
-- Floor-height shade ramp: lowest floor 0.75, highest 1.0 — subtle enough to
-- keep the flat-2D look, strong enough that steps read. (New vs the old game,
-- which had no heights to show.)
-- Floor shade range now lives in Config/LightingConfig.sectorShading and is
-- resolved by SectorGeometry.FloorShade, shared with the 3-D mesh builder.
-- SectorGeometry keeps the same 0.75/1.0 as its fallback, so a caller that
-- never calls SetLighting renders exactly as it always did.

local FALLBACK_FLOOR = Color3.fromRGB(40, 40, 46)
local FALLBACK_WALL  = Color3.fromRGB(150, 150, 160)

-- Darkness overlay resolution: a viewport-sized light field, alpha = 1 - b, so
-- source-over compositing multiplies everything beneath by the brightness.
-- Same technique (and resolution) as the old engine's overlay pass.
local OV_W, OV_H  = 240, 135
local OV_STRIDE   = 4  -- exact lighting eval every 4th pixel, lerped between

function SectorTopDown.new(canvas)
	local container = Instance.new("Frame")
	container.Name                   = "TopDownWorld"
	container.BackgroundTransparency = 1
	container.BorderSizePixel        = 0
	container.Visible                = false
	container.Parent                 = canvas

	-- Darkness overlay: fixed to the viewport (canvas), ABOVE the scrolling
	-- world container (ZIndex 1) and its sprites, below pause/title (85+).
	local ovImg = AssetService:CreateEditableImage({ Size = Vector2.new(OV_W, OV_H) })
	local ovLabel = Instance.new("ImageLabel")
	ovLabel.Name                   = "DarknessOverlay"
	ovLabel.Size                   = UDim2.fromScale(1, 1)
	ovLabel.BackgroundTransparency = 1
	ovLabel.ScaleType              = Enum.ScaleType.Stretch
	ovLabel.ZIndex                 = 40
	ovLabel.Visible                = false
	ovLabel.ImageContent           = Content.fromObject(ovImg)
	ovLabel.Parent                 = canvas

	return setmetatable({
		_canvas    = canvas,
		_container = container,
		_map       = nil,
		_zoom      = 2,
		_camX      = 0,  -- world px of the viewport's top-left corner
		_camY      = 0,
		_slices    = {},  -- EditableImages + labels for the world raster
		_spriteSlots = {},  -- state.id -> ImageLabel
		_decalSlots  = {},  -- decal._docId -> ImageLabel (floor/ceiling only; static per map, built once in LoadMap)
		_player      = nil, -- the local player's ImageLabel
		_animTimer   = 0,
		_gen         = 0,   -- LoadMap generation guard for the async raster
		_ovImg     = ovImg,
		_ovLabel   = ovLabel,
		_ovBuf     = buffer.create(OV_W * OV_H * 4),
		_ovScratch = table.create(math.floor((OV_W - 1) / OV_STRIDE) + 2, 0),
		_lightCfg  = nil,  -- SetLighting; nil = no overlay (full bright)
		_emitters  = nil,  -- prepared { x, y, radiusPx, intensity } list
		_texCache   = {},  -- session-scoped (survives LoadMap) — see buildRaster's note
		_shadeCache = {},  -- session-scoped (survives LoadMap) — see buildRaster's note
	}, SectorTopDown)
end

-- Lighting inputs for the darkness overlay: the live config table (ambient +
-- playerLight; the 2-D player light renders as a radial pool regardless of the
-- FP beam mode) and the map's emitters as { x, y, radiusPx, intensity }.
function SectorTopDown:SetLighting(cfg, emitters)
	self._lightCfg = cfg
	self._emitters = if emitters and #emitters > 0 then emitters else nil
end

-- Fetches one texture as a raw RGBA buffer {buf, w, h}; nil on failure.
local function fetchTexture(texId)
	if not texId then return nil end
	local ok, result = pcall(function()
		return AssetService:CreateEditableImageAsync(texId)
	end)
	if not ok then
		warn("[SectorTopDown] texture fetch failed: " .. tostring(texId))
		return nil
	end
	local size = result.Size
	local buf = result:ReadPixelsBuffer(Vector2.new(0, 0), size)
	result:Destroy()
	return { buf = buf, w = size.X, h = size.Y }
end

-- Pre-shaded copy of a texture (per-channel multiply once, so the raster loop
-- is a bare readu32/writeu32 per pixel). Cached per (texture, shade byte).
-- `keepAlpha` preserves the source's alpha channel instead of forcing every
-- pixel opaque. Base surfaces (void fill, sector floors) deliberately force
-- opacity — they are the bottom of the stack and a hole in them would expose
-- raw buffer garbage. TILE ATLASES must not: a cliff edge, corner or side
-- block is authored with transparent margin, and forcing alpha 255 turns that
-- margin into solid BLACK (a fully transparent texel is normally RGB 0,0,0),
-- which is exactly what it looked like before this flag existed.
local function shadedCopy(tex, shade, cache, keepAlpha)
	local key = tostring(tex) .. ":" .. math.floor(shade * 255) .. (keepAlpha and ":a" or "")
	local hit = cache[key]
	if hit then return hit end
	local n = tex.w * tex.h
	local out = buffer.create(n * 4)
	for i = 0, n - 1 do
		local o = i * 4
		buffer.writeu8(out, o,     math.floor(buffer.readu8(tex.buf, o)     * shade))
		buffer.writeu8(out, o + 1, math.floor(buffer.readu8(tex.buf, o + 1) * shade))
		buffer.writeu8(out, o + 2, math.floor(buffer.readu8(tex.buf, o + 2) * shade))
		buffer.writeu8(out, o + 3, if keepAlpha then buffer.readu8(tex.buf, o + 3) else 255)
	end
	local entry = { buf = out, w = tex.w, h = tex.h }
	cache[key] = entry
	return entry
end

-- Source-over blend of one PARTIALLY transparent texel onto the destination.
-- Only the 0 < a < 255 case: both extremes are overwhelmingly the common ones
-- and stay a single inline read/write at each call site, so the per-pixel hot
-- path keeps its cost. Shared so the clipped and unclipped tile passes cannot
-- drift apart on how a tile's soft edge composites.
local function blendTexel(dst, dO, src, so, a)
	local ia = 255 - a
	buffer.writeu8(dst, dO,
		(buffer.readu8(src, so) * a + buffer.readu8(dst, dO) * ia) // 255)
	buffer.writeu8(dst, dO + 1,
		(buffer.readu8(src, so + 1) * a + buffer.readu8(dst, dO + 1) * ia) // 255)
	buffer.writeu8(dst, dO + 2,
		(buffer.readu8(src, so + 2) * a + buffer.readu8(dst, dO + 2) * ia) // 255)
end

-- Blits `src` (a tileSource result) into `buf` over the world-space cell
-- rect [cellX0,cellX0+cellW) x [cellY0,cellY0+cellH), already clipped to
-- this slice's [pxA,pxB] x [pyA,pyB]. Same three-way alpha split (opaque
-- overwrite / blended / untouched) as every other blit in this file, pulled
-- out specifically so the loose-cell (unclipped) pass's background AND
-- foreground blits share one implementation instead of duplicating the
-- per-pixel loop a third time.
local function blitCellTexture(buf, w, x0, y0, cellX0, cellY0, cellW, cellH, pxA, pxB, pyA, pyB, src)
	local kx, ky = src.tw / cellW, src.th / cellH
	for py = pyA, pyB do
		local vy = math.floor(((y0 + py) - cellY0) * ky)
		if vy >= src.th then vy = src.th - 1 end
		local srcRow = (src.ry + vy) * src.w
		local rowOff = py * w * 4
		for px = pxA, pxB do
			local u = math.floor(((x0 + px) - cellX0) * kx)
			if u >= src.tw then u = src.tw - 1 end
			local so = (srcRow + src.rx + u) * 4
			local a = buffer.readu8(src.buf, so + 3)
			local dO = rowOff + px * 4
			if a == 255 then
				buffer.writeu32(buf, dO, buffer.readu32(src.buf, so))
			elseif a > 0 then
				blendTexel(buf, dO, src.buf, so, a)
			end
		end
	end
end

-- Solid-color pseudo-texture for fetch failures.
local function solidTexture(color)
	local buf = buffer.create(4)
	buffer.writeu8(buf, 0, math.floor(color.R * 255))
	buffer.writeu8(buf, 1, math.floor(color.G * 255))
	buffer.writeu8(buf, 2, math.floor(color.B * 255))
	buffer.writeu8(buf, 3, 255)
	return { buf = buf, w = 1, h = 1 }
end

-- SectorTopDown's own coordinate-frame bounds: map.bounds (sector LINEDEF
-- geometry only — see SectorMap.luau) expanded to cover every UNCLIPPED
-- floor cell's full extent. Unclipped cells are deliberately painted outside
-- their sector (window ledges, overhangs, decorative borders — see the
-- surface-painting docs), so if this view's container/slice grid stayed
-- sized to map.bounds, those cells would fall entirely outside the raster's
-- own coordinate space: not drawn wrong, never drawn at all, leaving flat
-- black wherever nothing else is behind the canvas. Deliberately NOT applied
-- to map.bounds itself — the blockmap, collision, the native 3-D world and
-- the minimap all key off that, and none of them should grow because of a
-- purely 2-D decorative tile.
local function computeRasterBounds(map)
	local b = map.bounds
	local minX, minY, maxX, maxY = b.Min.X, b.Min.Y, b.Max.X, b.Max.Y
	local painted = map.data.surfaceTiles and map.data.surfaceTiles.floor
	if painted then
		for _, rec in ipairs(painted) do
			if rec.unclipped then
				local set = Tileset.Get(rec.set)
				if set then
					local cw, ch = Tileset.CellSize(set)
					local x0, y0 = rec.cx * cw, rec.cy * ch
					local x1, y1 = x0 + cw, y0 + ch
					if x0 < minX then minX = x0 end
					if y0 < minY then minY = y0 end
					if x1 > maxX then maxX = x1 end
					if y1 > maxY then maxY = y1 end
				end
			end
		end
	end
	return Rect.new(minX, minY, maxX, maxY)
end

-- Converts a world-space CENTER point — what the player follows, what a
-- CameraDirector world-point target is authored in, what map.data.spawnX/Y
-- and camDefaultX/Y mean — into the viewport's top-left corner in
-- self._camX/_camY space. Shared by the initial LoadMap snap, ordinary
-- per-frame follow, and SetCameraOverride, so a CameraDirector override
-- can't drift from what "centered on this point" means anywhere else in
-- this file — the bug this fixed: SetCameraOverride used to take its x,y
-- AS self._camX/_camY directly (a top-left corner), while CameraDirector's
-- PanTo targets are authored as plain world points (the camcue's own
-- x,y) — so a pan landed with the TARGET pinned to the screen's top-left
-- corner instead of centered, correct-by-luck only in FP, where the camera
-- position genuinely IS the eye's world point with no such conversion.
local function clampToViewport(bounds, zoom, centerX, centerY)
	local viewW = CANVAS_W / zoom
	local viewH = CANVAS_H / zoom
	local camX = math.clamp(centerX - viewW / 2, bounds.Min.X, math.max(bounds.Min.X, bounds.Max.X - viewW))
	local camY = math.clamp(centerY - viewH / 2, bounds.Min.Y, math.max(bounds.Min.Y, bounds.Max.Y - viewH))
	return camX, camY
end

-- Rasterizes the map into EditableImage slices inside the container. Runs in
-- the caller's (spawned) thread; `gen` guards against a map switch mid-build.
local function buildRaster(self, map, gen)
	local bounds = self._bounds
	local minX, minY = bounds.Min.X, bounds.Min.Y
	local mapW = bounds.Max.X - minX
	local mapH = bounds.Max.Y - minY

	-- Texture set: per-sector floors + the void/wall fill (first one-sided
	-- sidedef's texture — the dominant wall look of the map). texCache lives
	-- on self (session-scoped, not call-local): repeated commits during one
	-- editing session reuse already-decoded textures instead of re-fetching
	-- from AssetService on every recompile. A texture already seen for any
	-- map this session stays warm; it's keyed by texture id, so this is safe
	-- across map switches too.
	local texCache = self._texCache
	local function textureFor(texId, fallback)
		if texId and texCache[texId] == nil then
			texCache[texId] = fetchTexture(texId) or false
		end
		local t = texId and texCache[texId]
		return t or fallback
	end
	local wallTexId = nil
	for _, L in ipairs(map.lines) do
		if not L.twoSided then
			wallTexId = map.sidedefs[L.front].midTex
			if wallTexId then break end
		end
	end
	local fallbackWall  = solidTexture(FALLBACK_WALL)
	local fallbackFloor = solidTexture(FALLBACK_FLOOR)
	local voidTex = textureFor(wallTexId, fallbackWall)

	-- Painted surface tiles, bucketed once per raster build into
	-- tileGroups[compiledSectorIndex] = { group, ... }. Grouped by (sector,
	-- tileset) rather than one flat grid because cell size is a per-TILESET
	-- property: a 16px floor set and a 32px rug set in the same sector need
	-- independent grids. Groups are sorted by tileset name so two sets
	-- overlapping the same pixel layer deterministically instead of by
	-- pairs() order. Cells are indexed rows-then-columns to match the
	-- scanline walk below.
	--
	-- UNCLIPPED cells are pulled OUT into a flat list instead: the clipped path
	-- rides the sector's own scanline span, which by construction can never
	-- reach a pixel outside the sector — exactly what an unclipped cell needs.
	-- They get their own pass after every sector is drawn (see below).
	local tileGroups = {}
	local looseCells = {}
	do
		local painted = map.data.surfaceTiles and map.data.surfaceTiles.floor
		if painted then
			local bySector = {}
			local looseGroups = {}
			for _, rec in ipairs(painted) do
				local set = Tileset.Get(rec.set)
				-- sectorIndex is resolved at Compile time (SectorDocument's
				-- surfaceTilesPayload); a cell whose tileset was deleted from
				-- the config is skipped rather than crashing the raster.
				if rec.sectorIndex and set then
					if rec.unclipped then
						local grp = looseGroups[rec.set]
						if not grp then
							local cw, ch = Tileset.CellSize(set)
							grp = { setName = rec.set, set = set, cellW = cw, cellH = ch }
							looseGroups[rec.set] = grp
						end
						looseCells[#looseCells + 1] = { rec = rec, grp = grp }
					else
						local per = bySector[rec.sectorIndex]
						if not per then
							per = {}
							bySector[rec.sectorIndex] = per
						end
						local grp = per[rec.set]
						if not grp then
							local cw, ch = Tileset.CellSize(set)  -- WORLD px, not atlas px
							grp = { setName = rec.set, set = set, cellW = cw, cellH = ch, rows = {} }
							per[rec.set] = grp
						end
						local row = grp.rows[rec.cy]
						if not row then
							row = {}
							grp.rows[rec.cy] = row
						end
						row[rec.cx] = rec
					end
				end
			end
			for si, per in pairs(bySector) do
				local list = {}
				for _, grp in pairs(per) do
					list[#list + 1] = grp
				end
				table.sort(list, function(a, b) return a.setName < b.setName end)
				tileGroups[si] = list
			end
			-- Tileset name first for the same reason the clipped groups sort by
			-- it — two sets overlapping the same pixel must layer the same way
			-- every build, not in pairs() order.
			table.sort(looseCells, function(a, b)
				if a.grp.setName ~= b.grp.setName then return a.grp.setName < b.grp.setName end
				if a.rec.cy ~= b.rec.cy then return a.rec.cy < b.rec.cy end
				return a.rec.cx < b.rec.cx
			end)
		end
	end

	-- The shaded atlas for a painted cell plus that tile's pixel rect within
	-- it, or nil when the art can't be resolved. Atlases run through the SAME
	-- shadedCopy height-ramp x light multiply that sector floors use, so a
	-- painted floor reads at the same brightness as the bare floor beside it
	-- and the height ramp keeps conveying depth.
	local placeholderCache = {}
	local function tileSource(grp, rec, shade)
		local set = grp.set
		if Tileset.IsPlaceholder(set) then
			-- No artwork yet: a flat shaded swatch. An explicit color (from
			-- Tileset.FromColor) wins; otherwise hashed from the tile key so it
			-- matches what the palette and the editor overlay show for the same
			-- tile. A 1x1 source samples correctly through the same math as a
			-- real atlas rect.
			--
			-- Cached by rec.set AND rec.tile: rec.set alone isn't enough (a real
			-- placeholder tileset's tiles still vary by rec.tile), and rec.tile
			-- alone isn't enough either — every color tileset's only tile key is
			-- Tileset.TEXTURE_TILE_KEY ("whole"), the SAME string for every
			-- color, so a cache keyed on rec.tile alone would let a second color
			-- painted at the same shade silently reuse the FIRST color's cached
			-- swatch (confirmed: this was a real bug in an earlier draft of this
			-- fix, caught by design review before shipping).
			local key = rec.set .. ":" .. rec.tile .. ":" .. math.floor(shade * 255)
			local hit = placeholderCache[key]
			if not hit then
				local r, g, b
				if set.colorR then
					r, g, b = set.colorR, set.colorG, set.colorB
				else
					local hh, ss, vv = Tileset.PlaceholderHSV(rec.tile)
					local c = Color3.fromHSV(hh, ss, vv)
					r, g, b = c.R, c.G, c.B
				end
				hit = solidTexture(Color3.new(
					math.clamp(r * shade, 0, 1),
					math.clamp(g * shade, 0, 1),
					math.clamp(b * shade, 0, 1)))
				hit.rx, hit.ry, hit.tw, hit.th = 0, 0, 1, 1
				placeholderCache[key] = hit
			end
			return hit
		end
		local atlas = textureFor(set.image, nil)
		if not atlas then return nil end
		local rx, ry, tw, th = Tileset.PixelRect(set, rec.tile)
		if not rx then return nil end
		-- self._shadeCache directly, NOT the `shadeCache` local — that local is
		-- declared further down, so referencing it here would silently resolve
		-- to a nil global and fail the moment a real (non-placeholder) atlas is
		-- painted. Same table either way.
		local shaded = shadedCopy(atlas, shade, self._shadeCache, true)
		-- Rescale the configured grid onto the DECODED image size: the tile
		-- grid is authored against imageW/imageH, and an atlas re-exported at a
		-- different resolution must still address the right sub-rectangle.
		local kx, ky = shaded.w / set.imageW, shaded.h / set.imageH
		return {
			buf = shaded.buf, w = shaded.w, h = shaded.h,
			rx = math.floor(rx * kx), ry = math.floor(ry * ky),
			tw = math.max(1, math.floor(tw * kx)), th = math.max(1, math.floor(th * ky)),
		}
	end

	-- Floor shading, from LightingConfig via SetLighting — the SAME helper the
	-- 3-D mesh builder uses, so the two views can't drift apart on how bright a
	-- given floor is (they did before this was shared: the raster ramped by
	-- height while the mesh applied the sector's `light` alone).
	local shadeFor = SectorGeometry.FloorShade(map, self._lightCfg)

	-- Also session-scoped (on self, not call-local): keyed by (texture,
	-- quantized shade byte), a pure function of those two things regardless
	-- of which map's floor range produced that shade value, so reuse across
	-- maps/recompiles is safe as well as fast.
	local shadeCache = self._shadeCache
	if gen ~= self._gen then return end

	-- Slice grid over the map rect.
	local sliceCols = math.ceil(mapW / SLICE_MAX)
	local sliceRows = math.ceil(mapH / SLICE_MAX)
	for sr = 0, sliceRows - 1 do
		for sc = 0, sliceCols - 1 do
			local x0 = minX + sc * SLICE_MAX          -- world px, inclusive
			local y0 = minY + sr * SLICE_MAX
			local w  = math.min(SLICE_MAX, minX + mapW - x0)
			local h  = math.min(SLICE_MAX, minY + mapH - y0)
			local buf = buffer.create(w * h * 4)

			-- Void base: wall texture tiled across the WHOLE slice (including
			-- the expansion strip added purely so unclipped tiles have
			-- somewhere to render — see computeRasterBounds). REVERTED the
			-- map.bounds-only clip tried here 2026-08-19: it made any GAP
			-- between scattered/sparse unclipped tiles (not a solid fill)
			-- show pure black instead of a consistent void backdrop, which
			-- broke more than it fixed. See surface-painting-system memory
			-- for the full back-and-forth before reaching for this again.
			do
				local t = voidTex
				local sx = t.w / TILE_PX
				local sy = t.h / TILE_PX
				for py = 0, h - 1 do
					local ty = math.floor(((y0 + py) % TILE_PX) * sy) % t.h
					local rowOff = py * w * 4
					local texRow = ty * t.w
					for px = 0, w - 1 do
						local tx = math.floor(((x0 + px) % TILE_PX) * sx) % t.w
						buffer.writeu32(buf, rowOff + px * 4,
							buffer.readu32(t.buf, (texRow + tx) * 4))
					end
				end
			end

			-- Sector floors: sweep trapezoids, clipped to the slice. Shade =
			-- height ramp x the sector's authored light level.
			for si, sec in ipairs(map.sectors) do
				local shade = shadeFor(si)
				local base = textureFor(sec.floorTex, fallbackFloor)
				local t = shadedCopy(base, shade, shadeCache)
				local sx = t.w / TILE_PX
				local sy = t.h / TILE_PX
				-- Painted surface tiles for THIS sector, if any. Resolved to a
				-- per-cell lookup once per sector rather than searched per
				-- pixel; nil when the sector has no painted cells, which makes
				-- the whole tile path cost exactly one nil check for every map
				-- authored before surface painting existed.
				local groups = tileGroups[si]
				for _, tz in ipairs(SectorGeometry.Trapezoids(map, si)) do
					local pyA = math.max(math.floor(tz.y0 + 0.5), y0) - y0
					local pyB = math.min(math.ceil(tz.y1 - 0.5), y0 + h) - y0 - 1
					local invDy = 1 / (tz.y1 - tz.y0)
					for py = pyA, pyB do
						local wy = y0 + py + 0.5
						local f = (wy - tz.y0) * invDy
						local xL = tz.xT0 + f * (tz.xB0 - tz.xT0)
						local xR = tz.xT1 + f * (tz.xB1 - tz.xT1)
						local pxA = math.max(math.ceil(xL - 0.5), x0) - x0
						local pxB = math.min(math.floor(xR - 0.5), x0 + w - 1) - x0
						local ty = math.floor(((y0 + py) % TILE_PX) * sy) % t.h
						local rowOff = py * w * 4
						local texRow = ty * t.w
						for px = pxA, pxB do
							local tx = math.floor(((x0 + px) % TILE_PX) * sx) % t.w
							buffer.writeu32(buf, rowOff + px * 4,
								buffer.readu32(t.buf, (texRow + tx) * 4))
						end
						-- Painted cells: a SOURCE SWAP over the span that was
						-- just filled, not a separate pass. Reusing the span
						-- the floor already computed is what makes cell-to-
						-- sector clipping exact and free — the span IS the
						-- sector's interior on this row, so a cell can never
						-- bleed past a wall, into a hole, or across a concave
						-- notch, with no polygon clipper anywhere.
						if groups then
							local worldY = y0 + py
							local wxA, wxB = x0 + pxA, x0 + pxB
							for _, grp in ipairs(groups) do
								local cy = math.floor(worldY / grp.cellH)
								local rowCells = grp.rows[cy]
								if rowCells then
									-- Walk the span in cell-sized runs, so the
									-- per-cell lookup is hoisted out of the
									-- per-pixel loop rather than repeated for
									-- every texel. Tileset.CellRange owns the
									-- boundary math (and is headless-tested for
									-- exact, gapless coverage of the span).
									local cxA, cxB = Tileset.CellRange(grp.set, wxA, wxB)
									for cx = cxA, cxB do
										local rec = rowCells[cx]
										if rec then
											local cellX0 = cx * grp.cellW
											local runA = math.max(cellX0, wxA) - x0
											local runB = math.min(cellX0 + grp.cellW - 1, wxB) - x0
											local src = runB >= runA and tileSource(grp, rec, shade)
											if src then
												local vy = math.floor((worldY - cy * grp.cellH) / grp.cellH * src.th)
												if vy >= src.th then vy = src.th - 1 end
												local srcRow = (src.ry + vy) * src.w
												local kx = src.tw / grp.cellW
												for px = runA, runB do
													local u = math.floor(((x0 + px) - cellX0) * kx)
													if u >= src.tw then u = src.tw - 1 end
													local so = (srcRow + src.rx + u) * 4
													local a = buffer.readu8(src.buf, so + 3)
													local dO = rowOff + px * 4
													-- Composite OVER the floor texel already written
													-- into this span, so a tile's transparent margin
													-- (cliff edges, corners, side blocks) reveals the
													-- sector's own floor rather than punching a hole.
													-- The two extremes are the overwhelmingly common
													-- cases and both stay a single read/write.
													if a == 255 then
														buffer.writeu32(buf, dO, buffer.readu32(src.buf, so))
													elseif a > 0 then
														blendTexel(buf, dO, src.buf, so, a)
													end
													-- a == 0: leave the floor pixel entirely alone.
												end
											end
										end
									end
								end
							end
						end
					end
				end
			end

			-- Unclipped cells, LAST: a whole cell rect blitted wherever it sits,
			-- over the void fill and over any sector floor already drawn. This is
			-- the pass that lets detail hang past a boundary — a cliff lip, a
			-- grass tuft, an overgrown border — instead of being sliced at the
			-- wall by the sector span above.
			--
			-- Drawn after every sector rather than interleaved with them so the
			-- result does not depend on sector order: an overhanging cell always
			-- wins against whatever it overhangs, which is the whole point of
			-- having painted it there.
			for _, entry in ipairs(looseCells) do
				local rec, grp = entry.rec, entry.grp
				local cellX0, cellY0 = rec.cx * grp.cellW, rec.cy * grp.cellH
				local pxA = math.max(cellX0, x0) - x0
				local pxB = math.min(cellX0 + grp.cellW - 1, x0 + w - 1) - x0
				local pyA = math.max(cellY0, y0) - y0
				local pyB = math.min(cellY0 + grp.cellH - 1, y0 + h - 1) - y0
				if pxB >= pxA and pyB >= pyA then
					-- Shaded by its ANCHOR sector, so an overhanging cell (and
					-- whatever's behind it) reads at the same brightness as the
					-- floor it continues from.
					local shade = shadeFor(rec.sectorIndex)
					-- Background, if any, composites FIRST — underneath the
					-- foreground, over the exact same cell footprint regardless
					-- of what cell size ITS OWN tileset was designed for (scaled
					-- via the foreground's grp.cellW/cellH below, same as the
					-- foreground itself already is). Resolved and nil-checked
					-- explicitly here, mirroring the foreground's own bucketing
					-- gate (`if rec.sectorIndex and set then`, above) — that gate
					-- is what keeps a cell with a renamed/deleted tileset from
					-- ever reaching tileSource in the first place; this call site
					-- sits outside that bucketing, so skipping the check would
					-- let one bad `bg.set` reference hard-error tileSource mid-
					-- slice and take down the WHOLE raster build, not just this
					-- one cell's background.
					if rec.bg then
						local bgSet = Tileset.Get(rec.bg.set)
						if bgSet then
							local bgSrc = tileSource({ set = bgSet }, rec.bg, shade)
							if bgSrc then
								blitCellTexture(buf, w, x0, y0, cellX0, cellY0,
									grp.cellW, grp.cellH, pxA, pxB, pyA, pyB, bgSrc)
							end
						end
					end
					local src = tileSource(grp, rec, shade)
					if src then
						blitCellTexture(buf, w, x0, y0, cellX0, cellY0,
							grp.cellW, grp.cellH, pxA, pxB, pyA, pyB, src)
					end
				end
			end

			if gen ~= self._gen then return end
			local img = AssetService:CreateEditableImage({ Size = Vector2.new(w, h) })
			img:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(w, h), buf)
			local label = Instance.new("ImageLabel")
			label.Name                   = "Slice_" .. sc .. "_" .. sr
			label.BackgroundTransparency = 1
			label.BorderSizePixel        = 0
			label.ScaleType              = Enum.ScaleType.Stretch
			label.ResampleMode           = TOPDOWN_RESAMPLE
			label.Size                   = UDim2.fromScale(w / mapW, h / mapH)
			label.Position               = UDim2.fromScale((x0 - minX) / mapW, (y0 - minY) / mapH)
			label.ZIndex                 = 1
			label.ImageContent           = Content.fromObject(img)
			label.Parent                 = self._container
			self._slices[#self._slices + 1] = { img = img, label = label }
		end
	end
end

-- Loads a map: resets the container, kicks the async raster, rebuilds the
-- player label. Sprite labels pool lazily in Update; decal labels are built
-- once here (unlike sprites, decals are static — no per-frame state to pool
-- against).
function SectorTopDown:LoadMap(map)
	self._gen += 1
	local gen = self._gen
	self._map    = map
	self._bounds = computeRasterBounds(map)
	self._zoom = map.data.camDefaultZoom or map.data.zoom2d or 2
	for _, s in ipairs(self._slices) do
		s.img:Destroy()
		s.label:Destroy()
	end
	self._slices = {}
	for _, label in pairs(self._spriteSlots) do
		label:Destroy()
	end
	self._spriteSlots = {}
	for _, label in pairs(self._decalSlots) do
		label:Destroy()
	end
	self._decalSlots = {}
	if self._player then
		self._player:Destroy()
		self._player = nil
	end

	local bounds = self._bounds
	local mapW = bounds.Max.X - bounds.Min.X
	local mapH = bounds.Max.Y - bounds.Min.Y
	-- Old CameraController convention: the container spans the whole map,
	-- scaled by zoom against the 960x540 canvas space.
	self._container.Size = UDim2.fromScale(mapW / CANVAS_W * self._zoom, mapH / CANVAS_H * self._zoom)

	-- Decals: floor/ceiling only (a wall face has no sensible flat 2-D
	-- representation in this top-down view — 3-D-only, per the engine's
	-- decal design). Pooled ImageLabels, not baked into the raster, so
	-- rotation is just the Rotation property instead of per-pixel work.
	if map.data.decals then
		for _, d in ipairs(map.data.decals) do
			if d.surface == "floor" or d.surface == "ceiling" then
				local label = Instance.new("ImageLabel")
				label.Name                   = "Decal_" .. tostring(d._docId)
				label.AnchorPoint            = Vector2.new(0.5, 0.5)
				label.Size                   = UDim2.fromScale(d.width / mapW, d.height / mapH)
				label.Position               = UDim2.fromScale(
					(d.x - bounds.Min.X) / mapW, (d.y - bounds.Min.Y) / mapH)
				label.Rotation               = d.rotation or 0
				label.BackgroundTransparency = 1
				label.BorderSizePixel        = 0
				label.ResampleMode           = TOPDOWN_RESAMPLE
				label.Image                  = d.tex or ""
				label.ZIndex                 = DECAL_Z
				label.Parent                 = self._container
				self._decalSlots[d._docId] = label
			end
		end
	end

	-- Player: the shared walk-cycle sheet, 32x32 display, center-anchored.
	local player = Instance.new("ImageLabel")
	player.Name                   = "Player"
	player.AnchorPoint            = Vector2.new(0.5, 0.5)
	player.Size                   = UDim2.fromScale(PLAYER_PX / mapW, PLAYER_PX / mapH)
	player.BackgroundTransparency = 1
	player.BorderSizePixel        = 0
	player.Image                  = PlayerAnimations.SHEET
	player.ImageRectSize          = Vector2.new(PlayerAnimations.FRAME_W, PlayerAnimations.FRAME_H)
	player.ImageRectOffset        = PlayerAnimations.ANIMATIONS.idle_down[1]
	player.ResampleMode           = TOPDOWN_RESAMPLE
	player.ZIndex                 = PLAYER_Z
	player.Parent                 = self._container
	self._player = player

	-- Snap the camera onto the spawn immediately (no cross-map pan) — unless
	-- the map authored a default camera pose (SectorDocument:SetDefaultCameraPose),
	-- in which case start THERE instead: the existing exponential CAM_LERP
	-- follow in Update() then eases onto the player for free, producing an
	-- establishing shot with no new motion code. Same clamp expression either
	-- way, so an authored default outside the map extent can't show void past
	-- the raster edge.
	local startX = map.data.camDefaultX or map.data.spawnX or 0
	local startY = map.data.camDefaultY or map.data.spawnY or 0
	self._camX, self._camY = clampToViewport(bounds, self._zoom, startX, startY)

	task.spawn(buildRaster, self, map, gen)
end

-- Current camera state (world px top-left + zoom): consumers positioning
-- canvas-space UI over world points (the [Z] prompt) need this mapping.
function SectorTopDown:GetCamera(): (number, number, number)
	return self._camX, self._camY, self._zoom
end

function SectorTopDown:Show()
	self._container.Visible = true
	-- Overlay visibility resolves each Update (config may disable lighting).
end

function SectorTopDown:Hide()
	self._container.Visible = false
	self._ovLabel.Visible = false
end

-- Renders the darkness overlay for the current viewport: brightness = ambient
-- + radial player light + radial emitters, exact at every OV_STRIDE-th pixel
-- and lerped between (the old overlay's two-phase scheme). Alpha-only image:
-- RGB stays 0, alpha = (1 - b) * 255 packed as the u32 high byte.
local function renderOverlay(self, px, py)
	local cfg = self._lightCfg
	if not cfg or cfg.enabled == false then
		self._ovLabel.Visible = false
		return
	end
	self._ovLabel.Visible = self._container.Visible

	local ambient = cfg.ambientLight or 1
	local pl = cfg.playerLight
	local plOn = (pl and pl.enabled) == true
	local plRadius = if plOn then (pl.radius or 8) * TILE_PX else 1
	local invPlRadius = 1 / plRadius
	local plIntensity = if plOn then (pl.intensity or 1) else 0
	local emitters = self._emitters

	local buf = self._ovBuf
	local scratch = self._ovScratch
	local viewW = CANVAS_W / self._zoom
	local viewH = CANVAS_H / self._zoom
	local stepX = viewW / OV_W
	local stepY = viewH / OV_H
	local strideX = stepX * OV_STRIDE
	local wx0 = self._camX + 0.5 * stepX
	local nB = math.floor((OV_W - 1) / OV_STRIDE) + 2

	for by = 0, OV_H - 1 do
		local wy = self._camY + (by + 0.5) * stepY
		local rowOff = by * OV_W

		-- Phase 1: exact brightness at chunk boundaries.
		local wx = wx0
		for ci = 1, nB do
			local b = ambient
			if plOn then
				local dx = wx - px
				local dy = wy - py
				local f = 1 - math.sqrt(dx * dx + dy * dy) * invPlRadius
				if f > 0 then
					b += f * f * plIntensity
				end
			end
			if emitters then
				for _, e in ipairs(emitters) do
					local dx = wx - e.x
					local dy = wy - e.y
					local f = 1 - math.sqrt(dx * dx + dy * dy) / e.radiusPx
					if f > 0 then
						b += f * f * e.intensity
					end
				end
			end
			scratch[ci] = if b > 1 then 1 else b
			wx += strideX
		end

		-- Phase 2: lerp between boundaries, write the darkness alpha.
		local ci = 1
		local bCur = scratch[1]
		local bStep = (scratch[2] - bCur) / OV_STRIDE
		local bCount = OV_STRIDE
		for bx = 0, OV_W - 1 do
			if bCount == 0 then
				ci += 1
				bCur = scratch[ci]
				bStep = (scratch[ci + 1] - bCur) / OV_STRIDE
				bCount = OV_STRIDE
			end
			buffer.writeu32(buf, (rowOff + bx) * 4,
				(255 - math.floor(bCur * 255 + 0.5)) * 16777216)
			bCur += bStep
			bCount -= 1
		end
	end
	self._ovImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(OV_W, OV_H), buf)
end

-- Mirrors the old ObjectRenderer asset application (single asset or sheet frame).
local function applyAsset(label, assetData)
	if not assetData then
		label.Image = ""
		return
	end
	if assetData.kind == "sheet" then
		label.Image           = assetData.sheet or ""
		label.ImageRectSize   = assetData.frameSize or Vector2.new(0, 0)
		label.ImageRectOffset = assetData.offset or Vector2.new(0, 0)
	else
		label.Image           = assetData.asset or ""
		label.ImageRectSize   = Vector2.new(0, 0)
		label.ImageRectOffset = Vector2.new(0, 0)
	end
end

-- Per-frame update: camera follow, player sprite, object sprites.
-- facing: "up"/"down"/"left"/"right"; moving drives the walk cycle.
function SectorTopDown:Update(dt, px, py, facing, moving, spriteStates)
	local map = self._map
	if not map then return end
	local bounds = self._bounds
	local minX, minY = bounds.Min.X, bounds.Min.Y
	local mapW = bounds.Max.X - minX
	local mapH = bounds.Max.Y - minY

	-- Camera: exponential follow, clamped to the map rect (old math).
	local targetX, targetY = clampToViewport(bounds, self._zoom, px, py)
	local factor = math.min(CAM_LERP * dt, 1)
	self._camX += (targetX - self._camX) * factor
	self._camY += (targetY - self._camY) * factor
	self._container.Position = UDim2.fromScale(
		-(self._camX - minX) * self._zoom / CANVAS_W,
		-(self._camY - minY) * self._zoom / CANVAS_H
	)

	-- Player: position + walk/idle frame from the shared sheet.
	local player = self._player
	if player then
		player.Position = UDim2.fromScale((px - minX) / mapW, (py - minY) / mapH)
		local frames
		if moving then
			self._animTimer += dt
			frames = PlayerAnimations.ANIMATIONS[facing] or PlayerAnimations.ANIMATIONS.down
			local idx = math.floor(self._animTimer * PlayerAnimations.WALK_FPS) % #frames + 1
			player.ImageRectOffset = frames[idx]
		else
			self._animTimer = 0
			frames = PlayerAnimations.ANIMATIONS["idle_" .. facing] or PlayerAnimations.ANIMATIONS.idle_down
			player.ImageRectOffset = frames[1]
		end
	end

	-- Object sprites: pooled by id, bottom-anchored, Y-sorted (old convention).
	local present = {}
	for _, state in ipairs(spriteStates) do
		local def = state.spriteDef
		if not def then continue end
		local label = self._spriteSlots[state.id]
		if not label then
			label = Instance.new("ImageLabel")
			label.Name                   = "Sprite_" .. tostring(state.id)
			label.AnchorPoint            = if state.centerAnchored then Vector2.new(0.5, 0.5) else Vector2.new(0.5, 1)
			label.Size                   = UDim2.fromScale(def.width * TILE_PX / mapW, def.height * TILE_PX / mapH)
			label.BackgroundTransparency = 1
			label.BorderSizePixel        = 0
			label.ResampleMode           = TOPDOWN_RESAMPLE
			label.Parent                 = self._container
			self._spriteSlots[state.id] = label
		end
		present[state.id] = true
		label.Position = UDim2.fromScale((state.x - minX) / mapW, (state.y - minY) / mapH)
		label.ZIndex   = SPRITE_Z + math.floor(state.y / TILE_PX)
		applyAsset(label, state.asset)
	end
	for id, label in pairs(self._spriteSlots) do
		if not present[id] then
			label:Destroy()
			self._spriteSlots[id] = nil
		end
	end

	renderOverlay(self, px, py)
end

-- Substitutes an externally-computed pose (CameraDirector) for this frame's
-- camera. `centerX,centerY` is a world-space CENTER point — the SAME
-- convention Update()'s own px,py follow target uses (and what a camcue's
-- authored x,y means) — converted to the viewport's top-left corner via the
-- shared clampToViewport, not taken as self._camX/_camY directly. Called
-- AFTER Update() specifically so it isn't immediately overwritten by the
-- exponential follow Update() just computed — Update() still runs every
-- frame regardless of an active override, since the player sprite, object
-- sprites and darkness overlay all key off the real px,py, never off the
-- camera. zoom is optional: nil leaves self._zoom untouched, matching
-- CameraDirector's own "only channels the active pan engaged are non-nil"
-- contract — an FP-only cue never touches 2-D zoom.
function SectorTopDown:SetCameraOverride(centerX: number, centerY: number, zoom: number?)
	local map = self._map
	if not map then return end
	local bounds = self._bounds
	if zoom and zoom ~= self._zoom then
		self._zoom = zoom
		-- Container SIZE only changes with zoom (Position changes every
		-- frame regardless, below) — LoadMap is the only other place this
		-- exact formula appears.
		local mapW = bounds.Max.X - bounds.Min.X
		local mapH = bounds.Max.Y - bounds.Min.Y
		self._container.Size = UDim2.fromScale(mapW / CANVAS_W * self._zoom, mapH / CANVAS_H * self._zoom)
	end
	self._camX, self._camY = clampToViewport(bounds, self._zoom, centerX, centerY)
	self._container.Position = UDim2.fromScale(
		-(self._camX - bounds.Min.X) * self._zoom / CANVAS_W,
		-(self._camY - bounds.Min.Y) * self._zoom / CANVAS_H
	)
end

-- No-op by design, kept for symmetry/clarity at the GameManager call site.
-- Once GameManager stops calling SetCameraOverride, the next Update() simply
-- resumes its own exponential follow from wherever the override left
-- self._camX/_camY — and by the time CameraDirector reports inactive, its
-- own Follow() release has already blended exactly onto the live player, so
-- there is nothing left to snap or reset here.
function SectorTopDown:ClearCameraOverride()
end

function SectorTopDown:Destroy()
	self._gen += 1
	for _, s in ipairs(self._slices) do
		s.img:Destroy()
	end
	self._slices = {}
	self._ovImg:Destroy()
	self._ovLabel:Destroy()
	self._container:Destroy()
end

return SectorTopDown
