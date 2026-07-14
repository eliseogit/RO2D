--!native
-- OverlayBandWorker: renders ONE horizontal band of the top-down darkness overlay (the 2D
-- light field) inside an Actor VM (parallel Luau). Splitting the overlay across N actors
-- makes a 480x270 (or higher) buffer affordable on production clients — the single-thread
-- pass is interpreter-bound at 240x135, whose 4x4-screen-pixel cells are what makes the
-- flashlight pool read "blocky" in the top-down view.
--
-- The lighting math MIRRORS TilemapRenderer:Update's overlay pass (inlined computeBrightness
-- with side=0, two-phase: exact eval at OV_STRIDE boundaries, lerped between) — keep them in
-- sync. Dynamic (remote-player) emitters are evaluated ANALYTICALLY per chunk boundary via
-- Lighting.emitterContrib on top of the STATIC baked map, so remote beams render as smooth
-- as the local one instead of quantized to the lightmap's cells.
--
-- All world coordinates cross the VM boundary in TILE UNITS. Each worker owns an
-- EditableImage strip + ImageLabel; the label is (re)positioned every frame in room-fraction
-- space to the world rect the strip was rendered for, so the light field stays world-anchored
-- even though strips trail input by one frame (the dispatched rect is padded by the caller so
-- camera pans never expose an unlit sliver at the screen edge).
--
-- Message protocol (payloads are copied across the VM boundary by SendMessage):
--   "init"     y0, y1, bufW, bufH, roomCols, roomRows
--              y0/y1: this band's inclusive 0-based row range of the FULL bufW x bufH
--              overlay. roomCols/roomRows: room size in tiles (for room-fraction placement).
--              Recreates the strip image AND label — the label's parent container is read
--              from the actor's Container ObjectValue here, because the 2D room container
--              is destroyed/rebuilt on room swaps (taking the old label with it).
--   "emitters" emapData?, emapRows, emapCols, emapRes   -- static baked lightmap; nil = none
--   "hide"     hides the strip label (lighting disabled / leaving the lit state)
--   "render"   camX, camY, viewW, viewH, posX, posY, facing, cfg, dyn
--              camX/camY/viewW/viewH: rendered world rect in tiles. posX/posY: player in
--              tiles. cfg = { ambient, plEnabled, intensity, radius, mode, coneAngle,
--              coneEdge }. dyn: array (possibly empty) of prepared emitters
--              ({ex, ey, radius, intensity, mode, facing, coneAngle, coneEdge}).
--
-- The worker sets the "Ready" attribute on its actor once bindings exist; ParallelOverlay
-- holds init/emitter payloads until then so no message is dropped.
local AssetService = game:GetService("AssetService")

local Lighting = require(script.Parent.Lighting)

local emitterContrib = Lighting.emitterContrib
local INV_MAX_DIST   = 1 / Lighting.MAX_DIST

-- Must match TilemapRenderer's OV_STRIDE (same visual tolerance argument). At the parallel
-- path's higher buffer resolution each stride covers half the screen distance it used to.
local OV_STRIDE     = 4
local INV_OV_STRIDE = 1 / OV_STRIDE

-- Bilinear lightmap sample over the f32 buffer; module-local copy (see the keep-in-sync
-- notes in Lighting.sampleEmitters / SurfaceBandWorker).
local function sampleEmitters(map, wx, wy)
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

local OverlayBandWorker = {}

function OverlayBandWorker.Run(actor: Actor)
	-- The ObjectValue itself is stable; its Value (the room container) changes on room
	-- swaps, so it is re-read inside "init" rather than captured once here.
	local containerValue = actor:WaitForChild("Container") :: ObjectValue

	-- Band state, filled by "init"/"emitters".
	local y0, y1 = 0, -1          -- inclusive 0-based row range; empty until init
	local bufW, bufH = 0, 0       -- FULL overlay dimensions (band shares the math)
	local roomCols, roomRows = 1, 1
	local emap = nil              -- { rows, cols, res, data } or nil

	-- Owned render surface.
	local editImg  = nil
	local label    = nil
	local bandBuf  = nil
	local bandH    = 0
	local shown    = false        -- tracks label.Visible so it's only touched on change
	local bScratch = nil          -- per-boundary brightness samples (Phase 1)

	actor:BindToMessage("init", function(cy0, cy1, bw, bh, rc, rr)
		y0, y1, bufW, bufH = cy0, cy1, bw, bh
		roomCols, roomRows = rc, rr
		bandH = y1 - y0 + 1

		if editImg then editImg:Destroy() end
		editImg = AssetService:CreateEditableImage({ Size = Vector2.new(bufW, bandH) })
		-- The label is recreated (not reparented) on every init: room swaps destroy the old
		-- room container and the old label with it.
		if label then label:Destroy() end
		label = Instance.new("ImageLabel")
		label.Name                   = "OverlayBand" .. tostring(actor:GetAttribute("BandIndex"))
		label.BackgroundTransparency = 1
		label.ScaleType              = Enum.ScaleType.Stretch
		label.ZIndex                 = 4   -- matches TilemapRenderer's overlay layer
		label.Visible                = false
		label.ImageContent           = Content.fromObject(editImg)
		label.Parent                 = containerValue.Value
		shown = false

		bandBuf  = buffer.create(bufW * bandH * 4)
		bScratch = table.create(math.floor((bufW - 1) * INV_OV_STRIDE) + 2, 0)
	end)

	actor:BindToMessage("emitters", function(data, rows, cols, res)
		emap = if data then { rows = rows, cols = cols, res = res, data = data } else nil
	end)

	actor:BindToMessage("hide", function()
		if label then label.Visible = false end
		shown = false
	end)

	actor:BindToMessageParallel("render", function(camX, camY, viewW, viewH, posX, posY, facing, cfg, dyn)
		if not bandBuf then return end

		-- Per-call lighting constants (mirrors TilemapRenderer:Update).
		local ambient     = cfg.ambient
		local plEnabled   = cfg.plEnabled
		local plIntensity = if plEnabled then cfg.intensity  else 0
		local invRadius   = if plEnabled then 1 / cfg.radius else 0
		local mode        = if plEnabled then cfg.mode else nil
		local coneMode    = mode == "cone"
		local usesAngle   = coneMode or mode == "flashlight"
		local fxv         = math.cos(facing)
		local fyv         = math.sin(facing)
		local coneAngle   = if usesAngle then cfg.coneAngle else 0
		local coneEdge    = if usesAngle then cfg.coneEdge  else 0
		local invConeEdge = if coneEdge > 0 then 1 / coneEdge else 1e30
		local fOuter  = coneAngle + coneEdge
		local fOuter2 = fOuter * fOuter
		local fInner2 = coneAngle * coneAngle
		local fInvRim = if fOuter2 > fInner2 then 1 / (fOuter2 - fInner2) else 1e30

		local myDyn = dyn
		if #myDyn == 0 then myDyn = nil end

		local stepXt   = viewW / bufW           -- world step per buffer pixel, tiles
		local stepYt   = viewH / bufH
		local strideXt = stepXt * OV_STRIDE
		local wx0      = camX + 0.5 * stepXt    -- world x of a row's first pixel center
		local nB       = math.floor((bufW - 1) * INV_OV_STRIDE) + 2

		for by = y0, y1 do
			local wy  = camY + (by + 0.5) * stepYt
			local dy  = wy - posY
			local dy2 = dy * dy
			local rowOff = (by - y0) * bufW

			-- Phase 1: exact brightness at chunk boundaries. Dynamic emitters are summed
			-- here directly — boundary-rate, not per pixel.
			local wx = wx0
			for ci = 1, nB do
				local dx   = wx - posX
				local dist = math.sqrt(dx * dx + dy2)
				local fog  = 1 - dist * INV_MAX_DIST
				if fog < 0 then fog = 0 end
				local b = ambient * fog
				if plEnabled then
					local falloff = 1 - dist * invRadius
					if falloff < 0 then falloff = 0 end
					falloff = falloff * falloff
					if usesAngle and falloff > 0 and dist > 1e-9 then
						local cosRel = (dx * fxv + dy * fyv) / dist
						if cosRel > 1 then cosRel = 1 elseif cosRel < -1 then cosRel = -1 end
						local rel = math.acos(cosRel)
						if coneMode then
							if rel <= coneAngle then
								-- full contribution
							elseif rel <= fOuter then
								falloff *= 1 - (rel - coneAngle) * invConeEdge
							else
								falloff = 0
							end
						else
							local t = (fOuter2 - rel * rel) * fInvRim
							if t > 1 then t = 1 elseif t < 0 then t = 0 end
							falloff *= t
						end
					end
					b += falloff * plIntensity
				end
				if emap or myDyn then
					local e = if emap then sampleEmitters(emap, wx, wy) else 0
					if myDyn then
						for _, d in ipairs(myDyn) do
							e += emitterContrib(
								d.ex, d.ey, wx, wy,
								d.radius, d.intensity, d.mode, d.facing, d.coneAngle, d.coneEdge
							)
						end
					end
					b += fog * e
				end
				if b > 1 then b = 1 end
				bScratch[ci] = b
				wx += strideXt
			end

			-- Phase 2: lerp brightness across chunks and write the darkness alpha (RGB 0;
			-- alpha is the high byte of the little-endian RGBA u32).
			local ci2    = 1
			local bCur   = bScratch[1]
			local bStep  = (bScratch[2] - bCur) * INV_OV_STRIDE
			local bCount = OV_STRIDE
			for bx = 0, bufW - 1 do
				if bCount == 0 then
					ci2 += 1
					bCur   = bScratch[ci2]
					bStep  = (bScratch[ci2 + 1] - bCur) * INV_OV_STRIDE
					bCount = OV_STRIDE
				end
				buffer.writeu32(bandBuf, (rowOff + bx) * 4, (255 - math.floor(bCur * 255 + 0.5)) * 16777216)
				bCur += bStep
				bCount -= 1
			end
		end

		-- Instance mutation must happen serially; compute above ran in the parallel phase.
		task.synchronize()
		editImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(bufW, bandH), bandBuf)
		-- Anchor the strip to the world rect it was just rendered for (room-fraction space,
		-- inside the room-scrolled 2D container).
		label.Position = UDim2.fromScale(camX / roomCols, (camY + (y0 / bufH) * viewH) / roomRows)
		label.Size     = UDim2.fromScale(viewW / roomCols, (bandH / bufH) * viewH / roomRows)
		if not shown then
			label.Visible = true
			shown = true
		end
	end)

	-- Signal ParallelOverlay that bindings exist; it holds payloads until this flips.
	actor:SetAttribute("Ready", true)
end

return OverlayBandWorker
