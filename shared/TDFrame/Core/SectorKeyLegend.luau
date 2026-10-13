-- SectorKeyLegend: searchable, categorized keybind reference for the level
-- editor.
--
-- Replaces the old `editorKeyLegend` in GameManager.luau — a single
-- hardcoded TextLabel that jammed every binding into one fixed-size
-- (0.22 x 0.44 scale) box with no scrolling, so the list clipped once it
-- grew past a screenful and there was no way to find a binding except
-- reading the whole thing top to bottom.
--
-- One Frame that collapses to a slim title bar and expands to a searchable,
-- scrolling, category-grouped list — click the bar or press the bound key
-- (Slash, wired from GameManager's central InputBegan dispatch — see
-- Toggle() below) to open/close it. Screengui-parented, not canvas, for the
-- same reason SectorEditPanel/SectorTilePalette are: it has to survive
-- canvas.Visible = false when FP editing hides canvas underneath it.
--
-- This module does no input listening of its own beyond the search box and
-- its own buttons — the Slash keybind itself is dispatched from
-- GameManager's single InputBegan handler, same convention every other
-- editor key (Y, L, J, ...) already follows, so there's one place that
-- decides what fires in "editing" state, not two competing ones.
local SectorKeyLegend = {}
SectorKeyLegend.__index = SectorKeyLegend

local BG         = Color3.fromRGB(20, 20, 25)
local BG_ROW     = Color3.fromRGB(32, 32, 38)
local BG_ROW_DIM = Color3.fromRGB(26, 26, 31)
local STROKE_COL = Color3.fromRGB(60, 60, 68)
local ACCENT     = Color3.fromRGB(255, 210, 90)
local TEXT_COL   = Color3.fromRGB(220, 220, 220)
local DIM_HEX    = "8C8C91"
local FONT       = Enum.Font.Code
local HEADER_H   = 26
local COLLAPSED_SIZE = Vector2.new(210, HEADER_H)
local EXPANDED_SIZE  = Vector2.new(340, 430)

-- Category -> rows, carried over verbatim from the old flattened legend
-- string, just structured instead of hand-wrapped into one TextLabel. `keys`
-- renders as the bold accent-colored badge text, `desc` as the wrapped body
-- (RichText, so a row can dim a parenthetical without a second label).
local CATEGORIES = {
	{
		name = "General",
		rows = {
			{ keys = "WASD", desc = "Pan the view <font color=\"#" .. DIM_HEX .. "\">(top-down only — FP flies instead, see K)</font>" },
			{ keys = "B", desc = "Exit editor" },
			{ keys = "G", desc = "Swap view <font color=\"#" .. DIM_HEX .. "\">(top-down / first-person)</font>" },
			{ keys = "K", desc = "Unlock mouse <font color=\"#" .. DIM_HEX .. "\">(FP only)</font>" },
			{ keys = "X", desc = "Export map" },
			{ keys = "T", desc = "Toggle minimap" },
			{ keys = "M", desc = "Cycle map viewer" },
		},
	},
	{
		name = "Create / Edit",
		rows = {
			{ keys = "V", desc = "Draw sector <font color=\"#" .. DIM_HEX .. "\">(U cancel, Backspace undo point)</font>" },
			{ keys = "H", desc = "Draw hole/pillar <font color=\"#" .. DIM_HEX .. "\">(U cancel, Backspace undo point)</font>" },
			{ keys = "R", desc = "Draw room — a paired hole, independently editable <font color=\"#" .. DIM_HEX .. "\">(pits, short walls)</font>" },
			{ keys = "1", desc = "Place object" },
			{ keys = "2", desc = "Place emitter" },
			{ keys = "3", desc = "Place interactable" },
			{ keys = "4", desc = "Place exit" },
			{ keys = "5", desc = "Place decal <font color=\"#" .. DIM_HEX .. "\">(floor/wall)</font>" },
			{ keys = "6", desc = "Place sound" },
			{ keys = "7", desc = "Place camera cue" },
			{ keys = "J", desc = "Split selected edge" },
			{ keys = "Shift+Click", desc = "Multi-select <font color=\"#" .. DIM_HEX .. "\">(drag any selected item to move all)</font>" },
			{ keys = "C", desc = "Copy selected" },
			{ keys = "P", desc = "Paste at cursor" },
			{ keys = "Delete", desc = "Delete selected" },
		},
	},
	{
		name = "Surface Paint",
		rows = {
			{ keys = "Y", desc = "Toggle paint mode <font color=\"#" .. DIM_HEX .. "\">(palette on right)</font>" },
			{ keys = "L", desc = "Cycle layer — floor / ceiling / wall / floor bg <font color=\"#" .. DIM_HEX .. "\">(floor bg needs a floor tile there first — it paints behind that tile's own transparent margin)</font>" },
			{ keys = "Shift+L", desc = "Toggle clip-to-sector <font color=\"#" .. DIM_HEX .. "\">(off = draw past edges and over void — 2-D only)</font>" },
			{ keys = "Shift", desc = "Erase <font color=\"#" .. DIM_HEX .. "\">(hold while painting)</font>" },
			{ keys = "Alt", desc = "Eyedrop <font color=\"#" .. DIM_HEX .. "\">(hold while painting)</font>" },
			{ keys = "—", desc = "2-D: click/drag paints floor + ceiling. FP: hold click, aim at the surface. <font color=\"#" .. DIM_HEX .. "\">Walls are FP-only.</font>" },
		},
	},
}

local function makeStroke(parent)
	local stroke = Instance.new("UIStroke")
	stroke.Color = STROKE_COL
	stroke.Thickness = 1
	stroke.Transparency = 0.4
	stroke.Parent = parent
	return stroke
end

local function makeCorner(parent, radius)
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, radius or 6)
	corner.Parent = parent
	return corner
end

function SectorKeyLegend.new(screenGui)
	local container = Instance.new("Frame")
	container.Name                   = "SectorKeyLegend"
	container.Size                   = UDim2.fromOffset(COLLAPSED_SIZE.X, COLLAPSED_SIZE.Y)
	container.Position               = UDim2.fromScale(0.02, 0.08)
	container.BackgroundColor3       = BG
	container.BackgroundTransparency = 0.05
	container.BorderSizePixel        = 0
	container.ClipsDescendants       = true
	container.ZIndex                 = 72
	container.Visible                = false
	container.Parent                 = screenGui
	makeCorner(container, 6)
	makeStroke(container)

	local headerBtn = Instance.new("TextButton")
	headerBtn.Name                   = "Header"
	headerBtn.Size                   = UDim2.new(1, 0, 0, HEADER_H)
	headerBtn.BackgroundTransparency = 1
	headerBtn.AutoButtonColor        = false
	headerBtn.Font                   = FONT
	headerBtn.TextSize               = 13
	headerBtn.TextColor3             = ACCENT
	headerBtn.TextXAlignment         = Enum.TextXAlignment.Left
	headerBtn.ZIndex                 = 73
	headerBtn.Parent                 = container
	local headerPad = Instance.new("UIPadding")
	headerPad.PaddingLeft = UDim.new(0, 8)
	headerPad.Parent = headerBtn

	local searchBox = Instance.new("TextBox")
	searchBox.Name                   = "Search"
	searchBox.Size                   = UDim2.new(1, -16, 0, 24)
	searchBox.Position               = UDim2.new(0, 8, 0, HEADER_H + 6)
	searchBox.BackgroundColor3       = Color3.fromRGB(35, 35, 40)
	searchBox.BorderSizePixel        = 0
	searchBox.Font                   = FONT
	searchBox.TextSize               = 12
	searchBox.TextColor3             = TEXT_COL
	searchBox.PlaceholderText        = "Search keys or actions..."
	searchBox.PlaceholderColor3      = Color3.fromRGB(120, 120, 125)
	searchBox.ClearTextOnFocus       = false
	searchBox.Text                   = ""
	searchBox.ZIndex                 = 73
	searchBox.Parent                 = container
	makeCorner(searchBox, 4)
	local searchPad = Instance.new("UIPadding")
	searchPad.PaddingLeft = UDim.new(0, 6)
	searchPad.Parent = searchBox

	local list = Instance.new("ScrollingFrame")
	list.Name                   = "List"
	list.Position                = UDim2.new(0, 8, 0, HEADER_H + 6 + 24 + 6)
	list.Size                    = UDim2.new(1, -16, 1, -(HEADER_H + 6 + 24 + 6 + 8))
	list.BackgroundTransparency  = 1
	list.BorderSizePixel         = 0
	list.ScrollBarThickness      = 4
	list.ScrollBarImageColor3    = STROKE_COL
	list.CanvasSize              = UDim2.fromOffset(0, 0)
	list.AutomaticCanvasSize     = Enum.AutomaticSize.Y
	list.ZIndex                  = 73
	list.Parent                  = container

	local listLayout = Instance.new("UIListLayout")
	listLayout.SortOrder = Enum.SortOrder.LayoutOrder
	listLayout.Padding   = UDim.new(0, 4)
	listLayout.Parent    = list

	-- Built once; filtering only ever flips Visible (UIListLayout skips
	-- invisible children automatically, so hidden rows don't leave gaps and
	-- AutomaticCanvasSize shrinks to match).
	local sections = {}  -- { header = TextLabel, rows = { {frame, keys, desc} } }
	local order = 0

	for _, category in ipairs(CATEGORIES) do
		order += 1
		local header = Instance.new("TextLabel")
		header.Size                   = UDim2.new(1, 0, 0, 18)
		header.BackgroundTransparency = 1
		header.Font                   = FONT
		header.TextSize               = 11
		header.TextColor3             = ACCENT
		header.TextTransparency       = 0.25
		header.TextXAlignment         = Enum.TextXAlignment.Left
		header.Text                   = string.upper(category.name)
		header.LayoutOrder            = order
		header.ZIndex                 = 73
		header.Parent                 = list

		local rowEntries = {}
		for _, row in ipairs(category.rows) do
			order += 1
			local rowFrame = Instance.new("Frame")
			rowFrame.Size                   = UDim2.new(1, 0, 0, 0)
			rowFrame.AutomaticSize          = Enum.AutomaticSize.Y
			rowFrame.BackgroundColor3       = if #rowEntries % 2 == 0 then BG_ROW else BG_ROW_DIM
			rowFrame.BackgroundTransparency = 0.15
			rowFrame.BorderSizePixel        = 0
			rowFrame.LayoutOrder            = order
			rowFrame.ZIndex                 = 73
			rowFrame.Parent                 = list
			makeCorner(rowFrame, 4)

			local rowPad = Instance.new("UIPadding")
			rowPad.PaddingLeft   = UDim.new(0, 6)
			rowPad.PaddingRight  = UDim.new(0, 6)
			rowPad.PaddingTop    = UDim.new(0, 4)
			rowPad.PaddingBottom = UDim.new(0, 4)
			rowPad.Parent        = rowFrame

			local badge = Instance.new("TextLabel")
			badge.Size                   = UDim2.new(1, 0, 0, 14)
			badge.BackgroundTransparency = 1
			badge.Font                   = Enum.Font.Code
			badge.TextSize               = 12
			badge.TextColor3             = ACCENT
			badge.TextXAlignment         = Enum.TextXAlignment.Left
			badge.Text                   = row.keys
			badge.LayoutOrder            = 1
			badge.ZIndex                 = 74
			badge.Parent                 = rowFrame

			local desc = Instance.new("TextLabel")
			desc.Size                   = UDim2.new(1, 0, 0, 0)
			desc.AutomaticSize          = Enum.AutomaticSize.Y
			desc.BackgroundTransparency = 1
			desc.Font                   = Enum.Font.Code
			desc.TextSize               = 12
			desc.TextColor3             = TEXT_COL
			desc.TextXAlignment         = Enum.TextXAlignment.Left
			desc.TextWrapped            = true
			desc.RichText               = true
			desc.Text                   = row.desc
			desc.LayoutOrder            = 2
			desc.ZIndex                 = 74
			desc.Parent                 = rowFrame

			local rowLayout = Instance.new("UIListLayout")
			rowLayout.SortOrder = Enum.SortOrder.LayoutOrder
			rowLayout.Padding   = UDim.new(0, 1)
			rowLayout.Parent    = rowFrame

			-- Plain-text version (no RichText tags) for the search match —
			-- keeps the highlight-free query simple and case-insensitive.
			local plainDesc = row.desc:gsub("<[^>]->", ""):lower()
			table.insert(rowEntries, {
				frame = rowFrame,
				searchText = row.keys:lower() .. " " .. plainDesc,
			})
		end

		table.insert(sections, { header = header, rows = rowEntries })
	end

	local self = setmetatable({
		_container = container,
		_headerBtn = headerBtn,
		_searchBox = searchBox,
		_sections  = sections,
		_active    = false,
		_open      = false,
	}, SectorKeyLegend)

	local function updateHeaderText()
		headerBtn.Text = if self._open then "Keybinds  (Esc/Slash to close)" else "⌨  Keybinds  (Slash)"
	end
	updateHeaderText()
	self._updateHeaderText = updateHeaderText

	headerBtn.Activated:Connect(function()
		self:Toggle()
	end)

	searchBox:GetPropertyChangedSignal("Text"):Connect(function()
		self:_applyFilter(searchBox.Text)
	end)

	return self
end

function SectorKeyLegend:_applyFilter(query)
	query = query:lower():gsub("^%s+", ""):gsub("%s+$", "")
	for _, section in ipairs(self._sections) do
		local anyVisible = false
		for _, entry in ipairs(section.rows) do
			local visible = query == "" or entry.searchText:find(query, 1, true) ~= nil
			entry.frame.Visible = visible
			anyVisible = anyVisible or visible
		end
		section.header.Visible = anyVisible
	end
end

function SectorKeyLegend:Open()
	if not self._active or self._open then return end
	self._open = true
	self._container.Size = UDim2.fromOffset(EXPANDED_SIZE.X, EXPANDED_SIZE.Y)
	self._searchBox.Visible = true
	self._searchBox:CaptureFocus()
	self._updateHeaderText()
end

function SectorKeyLegend:Close()
	if not self._open then return end
	self._open = false
	self._container.Size = UDim2.fromOffset(COLLAPSED_SIZE.X, COLLAPSED_SIZE.Y)
	self._searchBox:ReleaseFocus(false)
	self._updateHeaderText()
end

function SectorKeyLegend:Toggle()
	if self._open then self:Close() else self:Open() end
end

-- Shows/hides the collapsed bar entirely — called from "editing"'s
-- onEnter/onExit alongside editorBanner's own Visible lifecycle. Turning
-- off also force-closes the expanded panel so re-entering the editor never
-- comes back with a stale search still filtering the list.
function SectorKeyLegend:SetActive(active)
	self._active = active
	self._container.Visible = active
	if not active then
		self._searchBox.Text = ""
		self:_applyFilter("")
		self:Close()
	end
end

function SectorKeyLegend:IsOpen()
	return self._open
end

function SectorKeyLegend:Destroy()
	self._container:Destroy()
end

return SectorKeyLegend
