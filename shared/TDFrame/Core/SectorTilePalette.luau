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
--
-- FOUR MODES, one tab row (added on top of the original tileset-only
-- design): "tiles" (the original per-tileset grid, unchanged) lets the brush
-- paint from an atlas; "textures" lets it paint a raw Config/Textures.luau
-- entry as a whole tile (see Tileset.FromTexture — a real texture needs
-- imageW/imageH declared and a matching TileSurfaces template before it
-- shows up here, same requirements a Tilesets.luau entry already has);
-- "decals" is the SAME kind of paint source, sourced from decal-eligible
-- Config/Sprites.luau entries instead (single real `asset`, no
-- directions/frames/sheet, imageW/imageH declared — see Tileset.SPRITE_PREFIX)
-- — clicking sets the brush exactly like "textures" does, it does NOT place
-- an entity. Genuine decal-entity placement stays exactly where it always
-- was: key `5` (optionally followed by the property panel to change a
-- placed decal's own texture). "colors" is the same paint-source idea once
-- more, sourced from Config/Colors.luau's named hex presets instead of any
-- asset (see Tileset.FromColor/COLOR_PREFIX) — no dimensions or
-- TileSurfaces template needed, since there's no real image to speak of;
-- first-person rendering isn't implemented for colors yet (see
-- SectorMeshBuilder's `set.colorR` skip-guard), 2-D/editor/palette only.
-- Switching tabs never resets the brush's current tile/texture selection,
-- only which grid is shown.
local Tilesets = require(script.Parent.Parent.Config.Tilesets)
local Textures = require(script.Parent.Parent.Config.Textures)
local Sprites  = require(script.Parent.Parent.Config.Sprites)
local Colors   = require(script.Parent.Parent.Config.Colors)
local Tileset  = require(script.Parent.Tileset)
local SectorAssetPicker = require(script.Parent.SectorAssetPicker)
local RenderSettings = require(script.Parent.Parent.Config.RenderSettings)

local SectorTilePalette = {}
SectorTilePalette.__index = SectorTilePalette

local PANEL_W    = 224
local TILE_PX    = 44   -- thumbnail edge, canvas px
local TILE_PAD   = 4
local TAB_H      = 22
local HEADER_H   = 26
local LAYER_H    = 22
local FOOTER_H   = 34
-- 360 was the whole panel's height before the tab row existed; grown by
-- exactly TAB_H so every other row keeps the same size it always had.
local PANEL_H    = 360 + TAB_H

-- Which surface the brush writes to, in cycle order. Mirrors
-- SectorEditOverlay:CyclePaintLayer — the overlay owns the state, this only
-- displays it, so the two lists agreeing matters for the LABEL only.
local LAYER_LABEL = {
	floor   = "Floor",
	ceiling = "Ceiling",
	wall    = "Wall (FP only)",
	floorbg = "Floor Background",
	wallbg  = "Wall Background (FP only)",
}

local MODE_LABEL = { tiles = "Tiles", textures = "Textures", decals = "Decals", colors = "Colors" }
local MODE_ORDER = { "tiles", "textures", "decals", "colors" }

local COL_BG      = Color3.fromRGB(25, 25, 30)
local COL_HEADER  = Color3.fromRGB(40, 40, 48)
local COL_TEXT    = Color3.fromRGB(235, 235, 235)
local COL_DIM     = Color3.fromRGB(150, 150, 160)
local COL_SEL     = Color3.fromRGB(255, 210, 90)   -- matches the overlay's selection yellow
local COL_ERR     = Color3.fromRGB(255, 120, 120)
local COL_THUMB   = Color3.fromRGB(60, 60, 68)

local TOPDOWN_RESAMPLE = if RenderSettings.topDownPixelated
	then Enum.ResamplerMode.Pixelated
	else Enum.ResamplerMode.Default

-- Stand-in colour for a tile with no artwork yet: an explicit colour (from
-- Tileset.FromColor, `set` non-nil and set.colorR present) wins; otherwise
-- the HASH lives in Tileset.PlaceholderHSV (pure numbers, headless-testable).
-- Either way the palette, the editor overlay and the gameplay raster all
-- agree on what an unpainted-art (or deliberately flat-coloured) tile looks
-- like.
function SectorTilePalette.PlaceholderColor(set, tileKey: string): Color3
	if set and set.colorR then
		return Color3.new(set.colorR, set.colorG, set.colorB)
	end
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

-- Sorted keys of Config/Textures.luau entries currently paintable as a whole
-- tile: real art (no placeholder id) AND both imageW/imageH declared.
-- Missing either is "not configured for this yet", the same non-error
-- framing an unconfigured Tilesets.luau entry already gets elsewhere in
-- this module.
local function paintableTextureNames(): { string }
	local names = {}
	for key, entry in pairs(Textures) do
		if entry.imageW and entry.imageH and not SectorAssetPicker.HasPlaceholder(entry) then
			names[#names + 1] = key
		end
	end
	table.sort(names)
	return names
end

-- Sorted keys of Config/Sprites.luau entries currently paintable as a whole
-- tile: decal-eligible (real single `asset`, no directions/frames/sheet —
-- the same filter SectorAssetPicker.AddEntries already applies with
-- requireAsset=true) AND both imageW/imageH declared.
local function paintableSpriteNames(): { string }
	local entries = {}
	SectorAssetPicker.AddEntries(entries, Sprites, true)
	local names = {}
	for _, e in ipairs(entries) do
		local cfg = Sprites[e.key]
		if cfg.imageW and cfg.imageH then
			names[#names + 1] = e.key
		end
	end
	table.sort(names)
	return names
end

function SectorTilePalette.new(screenGui)
	local frame = Instance.new("Frame")
	frame.Name                   = "SectorTilePalette"
	frame.AnchorPoint            = Vector2.new(1, 0.5)
	frame.Position               = UDim2.new(1, -8, 0.5, 0)
	frame.Size                   = UDim2.fromOffset(PANEL_W, PANEL_H)
	frame.BackgroundColor3       = COL_BG
	frame.BorderSizePixel        = 0
	frame.ZIndex                 = 70
	frame.Visible                = false
	-- Active so clicks on the panel's own blank space are consumed here rather
	-- than falling through to the overlay and painting a cell underneath it.
	frame.Active                 = true
	frame.Parent                 = screenGui

	-- Mode tabs: which GRID is shown below. Added above the original header —
	-- everything else in this constructor is shifted down by TAB_H relative
	-- to the pre-tabs layout, and the panel's total height grew by the same
	-- amount so nothing else got more cramped.
	local tabRow = Instance.new("Frame")
	tabRow.Name                   = "Tabs"
	tabRow.Size                   = UDim2.new(1, 0, 0, TAB_H)
	tabRow.BackgroundTransparency = 1
	tabRow.ZIndex                 = 71
	tabRow.Parent                 = frame

	local tabButtons = {}
	for i, mode in ipairs(MODE_ORDER) do
		local btn = Instance.new("TextButton")
		btn.Name             = "Tab_" .. mode
		btn.Position         = UDim2.new((i - 1) / #MODE_ORDER, 0, 0, 0)
		btn.Size             = UDim2.new(1 / #MODE_ORDER, 0, 1, 0)
		btn.BackgroundColor3 = COL_HEADER
		btn.BorderSizePixel  = 0
		btn.Font             = Enum.Font.Gotham
		btn.TextSize         = 11
		btn.TextColor3       = COL_TEXT
		btn.Text             = MODE_LABEL[mode]
		btn.AutoButtonColor  = true
		btn.ZIndex           = 71
		btn.Parent           = tabRow
		tabButtons[mode] = btn
	end

	local header = Instance.new("TextButton")
	header.Name                   = "Header"
	header.Position               = UDim2.fromOffset(0, TAB_H)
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

	-- Layer/clip row: which SURFACE the brush writes to, and whether cells are
	-- cut to their sector. Buttons rather than keybind-only affordances because
	-- both change what a click DOES, and an invisible mode is the kind of thing
	-- an author discovers by painting a ceiling onto a floor. `L` and `Shift+L`
	-- drive the same two toggles. Visible in every mode — Tiles/Textures/Decals
	-- are all paint sources, so which surface/clip state applies always matters.
	local layerBtn = Instance.new("TextButton")
	layerBtn.Name                   = "Layer"
	layerBtn.Position               = UDim2.fromOffset(0, TAB_H + HEADER_H)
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
	clipBtn.Position               = UDim2.new(1, 0, 0, TAB_H + HEADER_H)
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
	grid.Position               = UDim2.fromOffset(0, TAB_H + HEADER_H + LAYER_H)
	grid.Size                   = UDim2.new(1, 0, 1, -(TAB_H + HEADER_H + LAYER_H + FOOTER_H))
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
		_frame     = frame,
		_tabButtons = tabButtons,
		_header    = header,
		_layerBtn  = layerBtn,
		_clipBtn   = clipBtn,
		_grid      = grid,
		_layout    = layout,
		_footer    = footer,
		_buttons   = {},
		_mode      = "tiles",
		_setName   = nil,   -- currently browsed/selected tileset (or "@texture_<key>")
		_tileKey   = nil,   -- currently selected tile key (or Tileset.TEXTURE_TILE_KEY)
		_onPick    = nil,   -- fn(setName, tileKey) — fired on a Tiles/Textures/Decals click
		_onLayer   = nil,   -- fn() — fired when the layer button is clicked
		_onClip    = nil,   -- fn() — fired when the clip button is clicked
		_conns     = {},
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

	for mode, btn in pairs(tabButtons) do
		table.insert(self._conns, btn.MouseButton1Click:Connect(function()
			self:_setMode(mode)
		end))
	end

	-- Clicking the header cycles tilesets — "tiles" mode only (a cycler
	-- rather than a dropdown because the registry realistically holds a
	-- handful of sets, and a dropdown would need its own modal layer —
	-- exactly the complexity this module exists to avoid). In "textures"/
	-- "decals" mode the header is a static label; nothing to cycle.
	table.insert(self._conns, header.MouseButton1Click:Connect(function()
		if self._mode ~= "tiles" then return end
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

	self:_refreshTabHighlight()
	return self
end

-- fn(setName, tileKey) — fired when the creator clicks a Tiles, Textures, or
-- Decals entry — all three set the brush the same way (see the module
-- header for why Decals is not an instant-place action).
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
-- what it picked and must not echo back into a paint action. Always lands in
-- "tiles" mode: the grid needs to actually show the picked (setName, tileKey)
-- highlighted, and ShowTileset is what does that, regardless of whether
-- setName is a real Tilesets key or an "@texture_" one (Tileset.Get resolves
-- both — see ShowTileset's own note).
function SectorTilePalette:SetSelection(setName: string?, tileKey: string?)
	self:_setMode("tiles")
	if setName and setName ~= self._setName then
		self:ShowTileset(setName)
	end
	self._tileKey = tileKey
	self:_refreshHighlight()
end

-- Compares each pooled button's key against whatever identifies "selected"
-- for the CURRENT mode: a tile key within one browsed tileset (tiles), or a
-- whole synthesized tileset name (textures, decals, AND colors, where every
-- button IS its own one-tile tileset, so _tileKey is always
-- Tileset.TEXTURE_TILE_KEY and gives no discrimination on its own).
local WHOLE_TILE_MODES = { textures = true, decals = true, colors = true }
function SectorTilePalette:_refreshHighlight()
	local selected = if WHOLE_TILE_MODES[self._mode] then self._setName else self._tileKey
	for key, btn in pairs(self._buttons) do
		btn.BorderSizePixel = if key == selected then 2 else 0
		btn.BorderColor3    = COL_SEL
	end
end

function SectorTilePalette:_refreshTabHighlight()
	for mode, btn in pairs(self._tabButtons) do
		local active = mode == self._mode
		btn.BackgroundColor3 = if active then COL_SEL else COL_HEADER
		btn.TextColor3       = if active then Color3.new(0, 0, 0) else COL_TEXT
	end
end

function SectorTilePalette:_setMode(mode: string)
	if mode == self._mode then return end
	self._mode = mode
	self:_refreshMode()
end

-- Populates the grid from a real (or synthesized "@texture_") tileset's own
-- tiles — the original per-tileset browsing view, unchanged by the tabs
-- addition. Reads through Tileset.Get (not a raw Tilesets[setName] index —
-- the fix that makes an eyedropped "@texture_" cell resolve here correctly
-- instead of reporting "No tilesets configured") so a synthesized texture-
-- tileset behaves identically to a real one for this whole function.
function SectorTilePalette:ShowTileset(setName: string?)
	self._setName = setName
	for _, b in pairs(self._buttons) do
		b:Destroy()
	end
	table.clear(self._buttons)

	local set = setName and Tileset.Get(setName)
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
	-- A color tileset (Tileset.FromColor) is ALSO a "placeholder" by
	-- IsPlaceholder's definition (no real .image) — distinguished here so an
	-- eyedropped color cell (SetSelection always lands in "tiles" mode, the
	-- only mode ShowTileset serves) doesn't get mislabeled "unfinished" art.
	local isColor = placeholder and set.colorR ~= nil
	if not ok then
		self._footer.Text = errs[1]
		self._footer.TextColor3 = COL_ERR
	elseif isColor then
		self._footer.Text = ""
		self._footer.TextColor3 = COL_DIM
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
		btn.BackgroundColor3 = SectorTilePalette.PlaceholderColor(set, tileKey)
		btn.BorderSizePixel  = 0
		btn.AutoButtonColor  = true
		btn.ScaleType        = Enum.ScaleType.Stretch
		btn.ResampleMode     = TOPDOWN_RESAMPLE
		btn.ZIndex           = 72
		if isColor then
			-- A deliberately-chosen flat color: the swatch background IS the
			-- whole thumbnail, no label — unlike unfinished placeholder art,
			-- there's nothing here that needs a name to stay tellable apart.
		elseif placeholder then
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

-- Populates the grid with one thumbnail per paintable Config/Textures.luau
-- entry (imageW/imageH declared, real art) — each is its OWN single-tile
-- synthesized tileset (see Tileset.FromTexture), so clicking one selects the
-- whole "@texture_<key>" / TEXTURE_TILE_KEY pair as the brush, exactly like
-- picking a tile in "tiles" mode. Layout/thumbnail construction deliberately
-- mirrors ShowTileset's own — one thumbnail per grid cell either way, just
-- iterating texture entries here instead of tile keys within one tileset.
function SectorTilePalette:_showTextures()
	for _, b in pairs(self._buttons) do
		b:Destroy()
	end
	table.clear(self._buttons)

	local names = paintableTextureNames()
	self._header.Text = "Textures"
	if #names == 0 then
		self._footer.Text = "No textures declare imageW/imageH yet — see tools/README.md."
		self._footer.TextColor3 = COL_ERR
		self._grid.CanvasSize = UDim2.fromOffset(0, 0)
		return
	end
	self._footer.Text = ""
	self._footer.TextColor3 = COL_DIM

	for i, key in ipairs(names) do
		local setName = Tileset.TEXTURE_PREFIX .. key
		local set = Tileset.Get(setName)
		local btn = Instance.new("ImageButton")
		btn.Name             = "Texture_" .. key
		btn.LayoutOrder      = i
		btn.BackgroundColor3 = COL_THUMB
		btn.BorderSizePixel  = 0
		btn.AutoButtonColor  = true
		btn.ScaleType        = Enum.ScaleType.Stretch
		btn.ResampleMode     = TOPDOWN_RESAMPLE
		btn.ZIndex           = 72
		local px, py, pw, ph = Tileset.PixelRect(set, Tileset.TEXTURE_TILE_KEY)
		btn.Image           = set.image
		btn.ImageRectOffset = Vector2.new(px, py)
		btn.ImageRectSize   = Vector2.new(pw, ph)
		btn.Parent = self._grid
		self._buttons[setName] = btn

		table.insert(self._conns, btn.MouseButton1Click:Connect(function()
			self._setName, self._tileKey = setName, Tileset.TEXTURE_TILE_KEY
			self:_refreshHighlight()
			if self._onPick then
				self._onPick(setName, Tileset.TEXTURE_TILE_KEY)
			end
		end))
	end

	local rowH = TILE_PX + TILE_PAD
	local perRow = math.max(1, math.floor((PANEL_W - TILE_PAD) / rowH))
	self._grid.CanvasSize = UDim2.fromOffset(0, math.ceil(#names / perRow) * rowH + TILE_PAD)
	self:_refreshHighlight()
end

-- Populates the grid with one thumbnail per paintable Config/Sprites.luau
-- entry (decal-eligible: real single `asset`, no directions/frames/sheet —
-- AND imageW/imageH declared, real art) — each is its OWN single-tile
-- synthesized tileset (see Tileset.FromTexture via Tileset.SPRITE_PREFIX),
-- so clicking one selects the whole "@sprite_<key>" / TEXTURE_TILE_KEY pair
-- as the brush, exactly like picking a tile in "textures" mode. Layout/
-- thumbnail/click construction deliberately mirrors _showTextures()'s own —
-- painting is painting, regardless of which config table the art came from.
-- Genuine decal-ENTITY placement (an independent, positioned, rotatable
-- object) is untouched by this and stays reachable only via key `5`.
function SectorTilePalette:_showDecals()
	for _, b in pairs(self._buttons) do
		b:Destroy()
	end
	table.clear(self._buttons)

	local names = paintableSpriteNames()
	self._header.Text = "Decals"
	if #names == 0 then
		self._footer.Text = "No sprites declare imageW/imageH yet — see tools/README.md."
		self._footer.TextColor3 = COL_ERR
		self._grid.CanvasSize = UDim2.fromOffset(0, 0)
		return
	end
	self._footer.Text = ""
	self._footer.TextColor3 = COL_DIM

	for i, key in ipairs(names) do
		local setName = Tileset.SPRITE_PREFIX .. key
		local set = Tileset.Get(setName)
		local btn = Instance.new("ImageButton")
		btn.Name             = "Sprite_" .. key
		btn.LayoutOrder      = i
		btn.BackgroundColor3 = COL_THUMB
		btn.BorderSizePixel  = 0
		btn.AutoButtonColor  = true
		btn.ScaleType        = Enum.ScaleType.Stretch
		btn.ResampleMode     = TOPDOWN_RESAMPLE
		btn.ZIndex           = 72
		local px, py, pw, ph = Tileset.PixelRect(set, Tileset.TEXTURE_TILE_KEY)
		btn.Image           = set.image
		btn.ImageRectOffset = Vector2.new(px, py)
		btn.ImageRectSize   = Vector2.new(pw, ph)
		btn.Parent = self._grid
		self._buttons[setName] = btn

		table.insert(self._conns, btn.MouseButton1Click:Connect(function()
			self._setName, self._tileKey = setName, Tileset.TEXTURE_TILE_KEY
			self:_refreshHighlight()
			if self._onPick then
				self._onPick(setName, Tileset.TEXTURE_TILE_KEY)
			end
		end))
	end

	local rowH = TILE_PX + TILE_PAD
	local perRow = math.max(1, math.floor((PANEL_W - TILE_PAD) / rowH))
	self._grid.CanvasSize = UDim2.fromOffset(0, math.ceil(#names / perRow) * rowH + TILE_PAD)
	self:_refreshHighlight()
end

-- Populates the grid with one swatch per Config/Colors.luau entry — flat
-- BackgroundColor3 buttons, not cropped thumbnails (there is no atlas to
-- crop; Tileset.Get("@color_<hex>") synthesizes a real one-tile tileset via
-- Tileset.FromColor purely so every OTHER function in Tileset.luau treats it
-- like any other tileset, but nothing here needs its PixelRect). Clicking
-- one selects the whole "@color_<hex>" / TEXTURE_TILE_KEY pair as the brush,
-- exactly like picking a tile in "textures"/"decals" mode — a color is
-- painted, never placed, same as every other tab.
function SectorTilePalette:_showColors()
	for _, b in pairs(self._buttons) do
		b:Destroy()
	end
	table.clear(self._buttons)

	local entries = {}
	for key, entry in pairs(Colors) do
		entries[#entries + 1] = { key = key, name = entry.name or key, hex = entry.hex }
	end
	table.sort(entries, function(a, b) return a.name < b.name end)

	self._header.Text = "Colors"
	if #entries == 0 then
		self._footer.Text = "No colors configured. Add one to Config/Colors.luau."
		self._footer.TextColor3 = COL_ERR
		self._grid.CanvasSize = UDim2.fromOffset(0, 0)
		return
	end
	self._footer.Text = ""
	self._footer.TextColor3 = COL_DIM

	for i, entry in ipairs(entries) do
		local setName = Tileset.COLOR_PREFIX .. entry.hex
		local set = Tileset.Get(setName)
		local btn = Instance.new("ImageButton")
		btn.Name             = "Color_" .. entry.key
		btn.LayoutOrder      = i
		btn.BackgroundColor3 = if set then SectorTilePalette.PlaceholderColor(set, Tileset.TEXTURE_TILE_KEY)
			else Color3.new(1, 0, 1)  -- malformed hex in Config/Colors.luau: loud, not silent
		btn.BorderSizePixel  = 0
		btn.AutoButtonColor  = true
		btn.Image            = ""
		btn.ZIndex           = 72
		btn.Parent = self._grid
		self._buttons[setName] = btn

		table.insert(self._conns, btn.MouseButton1Click:Connect(function()
			self._setName, self._tileKey = setName, Tileset.TEXTURE_TILE_KEY
			self:_refreshHighlight()
			if self._onPick then
				self._onPick(setName, Tileset.TEXTURE_TILE_KEY)
			end
		end))
	end

	local rowH = TILE_PX + TILE_PAD
	local perRow = math.max(1, math.floor((PANEL_W - TILE_PAD) / rowH))
	self._grid.CanvasSize = UDim2.fromOffset(0, math.ceil(#entries / perRow) * rowH + TILE_PAD)
	self:_refreshHighlight()
end

function SectorTilePalette:Open()
	self:_refreshMode()
	self._frame.Visible = true
end

-- Shared by Open() and _setMode() — re-populates whichever grid the current
-- mode calls for, without changing the mode itself.
function SectorTilePalette:_refreshMode()
	-- All three modes are paint sources now (Tiles/Textures/Decals all set
	-- the brush), so the Layer/Clip row is always relevant — which surface
	-- you're about to paint on doesn't depend on which tab supplies the art.
	self._layerBtn.Visible = true
	self._clipBtn.Visible  = true
	local gridY = TAB_H + HEADER_H + LAYER_H
	self._grid.Position = UDim2.fromOffset(0, gridY)
	self._grid.Size     = UDim2.new(1, 0, 1, -(gridY + FOOTER_H))
	self:_refreshTabHighlight()

	if self._mode == "tiles" then
		self:ShowTileset(self._setName or tilesetNames()[1])
	elseif self._mode == "textures" then
		self:_showTextures()
	elseif self._mode == "colors" then
		self:_showColors()
	else
		self:_showDecals()
	end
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
