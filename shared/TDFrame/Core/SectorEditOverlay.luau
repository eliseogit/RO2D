-- SectorEditOverlay: top-down level-editor camera + vector overlay + vertex
-- picking UI. Owns the free pan/zoom editor camera and renders a SELF-
-- CONTAINED view (opaque background + grid + the live SectorDocument as
-- vector handles) — it does NOT layer on top of SectorTopDown's normal
-- gameplay raster. Turns a click into a SectorEditPicking2D query + a visual
-- highlight; drag-to-move and the property panel build on that selection.
--
-- history note: an earlier version pushed the edit camera INTO SectorTopDown
-- (SetEditCamera) and rendered on top of its raster. That never actually
-- worked — GameManager's "editing" onUpdate only ever called
-- SectorEditOverlay:Update, never SectorTopDown:Update, and the camera
-- override is only APPLIED inside SectorTopDown:Update. So the raster stayed
-- frozen wherever the normal player-follow camera last left it while this
-- overlay's vertices/edges moved correctly against the (separately tracked)
-- edit camera — a total visual desync that made picking feel "choppy" and
-- imprecise (you were clicking against a background that didn't correspond
-- to where the game thought anything was). Owning the whole view directly —
-- black background + grid instead of the textured raster — fixes that by
-- construction (nothing here depends on SectorTopDown's container at all
-- anymore) and is also just clearer to work against, which is why
-- GameManager now calls topDown:Hide() for the top-down+editing case.
--
-- Parented to the CANVAS (not screenGui): this overlay only makes sense in
-- the top-down view (there is no equivalent concept in the 3-D view — that's
-- SectorPicking3D/SelectionBox territory, a separate module), so sharing the
-- canvas's visibility (hidden in FP automatically) is correct here, unlike
-- the "parent to screenGui to work in both views" rule that applies to
-- things like SectorMapViewer/DialogueBox/MobileControls.
--
-- Mouse-to-canvas conversion: the canvas is letterboxed/scaled to fit the
-- real window (Renderer's UIAspectRatioConstraint), so a raw screen mouse
-- position is converted into the LOGICAL 960x540 canvas space via the
-- canvas Frame's own AbsolutePosition/AbsoluteSize — new territory for this
-- codebase (existing input is keyboard + FPController's relative mouse
-- delta only; nothing here does absolute mouse picking yet).
local UserInputService = game:GetService("UserInputService")

local SectorEditPicking2D = require(script.Parent.SectorEditPicking2D)

local SectorEditOverlay = {}
SectorEditOverlay.__index = SectorEditOverlay

local CANVAS_W, CANVAS_H = 960, 540  -- matches Renderer's canvas coordinate space
local ZOOM_MIN, ZOOM_MAX = 0.25, 8
local ZOOM_STEP = 1.15  -- multiplicative per wheel notch
local VERTEX_PX = 9     -- handle square size, canvas px (UI size, not world-scaled)
local PICK_PX   = 14    -- click tolerance, canvas px

local COL_BG         = Color3.fromRGB(18, 18, 20)
local COL_GRID       = Color3.fromRGB(45, 45, 52)
local COL_VERTEX     = Color3.fromRGB(70, 230, 110)
local COL_VERTEX_SEL = Color3.fromRGB(255, 210, 90)
local COL_EDGE       = Color3.fromRGB(235, 235, 235)
local COL_EDGE_SEL   = Color3.fromRGB(255, 210, 90)
local COL_PLAYER     = Color3.fromRGB(90, 160, 255)

-- Grid step in world px, doubling from one tile (16px) until its on-screen
-- spacing clears MIN_GRID_SCREEN_SPACING — keeps the grid legible at any
-- zoom instead of turning into mush when zoomed far out.
local BASE_GRID = 16
local MIN_GRID_SCREEN_SPACING = 24
local PLAYER_MARKER_PX = 8

local function pickGridStep(zoom)
	local step = BASE_GRID
	while step * zoom < MIN_GRID_SCREEN_SPACING do
		step *= 2
	end
	return step
end

-- Raw screen px -> logical 960x540 canvas-space px, accounting for the
-- canvas's letterboxed scale/offset within the real window.
local function screenToCanvas(canvas, screenX, screenY)
	local pos, size = canvas.AbsolutePosition, canvas.AbsoluteSize
	return (screenX - pos.X) / size.X * CANVAS_W, (screenY - pos.Y) / size.Y * CANVAS_H
end

-- Logical canvas-space (0..960, 0..540) -> UDim2, as a SCALE fraction of the
-- container rather than a raw pixel offset. The container's real
-- AbsoluteSize almost never equals 960x540 (Renderer's UIAspectRatioConstraint
-- scales the canvas to fill the actual screen height), so UDim2.fromOffset
-- with these canvas-space numbers would only cover the top-left
-- 960/AbsoluteSize.X x 540/AbsoluteSize.Y fraction of the real canvas. Scale
-- is resolution-independent and matches the pattern SectorTopDown already
-- uses for all of its world-to-UI positioning.
local function scalePos(x, y)
	return UDim2.fromScale(x / CANVAS_W, y / CANVAS_H)
end
local function scaleSize(w, h)
	return UDim2.fromScale(w / CANVAS_W, h / CANVAS_H)
end

function SectorEditOverlay.new(canvas, topDown, onCommit)
	local container = Instance.new("Frame")
	container.Name                   = "SectorEditOverlay"
	container.Size                   = UDim2.fromScale(1, 1)
	container.BackgroundTransparency = 1
	container.Visible                = false
	container.ZIndex                 = 65  -- above the map viewer (60-61), below pause/title/fade (85+)
	container.Parent                 = canvas

	-- Opaque backdrop replacing the gameplay raster entirely while editing —
	-- ZIndex below the grid (61)/edges (66)/vertices (67)/player marker (68),
	-- all of which are siblings under this same container.
	local background = Instance.new("Frame")
	background.Name             = "Background"
	background.Size             = UDim2.fromScale(1, 1)
	background.BackgroundColor3 = COL_BG
	background.BorderSizePixel  = 0
	background.ZIndex           = 60
	background.Parent           = container

	local playerMarker = Instance.new("Frame")
	playerMarker.Name             = "PlayerMarker"
	playerMarker.AnchorPoint      = Vector2.new(0.5, 0.5)
	playerMarker.Size             = scaleSize(PLAYER_MARKER_PX, PLAYER_MARKER_PX)
	playerMarker.BackgroundColor3 = COL_PLAYER
	playerMarker.BorderSizePixel  = 0
	playerMarker.ZIndex           = 68
	playerMarker.Visible          = false
	playerMarker.Parent           = container
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(1, 0)
	corner.Parent = playerMarker

	local self = setmetatable({
		_canvas       = canvas,
		_topDown      = topDown,
		_onCommit     = onCommit,  -- called (no args) after a drag-release mutates the document
		_doc          = nil,
		_container    = container,
		_playerMarker = playerMarker,
		_playerX = nil, _playerY = nil,
		_edgeLabels   = {},  -- "sectorId:holeIndex:pos" -> Frame
		_vertexLabels = {},  -- vertexId -> Frame
		_gridLabels   = {},  -- "v<x>" | "h<y>" -> Frame, only the currently-visible lines
		_camX = 0, _camY = 0, _zoom = 2,
		_panning = false,
		_panStartMouse = nil, _panStartCam = nil,
		-- Tagged selection, click-precision hierarchy vertex > edge > sector
		-- (see onInputBegan): { kind = "vertex", id }
		--                   | { kind = "edge", sectorId, holeIndex, pos }
		--                   | { kind = "sector", id }
		-- Only vertices drag; edge/sector selection is click-only (property
		-- panel editing, not dragging, is how those get mutated).
		_selection = nil,
		-- Drag state: while _draggingVertexId is set, _redraw uses
		-- _dragPreviewX/Y INSTEAD of the document's stored position for that
		-- one vertex — a pure rendering-time override, no document mutation,
		-- exactly the "cheap wireframe-only ghost preview" the commit
		-- pipeline's safety story depends on (the document only actually
		-- changes on release, via MoveVertex + onCommit).
		_draggingVertexId = nil,
		_dragPreviewX = nil, _dragPreviewY = nil,
		_conns = {},
	}, SectorEditOverlay)

	self:_connectInput()
	return self
end

function SectorEditOverlay:_connectInput()
	local canvas = self._canvas

	local function onInputBegan(input, gameProcessed)
		if gameProcessed or not self._container.Visible then return end
		if input.UserInputType == Enum.UserInputType.MouseButton3 then
			self._panning       = true
			self._panStartMouse = Vector2.new(input.Position.X, input.Position.Y)
			self._panStartCam   = Vector2.new(self._camX, self._camY)
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 and not self._panning and self._doc then
			local cx, cy = screenToCanvas(canvas, input.Position.X, input.Position.Y)
			local wx, wy = SectorEditPicking2D.ScreenToWorld(self._camX, self._camY, self._zoom, cx, cy)
			local tol = PICK_PX / self._zoom
			local vid = SectorEditPicking2D.NearestVertex(self._doc, wx, wy, tol)
			if vid then
				self._selection = { kind = "vertex", id = vid }
				-- Click-and-drag in one motion (standard editor UX) — seed the
				-- ghost preview at the vertex's CURRENT position, not the
				-- click point, so there's no jump before the first move.
				self._draggingVertexId = vid
				self._dragPreviewX, self._dragPreviewY = self._doc:GetVertex(vid)
				return
			end
			local eSectorId, eHoleIndex, ePos = SectorEditPicking2D.NearestEdge(self._doc, wx, wy, tol)
			if eSectorId then
				self._selection = { kind = "edge", sectorId = eSectorId, holeIndex = eHoleIndex, pos = ePos }
				return
			end
			local sid = SectorEditPicking2D.SectorAt(self._doc, wx, wy)
			self._selection = if sid then { kind = "sector", id = sid } else nil
		end
	end

	local function onInputChanged(input, gameProcessed)
		if not self._container.Visible then return end
		if self._draggingVertexId and input.UserInputType == Enum.UserInputType.MouseMovement then
			-- Ghost preview only — no document mutation until release (see
			-- the constructor's note on why this is the drag's whole safety
			-- story: an in-progress drag can never leave the document in a
			-- transiently-invalid state, because it never touches it at all).
			local cx, cy = screenToCanvas(canvas, input.Position.X, input.Position.Y)
			self._dragPreviewX, self._dragPreviewY =
				SectorEditPicking2D.ScreenToWorld(self._camX, self._camY, self._zoom, cx, cy)
		elseif self._panning and input.UserInputType == Enum.UserInputType.MouseMovement then
			-- Screen px -> canvas px (undo the letterbox scale) -> world px
			-- (undo zoom) — dragging the mouse moves the CAMERA opposite the
			-- drag so the content appears to follow the cursor.
			local scale = canvas.AbsoluteSize.X / CANVAS_W
			local dx = (input.Position.X - self._panStartMouse.X) / scale / self._zoom
			local dy = (input.Position.Y - self._panStartMouse.Y) / scale / self._zoom
			self._camX = self._panStartCam.X - dx
			self._camY = self._panStartCam.Y - dy
		elseif input.UserInputType == Enum.UserInputType.MouseWheel then
			if gameProcessed then return end
			local factor = if input.Position.Z > 0 then ZOOM_STEP else 1 / ZOOM_STEP
			self._zoom = math.clamp(self._zoom * factor, ZOOM_MIN, ZOOM_MAX)
		end
	end

	local function onInputEnded(input)
		if input.UserInputType == Enum.UserInputType.MouseButton3 then
			self._panning = false
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 and self._draggingVertexId then
			-- The actual mutation happens exactly here, on release — the
			-- commit pipeline (GameManager.commitDocumentEdit) then
			-- recompiles/rebuilds both views. A commit failure (e.g. the
			-- drag momentarily overlapped another sector) is handled entirely
			-- by that pcall; this side doesn't need to know or react.
			self._doc:MoveVertex(self._draggingVertexId, self._dragPreviewX, self._dragPreviewY)
			self._draggingVertexId = nil
			self._dragPreviewX, self._dragPreviewY = nil, nil
			if self._onCommit then
				self._onCommit()
			end
		end
	end

	table.insert(self._conns, UserInputService.InputBegan:Connect(onInputBegan))
	table.insert(self._conns, UserInputService.InputChanged:Connect(onInputChanged))
	table.insert(self._conns, UserInputService.InputEnded:Connect(onInputEnded))
end

-- Enters editing view: seeds the free camera from wherever the normal
-- player-follow camera currently is (no jarring jump) and starts showing
-- `doc`'s vertices/edges. Safe to call with a different document than last
-- time — the pooled-label cull in _redraw reconciles automatically (any
-- label whose id isn't present in the new document's Vertices()/Sectors()
-- this frame gets destroyed; ids that happen to collide between two
-- different documents just get repositioned, since each id numbers from 1
-- independently per SectorDocument instance and nothing here relies on
-- cross-document identity).
function SectorEditOverlay:Show(doc)
	self._doc = doc
	local camX, camY, zoom = self._topDown:GetCamera()
	self._camX, self._camY, self._zoom = camX, camY, zoom
	self._selection = nil
	self._container.Visible = true
end

function SectorEditOverlay:Hide()
	self._container.Visible = false
	self._panning = false
	self._selection = nil
end

-- Returns the tagged selection (see the constructor's field comment) or nil.
function SectorEditOverlay:GetSelection()
	return self._selection
end

local function edgeKey(sectorId, holeIndex, pos)
	return sectorId .. ":" .. tostring(holeIndex) .. ":" .. pos
end

-- Draws only the grid lines currently inside the viewport (not the whole
-- map) — pooled and culled by key exactly like edges/vertices, so panning
-- creates/destroys lines at the edges instead of maintaining a fixed set.
function SectorEditOverlay:_drawGrid(camX, camY, zoom)
	local step = pickGridStep(zoom)
	local viewW, viewH = CANVAS_W / zoom, CANVAS_H / zoom
	local x0 = math.floor(camX / step) * step
	local y0 = math.floor(camY / step) * step

	local present = {}
	local gx = x0
	while gx <= camX + viewW do
		local key = "v" .. gx
		local label = self._gridLabels[key]
		if not label then
			label = Instance.new("Frame")
			label.Name             = "Grid_" .. key
			label.AnchorPoint      = Vector2.new(0.5, 0)
			label.BorderSizePixel  = 0
			label.BackgroundColor3 = COL_GRID
			label.ZIndex           = 61
			label.Parent           = self._container
			self._gridLabels[key] = label
		end
		label.Size     = scaleSize(1, CANVAS_H)
		label.Position = scalePos((gx - camX) * zoom, 0)
		present[key] = true
		gx += step
	end
	local gy = y0
	while gy <= camY + viewH do
		local key = "h" .. gy
		local label = self._gridLabels[key]
		if not label then
			label = Instance.new("Frame")
			label.Name             = "Grid_" .. key
			label.AnchorPoint      = Vector2.new(0, 0.5)
			label.BorderSizePixel  = 0
			label.BackgroundColor3 = COL_GRID
			label.ZIndex           = 61
			label.Parent           = self._container
			self._gridLabels[key] = label
		end
		label.Size     = scaleSize(CANVAS_W, 1)
		label.Position = scalePos(0, (gy - camY) * zoom)
		present[key] = true
		gy += step
	end
	for key, label in pairs(self._gridLabels) do
		if not present[key] then
			label:Destroy()
			self._gridLabels[key] = nil
		end
	end
end

function SectorEditOverlay:_redraw()
	local doc = self._doc
	local camX, camY, zoom = self._camX, self._camY, self._zoom
	self:_drawGrid(camX, camY, zoom)
	if self._playerX then
		local sx, sy = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, self._playerX, self._playerY)
		self._playerMarker.Position = scalePos(sx, sy)
		self._playerMarker.Visible = true
	else
		self._playerMarker.Visible = false
	end

	local vertices = doc:Vertices()
	local draggingId = self._draggingVertexId

	-- The dragged vertex's SCREEN position comes from the live ghost preview,
	-- not the document (which hasn't changed yet) — every other vertex reads
	-- straight from the document as usual.
	local function vertexPos(id)
		if id == draggingId then
			return self._dragPreviewX, self._dragPreviewY
		end
		local v = vertices[id]
		return v.x, v.y
	end

	-- Edges: one thin rotated Frame per edge, spanning its two endpoints in
	-- canvas space (standard Roblox line-drawing technique — a Frame sized
	-- (length, thickness), anchored at its center, rotated to match).
	local edgePresent = {}
	local function drawLoop(sectorId, loop, holeIndex)
		local n = #loop
		for i = 1, n do
			local v1x, v1y = vertexPos(loop[i])
			local v2x, v2y = vertexPos(loop[i % n + 1])
			local sx1, sy1 = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, v1x, v1y)
			local sx2, sy2 = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, v2x, v2y)
			local dx, dy = sx2 - sx1, sy2 - sy1
			local len = math.sqrt(dx * dx + dy * dy)
			local key = edgeKey(sectorId, holeIndex, i)
			local label = self._edgeLabels[key]
			if not label then
				label = Instance.new("Frame")
				label.Name            = "Edge_" .. key
				label.AnchorPoint      = Vector2.new(0.5, 0.5)
				label.BorderSizePixel  = 0
				label.BackgroundColor3 = COL_EDGE
				label.ZIndex           = 66
				label.Parent           = self._container
				self._edgeLabels[key] = label
			end
			label.Size     = scaleSize(len, 1)
			label.Position = scalePos((sx1 + sx2) / 2, (sy1 + sy2) / 2)
			label.Rotation = math.deg(math.atan2(dy, dx))
			local sel = self._selection
			label.BackgroundColor3 = if sel and sel.kind == "edge" and sel.sectorId == sectorId
					and sel.holeIndex == holeIndex and sel.pos == i
				then COL_EDGE_SEL else COL_EDGE
			edgePresent[key] = true
		end
	end
	for sectorId, sec in pairs(doc:Sectors()) do
		drawLoop(sectorId, sec.loop, nil)
		if sec.holes then
			for hi, hloop in ipairs(sec.holes) do
				drawLoop(sectorId, hloop, hi)
			end
		end
	end
	for key, label in pairs(self._edgeLabels) do
		if not edgePresent[key] then
			label:Destroy()
			self._edgeLabels[key] = nil
		end
	end

	-- Vertices: one small square Frame per vertex, tinted if selected.
	local vertexPresent = {}
	for id in pairs(vertices) do
		local vx, vy = vertexPos(id)
		local sx, sy = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, vx, vy)
		local label = self._vertexLabels[id]
		if not label then
			label = Instance.new("Frame")
			label.Name           = "Vertex_" .. id
			label.AnchorPoint     = Vector2.new(0.5, 0.5)
			label.Size            = scaleSize(VERTEX_PX, VERTEX_PX)
			label.BorderSizePixel = 0
			label.ZIndex          = 67
			label.Parent          = self._container
			self._vertexLabels[id] = label
		end
		label.Position         = scalePos(sx, sy)
		local sel = self._selection
		label.BackgroundColor3 = if sel and sel.kind == "vertex" and sel.id == id
			then COL_VERTEX_SEL else COL_VERTEX
		vertexPresent[id] = true
	end
	for id, label in pairs(self._vertexLabels) do
		if not vertexPresent[id] then
			label:Destroy()
			self._vertexLabels[id] = nil
		end
	end
end

-- Per-frame: redraw the self-contained view (background/grid/vertices/edges/
-- player marker). px/py (optional, world px) position the "you are here"
-- marker — pass nothing to hide it. Called from the "editing" state's
-- onUpdate — no-ops before the first Show().
function SectorEditOverlay:Update(dt, px, py)
	if not self._doc then return end
	self._playerX, self._playerY = px, py
	self:_redraw()
end

function SectorEditOverlay:Destroy()
	for _, conn in ipairs(self._conns) do
		conn:Disconnect()
	end
	self._container:Destroy()
end

return SectorEditOverlay
