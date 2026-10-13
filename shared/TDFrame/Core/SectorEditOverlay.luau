-- SectorEditOverlay: top-down level-editor camera + vector overlay + vertex
-- picking UI. Owns the free pan/zoom editor camera (WASD or middle-mouse-
-- drag to pan, wheel to zoom) and renders a SELF-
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
local SectorEditDefaults = require(script.Parent.SectorEditDefaults)
local Tileset = require(script.Parent.Tileset)
local RenderSettings = require(script.Parent.Parent.Config.RenderSettings)

local SectorEditOverlay = {}
SectorEditOverlay.__index = SectorEditOverlay

local CANVAS_W, CANVAS_H = 960, 540  -- matches Renderer's canvas coordinate space
local ZOOM_MIN, ZOOM_MAX = 0.25, 8
-- WASD camera pan, canvas px/sec at zoom=1 (scaled by /zoom same as
-- drag-pan below, so it covers roughly the same fraction of the view
-- per second regardless of zoom level).
local KEY_PAN_SPEED = 500
local ZOOM_STEP = 1.15  -- multiplicative per wheel notch
local VERTEX_PX = 9     -- handle square size, canvas px (UI size, not world-scaled)
local ENTITY_PX = 9     -- flat-entity icon size, canvas px — same as VERTEX_PX so they read consistently
local PICK_PX   = 14    -- click tolerance, canvas px

local COL_BG         = Color3.fromRGB(18, 18, 20)
local COL_GRID       = Color3.fromRGB(45, 45, 52)
local COL_VERTEX     = Color3.fromRGB(70, 230, 110)
local COL_VERTEX_SEL = Color3.fromRGB(255, 210, 90)
local COL_EDGE       = Color3.fromRGB(235, 235, 235)
local COL_EDGE_SEL   = Color3.fromRGB(255, 210, 90)
local COL_PLAYER     = Color3.fromRGB(90, 160, 255)
local COL_SEL        = Color3.fromRGB(255, 210, 90)  -- shared selection highlight for entity icons
-- Stand-in for the sector floor beneath a painted cell. This overlay renders no
-- floors at all (it is a schematic view over a black background), so a tile
-- with a transparent margin would otherwise read as a hole; in game that margin
-- shows the sector's floorTex. Mid-gray rather than a sampled colour on
-- purpose: it must read as "floor is here" without competing with the tile art
-- or implying a specific texture.
local COL_TILE_BASE  = Color3.fromRGB(88, 88, 94)

local TOPDOWN_RESAMPLE = if RenderSettings.topDownPixelated
	then Enum.ResamplerMode.Pixelated
	else Enum.ResamplerMode.Default

-- Per-kind SectorDocument setter used to commit a drag-release move — all
-- take (id, { x = , y = }), so onInputEnded's entity-drag branch can call
-- through this table instead of a per-kind if/elseif chain.
local ENTITY_SETTER = {
	object       = "SetObject",
	emitter      = "SetEmitter",
	interactable = "SetInteractable",
	exit         = "SetExit",
	decal        = "SetDecal",
	sound        = "SetSound",
	camcue       = "SetCamCue",
}

-- Per-kind getter, mirroring ENTITY_SETTER — used to seed a drag's ghost
-- preview (single or group) at the entity's CURRENT position without a
-- per-kind if/elseif chain.
local ENTITY_GETTER = {
	object       = "GetObject",
	emitter      = "GetEmitter",
	interactable = "GetInteractable",
	exit         = "GetExit",
	decal        = "GetDecal",
	sound        = "GetSound",
	camcue       = "GetCamCue",
}

-- Per-kind adder, mirroring ENTITY_SETTER/ENTITY_GETTER — used by Paste to
-- create a new entity from a cloned clipboard record without a per-kind
-- if/elseif chain.
local ENTITY_ADDER = {
	object       = "AddObject",
	emitter      = "AddEmitter",
	interactable = "AddInteractable",
	exit         = "AddExit",
	decal        = "AddDecal",
	sound        = "AddSound",
	camcue       = "AddCamCue",
}

-- Per-kind base color for flat-entity icons (object/emitter/interactable/exit/decal/sound/camcue).
local ENTITY_COLORS = {
	object       = Color3.fromRGB(80, 220, 230),   -- cyan
	emitter      = Color3.fromRGB(255, 170, 60),    -- warm orange, matches its light intent
	interactable = Color3.fromRGB(230, 90, 220),    -- magenta
	exit         = Color3.fromRGB(230, 70, 70),     -- red
	decal        = Color3.fromRGB(150, 150, 150),   -- gray
	sound        = Color3.fromRGB(140, 120, 255),   -- violet
	camcue       = Color3.fromRGB(90, 255, 160),    -- mint green, distinct from all six
}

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
		_entityLabels = {},  -- "kind:id" -> Frame (objects/emitters/interactables/exits/floor-ceiling decals)
		_gridLabels   = {},  -- "v<x>" | "h<y>" -> Frame, only the currently-visible lines
		_camX = 0, _camY = 0, _zoom = 2,
		_panning = false,
		_panStartMouse = nil, _panStartCam = nil,
		-- Raw screen-space mouse position, updated on every InputChanged
		-- MouseMovement event — the SAME source clicks/drags already read
		-- via input.Position, kept current here so _mouseWorldPos() (used by
		-- the instant-creation/split keybinds, which have no click of their
		-- own to read a position from) can use it too, instead of
		-- UserInputService:GetMouseLocation(). GetMouseLocation() does not
		-- reliably agree with input.Position's coordinate space — that
		-- mismatch is what placed items/splits offset from the actual
		-- cursor. Placeholder (0,0) until the first real MouseMovement
		-- event arrives, which happens effectively immediately in practice.
		_lastMouseX = 0, _lastMouseY = 0,
		-- Grid-snap quality-of-life setting (world px) — 0 means off (free
		-- placement, this engine's original behavior). Persists across
		-- Show()/Hide() (it's an editor preference, not per-session selection
		-- state, so it deliberately is NOT reset alongside _selection/_drawKind
		-- below). Defaults to BASE_GRID (16, one tile) to match "snap to the
		-- tile grid" out of the box; GameManager's Grid textbox reads/writes
		-- this via GetGridSize/SetGridSize.
		_gridSize = BASE_GRID,
		-- Copy/paste clipboard (single-item only — no multi-select-aware
		-- clipboard). Persists across Show()/Hide(), like _gridSize — an
		-- editor session preference, not per-drawing-session state. One of:
		--   { kind = "entity", entityKind, record }
		--   { kind = "sector", def, outerPoints, holePoints, anchorX, anchorY }
		--   { kind = "hole", points, anchorX, anchorY }
		-- See Copy()/_copySelection's own header for how each is built and
		-- Paste()/_pasteClipboard's for how each is placed at the cursor.
		_clipboard = nil,
		-- Tagged selection — an ARRAY of 0+ entries (empty = nothing selected,
		-- replacing the old bare nil). A plain click still replaces the whole
		-- array with 0 or 1 items via the SAME precision hierarchy as always
		-- (entity > vertex > edge > sector, see _pickPrecise): { kind =
		-- "vertex", id } | { kind = "edge", sectorId, holeIndex, pos } |
		-- { kind = "sector", id } | { kind = "object"|"emitter"|
		-- "interactable"|"exit"|"decal", id }. Shift+click can ADD more than
		-- one entry (see onInputBegan) — when it does, an edge/sector pick is
		-- PROMOTED to a new { kind = "loop", sectorId, holeIndex } entry
		-- (holeIndex nil = outer loop) meaning "every vertex in this whole
		-- loop, as one movable unit" — this is what lets a whole pillar/room
		-- be grabbed and group-dragged with a single shift+click on its wall,
		-- instead of shift-clicking every corner individually. `loop` only
		-- ever arises from shift+click; a PLAIN click never produces one, so
		-- the property panel's existing sector/edge field-editing behavior is
		-- completely unaffected. Use _setSelection/_singleSelection below
		-- rather than reading/writing this array directly at most call sites.
		_selection = {},
		-- Group-drag state (Shift+click multi-select's move gesture): nil, or
		-- { originWX, originWY, vertices = {[vid]={x,y}},
		--   entities = {["kind:id"]={kind,id,x,y}}, dx, dy } — captured once
		-- at drag-start (_beginGroupDrag) from every vertex/loop/entity entry
		-- in _selection, de-duplicated by id. dx/dy (grid-snapped ONCE, not
		-- per-member, so the group's relative layout is preserved) update
		-- every onInputChanged frame; the actual MoveVertex/Set* calls (one
		-- per member, ONE onCommit total) happen on release. Ghost-preview-
		-- only until then, same safety story single-vertex/entity drag uses.
		_groupDrag = nil,
		-- Drag state: while _draggingVertexId is set, _redraw uses
		-- _dragPreviewX/Y INSTEAD of the document's stored position for that
		-- one vertex — a pure rendering-time override, no document mutation,
		-- exactly the "cheap wireframe-only ghost preview" the commit
		-- pipeline's safety story depends on (the document only actually
		-- changes on release, via MoveVertex + onCommit).
		_draggingVertexId = nil,
		-- Drag state for a picked point entity (object/emitter/interactable/
		-- exit/floor-decal) — { kind, id } or nil. Shares _dragPreviewX/Y with
		-- vertex dragging above since only one drag is ever active at a time
		-- (picking a new thing always replaces the old selection first).
		_draggingEntity = nil,
		_dragPreviewX = nil, _dragPreviewY = nil,
		-- Draw mode (level-editor creation tooling, 2-D only — a multi-click
		-- polygon-authoring UX doesn't make sense against FP's locked/
		-- crosshair camera). _drawKind is nil | "sector" | "hole" | "room" —
		-- "sector" draws a free-standing room (V), "hole" carves a solid
		-- pillar/void into an existing sector (H), "room" carves the same
		-- kind of hole but ALSO authors a paired sector over the identical
		-- points (R) — a room-within-a-room, independently selectable/
		-- editable (its own floorZ/ceilZ/textures via the normal sector
		-- property panel), which is what makes pits and short walls possible
		-- (a bare "hole" has no interior of its own to edit — see
		-- _toggleDrawRoom's header). All three share this same point-
		-- collection state and ghost-preview rendering, differing only in
		-- their closing logic (_toggleDrawSector / _toggleDrawHole /
		-- _toggleDrawRoom). While _drawKind is set, MouseButton1 clicks
		-- append a world point instead of running the normal entity/vertex/
		-- edge/sector selection hierarchy; no document mutation happens
		-- until the loop is closed (V/H/R again with >=3 points) — same
		-- "ghost preview only" safety story vertex-dragging already uses.
		_drawKind = nil,
		_drawPoints = {},    -- array of {x, y} world points, in click order
		_drawInherit = nil,  -- sector record captured at draw-start, for default inheritance (sector mode only)
		_drawPointLabels = {},  -- point index -> Frame
		_drawEdgeLabels = {},   -- segment index (or "rubber") -> Frame
		-- Surface Paint mode. While _paintMode is set, MouseButton1 paints a
		-- floor cell instead of running the selection hierarchy — the same
		-- "a mode reinterprets the click" shape _drawKind already uses, and for
		-- the same reason: painting and picking both want a plain left click,
		-- so one of them has to yield while the other is active.
		_paintMode = false,
		_paintSet = nil,    -- Config/Tilesets.luau KEY
		_paintTile = nil,   -- key into that tileset's `tiles`
		-- Which surface the brush writes to: "floor" | "ceiling" | "wall". One
		-- brush with a layer switch rather than three modes, because everything
		-- else about painting — the tile, the stroke, the commit batching, the
		-- eyedropper — is identical across layers, and three parallel modes
		-- would triple the state that has to stay consistent.
		--
		-- Ceilings paint in BOTH views: a ceiling covers exactly the same map
		-- polygon as its sector's floor, so a 2-D click resolves a cell on it
		-- identically — the overlay just swaps which layer it draws (_drawTiles)
		-- so you can see what you are painting.
		--
		-- Walls are FIRST-PERSON ONLY. A wall has no map-plane area at all — it
		-- is a line in plan view, and two walls can occupy the same (x, y) at
		-- different heights — so there is no cell for a 2-D click to land on.
		-- 2-D clicks on that layer are no-ops with the hover hidden, and the
		-- banner says why rather than leaving it to look broken.
		_paintLayer = "floor",
		-- Clip-to-sector off: cells render WHOLE and may be painted over open
		-- void, for detail that is supposed to hang past a boundary. See
		-- SetPaintUnclipped. Off by default, so every map painted before this
		-- existed keeps its cut-at-the-wall look exactly.
		_paintUnclipped = false,
		-- rot/flip are carried through to PaintFloorTile and serialize
		-- correctly, but nothing RENDERS them until the first-person atlas-UV
		-- stage lands. No palette control is exposed for them yet on purpose:
		-- a button whose effect is invisible reads as a bug, not a feature.
		_paintRot = 0, _paintFlipX = false, _paintFlipY = false,
		-- Live brush stroke: nil, or { erase = bool, changed = bool }. A stroke
		-- mutates the document cell-by-cell as the mouse moves but fires
		-- onCommit exactly ONCE on release — commitDocumentEdit recompiles the
		-- map, rebuilds both views and re-rasterizes the whole top-down image,
		-- so committing per cell would rebuild the world dozens of times for a
		-- single drag. This mirrors the release-time-commit discipline vertex
		-- and group drags already use, with one difference worth knowing: those
		-- keep a ghost preview and touch the document only at the end, while a
		-- paint stroke writes as it goes (cells are independent, so a partial
		-- stroke is always a valid document — there is no transiently-invalid
		-- state to protect against).
		_paintStroke = nil,
		_paintHover = nil,   -- Frame: brush preview, created lazily
		_onEyedrop = nil,    -- fn(setName, tileKey) — lets the palette follow Alt+click
		-- Painted-cell visuals: pooled ImageLabels keyed "sectorId:cx:cy", at
		-- ZIndex 62 — above the grid (61), below edges (66) and vertices (67),
		-- so geometry handles always stay grabbable over the art.
		--
		-- Unlike edges/vertices/grid (rebuilt every frame in _redraw), these are
		-- DIRTY-FLAGGED: a map can hold thousands of painted cells, and
		-- repositioning that many Frames at 60 Hz for a stationary camera is
		-- pure waste. _tileGen bumps on every paint/erase; _tileDrawKey records
		-- the camera+generation the current labels were built for, and the whole
		-- pass is skipped while it still matches.
		_tileLabels = {},
		_tileBgLabels = {},  -- pooled per-cell background preview labels, see _drawTiles
		_tileGen = 0,
		_tileDrawKey = nil,
		_conns = {},
	}, SectorEditOverlay)

	self:_connectInput()
	return self
end

-- The single place this overlay hands a finished edit to GameManager's
-- commitDocumentEdit. Every mutation path funnels through here so the painted-
-- cell layer's dirty flag can be bumped in ONE place rather than at each of the
-- eleven call sites: a vertex drag or a sector deletion changes which cells are
-- orphaned, so the tile visuals must be recomputed after any commit, not just
-- after painting. Safe to call when no callback was supplied.
function SectorEditOverlay:_commitDoc()
	self._tileGen += 1
	if self._onCommit then
		self._onCommit()
	end
end

-- ============================================================
-- Surface Paint mode
-- ============================================================

-- Entering paint mode clears the selection: painting and selecting both claim
-- MouseButton1, and leaving a live selection behind would let Delete or the
-- property panel act on something the creator can no longer see highlighted.
function SectorEditOverlay:SetPaintMode(on: boolean)
	self._paintMode = on and true or false
	self._paintStroke = nil
	if self._paintMode then
		self._selection = {}
		self:_cancelDraw()
	elseif self._paintHover then
		self._paintHover.Visible = false
	end
end

function SectorEditOverlay:GetPaintMode(): boolean
	return self._paintMode
end

-- Called by the palette when a tile is picked. rot/flip are accepted now so the
-- document/serialization path is exercised end-to-end from the start, even
-- though nothing renders them until the FP atlas stage.
function SectorEditOverlay:SetPaintTile(setName: string?, tileKey: string?, rot: number?, flipX: boolean?, flipY: boolean?)
	self._paintSet, self._paintTile = setName, tileKey
	self._paintRot = rot or 0
	self._paintFlipX, self._paintFlipY = flipX or false, flipY or false
end

function SectorEditOverlay:GetPaintTile(): (string?, string?)
	return self._paintSet, self._paintTile
end

-- layer: "floor" | "ceiling" | "wall" | "floorbg" | "wallbg". Bumps the
-- painted-cell generation because the 2-D overlay draws whichever FLAT
-- layer is active — switching to ceilings has to swap the visible art, not
-- leave the floor's showing. "floorbg"/"wallbg" paint the tile BEHIND an
-- existing floor/wall cell's own tile (see SectorDocument:
-- PaintFloorBackground/PaintWallBackground) — each shares its foreground's
-- own cell grid and the same brush state as every other layer, just routes
-- to a different write target; see _paintCell/_paintWallCell/_eyedropCell/
-- EyedropWallAt below.
local PAINT_LAYERS = { floor = true, ceiling = true, wall = true, floorbg = true, wallbg = true }

function SectorEditOverlay:SetPaintLayer(layer: string)
	if not PAINT_LAYERS[layer] or layer == self._paintLayer then return end
	self._paintLayer = layer
	self._paintStroke = nil
	self._tileGen += 1
end

function SectorEditOverlay:GetPaintLayer(): string
	return self._paintLayer
end

-- Cycles floor -> ceiling -> wall -> floorbg -> wallbg -> floor. The
-- keybind's whole implementation, kept here so the order is defined once
-- rather than in the key handler.
function SectorEditOverlay:CyclePaintLayer(): string
	local order = { floor = "ceiling", ceiling = "wall", wall = "floorbg", floorbg = "wallbg", wallbg = "floor" }
	self:SetPaintLayer(order[self._paintLayer] or "floor")
	return self._paintLayer
end

-- fn(setName, tileKey) — fired when Alt+click eyedrops a cell, so the palette
-- can move its highlight to match.
function SectorEditOverlay:SetEyedropCallback(fn)
	self._onEyedrop = fn
end

-- Whether the brush paints cells that render WHOLE instead of being cut to
-- their sector's polygon — and, with it, whether the brush can reach cells that
-- lie outside every sector. See SectorDocument:PaintSurfaceTile's `unclipped`
-- note for what the flag means to the renderers.
--
-- Sticky for the whole editing session, not per stroke: turning it on is a
-- decision about the KIND of work being done (decoration rather than flooring),
-- and having to re-arm it every drag would make detail passes miserable.
function SectorEditOverlay:SetPaintUnclipped(on: boolean)
	local v = on and true or false
	if v == self._paintUnclipped then return end
	self._paintUnclipped = v
	self._tileGen += 1  -- the hover and the void-cell affordance both change
end

function SectorEditOverlay:GetPaintUnclipped(): boolean
	return self._paintUnclipped
end

function SectorEditOverlay:TogglePaintUnclipped(): boolean
	self:SetPaintUnclipped(not self._paintUnclipped)
	return self._paintUnclipped
end

-- Resolves a world point to (sectorId, cx, cy, set, outside) for the ACTIVE
-- tileset, or nil when there is no tileset/document to resolve against.
--
-- Ownership is decided by the cell's CENTER, not by the clicked point: a click
-- near a sector's edge would otherwise assign the cell to whichever sector the
-- cursor happened to be a pixel inside, and the same cell could flip owners
-- between two strokes. The center is stable for the whole cell, so a cell has
-- exactly one owner no matter where inside it you click.
--
-- A center over open void still resolves — to the NEAREST sector, with
-- `outside` true. That sector supplies the height and light an unclipped cell
-- is drawn at; it is not a shape to cut the cell to. Resolution happens whether
-- or not the unclipped brush is armed, deliberately: `_paintCell` refuses to
-- CREATE an out-of-bounds cell unless it is, but ERASING one must work
-- regardless, or art painted during a detail pass becomes unerasable the moment
-- the toggle goes back off.
function SectorEditOverlay:_cellAt(wx: number, wy: number)
	-- Guarded rather than assumed: this runs from the FP per-frame stroke as
	-- well as from 2-D clicks, and a throw here would take down the whole
	-- "editing" onUpdate every frame, not just the paint.
	if not self._doc then return nil end
	local set = Tileset.Get(self._paintSet)
	if not set then return nil end
	local cx, cy = Tileset.WorldToCell(set, wx, wy)
	local ccx, ccy = Tileset.CellCenter(set, cx, cy)
	local sectorId = SectorEditPicking2D.SectorAt(self._doc, ccx, ccy)
	if sectorId then
		return sectorId, cx, cy, set, false
	end
	local anchor = SectorEditPicking2D.AnchorSectorAt(self._doc, ccx, ccy)
	if not anchor then return nil end
	return anchor, cx, cy, set, true
end

-- True when `cur` already holds exactly what the brush would write. Repainting
-- an identical cell is a no-op for the document, so dragging back and forth over
-- one cell doesn't mark the stroke dirty and force a pointless rebuild on
-- release.
function SectorEditOverlay:_tileUnchanged(cur): boolean
	return cur ~= nil
		and cur.set == self._paintSet and cur.tile == self._paintTile
		and (cur.rot or 0) == self._paintRot
		and (cur.flipX or false) == self._paintFlipX
		and (cur.flipY or false) == self._paintFlipY
		-- Included so re-painting an existing cell with the clip toggle FLIPPED
		-- actually takes. Without it, dragging the unclipped brush across
		-- already-painted flooring would silently do nothing — which reads as
		-- the toggle being broken.
		and (cur.unclipped or false) == self._paintUnclipped
end

-- _tileUnchanged's counterpart for a background layer ("floorbg"/"wallbg")
-- — `cur` here is a cell's OWN `.bg` sub-table (or nil), not the cell record
-- itself, since a background has no `unclipped` concept of its own to
-- compare.
function SectorEditOverlay:_bgUnchanged(cur): boolean
	return cur ~= nil
		and cur.set == self._paintSet and cur.tile == self._paintTile
		and (cur.rot or 0) == self._paintRot
		and (cur.flipX or false) == self._paintFlipX
		and (cur.flipY or false) == self._paintFlipY
end

function SectorEditOverlay:_brushDef()
	return {
		set = self._paintSet, tile = self._paintTile,
		rot = self._paintRot, flipX = self._paintFlipX, flipY = self._paintFlipY,
		unclipped = self._paintUnclipped,
	}
end

-- Paints or erases one FLAT cell (floor or ceiling, per the active layer).
-- Returns true when the document actually changed — a stroke that changed
-- nothing skips its commit entirely.
function SectorEditOverlay:_paintCell(wx: number, wy: number, erase: boolean): boolean
	local layer = self._paintLayer
	if layer == "floorbg" then
		-- Always addresses the FLOOR cell grid — a background rides behind
		-- a floor cell's own tile, there is no separate cx/cy space for it.
		-- `outside` doesn't matter here the way it does for "floor" below:
		-- requiring an existing foreground cell (checked via GetSurfaceTile)
		-- is a strictly stronger gate that already covers both the clipped
		-- and unclipped cases.
		local sectorId, cx, cy = self:_cellAt(wx, wy)
		if not sectorId then return false end
		if erase then
			local removed = self._doc:EraseFloorBackground(sectorId, cx, cy)
			if removed then self._tileGen += 1 end
			return removed
		end
		if not self._paintTile then return false end
		local cur = self._doc:GetSurfaceTile("floor", sectorId, cx, cy)
		if not cur then return false end  -- no foreground tile to back yet
		if self:_bgUnchanged(cur.bg) then return false end
		local ok = self._doc:PaintFloorBackground(sectorId, cx, cy, self:_brushDef())
		if ok then self._tileGen += 1 end
		return ok
	end
	if layer ~= "floor" and layer ~= "ceiling" then return false end
	local sectorId, cx, cy, _, outside = self:_cellAt(wx, wy)
	if not sectorId then return false end
	if erase then
		local removed = self._doc:EraseSurfaceTile(layer, sectorId, cx, cy)
		-- Bumped mid-stroke, not just at the release commit, so cells appear
		-- and disappear under the brush as you drag rather than all at once
		-- when the mouse comes up.
		if removed then self._tileGen += 1 end
		return removed
	end
	if not self._paintTile then return false end
	-- A cell over open void only exists as an unclipped one — a clipped cell
	-- there would be cut to a sector that does not cover it and render nothing
	-- at all, which is a confusing way to spend a click.
	if outside and not self._paintUnclipped then return false end
	if self:_tileUnchanged(self._doc:GetSurfaceTile(layer, sectorId, cx, cy)) then
		return false
	end
	self._doc:PaintSurfaceTile(layer, sectorId, cx, cy, self:_brushDef())
	self._tileGen += 1
	return true
end

-- Resolves a first-person wall hit to the cell address it lands on:
-- (sectorId, holeIndex, edgePos, part, cu, cv), or nil when the point is not on
-- a paintable wall surface.
--
-- `sectorId` is supplied by the caller rather than derived here: which of a
-- shared boundary's two faces you are looking at is a question about the
-- CAMERA, not about the hit point (both faces occupy the same x, y), and only
-- GameManager holds the camera. Once the sector is fixed,
-- NearestEdgeOfSector has exactly one answer — see its header on why the
-- unqualified NearestEdge does not.
--
-- `part` comes from where the hit height falls relative to the neighbour's
-- floor and ceiling, restating SectorGeometry.Build's own quad rules against
-- the live document. A hit in the portal OPENING between a lower and an upper
-- step is on no surface at all and resolves to nil rather than guessing a
-- neighbouring part.
local WALL_PICK_PX = 12  -- matches the FP click-select handler's edge tolerance

function SectorEditOverlay:_wallCellAt(wx: number, wy: number, wz: number, sectorId: number)
	if not self._doc then return nil end
	local set = Tileset.Get(self._paintSet)
	if not set then return nil end
	local sec = self._doc:GetSector(sectorId)
	if not sec then return nil end
	local holeIndex, edgePos = SectorEditPicking2D.NearestEdgeOfSector(
		self._doc, sectorId, wx, wy, WALL_PICK_PX)
	if not edgePos then return nil end

	local part
	local nb = SectorEditPicking2D.NeighborAcrossEdge(self._doc, sectorId, holeIndex, edgePos)
	if not nb then
		part = "mid"
	else
		local other = self._doc:GetSector(nb)
		local lo0, lo1 = math.min(sec.floorZ, other.floorZ), math.max(sec.floorZ, other.floorZ)
		local up0, up1 = math.min(sec.ceilZ, other.ceilZ), math.max(sec.ceilZ, other.ceilZ)
		if lo1 > lo0 and wz >= lo0 and wz <= lo1 then
			part = "lower"
		elseif up1 > up0 and wz >= up0 and wz <= up1 then
			part = "upper"
		else
			return nil
		end
	end

	local cw, ch = Tileset.CellSize(set)
	local u = SectorEditPicking2D.EdgeProjection(self._doc, sectorId, holeIndex, edgePos, wx, wy)
	return sectorId, holeIndex, edgePos, part,
		math.floor(u / cw), math.floor((wz - sec.floorZ) / ch)
end

function SectorEditOverlay:_paintWallCell(wx: number, wy: number, wz: number, sectorId: number, erase: boolean): boolean
	local sid, holeIndex, edgePos, part, cu, cv = self:_wallCellAt(wx, wy, wz, sectorId)
	if not sid then return false end
	if self._paintLayer == "wallbg" then
		-- Mirrors _paintCell's "floorbg" branch exactly, wall-addressed:
		-- requires an existing foreground wall tile to back — a background
		-- with nothing in front of it isn't the use case this exists for.
		if erase then
			local removed = self._doc:EraseWallBackground(sid, holeIndex, edgePos, part, cu, cv)
			if removed then self._tileGen += 1 end
			return removed
		end
		if not self._paintTile then return false end
		local cur = self._doc:GetWallTile(sid, holeIndex, edgePos, part, cu, cv)
		if not cur then return false end  -- no foreground tile to back yet
		if self:_bgUnchanged(cur.bg) then return false end
		local ok = self._doc:PaintWallBackground(sid, holeIndex, edgePos, part, cu, cv, self:_brushDef())
		if ok then self._tileGen += 1 end
		return ok
	end
	if erase then
		local removed = self._doc:EraseWallTile(sid, holeIndex, edgePos, part, cu, cv)
		if removed then self._tileGen += 1 end
		return removed
	end
	if not self._paintTile then return false end
	if self:_tileUnchanged(self._doc:GetWallTile(sid, holeIndex, edgePos, part, cu, cv)) then
		return false
	end
	self._doc:PaintWallTile(sid, holeIndex, edgePos, part, cu, cv, self:_brushDef())
	self._tileGen += 1
	return true
end

-- ---- Public stroke API, view-agnostic ----
-- The 2-D overlay drives these from its own mouse handlers; first-person
-- editing drives the SAME four from GameManager against the crosshair hit
-- (lastFpHit). Deliberately one implementation rather than a parallel FP copy:
-- the paint rules that matter — cell ownership by center, no-op detection,
-- one commit per stroke — are exactly the ones that would silently drift apart
-- if each view grew its own.
--
-- These do NOT depend on the overlay's container being visible, which is what
-- lets them work in FP where the overlay is hidden.
function SectorEditOverlay:BeginPaintStroke(erase: boolean?)
	self._paintStroke = { erase = erase and true or false, changed = false }
end

function SectorEditOverlay:PaintStrokeAt(wx: number, wy: number)
	local stroke = self._paintStroke
	if not stroke then return end
	if self:_paintCell(wx, wy, stroke.erase) then
		stroke.changed = true
	end
end

-- The wall-layer stroke advance. Separate from PaintStrokeAt rather than
-- overloaded onto it because a wall cell needs strictly more than a map point:
-- the hit HEIGHT (which of the linedef's quads, and how far up it) and the
-- sector whose face is being looked at. Everything downstream of the address —
-- no-op detection, the generation bump, one commit per stroke — is the same
-- code as every other layer.
function SectorEditOverlay:PaintWallStrokeAt(wx: number, wy: number, wz: number, sectorId: number)
	local stroke = self._paintStroke
	if not stroke then return end
	if self:_paintWallCell(wx, wy, wz, sectorId, stroke.erase) then
		stroke.changed = true
	end
end

-- Commits ONCE for the whole stroke, and not at all if nothing changed (a drag
-- across void, or erasing already-empty cells). This is the mitigation for the
-- single biggest cost in the painting path: commitDocumentEdit recompiles the
-- map, re-rasterizes the whole top-down image and rebuilds the 3-D world.
function SectorEditOverlay:EndPaintStroke()
	local stroke = self._paintStroke
	if not stroke then return end
	self._paintStroke = nil
	if stroke.changed then
		self:_commitDoc()
	end
end

function SectorEditOverlay:IsPaintStrokeActive(): boolean
	return self._paintStroke ~= nil
end

function SectorEditOverlay:EyedropAt(wx: number, wy: number)
	self:_eyedropCell(wx, wy)
end

function SectorEditOverlay:EyedropWallAt(wx: number, wy: number, wz: number, sectorId: number)
	local sid, holeIndex, edgePos, part, cu, cv = self:_wallCellAt(wx, wy, wz, sectorId)
	if not sid then return end
	if self._paintLayer == "wallbg" then
		local cur = self._doc:GetWallTile(sid, holeIndex, edgePos, part, cu, cv)
		self:_adoptTile(cur and cur.bg)
		return
	end
	self:_adoptTile(self._doc:GetWallTile(sid, holeIndex, edgePos, part, cu, cv))
end

-- Alt+click: adopt whatever is already painted under the cursor, on the active
-- flat layer.
function SectorEditOverlay:_eyedropCell(wx: number, wy: number)
	local layer = self._paintLayer
	if layer == "floorbg" then
		local sectorId, cx, cy = self:_cellAt(wx, wy)
		if not sectorId then return end
		local cur = self._doc:GetSurfaceTile("floor", sectorId, cx, cy)
		self:_adoptTile(cur and cur.bg)
		return
	end
	if layer ~= "floor" and layer ~= "ceiling" then return end
	local sectorId, cx, cy = self:_cellAt(wx, wy)
	if not sectorId then return end
	self:_adoptTile(self._doc:GetSurfaceTile(layer, sectorId, cx, cy))
end

-- A cell painted against a sheet PIECE (before its full-sheet entry existed)
-- is adopted as the matching sheet cell, so the brush and the palette land on
-- the sheet view rather than a piece the palette no longer lists.
function SectorEditOverlay:_adoptTile(rec)
	if not rec then return end
	local setName, tileKey = Tileset.ToSheetKey(rec.set, rec.tile)
	self:SetPaintTile(setName, tileKey, rec.rot, rec.flipX, rec.flipY)
	if self._onEyedrop then
		self._onEyedrop(setName, tileKey)
	end
end

function SectorEditOverlay:_connectInput()
	local canvas = self._canvas

	local function onInputBegan(input, gameProcessed)
		--if input.UserInputType == Enum.UserInputType.Keyboard then
			-- Temporary diagnostic (2026-07): O/I placed nothing, and didn't
			-- even reach _createAtMouse's own print. Root cause found:
			-- Roblox's default camera scripts bind O/I to zoom out/in, and
			-- only step back once workspace.CurrentCamera.CameraType is
			-- Scriptable — which GameManager.Init now sets globally (previously
			-- only set during FP). This print is a safety net confirming that
			-- actually landed — gameProcessed should now read false for O/I
			-- here; if it still doesn't, this pinpoints exactly where it's
			-- still being eaten instead of requiring another guess.
		--	print(string.format("[TDFrame] raw input (overlay): %s gameProcessed=%s containerVisible=%s",
		--		tostring(input.KeyCode), tostring(gameProcessed), tostring(self._container.Visible)))
		--end
		if gameProcessed or not self._container.Visible then return end
		if input.UserInputType == Enum.UserInputType.MouseButton3 then
			self._panning       = true
			self._panStartMouse = Vector2.new(input.Position.X, input.Position.Y)
			self._panStartCam   = Vector2.new(self._camX, self._camY)
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 and not self._panning and self._doc then
			local cx, cy = screenToCanvas(canvas, input.Position.X, input.Position.Y)
			local wx, wy = SectorEditPicking2D.ScreenToWorld(self._camX, self._camY, self._zoom, cx, cy)
			local tol = PICK_PX / self._zoom
			-- Paint mode reinterprets the click BEFORE the selection hierarchy
			-- is consulted at all — _pickPrecise is never reached, so painting
			-- can't disturb or replace the current selection.
			if self._paintMode then
				if UserInputService:IsKeyDown(Enum.KeyCode.LeftAlt)
					or UserInputService:IsKeyDown(Enum.KeyCode.RightAlt) then
					self:_eyedropCell(wx, wy)
					return
				end
				local erase = UserInputService:IsKeyDown(Enum.KeyCode.LeftShift)
					or UserInputService:IsKeyDown(Enum.KeyCode.RightShift)
				self:BeginPaintStroke(erase)
				self:PaintStrokeAt(wx, wy)
				return
			end
			if self._drawKind then
				-- Snap to an existing vertex within the normal pick tolerance
				-- if one's close enough, so shared boundaries weld reliably —
				-- :Sector()'s own coordinate-grain dedup only catches
				-- near-EXACT matches, not "close enough" clicks.
				local vid = SectorEditPicking2D.NearestVertex(self._doc, wx, wy, tol)
				if vid then
					wx, wy = self._doc:GetVertex(vid)
				else
					wx, wy = SectorEditPicking2D.SnapToGrid(wx, wy, self._gridSize)
				end
				table.insert(self._drawPoints, { x = wx, y = wy })
				return
			end
			-- Every click through the normal (non-drawing) hierarchy starts a
			-- fresh pick — clear any leftover SINGLE-item drag state from a
			-- PREVIOUS click before deciding what (if anything) this one
			-- hits, so an edge/sector click (neither draggable) can't leave a
			-- stale drag target from an earlier entity/vertex pick still
			-- armed. Group-drag state is handled explicitly below (a click
			-- that's about to CONTINUE an existing multi-selection's drag
			-- must not have it cleared out from under it first).
			self._draggingVertexId = nil
			self._draggingEntity = nil

			local cand = self:_pickPrecise(wx, wy, tol)
			local shiftHeld = UserInputService:IsKeyDown(Enum.KeyCode.LeftShift)
				or UserInputService:IsKeyDown(Enum.KeyCode.RightShift)

			if shiftHeld then
				-- Shift+click adds/removes ONE item from the selection —
				-- never starts a drag by itself (drag starts on a SUBSEQUENT
				-- plain click that hits something already in the group, see
				-- below). An edge/sector pick is promoted to a whole-loop
				-- "loop" entry so a single shift+click on a pillar/room's
				-- wall grabs every one of its vertices as one movable unit —
				-- see the constructor's _selection field comment for why.
				self._groupDrag = nil
				local tag = cand
				if tag and (tag.kind == "edge" or tag.kind == "sector") then
					tag = {
						kind = "loop",
						sectorId = if tag.kind == "sector" then tag.id else tag.sectorId,
						holeIndex = if tag.kind == "sector" then nil else tag.holeIndex,
					}
				end
				if tag then
					self:_toggleSelectionMember(tag)
				end
				return
			end

			-- A plain click that lands on something ALREADY part of a
			-- multi-item selection continues moving the WHOLE group instead
			-- of collapsing it down to just the one thing clicked — this is
			-- how "shift-click a few things, then drag any one of them" ends
			-- up moving all of them together.
			if #self._selection > 1 and self:_selectionCovers(cand) then
				self:_beginGroupDrag(wx, wy)
				return
			end

			self._groupDrag = nil
			self:_setSelection(cand)
			if cand then
				if cand.kind == "vertex" then
					-- Click-and-drag in one motion (standard editor UX) —
					-- seed the ghost preview at the vertex's CURRENT
					-- position, not the click point, so there's no jump
					-- before the first move.
					self._draggingVertexId = cand.id
					self._dragPreviewX, self._dragPreviewY = self._doc:GetVertex(cand.id)
				elseif ENTITY_GETTER[cand.kind] and self:_isEntityDraggable(cand.kind, cand.id) then
					-- Click-and-drag in one motion, same UX vertex picking
					-- already has — seed the ghost preview at the entity's
					-- CURRENT position, not the click point.
					self._draggingEntity = { kind = cand.kind, id = cand.id }
					local e = self._doc[ENTITY_GETTER[cand.kind]](self._doc, cand.id)
					self._dragPreviewX, self._dragPreviewY = e.x, e.y
				end
				-- "edge"/"sector" picks are click-only (property panel
				-- editing, not dragging, is how those get mutated) — no
				-- drag state to seed, matching today's existing behavior.
			end
		elseif input.UserInputType == Enum.UserInputType.Keyboard and self._doc then
			-- Drawing keybinds — gameProcessed already guards these (a
			-- focused property-panel TextBox consumes the keypress first).
			-- The 1-5 instant-creation keys (object/emitter/interactable/
			-- exit/decal) are NOT handled here at all — Roblox reserves
			-- number keys for its own default tool-hotbar selection and
			-- claims them before this InputBegan connection would ever fire
			-- (same class of problem O/I's default camera zoom binding had
			-- as plain letter keys). GameManager binds 1-5 via
			-- ContextActionService at a higher priority instead and calls
			-- CreateAtMouse directly (see its Init()).
			local kc = input.KeyCode
			if kc == Enum.KeyCode.V then
				self:_toggleDrawSector()
			elseif kc == Enum.KeyCode.H then
				self:_toggleDrawHole()
			elseif kc == Enum.KeyCode.R then
				self:_toggleDrawRoom()
			elseif kc == Enum.KeyCode.U then
				-- Not Escape — confirmed not remappable/usable here (Roblox
				-- reserves it for its own pause menu, same class of problem
				-- as O/I's default camera zoom binding).
				self:_cancelDraw()
			elseif kc == Enum.KeyCode.Backspace then
				self:_undoDrawPoint()
			elseif kc == Enum.KeyCode.J then
				self:_splitSelectedEdge()
			end
		end
	end

	local function onInputChanged(input, gameProcessed)
		if not self._container.Visible then return end
		if input.UserInputType == Enum.UserInputType.MouseMovement then
			-- Always keep this current, regardless of what else this event
			-- triggers below — the one source of truth _mouseWorldPos()
			-- reads for the instant-creation/split keybinds.
			self._lastMouseX, self._lastMouseY = input.Position.X, input.Position.Y
		end
		if self._paintStroke and input.UserInputType == Enum.UserInputType.MouseMovement then
			-- Drag painting. Every cell the cursor crosses is written as it
			-- goes; only the commit is deferred to release (see _paintStroke's
			-- constructor note). Cells the stroke re-crosses cost nothing —
			-- _paintCell short-circuits an identical repaint.
			local cx, cy = screenToCanvas(canvas, input.Position.X, input.Position.Y)
			local wx, wy = SectorEditPicking2D.ScreenToWorld(self._camX, self._camY, self._zoom, cx, cy)
			self:PaintStrokeAt(wx, wy)
		elseif (self._draggingVertexId or self._draggingEntity) and input.UserInputType == Enum.UserInputType.MouseMovement then
			-- Ghost preview only — no document mutation until release (see
			-- the constructor's note on why this is the drag's whole safety
			-- story: an in-progress drag can never leave the document in a
			-- transiently-invalid state, because it never touches it at all).
			local cx, cy = screenToCanvas(canvas, input.Position.X, input.Position.Y)
			local wx, wy = SectorEditPicking2D.ScreenToWorld(self._camX, self._camY, self._zoom, cx, cy)
			self._dragPreviewX, self._dragPreviewY = SectorEditPicking2D.SnapToGrid(wx, wy, self._gridSize)
		elseif self._groupDrag and input.UserInputType == Enum.UserInputType.MouseMovement then
			-- Same ghost-preview-only story, but for a whole group: the delta
			-- is computed from the RAW (unsnapped) world position and snapped
			-- ONCE, not per-member — snapping each member independently would
			-- distort the group's relative layout, while snapping the shared
			-- delta just moves the whole cluster by a clean amount (members
			-- land on original-position-plus-a-grid-quantized-offset, not
			-- necessarily ON a grid line themselves, which is the correct,
			-- expected behavior here).
			local cx, cy = screenToCanvas(canvas, input.Position.X, input.Position.Y)
			local wx, wy = SectorEditPicking2D.ScreenToWorld(self._camX, self._camY, self._zoom, cx, cy)
			local rawDx = wx - self._groupDrag.originWX
			local rawDy = wy - self._groupDrag.originWY
			self._groupDrag.dx, self._groupDrag.dy = SectorEditPicking2D.SnapToGrid(rawDx, rawDy, self._gridSize)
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
		-- Guards against a pre-existing edge case (unrelated to group-drag,
		-- fixed here since it's the same shape of bug this function is
		-- already being extended to handle a third way): unlike
		-- onInputBegan/onInputChanged, this had no Visible check — holding a
		-- drag and pressing B/G without releasing first leaves drag state
		-- armed after Hide() clears the container. The eventual mouse-up (in
		-- a different state/view entirely) would otherwise still mutate the
		-- document against stale preview coordinates. Hide() itself also
		-- clears all three drag fields as a second line of defense.
		if not self._container.Visible then return end
		if input.UserInputType == Enum.UserInputType.MouseButton3 then
			self._panning = false
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 and self._paintStroke then
			-- ONE commit for the whole stroke, and none at all if the stroke
			-- was a no-op (dragging across void, or erasing already-empty
			-- cells). This is the mitigation for the single biggest cost in the
			-- painting path: commitDocumentEdit recompiles the map and
			-- re-rasterizes the entire top-down image.
			self:EndPaintStroke()
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 and self._draggingVertexId then
			-- The actual mutation happens exactly here, on release — the
			-- commit pipeline (GameManager.commitDocumentEdit) then
			-- recompiles/rebuilds both views. A commit failure (e.g. the
			-- drag momentarily overlapped another sector) is handled entirely
			-- by that pcall; this side doesn't need to know or react.
			self._doc:MoveVertex(self._draggingVertexId, self._dragPreviewX, self._dragPreviewY)
			self._draggingVertexId = nil
			self._dragPreviewX, self._dragPreviewY = nil, nil
			self:_commitDoc()
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 and self._draggingEntity then
			-- Same release-time-mutation story as vertex dragging above, via
			-- the matching per-kind setter (all take (id, {x=, y=})).
			local setter = ENTITY_SETTER[self._draggingEntity.kind]
			self._doc[setter](self._doc, self._draggingEntity.id, { x = self._dragPreviewX, y = self._dragPreviewY })
			self._draggingEntity = nil
			self._dragPreviewX, self._dragPreviewY = nil, nil
			self:_commitDoc()
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 and self._groupDrag then
			-- Same release-time-mutation story as single-item drag, but for
			-- every captured member — ONE MoveVertex/Set* call per member,
			-- and exactly ONE onCommit() for the whole group, not one per
			-- item (a group move is one user gesture, one recompile).
			local gd = self._groupDrag
			for vid, orig in pairs(gd.vertices) do
				self._doc:MoveVertex(vid, orig.x + gd.dx, orig.y + gd.dy)
			end
			for _, e in pairs(gd.entities) do
				self._doc[ENTITY_SETTER[e.kind]](self._doc, e.id, { x = e.x + gd.dx, y = e.y + gd.dy })
			end
			self._groupDrag = nil
			self:_commitDoc()
		end
	end

	table.insert(self._conns, UserInputService.InputBegan:Connect(onInputBegan))
	table.insert(self._conns, UserInputService.InputChanged:Connect(onInputChanged))
	table.insert(self._conns, UserInputService.InputEnded:Connect(onInputEnded))
end

-- Resolves the precision hierarchy (entity > vertex > edge > sector) at
-- world point (wx,wy) to a single tag, or nil if nothing is within
-- tolerance — a PURE query, no selection/drag side effects, shared by both
-- the plain-click and shift-click branches in onInputBegan. Never returns a
-- "loop" tag — that promotion only happens in the shift-click branch.
function SectorEditOverlay:_pickPrecise(wx: number, wy: number, tol: number)
	for _, entry in ipairs({
		{ kind = "object", entities = self._doc:Objects() },
		{ kind = "emitter", entities = self._doc:Emitters() },
		{ kind = "interactable", entities = self._doc:Interactables() },
		{ kind = "exit", entities = self._doc:Exits() },
		{ kind = "sound", entities = self._doc:Sounds() },
		{ kind = "camcue", entities = self._doc:CamCues() },
	}) do
		local eid = SectorEditPicking2D.NearestFlat(entry.entities, wx, wy, tol)
		if eid then
			return { kind = entry.kind, id = eid }
		end
	end
	local did = SectorEditPicking2D.NearestDecal(self._doc, wx, wy, tol)
	if did then
		return { kind = "decal", id = did }
	end
	local vid = SectorEditPicking2D.NearestVertex(self._doc, wx, wy, tol)
	if vid then
		return { kind = "vertex", id = vid }
	end
	local eSectorId, eHoleIndex, ePos = SectorEditPicking2D.NearestEdge(self._doc, wx, wy, tol)
	if eSectorId then
		return { kind = "edge", sectorId = eSectorId, holeIndex = eHoleIndex, pos = ePos }
	end
	local sid = SectorEditPicking2D.SectorAt(self._doc, wx, wy)
	if sid then
		return { kind = "sector", id = sid }
	end
	return nil
end

-- Replaces the whole selection with zero or one item — what a plain click,
-- instant-creation, split-edge, and every draw-mode closer still do. tag=nil
-- clears (matches the old bare `self._selection = nil`).
function SectorEditOverlay:_setSelection(tag)
	self._selection = if tag then { tag } else {}
end

-- The current selection's one tagged entry, or nil if 0 or >1 items are
-- selected — what draw-mode's inherit-capture and split-edge key off of,
-- since neither has any multi-item meaning.
function SectorEditOverlay:_singleSelection()
	if #self._selection == 1 then
		return self._selection[1]
	end
	return nil
end

-- Toggles one tag in/out of the (possibly multi-item) selection — Shift+click's
-- add/remove gesture. "loop" entries match by (sectorId,holeIndex); everything
-- else matches by (kind,id).
function SectorEditOverlay:_toggleSelectionMember(tag)
	for i, entry in ipairs(self._selection) do
		local same
		if tag.kind == "loop" then
			same = entry.kind == "loop" and entry.sectorId == tag.sectorId and entry.holeIndex == tag.holeIndex
		else
			same = entry.kind == tag.kind and entry.id == tag.id
		end
		if same then
			table.remove(self._selection, i)
			return
		end
	end
	table.insert(self._selection, tag)
end

-- Whether `cand` (a plain _pickPrecise result, possibly nil) is already part
-- of the current selection — a "loop" entry covers its own sector-interior
-- pick, any of its edges, and any of its vertices. Used to decide whether a
-- plain (non-shift) click on something continues an existing group-drag
-- instead of collapsing the selection down to just that one item.
function SectorEditOverlay:_selectionCovers(cand): boolean
	if not cand then
		return false
	end
	for _, entry in ipairs(self._selection) do
		if entry.kind == cand.kind and entry.id == cand.id then
			return true
		end
		if entry.kind == "loop" then
			if cand.kind == "sector" and entry.sectorId == cand.id and entry.holeIndex == nil then
				return true
			end
			if cand.kind == "edge" and entry.sectorId == cand.sectorId and entry.holeIndex == cand.holeIndex then
				return true
			end
			if cand.kind == "vertex" then
				local sec = self._doc:GetSector(entry.sectorId)
				local loop = if entry.holeIndex then sec.holes[entry.holeIndex] else sec.loop
				for _, vid in ipairs(loop) do
					if vid == cand.id then
						return true
					end
				end
			end
		end
	end
	return false
end

-- Whether a flat entity can be dragged in THIS (2-D) view — true for every
-- kind except a wall-surface decal. A wall decal's position isn't a simple
-- x,y (it's edge-relative via edgePos/u/v) and 2-D has no "aim at a wall"
-- gesture the way FP does, so it stays selectable (via _pickPrecise/
-- NearestDecal + plain shift-click, neither of which call this) but never
-- gets drag state seeded — same "no branch in the if/elseif chain" pattern
-- edge/sector picks already use to stay click-only. Floor/ceiling decals and
-- every other entity kind are unaffected.
function SectorEditOverlay:_isEntityDraggable(kind: string, id: number): boolean
	if kind == "decal" then
		return self._doc:GetDecal(id).surface ~= "wall"
	end
	return true
end

-- Seeds a group drag from the current (>1-item) selection: every standalone
-- "vertex" entry and every vertex in every "loop" entry's loop, de-duplicated
-- by id (a vertex shared between two selected loops only moves once, not
-- twice), plus every flat-entity entry — each captured with its ORIGINAL
-- (pre-drag) position. Ghost-preview only, exactly like single-vertex/entity
-- drag — the document isn't touched until release (onInputEnded).
function SectorEditOverlay:_beginGroupDrag(wx: number, wy: number)
	local vertices, entities = {}, {}
	for _, entry in ipairs(self._selection) do
		if entry.kind == "vertex" then
			local x, y = self._doc:GetVertex(entry.id)
			vertices[entry.id] = { x = x, y = y }
		elseif entry.kind == "loop" then
			local sec = self._doc:GetSector(entry.sectorId)
			local loop = if entry.holeIndex then sec.holes[entry.holeIndex] else sec.loop
			for _, vid in ipairs(loop) do
				local x, y = self._doc:GetVertex(vid)
				vertices[vid] = { x = x, y = y }
			end
		elseif ENTITY_GETTER[entry.kind] and self:_isEntityDraggable(entry.kind, entry.id) then
			local rec = self._doc[ENTITY_GETTER[entry.kind]](self._doc, entry.id)
			entities[entry.kind .. ":" .. entry.id] = { kind = entry.kind, id = entry.id, x = rec.x, y = rec.y }
		end
	end
	self._groupDrag = { originWX = wx, originWY = wy, vertices = vertices, entities = entities, dx = 0, dy = 0 }
end

-- Current mouse world position via the live cursor location (not tied to a
-- click) — what the instant-creation keybinds (1-5) and the split keybind
-- (J) place/target at, and what the draw-mode rubber-band segment follows
-- every frame. Reads _lastMouseX/Y (kept current by onInputChanged's
-- MouseMovement handling) rather than calling
-- UserInputService:GetMouseLocation() directly — GetMouseLocation() does not
-- reliably agree with the input.Position coordinate space that clicks/drags
-- (and screenToCanvas) are built around, which is what placed items and
-- edge splits offset from the actual cursor position. Using the SAME cached
-- position clicks/drags derive from guarantees this can never drift from
-- them again.
function SectorEditOverlay:_mouseWorldPos(): (number, number)
	local wx, wy = self:_mouseWorldPosRaw()
	return SectorEditPicking2D.SnapToGrid(wx, wy, self._gridSize)
end

-- The same cursor position WITHOUT grid snapping. Surface painting wants this:
-- a cell is quantized by the TILESET's own tile size (Tileset.WorldToCell), not
-- by the editor's _gridSize preference, and pre-snapping to a 32px grid would
-- make every other 16px cell unreachable.
function SectorEditOverlay:_mouseWorldPosRaw(): (number, number)
	local cx, cy = screenToCanvas(self._canvas, self._lastMouseX, self._lastMouseY)
	return SectorEditPicking2D.ScreenToWorld(self._camX, self._camY, self._zoom, cx, cy)
end

-- (grid step, world px) — 0 means off. Read by GameManager's Grid textbox on
-- "editing" state entry to show the current value.
function SectorEditOverlay:GetGridSize(): number
	return self._gridSize
end

-- Sets the grid-snap step (world px); <= 0 disables snapping entirely. Not
-- reset by Show()/Hide() — an editor preference, not per-session selection
-- state (see the constructor's field comment).
function SectorEditOverlay:SetGridSize(size: number)
	self._gridSize = size
end

-- Public wrapper for GameManager's ContextActionService-based O/I handling
-- (those two keys are claimed by Roblox's default camera zoom bindings and
-- can't reliably reach this module's own InputBegan connection, so
-- GameManager binds them at a higher priority and calls straight in here).
function SectorEditOverlay:CreateAtMouse(kind: string)
	self:_createAtMouse(kind)
end

-- Instant point-entity creation at the current mouse position — object/
-- emitter/interactable/exit/decal all share this one path (SectorEditDefaults
-- supplies the per-kind field defaults). Selects the new entity immediately
-- so the already-visible property panel shows it for follow-up edits, then
-- commits through the same safe pipeline every other edit uses. A new decal
-- always inherits the surface's own floorTex/wallTex; changing it afterward
-- goes through the property panel's own texture picker.
function SectorEditOverlay:_createAtMouse(kind: string)
	local wx, wy = self:_mouseWorldPos()
	local doc = self._doc
	local newId
	if kind == "object" then
		newId = doc:AddObject(SectorEditDefaults.Object(wx, wy))
	elseif kind == "emitter" then
		newId = doc:AddEmitter(SectorEditDefaults.Emitter(wx, wy))
	elseif kind == "interactable" then
		newId = doc:AddInteractable(SectorEditDefaults.Interactable(wx, wy))
	elseif kind == "exit" then
		newId = doc:AddExit(SectorEditDefaults.Exit(wx, wy))
	elseif kind == "sound" then
		newId = doc:AddSound(SectorEditDefaults.Sound(wx, wy))
	elseif kind == "camcue" then
		newId = doc:AddCamCue(SectorEditDefaults.CamCue(wx, wy))
	elseif kind == "decal" then
		-- Edge-proximity checked FIRST (same edge-before-sector-interior
		-- precision order _pickPrecise already uses) — a wall decal is only
		-- ever intended when the cursor is precisely on a wall line; falling
		-- through to the sector-interior floor case otherwise matches every
		-- other click in this editor and covers hole/pillar edges too, since
		-- NearestEdge already scans both.
		local tol = PICK_PX / self._zoom
		local eSectorId, eHoleIndex, ePos = SectorEditPicking2D.NearestEdge(doc, wx, wy, tol)
		if eSectorId then
			local sec = doc:GetSector(eSectorId)
			local u = SectorEditPicking2D.EdgeProjection(doc, eSectorId, eHoleIndex, ePos, wx, wy)
			local width, height = 16, 16
			local u0 = u - width / 2
			-- No aim-height concept exists in 2-D (unlike FP's real hit.z) —
			-- default to vertically centering on the sector's own wall height.
			local v0 = (sec.ceilZ - sec.floorZ) / 2 - height / 2
			newId = doc:AddDecal(SectorEditDefaults.DecalWall(
				eSectorId, eHoleIndex, ePos, u0, v0, sec.wallTex))
		else
			local sectorId = SectorEditPicking2D.SectorAt(doc, wx, wy)
			if not sectorId then
				warn("[TDFrame] can't place a decal: cursor isn't over any sector or wall")
				return
			end
			local floorTex = doc:GetSector(sectorId).floorTex
			newId = doc:AddDecal(SectorEditDefaults.Decal(wx, wy, sectorId, floorTex))
		end
	end
	print(string.format("[TDFrame] editor: placed %s #%s at (%.1f, %.1f)", kind, tostring(newId), wx, wy))
	self:_setSelection({ kind = kind, id = newId })
	self:_commitDoc()
end

-- Public wrappers for GameManager's ContextActionService-based C/P handling
-- (same pattern as CreateAtMouse — GameManager binds the keys at a higher
-- priority than Roblox's own defaults and calls straight in here).
function SectorEditOverlay:Copy()
	self:_copySelection()
end
function SectorEditOverlay:Paste()
	self:_pasteClipboard()
end

-- C: copies the CURRENT selection into the clipboard — requires EXACTLY one
-- item selected (mirrors Delete's own single-selection-only rule; there's no
-- multi-select-aware clipboard). What gets copied depends on the selection's
-- kind:
--   vertex        -> unsupported (a lone vertex isn't a meaningful
--                     paste-able shape on its own).
--   object/emitter/interactable/exit/decal -> the full record, cloned.
--   sector, or an edge belonging to the OUTER loop (holeIndex nil) -> the
--     WHOLE room (outer loop + every hole in it, via GetLoopPoints) — any
--     reference to a room's boundary copies the room, holes included.
--   an edge belonging to a HOLE (holeIndex set) -> just that hole's own
--     shape — a single edge alone isn't paste-able, but "the hole it
--     belongs to" is.
--   loop (only reachable via Shift+click) -> unsupported here; copy only
--     recognizes a PLAIN click's tag set, so a lone shift-selected
--     pillar/room must be clicked normally (no shift) first.
function SectorEditOverlay:_copySelection()
	local sel = self:_singleSelection()
	if not sel then
		warn("[TDFrame] copy: select exactly one item to copy")
		return
	end
	local doc = self._doc
	local getter = ENTITY_GETTER[sel.kind]
	if sel.kind == "vertex" then
		warn("[TDFrame] copy: select an object/decal/pillar/room to copy, not a single vertex")
	elseif getter then
		local orig = doc[getter](doc, sel.id)
		local rec = table.clone(orig)
		rec.id = nil
		self._clipboard = { kind = "entity", entityKind = sel.kind, record = rec }
	elseif sel.kind == "sector" or (sel.kind == "edge" and sel.holeIndex == nil) then
		local sectorId = if sel.kind == "sector" then sel.id else sel.sectorId
		local sec = doc:GetSector(sectorId)
		local outer = doc:GetLoopPoints(sectorId, nil)
		local holes = {}
		if sec.holes then
			for hi in ipairs(sec.holes) do
				holes[hi] = doc:GetLoopPoints(sectorId, hi)
			end
		end
		self._clipboard = {
			kind = "sector",
			def = {
				floorZ = sec.floorZ, ceilZ = sec.ceilZ, floorTex = sec.floorTex,
				ceilTex = sec.ceilTex, wallTex = sec.wallTex, light = sec.light,
			},
			outerPoints = outer, holePoints = holes,
			anchorX = outer[1][1], anchorY = outer[1][2],
		}
	elseif sel.kind == "edge" then
		local points = doc:GetLoopPoints(sel.sectorId, sel.holeIndex)
		self._clipboard = { kind = "hole", points = points, anchorX = points[1][1], anchorY = points[1][2] }
	else
		warn("[TDFrame] copy: can't copy a shift-selected pillar/room this way — click it normally (no shift) first")
	end
end

-- P: pastes the clipboard at the current mouse position (already
-- grid-snapped via _mouseWorldPos). Translates the stored shape by
-- (pasteX,pasteY) - (anchorX,anchorY) via SectorEditPicking2D.TranslatePoints.
-- Deliberately does NOT auto-weld to nearby geometry beyond internLoop's own
-- exact-coordinate dedup — paste is a clean stamp, simpler than the draw
-- tools' snap-to-nearby-vertex behavior.
function SectorEditOverlay:_pasteClipboard()
	local cb = self._clipboard
	if not cb then
		warn("[TDFrame] paste: nothing copied yet")
		return
	end
	local px, py = self:_mouseWorldPos()
	local doc = self._doc
	if cb.kind == "entity" then
		local rec = table.clone(cb.record)
		rec.x, rec.y = px, py
		if cb.entityKind == "decal" then
			local sectorId = SectorEditPicking2D.SectorAt(doc, px, py)
			if not sectorId then
				warn("[TDFrame] paste: cursor isn't over any sector")
				return
			end
			rec.sectorId = sectorId
		end
		local newId = doc[ENTITY_ADDER[cb.entityKind]](doc, rec)
		self:_setSelection({ kind = cb.entityKind, id = newId })
	elseif cb.kind == "sector" then
		local dx, dy = px - cb.anchorX, py - cb.anchorY
		local def = table.clone(cb.def)
		def.points = SectorEditPicking2D.TranslatePoints(cb.outerPoints, dx, dy)
		local newId = doc:Sector(def)
		for _, holePts in ipairs(cb.holePoints) do
			doc:AddHole(newId, SectorEditPicking2D.TranslatePoints(holePts, dx, dy))
		end
		self:_setSelection({ kind = "sector", id = newId })
	else -- "hole"
		local dx, dy = px - cb.anchorX, py - cb.anchorY
		local translated = SectorEditPicking2D.TranslatePoints(cb.points, dx, dy)
		local targetSectorId = SectorEditPicking2D.SectorAtInteriorOf(doc, translated)
		if not targetSectorId then
			warn("[TDFrame] paste: shape doesn't land inside exactly one sector")
			return
		end
		local newHoleIndex = doc:AddHole(targetSectorId, translated)
		self:_setSelection({ kind = "edge", sectorId = targetSectorId, holeIndex = newHoleIndex, pos = 1 })
	end
	self:_commitDoc()
end

-- Resolves one drawn point (either draw mode) against EXISTING geometry:
-- snap onto a nearby vertex if one's there, else project onto a nearby edge
-- (a T-junction waiting to happen otherwise — SectorMapBuilder's welder only
-- pairs a shared boundary when both sides list the exact same endpoints, so
-- an unresolved near-miss produces two independent, nearly-coincident
-- one-sided walls that read as "inverted" geometry, plus overlapping
-- floor/ceiling area at the seam (z-fight/flicker), instead of one clean
-- shared linedef). `doSplit=false` is a pure, non-mutating query (used for
-- the overlap/interior-sector checks, so a rejected close touches nothing);
-- `doSplit=true` actually materializes the edge split via the
-- already-existing SplitEdge primitive (previously only wired to `J`).
function SectorEditOverlay:_resolveDrawPoint(px: number, py: number, doSplit: boolean): (number, number)
	local tol = PICK_PX / self._zoom
	local vid = SectorEditPicking2D.NearestVertex(self._doc, px, py, tol)
	if vid then
		return self._doc:GetVertex(vid)
	end
	local eSectorId, eHoleIndex, ePos = SectorEditPicking2D.NearestEdge(self._doc, px, py, tol)
	if not eSectorId then
		return px, py
	end
	local cx, cy = SectorEditPicking2D.ClosestPointOnEdge(self._doc, eSectorId, eHoleIndex, ePos, px, py)
	if doSplit then
		local newVid = self._doc:SplitEdge(eSectorId, ePos, cx, cy, eHoleIndex)
		return self._doc:GetVertex(newVid)
	end
	return cx, cy
end

-- V: not drawing -> enter sector-draw mode, capturing the currently-selected
-- sector (if any) for default inheritance and clearing selection. Drawing,
-- with >=3 points placed -> close the loop (commits doc:Sector(...), selects
-- the new sector, exits draw mode). Drawing, with <3 points -> no-op (not
-- even a triangle yet).
function SectorEditOverlay:_toggleDrawSector()
	if not self._drawKind then
		local sel = self:_singleSelection()
		self._drawInherit = if sel and sel.kind == "sector"
			then self._doc:GetSector(sel.id)
			else nil
		self._drawKind = "sector"
		self._drawPoints = {}
		self._selection = {}
		return
	end
	if self._drawKind ~= "sector" or #self._drawPoints < 3 then
		return
	end

	-- Reject a loop that would overlap an existing sector's area outright —
	-- tested against the RESOLVED (boundary-snapped) points, not the raw
	-- clicks (a click placed near, not exactly on, an existing wall — normal
	-- when connecting two rooms — can otherwise read as slightly on the
	-- interior side of that wall). No SplitEdge has happened yet
	-- (_resolveDrawPoint's doSplit=false here is a pure query), so a
	-- rejected close still mutates nothing. See PolygonOverlapsExisting's
	-- own header for why this is a genuine-interior-point test, not a
	-- vertex/centroid sample (earlier versions of this check refused
	-- ordinary "connect two rooms" shapes). Stays in draw mode (rather than
	-- discarding the in-progress shape) so the user can adjust and retry.
	local dryPoints = table.create(#self._drawPoints)
	for i, p in ipairs(self._drawPoints) do
		local rx, ry = self:_resolveDrawPoint(p.x, p.y, false)
		dryPoints[i] = { rx, ry }
	end
	if SectorEditPicking2D.PolygonOverlapsExisting(self._doc, dryPoints) then
		warn("[TDFrame] can't close this sector: it overlaps an existing one")
		return
	end

	-- Now that the shape is known-good, resolve for real (this pass actually
	-- calls SplitEdge where needed).
	local points = table.create(#self._drawPoints)
	for i, p in ipairs(self._drawPoints) do
		points[i] = { self:_resolveDrawPoint(p.x, p.y, true) }
	end

	local newId = self._doc:Sector(SectorEditDefaults.Sector(points, self._drawInherit))
	self:_setSelection({ kind = "sector", id = newId })
	self._drawKind = nil
	self._drawPoints = {}
	self._drawInherit = nil
	self:_commitDoc()
end

-- H: not drawing -> enter hole-draw mode (clearing selection; holes have no
-- inheritance concept). Drawing, with >=3 points placed -> close the loop:
-- resolves points (dry-run, no mutation), finds which EXISTING sector the
-- shape lands inside via SectorAtInteriorOf, warns and stays in draw mode if
-- it doesn't land inside exactly one (covers both "outside everything" and
-- "overlaps an already-existing hole" — SectorAt already excludes hole
-- area), otherwise resolves for real (materializing any needed SplitEdge)
-- and carves the hole via doc:AddHole. A bare hole with nothing else
-- authored against it already compiles into a solid, textured pillar — see
-- SectorDocument:AddHole's own header.
function SectorEditOverlay:_toggleDrawHole()
	if not self._drawKind then
		self._drawKind = "hole"
		self._drawPoints = {}
		self._selection = {}
		return
	end
	if self._drawKind ~= "hole" or #self._drawPoints < 3 then
		return
	end

	local dryPoints = table.create(#self._drawPoints)
	for i, p in ipairs(self._drawPoints) do
		local rx, ry = self:_resolveDrawPoint(p.x, p.y, false)
		dryPoints[i] = { rx, ry }
	end
	local targetSectorId = SectorEditPicking2D.SectorAtInteriorOf(self._doc, dryPoints)
	if not targetSectorId then
		warn("[TDFrame] can't close this hole: it isn't entirely inside one existing sector")
		return
	end

	local points = table.create(#self._drawPoints)
	for i, p in ipairs(self._drawPoints) do
		points[i] = { self:_resolveDrawPoint(p.x, p.y, true) }
	end

	self._doc:AddHole(targetSectorId, points)
	self:_setSelection({ kind = "sector", id = targetSectorId })
	self._drawKind = nil
	self._drawPoints = {}
	self:_commitDoc()
end

-- R: not drawing -> enter room-draw mode (clearing selection; like holes, no
-- inheritance concept for the SHAPE — the paired sector's fields inherit from
-- the parent it lands in, resolved at close time, not draw-start). Drawing,
-- with >=3 points placed -> close the loop exactly like _toggleDrawHole
-- (same target-sector resolution, same "outside everything"/"overlaps an
-- existing hole" refusal), but in addition to carving the hole, ALSO authors
-- a second sector over the identical points via doc:Sector(), inheriting the
-- parent's floorZ/ceilZ/textures/light (SectorEditDefaults.Sector's existing
-- inherit path) so it starts as a seamless, invisible continuation of the
-- room — both loops intern to the SAME vertex ids (internLoop's coordinate-
-- grain dedup, fed the same `points` array), so the shared boundary welds
-- into a proper two-sided linedef at Compile() time with zero extra wiring.
-- This is what makes a bare hole (H) different from a room (R): a bare hole
-- has nothing of its own to select/edit (closing it re-selects the PARENT
-- sector), so it can only ever be a solid, full-height, parent-textured
-- obstruction. A room's whole point is the opposite — it's immediately
-- selected after closing (not the parent), so its floorZ/ceilZ can be
-- raised/lowered in the normal sector property panel to become a pit (lower
-- floor), a raised pedestal, or a short wall (lower ceiling than the room
-- around it) — the actual Doom "room-within-a-room" mechanic, which was
-- previously only reachable by hand-editing an exported map, not through the
-- in-game editor at all.
function SectorEditOverlay:_toggleDrawRoom()
	if not self._drawKind then
		self._drawKind = "room"
		self._drawPoints = {}
		self._selection = {}
		return
	end
	if self._drawKind ~= "room" or #self._drawPoints < 3 then
		return
	end

	local dryPoints = table.create(#self._drawPoints)
	for i, p in ipairs(self._drawPoints) do
		local rx, ry = self:_resolveDrawPoint(p.x, p.y, false)
		dryPoints[i] = { rx, ry }
	end
	local targetSectorId = SectorEditPicking2D.SectorAtInteriorOf(self._doc, dryPoints)
	if not targetSectorId then
		warn("[TDFrame] can't close this room: it isn't entirely inside one existing sector")
		return
	end

	local points = table.create(#self._drawPoints)
	for i, p in ipairs(self._drawPoints) do
		points[i] = { self:_resolveDrawPoint(p.x, p.y, true) }
	end

	local targetSector = self._doc:GetSector(targetSectorId)
	self._doc:AddHole(targetSectorId, points)
	local newId = self._doc:Sector(SectorEditDefaults.Sector(points, targetSector))
	self:_setSelection({ kind = "sector", id = newId })
	self._drawKind = nil
	self._drawPoints = {}
	self:_commitDoc()
end

-- U: discard every placed point and exit draw mode (either kind). No
-- document mutation ever happened, so there's nothing to undo beyond the
-- in-progress preview state itself.
function SectorEditOverlay:_cancelDraw()
	if not self._drawKind then return end
	self._drawKind = nil
	self._drawPoints = {}
	self._drawInherit = nil
end

-- Backspace: undo the last placed point, only while actively drawing.
function SectorEditOverlay:_undoDrawPoint()
	if not self._drawKind or #self._drawPoints == 0 then return end
	table.remove(self._drawPoints)
end

-- J: split the currently-selected EDGE at the point on it closest to the
-- current mouse position, selecting the new (immediately draggable) vertex.
-- No-ops unless the selection is actually an edge.
function SectorEditOverlay:_splitSelectedEdge()
	local sel = self:_singleSelection()
	if not sel or sel.kind ~= "edge" then return end
	local wx, wy = self:_mouseWorldPos()
	local px, py = SectorEditPicking2D.ClosestPointOnEdge(self._doc, sel.sectorId, sel.holeIndex, sel.pos, wx, wy)
	local newVid = self._doc:SplitEdge(sel.sectorId, sel.pos, px, py, sel.holeIndex)
	self:_setSelection({ kind = "vertex", id = newVid })
	self:_commitDoc()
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
-- Binds the live document WITHOUT showing the 2-D view. Separate from Show()
-- because first-person editing never calls Show() — GameManager's "editing"
-- onEnter takes the Hide() branch when it starts in FP — yet FP painting still
-- routes through this object's paint methods, which need the document. Before
-- this existed, entering the editor directly in FP left _doc nil and the first
-- paint click threw inside SectorEditPicking2D.SectorAt.
--
-- Mirrors SectorEditPanel:SetDocument, and is called from the same place.
function SectorEditOverlay:SetDocument(doc)
	self._doc = doc
	self._tileGen += 1  -- painted-cell labels were pooled against the old document
end

function SectorEditOverlay:Show(doc)
	self:SetDocument(doc)
	local camX, camY, zoom = self._topDown:GetCamera()
	self._camX, self._camY, self._zoom = camX, camY, zoom
	self._selection = {}
	self._drawKind = nil
	self._drawPoints = {}
	self._drawInherit = nil
	-- Paint MODE and the chosen tile persist across Show()/Hide() (editor
	-- preferences, like _gridSize and _clipboard); an in-progress STROKE does
	-- not — see Hide().
	self._paintStroke = nil
	-- A different map (or the same one edited elsewhere) may be behind this
	-- Show(): force the painted-cell layer to rebuild rather than trusting
	-- labels pooled against the previous document.
	self._tileGen += 1
	self._container.Visible = true
end

function SectorEditOverlay:Hide()
	self._container.Visible = false
	self._panning = false
	-- Reset every drag mode, not just clear the selection — see
	-- onInputEnded's own note on why a drag left armed across a Hide() could
	-- otherwise mutate the document later against stale coordinates.
	self._draggingVertexId = nil
	self._draggingEntity = nil
	self._groupDrag = nil
	self._selection = {}
	self._drawKind = nil
	self._drawPoints = {}
	self._drawInherit = nil
	-- A stroke left armed across a Hide() would keep painting on the next
	-- mouse-move in a different state/view entirely — the same hazard the three
	-- drag fields above are cleared for. Unlike those, a paint stroke has
	-- ALREADY written its cells to the document by this point, so it is FLUSHED
	-- rather than simply dropped: releasing the mouse is what normally triggers
	-- the commit, and switching view (G) or leaving the editor (B) mid-drag
	-- would otherwise leave those cells sitting in the document with the
	-- compiled map never rebuilt around them.
	self:EndPaintStroke()
	if self._paintHover then
		self._paintHover.Visible = false
	end
end

-- Returns the tagged selection ARRAY (see the constructor's field comment) —
-- 0+ entries, never nil.
function SectorEditOverlay:GetSelection()
	return self._selection
end

-- Clears the current selection without touching anything else — the Delete
-- keybind (GameManager) MUST call this immediately after a successful
-- removal, since the property panel has no nil-guard around
-- doc:GetObject(sel.id) etc. and would hard-error on a stale id next frame.
function SectorEditOverlay:ClearSelection()
	self._selection = {}
end

-- (drawKind, pointCount) — drawKind is nil | "sector" | "hole" | "room". Read
-- by GameManager's "editing" onUpdate to show draw-mode progress in the
-- banner text.
function SectorEditOverlay:GetDrawState(): (string?, number)
	return self._drawKind, #self._drawPoints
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

-- Builds this frame's vertex/entity ghost-preview position overrides from
-- whichever drag mode is currently active (single vertex, single entity, or
-- group) — replaces three separate ad-hoc checks _redraw used to make
-- inline. Keyed FLATLY by vertex id / "kind:id", never scoped to "which
-- selection entry produced it": drawLoop iterates every sector in the
-- document, including ones outside the current selection, and a vertex
-- shared with a non-selected neighboring sector must still show its ghost
-- preview there too — exactly how single-vertex drag already behaves today
-- (MoveVertex and the compiled geometry both key purely by vertex id, with
-- no concept of "which sector this drag started from").
function SectorEditOverlay:_buildDragOverrides()
	local vOverride, eOverride = {}, {}
	if self._draggingVertexId then
		vOverride[self._draggingVertexId] = { self._dragPreviewX, self._dragPreviewY }
	elseif self._draggingEntity then
		eOverride[self._draggingEntity.kind .. ":" .. self._draggingEntity.id] =
			{ self._dragPreviewX, self._dragPreviewY }
	elseif self._groupDrag then
		local gd = self._groupDrag
		for vid, orig in pairs(gd.vertices) do
			vOverride[vid] = { orig.x + gd.dx, orig.y + gd.dy }
		end
		for key, e in pairs(gd.entities) do
			eOverride[key] = { e.x + gd.dx, e.y + gd.dy }
		end
	end
	return vOverride, eOverride
end

-- Builds vertex/edge/entity "is this selected" lookup tables from the
-- current (possibly multi-item) selection array, once per frame — replaces
-- three inline single-tag "is this THE selected one" checks. A "loop" entry
-- expands to every vertex and every edge in its loop (a plain "sector" entry
-- has never had any highlight beyond its own edges, so there's nothing to
-- add here for it).
function SectorEditOverlay:_buildSelectedSets()
	local vSel, eSel, entSel = {}, {}, {}
	for _, entry in ipairs(self._selection) do
		if entry.kind == "vertex" then
			vSel[entry.id] = true
		elseif entry.kind == "edge" then
			eSel[edgeKey(entry.sectorId, entry.holeIndex, entry.pos)] = true
		elseif entry.kind == "loop" then
			local sec = self._doc:GetSector(entry.sectorId)
			local loop = if entry.holeIndex then sec.holes[entry.holeIndex] else sec.loop
			for _, vid in ipairs(loop) do
				vSel[vid] = true
			end
			for pos = 1, #loop do
				eSel[edgeKey(entry.sectorId, entry.holeIndex, pos)] = true
			end
		else
			entSel[entry.kind .. ":" .. entry.id] = true
		end
	end
	return vSel, eSel, entSel
end

-- Painted floor cells, pooled and viewport-culled. Skipped entirely while the
-- camera and the paint generation are both unchanged (see the _tileLabels
-- constructor note) — this is the one part of the overlay that does NOT rebuild
-- every frame.
--
-- CLIPPING, honestly: a cell is a rectangular ImageLabel, so a cell at a
-- sector's boundary can overhang the edge by up to half its width. Exact
-- polygon clipping is not achievable with rectangular GUI instances against
-- arbitrary sector shapes. That is accepted HERE because this is a schematic
-- editor view (black background, no floor rendering at all), and because
-- ownership is decided by the cell CENTER so overhang is bounded. The gameplay
-- raster clips exactly, per-pixel, against the same trapezoid spans it already
-- walks — the authoritative picture is the one the player sees.
--
-- Cells whose center no longer lies in their owning sector (orphans, from a
-- sector reshaped after painting) are skipped rather than drawn, matching the
-- "warn, don't delete" policy: the record survives in the document and returns
-- if the sector is pulled back, but it doesn't render meanwhile.
function SectorEditOverlay:_drawTiles(camX, camY, zoom)
	-- Which flat layer this view is showing. Ceilings replace floors while that
	-- layer is armed — a plan view can't stack them legibly, and painting a
	-- ceiling you cannot see is worse than temporarily hiding the floor. The
	-- wall layer has no 2-D footprint at all, so it falls back to showing floors
	-- as context.
	local layer = if self._paintLayer == "ceiling" then "ceiling" else "floor"
	local key = string.format("%s|%d|%.2f|%.2f|%.4f", layer, self._tileGen, camX, camY, zoom)
	if key == self._tileDrawKey then return end
	self._tileDrawKey = key

	local present, presentBg = {}, {}
	-- Top-left-anchored camera — see SectorEditPicking2D.ViewBounds. Computing
	-- this inline as camX +/- viewW/2 (a centered camera) is what made painted
	-- cells vanish past the middle of the screen.
	local minX, minY, maxX, maxY = SectorEditPicking2D.ViewBounds(camX, camY, zoom, CANVAS_W, CANVAS_H)

	for _, rec in ipairs(self._doc:SurfaceTiles(layer)) do
		-- ResolveTile, not Get: this draws straight from the DOCUMENT, which
		-- stores full-sheet cells by sheet coordinates — Compile translates them
		-- for the gameplay renderers, but nothing translates them here.
		local set, _, tileKey = Tileset.ResolveTile(rec.set, rec.tile)
		if set then
			local x0, y0, x1, y1 = Tileset.CellBounds(set, rec.cx, rec.cy)
			-- Viewport cull first: the cheapest possible rejection, and the
			-- reason a large painted map stays affordable to pan around.
			if x1 >= minX and x0 <= maxX and y1 >= minY and y0 <= maxY then
				local ccx, ccy = Tileset.CellCenter(set, rec.cx, rec.cy)
				-- An UNCLIPPED cell is meant to sit outside its sector, so it
				-- skips the containment test entirely. A clipped one that has
				-- fallen outside is an orphan and stays hidden until the sector
				-- covers it again (see ValidateTiles' "report, don't delete").
				if rec.unclipped or SectorEditPicking2D.SectorAt(self._doc, ccx, ccy) == rec.sectorId then
					local lk = rec.sectorId .. ":" .. rec.cx .. ":" .. rec.cy
					local sx, sy = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, x0, y0)
					local ex, ey = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, x1, y1)
					local pos, size = scalePos(sx, sy), scaleSize(ex - sx, ey - sy)

					-- Background layer (floor only — see
					-- SectorDocument:PaintFloorBackground), drawn BEHIND the
					-- foreground via a lower ZIndex on a second pooled label,
					-- same footprint. In-game this is what a transparent
					-- margin reveals instead of the void; showing it here too
					-- keeps the editor honest about what the map actually
					-- looks like, the same reasoning COL_TILE_BASE already
					-- serves for the no-background case below.
					local bgSet, bgTile
					if layer == "floor" and rec.bg then
						bgSet, _, bgTile = Tileset.ResolveTile(rec.bg.set, rec.bg.tile)
					end
					if bgSet then
						local bgLabel = self._tileBgLabels[lk]
						if not bgLabel then
							bgLabel = Instance.new("ImageLabel")
							bgLabel.Name                   = "TileBg_" .. lk
							bgLabel.BackgroundTransparency = 1
							bgLabel.BorderSizePixel        = 0
							bgLabel.ScaleType              = Enum.ScaleType.Stretch
							bgLabel.ResampleMode           = TOPDOWN_RESAMPLE
							bgLabel.ZIndex                 = 61
							bgLabel.Parent                 = self._container
							self._tileBgLabels[lk] = bgLabel
						end
						bgLabel.Position = pos
						bgLabel.Size     = size
						if Tileset.IsPlaceholder(bgSet) then
							bgLabel.Image                  = ""
							bgLabel.BackgroundTransparency = 0
							bgLabel.BackgroundColor3       = if bgSet.colorR
								then Color3.new(bgSet.colorR, bgSet.colorG, bgSet.colorB)
								else Color3.fromHSV(Tileset.PlaceholderHSV(bgTile))
						else
							local bpx, bpy, bpw, bph = Tileset.PixelRect(bgSet, bgTile)
							if bpx then
								bgLabel.Image                  = bgSet.image
								bgLabel.ImageRectOffset        = Vector2.new(bpx, bpy)
								bgLabel.ImageRectSize          = Vector2.new(bpw, bph)
								bgLabel.BackgroundTransparency = 0
								bgLabel.BackgroundColor3       = COL_TILE_BASE
							else
								bgLabel.Image                  = ""
								bgLabel.BackgroundTransparency = 0
								bgLabel.BackgroundColor3       = Color3.fromRGB(255, 0, 255)
							end
						end
						presentBg[lk] = true
					end

					local label = self._tileLabels[lk]
					if not label then
						label = Instance.new("ImageLabel")
						label.Name                   = "Tile_" .. lk
						label.BackgroundTransparency = 1
						label.BorderSizePixel        = 0
						label.ScaleType              = Enum.ScaleType.Stretch
						label.ResampleMode           = TOPDOWN_RESAMPLE
						label.ZIndex                 = 62
						label.Parent                 = self._container
						self._tileLabels[lk] = label
					end
					label.Position = pos
					label.Size     = size
					if Tileset.IsPlaceholder(set) then
						-- No artwork yet: an explicit color (Tileset.FromColor)
						-- wins; otherwise the hashed swatch stands in, matching
						-- what the palette shows for the same tile.
						label.Image                  = ""
						label.BackgroundTransparency = 0
						label.BackgroundColor3       = if set.colorR
							then Color3.new(set.colorR, set.colorG, set.colorB)
							else Color3.fromHSV(Tileset.PlaceholderHSV(tileKey))
					else
						local px, py, pw, ph = Tileset.PixelRect(set, tileKey)
						if px then
							label.Image                  = set.image
							label.ImageRectOffset        = Vector2.new(px, py)
							label.ImageRectSize          = Vector2.new(pw, ph)
							if bgSet then
								-- A resolved background is already drawn behind
								-- this same footprint at a lower ZIndex — let
								-- ITS art show through the transparent margin
								-- instead of covering it with the flat stand-in.
								label.BackgroundTransparency = 1
							else
								-- Opaque floor-toned base BEHIND the tile art, not
								-- a transparent one. Tiles that intentionally
								-- cover only part of their cell — cliff edges,
								-- corners, side blocks — are authored with a
								-- transparent margin, and over this overlay's
								-- black background that margin reads as a black
								-- hole punched in the floor. In game the same
								-- margin reveals the sector's floor texture (or a
								-- painted background), so standing in for it here
								-- keeps the editor honest about what the map will
								-- actually look like.
								label.BackgroundTransparency = 0
								label.BackgroundColor3       = COL_TILE_BASE
							end
						else
							-- Tile key not in this atlas (renamed or removed):
							-- show it as a hard magenta so the mistake is
							-- visible in the editor instead of silently blank.
							label.Image                  = ""
							label.BackgroundTransparency = 0
							label.BackgroundColor3       = Color3.fromRGB(255, 0, 255)
						end
					end
					present[lk] = true
				end
			end
		end
	end

	for lk, label in pairs(self._tileLabels) do
		if not present[lk] then
			label:Destroy()
			self._tileLabels[lk] = nil
		end
	end
	for lk, label in pairs(self._tileBgLabels) do
		if not presentBg[lk] then
			label:Destroy()
			self._tileBgLabels[lk] = nil
		end
	end
end

-- Brush preview: a single reused outline Frame over the cell the cursor is on,
-- coloured by what the click would actually DO — yellow paint, red erase, gray
-- when the cell is over void and the click would be ignored. One Frame, not a
-- pooled set, because the brush is exactly one cell.
function SectorEditOverlay:_drawPaintHover(camX, camY, zoom)
	local hover = self._paintHover
	if not self._paintMode then
		if hover then hover.Visible = false end
		return
	end
	if not hover then
		hover = Instance.new("Frame")
		hover.Name                   = "PaintHover"
		hover.BackgroundTransparency = 0.55
		hover.BorderSizePixel        = 0
		hover.ZIndex                 = 67
		hover.Parent                 = self._container
		self._paintHover = hover
	end

	local wx, wy = self:_mouseWorldPosRaw()
	local set = Tileset.Get(self._paintSet)
	-- No brush preview on the wall/wallbg layers: there is no 2-D cell for a
	-- click to land on (walls only render in first person), and a hover
	-- square implying otherwise would be a lie. The banner carries the
	-- explanation.
	if not set or self._paintLayer == "wall" or self._paintLayer == "wallbg" then
		hover.Visible = false
		return
	end
	local cx, cy = Tileset.WorldToCell(set, wx, wy)
	local x0, y0, x1, y1 = Tileset.CellBounds(set, cx, cy)
	local sx, sy = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, x0, y0)
	local ex, ey = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, x1, y1)
	hover.Position = scalePos(sx, sy)
	hover.Size     = scaleSize(ex - sx, ey - sy)
	local sectorId, _, _, _, outside = self:_cellAt(wx, wy)
	-- Grey means "this click does nothing". Over void that is true only while
	-- the clip toggle is ON — with it off, the cell is paintable and the hover
	-- must say so, or the toggle looks broken exactly where it is meant to work.
	if not sectorId or (outside and not self._paintUnclipped) then
		hover.BackgroundColor3 = Color3.fromRGB(110, 110, 120)
	elseif self._paintStroke and self._paintStroke.erase then
		hover.BackgroundColor3 = Color3.fromRGB(230, 70, 70)
	else
		hover.BackgroundColor3 = COL_SEL
	end
	hover.Visible = true
end

function SectorEditOverlay:_redraw()
	local doc = self._doc
	local camX, camY, zoom = self._camX, self._camY, self._zoom
	self:_drawGrid(camX, camY, zoom)
	self:_drawTiles(camX, camY, zoom)
	self:_drawPaintHover(camX, camY, zoom)
	if self._playerX then
		local sx, sy = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, self._playerX, self._playerY)
		self._playerMarker.Position = scalePos(sx, sy)
		self._playerMarker.Visible = true
	else
		self._playerMarker.Visible = false
	end

	local vertices = doc:Vertices()
	local vOverride, eOverride = self:_buildDragOverrides()
	local vSel, eSel, entSel = self:_buildSelectedSets()

	-- A vertex/entity being dragged (single or group) reads its SCREEN
	-- position from the live ghost-preview override, not the document (which
	-- hasn't changed yet) — every other vertex/entity reads straight from
	-- the document as usual.
	local function vertexPos(id)
		local ov = vOverride[id]
		if ov then
			return ov[1], ov[2]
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
			label.BackgroundColor3 = if eSel[key] then COL_EDGE_SEL else COL_EDGE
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
		label.BackgroundColor3 = if vSel[id] then COL_VERTEX_SEL else COL_VERTEX
		vertexPresent[id] = true
	end
	for id, label in pairs(self._vertexLabels) do
		if not vertexPresent[id] then
			label:Destroy()
			self._vertexLabels[id] = nil
		end
	end

	-- Flat entities (objects/emitters/interactables/exits/decals): one small
	-- square icon per entity, same pool/cull pattern as vertices/edges,
	-- colored per kind (ENTITY_COLORS) so they read distinctly from vertices
	-- and from each other. Wall decals have no top-level x,y of their own
	-- (edge-relative addressing) — the decal-drawing call site below resolves
	-- an icon position for them via SectorEditPicking2D.DecalPosition before
	-- calling this, so this generic helper still just reads e.x/e.y directly.
	local entityPresent = {}
	local function drawEntities(kind, entities)
		for id, e in pairs(entities) do
			-- Same live-ghost-preview override vertexPos(id) uses above: the
			-- dragged (single or group) entity's SCREEN position comes from
			-- the preview, not the document, until release.
			local key = kind .. ":" .. id
			local ex, ey = e.x, e.y
			local ov = eOverride[key]
			if ov then
				ex, ey = ov[1], ov[2]
			end
			local sx, sy = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, ex, ey)
			local label = self._entityLabels[key]
			if not label then
				label = Instance.new("Frame")
				label.Name            = "Entity_" .. key
				label.AnchorPoint      = Vector2.new(0.5, 0.5)
				label.Size             = scaleSize(ENTITY_PX, ENTITY_PX)
				label.BorderSizePixel  = 0
				label.ZIndex           = 67
				label.Parent           = self._container
				self._entityLabels[key] = label
			end
			label.Position = scalePos(sx, sy)
			label.BackgroundColor3 = if entSel[key] then COL_SEL else ENTITY_COLORS[kind]
			entityPresent[key] = true
		end
	end
	drawEntities("object", doc:Objects())
	drawEntities("emitter", doc:Emitters())
	drawEntities("interactable", doc:Interactables())
	drawEntities("exit", doc:Exits())
	drawEntities("sound", doc:Sounds())
	drawEntities("camcue", doc:CamCues())
	do
		-- Every decal now gets an icon (both surfaces) — wall decals resolve
		-- via DecalPosition to the center of their placed quad, the same
		-- resolver _pickPrecise uses, so a wall decal's icon and its click
		-- target can never drift apart. Still view/select-only for wall
		-- decals in 2-D: see _isEntityDraggable below for the drag refusal.
		local decalIcons = {}
		for id, d in pairs(doc:Decals()) do
			local x, y = SectorEditPicking2D.DecalPosition(doc, d)
			decalIcons[id] = { x = x, y = y }
		end
		drawEntities("decal", decalIcons)
	end
	for key, label in pairs(self._entityLabels) do
		if not entityPresent[key] then
			label:Destroy()
			self._entityLabels[key] = nil
		end
	end

	self:_drawSectorPreview(camX, camY, zoom)
end

-- Ghost polygon for an in-progress draw (sector or hole): one small square
-- per placed point plus a segment between each consecutive pair, EXACTLY
-- the same pooled create/reposition/cull convention as vertices/edges above
-- (keyed by point/segment index, not a document id, since these points
-- aren't document vertices yet). A final "rubber band" segment always runs
-- from the last placed point to the LIVE mouse position, so the not-yet-
-- placed edge is visible before it's committed. Both label sets are always
-- culled down to whatever's actually present this frame — including down to
-- nothing at all the moment drawing stops, since `pointPresent`/`segPresent`
-- simply stay empty when self._drawKind is nil.
function SectorEditOverlay:_drawSectorPreview(camX, camY, zoom)
	local pointPresent = {}
	local segPresent = {}
	if self._drawKind then
		local pts = self._drawPoints
		for i, p in ipairs(pts) do
			local sx, sy = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, p.x, p.y)
			local label = self._drawPointLabels[i]
			if not label then
				label = Instance.new("Frame")
				label.Name             = "DrawPoint_" .. i
				label.AnchorPoint      = Vector2.new(0.5, 0.5)
				label.Size             = scaleSize(VERTEX_PX, VERTEX_PX)
				label.BackgroundColor3 = COL_SEL
				label.BorderSizePixel  = 0
				label.ZIndex           = 67
				label.Parent           = self._container
				self._drawPointLabels[i] = label
			end
			label.Position = scalePos(sx, sy)
			pointPresent[i] = true
		end

		local function drawSeg(key, x1, y1, x2, y2)
			local sx1, sy1 = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, x1, y1)
			local sx2, sy2 = SectorEditPicking2D.WorldToScreen(camX, camY, zoom, x2, y2)
			local dx, dy = sx2 - sx1, sy2 - sy1
			local len = math.sqrt(dx * dx + dy * dy)
			local label = self._drawEdgeLabels[key]
			if not label then
				label = Instance.new("Frame")
				label.Name             = "DrawEdge_" .. tostring(key)
				label.AnchorPoint      = Vector2.new(0.5, 0.5)
				label.BackgroundColor3 = COL_SEL
				label.BorderSizePixel  = 0
				label.ZIndex           = 66
				label.Parent           = self._container
				self._drawEdgeLabels[key] = label
			end
			label.Size     = scaleSize(len, 1)
			label.Position = scalePos((sx1 + sx2) / 2, (sy1 + sy2) / 2)
			label.Rotation = math.deg(math.atan2(dy, dx))
			segPresent[key] = true
		end
		for i = 1, #pts - 1 do
			drawSeg(i, pts[i].x, pts[i].y, pts[i + 1].x, pts[i + 1].y)
		end
		if #pts >= 1 then
			local mwx, mwy = self:_mouseWorldPos()
			drawSeg("rubber", pts[#pts].x, pts[#pts].y, mwx, mwy)
		end
	end

	for key, label in pairs(self._drawPointLabels) do
		if not pointPresent[key] then
			label:Destroy()
			self._drawPointLabels[key] = nil
		end
	end
	for key, label in pairs(self._drawEdgeLabels) do
		if not segPresent[key] then
			label:Destroy()
			self._drawEdgeLabels[key] = nil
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

	-- WASD camera pan (top-down editing only — the overlay stays constructed
	-- but hidden/no-op-visible while FP editing owns the camera via its own
	-- free-fly WASD, and this would otherwise silently drag the top-down
	-- camera off-screen while flying around in FP, only to surprise the
	-- author with a jump back to it later). Skipped while a TextBox has
	-- focus (property panel fields, the grid-snap box, the keybind search
	-- box) so typing "w"/"a"/"s"/"d" there doesn't also pan the view — same
	-- guard-against-overlapping-input-modes discipline paint mode/K-unlock
	-- already follow elsewhere in this file. Also skipped mid-middle-drag:
	-- that handler already assigns self._camX/Y directly off the mouse each
	-- move event, and fighting it with a second continuous writer every
	-- frame would just judder.
	if self._container.Visible and not self._panning and not UserInputService:GetFocusedTextBox() then
		local dx, dy = 0, 0
		if UserInputService:IsKeyDown(Enum.KeyCode.D) then dx += 1 end
		if UserInputService:IsKeyDown(Enum.KeyCode.A) then dx -= 1 end
		if UserInputService:IsKeyDown(Enum.KeyCode.S) then dy += 1 end
		if UserInputService:IsKeyDown(Enum.KeyCode.W) then dy -= 1 end
		if dx ~= 0 or dy ~= 0 then
			if dx ~= 0 and dy ~= 0 then
				-- Normalize so a diagonal hold isn't sqrt(2)x faster.
				local inv = 1 / math.sqrt(2)
				dx *= inv
				dy *= inv
			end
			local move = KEY_PAN_SPEED * dt / self._zoom
			self._camX += dx * move
			self._camY += dy * move
		end
	end

	self:_redraw()
end

function SectorEditOverlay:Destroy()
	for _, conn in ipairs(self._conns) do
		conn:Disconnect()
	end
	self._container:Destroy()
end

return SectorEditOverlay
