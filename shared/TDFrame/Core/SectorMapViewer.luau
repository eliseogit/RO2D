--!native
-- SectorMapViewer: debug overlay that renders a SectorMap into an EditableImage —
-- the phase-1 "see the geometry before the engine can render it" tool. Toggled
-- from GameManager (M key cycles the registered test maps).
--
-- Sector interiors are painted by sampling GetSectorAt per pixel (deliberately:
-- the fill IS a visual test of point-in-sector — a hole in the fill or paint
-- bleeding through a wall means bad geometry or a bad query, exactly what this
-- phase needs to surface). Shade encodes floor height (dark = low, light = high).
-- Linedefs draw on top: white = one-sided solid wall, orange = two-sided portal.
-- Green dots = vertices, red dot = spawn point.
--
-- The per-pixel fill is O(pixels x sector boundary lines) interpreted — a few
-- hundred ms for SectorFlat at 320x180. Fine for a keypress-triggered debug view;
-- rebuilt only when the shown map changes.
local AssetService = game:GetService("AssetService")

local SectorMapViewer = {}
SectorMapViewer.__index = SectorMapViewer

local IMG_W, IMG_H = 320, 180  -- render resolution; stretched over the canvas
local MARGIN = 6               -- px kept clear around the map inside the image

local COL_VOID    = { 12, 12, 16 }
local FLOOR_DARK  = 45         -- grayscale ramp endpoints for the floor-height shade
local FLOOR_LIGHT = 185
local COL_SOLID   = { 235, 235, 235 }
local COL_PORTAL  = { 255, 150, 40 }
local COL_VERTEX  = { 70, 230, 110 }
local COL_SPAWN   = { 255, 70, 70 }

function SectorMapViewer.new(canvas)
	local self = setmetatable({}, SectorMapViewer)

	local frame = Instance.new("Frame")
	frame.Name                   = "SectorMapViewer"
	frame.Size                   = UDim2.fromScale(1, 1)
	frame.BackgroundColor3       = Color3.fromRGB(8, 8, 10)
	frame.BorderSizePixel        = 0
	frame.ZIndex                 = 60  -- above SectorMinimap (49), below pause (85) / fade (100)
	frame.Visible                = false
	frame.Parent                 = canvas

	local img = AssetService:CreateEditableImage({ Size = Vector2.new(IMG_W, IMG_H) })
	local label = Instance.new("ImageLabel")
	label.Name                   = "MapImage"
	label.Size                   = UDim2.fromScale(1, 0.94)
	label.Position               = UDim2.fromScale(0, 0.06)
	label.BackgroundTransparency = 1
	label.ScaleType              = Enum.ScaleType.Fit
	label.ResampleMode           = Enum.ResamplerMode.Pixelated
	label.ImageContent           = Content.fromObject(img)
	label.ZIndex                 = 61
	label.Parent                 = frame

	local title = Instance.new("TextLabel")
	title.Name                   = "Title"
	title.Size                   = UDim2.fromScale(1, 0.05)
	title.Position               = UDim2.fromScale(0, 0.005)
	title.BackgroundTransparency = 1
	title.TextColor3             = Color3.fromRGB(230, 230, 230)
	title.Font                   = Enum.Font.Code
	title.TextSize               = 13
	title.TextXAlignment         = Enum.TextXAlignment.Left
	title.ZIndex                 = 61
	title.Parent                 = frame

	self._frame  = frame
	self._img    = img
	self._title  = title
	self._buf    = buffer.create(IMG_W * IMG_H * 4)
	self._shown  = nil  -- SectorMap currently rendered into the buffer
	return self
end

local function putPixel(buf, x, y, r, g, b)
	if x < 0 or x >= IMG_W or y < 0 or y >= IMG_H then return end
	local off = (y * IMG_W + x) * 4
	buffer.writeu8(buf, off, r)
	buffer.writeu8(buf, off + 1, g)
	buffer.writeu8(buf, off + 2, b)
	buffer.writeu8(buf, off + 3, 255)
end

-- Integer Bresenham; endpoints already in image space.
local function drawLine(buf, x0, y0, x1, y1, c)
	local dx = math.abs(x1 - x0)
	local dy = -math.abs(y1 - y0)
	local sx = if x0 < x1 then 1 else -1
	local sy = if y0 < y1 then 1 else -1
	local err = dx + dy
	while true do
		putPixel(buf, x0, y0, c[1], c[2], c[3])
		if x0 == x1 and y0 == y1 then break end
		local e2 = 2 * err
		if e2 >= dy then
			err += dy
			x0 += sx
		end
		if e2 <= dx then
			err += dx
			y0 += sy
		end
	end
end

local function drawDot(buf, x, y, c)
	for oy = -1, 1 do
		for ox = -1, 1 do
			putPixel(buf, x + ox, y + oy, c[1], c[2], c[3])
		end
	end
end

-- Renders `map` (a SectorMap) into the buffer and shows the overlay.
function SectorMapViewer:ShowMap(map)
	self._frame.Visible = true
	if self._shown == map then return end  -- toggle-back: buffer already holds it
	self._shown = map

	local bounds = map.bounds
	local mapW = bounds.Max.X - bounds.Min.X
	local mapH = bounds.Max.Y - bounds.Min.Y
	local scale = math.min((IMG_W - 2 * MARGIN) / mapW, (IMG_H - 2 * MARGIN) / mapH)
	-- Center the fitted map inside the image.
	local ox = (IMG_W - mapW * scale) / 2
	local oy = (IMG_H - mapH * scale) / 2
	local function toImgX(wx) return math.floor(ox + (wx - bounds.Min.X) * scale + 0.5) end
	local function toImgY(wy) return math.floor(oy + (wy - bounds.Min.Y) * scale + 0.5) end

	-- Floor-height shade ramp over the map's actual floor range.
	local minF, maxF = math.huge, -math.huge
	for _, s in ipairs(map.sectors) do
		if s.floorZ < minF then minF = s.floorZ end
		if s.floorZ > maxF then maxF = s.floorZ end
	end
	local invRange = if maxF > minF then 1 / (maxF - minF) else 0

	-- Fill pass: sample the sector under each pixel center.
	local buf = self._buf
	local invScale = 1 / scale
	for py = 0, IMG_H - 1 do
		local wy = bounds.Min.Y + (py + 0.5 - oy) * invScale
		for px = 0, IMG_W - 1 do
			local wx = bounds.Min.X + (px + 0.5 - ox) * invScale
			local si = map:GetSectorAt(wx, wy)
			local r, g, b
			if si then
				local t = (map.sectors[si].floorZ - minF) * invRange
				local shade = math.floor(FLOOR_DARK + t * (FLOOR_LIGHT - FLOOR_DARK))
				r, g, b = shade, shade, shade
			else
				r, g, b = COL_VOID[1], COL_VOID[2], COL_VOID[3]
			end
			local off = (py * IMG_W + px) * 4
			buffer.writeu8(buf, off, r)
			buffer.writeu8(buf, off + 1, g)
			buffer.writeu8(buf, off + 2, b)
			buffer.writeu8(buf, off + 3, 255)
		end
	end

	-- Linedefs over the fill: portals orange, solid walls white.
	for _, L in ipairs(map.lines) do
		drawLine(buf,
			toImgX(L.x1), toImgY(L.y1), toImgX(L.x2), toImgY(L.y2),
			if L.twoSided then COL_PORTAL else COL_SOLID)
	end

	-- Vertices and spawn.
	for _, v in ipairs(map.vertices) do
		putPixel(buf, toImgX(v.x), toImgY(v.y), COL_VERTEX[1], COL_VERTEX[2], COL_VERTEX[3])
	end
	if map.data.spawnX then
		drawDot(buf, toImgX(map.data.spawnX), toImgY(map.data.spawnY), COL_SPAWN)
	end

	self._img:WritePixelsBuffer(Vector2.new(0, 0), Vector2.new(IMG_W, IMG_H), buf)

	local floors = if maxF > minF
		then string.format("floors %g..%g", minF, maxF)
		else string.format("floor %g", minF)
	self._title.Text = string.format(
		"  [M] sector map: %s — %d sectors, %d linedefs, %d vertices, %s (white=wall orange=portal)",
		map.name, #map.sectors, #map.lines, #map.vertices, floors)
end

function SectorMapViewer:Hide()
	self._frame.Visible = false
end

function SectorMapViewer:IsVisible(): boolean
	return self._frame.Visible
end

return SectorMapViewer
