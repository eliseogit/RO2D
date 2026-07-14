--!native
-- SurfaceBandWorker: renders ONE horizontal band of the FP floor/ceiling image inside an
-- Actor VM (parallel Luau). Production clients get no native codegen, so the surface pass is
-- interpreter-bound; splitting it into N bands across N actors divides the wall-clock cost by
-- roughly the worker count. Each worker owns its own EditableImage strip + ImageLabel, so the
-- serialized WritePixelsBuffer commits never contend.
--
-- The band math MIRRORS FPRenderer:RenderSurfaces (two-phase brightness: exact lighting at
-- every EM_STRIDE-th pixel, lerped between; colormap-LUT texel copies) — keep the two in sync.
-- Differences from the single-thread path, both deliberate:
--   * No wall-occlusion skip: worker frames can lag the wall pass by one frame, and stale
--     skipped (transparent) pixels would flash black at wall silhouettes when turning.
--   * Dynamic (remote-player) emitters are evaluated per chunk boundary via emitterContrib
--     on top of the STATIC baked map, instead of sampling the accumulated static+dynamic
--     map — exact (no lightmap quantization) and avoids shipping a fresh lightmap per frame.
--
-- Message protocol (all payloads are copied across the VM boundary by SendMessage):
--   "init"     bandY0, bandY1, surfaceW, surfaceH, lutMax,
--              floorLUT?, floorW, floorH, ceilLUT?, ceilW, ceilH
--              (re)allocates the strip image/buffer/scratch; nil LUT = surface not drawn.
--   "emitters" emapData?, emapRows, emapCols, emapRes   -- static baked lightmap; nil = none
--   "render"   px, py, angle, fov, pitchOffset, cfg (flat table), dyn (array?, may be nil)
--              cfg = { ambient, disabled, plEnabled, mode, radius, intensity,
--                      coneAngle, coneEdge, coneAspect, coneFollow }
--
-- The worker sets the "Ready" attribute on its actor once bindings exist; ParallelSurfaces
-- holds init/emitter payloads until then so no message is dropped.
local AssetService = game:GetService("AssetService")

local Lighting = require(script.Parent.Lighting)

local MAX_DIST  = Lighting.MAX_DIST
local TILE_SIZE = Lighting.TILE_SIZE
local FAR_FADE  = Lighting.FAR_FADE
local emitterContrib = Lighting.emitterContrib

local CANVAS_H      = 540
local CANVAS_W      = 960
local SCREEN_ASPECT = CANVAS_H / CANVAS_W  -- see FPRenderer's flashlight aspect note

-- Must match FPRenderer's EM_STRIDE (same visual tolerance argument).
local EM_STRIDE     = 4
local INV_EM_STRIDE = 1 / EM_STRIDE

-- Bilinear lightmap sample; module-local copy of Lighting.sampleEmitters over the f32 buffer
-- (see the keep-in-sync notes there and in FPRenderer).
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

local SurfaceBandWorker = {}

function SurfaceBandWorker.Run(actor: Actor)
	-- Screen parent for this worker's strip label (set by ParallelSurfaces before parenting).
	local containerValue = actor:WaitForChild("Container") :: ObjectValue
	local container      = containerValue.Value

	-- Band + texture state, filled by "init"/"emitters".
	local bandY0, bandY1 = 1, 0           -- inclusive global row range; empty until init
	local surfaceW, surfaceH = 0, 0       -- FULL surface dimensions (band shares the math)
	local lutMax = 63
	local floorLUT, floorW, floorH, floorStride = nil, 0, 0, 0
	local ceilLUT,  ceilW,  ceilH,  ceilStride  = nil, 0, 0, 0
	local emap = nil                      -- { rows, cols, res, data } or nil

	-- Owned render surface.
	local editImg  = nil
	local label    = nil
	local bandBuf  = nil
	local bandH    = 0

	-- Per-column scratch (sized to surfaceW on init).
	local rayLen, coneTerm, relH2 = nil, nil, nil
	local bScratch = nil

	actor:BindToMessage("init", function(
		y0, y1, sw, sh, lm,
		fLUT, fW, fH, cLUT, cW, cH
	)
		bandY0, bandY1 = y0, y1
		surfaceW, surfaceH = sw, sh
		lutMax = lm
		floorLUT, floorW, floorH = fLUT, fW, fH
		ceilLUT,  ceilW,  ceilH  = cLUT, cW, cH
		floorStride = floorW * floorH * 4
		ceilStride  = ceilW  * ceilH  * 4
		bandH = bandY1 - bandY0 + 1

		if editImg then editImg:Destroy() end
		editImg = AssetService:CreateEditableImage({ Size = Vector2.new(surfaceW, bandH) })
		if not label then
			label = Instance.new("ImageLabel")
			label.Name                   = "SurfaceBand" .. tostring(actor:GetAttribute("BandIndex"))
			label.BackgroundTransparency = 1
			label.ScaleType              = Enum.ScaleType.Stretch
			label.ZIndex                 = 31  -- matches FPRenderer's surfaceCanvas layer
			label.Parent                 = container
		end
		-- The strip covers rows [bandY0, bandY1] of the full surface, stretched like the
		-- single canvas would be.
		label.Position     = UDim2.fromScale(0, (bandY0 - 1) / surfaceH)
		label.Size         = UDim2.fromScale(1, bandH / surfaceH)
		label.ImageContent = Content.fromObject(editImg)
		label.Visible      = true

		bandBuf  = buffer.create(surfaceW * bandH * 4)
		rayLen   = table.create(surfaceW, 1)
		coneTerm = table.create(surfaceW, 1)
		relH2    = table.create(surfaceW, 0)
		bScratch = table.create(math.floor((surfaceW - 1) * INV_EM_STRIDE) + 2, 0)
	end)

	actor:BindToMessage("emitters", function(data, rows, cols, res)
		emap = if data then { rows = rows, cols = cols, res = res, data = data } else nil
	end)

	actor:BindToMessageParallel("render", function(px, py, angle, fov, pitchOffset, cfg, dyn)
		if not bandBuf then return end

		local posX = px / TILE_SIZE
		local posY = py / TILE_SIZE

		local disabled    = cfg.disabled
		local ambient     = cfg.ambient
		local plEnabled   = cfg.plEnabled and not disabled
		local mode        = cfg.mode
		local coneMode    = plEnabled and mode == "cone"
		local flashMode   = plEnabled and mode == "flashlight"
		local plIntensity = if plEnabled then cfg.intensity else 0
		local invRadius   = if plEnabled then 1 / cfg.radius else 0
		local coneAngle   = if plEnabled then cfg.coneAngle else 0
		local coneEdge    = if plEnabled then cfg.coneEdge else 0
		local myMap       = if disabled then nil else emap
		local myDyn       = if disabled then nil else dyn
		if myDyn and #myDyn == 0 then myDyn = nil end

		-- Inlined flashlightTerm constants (see FPRenderer).
		local fOuter  = coneAngle + coneEdge
		local fOuter2 = fOuter * fOuter
		local fInner2 = coneAngle * coneAngle
		local fInvRim = if fOuter2 > fInner2 then 1 / (fOuter2 - fInner2) else 1e30

		local dirX       = math.cos(angle)
		local dirY       = math.sin(angle)
		local planeScale = math.tan(fov * 0.5)
		local planeX     = -dirY * planeScale
		local planeY     =  dirX * planeScale
		local rayDirX0   = dirX - planeX
		local rayDirY0   = dirY - planeY
		local rayDirX1   = dirX + planeX
		local rayDirY1   = dirY + planeY

		local posZ      = surfaceH / 2
		local horizonPx = posZ - (pitchOffset or 0) * (surfaceH / CANVAS_H)

		-- Per-column precompute; identical to FPRenderer:RenderSurfaces.
		for col = 1, surfaceW do
			local camX = 2 * (col - 1) / surfaceW - 1
			local tanT = camX * planeScale
			rayLen[col] = math.sqrt(1 + tanT * tanT)
			if coneMode then
				local absRel = math.abs(math.atan(tanT))
				local term
				if absRel <= coneAngle then
					term = 1.0
				elseif absRel <= coneAngle + coneEdge then
					term = 1 - (absRel - coneAngle) / coneEdge
				else
					term = 0
				end
				coneTerm[col] = term
			elseif flashMode then
				local a = math.atan(tanT)
				relH2[col] = a * a
				coneTerm[col] = 1.0
			else
				coneTerm[col] = 1.0
			end
		end

		local coneAspect = if flashMode then (cfg.coneAspect or 1.0) else 1.0
		local coneFollow = if flashMode then (cfg.coneFollow or 1.0) else 0.0
		local vScale     = (fov * 0.5) * SCREEN_ASPECT / coneAspect
		local invHalfH   = 1 / (surfaceH * 0.5)
		local vCenter    = horizonPx + coneFollow * (surfaceH * 0.5 - horizonPx)

		buffer.fill(bandBuf, 0, 0, surfaceW * bandH * 4)

		for screenY = bandY0, bandY1 do
			local p = screenY - horizonPx

			local lut, texW, texH, stride
			local rowDistance
			if p > 0 and floorLUT then
				lut, texW, texH, stride = floorLUT, floorW, floorH, floorStride
				rowDistance = posZ / p
			elseif p < 0 and ceilLUT then
				lut, texW, texH, stride = ceilLUT, ceilW, ceilH, ceilStride
				rowDistance = posZ / (-p)
			else
				continue  -- horizon row or missing texture: strip stays transparent
			end

			local stepX  = rowDistance * (rayDirX1 - rayDirX0) / surfaceW
			local stepY  = rowDistance * (rayDirY1 - rayDirY0) / surfaceW
			local floorX = posX + rowDistance * rayDirX0
			local floorY = posY + rowDistance * rayDirY0

			local fog        = math.clamp(1 - rowDistance / MAX_DIST, 0, 1)
			local ambientFog = if disabled then math.clamp((MAX_DIST - rowDistance) / FAR_FADE, 0, 1) else ambient * fog
			local relV       = (screenY - vCenter) * invHalfH * vScale
			local relV2      = relV * relV

			local uAcc  = floorX * texW
			local vAcc  = floorY * texH
			local uStep = stepX * texW
			local vStep = stepY * texH

			-- Phase 1: exact brightness at EM_STRIDE boundaries (see FPRenderer for rationale).
			-- Dynamic emitters are summed here directly — boundary-rate, not per pixel.
			local stepXs = stepX * EM_STRIDE
			local stepYs = stepY * EM_STRIDE
			local sx, sy = floorX, floorY
			local nB = math.floor((surfaceW - 1) * INV_EM_STRIDE) + 2
			for ci = 1, nB do
				local xi = (ci - 1) * EM_STRIDE + 1
				if xi > surfaceW then xi = surfaceW end
				local f = 1 - rowDistance * rayLen[xi] * invRadius
				if f < 0 then f = 0 end
				f = f * f
				local angTerm
				if flashMode then
					local t = (fOuter2 - relH2[xi] - relV2) * fInvRim
					angTerm = if t > 1 then 1 elseif t < 0 then 0 else t
				else
					angTerm = coneTerm[xi]
				end
				local b = ambientFog + f * angTerm * plIntensity
				if myMap or myDyn then
					local e = if myMap then sampleEmitters(myMap, sx, sy) else 0
					if myDyn then
						for _, d in ipairs(myDyn) do
							e += emitterContrib(
								d.ex, d.ey, sx, sy,
								d.radius, d.intensity, d.mode, d.facing, d.coneAngle, d.coneEdge
							)
						end
					end
					b += fog * e
				end
				bScratch[ci] = if b > 1 then 1 else b
				sx += stepXs
				sy += stepYs
			end

			-- Phase 2: lerp brightness and copy LUT-shaded texels into the band-local row.
			local ci     = 1
			local bCur   = bScratch[1]
			local bStep  = (bScratch[2] - bCur) * INV_EM_STRIDE
			local bCount = EM_STRIDE
			local rowOff = (screenY - bandY0) * surfaceW * 4

			for screenX = 1, surfaceW do
				if bCount == 0 then
					ci += 1
					bCur   = bScratch[ci]
					bStep  = (bScratch[ci + 1] - bCur) * INV_EM_STRIDE
					bCount = EM_STRIDE
				end
				local b = bCur
				bCur += bStep
				bCount -= 1

				local tx = math.floor(uAcc) % texW
				local ty = math.floor(vAcc) % texH
				local srcOff = stride * math.floor(b * lutMax + 0.5) + (ty * texW + tx) * 4
				buffer.writeu32(bandBuf, rowOff + (screenX - 1) * 4, buffer.readu32(lut, srcOff))
				uAcc += uStep
				vAcc += vStep
			end
		end

		-- Instance mutation must happen serially; compute above ran in the parallel phase.
		task.synchronize()
		editImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(surfaceW, bandH), bandBuf)
	end)

	-- Signal ParallelSurfaces that bindings exist; it holds payloads until this flips.
	actor:SetAttribute("Ready", true)
end

return SurfaceBandWorker
