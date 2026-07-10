-- ObjectRenderer: renders billboard sprite instances in the 2D topdown view.
-- One ImageLabel per sprite instance, allocated in LoadRoom and mutated each
-- Update() call — no Instance.new() in the hot path.
-- Y-sorting: ZIndex is recalculated each frame from world Y position so sprites
-- closer to the bottom of the screen render in front of sprites higher up,
-- matching how RPG games like Undertale/Omori handle depth.
-- Sprites scale with tileSize * displayScale to stay proportional to the tile grid.

-- Shared brightness math (same module FPRenderer uses) so top-down sprites light identically to
-- FP sprites — no jarring shift when switching views.
local Lighting = require(script.Parent.Lighting)

local ObjectRenderer = {}
ObjectRenderer.__index = ObjectRenderer

-- Base ZIndex for sprites. Player is at ZIndex 10; sprites sort around it via Y offset.
local BASE_ZINDEX = 5

-- Hitbox overlay constants. ZIndex is well above the max sprite ZIndex
-- (BASE_ZINDEX + worldY/tileSize) and still below the pause/title overlays (>=85).
local HITBOX_ZINDEX         = 80
local HITBOX_BORDER_COLOR   = Color3.fromRGB(255, 0, 0)
local PLAYER_COLLIDER_COLOR = Color3.fromRGB(0,   255, 0)
local HITBOX_BORDER_PX      = 2

-- Resolves the optional spriteDef.collider table the same way SpriteManager does,
-- so the overlay always matches the AABB the controllers collide against.
local function resolveCollider(def)
	local c  = def.collider
	local hw = ((c and c.width)  or 16) / 2
	local hh = ((c and c.height) or 16) / 2
	local ox = (c and c.offsetX) or 0
	local oy = (c and c.offsetY) or 0
	return hw, hh, ox, oy
end

-- Converts a world Y position to a ZIndex offset for Y-sorting.
-- Higher Y (lower on screen) = higher ZIndex = renders in front.
local function yToZIndex(worldY, tileSize)
	return BASE_ZINDEX + math.floor(worldY / tileSize)
end

function ObjectRenderer.new(worldContainer, roomData, spriteStates)
	local self = setmetatable({}, ObjectRenderer)
	self._container      = worldContainer
	self._labels         = {}    -- map of spriteState.id -> ImageLabel
	self._hitboxes       = {}    -- map of spriteState.id -> Frame (debug overlay)
	self._playerHitbox   = nil   -- single Frame for the player AABB, lazily created
	self._hitboxVisible  = false -- toggled by GameManager via SetHitboxVisible
	self._hiddenForFP    = false -- set by Hide/Show so hitboxes track world visibility
	self._roomW          = 0
	self._roomH          = 0
	self._tileSize       = 16
	self._displayScale   = 1
	self._lightingCfg    = nil   -- set via SetLightingConfig(); nil = no tint (full brightness)
	self._emitterMap     = nil   -- set via SetEmitters(); combined static+dynamic lightmap (unused for sprites)
	self._spriteBaseMap  = nil   -- set via SetSpriteEmitters(); STATIC-only lightmap for sprite lighting
	self._dynamicEmitters = nil  -- set via SetSpriteEmitters(); live dynamic emitters, summed per sprite (skip self)
	self:LoadRoom(roomData, spriteStates)
	return self
end

-- Stores the live LightingConfig table (same instance FPRenderer holds); held by reference so
-- debug-panel edits take effect on the next Update.
function ObjectRenderer:SetLightingConfig(cfg)
	self._lightingCfg = cfg
end

-- Stores the baked static-emitter lightmap for this room (from Lighting.bakeEmitters); held by
-- reference. nil = the room has no emitters, so sprites get no emitter contribution.
function ObjectRenderer:SetEmitters(map)
	self._emitterMap = map
end

-- Sprite lighting sources, separate from the surface map so a player is NOT lit by their own flashlight.
-- staticMap = the room's baked static emitters; dynamicList = live remote-player emitters (each tagged
-- with `id`), summed per sprite excluding the sprite's own id. Either may be nil.
function ObjectRenderer:SetSpriteEmitters(staticMap, dynamicList)
	self._spriteBaseMap   = staticMap
	self._dynamicEmitters = dynamicList
end

-- Destroys all existing sprite labels and creates new ones for the new room.
function ObjectRenderer:LoadRoom(roomData, spriteStates)
	-- Destroy existing labels.
	for _, label in pairs(self._labels) do
		label:Destroy()
	end
	self._labels = {}

	-- Hitbox frames are tied to sprite ids, which are reassigned per room.
	-- Destroy them too — Update() will rebuild on the next frame from the new collider set.
	for _, frame in pairs(self._hitboxes) do
		frame:Destroy()
	end
	self._hitboxes = {}

	-- Store room dimensions for world-to-scale conversion.
	self._tileSize     = roomData.tileSize or 16
	self._displayScale = roomData.displayScale or 1
	self._roomW        = roomData.cols * self._tileSize
	self._roomH        = roomData.rows * self._tileSize

	-- Allocate one ImageLabel per sprite instance.
	for _, state in ipairs(spriteStates) do
		local def = state.spriteDef
		-- Sprite display size in pixels: tile units * tileSize * displayScale.
		local pxW = def.width  * self._tileSize * self._displayScale
		local pxH = def.height * self._tileSize * self._displayScale

		local label = Instance.new("ImageLabel")
		label.Name                   = "Sprite_" .. state.id
		-- Default AnchorPoint (0.5, 1) = center bottom: the sprite stands on its
		-- world position ("feet"). centerAnchored states (e.g. remote players) treat
		-- (x, y) as the sprite CENTER instead, so anchor at (0.5, 0.5).
		label.AnchorPoint            = if state.centerAnchored then Vector2.new(0.5, 0.5) else Vector2.new(0.5, 1)
		label.Size                   = UDim2.fromScale(pxW / self._roomW, pxH / self._roomH)
		label.Position               = UDim2.fromScale(state.x / self._roomW, state.y / self._roomH)
		label.BackgroundTransparency = 1
		label.BorderSizePixel        = 0
		label.ZIndex                 = yToZIndex(state.y, self._tileSize)
		label.Parent                 = self._container

		-- Apply initial visual state.
		self:_applyAsset(label, state.asset, def)

		self._labels[state.id] = label
	end
end

-- Returns the existing label for a sprite state, or lazily creates one. Used by
-- Update() for sprites that appear at runtime rather than at LoadRoom (e.g. remote
-- players, who join/leave dynamically and so can't be pre-allocated). Mirrors the
-- per-sprite allocation in LoadRoom. Returns nil if the state carries no spriteDef.
function ObjectRenderer:_ensureLabel(state)
	local label = self._labels[state.id]
	if label then return label end

	local def = state.spriteDef
	if not def then return nil end

	local pxW = def.width  * self._tileSize * self._displayScale
	local pxH = def.height * self._tileSize * self._displayScale

	label = Instance.new("ImageLabel")
	label.Name                   = "Sprite_" .. tostring(state.id)
	-- Mirror LoadRoom: centerAnchored states (e.g. remote players) treat (x, y) as
	-- the sprite CENTER; everything else keeps the bottom-center "feet" default.
	label.AnchorPoint            = if state.centerAnchored then Vector2.new(0.5, 0.5) else Vector2.new(0.5, 1)
	label.Size                   = UDim2.fromScale(pxW / self._roomW, pxH / self._roomH)
	label.BackgroundTransparency = 1
	label.BorderSizePixel        = 0
	label.Visible                = not self._hiddenForFP
	label.Parent                 = self._container

	self._labels[state.id] = label
	return label
end

-- Applies asset data to a label — handles both single asset and sprite sheet patterns.
function ObjectRenderer:_applyAsset(label, assetData, def)
	if not assetData then
		label.Image = ""
		return
	end

	if assetData.kind == "sheet" then
		label.Image           = assetData.sheet     or ""
		label.ImageRectSize   = assetData.frameSize or Vector2.new(0, 0)
		label.ImageRectOffset = assetData.offset    or Vector2.new(0, 0)
		label.ScaleType       = Enum.ScaleType.Stretch
	else
		label.Image           = assetData.asset or ""
		label.ImageRectSize   = Vector2.new(0, 0)
		label.ImageRectOffset = Vector2.new(0, 0)
		label.ScaleType       = Enum.ScaleType.Stretch
	end
end

-- Called every Heartbeat from GameManager with fresh sprite states from SpriteManager.
-- Mutates existing labels — no allocation in this path (hitbox creation only fires when
-- the collider set actually changes, e.g. after LoadRoom).
-- The player position arguments are optional and only used by the debug overlay and lighting.
-- `facing` (radians, cardinal in 2-D) drives cone/flashlight modes; omit for no directional light.
function ObjectRenderer:Update(spriteStates, playerX, playerY, facing)
	-- Track which ids appear this frame so labels for departed dynamic sprites
	-- (e.g. a remote player who left the room) can be culled below. Room sprites
	-- are always present, so nothing is culled in the single-player path.
	local present = {}

	-- Per-sprite lighting is applied when a config is set and we have the player position.
	-- Matches FP's whole-sprite radial/cone/flashlight-wedge shading via the shared module.
	local cfg      = self._lightingCfg
	-- Disabled = fully flat: sprites render at full brightness (white tint), skipping computeBrightness.
	local disabled = cfg ~= nil and cfg.enabled == false
	local lit      = cfg ~= nil and playerX ~= nil and not disabled
	local posX     = if lit then playerX / self._tileSize else 0
	local posY     = if lit then playerY / self._tileSize else 0
	local face     = facing or 0
	local computeBrightness = Lighting.computeBrightness
	-- Emitter light for sprites: STATIC map + live OTHER players' flashlights (a player is never lit by
	-- their own beam — id match is skipped below), fog-gated by player→sprite distance like the overlay.
	local spriteMap      = self._spriteBaseMap
	local dynEmitters    = self._dynamicEmitters
	local sampleEmitters = Lighting.sampleEmitters
	local emitterContrib = Lighting.emitterContrib
	local maxDist        = Lighting.MAX_DIST

	for _, state in ipairs(spriteStates) do
		local label = self:_ensureLabel(state)
		if not label then continue end
		present[state.id] = true

		-- Update position.
		label.Position = UDim2.fromScale(
			state.x / self._roomW,
			state.y / self._roomH
		)

		-- Update Y-sort ZIndex.
		label.ZIndex = yToZIndex(state.y, self._tileSize)

		-- Update visual asset (frame/direction may have changed).
		self:_applyAsset(label, state.asset, state.spriteDef)

		-- Per-sprite brightness (side=0, no per-tile ambient; dist = euclidean player→sprite).
		if lit then
			local wx = state.x / self._tileSize
			local wy = state.y / self._tileSize
			local dx = wx - posX
			local dy = wy - posY
			local dist = math.sqrt(dx * dx + dy * dy)
			local b = computeBrightness(playerX, playerY, wx, wy, dist, 0, face, cfg, nil)
			if spriteMap or dynEmitters then
				local emitterTotal = if spriteMap then sampleEmitters(spriteMap, wx, wy) else 0
				if dynEmitters then
					for _, e in ipairs(dynEmitters) do
						if e.id ~= state.id then
							emitterTotal = emitterTotal + emitterContrib(
								e.ex, e.ey, wx, wy,
								e.radius, e.intensity, e.mode, e.facing, e.coneAngle, e.coneEdge
							)
						end
					end
				end
				b = b + math.clamp(1 - dist / maxDist, 0, 1) * emitterTotal
				if b > 1 then b = 1 end
			end
			label.ImageColor3 = Color3.new(b, b, b)
		elseif disabled then
			label.ImageColor3 = Color3.new(1, 1, 1)
		end
	end

	-- Cull labels whose ids are no longer present (departed remote players).
	for id, label in pairs(self._labels) do
		if not present[id] then
			label:Destroy()
			self._labels[id] = nil
		end
	end

	self:_updateHitboxes(spriteStates)
	if playerX then
		self:_updatePlayerHitbox(playerX, playerY)
	end
end

-- Maintains one outlined Frame per collision sprite, keyed by sprite id.
-- Creates a frame the first time a new collider id appears and destroys it once the
-- id is no longer present — so allocation only happens when the collider set changes.
-- Position and size refresh every frame because sprite positions may drift over time.
function ObjectRenderer:_updateHitboxes(spriteStates)
	local effectiveVisible = self._hitboxVisible and not self._hiddenForFP

	-- Track which sprite ids should currently own a hitbox so stale frames can be culled.
	local present = {}

	for _, state in ipairs(spriteStates) do
		local def = state.spriteDef
		if not def.collision then continue end

		present[state.id] = true
		local hw, hh, ox, oy = resolveCollider(def)

		local frame = self._hitboxes[state.id]
		if not frame then
			frame = Instance.new("Frame")
			frame.Name                   = "Hitbox_" .. state.id
			frame.BackgroundTransparency = 1                       -- no fill, outline only
			frame.ZIndex                 = HITBOX_ZINDEX
			frame.Visible                = effectiveVisible
			frame.Parent                 = self._container

			-- UIStroke renders independently of BackgroundTransparency, unlike the
			-- legacy BorderSizePixel which fails to draw on a fully transparent Frame.
			local stroke = Instance.new("UIStroke")
			stroke.Thickness       = HITBOX_BORDER_PX
			stroke.Color           = HITBOX_BORDER_COLOR
			stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
			stroke.Parent          = frame

			self._hitboxes[state.id]     = frame
		end

		frame.Size = UDim2.fromScale(
			(2 * hw) / self._roomW,
			(2 * hh) / self._roomH
		)
		frame.Position = UDim2.fromScale(
			(state.x + ox - hw) / self._roomW,
			(state.y + oy - hh) / self._roomH
		)
		frame.Visible = effectiveVisible
	end

	-- Cull hitboxes for sprite ids no longer in the collider set.
	for id, frame in pairs(self._hitboxes) do
		if not present[id] then
			frame:Destroy()
			self._hitboxes[id] = nil
		end
	end
end

-- Maintains a single green-outlined Frame at the player's AABB. The 14 px half-size
-- (full 28 px box) mirrors SPRITE_HALF in PlayerController so the overlay matches the
-- collision footprint exactly.
function ObjectRenderer:_updatePlayerHitbox(playerX, playerY)
	local SPRITE_HALF = 14

	local frame = self._playerHitbox
	if not frame then
		frame = Instance.new("Frame")
		frame.Name                   = "PlayerHitbox"
		frame.BackgroundTransparency = 1
		frame.ZIndex                 = HITBOX_ZINDEX
		frame.Visible                = self._hitboxVisible
		frame.Parent                 = self._container

		local stroke = Instance.new("UIStroke")
		stroke.Thickness       = HITBOX_BORDER_PX
		stroke.Color           = PLAYER_COLLIDER_COLOR
		stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
		stroke.Parent          = frame

		self._playerHitbox = frame
	end

	frame.Size = UDim2.fromScale(
		(2 * SPRITE_HALF) / self._roomW,
		(2 * SPRITE_HALF) / self._roomH
	)
	frame.Position = UDim2.fromScale(
		(playerX - SPRITE_HALF) / self._roomW,
		(playerY - SPRITE_HALF) / self._roomH
	)
	frame.Visible = self._hitboxVisible
end

-- Toggle for the debug hitbox overlay. Frames are kept alive so toggling is allocation-free.
function ObjectRenderer:SetHitboxVisible(visible: boolean)
	self._hitboxVisible = visible
	local effectiveVisible = visible and not self._hiddenForFP
	for _, frame in pairs(self._hitboxes) do
		frame.Visible = effectiveVisible
	end
	if self._playerHitbox then
		self._playerHitbox.Visible = visible
	end
end

function ObjectRenderer:IsHitboxVisible(): boolean
	return self._hitboxVisible
end

-- Hides all sprite labels — called when entering FP mode.
-- Hitbox overlay is a 2D-only debug aid, so it follows world visibility while
-- preserving the user's toggle for when 2D mode is restored.
function ObjectRenderer:Hide()
	for _, label in pairs(self._labels) do
		label.Visible = false
	end
	self._hiddenForFP = true
	for _, frame in pairs(self._hitboxes) do
		frame.Visible = false
	end
end

-- Shows all sprite labels — called when returning to 2D mode.
function ObjectRenderer:Show()
	for _, label in pairs(self._labels) do
		label.Visible = true
	end
	self._hiddenForFP = false
	for _, frame in pairs(self._hitboxes) do
		frame.Visible = self._hitboxVisible
	end
end

-- Destroys all labels — call when tearing down the renderer entirely.
function ObjectRenderer:Destroy()
	for _, label in pairs(self._labels) do
		label:Destroy()
	end
	self._labels = {}
	for _, frame in pairs(self._hitboxes) do
		frame:Destroy()
	end
	self._hitboxes = {}
	if self._playerHitbox then
		self._playerHitbox:Destroy()
		self._playerHitbox = nil
	end
	self._container = nil
end

return ObjectRenderer
