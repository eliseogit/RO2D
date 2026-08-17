-- SectorTilePalette: the tileset/tile chooser for the level editor's Surface
-- Paint mode. A docked, NON-modal panel — it stays open while you paint, which
-- is the whole reason it is its own module rather than reusing what already
-- exists:
--
--   SectorEditPanel is a scalar-field property sheet (SCHEMAS = TextBox rows,
--   MAX_ROWS = 6). A grid of image thumbnails is not a scalar field, and the
--   panel's FocusLost commit model has nothing to commit here.
--
--   SectorAssetPicker is a MODAL with a full-screen input-blocking backdrop
--   that rebuilds its rows on every Open(). Painting requires the chooser to
--   remain visible and non-blocking across hundreds of clicks; a modal is
--   structurally the wrong shape, not merely an inconvenient one.
--
-- Parented to SCREENGUI, not canvas — same reasoning SectorEditPanel documents:
-- GameManager's enterFpView() sets canvas.Visible = false, so anything that
-- must survive into FP editing lives outside canvas. Nothing in this module is
-- 2-D-specific, so first-person painting (a later stage) inherits the palette
-- for free rather than needing a second one.
--
-- ZIndex 70-72: above the editor chrome (banner/legend/property panel top out
-- at 70) and below the 80-82 modal layer SectorAssetPicker occupies, so an
-- asset picker opened over the top still reads as the frontmost thing.
--
-- Rows are rebuilt per Open() like SectorAssetPicker's, deliberately: a tileset
-- has tens of tiles, not thousands, and the palette opens on a keypress rather
-- than every frame, so the vertex/edge pooling discipline the overlay uses for
-- its per-frame redraw would be pure overhead here.
local Tilesets = require(script.Parent.Parent.Config.Tilesets)
local Tileset  = require(script.Parent.Tileset)

local SectorTilePalette = {}
SectorTilePalette.__index = SectorTilePalette

local PANEL_W    = 224
local TILE_PX    = 44   -- thumbnail edge, canvas px
local TILE_PAD   = 4
local HEADER_H   = 26
local LAYER_H    = 22
local FOOTER_H   = 34

-- Which surface the brush writes to, in cycle order. Mirrors
-- SectorEditOverlay:CyclePaintLayer — the overlay owns the state, this only
-- displays it, so the two lists agreeing matters for the LABEL only.
local LAYER_LABEL = {
	floor   = "Floor",
	ceiling = "Ceiling",
	wall    = "Wall (FP only)",
}

local COL_BG      = Color3.fromRGB(25, 25, 30)
local COL_HEADER  = Color3.fromRGB(40, 40, 48)
local COL_TEXT    = Color3.fromRGB(235, 235, 235)
local COL_DIM     = Color3.fromRGB(150, 150, 160)
local COL_SEL     = Color3.fromRGB(255, 210, 90)   -- matches the overlay's selection yellow
local COL_ERR     = Color3.fromRGB(255, 120, 120)

-- Stand-in colour for a tile with no artwork yet. The HASH lives in
-- Tileset.PlaceholderHSV (pure numbers, headless-testable); this only turns it
-- into a Color3, so the palette, the editor overlay and the gameplay raster all
-- agree on what an unpainted-art tile looks like.
function SectorTilePalette.PlaceholderColor(tileKey: string): Color3
	return Color3.fromHSV(Tileset.PlaceholderHSV(tileKey))
end

-- Sorted tileset keys — same determinism reasoning as Tileset.TileKeys.
local function tilesetNames(): { string }
	local names = {}
	for k in pairs(Tilesets) do
		names[#names + 1] = k
	end
	table.sort(names)
	return names
end

function SectorTilePalette.new(screenGui)
	local frame = Instance.new("Frame")
	frame.Name                   = "SectorTilePalette"
	frame.AnchorPoint            = Vector2.new(1, 0.5)
	frame.Position               = UDim2.new(1, -8, 0.5, 0)
	frame.Size                   = UDim2.fromOffset(PANEL_W, 360)
	frame.BackgroundColor3       = COL_BG
	frame.BorderSizePixel        = 0
	frame.ZIndex                 = 70
	frame.Visible                = false
	-- Active so clicks on the panel's own blank space are consumed here rather
	-- than falling through to the overlay and painting a cell underneath it.
	frame.Active                 = true
	frame.Parent                 = screenGui

	local header = Instance.new("TextButton")
	header.Name                   = "Header"
	header.Size                   = UDim2.new(1, 0, 0, HEADER_H)
	header.BackgroundColor3       = COL_HEADER
	header.BorderSizePixel        = 0
	header.Font                   = Enum.Font.GothamBold
	header.TextSize               = 13
	header.TextColor3             = COL_TEXT
	header.Text                   = "Tileset"
	header.AutoButtonColor        = true
	header.ZIndex                 = 71
	header.Parent                 = frame

	-- Mode row: which SURFACE the brush writes to, and whether cells are cut to
	-- their sector. Buttons rather than keybind-only affordances because both
	-- change what a click DOES, and an invisible mode is the kind of thing an
	-- author discovers by painting a ceiling onto a floor. `L` and `Shift+L`
	-- drive the same two toggles.
	local layerBtn = Instance.new("TextButton")
	layerBtn.Name                   = "Layer"
	layerBtn.Position               = UDim2.fromOffset(0, HEADER_H)
	layerBtn.Size                   = UDim2.new(0.56, 0, 0, LAYER_H)
	layerBtn.BackgroundColor3       = COL_HEADER
	layerBtn.BackgroundTransparency = 0.35
	layerBtn.BorderSizePixel        = 0
	layerBtn.Font                   = Enum.Font.Gotham
	layerBtn.TextSize               = 11
	layerBtn.TextColor3             = COL_TEXT
	layerBtn.Text                   = LAYER_LABEL.floor
	layerBtn.AutoButtonColor        = true
	layerBtn.ZIndex                 = 71
	layerBtn.Parent                 = frame

	-- Clip toggle. Highlighted when OFF, not when on: "cells may hang past a
	-- sector edge, and may be painted over void" is the unusual state and the
	-- one worth noticing, since it is also the state in which a stray click
	-- lands art out in the middle of nowhere.
	local clipBtn = Instance.new("TextButton")
	clipBtn.Name                   = "Clip"
	clipBtn.AnchorPoint            = Vector2.new(1, 0)
	clipBtn.Position               = UDim2.new(1, 0, 0, HEADER_H)
	clipBtn.Size                   = UDim2.new(0.44, 0, 0, LAYER_H)
	clipBtn.BackgroundColor3       = COL_HEADER
	clipBtn.BackgroundTransparency = 0.35
	clipBtn.BorderSizePixel        = 0
	clipBtn.Font                   = Enum.Font.Gotham
	clipBtn.TextSize               = 11
	clipBtn.TextColor3             = COL_TEXT
	clipBtn.Text                   = "Clip: on"
	clipBtn.AutoButtonColor        = true
	clipBtn.ZIndex                 = 71
	clipBtn.Parent                 = frame

	local grid = Instance.new("ScrollingFrame")
	grid.Name                   = "Tiles"
	grid.Position               = UDim2.fromOffset(0, HEADER_H + LAYER_H)
	grid.Size                   = UDim2.new(1, 0, 1, -(HEADER_H + LAYER_H + FOOTER_H))
	grid.BackgroundTransparency = 1
	grid.BorderSizePixel        = 0
	grid.ScrollBarThickness     = 6
	grid.CanvasSize             = UDim2.fromOffset(0, 0)
	grid.ZIndex                 = 71
	grid.Parent                 = frame

	local layout = Instance.new("UIGridLayout")
	layout.CellSize    = UDim2.fromOffset(TILE_PX, TILE_PX)
	layout.CellPadding = UDim2.fromOffset(TILE_PAD, TILE_PAD)
	layout.SortOrder   = Enum.SortOrder.LayoutOrder
	layout.Parent      = grid

	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, TILE_PAD)
	pad.PaddingTop  = UDim.new(0, TILE_PAD)
	pad.Parent      = grid

	local footer = Instance.new("TextLabel")
	footer.Name                   = "Footer"
	footer.AnchorPoint            = Vector2.new(0, 1)
	footer.Position               = UDim2.new(0, 0, 1, 0)
	footer.Size                   = UDim2.new(1, 0, 0, FOOTER_H)
	footer.BackgroundTransparency = 1
	footer.Font                   = Enum.Font.Gotham
	footer.TextSize               = 11
	footer.TextColor3             = COL_DIM
	footer.TextWrapped            = true
	footer.Text                   = ""
	footer.ZIndex                 = 71
	footer.Parent                 = frame

	local self = setmetatable({
		_frame    = frame,
		_header   = header,
		_layerBtn = layerBtn,
		_clipBtn  = clipBtn,
		_grid     = grid,
		_layout   = layout,
		_footer   = footer,
		_buttons  = {},
		_setName  = nil,   -- currently browsed tileset key
		_tileKey  = nil,   -- currently selected tile key
		_onPick   = nil,   -- fn(setName, tileKey) — fired on a palette click
		_onLayer  = nil,   -- fn() — fired when the layer button is clicked
		_onClip   = nil,   -- fn() — fired when the clip button is clicked
		_conns    = {},
	}, SectorTilePalette)

	table.insert(self._conns, layerBtn.MouseButton1Click:Connect(function()
		if self._onLayer then
			self._onLayer()
		end
	end))
	table.insert(self._conns, clipBtn.MouseButton1Click:Connect(function()
		if self._onClip then
			self._onClip()
		end
	end))

	-- Clicking the header cycles tilesets. A cycler rather than a dropdown
	-- because the registry realistically holds a handful of sets, and a
	-- dropdown would need its own modal layer — exactly the complexity this
	-- module exists to avoid.
	table.insert(self._conns, header.MouseButton1Click:Connect(function()
		local names = tilesetNames()
		if #names == 0 then return end
		local idx = 1
		for i, n in ipairs(names) do
			if n == self._setName then
				idx = i % #names + 1
				break
			end
		end
		self:ShowTileset(names[idx])
	end))

	return self
end

-- fn(setName, tileKey) — fired when the creator clicks a tile.
function SectorTilePalette:SetPickCallback(fn)
	self._onPick = fn
end

-- fn() — fired when the layer button is clicked. The palette does NOT change
-- the layer itself: SectorEditOverlay owns that state (the brush lives there),
-- and a second copy here is exactly how the button and the brush would come to
-- disagree. The callback cycles the overlay, which calls SetLayer back.
function SectorTilePalette:SetLayerCallback(fn)
	self._onLayer = fn
end

function SectorTilePalette:SetLayer(layer: string)
	self._layerBtn.Text = LAYER_LABEL[layer] or LAYER_LABEL.floor
end

-- fn() — fired when the clip button is clicked. Same one-owner discipline as
-- the layer callback: SectorEditOverlay holds the brush state, this only shows
-- it, and the callback toggles the overlay which calls SetClip back.
function SectorTilePalette:SetClipCallback(fn)
	self._onClip = fn
end

function SectorTilePalette:SetClip(clipped: boolean)
	self._clipBtn.Text            = if clipped then "Clip: on" else "Clip: OFF"
	self._clipBtn.TextColor3      = if clipped then COL_TEXT else COL_SEL
	self._clipBtn.BackgroundColor3 = if clipped then COL_HEADER else Color3.fromRGB(70, 58, 20)
end

function SectorTilePalette:GetSelection(): (string?, string?)
	return self._setName, self._tileKey
end

-- Selects without firing _onPick — used by the eyedropper, which already knows
-- what it picked and must not echo back into a paint action.
function SectorTilePalette:SetSelection(setName: string?, tileKey: string?)
	if setName and setName ~= self._setName then
		self:ShowTileset(setName)
	end
	self._tileKey = tileKey
	self:_refreshHighlight()
end

function SectorTilePalette:_refreshHighlight()
	for key, btn in pairs(self._buttons) do
		btn.BorderSizePixel = if key == self._tileKey then 2 else 0
		btn.BorderColor3    = COL_SEL
	end
end

function SectorTilePalette:ShowTileset(setName: string?)
	self._setName = setName
	for _, b in pairs(self._buttons) do
		b:Destroy()
	end
	table.clear(self._buttons)

	local set = setName and Tilesets[setName]
	if not set then
		self._header.Text = "Tileset: (none)"
		self._footer.Text = "No tilesets configured. Add one to Config/Tilesets.luau."
		self._footer.TextColor3 = COL_ERR
		return
	end

	self._header.Text = string.format("%s  \226\150\184", set.name or setName)

	-- Structural problems are surfaced here rather than left to fail later as
	-- an arithmetic error deep in the raster — the palette is the first place a
	-- mis-authored tileset is ever touched.
	local ok, errs = Tileset.Validate(set, setName)
	local placeholder = Tileset.IsPlaceholder(set)
	if not ok then
		self._footer.Text = errs[1]
		self._footer.TextColor3 = COL_ERR
	elseif placeholder then
		self._footer.Text = "Placeholder art — paint now, point `image` at real artwork later."
		self._footer.TextColor3 = COL_DIM
	else
		self._footer.Text = ""
		self._footer.TextColor3 = COL_DIM
	end
	if not ok then
		return
	end

	local keys = Tileset.TileKeys(set)
	for i, tileKey in ipairs(keys) do
		local def = set.tiles[tileKey]
		local btn = Instance.new("ImageButton")
		btn.Name             = "Tile_" .. tileKey
		btn.LayoutOrder      = i
		btn.BackgroundColor3 = SectorTilePalette.PlaceholderColor(tileKey)
		btn.BorderSizePixel  = 0
		btn.AutoButtonColor  = true
		btn.ScaleType        = Enum.ScaleType.Stretch
		btn.ResampleMode     = Enum.ResamplerMode.Pixelated
		btn.ZIndex           = 72
		if placeholder then
			-- No artwork: the hashed swatch IS the thumbnail, labelled so tiles
			-- stay tellable apart while blocking out a level.
			local lbl = Instance.new("TextLabel")
			lbl.Size                   = UDim2.fromScale(1, 1)
			lbl.BackgroundTransparency = 1
			lbl.Font                   = Enum.Font.GothamBold
			lbl.TextSize               = 9
			lbl.TextColor3             = Color3.new(0, 0, 0)
			lbl.TextWrapped            = true
			lbl.Text                   = def.name or tileKey
			lbl.ZIndex                 = 73
			lbl.Parent                 = btn
		else
			local px, py, pw, ph = Tileset.PixelRect(set, tileKey)
			btn.Image           = set.image
			btn.ImageRectOffset = Vector2.new(px, py)
			btn.ImageRectSize   = Vector2.new(pw, ph)
		end
		btn.Parent = self._grid
		self._buttons[tileKey] = btn

		table.insert(self._conns, btn.MouseButton1Click:Connect(function()
			self._tileKey = tileKey
			self:_refreshHighlight()
			if self._onPick then
				self._onPick(self._setName, tileKey)
			end
		end))
	end

	local rowH = TILE_PX + TILE_PAD
	local perRow = math.max(1, math.floor((PANEL_W - TILE_PAD) / rowH))
	self._grid.CanvasSize = UDim2.fromOffset(0, math.ceil(#keys / perRow) * rowH + TILE_PAD)

	-- Default to the first tile so painting works immediately after opening,
	-- without a mandatory extra click.
	if not self._tileKey or not set.tiles[self._tileKey] then
		self._tileKey = keys[1]
	end
	self:_refreshHighlight()
end

function SectorTilePalette:Open()
	if not self._setName then
		self:ShowTileset(tilesetNames()[1])
	end
	self._frame.Visible = true
end

function SectorTilePalette:Close()
	self._frame.Visible = false
end

function SectorTilePalette:IsOpen(): boolean
	return self._frame.Visible
end

function SectorTilePalette:Destroy()
	for _, c in ipairs(self._conns) do
		c:Disconnect()
	end
	self._frame:Destroy()
end

return SectorTilePalette
