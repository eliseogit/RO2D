-- SectorEditPanel: lightweight property panel for the current editor
-- selection — vertex/edge/sector from the 2-D overlay, or (once wired) a
-- first-person 3-D pick.
--
-- Parented to SCREENGUI, not canvas: GameManager's enterFpView() sets
-- canvas.Visible = false to reveal the real 3-D viewport underneath (canvas
-- is an opaque backdrop Frame), so anything meant to render in FP editing —
-- like this panel — must live outside canvas entirely, same reasoning
-- DialogueBox/MobileControls already follow. An earlier revision of this
-- file parented to canvas deliberately, on the assumption only the 2-D
-- overlay would ever produce a selection; that assumption no longer holds
-- once FP picking exists, so this is a corrected default, not a regression.
--
-- Field rows commit on FocusLost (Enter or click-away), never per-keystroke —
-- typing "1" while backspacing to "12" would otherwise fire a full
-- recompile+rebuild on every character. A row reverts to the last committed
-- value on an unparseable number so a typo can't silently commit garbage or
-- desync the displayed value from the document.
local Textures          = require(script.Parent.Parent.Config.Textures)
local Sprites           = require(script.Parent.Parent.Config.Sprites)
local Sounds            = require(script.Parent.Parent.Config.Sounds)
local SectorAssetPicker = require(script.Parent.SectorAssetPicker)

local SectorEditPanel = {}
SectorEditPanel.__index = SectorEditPanel

-- Per-selection-kind field schema: `key` is read via the matching `get`/`set`
-- below, `numeric` picks tonumber() parsing vs. plain string (texture ids).
-- `picker` (optional): "texture" | "sprite" | "decal" — rows with this set
-- gain a small browse button (SectorAssetPicker) listing config entries.
-- IMPORTANT asymmetry a picked entry resolves through differently depending
-- on which:
--   "texture" -> Config/Textures.luau entries only, writes `entry.asset`
--     (the raw id) into the field.
--   "sprite" -> Config/Sprites.luau entries only, writes `entry.key`
--     (object.type stores the Sprites TABLE KEY, not an asset id — see
--     SpriteManager's `self._sprites[obj.type]` lookup).
--   "decal" -> BOTH Textures.luau entries AND Sprites.luau entries that
--     carry a real top-level `.asset` (single-static-sprite entries like
--     "barrel"/"test_object" — directional/animated/sheet sprites have no
--     single asset id and are excluded), writes `entry.asset` — a decal's
--     `tex` field is just a raw asset id like any texture field, so a
--     sprite picked for a decal resolves the SAME way a texture does, not
--     the object.type way.
--   "sound" -> Config/Sounds.luau entries only, writes `entry.key` (a sound
--     entity's `sound` field stores the Sounds TABLE KEY, resolved by
--     AudioManager at LoadRoom — the same key-indirection as "sprite", NOT
--     the raw-asset way).
-- All handled in `_openPicker` below, not here.
local SCHEMAS = {
	vertex = {
		{ key = "x", label = "X", numeric = true },
		{ key = "y", label = "Y", numeric = true },
	},
	edge = {
		{ key = "wallTex", label = "Wall Texture", numeric = false, picker = "texture" },
		{ key = "offsetU", label = "Offset U", numeric = true },
		{ key = "offsetV", label = "Offset V", numeric = true },
	},
	sector = {
		{ key = "floorTex", label = "Floor Texture", numeric = false, picker = "texture" },
		{ key = "ceilTex", label = "Ceiling Texture", numeric = false, picker = "texture" },
		{ key = "floorZ", label = "Floor Height", numeric = true },
		{ key = "ceilZ", label = "Ceiling Height", numeric = true },
		{ key = "light", label = "Light", numeric = true },
	},
	-- `type` (the Sprites.luau key) is now editable via the sprite picker —
	-- previously creation-time-only; `dialogue`/`onInteract` stay excluded
	-- (dialogue is an array of page strings, onInteract a live function —
	-- neither fits a scalar TextBox, and onInteract doesn't even survive
	-- Serialize() today) — both remain creation-time-only, set via AddObject.
	object = {
		{ key = "type", label = "Sprite", numeric = false, picker = "sprite" },
		{ key = "x", label = "X", numeric = true },
		{ key = "y", label = "Y", numeric = true },
		{ key = "facing", label = "Facing", numeric = false },
	},
	emitter = {
		{ key = "x", label = "X", numeric = true },
		{ key = "y", label = "Y", numeric = true },
		{ key = "radius", label = "Radius", numeric = true },
		{ key = "intensity", label = "Intensity", numeric = true },
	},
	-- interactable's `dialogue` is excluded for the same reason as object's.
	interactable = {
		{ key = "x", label = "X", numeric = true },
		{ key = "y", label = "Y", numeric = true },
	},
	exit = {
		{ key = "targetMap", label = "Target Map", numeric = false },
		{ key = "spawnX", label = "Spawn X", numeric = true },
		{ key = "spawnY", label = "Spawn Y", numeric = true },
		{ key = "x", label = "X", numeric = true },
		{ key = "y", label = "Y", numeric = true },
	},
	-- Decals have two field sets depending on surface (floor/ceiling use raw
	-- x,y; wall is edge-relative via u,v) — Update() picks between them by
	-- reading the selected decal's own `surface` field; sectorId/edgePos/
	-- holeIndex are fixed addressing, shown in the title, not edited.
	decal_floor = {
		{ key = "x", label = "X", numeric = true },
		{ key = "y", label = "Y", numeric = true },
		{ key = "tex", label = "Texture", numeric = false, picker = "decal" },
		{ key = "width", label = "Width", numeric = true },
		{ key = "height", label = "Height", numeric = true },
		{ key = "rotation", label = "Rotation", numeric = true },
	},
	decal_wall = {
		{ key = "tex", label = "Texture", numeric = false, picker = "decal" },
		{ key = "width", label = "Width", numeric = true },
		{ key = "height", label = "Height", numeric = true },
		{ key = "u", label = "U", numeric = true },
		{ key = "v", label = "V", numeric = true },
		{ key = "rotation", label = "Rotation", numeric = true },
	},
	sound = {
		{ key = "sound", label = "Sound", numeric = false, picker = "sound" },
		{ key = "x", label = "X", numeric = true },
		{ key = "y", label = "Y", numeric = true },
		{ key = "volume", label = "Volume", numeric = true },
		{ key = "radius", label = "Radius", numeric = true },
	},
	-- freezePlayer is excluded for the same reason object's dialogue/
	-- onInteract are: a boolean has no widget in this text-row panel yet —
	-- creation-time-only via SectorEditDefaults.CamCue (defaults true), fixed
	-- up via Export + hand-edit if a specific cue needs it false. zoom is
	-- nilable (nil = don't touch 2-D zoom) but, like offsetU/offsetV, this
	-- panel can only ever WRITE a number to it, never clear it back to nil —
	-- an existing panel-wide limitation, not new here.
	camcue = {
		{ key = "x", label = "X", numeric = true },
		{ key = "y", label = "Y", numeric = true },
		{ key = "radius", label = "Radius", numeric = true },
		{ key = "targetX", label = "Target X", numeric = true },
		{ key = "targetY", label = "Target Y", numeric = true },
		{ key = "duration", label = "Duration", numeric = true },
		{ key = "zoom", label = "Zoom", numeric = true },
		{ key = "holdSeconds", label = "Hold Seconds", numeric = true },
		{ key = "returnDuration", label = "Return Duration", numeric = true },
	},
}
-- Widest schema (camcue) has 9 fields. Growing this only affects OTHER
-- schemas' row density (Update() still hides every row past their own field
-- count) — the frame height below is bumped proportionally to keep absolute
-- row height roughly what it was at MAX_ROWS=6, so nothing else visually
-- cramps.
local MAX_ROWS = 9

local function titleFor(doc, sel)
	if sel.kind == "vertex" then
		return string.format("Vertex %d", sel.id)
	elseif sel.kind == "edge" then
		return string.format("Edge %d · Sector %d%s", sel.pos, sel.sectorId,
			if sel.holeIndex then " (hole " .. sel.holeIndex .. ")" else "")
	elseif sel.kind == "sector" then
		return string.format("Sector %d", sel.id)
	elseif sel.kind == "object" then
		return string.format("Object %d · %s", sel.id, doc:GetObject(sel.id).type)
	elseif sel.kind == "emitter" then
		return string.format("Emitter %d", sel.id)
	elseif sel.kind == "interactable" then
		return string.format("Interactable %d", sel.id)
	elseif sel.kind == "exit" then
		return string.format("Exit %d", sel.id)
	elseif sel.kind == "sound" then
		return string.format("Sound %d · %s", sel.id, tostring(doc:GetSound(sel.id).sound))
	elseif sel.kind == "camcue" then
		return string.format("Camera Cue %d", sel.id)
	else -- decal
		local surfaceLabel = if doc:GetDecal(sel.id).surface == "wall" then "Wall" else "Floor"
		return string.format("Decal %s %d", surfaceLabel, sel.id)
	end
end

-- Which SCHEMAS key describes `sel` — a plain lookup for every kind except
-- decal, which branches on the selected record's own `surface`.
local function schemaKeyFor(doc, sel)
	if sel.kind == "decal" then
		return if doc:GetDecal(sel.id).surface == "wall" then "decal_wall" else "decal_floor"
	end
	return sel.kind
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
	elseif sel.kind == "sector" then
		local sec = doc:GetSector(sel.id)
		return sec[key]
	elseif sel.kind == "object" then
		return doc:GetObject(sel.id)[key]
	elseif sel.kind == "emitter" then
		return doc:GetEmitter(sel.id)[key]
	elseif sel.kind == "interactable" then
		return doc:GetInteractable(sel.id)[key]
	elseif sel.kind == "exit" then
		return doc:GetExit(sel.id)[key]
	elseif sel.kind == "sound" then
		return doc:GetSound(sel.id)[key]
	elseif sel.kind == "camcue" then
		return doc:GetCamCue(sel.id)[key]
	else -- decal
		return doc:GetDecal(sel.id)[key]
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
	elseif sel.kind == "sector" then
		if key == "floorTex" then doc:SetSectorTexture(sel.id, "floor", value)
		elseif key == "ceilTex" then doc:SetSectorTexture(sel.id, "ceil", value)
		elseif key == "light" then doc:SetSectorLight(sel.id, value)
		else
			local floorZ = if key == "floorZ" then value else getField(doc, sel, "floorZ")
			local ceilZ  = if key == "ceilZ" then value else getField(doc, sel, "ceilZ")
			doc:SetSectorHeights(sel.id, floorZ, ceilZ)
		end
	elseif sel.kind == "object" then
		doc:SetObject(sel.id, { [key] = value })
	elseif sel.kind == "emitter" then
		doc:SetEmitter(sel.id, { [key] = value })
	elseif sel.kind == "interactable" then
		doc:SetInteractable(sel.id, { [key] = value })
	elseif sel.kind == "exit" then
		doc:SetExit(sel.id, { [key] = value })
	elseif sel.kind == "sound" then
		doc:SetSound(sel.id, { [key] = value })
	elseif sel.kind == "camcue" then
		doc:SetCamCue(sel.id, { [key] = value })
	else -- decal
		doc:SetDecal(sel.id, { [key] = value })
	end
end

function SectorEditPanel.new(screenGui, onCommit)
	local frame = Instance.new("Frame")
	frame.Name                   = "SectorEditPanel"
	frame.AnchorPoint            = Vector2.new(1, 0)
	frame.Size                   = UDim2.fromOffset(260, 270)  -- 190 * (MAX_ROWS+1)/7, keeps row height roughly constant
	frame.Position               = UDim2.new(1, -20, 0, 20)
	frame.BackgroundColor3       = Color3.fromRGB(20, 20, 25)
	frame.BackgroundTransparency = 0.15
	frame.BorderSizePixel        = 0
	frame.ZIndex                 = 68
	frame.Visible                = false
	frame.Parent                 = screenGui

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
		box.Size                   = UDim2.fromScale(0.46, rowH * 0.8)
		box.Position               = UDim2.fromScale(0.4, rowH * i)
		box.BackgroundColor3       = Color3.fromRGB(35, 35, 40)
		box.BorderSizePixel        = 0
		box.TextColor3             = Color3.fromRGB(240, 240, 240)
		box.Font                   = Enum.Font.Code
		box.TextSize               = 12
		box.ClearTextOnFocus       = false
		box.ZIndex                 = 69
		box.Parent                 = frame

		-- Browse button — only shown for rows whose schema field carries a
		-- `picker` tag (set in Update() below); opens SectorAssetPicker
		-- listing Config/Textures.luau or Config/Sprites.luau entries.
		local pickerBtn = Instance.new("TextButton")
		pickerBtn.Size                   = UDim2.fromScale(0.12, rowH * 0.8)
		pickerBtn.Position               = UDim2.fromScale(0.86, rowH * i)
		pickerBtn.BackgroundColor3       = Color3.fromRGB(50, 50, 56)
		pickerBtn.BorderSizePixel        = 0
		pickerBtn.Text                   = "..."
		pickerBtn.TextColor3             = Color3.fromRGB(230, 230, 230)
		pickerBtn.Font                   = Enum.Font.Code
		pickerBtn.TextSize               = 12
		pickerBtn.ZIndex                 = 69
		pickerBtn.Visible                = false
		pickerBtn.Parent                 = frame

		rows[i] = { label = label, box = box, pickerBtn = pickerBtn, key = nil,
			pickerKind = nil, lastValue = nil, focused = false }
	end

	local self = setmetatable({
		_frame = frame, _title = title, _rows = rows,
		_doc = nil, _onCommit = onCommit,
		_picker = SectorAssetPicker.new(screenGui),
	}, SectorEditPanel)

	for i, row in ipairs(rows) do
		row.box.Focused:Connect(function() row.focused = true end)
		row.box.FocusLost:Connect(function()
			row.focused = false
			self:_commitRow(i)
		end)
		row.pickerBtn.Activated:Connect(function()
			self:_openPicker(i)
		end)
	end

	return self
end

-- Shared commit tail for both the typed-FocusLost path (_commitRow) and the
-- picker-pick path (_openPicker) — one commit mechanism, not two.
function SectorEditPanel:_applyFieldValue(i, value)
	local row = self._rows[i]
	setField(self._doc, self._selection, row.key, value)
	row.lastValue = value
	row.box.Text = tostring(value or "")
	if self._onCommit then
		self._onCommit()
	end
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
	self:_applyFieldValue(i, value)
end

-- Opens the asset picker for row i, listing config entries per the row's
-- `pickerKind` (see SCHEMAS' own header note for exactly which config(s)
-- each kind draws from and which field the pick resolves to). This is for a
-- placed DECAL ENTITY's own `tex` field (both Textures and Sprites are fair
-- game — an entity isn't limited to whatever's paintable-as-a-tile), not the
-- same list as SectorTilePalette's Decals tab, which narrows to
-- imageW/imageH-declared Sprites entries only. Entry filtering
-- (placeholder-skip, asset-presence) lives in
-- SectorAssetPicker.HasPlaceholder/AddEntries, shared by both callers, but
-- the two no longer draw from identical rule sets.
function SectorEditPanel:_openPicker(i)
	local row = self._rows[i]
	if not row.pickerKind then
		return
	end
	local entries = {}
	if row.pickerKind == "texture" then
		SectorAssetPicker.AddEntries(entries, Textures, false)
	elseif row.pickerKind == "sprite" then
		SectorAssetPicker.AddEntries(entries, Sprites, false)
	elseif row.pickerKind == "sound" then
		SectorAssetPicker.AddEntries(entries, Sounds, false)
	else -- "decal": both configs, but only Sprites entries with a real single asset id
		SectorAssetPicker.AddEntries(entries, Textures, false)
		SectorAssetPicker.AddEntries(entries, Sprites, true)
	end
	table.sort(entries, function(a, b) return a.label < b.label end)
	self._picker:Open(entries, function(entry)
		-- Key-indirection kinds write the config KEY; the rest write the raw
		-- asset id (see the SCHEMAS header's asymmetry note).
		local byKey = row.pickerKind == "sprite" or row.pickerKind == "sound"
		self:_applyFieldValue(i, if byKey then entry.key else entry.asset)
	end)
end

function SectorEditPanel:SetDocument(doc)
	self._doc = doc
end

-- Hides one row's label/box/pickerBtn and clears its schema binding —
-- shared by the "no field at this index" case below and the N>1/loop
-- read-only states.
function SectorEditPanel:_hideRow(row)
	row.label.Visible = false
	row.box.Visible = false
	row.pickerBtn.Visible = false
	row.key = nil
	row.pickerKind = nil
end

-- Per-frame refresh: shows/repopulates rows for the current selection.
-- selectionArray: 0+ tagged entries (see SectorEditOverlay's own _selection
-- field comment). 0 items -> hidden. Exactly 1 -> unwrapped and rendered
-- exactly as before, UNLESS it's a "loop" tag (only reachable via
-- Shift+click, representing a whole selected pillar/room's vertex group) —
-- that has no field schema, so it shows a read-only title instead. >1 items
-- -> "N items selected", no editable fields (multi-select is for
-- grouping-to-move only, not bulk field editing — wasn't asked for). Never
-- overwrites a row the user currently has focused (mid-edit), so typing
-- isn't clobbered by the same recompute that reflects OTHER rows' committed
-- changes.
function SectorEditPanel:Update(selectionArray)
	selectionArray = selectionArray or {}
	local n = #selectionArray

	if n == 0 or not self._doc then
		self._selection = nil
		self._frame.Visible = false
		return
	end

	self._frame.Visible = true

	if n > 1 then
		self._selection = nil
		self._title.Text = string.format("%d items selected", n)
		for _, row in ipairs(self._rows) do
			self:_hideRow(row)
		end
		return
	end

	local selection = selectionArray[1]
	self._selection = selection

	if selection.kind == "loop" then
		self._title.Text = string.format("Room/Pillar \xc2\xb7 Sector %d%s", selection.sectorId,
			if selection.holeIndex then " (hole " .. selection.holeIndex .. ")" else " (outer)")
		for _, row in ipairs(self._rows) do
			self:_hideRow(row)
		end
		return
	end

	self._title.Text = titleFor(self._doc, selection)

	local schema = SCHEMAS[schemaKeyFor(self._doc, selection)]
	for i, row in ipairs(self._rows) do
		local field = schema[i]
		if not field then
			self:_hideRow(row)
		else
			row.label.Visible = true
			row.box.Visible = true
			row.pickerBtn.Visible = field.picker ~= nil
			row.key = field.key
			row.numeric = field.numeric
			row.pickerKind = field.picker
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
	self._picker:Destroy()
end

return SectorEditPanel
