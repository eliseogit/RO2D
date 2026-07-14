--!native
-- WallStripWorker: renders ONE vertical column strip of the FP wall+sprite image inside an
-- Actor VM (parallel Luau). Wall columns are fully independent, so splitting the wall canvas
-- into N strips across N actors divides the interpreter-bound close-up cost (a magnified wall
-- or sprite is ~130K pixels on the main thread otherwise) by roughly the worker count.
--
-- The drawing MIRRORS FPRenderer:RenderWalls / RenderSprites (run-length texel drawing, LUT
-- shading for walls, per-run compose for sprites, flashlight two-phase brightness with the
-- flat-chunk extension) — keep them in sync. Everything that needs room data or world state
-- (tile appearance, per-column base lighting, emitter sampling, sprite sorting/projection
-- setup) stays on the MAIN thread and arrives pre-resolved in the per-frame packet, so this
-- worker only does screen-space pixel work.
--
-- Message protocol (payloads are copied across the VM boundary by SendMessage):
--   "init"   x0, x1, wallW, wallH, lutMax, wallTexArr, spriteTexArr
--            x0/x1: this strip's inclusive global column range. wallTexArr: array of
--            { lut = buffer, w, h } indexed by the packet's texture index. spriteTexArr:
--            array of { buf = buffer, w, h } (raw RGBA; sprites shade per run, no LUT).
--   "render" pitchOffset, fov, cols, cfg, sprites
--            cols: packed per-column buffer, 16 bytes per GLOBAL column (see layout below).
--            cfg = { flash, cone, coneAngle, coneEdge, coneAspect, coneFollow }.
--            sprites: back-to-front array of pre-resolved billboards:
--            { d, scrX, w, h, base, pl, tex, sx, sy, sw, sh } (depth, screen center X,
--            projected px size, brightness base/beam magnitude, texture index, source rect).
--
-- Per-column packet layout (little-endian, offset = (col-1)*16):
--   +0  f32 dist    ray-perpendicular wall distance in tile units (also the sprite depth ref)
--   +4  f32 bA      radial/cone/disabled: final column brightness; flashlight: beam-free base
--   +8  f32 plPart  flashlight beam magnitude for this column (0 in other modes)
--   +12 u16 texX    textured: texture X | solid color: +12 = R byte, +13 = G byte
--   +14 u8  kind    0 = no wall, 1..250 = wall texture index, 254 = solid color, 255 = grey fog
--   +15 u8  pad     solid color: B byte
--
-- The worker sets the "Ready" attribute on its actor once bindings exist; ParallelWalls holds
-- the init payload until then so no message is dropped.
local AssetService = game:GetService("AssetService")

local CANVAS_H      = 540
local CANVAS_W      = 960
local SCREEN_ASPECT = CANVAS_H / CANVAS_W  -- see FPRenderer's flashlight aspect note

-- Must match FPRenderer's flashlight-chunk constants (same visual tolerance argument).
local EM_STRIDE = 4
local EM_FLAT   = 32
local FLAT_EPS  = 0.25 / 63

local WallStripWorker = {}

function WallStripWorker.Run(actor: Actor)
	-- Screen parent for this worker's strip label (set by ParallelWalls before parenting).
	local containerValue = actor:WaitForChild("Container") :: ObjectValue
	local container      = containerValue.Value

	-- Strip + texture state, filled by "init".
	local x0, x1 = 1, 0          -- inclusive global column range; empty until init
	local wallW, wallH = 0, 0    -- FULL wall-canvas dimensions (strip shares the math)
	local lutMax = 63
	local wallTex   = nil        -- array of { lut, w, h }
	local spriteTex = nil        -- array of { buf, w, h }

	-- Owned render surface.
	local editImg = nil
	local label   = nil
	local stripBuf = nil
	local stripW   = 0

	-- Per-row squared vertical view-relative angle (flashlight mode); sized on init,
	-- recomputed per render as pitch changes (mirrors FPRenderer._wallRelV2).
	local relV2 = nil

	actor:BindToMessage("init", function(cx0, cx1, ww, wh, lm, wt, st)
		x0, x1, wallW, wallH, lutMax = cx0, cx1, ww, wh, lm
		wallTex, spriteTex = wt, st
		stripW = x1 - x0 + 1

		if editImg then editImg:Destroy() end
		editImg = AssetService:CreateEditableImage({ Size = Vector2.new(stripW, wallH) })
		if not label then
			label = Instance.new("ImageLabel")
			label.Name                   = "WallStrip" .. tostring(actor:GetAttribute("BandIndex"))
			label.BackgroundTransparency = 1
			label.ScaleType              = Enum.ScaleType.Stretch
			label.ZIndex                 = 33  -- matches FPRenderer's wallCanvas layer
			label.Parent                 = container
		end
		-- The strip covers columns [x0, x1] of the full wall canvas, stretched like the
		-- single canvas would be.
		label.Position     = UDim2.fromScale((x0 - 1) / wallW, 0)
		label.Size         = UDim2.fromScale(stripW / wallW, 1)
		label.ImageContent = Content.fromObject(editImg)
		label.Visible      = true

		stripBuf = buffer.create(stripW * wallH * 4)
		relV2    = table.create(wallH, 0)
	end)

	actor:BindToMessageParallel("render", function(pitchOffset, fov, cols, cfg, sprites)
		if not stripBuf then return end

		local horizonPx  = wallH / 2 - (pitchOffset or 0) * (wallH / CANVAS_H)
		local planeScale = math.tan(fov * 0.5)

		local flashMode = cfg.flash == true
		local coneMode  = cfg.cone == true
		local usesCone  = flashMode or coneMode
		local coneAngle = cfg.coneAngle or 0
		local coneEdge  = cfg.coneEdge or 0
		-- Inlined flashlightTerm constants (see FPRenderer).
		local fOuter  = coneAngle + coneEdge
		local fOuter2 = fOuter * fOuter
		local fInner2 = coneAngle * coneAngle
		local fInvRim = if fOuter2 > fInner2 then 1 / (fOuter2 - fInner2) else 1e30

		if flashMode then
			local coneAspect = cfg.coneAspect or 1.0
			local vScale     = (fov * 0.5) * SCREEN_ASPECT / coneAspect
			local invHalfH   = 1 / (wallH * 0.5)
			local coneFollow = cfg.coneFollow or 1.0
			local vCenter    = horizonPx + coneFollow * (wallH * 0.5 - horizonPx)
			for row = 1, wallH do
				local relV = (row - vCenter) * invHalfH * vScale
				relV2[row] = relV * relV
			end
		end

		-- Zero the strip so columns with no wall stay fully transparent.
		buffer.fill(stripBuf, 0, 0, stripW * wallH * 4)
		local dstStep = stripW * 4

		-- ========================= WALL COLUMNS =========================
		for col = x0, x1 do
			local off  = (col - 1) * 16
			local kind = buffer.readu8(cols, off + 14)
			if kind == 0 then continue end

			local dist   = buffer.readf32(cols, off)
			local bA     = buffer.readf32(cols, off + 4)
			local plPart = buffer.readf32(cols, off + 8)

			local wallHeightPx = math.clamp(wallH / dist, 0, wallH * 4)
			local halfH        = wallHeightPx / 2
			local drawStart = math.max(1,     math.floor(horizonPx - halfH))
			local drawEnd   = math.min(wallH, math.floor(horizonPx + halfH))
			if drawEnd < drawStart then continue end

			local relH2col = 0
			if flashMode then
				local a = math.atan((2 * (col - 1) / wallW - 1) * planeScale)
				relH2col = a * a
			end
			local sCol = col - x0  -- strip-local 0-based column

			if kind >= 254 then
				-- Solid color (254) / grey fog fallback (255): per-row shading, u8 writes.
				local cr, cg, cb
				if kind == 254 then
					cr = buffer.readu8(cols, off + 12)
					cg = buffer.readu8(cols, off + 13)
					cb = buffer.readu8(cols, off + 15)
				end
				for row = drawStart, drawEnd do
					local bb = bA
					if flashMode then
						local t = (fOuter2 - relH2col - relV2[row]) * fInvRim
						if t > 1 then t = 1 elseif t < 0 then t = 0 end
						bb = bA + plPart * t
						if bb > 1 then bb = 1 end
					end
					local dstOff = ((row - 1) * stripW + sCol) * 4
					if kind == 254 then
						buffer.writeu8(stripBuf, dstOff,     math.floor(cr * bb))
						buffer.writeu8(stripBuf, dstOff + 1, math.floor(cg * bb))
						buffer.writeu8(stripBuf, dstOff + 2, math.floor(cb * bb))
					else
						local g = math.floor(bb * 140)
						buffer.writeu8(stripBuf, dstOff,     g)
						buffer.writeu8(stripBuf, dstOff + 1, g)
						buffer.writeu8(stripBuf, dstOff + 2, g)
					end
					buffer.writeu8(stripBuf, dstOff + 3, 255)
				end
				continue
			end

			local texData = wallTex and wallTex[kind]
			if not texData then continue end
			local texLUT      = texData.lut
			local texW        = texData.w
			local texH        = texData.h
			local levelStride = texW * texH * 4
			local texX        = buffer.readu16(cols, off + 12)

			local tyStep = texH / wallHeightPx
			local ty     = (drawStart - (horizonPx - halfH)) * tyStep
			local dstOff = ((drawStart - 1) * stripW + sCol) * 4

			-- RUN-length textured drawing — mirrors FPRenderer:RenderWalls exactly.
			local relH2A = if flashMode then fOuter2 - relH2col else 0
			local lvlOff = 0
			local bCur, bStep, bCount = 0, 0, math.huge
			if flashMode then
				local t0 = (relH2A - relV2[drawStart]) * fInvRim
				if t0 > 1 then t0 = 1 elseif t0 < 0 then t0 = 0 end
				bCur = bA + plPart * t0
				if bCur > 1 then bCur = 1 end
				bCount = 0
			else
				lvlOff = levelStride * math.floor(bA * lutMax + 0.5)
			end

			local row = drawStart
			while row <= drawEnd do
				if bCount == 0 then
					local nr = row + EM_STRIDE
					if nr > drawEnd then nr = drawEnd end
					local t = (relH2A - relV2[nr]) * fInvRim
					if t > 1 then t = 1 elseif t < 0 then t = 0 end
					local bNext = bA + plPart * t
					if bNext > 1 then bNext = 1 end
					local d = bNext - bCur
					if d < FLAT_EPS and d > -FLAT_EPS and nr < drawEnd then
						local fr = row + EM_FLAT
						if fr > drawEnd then fr = drawEnd end
						local tf = (relH2A - relV2[fr]) * fInvRim
						if tf > 1 then tf = 1 elseif tf < 0 then tf = 0 end
						local bFar = bA + plPart * tf
						if bFar > 1 then bFar = 1 end
						local df = bFar - bCur
						if df < FLAT_EPS and df > -FLAT_EPS then
							nr, bNext = fr, bFar
						end
					end
					if nr > row then
						bStep  = (bNext - bCur) / (nr - row)
						bCount = nr - row
					else
						bStep, bCount = 0, 1
					end
				end
				if flashMode then
					lvlOff = levelStride * math.floor(bCur * lutMax + 0.5)
				end

				local tyF  = math.floor(ty)
				local texY = tyF % texH
				local run = math.ceil((tyF + 1 - ty) / tyStep)
				local rem = drawEnd - row + 1
				if run > rem then run = rem end
				if run > bCount then run = bCount end

				local val = buffer.readu32(texLUT, lvlOff + (texY * texW + texX) * 4)
				for _ = 1, run do
					buffer.writeu32(stripBuf, dstOff, val)
					dstOff += dstStep
				end

				ty += tyStep * run
				row += run
				bCur += bStep * run
				bCount -= run
			end
		end

		-- ========================= SPRITES =========================
		-- Back-to-front (pre-sorted by the main thread); depth-tested per column against the
		-- packed wall distances; alpha >= 128 texels composed per run — mirrors RenderSprites.
		for _, s in ipairs(sprites) do
			local spriteH = s.h
			local spriteW = s.w
			local drawStartY = math.max(1,     math.floor(horizonPx - spriteH / 2))
			local drawEndY   = math.min(wallH, math.floor(horizonPx + spriteH / 2))
			local drawStartX = math.max(x0, math.floor(s.scrX - spriteW / 2))
			local drawEndX   = math.min(x1, math.floor(s.scrX + spriteW / 2))
			if drawEndY < drawStartY or drawEndX < drawStartX then continue end

			local texData = spriteTex and spriteTex[s.tex]
			if not texData then continue end
			local texBuf = texData.buf
			local texW   = texData.w
			local texH   = texData.h

			local sBase = s.base
			local sPL   = s.pl
			local srcW, srcH = s.sw, s.sh
			local sDepth  = s.d
			local vScaleT = srcH / spriteH
			local leftX   = s.scrX - spriteW / 2

			for scrX = drawStartX, drawEndX do
				-- Depth test against this column's wall (kind 0 = no wall = never occludes).
				local coff = (scrX - 1) * 16
				if buffer.readu8(cols, coff + 14) ~= 0
					and sDepth >= buffer.readf32(cols, coff) then
					continue
				end

				local angCol   = 1.0
				local relH2col = 0
				if usesCone then
					local a = math.atan((2 * (scrX - 1) / wallW - 1) * planeScale)
					if coneMode then
						local absRel = math.abs(a)
						if absRel <= coneAngle then
							angCol = 1.0
						elseif absRel <= coneAngle + coneEdge then
							angCol = 1 - (absRel - coneAngle) / coneEdge
						else
							angCol = 0
						end
					else
						relH2col = a * a
					end
				end

				local u = math.floor((scrX - leftX) / spriteW * srcW)
				u = math.clamp(u, 0, srcW - 1)
				local texX = (s.sx + u) % texW

				local relH2A = fOuter2 - relH2col
				local bCur, bStep, bCount = 0, 0, math.huge
				local bCol = 0
				if flashMode then
					local t0 = (relH2A - relV2[drawStartY]) * fInvRim
					if t0 > 1 then t0 = 1 elseif t0 < 0 then t0 = 0 end
					bCur = sBase + sPL * t0
					if bCur > 1 then bCur = 1 end
					bCount = 0
				else
					bCol = sBase + sPL * angCol
					if bCol > 1 then bCol = 1 end
				end

				local vAcc   = (drawStartY - (horizonPx - spriteH / 2)) * vScaleT
				local dstOff = ((drawStartY - 1) * stripW + (scrX - x0)) * 4
				local scrY   = drawStartY

				while scrY <= drawEndY do
					if bCount == 0 then
						local nr = scrY + EM_STRIDE
						if nr > drawEndY then nr = drawEndY end
						local t = (relH2A - relV2[nr]) * fInvRim
						if t > 1 then t = 1 elseif t < 0 then t = 0 end
						local bNext = sBase + sPL * t
						if bNext > 1 then bNext = 1 end
						local d = bNext - bCur
						if d < FLAT_EPS and d > -FLAT_EPS and nr < drawEndY then
							local fr = scrY + EM_FLAT
							if fr > drawEndY then fr = drawEndY end
							local tf = (relH2A - relV2[fr]) * fInvRim
							if tf > 1 then tf = 1 elseif tf < 0 then tf = 0 end
							local bFar = sBase + sPL * tf
							if bFar > 1 then bFar = 1 end
							local df = bFar - bCur
							if df < FLAT_EPS and df > -FLAT_EPS then
								nr, bNext = fr, bFar
							end
						end
						if nr > scrY then
							bStep  = (bNext - bCur) / (nr - scrY)
							bCount = nr - scrY
						else
							bStep, bCount = 0, 1
						end
					end
					local bb = if flashMode then bCur else bCol

					local vF = math.floor(vAcc)
					local v  = vF
					if v < 0 then v = 0 elseif v >= srcH then v = srcH - 1 end
					local run = math.ceil((vF + 1 - vAcc) / vScaleT)
					local rem = drawEndY - scrY + 1
					if run > rem then run = rem end
					if run > bCount then run = bCount end

					local texY   = (s.sy + v) % texH
					local srcOff = (texY * texW + texX) * 4

					local a = buffer.readu8(texBuf, srcOff + 3)
					if a >= 128 then
						local val = math.floor(buffer.readu8(texBuf, srcOff)     * bb)
							+ math.floor(buffer.readu8(texBuf, srcOff + 1) * bb) * 256
							+ math.floor(buffer.readu8(texBuf, srcOff + 2) * bb) * 65536
							+ a * 16777216
						for _ = 1, run do
							buffer.writeu32(stripBuf, dstOff, val)
							dstOff += dstStep
						end
					else
						dstOff += dstStep * run
					end

					vAcc += vScaleT * run
					scrY += run
					bCur += bStep * run
					bCount -= run
				end
			end
		end

		-- Instance mutation must happen serially; compute above ran in the parallel phase.
		task.synchronize()
		editImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(stripW, wallH), stripBuf)
	end)

	-- Signal ParallelWalls that bindings exist; it holds payloads until this flips.
	actor:SetAttribute("Ready", true)
end

return WallStripWorker
