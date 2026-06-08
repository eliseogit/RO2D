--!native
-- FPRenderer: renders 3-D view.
-- The unified surface canvas (floor + ceiling) and wall canvas are allocated once in the
-- constructor. Render methods only mutate existing properties — no Instance.new in the hot path.
-- roomData is optional. When present, wall colors/textures are driven by GetWallAppearance
-- using the tileX/tileY coords returned by RaycastEngine slices. When absent (or when the
-- room has no matching texture set in TileTypes) the renderer falls back to the grey fog formula.

-- IMPORTANT NOTE FOR TEXTURE: 
-- Ensure textures are uploaded by YOU
-- Roblox will fail to fetch any textures that you do not have ownership over.
local GetWallAppearance = require(script.Parent.GetWallAppearance)

local FPRenderer = {}
FPRenderer.__index = FPRenderer

local CANVAS_H  = 540   -- canvas height in pixels
local MAX_DIST  = 20    -- tile units beyond which walls darken to black
local SIDE_DARK = 0.7   -- brightness multiplier for Y-axis wall faces (side=1), simulating directional shading
local TILE_SIZE = 16    -- world pixels per tile; must match RaycastEngine
local WALL_H    = 540   -- wall buffer height; never changes

-- roomData may be nil; pass it in (or call :SetRoomData later) to enable appearance colors.
function FPRenderer.new(canvas, roomData)
	local self = setmetatable({}, FPRenderer)
	self._roomData  = roomData  -- may be nil; updated via SetRoomData on room transitions
	self._tileTypes = nil       -- set via SetTileTypes(); required for wall appearance lookup

	local container = Instance.new("Frame")
	container.Name = "FPContainer"
	container.Size = UDim2.fromScale(1, 1)
	container.BackgroundTransparency = 1
	container.ZIndex = 30
	container.Visible = false
	container.ClipsDescendants = false
	container.Parent = canvas

	-- Single ImageLabel backed by a unified EditableImage that renders both floor and ceiling
	-- in one pass. Eliminates horizon synchronization between two separate canvases.
	-- Hidden until InitSurfaceTextures() links the render target successfully.
	local surfaceCanvas = Instance.new("ImageLabel")
	surfaceCanvas.Name                   = "SurfaceCanvas"
	surfaceCanvas.Size                   = UDim2.fromScale(1, 1)
	surfaceCanvas.Position               = UDim2.fromScale(0, 0)
	surfaceCanvas.BackgroundTransparency = 1
	surfaceCanvas.ScaleType              = Enum.ScaleType.Stretch
	surfaceCanvas.ZIndex                 = 31
	surfaceCanvas.Visible                = false
	surfaceCanvas.Parent                 = container

	-- Single ImageLabel backed by a wall EditableImage at WALL_W × WALL_H.
	-- Hidden until InitWallTextures() links the render target successfully.
	local wallCanvas = Instance.new("ImageLabel")
	wallCanvas.Name                   = "WallCanvas"
	wallCanvas.Size                   = UDim2.fromScale(1, 1)
	wallCanvas.Position               = UDim2.fromScale(0, 0)
	wallCanvas.BackgroundTransparency = 1
	wallCanvas.ScaleType              = Enum.ScaleType.Stretch
	wallCanvas.ZIndex                 = 33
	wallCanvas.Visible                = false
	wallCanvas.Parent                 = container

	self._surfaceW         = 240     -- Medium default
	self._surfaceH         = 135     -- Medium default
	self._wallW            = 180     -- Medium default
	self._wallH            = WALL_H  -- wall height never changes
	self._surfaceRate      = 2       -- Medium default: render every 2 frames
	self._container        = container
	self._surfaceCanvas    = surfaceCanvas
	self._surfaceEditImg   = nil
	self._surfaceBuffer    = nil
	self._floorTexPixels   = nil
	self._floorTexW        = 0
	self._floorTexH        = 0
	self._ceilingTexPixels = nil
	self._ceilingTexW      = 0
	self._ceilingTexH      = 0
	self._wallCanvas       = wallCanvas
	self._wallEditImg      = nil
	self._wallTexCache     = {}
	self._wallBuffer       = nil
	self._depthBuffer      = nil  -- per-column wall distance for sprite occlusion; allocated in InitWallTextures
	self._spriteTexCache   = {}   -- keyed by asset ID string; same pattern as _wallTexCache
	self._surfaceFrame     = 0  -- incremented each RenderSurfaces call; odd frames skip the render
	return self
end

-- Call this when the active room changes so wall colors/textures reflect the new room's textureSet.
function FPRenderer:SetRoomData(roomData)
	self._roomData = roomData
end

-- Provides the global TileTypes table used by GetWallAppearance. Call once after construction;
-- TileTypes is room-independent so it does not need to be updated on room transitions.
function FPRenderer:SetTileTypes(tileTypes)
	self._tileTypes = tileTypes
end

function FPRenderer:SetQuality(tier, raycastEngine)
	local QUALITY_PRESETS = {
		Low    = { surfaceW = 120, surfaceH = 68,  surfaceRate = 3, wallW = 120 },
		Medium = { surfaceW = 240, surfaceH = 135, surfaceRate = 2, wallW = 180 },
		High   = { surfaceW = 480, surfaceH = 270, surfaceRate = 1, wallW = 240 },
		Ultra  = { surfaceW = 480, surfaceH = 540, surfaceRate = 1, wallW = 240 },
	}
	local preset = QUALITY_PRESETS[tier]
	if not preset then
		warn("FPRenderer:SetQuality — unknown tier:", tier)
		return
	end
	self._surfaceW     = preset.surfaceW
	self._surfaceH     = preset.surfaceH
	self._surfaceRate  = preset.surfaceRate
	self._wallW        = preset.wallW
	self._surfaceFrame = 0  -- reset frame counter so new rate takes effect immediately

	if raycastEngine then
		raycastEngine:RebuildRays(self._wallW, raycastEngine._fov)
	end

	if self._surfaceEditImg then
		self._surfaceEditImg:Destroy()
		local AssetService = game:GetService("AssetService")
		local newSurface = AssetService:CreateEditableImage({
			Size = Vector2.new(self._surfaceW, self._surfaceH)
		})
		self._surfaceEditImg             = newSurface
		self._surfaceCanvas.ImageContent = Content.fromObject(newSurface)
		self._surfaceBuffer              = buffer.create(self._surfaceW * self._surfaceH * 4)
	end
	if self._wallEditImg then
		self._wallEditImg:Destroy()
		local AssetService = game:GetService("AssetService")
		local newWall = AssetService:CreateEditableImage({
			Size = Vector2.new(self._wallW, WALL_H)
		})
		self._wallEditImg             = newWall
		self._wallCanvas.ImageContent = Content.fromObject(newWall)
		self._wallBuffer              = buffer.create(self._wallW * WALL_H * 4)
		self._depthBuffer             = table.create(self._wallW, math.huge)
	end
end

function FPRenderer:GetWallW()
	return self._wallW
end

-- Renders wall geometry into the wall EditableImage per-pixel with correct V coordinate mapping.
function FPRenderer:RenderWalls(slices, pitchOffset)
	if not self._wallEditImg or not self._wallBuffer then return end

	local wallW  = self._wallW
	local wallH  = WALL_H
	local outBuf = self._wallBuffer

	-- Zero the buffer so columns with no wall hit are fully transparent.
	buffer.fill(outBuf, 0, 0, wallW * wallH * 4)

	-- Reset depth buffer to infinity so columns with no wall hit don't occlude sprites.
	local depthBuffer = self._depthBuffer
	if depthBuffer then
		for i = 1, wallW do
			depthBuffer[i] = math.huge
		end
	end

	local appearanceCache = {}

	-- po is trusted: FPController clamps _pitchAngle so |pitchOffset| <= CANVAS_H * 0.75.
	-- horizonPx matches the RenderSurfaces formula: scale pitch from canvas pixels
	-- into wall-buffer pixels and offset from the buffer's vertical centre.
	local po        = pitchOffset or 0
	local horizonPx = wallH / 2 - po * (wallH / CANVAS_H)

	for col = 1, wallW do
		local slice = slices[col]
		if not slice then continue end

		local dist = slice.distance
		local side = slice.side
		local u    = slice.u or 0

		-- Store wall distance for sprite depth testing.
		if depthBuffer then
			depthBuffer[col] = dist
		end

		-- Projected wall height in buffer pixels.
		local wallHeightPx = math.clamp(wallH / dist, 0, wallH * 4)
		local halfH        = wallHeightPx / 2
		-- drawStart/drawEnd in buffer pixel space, clamped to buffer bounds.
		local drawStart = math.max(1,     math.floor(horizonPx - halfH))
		local drawEnd   = math.min(wallH, math.floor(horizonPx + halfH))

		-- Distance fog + side shading.
		local b = math.clamp(1 - dist / MAX_DIST, 0, 1) *
		          (if side == 1 then SIDE_DARK else 1)

		-- Resolve wall appearance for this column.
		local texData = nil
		if self._roomData and slice.tileX and slice.tileX >= 0 and slice.tileY >= 0 then
			local cacheKey   = slice.tileY * 10000 + slice.tileX
			local appearance = appearanceCache[cacheKey]
			if not appearance then
				appearance = GetWallAppearance(
					self._roomData, self._tileTypes, slice.tileY + 1, slice.tileX + 1
				)
				appearanceCache[cacheKey] = appearance
			end
			local texId = appearance.textures and appearance.textures.face
			if texId then
				texData = self._wallTexCache[texId]
			end
			-- If no texture found in cache, fall back to solid colored pixels.
			if not texData then
				local c  = appearance.color
				local r  = math.floor(c.R * 255 * b)
				local g  = math.floor(c.G * 255 * b)
				local bv = math.floor(c.B * 255 * b)
				for py = drawStart, drawEnd do
					local dstOff = ((py - 1) * wallW + (col - 1)) * 4
					buffer.writeu8(outBuf, dstOff,     r)
					buffer.writeu8(outBuf, dstOff + 1, g)
					buffer.writeu8(outBuf, dstOff + 2, bv)
					buffer.writeu8(outBuf, dstOff + 3, 255)
				end
				continue
			end
		else
			-- No roomData: grey fog fallback.
			local g = math.floor(b * 140)
			for py = drawStart, drawEnd do
				local dstOff = ((py - 1) * wallW + (col - 1)) * 4
				buffer.writeu8(outBuf, dstOff,     g)
				buffer.writeu8(outBuf, dstOff + 1, g)
				buffer.writeu8(outBuf, dstOff + 2, g)
				buffer.writeu8(outBuf, dstOff + 3, 255)
			end
			continue
		end

		-- Textured wall column: sample V coordinate per pixel.
		local texPixels = texData.pixels
		local texW      = texData.w
		local texH      = texData.h
		-- texX: horizontal texture coordinate from U.
		local texX = math.floor(u * texW) % texW

		for py = drawStart, drawEnd do
			-- V coordinate: maps screen pixel to texture row.
			-- (py - (horizonPx - halfH)) / wallHeightPx gives [0,1] within the wall.
			local v    = (py - (horizonPx - halfH)) / wallHeightPx
			local texY = math.floor(v * texH) % texH

			local srcIdx = (texY * texW + texX) * 4 + 1
			local r  = math.floor(texPixels[srcIdx]     * b)
			local g  = math.floor(texPixels[srcIdx + 1] * b)
			local bv = math.floor(texPixels[srcIdx + 2] * b)
			local a  = texPixels[srcIdx + 3]

			local dstOff = ((py - 1) * wallW + (col - 1)) * 4
			buffer.writeu8(outBuf, dstOff, r)
			buffer.writeu8(outBuf, dstOff + 1, g)
			buffer.writeu8(outBuf, dstOff + 2, bv)
			buffer.writeu8(outBuf, dstOff + 3, a)
		end
	end

	self._wallEditImg:WritePixelsBuffer(
		Vector2.new(0, 0), Vector2.new(wallW, wallH), outBuf
	)
end

-- Called once after construction (and again on room transitions) to load all unique wall
-- textures from TileTypes for the room's textureSet and create the wall render target and
-- reusable buffer. Runs async so the caller is not blocked.
function FPRenderer:InitWallTextures(roomData, tileTypes)
	local AssetService = game:GetService("AssetService")

	local renderTarget = AssetService:CreateEditableImage({
		Size = Vector2.new(self._wallW, WALL_H)
	})
	self._wallEditImg = renderTarget
	self._wallCanvas.ImageContent = Content.fromObject(renderTarget)

	-- Pre-allocate reusable buffer — avoids 1MB+ allocation per frame.
	self._wallBuffer = buffer.create(self._wallW * WALL_H * 4)

	-- Pre-allocate depth buffer matching wall width.
	-- Stores wall distance per column for sprite occlusion testing.
	self._depthBuffer = table.create(self._wallW, math.huge)

	-- Visible once the render target is linked; grey fog works even without textures.
	self._wallCanvas.Visible = true

	self._wallTexCache = {}
	if not tileTypes or not roomData then return end

	local setName = roomData.textureSet
	if not setName then return end

	-- Load all unique textures from TileTypes for the room's texture set.
	for _, tileDef in pairs(tileTypes) do
		local textureSet = tileDef.textureSets and tileDef.textureSets[setName]
		local texId      = textureSet and textureSet.textures and textureSet.textures.face
		if texId and not self._wallTexCache[texId] then
			local ok, result = pcall(function()
				return AssetService:CreateEditableImageAsync(texId)
			end)
			if ok then
				local texSize = result.Size
				local texW    = texSize.X
				local texH    = texSize.Y
				-- Pre-cache entire texture as a flat byte table [0-255].
				-- Per-frame ReadPixelsBuffer calls would stall the render thread.
				-- Layout: pixel (x,y) starts at 1-based index (y*texW + x)*4 + 1.
				local rawBuf = result:ReadPixelsBuffer(
					Vector2.new(0, 0), Vector2.new(texW, texH)
				)
				local pixels = table.create(texW * texH * 4)
				for i = 1, texW * texH * 4 do
					pixels[i] = buffer.readu8(rawBuf, i - 1)
				end
				self._wallTexCache[texId] = { pixels = pixels, w = texW, h = texH }
			else
				warn("FPRenderer: failed to load wall texture:", texId, result)
			end
		end
	end
end

-- Called once after construction (and again on room transitions) to load both the floor and
-- ceiling textures and create the unified render target. Runs async; surfaceCanvas stays
-- hidden until the render target is linked. Floor texture is resolved from TileTypes[1] using
-- the room's textureSet; ceiling still comes from roomData.ceiling. Either may resolve to nil.
function FPRenderer:InitSurfaceTextures(roomData, tileTypes, ceilingTexId)
	local AssetService = game:GetService("AssetService")

	-- Resolve floor texture from TileTypes using room's textureSet.
	local setName    = roomData and roomData.textureSet
	local floorDef   = tileTypes and tileTypes[1]
	local floorSet   = floorDef and setName and floorDef.textureSets and floorDef.textureSets[setName]
	local floorTexId = floorSet and floorSet.textures and floorSet.textures.face

	local renderTarget = AssetService:CreateEditableImage({
		Size = Vector2.new(self._surfaceW, self._surfaceH)
	})
	self._surfaceEditImg             = renderTarget
	self._surfaceCanvas.ImageContent = Content.fromObject(renderTarget)
	self._surfaceCanvas.Visible      = true
	-- Pre-allocate reusable buffer — avoids 1MB allocation per frame in RenderSurfaces.
	self._surfaceBuffer              = buffer.create(self._surfaceW * self._surfaceH * 4)

	if floorTexId then
		local ok, result = pcall(function()
			return AssetService:CreateEditableImageAsync(floorTexId)
		end)
		if ok then
			local texSize = result.Size
			local texW    = texSize.X
			local texH    = texSize.Y
			local rawBuf    = result:ReadPixelsBuffer(Vector2.new(0, 0), Vector2.new(texW, texH))
			local texPixels = table.create(texW * texH * 4)
			for i = 1, texW * texH * 4 do
				texPixels[i] = buffer.readu8(rawBuf, i - 1)
			end
			self._floorTexPixels = texPixels
			self._floorTexW      = texW
			self._floorTexH      = texH
		else
			warn("FPRenderer: failed to load floor texture:", result)
			self._floorTexPixels = nil
		end
	end

	if ceilingTexId then
		local ok, result = pcall(function()
			return AssetService:CreateEditableImageAsync(ceilingTexId)
		end)
		if ok then
			local texSize = result.Size
			local texW    = texSize.X
			local texH    = texSize.Y
			local rawBuf    = result:ReadPixelsBuffer(Vector2.new(0, 0), Vector2.new(texW, texH))
			local texPixels = table.create(texW * texH * 4)
			for i = 1, texW * texH * 4 do
				texPixels[i] = buffer.readu8(rawBuf, i - 1)
			end
			self._ceilingTexPixels = texPixels
			self._ceilingTexW      = texW
			self._ceilingTexH      = texH
		else
			warn("FPRenderer: failed to load ceiling texture:", result)
			self._ceilingTexPixels = nil
		end
	end
end

-- Renders floor and ceiling into the unified surface EditableImage in a single scanline pass.
-- Scanlines above horizonPx → ceiling; below → floor; at horizon → transparent.
function FPRenderer:RenderSurfaces(px, py, angle, fov, pitchOffset)
	if not self._surfaceEditImg then return end

	self._surfaceFrame += 1
	if self._surfaceFrame % self._surfaceRate ~= 0 then return end

	local surfaceW = self._surfaceW
	local surfaceH = self._surfaceH

	local posX = px / TILE_SIZE
	local posY = py / TILE_SIZE

	local dirX       = math.cos(angle)
	local dirY       = math.sin(angle)
	local halfFov    = fov / 2
	local planeScale = math.tan(halfFov)
	local planeX     = -dirY * planeScale
	local planeY     =  dirX * planeScale

	local rayDirX0 = dirX - planeX
	local rayDirY0 = dirY - planeY
	local rayDirX1 = dirX + planeX
	local rayDirY1 = dirY + planeY

	local posZ      = surfaceH / 2
	-- Scale pitch offset from canvas pixels to surface-buffer pixels.
	local horizonPx = posZ - (pitchOffset or 0) * (surfaceH / CANVAS_H)

	local floorTexPixels   = self._floorTexPixels
	local floorTexW        = self._floorTexW
	local floorTexH        = self._floorTexH
	local ceilingTexPixels = self._ceilingTexPixels
	local ceilingTexW      = self._ceilingTexW
	local ceilingTexH      = self._ceilingTexH

	local outBuf = self._surfaceBuffer
	buffer.fill(outBuf, 0, 0, surfaceW * surfaceH * 4)

	for screenY = 1, surfaceH do
		local p = screenY - horizonPx

		if p > 0 and floorTexPixels then
			-- Floor scanline: perspective row distance from horizon.
			local rowDistance = posZ / p
			local stepX  = rowDistance * (rayDirX1 - rayDirX0) / surfaceW
			local stepY  = rowDistance * (rayDirY1 - rayDirY0) / surfaceW
			local floorX = posX + rowDistance * rayDirX0
			local floorY = posY + rowDistance * rayDirY0

			for screenX = 1, surfaceW do
				local tx = math.floor(floorTexW * (floorX - math.floor(floorX))) % floorTexW
				local ty = math.floor(floorTexH * (floorY - math.floor(floorY))) % floorTexH
				local srcIdx = (ty * floorTexW + tx) * 4 + 1
				local dstOff = ((screenY - 1) * surfaceW + (screenX - 1)) * 4
				buffer.writeu8(outBuf, dstOff,     floorTexPixels[srcIdx])
				buffer.writeu8(outBuf, dstOff + 1, floorTexPixels[srcIdx + 1])
				buffer.writeu8(outBuf, dstOff + 2, floorTexPixels[srcIdx + 2])
				buffer.writeu8(outBuf, dstOff + 3, floorTexPixels[srcIdx + 3])
				floorX += stepX
				floorY += stepY
			end
		elseif p < 0 and ceilingTexPixels then
			-- Ceiling scanline: mirror of floor with distance from horizon going upward.
			local rowDistance = posZ / math.abs(p)
			local stepX  = rowDistance * (rayDirX1 - rayDirX0) / surfaceW
			local stepY  = rowDistance * (rayDirY1 - rayDirY0) / surfaceW
			local floorX = posX + rowDistance * rayDirX0
			local floorY = posY + rowDistance * rayDirY0

			for screenX = 1, surfaceW do
				local tx = math.floor(ceilingTexW * (floorX - math.floor(floorX))) % ceilingTexW
				local ty = math.floor(ceilingTexH * (floorY - math.floor(floorY))) % ceilingTexH
				local srcIdx = (ty * ceilingTexW + tx) * 4 + 1
				local dstOff = ((screenY - 1) * surfaceW + (screenX - 1)) * 4
				buffer.writeu8(outBuf, dstOff,     ceilingTexPixels[srcIdx])
				buffer.writeu8(outBuf, dstOff + 1, ceilingTexPixels[srcIdx + 1])
				buffer.writeu8(outBuf, dstOff + 2, ceilingTexPixels[srcIdx + 2])
				buffer.writeu8(outBuf, dstOff + 3, ceilingTexPixels[srcIdx + 3])
				floorX += stepX
				floorY += stepY
			end
		else
			-- Horizon row or no texture: buffer.fill already zeroed this row, skip it.
			continue
		end
	end

	self._surfaceEditImg:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(surfaceW, surfaceH), outBuf)
end

-- Loads all unique sprite textures referenced by spriteStates into _spriteTexCache.
-- Mirrors the InitWallTextures pattern: pcall + ReadPixelsBuffer + flat byte table per texture.
-- Both kind="asset" (asset ID) and kind="sheet" (sheet ID) entries are loaded.
function FPRenderer:InitSpriteTextures(spriteStates)
	local AssetService = game:GetService("AssetService")
	self._spriteTexCache = {}
	if not spriteStates then return end

	-- Collect all unique asset IDs from sprite states.
	local seen = {}
	for _, state in ipairs(spriteStates) do
		local assetData = state.asset
		if not assetData then continue end

		local assetId = nil
		if assetData.kind == "asset" then
			assetId = assetData.asset
		elseif assetData.kind == "sheet" then
			assetId = assetData.sheet
		end

		if assetId and assetId ~= "" and not seen[assetId] then
			seen[assetId] = true
			local ok, result = pcall(function()
				return AssetService:CreateEditableImageAsync(assetId)
			end)
			if ok then
				local texSize = result.Size
				local texW    = texSize.X
				local texH    = texSize.Y
				local rawBuf  = result:ReadPixelsBuffer(
					Vector2.new(0, 0), Vector2.new(texW, texH)
				)
				local pixels = table.create(texW * texH * 4)
				for i = 1, texW * texH * 4 do
					pixels[i] = buffer.readu8(rawBuf, i - 1)
				end
				self._spriteTexCache[assetId] = { pixels = pixels, w = texW, h = texH }
			else
				warn("FPRenderer: failed to load sprite texture:", assetId, result)
			end
		end
	end
end

-- Renders billboard sprites into the wall buffer with per-column depth testing.
-- Sprites overdraw walls where they are closer than the wall distance recorded by RenderWalls.
-- Painter's algorithm: sprites are sorted back-to-front so closer sprites correctly overwrite farther.
-- Commits the wall buffer at the end — RenderWalls' earlier commit is harmlessly overwritten.
function FPRenderer:RenderSprites(spriteStates, px, py, angle, fov, pitchOffset)
	if not self._wallEditImg or not self._wallBuffer then return end
	if not spriteStates or #spriteStates == 0 then return end
	if not self._depthBuffer then return end

	local wallW       = self._wallW
	local wallH       = WALL_H
	local outBuf      = self._wallBuffer
	local depthBuffer = self._depthBuffer

	-- po is trusted: FPController owns the pitch limit. horizonPx mirrors the
	-- RenderSurfaces formula so sprites and floor/ceiling share the same horizon.
	local po        = pitchOffset or 0
	local horizonPx = wallH / 2 - po * (wallH / CANVAS_H)

	-- Camera basis vectors for sprite projection.
	local dirX       = math.cos(angle)
	local dirY       = math.sin(angle)
	local halfFov    = fov / 2
	local planeScale = math.tan(halfFov)
	local planeX     = -dirY * planeScale
	local planeY     =  dirX * planeScale

	-- Convert player position to tile units.
	local posX = px / TILE_SIZE
	local posY = py / TILE_SIZE

	-- Sort sprites back-to-front (painter's algorithm) so closer sprites
	-- correctly overwrite farther ones in the same column.
	local sorted = table.create(#spriteStates)
	for i, state in ipairs(spriteStates) do
		local sx  = state.x / TILE_SIZE
		local sy  = state.y / TILE_SIZE
		local dx  = sx - posX
		local dy  = sy - posY
		sorted[i] = { state = state, dist2 = dx*dx + dy*dy }
	end
	table.sort(sorted, function(a, b) return a.dist2 > b.dist2 end)

	for _, entry in ipairs(sorted) do
		local state = entry.state
		local def   = state.spriteDef

		-- Sprite world position in tile units.
		local sx = state.x / TILE_SIZE
		local sy = state.y / TILE_SIZE

		-- Translate sprite relative to player.
		local relX = sx - posX
		local relY = sy - posY

		-- Transform into camera space using inverse camera matrix.
		-- invDet: inverse of the determinant of the camera matrix.
		local invDet = 1 / (planeX * dirY - dirX * planeY)
		local transformX = invDet * ( dirY * relX - dirX * relY)
		local transformY = invDet * (-planeY * relX + planeX * relY)

		-- transformY is the depth in camera space. Skip if behind player.
		if transformY <= 0 then continue end

		-- Screen X center of the sprite.
		local spriteScrX = math.floor((wallW / 2) * (1 + transformX / transformY))

		-- Projected sprite height and width in buffer pixels.
		-- def.height and def.width are in tile units.
		local spriteH = math.abs(math.floor(wallH / transformY * def.height))
		local spriteW = math.abs(math.floor(wallW / transformY * def.width))

		-- Vertical draw range centered on horizon.
		local drawStartY = math.max(1,     math.floor(horizonPx - spriteH / 2))
		local drawEndY   = math.min(wallH, math.floor(horizonPx + spriteH / 2))

		-- Horizontal draw range.
		local drawStartX = math.max(1,     math.floor(spriteScrX - spriteW / 2))
		local drawEndX   = math.min(wallW, math.floor(spriteScrX + spriteW / 2))

		-- Resolve texture data.
		local assetData = state.asset
		if not assetData then continue end

		local assetId = if assetData.kind == "sheet" then assetData.sheet else assetData.asset
		if not assetId or assetId == "" then continue end

		local texData = self._spriteTexCache[assetId]
		if not texData then continue end

		local texPixels = texData.pixels
		local texW      = texData.w
		local texH      = texData.h

		-- For sprite sheets, calculate source rect offset.
		local srcOffsetX = 0
		local srcOffsetY = 0
		local srcW       = texW
		local srcH       = texH
		if assetData.kind == "sheet" and assetData.frameSize and assetData.offset then
			srcOffsetX = assetData.offset.X
			srcOffsetY = assetData.offset.Y
			srcW       = assetData.frameSize.X
			srcH       = assetData.frameSize.Y
		end

		-- Draw sprite columns.
		for scrX = drawStartX, drawEndX do
			-- Depth test: only draw if sprite is closer than wall at this column.
			if transformY >= depthBuffer[scrX] then continue end

			-- U coordinate within the sprite [0, srcW).
			local u = math.floor(
				(scrX - (spriteScrX - spriteW / 2)) / spriteW * srcW
			)
			u = math.clamp(u, 0, srcW - 1)

			-- Map source U to texture pixel X.
			local texX = (srcOffsetX + u) % texW

			for scrY = drawStartY, drawEndY do
				-- V coordinate within the sprite [0, srcH).
				local v = math.floor(
					(scrY - (horizonPx - spriteH / 2)) / spriteH * srcH
				)
				v = math.clamp(v, 0, srcH - 1)

				-- Map source V to texture pixel Y.
				local texY = (srcOffsetY + v) % texH

				local srcIdx = (texY * texW + texX) * 4 + 1
				local a = texPixels[srcIdx + 3]

				-- Skip transparent pixels.
				if a < 128 then continue end

				local dstOff = ((scrY - 1) * wallW + (scrX - 1)) * 4
				buffer.writeu8(outBuf, dstOff,     texPixels[srcIdx])
				buffer.writeu8(outBuf, dstOff + 1, texPixels[srcIdx + 1])
				buffer.writeu8(outBuf, dstOff + 2, texPixels[srcIdx + 2])
				buffer.writeu8(outBuf, dstOff + 3, a)
			end
		end
	end

	-- Commit updated buffer — sprites and walls are now composited together.
	self._wallEditImg:WritePixelsBuffer(
		Vector2.new(0, 0), Vector2.new(wallW, wallH), outBuf
	)
end

function FPRenderer:Show() self._container.Visible = true  end
function FPRenderer:Hide() self._container.Visible = false end

return FPRenderer
