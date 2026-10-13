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
--
-- SHEET VIEW. A full-sheet tileset (Tileset.IsSheet — one entry standing for
-- the original source sheet over its uploaded pieces) is NOT shown in the
-- wrapped grid: wrapping a 60-wide sheet at 4 tiles per row is exactly what
-- scattered wall sets beyond recognition. It gets its own view instead — the
-- sheet in its native layout, scrollable both ways (right-drag pans), with
-- zoom, the empty cells left out (sheet.used), and the panel widened while it
-- is shown. Click picks one tile; drag selects a rectangle.
--
-- REGIONS are optional named rectangles of a sheet ("Beige wall"), kept in
-- sheet.regions. The region menu narrows the view to one; Save turns the
-- current drag selection into a new one, Edit renames/redraws the active one,
-- Del removes it. They edit the live config table, so like painting they last
-- only for the session — the X export prints each changed sheet's REGIONS
-- block (RegionExports) for pasting into Config/Tilesets.luau.
local UserInputService = game:GetService("UserInputService")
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

-- Sheet view: a wider, taller panel (a sheet is a 2-D picture, and a narrow
-- strip of it is the problem this view exists to fix), a toolbar row for
-- regions + zoom, and the on-screen size of one sheet cell per zoom step.
local SHEET_PANEL_W = 420
local SHEET_PANEL_H = 540
local BAR_H         = 22
local ZOOM_STEPS    = { 10, 14, 18, 24, 32, 44 }
local ZOOM_DEFAULT  = 3
local DEL_ARM_SECS  = 3   -- Del needs a second click within this window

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
-- Pieces of a full sheet are left out: the sheet shows all of them in place,
-- and listing each piece too is the clutter the sheet replaces. They still
-- resolve (and still open here via SetSelection) for paint that names them.
local function tilesetNames(): { string }
	local names = {}
	for k in pairs(Tilesets) do
		if not Tileset.SheetOfPiece(k) then
			names[#names + 1] = k
		end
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

	-- ---- Sheet view (hidden unless a full-sheet tileset is shown) ----------

	local function barButton(parent, name, x, w, text)
		local b = Instance.new("TextButton")
		b.Name             = name
		b.Position         = UDim2.new(x, 0, 0, 0)
		b.Size             = UDim2.new(w, -2, 1, 0)
		b.BackgroundColor3 = COL_HEADER
		b.BorderSizePixel  = 0
		b.Font             = Enum.Font.Gotham
		b.TextSize         = 11
		b.TextColor3       = COL_TEXT
		b.TextTruncate     = Enum.TextTruncate.AtEnd
		b.Text             = text
		b.AutoButtonColor  = true
		b.ZIndex           = 71
		b.Parent           = parent
		return b
	end

	local sheetBar = Instance.new("Frame")
	sheetBar.Name                   = "SheetBar"
	sheetBar.Position               = UDim2.fromOffset(0, TAB_H + HEADER_H + LAYER_H)
	sheetBar.Size                   = UDim2.new(1, 0, 0, BAR_H)
	sheetBar.BackgroundTransparency = 1
	sheetBar.ZIndex                 = 71
	sheetBar.Visible                = false
	sheetBar.Parent                 = frame
	local regionBtn = barButton(sheetBar, "Region", 0.00, 0.40, "Full sheet  \226\150\190")
	local saveBtn   = barButton(sheetBar, "Save",   0.40, 0.14, "Save")
	local editBtn   = barButton(sheetBar, "Edit",   0.54, 0.13, "Edit")
	local delBtn    = barButton(sheetBar, "Del",    0.67, 0.13, "Del")
	local zoomOut   = barButton(sheetBar, "ZoomOut", 0.80, 0.10, "\226\136\146")
	local zoomIn    = barButton(sheetBar, "ZoomIn",  0.90, 0.10, "+")

	local sheetScroll = Instance.new("ScrollingFrame")
	sheetScroll.Name                   = "Sheet"
	sheetScroll.BackgroundTransparency = 1
	sheetScroll.BorderSizePixel        = 0
	sheetScroll.ScrollBarThickness     = 8
	sheetScroll.ScrollingDirection     = Enum.ScrollingDirection.XY
	sheetScroll.CanvasSize             = UDim2.fromOffset(0, 0)
	sheetScroll.ZIndex                 = 71
	sheetScroll.Visible                = false
	sheetScroll.Parent                 = frame

	-- Sized to exactly (view cols x view rows) cells at the current zoom.
	-- Tiles are positioned by SCALE inside it, so zooming only resizes this
	-- one frame instead of touching a thousand labels.
	local sheetCanvas = Instance.new("Frame")
	sheetCanvas.Name             = "Canvas"
	sheetCanvas.BackgroundColor3 = Color3.fromRGB(15, 15, 18)
	sheetCanvas.BorderSizePixel  = 0
	sheetCanvas.ZIndex           = 71
	sheetCanvas.Parent           = sheetScroll

	-- Selected-tile cursor and drag-selection rectangle, above the tiles.
	local sheetCursor = Instance.new("Frame")
	sheetCursor.Name                   = "Cursor"
	sheetCursor.BackgroundTransparency = 1
	sheetCursor.ZIndex                 = 74
	sheetCursor.Visible                = false
	sheetCursor.Parent                 = sheetCanvas
	local cursorStroke = Instance.new("UIStroke")
	cursorStroke.Color     = COL_SEL
	cursorStroke.Thickness = 2
	cursorStroke.Parent    = sheetCursor

	local sheetSel = Instance.new("Frame")
	sheetSel.Name                   = "Selection"
	sheetSel.BackgroundColor3       = COL_SEL
	sheetSel.BackgroundTransparency = 0.8
	sheetSel.BorderSizePixel        = 0
	sheetSel.ZIndex                 = 74
	sheetSel.Visible                = false
	sheetSel.Parent                 = sheetCanvas
	local selStroke = Instance.new("UIStroke")
	selStroke.Color     = COL_SEL
	selStroke.Thickness = 1
	selStroke.Parent    = sheetSel

	-- One input catcher over the whole canvas, instead of a button per tile:
	-- a drag has to be tracked across cells, and per-tile buttons would each
	-- see only their own enter/leave.
	local sheetHit = Instance.new("TextButton")
	sheetHit.Name                   = "Hit"
	sheetHit.Size                   = UDim2.fromScale(1, 1)
	sheetHit.BackgroundTransparency = 1
	sheetHit.Text                   = ""
	sheetHit.AutoButtonColor        = false
	sheetHit.ZIndex                 = 75
	sheetHit.Parent                 = sheetCanvas

	-- Region menu: an in-panel list under the Region button, not a modal —
	-- same reason this module isn't SectorAssetPicker (see the header).
	local regionList = Instance.new("ScrollingFrame")
	regionList.Name                   = "RegionList"
	regionList.Position               = UDim2.fromOffset(0, TAB_H + HEADER_H + LAYER_H + BAR_H)
	regionList.Size                   = UDim2.new(0.6, 0, 0, 200)
	regionList.BackgroundColor3       = COL_HEADER
	regionList.BorderSizePixel        = 0
	regionList.ScrollBarThickness     = 6
	regionList.AutomaticCanvasSize    = Enum.AutomaticSize.Y
	regionList.CanvasSize             = UDim2.fromOffset(0, 0)
	regionList.ZIndex                 = 76
	regionList.Visible                = false
	regionList.Parent                 = frame
	local regionLayout = Instance.new("UIListLayout")
	regionLayout.SortOrder = Enum.SortOrder.LayoutOrder
	regionLayout.Parent    = regionList

	-- Region-name prompt, laid over the footer while open. Enter or OK
	-- commits, X cancels. Clicking away does NOT cancel: Edit expects you to
	-- drag a new rectangle on the sheet while the prompt waits.
	local promptRow = Instance.new("Frame")
	promptRow.Name                   = "Prompt"
	promptRow.AnchorPoint            = Vector2.new(0, 1)
	promptRow.Position               = UDim2.new(0, 0, 1, 0)
	promptRow.Size                   = UDim2.new(1, 0, 0, FOOTER_H)
	promptRow.BackgroundColor3       = COL_BG
	promptRow.BorderSizePixel        = 0
	promptRow.ZIndex                 = 76
	promptRow.Visible                = false
	promptRow.Parent                 = frame
	local promptBox = Instance.new("TextBox")
	promptBox.Name             = "Name"
	promptBox.Position         = UDim2.fromOffset(4, 5)
	promptBox.Size             = UDim2.new(0.76, -4, 1, -10)
	promptBox.BackgroundColor3 = COL_HEADER
	promptBox.BorderSizePixel  = 0
	promptBox.Font             = Enum.Font.Gotham
	promptBox.TextSize         = 12
	promptBox.TextColor3       = COL_TEXT
	promptBox.PlaceholderText  = "Region name"
	promptBox.PlaceholderColor3 = COL_DIM
	promptBox.ClearTextOnFocus = false
	promptBox.TextXAlignment   = Enum.TextXAlignment.Left
	promptBox.Text             = ""
	promptBox.ZIndex           = 77
	promptBox.Parent           = promptRow
	local promptOk = barButton(promptRow, "Ok", 0.76, 0.12, "OK")
	promptOk.Position = UDim2.new(0.76, 2, 0, 5)
	promptOk.Size     = UDim2.new(0.12, -4, 1, -10)
	promptOk.ZIndex   = 77
	local promptCancel = barButton(promptRow, "Cancel", 0.88, 0.12, "X")
	promptCancel.Position = UDim2.new(0.88, 0, 0, 5)
	promptCancel.Size     = UDim2.new(0.12, -4, 1, -10)
	promptCancel.ZIndex   = 77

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
		-- Sheet view
		_sheetBar     = sheetBar,
		_regionBtn    = regionBtn,
		_saveBtn      = saveBtn,
		_editBtn      = editBtn,
		_delBtn       = delBtn,
		_sheetScroll  = sheetScroll,
		_sheetCanvas  = sheetCanvas,
		_sheetCursor  = sheetCursor,
		_sheetSel     = sheetSel,
		_regionList   = regionList,
		_promptRow    = promptRow,
		_promptBox    = promptBox,
		_sheetLabels  = {},
		_sheetSet     = nil,   -- the sheet tileset table while the sheet view is up
		_view         = nil,   -- { col, row, cols, rows } — the sheet rect on screen
		_regionIdx    = nil,   -- index into sheet.regions, nil = full sheet
		_zoom         = ZOOM_DEFAULT,
		_sel          = nil,   -- { c0, r0, c1, r1 } sheet cells, inclusive, normalized
		_dragAnchor   = nil,   -- { col, row } while a left-drag is in progress
		_panFrom      = nil,   -- { mouse, canvasPos } while a right-drag pan is in progress
		_promptMode   = nil,   -- nil | "new" | "edit"
		_editIdx      = nil,   -- region being edited under _promptMode == "edit"
		_delArmedAt   = nil,   -- os.clock() of the first Del click
		_dirtySheets  = {},    -- [sheetName] = true once its regions changed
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

	-- Sheet view input. Left-drag selects (a plain click picks one tile);
	-- right-drag pans. Moves and releases come from UserInputService, so a drag
	-- that wanders off the canvas still tracks and still ends.
	table.insert(self._conns, sheetHit.InputBegan:Connect(function(input)
		if not self._view then return end
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			local c, r = self:_sheetCellAt(input.Position)
			self._dragAnchor = { c, r }
			self:_setSel(c, r, c, r)
		elseif input.UserInputType == Enum.UserInputType.MouseButton2 then
			self._panFrom = { input.Position, sheetScroll.CanvasPosition }
		end
	end))
	table.insert(self._conns, UserInputService.InputChanged:Connect(function(input)
		if input.UserInputType ~= Enum.UserInputType.MouseMovement or not self._view then return end
		if self._dragAnchor then
			local c, r = self:_sheetCellAt(input.Position)
			self:_setSel(self._dragAnchor[1], self._dragAnchor[2], c, r)
		elseif self._panFrom then
			local d = input.Position - self._panFrom[1]
			sheetScroll.CanvasPosition = self._panFrom[2] - Vector2.new(d.X, d.Y)
		end
	end))
	table.insert(self._conns, UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 and self._dragAnchor then
			self._dragAnchor = nil
			self:_finishSelection()
		elseif input.UserInputType == Enum.UserInputType.MouseButton2 then
			self._panFrom = nil
		end
	end))

	table.insert(self._conns, regionBtn.MouseButton1Click:Connect(function()
		self:_toggleRegionList()
	end))
	table.insert(self._conns, saveBtn.MouseButton1Click:Connect(function()
		self:_beginPrompt("new")
	end))
	table.insert(self._conns, editBtn.MouseButton1Click:Connect(function()
		self:_beginPrompt("edit")
	end))
	table.insert(self._conns, delBtn.MouseButton1Click:Connect(function()
		self:_deleteRegion()
	end))
	table.insert(self._conns, zoomOut.MouseButton1Click:Connect(function()
		self:_setZoom(self._zoom - 1)
	end))
	table.insert(self._conns, zoomIn.MouseButton1Click:Connect(function()
		self:_setZoom(self._zoom + 1)
	end))
	table.insert(self._conns, promptOk.MouseButton1Click:Connect(function()
		self:_commitPrompt()
	end))
	table.insert(self._conns, promptCancel.MouseButton1Click:Connect(function()
		self:_closePrompt()
	end))
	table.insert(self._conns, promptBox.FocusLost:Connect(function(enterPressed)
		if enterPressed then
			self:_commitPrompt()
		end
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
	-- On a sheet, a sampled tile outside the current region widens the view
	-- to the full sheet so the cursor is actually on screen.
	if self._view then
		local v = self._view
		local col, row = Tileset.ParseAutoKey(tileKey)
		if col and (col < v.col or row < v.row or col >= v.col + v.cols or row >= v.row + v.rows) then
			self._regionIdx = nil
			self:_showSheet(self._sheetSet, false)
		end
		self:_scrollToTile()
	end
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
	if self._view then
		self:_refreshSheetMarks()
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
	local sheetChanged = setName ~= self._setName
	self._setName = setName
	for _, b in pairs(self._buttons) do
		b:Destroy()
	end
	table.clear(self._buttons)

	local set = setName and Tileset.Get(setName)
	local isSheet = Tileset.IsSheet(set)
	self:_setSheetLayout(isSheet)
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
	if isSheet then
		self:_showSheet(set, sheetChanged)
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

-- ============================================================
-- Sheet view
-- ============================================================

-- Panel shape for the sheet view (on) or every other view (off). Turning it
-- off drops the sheet's labels and any half-finished region prompt; the
-- chosen region and zoom are kept for the next time the sheet is shown.
function SectorTilePalette:_setSheetLayout(on: boolean)
	self._frame.Size = if on
		then UDim2.fromOffset(SHEET_PANEL_W, SHEET_PANEL_H)
		else UDim2.fromOffset(PANEL_W, PANEL_H)
	self._grid.Visible        = not on
	self._sheetBar.Visible    = on
	self._sheetScroll.Visible = on
	local y = TAB_H + HEADER_H + LAYER_H + BAR_H
	self._sheetScroll.Position = UDim2.fromOffset(0, y)
	self._sheetScroll.Size     = UDim2.new(1, 0, 1, -(y + FOOTER_H))
	if not on then
		self._regionList.Visible = false
		self:_closePrompt()
		for _, l in ipairs(self._sheetLabels) do
			l:Destroy()
		end
		table.clear(self._sheetLabels)
		self._sheetSet, self._view = nil, nil
		self._dragAnchor, self._panFrom = nil, nil
	end
end

function SectorTilePalette:_showSheet(set, sheetChanged: boolean)
	self._sheetSet = set
	local sheet = set.sheet
	if sheetChanged then
		self._regionIdx, self._sel = nil, nil
	end
	if self._regionIdx and not (sheet.regions and sheet.regions[self._regionIdx]) then
		self._regionIdx = nil
	end
	local region = self._regionIdx and sheet.regions[self._regionIdx]
	local cols, rows = Tileset.SheetGrid(set)
	self._view = if region
		then { col = region.col, row = region.row, cols = region.cols, rows = region.rows }
		else { col = 0, row = 0, cols = cols, rows = rows }
	local v = self._view

	for _, l in ipairs(self._sheetLabels) do
		l:Destroy()
	end
	table.clear(self._sheetLabels)
	local firstKey
	for r = v.row, v.row + v.rows - 1 do
		for c = v.col, v.col + v.cols - 1 do
			if Tileset.SheetUsed(set, c, r) then
				local pieceName, pieceKey = Tileset.SheetPiece(set, c, r)
				local piece = pieceName and Tileset.Get(pieceName)
				if piece then
					firstKey = firstKey or Tileset.AutoKey(c, r)
					local lbl = Instance.new("ImageLabel")
					lbl.Name            = "Tile_" .. Tileset.AutoKey(c, r)
					lbl.Position        = UDim2.fromScale((c - v.col) / v.cols, (r - v.row) / v.rows)
					lbl.Size            = UDim2.fromScale(1 / v.cols, 1 / v.rows)
					lbl.BorderSizePixel = 0
					lbl.ScaleType       = Enum.ScaleType.Stretch
					lbl.ResampleMode    = TOPDOWN_RESAMPLE
					lbl.ZIndex          = 72
					if Tileset.IsPlaceholder(piece) then
						-- A piece without uploaded art yet: its hashed swatch,
						-- same stand-in the rest of the editor shows for it.
						lbl.BackgroundColor3       = SectorTilePalette.PlaceholderColor(piece, pieceKey)
						lbl.BackgroundTransparency = 0
					else
						local px, py, pw, ph = Tileset.PixelRect(piece, pieceKey)
						lbl.Image                  = piece.image
						lbl.ImageRectOffset        = Vector2.new(px, py)
						lbl.ImageRectSize          = Vector2.new(pw, ph)
						lbl.BackgroundTransparency = 1
					end
					lbl.Parent = self._sheetCanvas
					self._sheetLabels[#self._sheetLabels + 1] = lbl
				end
			end
		end
	end

	-- Same "paint works without an extra click" default ShowTileset gives an
	-- ordinary tileset — but a tile picked elsewhere on the sheet is kept even
	-- when this region doesn't show it.
	local col, row = Tileset.ParseAutoKey(self._tileKey)
	if not col or not Tileset.SheetPiece(set, col, row) then
		self._tileKey = firstKey
	end

	self:_applyZoom()
	self:_refreshSheetMarks()
	if sheetChanged then
		self:_scrollToTile()
	end
end

function SectorTilePalette:_applyZoom()
	local v = self._view
	if not v then return end
	local px = ZOOM_STEPS[self._zoom]
	local size = UDim2.fromOffset(px * v.cols, px * v.rows)
	self._sheetCanvas.Size     = size
	self._sheetScroll.CanvasSize = size
end

-- Zooms about the middle of what is currently on screen.
function SectorTilePalette:_setZoom(step: number)
	step = math.clamp(step, 1, #ZOOM_STEPS)
	if step == self._zoom or not self._view then return end
	local scroll = self._sheetScroll
	local ratio = ZOOM_STEPS[step] / ZOOM_STEPS[self._zoom]
	local half = scroll.AbsoluteSize / 2
	local center = (scroll.CanvasPosition + half) * ratio
	self._zoom = step
	self:_applyZoom()
	scroll.CanvasPosition = Vector2.new(math.max(0, center.X - half.X), math.max(0, center.Y - half.Y))
end

-- Centers the selected tile, if it is inside the current view.
function SectorTilePalette:_scrollToTile()
	local v = self._view
	local col, row = Tileset.ParseAutoKey(self._tileKey)
	if not v or not col then return end
	local px = ZOOM_STEPS[self._zoom]
	local size = self._sheetScroll.AbsoluteSize
	self._sheetScroll.CanvasPosition = Vector2.new(
		math.max(0, (col - v.col + 0.5) * px - size.X / 2),
		math.max(0, (row - v.row + 0.5) * px - size.Y / 2))
end

-- Screen position -> sheet cell, clamped into the current view.
function SectorTilePalette:_sheetCellAt(pos): (number, number)
	local v = self._view
	local ap, as = self._sheetCanvas.AbsolutePosition, self._sheetCanvas.AbsoluteSize
	local c = math.floor((pos.X - ap.X) / as.X * v.cols)
	local r = math.floor((pos.Y - ap.Y) / as.Y * v.rows)
	return v.col + math.clamp(c, 0, v.cols - 1), v.row + math.clamp(r, 0, v.rows - 1)
end

function SectorTilePalette:_setSel(c0: number, r0: number, c1: number, r1: number)
	self._sel = { math.min(c0, c1), math.min(r0, r1), math.max(c0, c1), math.max(r0, r1) }
	self:_refreshSheetMarks()
end

-- End of a left-drag: a single cell is a tile pick, anything bigger stays
-- selected for Save/Edit.
function SectorTilePalette:_finishSelection()
	local s = self._sel
	if not s then return end
	if s[1] == s[3] and s[2] == s[4] then
		self._sel = nil
		if Tileset.SheetUsed(self._sheetSet, s[1], s[2]) and Tileset.SheetPiece(self._sheetSet, s[1], s[2]) then
			self._tileKey = Tileset.AutoKey(s[1], s[2])
			if self._onPick then
				self._onPick(self._setName, self._tileKey)
			end
		end
	end
	self:_refreshSheetMarks()
end

-- Cursor, selection rectangle, toolbar state and footer — everything that
-- follows the current tile/selection/region without rebuilding the tiles.
function SectorTilePalette:_refreshSheetMarks()
	local v = self._view
	if not v then return end
	local function place(frame, c0, r0, c1, r1)
		-- Clip to the view; hide when nothing of it is on screen.
		c0, r0 = math.max(c0, v.col), math.max(r0, v.row)
		c1, r1 = math.min(c1, v.col + v.cols - 1), math.min(r1, v.row + v.rows - 1)
		if c1 < c0 or r1 < r0 then
			frame.Visible = false
			return
		end
		frame.Position = UDim2.fromScale((c0 - v.col) / v.cols, (r0 - v.row) / v.rows)
		frame.Size     = UDim2.fromScale((c1 - c0 + 1) / v.cols, (r1 - r0 + 1) / v.rows)
		frame.Visible  = true
	end

	local col, row = Tileset.ParseAutoKey(self._tileKey)
	if col then
		place(self._sheetCursor, col, row, col, row)
	else
		self._sheetCursor.Visible = false
	end
	local s = self._sel
	if s then
		place(self._sheetSel, s[1], s[2], s[3], s[4])
	else
		self._sheetSel.Visible = false
	end

	local regions = self._sheetSet.sheet.regions or {}
	local region = self._regionIdx and regions[self._regionIdx]
	self._regionBtn.Text = (if region then region.name else "Full sheet") .. "  \226\150\190"
	self._saveBtn.TextColor3 = if s then COL_TEXT else COL_DIM
	self._editBtn.TextColor3 = if region then COL_TEXT else COL_DIM
	self._delBtn.TextColor3  = if region then COL_TEXT else COL_DIM

	if s and (s[1] ~= s[3] or s[2] ~= s[4]) then
		self:_sheetFooter(string.format("Selected %dx%d — Save to name it as a region",
			s[3] - s[1] + 1, s[4] - s[2] + 1))
	elseif col then
		local pieceName = Tileset.SheetPiece(self._sheetSet, col, row)
		self:_sheetFooter(string.format("%s  (%s)   right-drag to pan", self._tileKey, pieceName or "?"))
	else
		self:_sheetFooter("Click a tile; drag to select a rectangle")
	end
end

function SectorTilePalette:_sheetFooter(text: string, isError: boolean?)
	self._footer.Text       = text
	self._footer.TextColor3 = if isError then COL_ERR else COL_DIM
end

-- nil = the full sheet. Fits the region's width to the panel.
function SectorTilePalette:_selectRegion(idx: number?)
	self._regionList.Visible = false
	self._regionIdx = idx
	local region = idx and self._sheetSet.sheet.regions[idx]
	if region then
		local avail = SHEET_PANEL_W - 12
		local step = 1
		for i, px in ipairs(ZOOM_STEPS) do
			if px * region.cols <= avail then
				step = i
			end
		end
		self._zoom = step
	end
	self:_showSheet(self._sheetSet, false)
	self._sheetScroll.CanvasPosition = Vector2.zero
end

function SectorTilePalette:_toggleRegionList()
	local list = self._regionList
	if list.Visible then
		list.Visible = false
		return
	end
	for _, child in ipairs(list:GetChildren()) do
		if child:IsA("TextButton") then
			child:Destroy()
		end
	end
	local function entry(order, text, idx)
		local b = Instance.new("TextButton")
		b.LayoutOrder      = order
		b.Size             = UDim2.new(1, 0, 0, 22)
		b.BackgroundColor3 = if idx == self._regionIdx then Color3.fromRGB(70, 58, 20) else COL_HEADER
		b.BorderSizePixel  = 0
		b.Font             = Enum.Font.Gotham
		b.TextSize         = 11
		b.TextColor3       = COL_TEXT
		b.TextXAlignment   = Enum.TextXAlignment.Left
		b.TextTruncate     = Enum.TextTruncate.AtEnd
		b.Text             = "  " .. text
		b.AutoButtonColor  = true
		b.ZIndex           = 77
		b.Parent           = list
		-- Destroyed with the entry on the next rebuild, so not tracked in _conns.
		b.MouseButton1Click:Connect(function()
			self:_selectRegion(idx)
		end)
	end
	entry(0, "Full sheet", nil)
	for i, r in ipairs(self._sheetSet.sheet.regions or {}) do
		entry(i, r.name, i)
	end
	list.Visible = true
end

-- "new": name the current drag selection. "edit": rename/redraw the active
-- region — the view widens to the full sheet with the region pre-selected, so
-- a fresh drag redraws it; leaving the selection alone keeps its bounds.
function SectorTilePalette:_beginPrompt(mode: string)
	if not self._sheetSet then return end
	self._regionList.Visible = false
	if mode == "new" then
		if not self._sel then
			self:_sheetFooter("Drag across tiles on the sheet first, then Save.", true)
			return
		end
		self._promptBox.Text = ""
		self._promptBox.PlaceholderText = "Region name"
	else
		local idx = self._regionIdx
		local region = idx and self._sheetSet.sheet.regions[idx]
		if not region then
			self:_sheetFooter("Pick a region from the menu first, then Edit.", true)
			return
		end
		self._editIdx = idx
		self:_selectRegion(nil)
		self:_setSel(region.col, region.row, region.col + region.cols - 1, region.row + region.rows - 1)
		local px = ZOOM_STEPS[self._zoom]
		self._sheetScroll.CanvasPosition = Vector2.new(region.col * px, region.row * px)
		self._promptBox.Text = region.name
	end
	self._promptMode = mode
	self._promptRow.Visible = true
	self._promptBox:CaptureFocus()
end

function SectorTilePalette:_commitPrompt()
	local mode = self._promptMode
	if not mode or not self._sheetSet then return end
	local name = string.match(self._promptBox.Text, "^%s*(.-)%s*$")
	if name == "" then
		self._promptBox:CaptureFocus()
		return
	end
	local sheet = self._sheetSet.sheet
	sheet.regions = sheet.regions or {}
	local s = self._sel
	local idx
	if mode == "new" then
		if not s then
			self:_closePrompt()
			return
		end
		table.insert(sheet.regions, {
			name = name, col = s[1], row = s[2], cols = s[3] - s[1] + 1, rows = s[4] - s[2] + 1,
		})
		idx = #sheet.regions
	else
		local region = sheet.regions[self._editIdx]
		if not region then
			self:_closePrompt()
			return
		end
		region.name = name
		if s then
			region.col, region.row = s[1], s[2]
			region.cols, region.rows = s[3] - s[1] + 1, s[4] - s[2] + 1
		end
		idx = self._editIdx
	end
	self._dirtySheets[self._setName] = true
	self:_closePrompt()
	self._sel = nil
	self:_selectRegion(idx)
end

function SectorTilePalette:_closePrompt()
	self._promptMode, self._editIdx = nil, nil
	self._promptRow.Visible = false
	if self._promptBox:IsFocused() then
		self._promptBox:ReleaseFocus()
	end
end

-- Two clicks within DEL_ARM_SECS: one stray click shouldn't cost a region.
function SectorTilePalette:_deleteRegion()
	local regions = self._sheetSet and self._sheetSet.sheet.regions
	local idx = self._regionIdx
	if not (regions and idx and regions[idx]) then
		self:_sheetFooter("Pick a region from the menu first, then Del.", true)
		return
	end
	local armed = self._delArmedAt and os.clock() - self._delArmedAt < DEL_ARM_SECS
	if not armed then
		self._delArmedAt = os.clock()
		self._delBtn.Text = "Sure?"
		local stamp = self._delArmedAt
		task.delay(DEL_ARM_SECS, function()
			if self._delArmedAt == stamp then
				self._delArmedAt = nil
				self._delBtn.Text = "Del"
			end
		end)
		return
	end
	self._delArmedAt = nil
	self._delBtn.Text = "Del"
	table.remove(regions, idx)
	self._dirtySheets[self._setName] = true
	self:_selectRegion(nil)
end

-- One pasteable REGIONS block per sheet whose regions changed this session
-- (Tileset.SerializeSheetRegions). GameManager prints these on X export.
-- Sheets stay listed after an export, so exporting twice prints them twice
-- rather than silently dropping the second copy.
function SectorTilePalette:RegionExports(): { string }
	local names = {}
	for name in pairs(self._dirtySheets) do
		names[#names + 1] = name
	end
	table.sort(names)
	local out = {}
	for _, name in ipairs(names) do
		local set = Tileset.Get(name)
		if Tileset.IsSheet(set) then
			out[#out + 1] = Tileset.SerializeSheetRegions(name, set)
		end
	end
	return out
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
	-- Only "tiles" can show a sheet; ShowTileset turns the sheet view back on
	-- when the browsed set is one.
	self:_setSheetLayout(false)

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
