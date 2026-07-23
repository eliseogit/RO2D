-- SectorEditPanel: lightweight property panel for the top-down editor's
-- current selection (SectorEditOverlay:GetSelection() — vertex/edge/sector;
-- objects/emitters/interactables/exits/decals have no click-to-select picking
-- built yet in this revision, so they have no panel fields either — an
-- honest scope boundary, not an oversight).
--
-- Parented to the CANVAS (not screenGui): the panel only edits entities the
-- 2-D overlay can select, so it's correct for it to share the canvas's
-- top-down-only visibility, same reasoning as SectorEditOverlay itself.
--
-- Field rows commit on FocusLost (Enter or click-away), never per-keystroke —
-- typing "1" while backspacing to "12" would otherwise fire a full
-- recompile+rebuild on every character. A row reverts to the last committed
-- value on an unparseable number so a typo can't silently commit garbage or
-- desync the displayed value from the document.
local SectorEditPanel = {}
SectorEditPanel.__index = SectorEditPanel

-- Per-selection-kind field schema: `key` is read via the matching `get`/`set`
-- below, `numeric` picks tonumber() parsing vs. plain string (texture ids).
local SCHEMAS = {
	vertex = {
		{ key = "x", label = "X", numeric = true },
		{ key = "y", label = "Y", numeric = true },
	},
	edge = {
		{ key = "wallTex", label = "Wall Texture", numeric = false },
		{ key = "offsetU", label = "Offset U", numeric = true },
		{ key = "offsetV", label = "Offset V", numeric = true },
	},
	sector = {
		{ key = "floorTex", label = "Floor Texture", numeric = false },
		{ key = "ceilTex", label = "Ceiling Texture", numeric = false },
		{ key = "floorZ", label = "Floor Height", numeric = true },
		{ key = "ceilZ", label = "Ceiling Height", numeric = true },
		{ key = "light", label = "Light", numeric = true },
	},
}
local MAX_ROWS = 5  -- the widest schema (sector) has 5 fields

local function titleFor(sel)
	if sel.kind == "vertex" then
		return string.format("Vertex %d", sel.id)
	elseif sel.kind == "edge" then
		return string.format("Edge %d · Sector %d%s", sel.pos, sel.sectorId,
			if sel.holeIndex then " (hole " .. sel.holeIndex .. ")" else "")
	else
		return string.format("Sector %d", sel.id)
	end
end

-- Reads the current value for one schema field out of the document, given
-- the current selection. Edge overrides live on the sector's own record
-- (doc:GetSector exposes it read-only) since SectorDocument has no separate
-- per-edge getter — offsetU/offsetV default to 0 to match Compile()'s own
-- "or 0" fallback; wallTex shows blank when no override is authored (there's
-- a difference between "no override" and "override cleared to a texture
-- named empty string" that this panel doesn't need to preserve).
local function getField(doc, sel, key)
	if sel.kind == "vertex" then
		local x, y = doc:GetVertex(sel.id)
		return if key == "x" then x else y
	elseif sel.kind == "edge" then
		local sec = doc:GetSector(sel.sectorId)
		local overrides = if sel.holeIndex then sec.holeEdgeOverrides and sec.holeEdgeOverrides[sel.holeIndex]
			else sec.edgeOverrides
		local ov = overrides and overrides[sel.pos]
		if not ov then
			return if key == "wallTex" then nil else 0
		end
		if key == "wallTex" then return ov.wallTex
		elseif key == "offsetU" then return ov.offsetU or 0
		else return ov.offsetV or 0 end
	else
		local sec = doc:GetSector(sel.id)
		return sec[key]
	end
end

local function setField(doc, sel, key, value)
	if sel.kind == "vertex" then
		local x, y = doc:GetVertex(sel.id)
		if key == "x" then x = value else y = value end
		doc:MoveVertex(sel.id, x, y)
	elseif sel.kind == "edge" then
		if key == "wallTex" then
			doc:SetEdgeTexture(sel.sectorId, sel.pos, "wall", value, sel.holeIndex)
		else
			local u = if key == "offsetU" then value else getField(doc, sel, "offsetU")
			local v = if key == "offsetV" then value else getField(doc, sel, "offsetV")
			doc:SetEdgeOffset(sel.sectorId, sel.pos, u, v, sel.holeIndex)
		end
	else
		if key == "floorTex" then doc:SetSectorTexture(sel.id, "floor", value)
		elseif key == "ceilTex" then doc:SetSectorTexture(sel.id, "ceil", value)
		elseif key == "light" then doc:SetSectorLight(sel.id, value)
		else
			local floorZ = if key == "floorZ" then value else getField(doc, sel, "floorZ")
			local ceilZ  = if key == "ceilZ" then value else getField(doc, sel, "ceilZ")
			doc:SetSectorHeights(sel.id, floorZ, ceilZ)
		end
	end
end

function SectorEditPanel.new(canvas, onCommit)
	local frame = Instance.new("Frame")
	frame.Name                   = "SectorEditPanel"
	frame.Size                   = UDim2.fromScale(0.2, 0.34)
	frame.Position               = UDim2.fromScale(0.78, 0.03)
	frame.BackgroundColor3       = Color3.fromRGB(20, 20, 25)
	frame.BackgroundTransparency = 0.15
	frame.BorderSizePixel        = 0
	frame.ZIndex                 = 68
	frame.Visible                = false
	frame.Parent                 = canvas

	local title = Instance.new("TextLabel")
	title.Name                   = "Title"
	title.Size                   = UDim2.fromScale(1, 0.12)
	title.BackgroundTransparency = 1
	title.TextColor3             = Color3.fromRGB(255, 210, 90)
	title.Font                   = Enum.Font.Code
	title.TextSize               = 13
	title.TextXAlignment         = Enum.TextXAlignment.Left
	title.ZIndex                 = 69
	title.Parent                 = frame

	local rows = {}
	for i = 1, MAX_ROWS do
		local rowH = 1 / (MAX_ROWS + 1)
		local label = Instance.new("TextLabel")
		label.Size                   = UDim2.fromScale(0.4, rowH)
		label.Position               = UDim2.fromScale(0, rowH * i)
		label.BackgroundTransparency = 1
		label.TextColor3             = Color3.fromRGB(220, 220, 220)
		label.Font                   = Enum.Font.Code
		label.TextSize               = 12
		label.TextXAlignment         = Enum.TextXAlignment.Left
		label.ZIndex                 = 69
		label.Parent                 = frame

		local box = Instance.new("TextBox")
		box.Size                   = UDim2.fromScale(0.58, rowH * 0.8)
		box.Position               = UDim2.fromScale(0.4, rowH * i)
		box.BackgroundColor3       = Color3.fromRGB(35, 35, 40)
		box.BorderSizePixel        = 0
		box.TextColor3             = Color3.fromRGB(240, 240, 240)
		box.Font                   = Enum.Font.Code
		box.TextSize               = 12
		box.ClearTextOnFocus       = false
		box.ZIndex                 = 69
		box.Parent                 = frame

		rows[i] = { label = label, box = box, key = nil, lastValue = nil, focused = false }
	end

	local self = setmetatable({
		_frame = frame, _title = title, _rows = rows,
		_doc = nil, _onCommit = onCommit,
	}, SectorEditPanel)

	for i, row in ipairs(rows) do
		row.box.Focused:Connect(function() row.focused = true end)
		row.box.FocusLost:Connect(function()
			row.focused = false
			self:_commitRow(i)
		end)
	end

	return self
end

function SectorEditPanel:_commitRow(i)
	local row = self._rows[i]
	if not row.key or not self._doc or not self._selection then return end
	local text = row.box.Text
	local value
	if row.numeric then
		value = tonumber(text)
		if not value then
			-- Unparseable: revert the displayed text rather than commit
			-- garbage or desync from the document.
			row.box.Text = tostring(row.lastValue or "")
			return
		end
	else
		value = if text == "" then nil else text
	end
	setField(self._doc, self._selection, row.key, value)
	row.lastValue = value
	if self._onCommit then
		self._onCommit()
	end
end

function SectorEditPanel:SetDocument(doc)
	self._doc = doc
end

-- Per-frame refresh: shows/repopulates rows for the current selection kind.
-- Never overwrites a row the user currently has focused (mid-edit), so
-- typing isn't clobbered by the same recompute that reflects OTHER rows'
-- committed changes.
function SectorEditPanel:Update(selection)
	self._selection = selection
	if not selection or not self._doc then
		self._frame.Visible = false
		return
	end
	self._frame.Visible = true
	self._title.Text = titleFor(selection)

	local schema = SCHEMAS[selection.kind]
	for i, row in ipairs(self._rows) do
		local field = schema[i]
		if not field then
			row.label.Visible = false
			row.box.Visible = false
			row.key = nil
		else
			row.label.Visible = true
			row.box.Visible = true
			row.key = field.key
			row.numeric = field.numeric
			row.label.Text = field.label
			if not row.focused then
				local value = getField(self._doc, selection, field.key)
				row.lastValue = value
				row.box.Text = tostring(value or "")
			end
		end
	end
end

function SectorEditPanel:Destroy()
	self._frame:Destroy()
end

return SectorEditPanel
