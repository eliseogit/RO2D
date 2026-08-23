-- SectorAssetPicker: reusable modal popup listing named config entries
-- (textures from Config/Textures.luau, sprites from Config/Sprites.luau) —
-- opened from SectorEditPanel's per-row "..." browse buttons so a texture/
-- sprite field can be picked from what's already configured instead of
-- hand-typed. Knows nothing about textures or sprites specifically — the
-- caller builds `entries` from whichever config table is relevant and reads
-- back whichever field of the picked entry it needs (SectorEditPanel reads
-- `entry.asset` for a texture pick, `entry.key` for a sprite pick — see its
-- own header note on why those differ).
--
-- Parented to SCREENGUI (not canvas) — same reasoning as SectorEditPanel:
-- must render in both 2-D and FP editing, and canvas.Visible=false in FP
-- would otherwise hide it entirely.
--
-- ZIndex 80-82: above every other editor chrome (banner/legend/panel top out
-- at 70) but below the system-level pause/title/fade layer (85+, see
-- SectorEditOverlay's header) — reads as a modal over the editor without
-- fighting anything more global.
--
-- Rows are rebuilt (not pooled) on every Open() call — entry counts here are
-- small and this is a rarely-opened click-driven modal, not a per-frame
-- redraw, so the pooling discipline the rest of the editor UI uses for
-- vertices/edges would be pure overhead here.
local SectorAssetPicker = {}
SectorAssetPicker.__index = SectorAssetPicker

local ROW_HEIGHT = 28
local ROW_PAD = 2

-- Whether `v` (a config record, or any value nested inside one) still
-- carries a "YOUR_..." placeholder asset id anywhere. Shared by every
-- caller that builds an `entries` list for :Open — an unconfigured entry
-- isn't usable yet and would otherwise list as selectable-but-broken.
function SectorAssetPicker.HasPlaceholder(v, seen)
	seen = seen or {}
	if type(v) == "string" then
		return v:find("YOUR_") ~= nil
	end
	if type(v) == "table" and not seen[v] then
		seen[v] = true
		for _, sub in pairs(v) do
			if SectorAssetPicker.HasPlaceholder(sub, seen) then
				return true
			end
		end
	end
	return false
end

-- Appends entries from a Config-shaped table ({[key]={name=,asset=,...}})
-- into `entries`, skipping placeholder records; if `requireAsset` is set,
-- also skips any entry with no top-level `.asset` (a directional/animated/
-- sheet Sprites entry has no single asset id to hand a texture-shaped
-- field, so a caller mixing Textures+Sprites into one texture-flavored list
-- must exclude those — a plain single-config picker has no such
-- requirement, since e.g. a sprite pick can resolve via `.key` instead).
function SectorAssetPicker.AddEntries(entries, config, requireAsset)
	for key, cfg in pairs(config) do
		if not SectorAssetPicker.HasPlaceholder(cfg) and (not requireAsset or cfg.asset) then
			entries[#entries + 1] = { key = key, label = cfg.name or key, asset = cfg.asset }
		end
	end
end

function SectorAssetPicker.new(screenGui)
	local backdrop = Instance.new("TextButton")
	backdrop.Name                   = "SectorAssetPickerBackdrop"
	backdrop.Size                   = UDim2.fromScale(1, 1)
	backdrop.BackgroundColor3       = Color3.new(0, 0, 0)
	backdrop.BackgroundTransparency = 0.5
	backdrop.BorderSizePixel        = 0
	backdrop.Text                   = ""
	backdrop.AutoButtonColor        = false
	backdrop.ZIndex                 = 80
	backdrop.Visible                = false
	backdrop.Parent                 = screenGui

	local popup = Instance.new("Frame")
	popup.Name                   = "Popup"
	popup.AnchorPoint            = Vector2.new(0.5, 0.5)
	popup.Position                = UDim2.fromScale(0.5, 0.5)
	popup.Size                   = UDim2.fromOffset(260, 320)
	popup.BackgroundColor3       = Color3.fromRGB(25, 25, 30)
	popup.BorderSizePixel        = 0
	popup.ZIndex                 = 81
	-- Active=true so clicks on blank space WITHIN the popup (title bar,
	-- gaps between rows) are consumed here rather than falling through to
	-- the backdrop button underneath and closing the picker unintentionally
	-- — only an actual backdrop click (outside the popup) or the X button
	-- should close it.
	popup.Active                 = true
	popup.Parent                 = backdrop

	local title = Instance.new("TextLabel")
	title.Name                   = "Title"
	title.Size                   = UDim2.new(1, 0, 0, 24)
	title.BackgroundTransparency = 1
	title.TextColor3             = Color3.fromRGB(255, 210, 90)
	title.Font                   = Enum.Font.Code
	title.TextSize               = 13
	title.Text                   = "Select an asset"
	title.ZIndex                 = 82
	title.Parent                 = popup

	local closeBtn = Instance.new("TextButton")
	closeBtn.Name                   = "Close"
	closeBtn.AnchorPoint            = Vector2.new(1, 0)
	closeBtn.Position               = UDim2.new(1, -4, 0, 4)
	closeBtn.Size                   = UDim2.fromOffset(18, 18)
	closeBtn.BackgroundColor3       = Color3.fromRGB(60, 60, 66)
	closeBtn.BorderSizePixel        = 0
	closeBtn.Text                   = "X"
	closeBtn.TextColor3             = Color3.fromRGB(230, 230, 230)
	closeBtn.Font                   = Enum.Font.Code
	closeBtn.TextSize               = 12
	closeBtn.ZIndex                 = 82
	closeBtn.Parent                 = popup

	local list = Instance.new("ScrollingFrame")
	list.Name                   = "List"
	list.Position               = UDim2.new(0, 4, 0, 28)
	list.Size                   = UDim2.new(1, -8, 1, -32)
	list.BackgroundTransparency = 1
	list.BorderSizePixel        = 0
	list.ScrollBarThickness     = 6
	list.CanvasSize             = UDim2.new(0, 0, 0, 0)
	list.AutomaticCanvasSize    = Enum.AutomaticSize.Y
	list.ZIndex                 = 82
	list.Parent                 = popup

	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding   = UDim.new(0, ROW_PAD)
	layout.Parent    = list

	local self = setmetatable({
		_backdrop = backdrop,
		_list     = list,
		_rows     = {},  -- pooled TextButton instances, index-recycled per Open()
	}, SectorAssetPicker)

	backdrop.Activated:Connect(function() self:Close() end)
	closeBtn.Activated:Connect(function() self:Close() end)

	return self
end

-- entries: { {key: string, label: string, asset: string?}, ... }. onPick is
-- called with the FULL entry table (not a bare string) when a row is
-- clicked — the caller decides which field it actually wants.
function SectorAssetPicker:Open(entries, onPick)
	for _, row in ipairs(self._rows) do
		row:Destroy()
	end
	table.clear(self._rows)

	for i, entry in ipairs(entries) do
		local row = Instance.new("TextButton")
		row.Name                   = "Row_" .. entry.key
		row.LayoutOrder             = i
		row.Size                   = UDim2.new(1, 0, 0, ROW_HEIGHT)
		row.BackgroundColor3       = Color3.fromRGB(40, 40, 46)
		row.BorderSizePixel        = 0
		row.Text                   = entry.label
		row.TextColor3             = Color3.fromRGB(230, 230, 230)
		row.Font                   = Enum.Font.Code
		row.TextSize               = 13
		row.ZIndex                 = 82
		row.Parent                 = self._list
		row.Activated:Connect(function()
			self:Close()
			onPick(entry)
		end)
		self._rows[#self._rows + 1] = row
	end

	self._backdrop.Visible = true
end

function SectorAssetPicker:Close()
	self._backdrop.Visible = false
end

function SectorAssetPicker:Destroy()
	self._backdrop:Destroy()
end

return SectorAssetPicker
