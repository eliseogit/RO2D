-- RemoteEntityManager: CLIENT-SIDE tracker and state source for OTHER players.
-- Holds each tracked remote player's last known position/facing and exposes their
-- visual state in the same shape SpriteManager:GetSpriteStates() produces, so the
-- existing ObjectRenderer (2D) and FPRenderer (FP) pipelines draw them with no
-- per-renderer special-casing.
--
-- Smoothing uses snapshot interpolation: when a new position arrives the current
-- render position is captured as the segment's fixed "from" point (fromX/fromY) and
-- the received position becomes the target (targetX/targetY). A 0→1 progress timer
-- (interpT) advanced over UPDATE_INTERVAL linearly blends from → target, producing
-- constant-velocity motion between packets (no easing stutter, unlike an exponential
-- lerp that never quite reaches the target before the next packet). renderX/renderY
-- hold the blended display position. direction/isMoving are used directly; the walk
-- cycle is advanced locally per entry from isMoving + direction so the network never
-- sends per-frame indices.
local PlayerAnimations = require(script.Parent.Parent.Player.PlayerAnimations)

-- Send window the interpolation spans: matches the 10Hz position broadcast rate, so
-- a fresh target is reached just as the next one is expected to arrive.
local UPDATE_INTERVAL = 0.1

-- Synthetic sprite definition shared by every remote player. width/height (2x2
-- tiles = the 32px readability-oversized 2-D convention) size the TOP-DOWN
-- sprite like the local player's. billboardWidth/Height size the 3-D billboard
-- instead: 1 tile tall = the 12px-ish physical player height in the native
-- world (a 2-tile billboard would tower over the 1-tile walls), 0.75 wide to
-- keep the 24:32 frame aspect. collision=false keeps remote players out of the
-- collision systems entirely.
local REMOTE_PLAYER_DEF = {
	width           = 2,
	height          = 2,
	billboardWidth  = 0.75,
	billboardHeight = 1,
	collision       = false,
}

local RemoteEntityManager = {}
RemoteEntityManager.__index = RemoteEntityManager

-- worldContainer mirrors ObjectRenderer's constructor; stored for parity with the
-- other renderers. Drawing flows through the shared renderers via GetStates(), so
-- nothing is parented here.
function RemoteEntityManager.new(worldContainer)
	local self = setmetatable({}, RemoteEntityManager)
	self._container = worldContainer
	-- [Player] = { fromX, fromY, targetX, targetY, renderX, renderY, interpT,
	--              direction, isMoving, animTimer, frameIndex }
	self._entries   = {}
	return self
end

-- Called from PlayerRoomChange.OnClientEvent. `leaving` removes the entry (the
-- player left our room / disconnected); otherwise add or overwrite it. x/y/direction/
-- isMoving may be nil for the "here's who's already here" snapshot when the other
-- player hasn't moved yet — default to (0, 0, "down", false). A new entry snaps to
-- the received position (interpT=1) so it appears in place rather than sliding in
-- from (0, 0). fromX/fromY are seeded to the spawn position so the first Update has
-- valid numbers before any position packet arrives.
function RemoteEntityManager:HandleRoomChange(payload)
	if not payload or not payload.player then return end

	if payload.leaving then
		self._entries[payload.player] = nil
		return
	end

	local x = payload.x or 0
	local y = payload.y or 0
	self._entries[payload.player] = {
		fromX      = x,   fromY      = y,
		targetX    = x,   targetY    = y,
		renderX    = x,   renderY    = y,   -- start fully at received pos
		interpT    = 1,                     -- no interpolation on spawn
		direction  = payload.direction or "down",
		isMoving   = payload.isMoving or false,
		animTimer  = 0,
		frameIndex = 1,
	}
end

-- Called from PlayerPositionUpdate.OnClientEvent. Starts a new interpolation segment
-- from the current render position toward the received target. Ignores updates for
-- untracked players, guarding against a position packet arriving before its
-- room-join packet.
function RemoteEntityManager:HandlePositionUpdate(player, x, y, direction, isMoving)
	local entry = self._entries[player]
	if not entry then return end
	-- Capture the current render position as this segment's fixed "from" point, then
	-- aim at the new target and restart progress.
	entry.fromX     = entry.renderX
	entry.fromY     = entry.renderY
	entry.targetX   = x
	entry.targetY   = y
	entry.interpT   = 0
	entry.direction = direction
	entry.isMoving  = isMoving or false
end

-- Called once per Heartbeat from GameManager. Advances each entry's snapshot
-- interpolation toward its target and steps the walk-cycle animation. Mirrors
-- PlayerEntity's frame-advance (WALK_FPS) so remote and local players animate alike.
function RemoteEntityManager:Update(dt)
	for _, entry in pairs(self._entries) do
		-- Snapshot interpolation: advance progress across the fixed send window and
		-- linearly blend from the segment's fixed "from" point toward the target.
		-- interpT clamps at 1 so the sprite holds at the target if the next packet
		-- is late.
		entry.interpT = math.min(entry.interpT + dt / UPDATE_INTERVAL, 1)
		entry.renderX = entry.fromX + (entry.targetX - entry.fromX) * entry.interpT
		entry.renderY = entry.fromY + (entry.targetY - entry.fromY) * entry.interpT

		-- Walk-cycle animation (same WALK_FPS frame stepping as PlayerEntity:Update).
		if entry.isMoving then
			entry.animTimer += dt
			local frames     = PlayerAnimations.ANIMATIONS[entry.direction]
				or PlayerAnimations.ANIMATIONS.down
			local frameCount = #frames
			entry.frameIndex = math.floor(entry.animTimer * PlayerAnimations.WALK_FPS) % frameCount + 1
		else
			-- Idle states are a single frame; hold frame 1 and reset the timer so the
			-- next walk starts cleanly from the top of the cycle.
			entry.animTimer  = 0
			entry.frameIndex = 1
		end
	end
end

-- Returns an array of sprite states (same shape as SpriteManager:GetSpriteStates)
-- for every tracked remote player, reflecting the current smoothed position and
-- live walk/idle animation frame. Selects the sheet offset the same way
-- PlayerEntity picks its ImageRectOffset: walk frames when moving, the single idle
-- frame otherwise.
function RemoteEntityManager:GetStates()
	local states = {}
	for player, entry in pairs(self._entries) do
		states[#states + 1] = {
			id             = tostring(player.UserId),
			type           = "remotePlayer",
			-- renderX/renderY are the player-convention CENTER (matches PlayerEntity
			-- AnchorPoint 0.5,0.5 and FPRenderer projection, which treats x/y as the
			-- sprite center). Passed through unmodified; centerAnchored=true below makes
			-- ObjectRenderer anchor at (0.5,0.5) so the 2D draw lands on that same center.
			x              = entry.renderX,
			y              = entry.renderY,
			spriteDef      = REMOTE_PLAYER_DEF,
			direction      = entry.direction,
			frameIndex     = entry.frameIndex,
			isMoving       = entry.isMoving,
			-- Tells ObjectRenderer to anchor at (0.5,0.5) instead of the (0.5,1) "feet"
			-- default, so the sprite centers on the (x, y) above — which is already the
			-- sprite CENTER (no y-offset applied). Keep this paired with the un-offset
			-- y above: adding a +FRAME_H/2 offset here would double-shift the sprite down.
			centerAnchored = true,
			-- Tells resolveViewAngles in GameManager to apply view-relative frame
			-- selection for this state in FP view (Doom-style rotation). Lives at the
			-- top level (not inside spriteDef) so the resolver tells remote players
			-- apart from room sprites; it reads `direction` as the reference facing.
			viewAngles     = PlayerAnimations.VIEW_ANGLES,
			asset          = {
				kind      = "sheet",
				sheet     = PlayerAnimations.SHEET,
				frameSize = Vector2.new(PlayerAnimations.FRAME_W, PlayerAnimations.FRAME_H),
				offset    = (
					if entry.isMoving
						then (PlayerAnimations.ANIMATIONS[entry.direction]
							or PlayerAnimations.ANIMATIONS.down)[entry.frameIndex]
						else (PlayerAnimations.ANIMATIONS["idle_" .. entry.direction]
							or PlayerAnimations.ANIMATIONS.idle_down)[1]
				),
			},
		}
	end
	return states
end

-- Drops every tracked remote player. Called on local room transitions so entities
-- from the old room don't linger as frozen ghosts — the post-transition snapshot
-- exchange repopulates whoever is actually in the new room.
function RemoteEntityManager:ClearAll()
	table.clear(self._entries)
end

return RemoteEntityManager
