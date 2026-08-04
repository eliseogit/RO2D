-- SectorMinimap: small always-on-screen HUD widget during normal play — a
-- miniature top-down outline of the current map plus a player dot + facing
-- line, distinct from the full-screen editor view (SectorEditOverlay).
--
-- Parented to SCREENGUI, not canvas (same reasoning as SectorEditPanel):
-- GameManager's enterFpView() sets canvas.Visible = false to reveal the real
-- 3-D viewport, so anything meant to show in BOTH views must live outside
-- canvas. Since screenGui has no UIAspectRatioConstraint (that only applies
-- to canvas), this widget's Size/Position are genuine real screen pixels —
-- UDim2.fromOffset is correct here without the scale-conversion SectorEditOverlay
-- needs against the logical 960x540 canvas space.
--
-- Reads the COMPILED SectorMap (map.lines' derived x1,y1,x2,y2 + map.bounds),
-- not the live SectorDocument and not SectorGeometry's triangulation — this
-- is a plain, every-frame-during-play HUD needing cheap line-outline
-- rendering only; triangulated fill data would be real per-frame cost for no
-- visual benefit at this scale. map.lines/map.bounds are the same "canonical
-- level shape" source SectorTopDown/SectorMapViewer already treat as ground
-- truth. History note: an OLD tile-grid minimap (DebugMinimap.luau) existed
-- before the sector-engine migration and was deleted with it — its
-- roomData.tiles/cols/rows/tileTypes concepts no longer exist, but its
-- reusable UX patterns (fixed corner-anchored box, square player dot +
-- rotated facing-line Frame, pooled per-id sprite dots) inform this rewrite;
-- one edge-per-linedef Frame (mirroring SectorEditOverlay's rendering
-- primitive) replaces the old per-tile raster.
local SectorMinimap = {}
SectorMinimap.__index = SectorMinimap

local BOX_SIZE   = 160  -- widget box, real screen px — matches the old module's size
local MARGIN     = 20   -- inset from the screen's bottom-right corner, real px
local PLAYER_PX  = 4
local FACING_LEN = 10
local FACING_THICK = 2

local COL_BG      = Color3.fromRGB(18, 18, 20)
local COL_LINE    = Color3.fromRGB(180, 180, 190)
local COL_PLAYER  = Color3.fromRGB(90, 160, 255)

function SectorMinimap.new(screenGui)
	local container = Instance.new("Frame")
	container.Name                   = "SectorMinimap"
	container.AnchorPoint            = Vector2.new(1, 1)
	container.Position               = UDim2.new(1, -MARGIN, 1, -MARGIN)
	container.Size                   = UDim2.fromOffset(BOX_SIZE, BOX_SIZE)
	container.BackgroundColor3       = COL_BG
	container.BackgroundTransparency = 0.25
	container.BorderSizePixel        = 0
	container.ClipsDescendants       = true
	container.ZIndex                 = 49  -- between MobileControls (40) and DialogueBox (50) — see header note
	container.Visible                = false
	container.Parent                 = screenGui

	local playerDot = Instance.new("Frame")
	playerDot.Name             = "PlayerDot"
	playerDot.AnchorPoint      = Vector2.new(0.5, 0.5)
	playerDot.Size             = UDim2.fromOffset(PLAYER_PX, PLAYER_PX)
	playerDot.BackgroundColor3 = COL_PLAYER
	playerDot.BorderSizePixel  = 0
	playerDot.ZIndex           = 2
	playerDot.Visible          = false
	playerDot.Parent           = container

	local facingLine = Instance.new("Frame")
	facingLine.Name             = "Facing"
	facingLine.AnchorPoint      = Vector2.new(0, 0.5)
	facingLine.Size             = UDim2.fromOffset(FACING_LEN, FACING_THICK)
	facingLine.BackgroundColor3 = COL_PLAYER
	facingLine.BorderSizePixel  = 0
	facingLine.ZIndex           = 2
	facingLine.Visible          = false
	facingLine.Parent           = container

	return setmetatable({
		_container   = container,
		_playerDot   = playerDot,
		_facingLine  = facingLine,
		_lineFrames  = {},
		_scale       = 1,
		_minX = 0, _minY = 0, _padX = 0, _padY = 0,
	}, SectorMinimap)
end

-- World px -> local widget px (top-left origin, real pixels — see header
-- note on why no fromScale conversion is needed here).
function SectorMinimap:_worldToLocal(wx, wy)
	return (wx - self._minX) * self._scale + self._padX,
		(wy - self._minY) * self._scale + self._padY
end

-- Rebuilds the line outline for `map`: one thin rotated Frame per compiled
-- linedef (map.lines already carries derived x1,y1,x2,y2 — see SectorMap's
-- header comment), uniformly scaled to fit BOX_SIZE via map.bounds, centered
-- on whichever axis has slack. Static per map — rebuilt only here, never
-- per-frame, mirroring SectorTopDown:LoadMap's reset-on-switch convention.
function SectorMinimap:LoadMap(map)
	for _, f in ipairs(self._lineFrames) do
		f:Destroy()
	end
	self._lineFrames = {}

	local bounds = map.bounds
	local minX, minY = bounds.Min.X, bounds.Min.Y
	local mapW = bounds.Max.X - minX
	local mapH = bounds.Max.Y - minY
	local scale = math.min(BOX_SIZE / math.max(mapW, 1), BOX_SIZE / math.max(mapH, 1))

	self._minX, self._minY = minX, minY
	self._scale = scale
	self._padX = (BOX_SIZE - mapW * scale) / 2
	self._padY = (BOX_SIZE - mapH * scale) / 2

	for _, L in ipairs(map.lines) do
		local sx1, sy1 = self:_worldToLocal(L.x1, L.y1)
		local sx2, sy2 = self:_worldToLocal(L.x2, L.y2)
		local dx, dy = sx2 - sx1, sy2 - sy1
		local len = math.sqrt(dx * dx + dy * dy)
		local label = Instance.new("Frame")
		label.Name             = "Line"
		label.AnchorPoint      = Vector2.new(0.5, 0.5)
		label.Size             = UDim2.fromOffset(len, 1)
		label.Position         = UDim2.fromOffset((sx1 + sx2) / 2, (sy1 + sy2) / 2)
		label.Rotation         = math.deg(math.atan2(dy, dx))
		label.BackgroundColor3 = COL_LINE
		label.BorderSizePixel  = 0
		label.ZIndex           = 1
		label.Parent           = self._container
		self._lineFrames[#self._lineFrames + 1] = label
	end
end

-- Per-frame: reposition the player dot + facing line. facingAngle in the
-- same radian convention FPController:GetAngle() / PLAYER_FACING_TO_ANGLE
-- already use (0 = +X/east, increasing toward +Y/south).
function SectorMinimap:Update(dt, px, py, facingAngle)
	local lx, ly = self:_worldToLocal(px, py)
	self._playerDot.Position = UDim2.fromOffset(lx, ly)
	self._playerDot.Visible = true
	self._facingLine.Position = UDim2.fromOffset(lx, ly)
	self._facingLine.Rotation = math.deg(facingAngle)
	self._facingLine.Visible = true
end

function SectorMinimap:Show()
	self._container.Visible = true
end

function SectorMinimap:Hide()
	self._container.Visible = false
end

function SectorMinimap:SetVisible(visible)
	self._container.Visible = visible
end

function SectorMinimap:Destroy()
	self._container:Destroy()
end

return SectorMinimap
