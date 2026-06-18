-- TDFrame Map Editor — Roblox Studio plugin.
-- Single-file editor for authoring TDFrame room data modules.
-- Output schema matches Room01.luau: tiles as a flat 2-D literal array
-- (no buildTiles() function), tileMeta, objects, interactables, exits,
-- ceiling, spawnX/Y, and the room metadata fields.

local RunService       = game:GetService("RunService")
local Selection        = game:GetService("Selection")
local HttpService      = game:GetService("HttpService")
local UserInputService = game:GetService("UserInputService")

-- ============================================================
-- Toolbar / dock widget
-- ============================================================
local toolbar   = plugin:CreateToolbar("TDFrame Map Editor")
local toggleBtn = toolbar:CreateButton(
	"MapEditor", "Open TDFrame Map Editor", "rbxassetid://0"
)

local widgetInfo = DockWidgetPluginGuiInfo.new(
	Enum.InitialDockState.Float,
	false, false,
	900, 600,
	400, 300
)
local widget = plugin:CreateDockWidgetPluginGuiAsync("TDFrameMapEditor", widgetInfo)
widget.Title = "TDFrame Map Editor"

toggleBtn.Click:Connect(function()
	widget.Enabled = not widget.Enabled
end)

-- ============================================================
-- UI constants
-- ============================================================
local TILE_PX   = 20
local FONT      = Enum.Font.Code
local BG_DARK   = Color3.fromRGB(30, 30, 35)
local BG_MID    = Color3.fromRGB(45, 45, 52)
local BG_LIGHT  = Color3.fromRGB(60, 60, 68)
local TEXT_COL  = Color3.fromRGB(220, 220, 220)
local ACCENT    = Color3.fromRGB(80, 140, 200)
local MAGENTA   = Color3.fromRGB(255, 0, 255)

-- ============================================================
-- Forward declarations (functions reference each other in both
-- directions; declaring the locals up-front lets click handlers
-- capture the eventual assignment).
-- ============================================================
local buildSetupScreen
local buildEditorLayout
local buildPalette
local buildSpritePalette
local buildCanvas
local refreshCanvas
local handleTileClick
local handleTileRightClick
local showTileMetaEditor
local showInteractableEditor
local showExitEditor
local showObjectEditor
local showCeilingEditor
local showNewRoomDialog
local showLoadRoomDialog
local clearProps
local saveRoomState
local exportRoom
local serializeRoom
local getTileColor
local getTileImage
local getOverlayText

-- Top-level refs assigned during init
local setupFrame
local editorFrame
local canvasScrollRef
local paletteFrameRef
local spritePaletteFrameRef
local propsFrameRef
local nameBoxRef

-- Config modules resolved from saved instance paths
local tileTypes  = nil
local _sprites   = nil  -- reserved: future sprite-palette UI will read from this


-- ============================================================
-- Room state
-- ============================================================
local roomState = {
	name          = "NewRoom",
	cols          = 20,
	rows          = 15,
	tileSize      = 16,
	displayScale  = 1,
	defaultZoom   = 1,
	textureSet    = "default",
	spawnX        = 160,
	spawnY        = 128,
	tiles         = {},
	tileMeta      = {},
	ceiling       = { textures = { face = "" }, textureSize = Vector2.new(64, 64) },
	objects       = {},
	interactables = {},
	exits         = {},
}

local currentMode    = "Tiles"
local selectedTile   = 2
local selectedSprite = nil
local isDragging     = false
local eraseMode      = false
local tileFrames     = {}   -- [row][col] = TextButton
local tileImages     = {}   -- [row][col] = ImageLabel (tiled texture)
local tileOverlays   = {}   -- [row][col] = TextLabel (overlay glyph)
local tileObjIcons   = {}   -- [row][col] = ImageLabel (object sprite icon)

-- ============================================================
-- UI helpers
-- ============================================================
local function makeLabel(parent, text, size, pos, textSize, color)
	local l = Instance.new("TextLabel")
	l.Size = size; l.Position = pos
	l.BackgroundTransparency = 1
	l.TextColor3 = color or TEXT_COL
	l.Font = FONT; l.TextSize = textSize or 12
	l.Text = text; l.TextXAlignment = Enum.TextXAlignment.Left
	l.Parent = parent
	return l
end

local function makeButton(parent, text, size, pos, textSize)
	local b = Instance.new("TextButton")
	b.Size = size; b.Position = pos
	b.BackgroundColor3 = BG_LIGHT
	b.BorderSizePixel = 0
	b.TextColor3 = TEXT_COL
	b.Font = FONT; b.TextSize = textSize or 12
	b.Text = text; b.AutoButtonColor = true
	b.Parent = parent
	return b
end

local function makeTextBox(parent, placeholder, size, pos)
	local tb = Instance.new("TextBox")
	tb.Size = size; tb.Position = pos
	tb.BackgroundColor3 = BG_DARK
	tb.BorderSizePixel = 1
	tb.TextColor3 = TEXT_COL
	tb.PlaceholderColor3 = Color3.fromRGB(100, 100, 100)
	tb.Font = FONT; tb.TextSize = 11
	tb.PlaceholderText = placeholder
	tb.Text = ""; tb.ClearTextOnFocus = false
	tb.Parent = parent
	return tb
end

-- ============================================================
-- Settings persistence
-- ============================================================
local function saveSetting(key, value)
	plugin:SetSetting(key, value)
end

local function loadSetting(key)
	return plugin:GetSetting(key)
end

local function resolveInstance(pathStr)
	if not pathStr or pathStr == "" then return nil end
	local parts = string.split(pathStr, ".")
	local current = game
	for i = 2, #parts do
		current = current:FindFirstChild(parts[i])
		if not current then return nil end
	end
	return current
end

local function getInstancePath(inst)
	if not inst then return "" end
	local parts = {}
	local current = inst
	while current and current ~= game do
		table.insert(parts, 1, current.Name)
		current = current.Parent
	end
	table.insert(parts, 1, "game")
	return table.concat(parts, ".")
end

-- ============================================================
-- Canvas color / overlay
-- ============================================================
getTileColor = function(r, c)
	local tileType = roomState.tiles[r] and roomState.tiles[r][c]
	if not tileType then return Color3.fromRGB(20, 20, 20) end

	if roomState.tileMeta[r] and roomState.tileMeta[r][c] then
		return roomState.tileMeta[r][c].color or MAGENTA
	end

	local tileDef = tileTypes and tileTypes[tileType]
	if not tileDef then return MAGENTA end

	local setDef = tileDef.textureSets and tileDef.textureSets[roomState.textureSet]
	return (setDef and setDef.color) or MAGENTA
end

getTileImage = function(r, c)
	local tileType = roomState.tiles[r] and roomState.tiles[r][c]
	if not tileType then return "" end

	local tileDef = tileTypes and tileTypes[tileType]
	if not tileDef then return "" end

	local setDef = tileDef.textureSets and tileDef.textureSets[roomState.textureSet]
	return (setDef and setDef.textures and setDef.textures.face) or ""
end

getOverlayText = function(r, c)
	if roomState.spawnX and roomState.spawnY then
		local spawnR = math.floor(roomState.spawnY / roomState.tileSize) + 1
		local spawnC = math.floor(roomState.spawnX / roomState.tileSize) + 1
		if r == spawnR and c == spawnC then
			return "S", Color3.fromRGB(0, 255, 0)
		end
	end

	for _, ia in ipairs(roomState.interactables) do
		local ir = math.floor(ia.y / roomState.tileSize) + 1
		local ic = math.floor(ia.x / roomState.tileSize) + 1
		if r == ir and c == ic then
			return "!", Color3.fromRGB(255, 220, 0)
		end
	end

	for _, ex in ipairs(roomState.exits) do
		local er = math.floor(ex.y / roomState.tileSize) + 1
		local ec = math.floor(ex.x / roomState.tileSize) + 1
		if r == er and c == ec then
			return "→", Color3.fromRGB(255, 80, 80)
		end
	end

	return "", Color3.fromRGB(255, 255, 255)
end

refreshCanvas = function()
	for r = 1, roomState.rows do
		for c = 1, roomState.cols do
			local frame = tileFrames[r] and tileFrames[r][c]
			if not frame then continue end
			frame.BackgroundColor3 = getTileColor(r, c)
			local img = tileImages[r] and tileImages[r][c]
			if img then img.Image = getTileImage(r, c) end
			local txt, col = getOverlayText(r, c)
			local overlay = tileOverlays[r] and tileOverlays[r][c]
			if overlay then
				overlay.Text       = txt
				overlay.TextColor3 = col
			end
			local objIcon = tileObjIcons[r] and tileObjIcons[r][c]
			if objIcon then
				local found = nil
				for _, obj in ipairs(roomState.objects) do
					local or_ = math.floor(obj.y / roomState.tileSize) + 1
					local oc  = math.floor(obj.x / roomState.tileSize) + 1
					if r == or_ and c == oc then
						found = obj
						break
					end
				end
				if found then
					objIcon.Image = (_sprites[found.type] and _sprites[found.type].asset) or ""
					objIcon.Visible = true
				else
					objIcon.Visible = false
				end
			end
		end
	end
end

-- ============================================================
-- Properties / dialog editors
-- ============================================================
clearProps = function()
	if not propsFrameRef then return end
	for _, child in ipairs(propsFrameRef:GetChildren()) do
		child:Destroy()
	end
end

showTileMetaEditor = function(r, c)
	clearProps()
	local existing = roomState.tileMeta[r] and roomState.tileMeta[r][c]
	makeLabel(propsFrameRef, string.format("Tile [%d,%d] Override", r, c),
		UDim2.new(1, -4, 0, 14), UDim2.fromOffset(2, 2), 10,
		Color3.fromRGB(180, 180, 180))

	local rBox = makeTextBox(propsFrameRef, "R (0-255)",
		UDim2.new(0.3, -2, 0, 20), UDim2.fromOffset(2, 18))
	local gBox = makeTextBox(propsFrameRef, "G",
		UDim2.new(0.3, -2, 0, 20), UDim2.new(0.33, 2, 0, 18))
	local bBox = makeTextBox(propsFrameRef, "B",
		UDim2.new(0.3, -2, 0, 20), UDim2.new(0.66, 2, 0, 18))

	if existing and existing.color then
		rBox.Text = tostring(math.floor(existing.color.R * 255))
		gBox.Text = tostring(math.floor(existing.color.G * 255))
		bBox.Text = tostring(math.floor(existing.color.B * 255))
	end

	local applyBtn = makeButton(propsFrameRef, "Apply Override",
		UDim2.new(1, -4, 0, 20), UDim2.fromOffset(2, 42), 11)
	local clearBtn = makeButton(propsFrameRef, "Clear Override",
		UDim2.new(1, -4, 0, 20), UDim2.fromOffset(2, 66), 11)

	applyBtn.MouseButton1Click:Connect(function()
		local rv = tonumber(rBox.Text) or 128
		local gv = tonumber(gBox.Text) or 0
		local bv = tonumber(bBox.Text) or 128
		if not roomState.tileMeta[r] then roomState.tileMeta[r] = {} end
		roomState.tileMeta[r][c] = { color = Color3.fromRGB(rv, gv, bv) }
		refreshCanvas()
	end)

	clearBtn.MouseButton1Click:Connect(function()
		if roomState.tileMeta[r] then
			roomState.tileMeta[r][c] = nil
		end
		refreshCanvas()
	end)

	if not existing then
		local spawnBtn = makeButton(propsFrameRef, "Set Spawn",
			UDim2.new(1, -4, 0, 20), UDim2.fromOffset(2, 90), 11)
		spawnBtn.BackgroundColor3 = ACCENT
		spawnBtn.MouseButton1Click:Connect(function()
			roomState.spawnX = math.floor((c - 0.5) * roomState.tileSize)
			roomState.spawnY = math.floor((r - 0.5) * roomState.tileSize)
			refreshCanvas()
		end)
	end
end

showInteractableEditor = function(r, c)
	clearProps()
	local x = math.floor((c - 0.5) * roomState.tileSize)
	local y = math.floor((r - 0.5) * roomState.tileSize)

	local existing = nil
	for i, ia in ipairs(roomState.interactables) do
		if math.floor(ia.x / roomState.tileSize) + 1 == c
		   and math.floor(ia.y / roomState.tileSize) + 1 == r then
			existing = { index = i, data = ia }
			break
		end
	end

	makeLabel(propsFrameRef, "Interactable Dialogue",
		UDim2.new(1, -4, 0, 14), UDim2.fromOffset(2, 2), 10,
		Color3.fromRGB(255, 220, 0))
	makeLabel(propsFrameRef, "One line per dialogue page:",
		UDim2.new(1, -4, 0, 12), UDim2.fromOffset(2, 16), 10,
		Color3.fromRGB(120, 120, 120))

	local textArea = Instance.new("TextBox")
	textArea.Size = UDim2.new(1, -4, 0, 80)
	textArea.Position = UDim2.fromOffset(2, 30)
	textArea.BackgroundColor3 = BG_DARK
	textArea.BorderSizePixel = 1
	textArea.TextColor3 = TEXT_COL
	textArea.Font = FONT; textArea.TextSize = 10
	textArea.MultiLine = true
	textArea.TextYAlignment = Enum.TextYAlignment.Top
	textArea.ClearTextOnFocus = false
	textArea.Text = existing and table.concat(existing.data.dialogue or {}, "\n") or ""
	textArea.Parent = propsFrameRef

	local saveBtn = makeButton(propsFrameRef, "Save",
		UDim2.new(0.5, -2, 0, 20), UDim2.fromOffset(2, 114), 11)
	local removeBtn = makeButton(propsFrameRef, "Remove",
		UDim2.new(0.5, -2, 0, 20), UDim2.new(0.5, 2, 0, 114), 11)

	saveBtn.MouseButton1Click:Connect(function()
		local lines = string.split(textArea.Text, "\n")
		local dialogue = {}
		for _, line in ipairs(lines) do
			if line ~= "" then table.insert(dialogue, line) end
		end
		if existing then
			roomState.interactables[existing.index] = { x = x, y = y, dialogue = dialogue }
		else
			table.insert(roomState.interactables, { x = x, y = y, dialogue = dialogue })
		end
		refreshCanvas()
	end)

	removeBtn.MouseButton1Click:Connect(function()
		if existing then
			table.remove(roomState.interactables, existing.index)
			refreshCanvas()
		end
	end)
end

showExitEditor = function(r, c)
	clearProps()
	local x = math.floor((c - 0.5) * roomState.tileSize)
	local y = math.floor((r - 0.5) * roomState.tileSize)

	local existing = nil
	for i, ex in ipairs(roomState.exits) do
		if math.floor(ex.x / roomState.tileSize) + 1 == c
		   and math.floor(ex.y / roomState.tileSize) + 1 == r then
			existing = { index = i, data = ex }
			break
		end
	end

	makeLabel(propsFrameRef, "Exit Properties",
		UDim2.new(1, -4, 0, 14), UDim2.fromOffset(2, 2), 10,
		Color3.fromRGB(255, 80, 80))

	local targetBox = makeTextBox(propsFrameRef, "Target room name (e.g. Room02)",
		UDim2.new(1, -4, 0, 20), UDim2.fromOffset(2, 18))
	local spawnXBox = makeTextBox(propsFrameRef, "Spawn X",
		UDim2.new(0.5, -2, 0, 20), UDim2.fromOffset(2, 42))
	local spawnYBox = makeTextBox(propsFrameRef, "Spawn Y",
		UDim2.new(0.5, -2, 0, 20), UDim2.new(0.5, 2, 0, 42))

	if existing then
		targetBox.Text = existing.data.targetRoom or ""
		spawnXBox.Text = tostring(existing.data.spawnX or 0)
		spawnYBox.Text = tostring(existing.data.spawnY or 0)
	end

	local saveBtn = makeButton(propsFrameRef, "Save",
		UDim2.new(0.5, -2, 0, 20), UDim2.fromOffset(2, 66), 11)
	local removeBtn = makeButton(propsFrameRef, "Remove",
		UDim2.new(0.5, -2, 0, 20), UDim2.new(0.5, 2, 0, 66), 11)

	saveBtn.MouseButton1Click:Connect(function()
		local entry = {
			x = x, y = y,
			targetRoom = targetBox.Text,
			spawnX = tonumber(spawnXBox.Text) or 0,
			spawnY = tonumber(spawnYBox.Text) or 0,
		}
		if existing then
			roomState.exits[existing.index] = entry
		else
			table.insert(roomState.exits, entry)
		end
		refreshCanvas()
	end)

	removeBtn.MouseButton1Click:Connect(function()
		if existing then
			table.remove(roomState.exits, existing.index)
			refreshCanvas()
		end
	end)
end

showObjectEditor = function(_r, _c, obj)
	clearProps()
	makeLabel(propsFrameRef, "Object",
		UDim2.new(1, -4, 0, 14), UDim2.fromOffset(2, 2), 10,
		Color3.fromRGB(80, 140, 255))
	makeLabel(propsFrameRef, "Current: " .. tostring(obj.type),
		UDim2.new(1, -4, 0, 14), UDim2.fromOffset(2, 18), 10,
		Color3.fromRGB(200, 200, 200))

	local listFrame = Instance.new("ScrollingFrame")
	listFrame.Size               = UDim2.new(1, -4, 0, 100)
	listFrame.Position           = UDim2.fromOffset(2, 36)
	listFrame.BackgroundColor3   = BG_DARK
	listFrame.BorderSizePixel    = 1
	listFrame.BorderColor3       = Color3.fromRGB(40, 40, 40)
	listFrame.ScrollBarThickness = 4
	listFrame.CanvasSize         = UDim2.fromOffset(0, 0)
	listFrame.Parent             = propsFrameRef

	local layout = Instance.new("UIListLayout")
	layout.Padding = UDim.new(0, 2)
	layout.Parent  = listFrame

	local selectedKey = obj.type
	local rowH    = 20
	local count   = 0
	local rowBtns = {}

	if _sprites then
		for spriteKey, spriteDef in pairs(_sprites) do
			local rowBtn = Instance.new("TextButton")
			rowBtn.Size             = UDim2.new(1, -4, 0, rowH)
			rowBtn.BackgroundColor3 = BG_LIGHT
			rowBtn.BorderSizePixel  = if spriteKey == selectedKey then 2 else 1
			rowBtn.BorderColor3     = if spriteKey == selectedKey then ACCENT else Color3.fromRGB(40, 40, 40)
			rowBtn.Text             = (spriteDef and spriteDef.name) or spriteKey
			rowBtn.TextColor3       = TEXT_COL
			rowBtn.Font             = FONT
			rowBtn.TextSize         = 10
			rowBtn.AutoButtonColor  = false
			rowBtn.Parent           = listFrame

			rowBtns[spriteKey] = rowBtn

			rowBtn.MouseButton1Click:Connect(function()
				selectedKey = spriteKey
				for k, b in pairs(rowBtns) do
					local sel = (k == selectedKey)
					b.BorderColor3    = if sel then ACCENT else Color3.fromRGB(40, 40, 40)
					b.BorderSizePixel = if sel then 2 else 1
				end
			end)
			count += 1
		end
	end
	listFrame.CanvasSize = UDim2.fromOffset(0, count * (rowH + 2))

	local changeBtn = makeButton(propsFrameRef, "Change Type",
		UDim2.new(1, -4, 0, 20), UDim2.fromOffset(2, 142), 11)
	changeBtn.BackgroundColor3 = ACCENT
	changeBtn.MouseButton1Click:Connect(function()
		obj.type = selectedKey
		refreshCanvas()
	end)

	local removeBtn = makeButton(propsFrameRef, "Remove",
		UDim2.new(1, -4, 0, 20), UDim2.fromOffset(2, 166), 11)
	removeBtn.MouseButton1Click:Connect(function()
		for i, o in ipairs(roomState.objects) do
			if o == obj then
				table.remove(roomState.objects, i)
				break
			end
		end
		refreshCanvas()
		clearProps()
	end)
end

showCeilingEditor = function()
	clearProps()
	makeLabel(propsFrameRef, "Ceiling",
		UDim2.new(1, -4, 0, 14), UDim2.fromOffset(2, 2), 11,
		Color3.fromRGB(180, 180, 255))

	makeLabel(propsFrameRef, "Face Asset ID:",
		UDim2.new(1, -4, 0, 12), UDim2.fromOffset(2, 18), 10,
		Color3.fromRGB(120, 120, 120))
	local assetBox = makeTextBox(propsFrameRef, "rbxassetid://...",
		UDim2.new(1, -4, 0, 20), UDim2.fromOffset(2, 32))

	makeLabel(propsFrameRef, "Texture Size (w,h):",
		UDim2.new(1, -4, 0, 12), UDim2.fromOffset(2, 56), 10,
		Color3.fromRGB(120, 120, 120))
	local sizeBox = makeTextBox(propsFrameRef, "64,64",
		UDim2.new(1, -4, 0, 20), UDim2.fromOffset(2, 70))

	-- Populate from current ceiling state.
	local ceiling = roomState.ceiling
		or { textures = { face = "" }, textureSize = Vector2.new(64, 64) }
	assetBox.Text = (ceiling.textures and ceiling.textures.face) or ""
	local size = ceiling.textureSize or Vector2.new(64, 64)
	sizeBox.Text = string.format("%d,%d", size.X, size.Y)

	local applyBtn = makeButton(propsFrameRef, "Apply",
		UDim2.new(1, -4, 0, 22), UDim2.fromOffset(2, 94), 11)
	applyBtn.BackgroundColor3 = ACCENT
	applyBtn.MouseButton1Click:Connect(function()
		if not roomState.ceiling then
			roomState.ceiling = { textures = {}, textureSize = Vector2.new(64, 64) }
		end
		if not roomState.ceiling.textures then
			roomState.ceiling.textures = {}
		end
		roomState.ceiling.textures.face = assetBox.Text
		local parts = string.split(sizeBox.Text, ",")
		local w = tonumber(parts[1]) or 64
		local h = tonumber(parts[2]) or 64
		roomState.ceiling.textureSize = Vector2.new(w, h)
	end)
end

-- ============================================================
-- Click handlers
-- ============================================================
handleTileClick = function(r, c)
	if currentMode == "Tiles" then
		if roomState.spawnX and roomState.spawnY then
			local spawnR = math.floor(roomState.spawnY / roomState.tileSize) + 1
			local spawnC = math.floor(roomState.spawnX / roomState.tileSize) + 1
			-- Spawn tile is placed/cleared via props buttons, not by painting.
			if r == spawnR and c == spawnC then return end
		end
		if not roomState.tiles[r] then roomState.tiles[r] = {} end
		roomState.tiles[r][c] = selectedTile
		local frame = tileFrames[r] and tileFrames[r][c]
		if frame then frame.BackgroundColor3 = getTileColor(r, c) end
		local img = tileImages[r] and tileImages[r][c]
		if img then img.Image = getTileImage(r, c) end

	elseif currentMode == "Objects" then
		if eraseMode then
			for i = #roomState.objects, 1, -1 do
				local obj = roomState.objects[i]
				if math.floor(obj.x / roomState.tileSize) + 1 == c
				   and math.floor(obj.y / roomState.tileSize) + 1 == r then
					table.remove(roomState.objects, i)
				end
			end
			refreshCanvas()
			return
		end
		if not selectedSprite then return end
		local x = math.floor((c - 0.5) * roomState.tileSize)
		local y = math.floor((r - 0.5) * roomState.tileSize)
		for i = #roomState.objects, 1, -1 do
			local obj = roomState.objects[i]
			if math.floor(obj.x / roomState.tileSize) + 1 == c
			   and math.floor(obj.y / roomState.tileSize) + 1 == r then
				table.remove(roomState.objects, i)
			end
		end
		table.insert(roomState.objects, { type = selectedSprite, x = x, y = y })
		refreshCanvas()

	elseif currentMode == "Interactables" then
		if eraseMode then
			for i = #roomState.interactables, 1, -1 do
				local ia = roomState.interactables[i]
				if math.floor(ia.x / roomState.tileSize) + 1 == c
				   and math.floor(ia.y / roomState.tileSize) + 1 == r then
					table.remove(roomState.interactables, i)
				end
			end
			refreshCanvas()
			return
		end
		showInteractableEditor(r, c)

	elseif currentMode == "Exits" then
		if eraseMode then
			for i = #roomState.exits, 1, -1 do
				local ex = roomState.exits[i]
				if math.floor(ex.x / roomState.tileSize) + 1 == c
				   and math.floor(ex.y / roomState.tileSize) + 1 == r then
					table.remove(roomState.exits, i)
				end
			end
			refreshCanvas()
			return
		end
		showExitEditor(r, c)
	end
end

handleTileRightClick = function(r, c)
	if currentMode == "Tiles" then
		showTileMetaEditor(r, c)
		if roomState.spawnX and roomState.spawnY then
			local spawnR = math.floor(roomState.spawnY / roomState.tileSize) + 1
			local spawnC = math.floor(roomState.spawnX / roomState.tileSize) + 1
			if r == spawnR and c == spawnC then
				local removeSpawnBtn = makeButton(propsFrameRef, "Remove Spawn",
					UDim2.new(1, -4, 0, 20), UDim2.fromOffset(2, 114), 11)
				removeSpawnBtn.BackgroundColor3 = Color3.fromRGB(160, 60, 60)
				removeSpawnBtn.MouseButton1Click:Connect(function()
					roomState.spawnX = nil
					roomState.spawnY = nil
					refreshCanvas()
					clearProps()
				end)
			end
		end
	elseif currentMode == "Objects" then
		for _, obj in ipairs(roomState.objects) do
			if math.floor(obj.x / roomState.tileSize) + 1 == c
			   and math.floor(obj.y / roomState.tileSize) + 1 == r then
				showObjectEditor(r, c, obj)
				return
			end
		end
	end
end

-- ============================================================
-- Canvas builder
-- ============================================================
buildCanvas = function(canvasScroll, cols, rows)
	for _, row in pairs(tileFrames) do
		for _, frame in pairs(row) do frame:Destroy() end
	end
	tileFrames = {}
	tileImages = {}
	tileOverlays = {}
	tileObjIcons = {}

	canvasScroll.CanvasSize = UDim2.fromOffset(cols * TILE_PX, rows * TILE_PX)

	for r = 1, rows do
		tileFrames[r] = {}
		tileImages[r] = {}
		tileOverlays[r] = {}
		tileObjIcons[r] = {}
		for c = 1, cols do
			local btn = Instance.new("TextButton")
			btn.Size            = UDim2.fromOffset(TILE_PX, TILE_PX)
			btn.Position        = UDim2.fromOffset((c - 1) * TILE_PX, (r - 1) * TILE_PX)
			btn.BorderSizePixel = 1
			btn.BorderColor3    = Color3.fromRGB(40, 40, 40)
			btn.Text            = ""
			btn.TextSize        = 8
			btn.Font            = FONT
			btn.AutoButtonColor = false
			btn.ZIndex          = 1
			btn.Parent          = canvasScroll

			tileFrames[r][c] = btn

			-- Tiled texture preview layered over the fallback color.
			local img = Instance.new("ImageLabel")
			img.Size                   = UDim2.new(1, 0, 1, 0)
			img.BackgroundTransparency = 1
			img.BorderSizePixel        = 0
			img.ScaleType              = Enum.ScaleType.Tile
			img.TileSize               = UDim2.fromOffset(roomState.tileSize, roomState.tileSize)
			img.Image                  = getTileImage(r, c)
			img.ZIndex                 = 1
			img.Parent                 = btn
			tileImages[r][c] = img

			-- Overlay glyph (S/!/→) on its own label above the texture so it
			-- stays visible regardless of the tile image.
			local overlay = Instance.new("TextLabel")
			overlay.Size                   = UDim2.new(1, 0, 1, 0)
			overlay.BackgroundTransparency = 1
			overlay.Font                   = btn.Font
			overlay.TextSize               = 8
			overlay.ZIndex                 = 2
			overlay.Parent                 = btn
			tileOverlays[r][c] = overlay

			-- Object sprite icon, drawn above the texture and overlay glyph.
			local objIcon = Instance.new("ImageLabel")
			objIcon.Size = UDim2.new(0.8, 0, 0.8, 0)
			objIcon.AnchorPoint = Vector2.new(0.5, 0.5)
			objIcon.Position = UDim2.new(0.5, 0, 0.5, 0)
			objIcon.BackgroundTransparency = 1
			objIcon.ZIndex = 3
			objIcon.Visible = false
			objIcon.Parent = btn
			tileObjIcons[r][c] = objIcon

			btn.MouseButton1Down:Connect(function()
				isDragging = true
				handleTileClick(r, c)
			end)
			btn.MouseButton1Up:Connect(function()
				isDragging = false
			end)
			btn.MouseEnter:Connect(function()
				if isDragging then handleTileClick(r, c) end
			end)
			btn.MouseButton2Click:Connect(function()
				handleTileRightClick(r, c)
			end)
		end
	end

	canvasScroll.MouseLeave:Connect(function()
		isDragging = false
	end)

	refreshCanvas()
end

UserInputService.InputEnded:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		isDragging = false
	end
end)

-- ============================================================
-- Palette builder
-- ============================================================
buildPalette = function(paletteFrame)
	for _, child in ipairs(paletteFrame:GetChildren()) do
		child:Destroy()
	end
	if not tileTypes then return end

	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding   = UDim.new(0, 2)
	layout.Parent    = paletteFrame

	local rowH = 26
	local count = 0

	for tileId, tileDef in pairs(tileTypes) do
		local setDef = tileDef.textureSets and tileDef.textureSets[roomState.textureSet]
		local color  = (setDef and setDef.color) or MAGENTA

		local btn = Instance.new("TextButton")
		btn.Size             = UDim2.new(1, 0, 0, rowH)
		btn.BackgroundColor3 = BG_LIGHT
		btn.BorderSizePixel  = 1
		btn.BorderColor3     = Color3.fromRGB(40, 40, 40)
		btn.Text             = string.format("[%d] %s", tileId, tileDef.name or "?")
		btn.TextColor3       = Color3.fromRGB(255, 255, 255)
		btn.Font             = FONT
		btn.TextSize         = 11
		btn.TextXAlignment   = Enum.TextXAlignment.Left
		btn.LayoutOrder      = tileId
		btn.AutoButtonColor  = false
		btn.Parent           = paletteFrame

		-- Left-align text and reserve room on the right for the thumbnail.
		local btnPad = Instance.new("UIPadding")
		btnPad.PaddingLeft  = UDim.new(0, 6)
		btnPad.PaddingRight = UDim.new(0, 30)
		btnPad.Parent       = btn

		-- Texture preview on the right edge, or a color swatch when there's
		-- no texture, so colour-only tiles stay distinguishable.
		local texAsset = ""
		if setDef and setDef.textures then
			texAsset = setDef.textures.face or ""
		end

		if texAsset ~= "" then
			local thumb = Instance.new("ImageLabel")
			thumb.Size                   = UDim2.fromOffset(24, 24)
			thumb.AnchorPoint            = Vector2.new(1, 0.5)
			-- Offset inside the right padding so it sits near the button edge.
			thumb.Position               = UDim2.new(1, -28, 0.5, 0)
			thumb.BackgroundTransparency = 1
			thumb.BorderSizePixel        = 0
			thumb.Image                  = texAsset
			thumb.Parent                 = btn
		else
			local swatch = Instance.new("Frame")
			swatch.Size            = UDim2.fromOffset(24, 24)
			swatch.AnchorPoint     = Vector2.new(1, 0.5)
			swatch.Position        = UDim2.new(1, -28, 0.5, 0)
			swatch.BackgroundColor3 = color
			swatch.BorderSizePixel  = 0
			swatch.Parent           = btn
		end

		btn.MouseButton1Click:Connect(function()
			selectedTile = tileId
			for _, child in ipairs(paletteFrame:GetChildren()) do
				if child:IsA("TextButton") then
					child.BorderColor3    = Color3.fromRGB(40, 40, 40)
					child.BorderSizePixel = 1
				end
			end
			btn.BorderColor3    = Color3.fromRGB(255, 220, 0)
			btn.BorderSizePixel = 2
		end)
		count += 1
	end

	paletteFrame.CanvasSize = UDim2.fromOffset(0, count * (rowH + 2))
end

buildSpritePalette = function(paletteFrame)
	for _, child in ipairs(paletteFrame:GetChildren()) do
		child:Destroy()
	end
	if not _sprites then return end

	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding   = UDim.new(0, 2)
	layout.Parent    = paletteFrame

	local rowH  = 26
	local count = 0

	for spriteKey, spriteDef in pairs(_sprites) do
		local btn = Instance.new("TextButton")
		btn.Size             = UDim2.new(1, 0, 0, rowH)
		btn.BackgroundColor3 = BG_LIGHT
		btn.BorderSizePixel  = 1
		btn.BorderColor3     = Color3.fromRGB(40, 40, 40)
		btn.Text             = (spriteDef and spriteDef.name) or spriteKey
		btn.TextColor3       = Color3.fromRGB(255, 255, 255)
		btn.Font             = FONT
		btn.TextSize         = 11
		btn.AutoButtonColor  = false
		btn.Parent           = paletteFrame

		btn.MouseButton1Click:Connect(function()
			selectedSprite = spriteKey
			for _, child in ipairs(paletteFrame:GetChildren()) do
				if child:IsA("TextButton") then
					child.BorderColor3    = Color3.fromRGB(40, 40, 40)
					child.BorderSizePixel = 1
				end
			end
			btn.BorderColor3    = ACCENT
			btn.BorderSizePixel = 2
		end)
		count += 1
	end

	paletteFrame.CanvasSize = UDim2.fromOffset(0, count * (rowH + 2))
end

-- ============================================================
-- Serializer (matches Room01.luau format exactly)
-- ============================================================
serializeRoom = function()
	local lines = {}
	local function ln(s) table.insert(lines, s) end

	ln("return {")
	ln(string.format('\tname         = "%s",', roomState.name))
	ln(string.format("\tcols         = %d,",    roomState.cols))
	ln(string.format("\trows         = %d,",    roomState.rows))
	ln(string.format("\ttileSize     = %d,",    roomState.tileSize))
	ln(string.format("\tdisplayScale = %d,",    roomState.displayScale))
	ln(string.format("\tdefaultZoom  = %g,",    roomState.defaultZoom))
	ln(string.format('\ttextureSet   = "%s",', roomState.textureSet))
	if roomState.spawnX then
		ln(string.format("\tspawnX       = %d,", roomState.spawnX))
	end
	if roomState.spawnY then
		ln(string.format("\tspawnY       = %d,", roomState.spawnY))
	end

	-- Tiles: flat 2D literal, no buildTiles().
	ln("\ttiles = {")
	for r = 1, roomState.rows do
		local row = roomState.tiles[r] or {}
		local parts = {}
		for c = 1, roomState.cols do
			table.insert(parts, tostring(row[c] or 1))
		end
		ln("\t\t{" .. table.concat(parts, ",") .. "},")
	end
	ln("\t},")

	ln("\ttileMeta = {")
	for r, rowData in pairs(roomState.tileMeta) do
		for c, meta in pairs(rowData) do
			if meta and meta.color then
				ln(string.format("\t\t[%d] = { [%d] = { color = Color3.fromRGB(%d,%d,%d) } },",
					r, c,
					math.floor(meta.color.R * 255),
					math.floor(meta.color.G * 255),
					math.floor(meta.color.B * 255)))
			end
		end
	end
	ln("\t},")

	local ceilFace = roomState.ceiling
		and roomState.ceiling.textures
		and roomState.ceiling.textures.face or ""
	local ceilSize = roomState.ceiling and roomState.ceiling.textureSize
		or Vector2.new(64, 64)
	ln("\tceiling = {")
	ln(string.format('\t\ttextures    = { face = "%s" },', ceilFace))
	ln(string.format("\t\ttextureSize = Vector2.new(%d, %d),", ceilSize.X, ceilSize.Y))
	ln("\t},")

	ln("\tobjects = {")
	for _, obj in ipairs(roomState.objects) do
		ln(string.format('\t\t{ type = "%s", x = %d, y = %d },',
			obj.type, obj.x, obj.y))
	end
	ln("\t},")

	ln("\tinteractables = {")
	for _, ia in ipairs(roomState.interactables) do
		local parts = {}
		for _, line in ipairs(ia.dialogue or {}) do
			table.insert(parts, '"' .. line:gsub('"', '\\"') .. '"')
		end
		ln(string.format("\t\t{ x = %d, y = %d, dialogue = { %s } },",
			ia.x, ia.y, table.concat(parts, ", ")))
	end
	ln("\t},")

	ln("\texits = {")
	for _, ex in ipairs(roomState.exits) do
		local targetName = type(ex.targetRoom) == "string"
			and ex.targetRoom
			or (ex.targetRoom and ex.targetRoom.Name or "Room01")
		ln(string.format(
			"\t\t{ x = %d, y = %d, targetRoom = script.Parent.%s, spawnX = %d, spawnY = %d },",
			ex.x, ex.y,
			targetName,
			ex.spawnX or 0,
			ex.spawnY or 0))
	end
	ln("\t},")

	ln("}")
	return table.concat(lines, "\n")
end

saveRoomState = function()
	local snapshot = {
		name          = roomState.name,
		cols          = roomState.cols,
		rows          = roomState.rows,
		tileSize      = roomState.tileSize,
		displayScale  = roomState.displayScale,
		defaultZoom   = roomState.defaultZoom,
		textureSet    = roomState.textureSet,
		spawnX        = roomState.spawnX,
		spawnY        = roomState.spawnY,
		tiles         = roomState.tiles,
		objects       = roomState.objects,
		interactables = roomState.interactables,
		exits         = roomState.exits,
		ceilingFace   = roomState.ceiling and roomState.ceiling.textures
			and roomState.ceiling.textures.face or "",
	}
	-- tileMeta colors are Color3s and HttpService can't JSON-encode them,
	-- so flatten to RGB triples first.
	local metaFlat = {}
	for r, rowData in pairs(roomState.tileMeta) do
		metaFlat[tostring(r)] = {}
		for c, meta in pairs(rowData) do
			if meta and meta.color then
				metaFlat[tostring(r)][tostring(c)] = {
					math.floor(meta.color.R * 255),
					math.floor(meta.color.G * 255),
					math.floor(meta.color.B * 255),
				}
			end
		end
	end
	snapshot.tileMeta = metaFlat

	local ok, encoded = pcall(function()
		return HttpService:JSONEncode(snapshot)
	end)
	if ok then
		plugin:SetSetting("TDFrame_RoomState", encoded)
	end
end

exportRoom = function()
	local exportFolder = resolveInstance(loadSetting("TDFrame_ExportFolder"))
	if not exportFolder then
		warn("TDFrame MapEditor: export folder not configured")
		return
	end
	local source   = serializeRoom()
	local existing = exportFolder:FindFirstChild(roomState.name)
	if existing then existing:Destroy() end
	local ms  = Instance.new("ModuleScript")
	ms.Name   = roomState.name
	ms.Source = source
	ms.Parent = exportFolder
end

-- ============================================================
-- New / Load room dialogs
-- ============================================================
showNewRoomDialog = function(propsFrame)
	clearProps()
	makeLabel(propsFrame, "New Room", UDim2.new(1, -4, 0, 14),
		UDim2.fromOffset(2, 2), 11, ACCENT)

	local fields = {
		{ label = "Name",          key = "name",         default = "NewRoom" },
		{ label = "Cols",          key = "cols",         default = "20"      },
		{ label = "Rows",          key = "rows",         default = "15"      },
		{ label = "TileSize",      key = "tileSize",     default = "16"      },
		{ label = "DisplayScale",  key = "displayScale", default = "1"       },
		{ label = "DefaultZoom",   key = "defaultZoom",  default = "1"       },
		{ label = "TextureSet",    key = "textureSet",   default = "default" },
		{ label = "Ceiling Asset", key = "ceilingAsset", default = ""        },
		{ label = "SpawnX",        key = "spawnX",       default = "160"     },
		{ label = "SpawnY",        key = "spawnY",       default = "128"     },
	}

	local boxes = {}
	for i, field in ipairs(fields) do
		makeLabel(propsFrame, field.label,
			UDim2.new(0.45, -2, 0, 18), UDim2.fromOffset(2, 18 + (i - 1) * 22), 10)
		local tb = makeTextBox(propsFrame, field.default,
			UDim2.new(0.55, -2, 0, 18), UDim2.new(0.45, 2, 0, 18 + (i - 1) * 22))
		tb.Text = field.default
		boxes[field.key] = tb
	end

	local createBtn = makeButton(propsFrame, "Create Room",
		UDim2.new(1, -4, 0, 22), UDim2.fromOffset(2, 18 + #fields * 22), 11)
	createBtn.BackgroundColor3 = ACCENT

	createBtn.MouseButton1Click:Connect(function()
		local cols = tonumber(boxes.cols.Text) or 20
		local rows = tonumber(boxes.rows.Text) or 15
		local ts   = tonumber(boxes.tileSize.Text) or 16

		roomState.name          = boxes.name.Text
		roomState.cols          = cols
		roomState.rows          = rows
		roomState.tileSize      = ts
		roomState.displayScale  = tonumber(boxes.displayScale.Text) or 1
		roomState.defaultZoom   = tonumber(boxes.defaultZoom.Text) or 1
		roomState.textureSet    = boxes.textureSet.Text
		roomState.spawnX        = tonumber(boxes.spawnX.Text) or math.floor(cols / 2) * ts
		roomState.spawnY        = tonumber(boxes.spawnY.Text) or math.floor(rows / 2) * ts
		roomState.ceiling       = {
			textures    = { face = boxes.ceilingAsset.Text },
			textureSize = Vector2.new(64, 64),
		}
		roomState.tiles         = {}
		roomState.tileMeta      = {}
		roomState.objects       = {}
		roomState.interactables = {}
		roomState.exits         = {}

		-- Border = wall (2), interior = floor (1).
		for r = 1, rows do
			roomState.tiles[r] = {}
			for c = 1, cols do
				roomState.tiles[r][c] =
					(r == 1 or r == rows or c == 1 or c == cols) and 2 or 1
			end
		end

		buildCanvas(canvasScrollRef, cols, rows)
		buildPalette(paletteFrameRef)
		if nameBoxRef then nameBoxRef.Text = roomState.name end
		clearProps()
	end)
end

showLoadRoomDialog = function(propsFrame)
	clearProps()
	makeLabel(propsFrame, "Load Room", UDim2.new(1, -4, 0, 14),
		UDim2.fromOffset(2, 2), 11, ACCENT)

	local exportFolder = resolveInstance(loadSetting("TDFrame_ExportFolder"))
	if not exportFolder then
		makeLabel(propsFrame, "Export folder not set.",
			UDim2.new(1, -4, 0, 14), UDim2.fromOffset(2, 18), 10,
			Color3.fromRGB(255, 80, 80))
		return
	end

	local modules = {}
	for _, child in ipairs(exportFolder:GetChildren()) do
		if child:IsA("ModuleScript") then
			table.insert(modules, child)
		end
	end

	if #modules == 0 then
		makeLabel(propsFrame, "No rooms found in export folder.",
			UDim2.new(1, -4, 0, 14), UDim2.fromOffset(2, 18), 10,
			Color3.fromRGB(160, 160, 160))
		return
	end

	for i, ms in ipairs(modules) do
		local btn = makeButton(propsFrame, ms.Name,
			UDim2.new(1, -4, 0, 22), UDim2.fromOffset(2, 18 + (i - 1) * 26), 11)
		btn.MouseButton1Click:Connect(function()
			local ok, data = pcall(require, ms)
			if not ok or type(data) ~= "table" then
				makeLabel(propsFrame, "Failed to load: " .. tostring(data),
					UDim2.new(1, -4, 0, 14),
					UDim2.fromOffset(2, 18 + #modules * 26), 10,
					Color3.fromRGB(255, 80, 80))
				return
			end
			roomState.name          = data.name          or ms.Name
			roomState.cols          = data.cols          or 20
			roomState.rows          = data.rows          or 15
			roomState.tileSize      = data.tileSize      or 16
			roomState.displayScale  = data.displayScale  or 1
			roomState.defaultZoom   = data.defaultZoom   or 1
			roomState.textureSet    = data.textureSet    or "default"
			roomState.spawnX        = data.spawnX        or 0
			roomState.spawnY        = data.spawnY        or 0
			roomState.tiles         = data.tiles         or {}
			roomState.tileMeta      = data.tileMeta      or {}
			roomState.ceiling       = data.ceiling       or
				{ textures = { face = "" }, textureSize = Vector2.new(64, 64) }
			roomState.objects       = data.objects       or {}
			roomState.interactables = data.interactables or {}
			roomState.exits         = {}
			for _, ex in ipairs(data.exits or {}) do
				table.insert(roomState.exits, {
					x = ex.x,
					y = ex.y,
					targetRoom = type(ex.targetRoom) == "string" and ex.targetRoom
						or (ex.targetRoom and ex.targetRoom.Name or "Room01"),
					spawnX = ex.spawnX,
					spawnY = ex.spawnY,
				})
			end
			buildCanvas(canvasScrollRef, roomState.cols, roomState.rows)
			buildPalette(paletteFrameRef)
			if nameBoxRef then nameBoxRef.Text = roomState.name end
			clearProps()
		end)
	end
end

-- ============================================================
-- Setup screen
-- ============================================================
buildSetupScreen = function()
	setupFrame = Instance.new("Frame")
	setupFrame.Size = UDim2.fromScale(1, 1)
	setupFrame.BackgroundColor3 = BG_DARK
	setupFrame.BorderSizePixel = 0
	setupFrame.Parent = widget

	makeLabel(setupFrame, "TDFrame Map Editor — Setup",
		UDim2.new(1, -20, 0, 24), UDim2.fromOffset(10, 10), 14)
	makeLabel(setupFrame, "Select each instance in the Explorer, then click Pick.",
		UDim2.new(1, -20, 0, 18), UDim2.fromOffset(10, 36), 11,
		Color3.fromRGB(140, 140, 140))

	local settings = {
		{ key = "TDFrame_TileTypesPath", label = "TileTypes Module" },
		{ key = "TDFrame_SpritesPath",   label = "Sprites Module"   },
		{ key = "TDFrame_ExportFolder",  label = "Export Folder"    },
	}

	local awaitingPick = nil

	for i, setting in ipairs(settings) do
		local y = 70 + (i - 1) * 50
		makeLabel(setupFrame, setting.label,
			UDim2.new(0.3, 0, 0, 18), UDim2.fromOffset(10, y), 11)

		local display = makeLabel(setupFrame,
			loadSetting(setting.key) or "(not set)",
			UDim2.new(0.5, -80, 0, 18), UDim2.fromOffset(110, y), 10,
			Color3.fromRGB(120, 180, 120))

		local pickBtn = makeButton(setupFrame, "Pick",
			UDim2.fromOffset(60, 22), UDim2.new(1, -70, 0, y - 2), 11)
		local cancelBtn = makeButton(setupFrame, "Cancel",
			UDim2.fromOffset(60, 22), UDim2.new(1, -140, 0, y - 2), 11)

		local activeConn = nil

		pickBtn.MouseButton1Click:Connect(function()
			awaitingPick = setting.key
			pickBtn.Text = "Click after selecting..."
			pickBtn.BackgroundColor3 = ACCENT

			if activeConn then
				activeConn:Disconnect()
				activeConn = nil
			end

			activeConn = RunService.Heartbeat:Connect(function()
				local sel = Selection:Get()
				if #sel > 0 and awaitingPick == setting.key then
					local path = getInstancePath(sel[1])
					saveSetting(setting.key, path)
					display.Text = path
					pickBtn.Text = "Pick"
					pickBtn.BackgroundColor3 = BG_LIGHT
					awaitingPick = nil
					if activeConn then
						activeConn:Disconnect()
						activeConn = nil
					end
				end
			end)
		end)

		cancelBtn.MouseButton1Click:Connect(function()
			if awaitingPick == setting.key then
				awaitingPick = nil
			end
			pickBtn.Text = "Pick"
			pickBtn.BackgroundColor3 = BG_LIGHT
			if activeConn then
				activeConn:Disconnect()
				activeConn = nil
			end
		end)
	end

	local errorLabel = makeLabel(setupFrame, "",
		UDim2.new(1, -20, 0, 18), UDim2.fromOffset(10, 265), 11,
		Color3.fromRGB(255, 80, 80))

	local confirmBtn = makeButton(setupFrame, "Confirm & Open Editor",
		UDim2.new(0.5, 0, 0, 28), UDim2.new(0.25, 0, 0, 230), 12)
	confirmBtn.BackgroundColor3 = ACCENT

	confirmBtn.MouseButton1Click:Connect(function()
		for _, s in ipairs(settings) do
			if not resolveInstance(loadSetting(s.key)) then
				errorLabel.Text = "One or more paths are invalid. Please re-pick."
				return
			end
		end

		local okTt, tt = pcall(require, resolveInstance(loadSetting("TDFrame_TileTypesPath")))
		local okSp, sp = pcall(require, resolveInstance(loadSetting("TDFrame_SpritesPath")))
		if not (okTt and okSp) then
			errorLabel.Text = "Failed to require TileTypes or Sprites module."
			return
		end
		tileTypes = tt
		_sprites  = sp
		errorLabel.Text = ""
		setupFrame.Visible  = false
		editorFrame.Visible = true
		buildPalette(paletteFrameRef)
		buildSpritePalette(spritePaletteFrameRef)
	end)
end

-- ============================================================
-- Editor layout
-- ============================================================
buildEditorLayout = function()
	editorFrame = Instance.new("Frame")
	editorFrame.Size = UDim2.fromScale(1, 1)
	editorFrame.BackgroundColor3 = BG_DARK
	editorFrame.BorderSizePixel = 0
	editorFrame.Visible = false
	editorFrame.Parent = widget

	-- Toolbar
	local toolbarFrame = Instance.new("Frame")
	toolbarFrame.Size = UDim2.new(1, 0, 0, 32)
	toolbarFrame.BackgroundColor3 = BG_MID
	toolbarFrame.BorderSizePixel = 0
	toolbarFrame.Parent = editorFrame

	local btnNew      = makeButton(toolbarFrame, "New",    UDim2.fromOffset(50, 24), UDim2.fromOffset(4, 4),   11)
	local btnLoad     = makeButton(toolbarFrame, "Load",   UDim2.fromOffset(50, 24), UDim2.fromOffset(58, 4),  11)
	local btnSave     = makeButton(toolbarFrame, "Save",   UDim2.fromOffset(50, 24), UDim2.fromOffset(112, 4), 11)
	local btnExport   = makeButton(toolbarFrame, "Export", UDim2.fromOffset(60, 24), UDim2.fromOffset(166, 4), 11)

	-- Erase toggle: only shown for placement modes (Objects/Interactables/Exits).
	local eraseBtn = makeButton(toolbarFrame, "Erase",
		UDim2.fromOffset(56, 24), UDim2.fromOffset(232, 4), 11)
	eraseBtn.Visible = false
	eraseBtn.MouseButton1Click:Connect(function()
		eraseMode = not eraseMode
		eraseBtn.BackgroundColor3 = if eraseMode then Color3.fromRGB(200, 60, 60) else BG_LIGHT
	end)

	local nameBox = makeTextBox(toolbarFrame, "Room name",
		UDim2.new(1, -328, 0, 24), UDim2.fromOffset(292, 4))
	nameBox.Text     = roomState.name
	nameBox.TextSize = 12
	nameBoxRef = nameBox

	nameBox.FocusLost:Connect(function()
		local trimmed = (nameBox.Text or ""):match("^%s*(.-)%s*$") or ""
		if trimmed ~= "" then
			roomState.name = trimmed
		end
		nameBox.Text = roomState.name
	end)

	local btnSettings = makeButton(toolbarFrame, "⚙",     UDim2.fromOffset(28, 24), UDim2.new(1, -32, 0, 4),  13)

	-- Left panel
	local leftPanel = Instance.new("Frame")
	leftPanel.Size = UDim2.new(0, 200, 1, -32)
	leftPanel.Position = UDim2.fromOffset(0, 32)
	leftPanel.BackgroundColor3 = BG_MID
	leftPanel.BorderSizePixel = 0
	leftPanel.Parent = editorFrame

	-- Right (canvas) panel
	local rightPanel = Instance.new("Frame")
	rightPanel.Size = UDim2.new(1, -200, 1, -32)
	rightPanel.Position = UDim2.new(0, 200, 0, 32)
	rightPanel.BackgroundColor3 = BG_DARK
	rightPanel.BorderSizePixel = 0
	rightPanel.Parent = editorFrame

	local canvasScroll = Instance.new("ScrollingFrame")
	canvasScroll.Size = UDim2.fromScale(1, 1)
	canvasScroll.BackgroundColor3 = Color3.fromRGB(15, 15, 15)
	canvasScroll.BorderSizePixel = 0
	canvasScroll.ScrollBarThickness = 8
	canvasScroll.CanvasSize = UDim2.fromOffset(0, 0)
	canvasScroll.Parent = rightPanel

	-- Forward-declared so mode-button click handlers (wired below, before the
	-- palette frames exist) can close over these locals and swap visibility.
	local paletteLabel
	local paletteFrame
	local spriteLabel
	local spritePaletteFrame

	-- Mode buttons
	makeLabel(leftPanel, "MODE", UDim2.new(1, -8, 0, 14),
		UDim2.fromOffset(8, 8), 10, Color3.fromRGB(120, 120, 120))
	local modes = { "Tiles", "Objects", "Interactables", "Exits", "Ceiling" }
	local modeBtns = {}
	for i, mode in ipairs(modes) do
		local btn = makeButton(leftPanel, mode,
			UDim2.new(1, -8, 0, 22), UDim2.fromOffset(4, 22 + (i - 1) * 26), 11)
		modeBtns[mode] = btn
		btn.MouseButton1Click:Connect(function()
			currentMode = mode
			for m, b in pairs(modeBtns) do
				b.BackgroundColor3 = if m == mode then ACCENT else BG_LIGHT
			end
			local objectsMode = (mode == "Objects")
			if paletteLabel       then paletteLabel.Visible       = not objectsMode end
			if paletteFrame       then paletteFrame.Visible       = not objectsMode end
			if spriteLabel        then spriteLabel.Visible        = objectsMode end
			if spritePaletteFrame then spritePaletteFrame.Visible = objectsMode end
			-- Erase mode only applies to placement modes; reset it on any switch.
			local eraseable = (mode == "Objects" or mode == "Interactables" or mode == "Exits")
			eraseMode = false
			eraseBtn.Visible = eraseable
			eraseBtn.BackgroundColor3 = BG_LIGHT
			if mode == "Ceiling" then
				showCeilingEditor()
			end
		end)
	end
	modeBtns["Tiles"].BackgroundColor3 = ACCENT

	-- Palette
	paletteLabel = makeLabel(leftPanel, "PALETTE", UDim2.new(1, -8, 0, 14),
		UDim2.fromOffset(8, 130), 10, Color3.fromRGB(120, 120, 120))

	paletteFrame = Instance.new("ScrollingFrame")
	paletteFrame.Size = UDim2.new(1, -8, 0, 160)
	paletteFrame.Position = UDim2.fromOffset(4, 146)
	paletteFrame.BackgroundColor3 = BG_DARK
	paletteFrame.BorderSizePixel = 0
	paletteFrame.ScrollBarThickness = 4
	paletteFrame.CanvasSize = UDim2.fromOffset(0, 0)
	paletteFrame.Parent = leftPanel

	-- Sprites palette (same slot as PALETTE; swapped via mode buttons)
	spriteLabel = makeLabel(leftPanel, "SPRITES", UDim2.new(1, -8, 0, 14),
		UDim2.fromOffset(8, 130), 10, Color3.fromRGB(120, 120, 120))
	spriteLabel.Visible = false

	spritePaletteFrame = Instance.new("ScrollingFrame")
	spritePaletteFrame.Size = UDim2.new(1, -8, 0, 160)
	spritePaletteFrame.Position = UDim2.fromOffset(4, 146)
	spritePaletteFrame.BackgroundColor3 = BG_DARK
	spritePaletteFrame.BorderSizePixel = 0
	spritePaletteFrame.ScrollBarThickness = 4
	spritePaletteFrame.CanvasSize = UDim2.fromOffset(0, 0)
	spritePaletteFrame.Visible = false
	spritePaletteFrame.Parent = leftPanel

	-- Properties
	makeLabel(leftPanel, "PROPERTIES", UDim2.new(1, -8, 0, 14),
		UDim2.new(0, 8, 0, 312), 10, Color3.fromRGB(120, 120, 120))

	local propsFrame = Instance.new("Frame")
	propsFrame.Size = UDim2.new(1, -8, 1, -330)
	propsFrame.Position = UDim2.new(0, 4, 0, 328)
	propsFrame.BackgroundColor3 = BG_DARK
	propsFrame.BorderSizePixel = 0
	propsFrame.ClipsDescendants = true
	propsFrame.Parent = leftPanel

	btnNew.MouseButton1Click:Connect(function()    showNewRoomDialog(propsFrame) end)
	btnLoad.MouseButton1Click:Connect(function()   showLoadRoomDialog(propsFrame) end)
	btnSave.MouseButton1Click:Connect(function()   saveRoomState() end)
	btnExport.MouseButton1Click:Connect(function() exportRoom() end)
	btnSettings.MouseButton1Click:Connect(function()
		setupFrame.Visible  = true
		editorFrame.Visible = false
	end)

	return canvasScroll, paletteFrame, propsFrame, spritePaletteFrame
end

-- ============================================================
-- Initialization
-- ============================================================
buildSetupScreen()
local canvasScroll, paletteFrame, propsFrame, spritePaletteFrame = buildEditorLayout()

canvasScrollRef       = canvasScroll
paletteFrameRef       = paletteFrame
propsFrameRef         = propsFrame
spritePaletteFrameRef = spritePaletteFrame

local ttPath = loadSetting("TDFrame_TileTypesPath")
local spPath = loadSetting("TDFrame_SpritesPath")
local exPath = loadSetting("TDFrame_ExportFolder")

local allSet = resolveInstance(ttPath)
	and resolveInstance(spPath)
	and resolveInstance(exPath)

if allSet then
	local ok1, tt = pcall(require, resolveInstance(ttPath))
	local ok2, sp = pcall(require, resolveInstance(spPath))
	if ok1 and ok2 then
		tileTypes = tt
		_sprites  = sp
		setupFrame.Visible  = false
		editorFrame.Visible = true
		buildPalette(paletteFrameRef)
		buildSpritePalette(spritePaletteFrameRef)
	else
		setupFrame.Visible  = true
		editorFrame.Visible = false
	end
else
	setupFrame.Visible  = true
	editorFrame.Visible = false
end
