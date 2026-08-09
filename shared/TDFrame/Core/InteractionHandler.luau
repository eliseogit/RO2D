-- InteractionHandler: resolves interact-key presses into dialogue or room exits.
-- On press it checks for an interactable or exit tile one tile ahead of the player,
-- using the player's current facing direction. In FP mode a FPController is injected
-- as the facing provider so interaction works without the 2D player controller.
local UserInputService = game:GetService("UserInputService")

-- Multiple keys trigger interaction for accessibility (Z, Enter, or E).
local INTERACT_KEYS = {Enum.KeyCode.Z, Enum.KeyCode.Return, Enum.KeyCode.E}
local TILE_SIZE     = 16

local InteractionHandler = {}
InteractionHandler.__index = InteractionHandler

function InteractionHandler.new(entity, playerController, roomData, dialogueBox, onExit)
	local self = setmetatable({}, InteractionHandler)
	self._entity           = entity
	self._playerController = playerController
	self._interactables    = roomData.interactables or {}
	self._exits            = roomData.exits or {}
	self._dialogueBox      = dialogueBox
	self._onExit           = onExit

	UserInputService.InputBegan:Connect(function(input, gameProcessed)
		-- gameProcessed is true when the engine consumed the input (e.g. typing in a TextBox).
		if gameProcessed then return end
		for _, key in INTERACT_KEYS do
			if input.KeyCode == key then
				self:_onPressed()
				break
			end
		end
	end)

	return self
end

function InteractionHandler:SetRoom(roomData)
	self._interactables = roomData.interactables or {}
	self._exits         = roomData.exits or {}
end

-- SetFacingProvider lets FPController supply the facing direction in FP mode.
-- Pass nil to revert to the default PlayerController-based facing.
function InteractionHandler:SetFacingProvider(controller)
	self._facingProvider = controller
end

-- SetSpriteManager registers the sprite manager whose interactable instances should
-- be considered alongside tile interactables and exits. Re-call after a room swap
-- so the handler keeps pointing at the live SpriteManager for the new room.
function InteractionHandler:SetSpriteManager(spriteManager)
	self._spriteManager = spriteManager
end

-- SetCueCallback registers fn(cue) fired on interaction events — "interact"
-- when a press actually triggers an interactable/sprite (not on empty
-- presses), "advance" when a press advances open dialogue. Injected (same
-- setter pattern as SetFacingProvider/SetSpriteManager above) because this
-- handler owns its OWN InputBegan connection, so the caller can't observe
-- presses externally; GameManager wires this to the audio system's UI blips.
function InteractionHandler:SetCueCallback(fn)
	self._cue = fn
end

-- SetContextProvider registers fn(spriteInstance) -> ctx, the single argument
-- handed to a sprite's `onInteract` callback. Injected for the same reason as
-- SetCueCallback above: this handler stays unaware of the audio system (and of
-- whatever else a future ctx exposes) — GameManager owns those live references
-- and decides what a config-authored callback is allowed to reach.
--
-- Config/Sprites.luau can't require its way to the audio system: AudioManager
-- is a class, and the live instance is constructed in GameManager.Init, so a
-- config module has no path to it. This context table IS that path.
function InteractionHandler:SetContextProvider(fn)
	self._contextProvider = fn
end

function InteractionHandler:GetNearbyInteractable()
	if self._dialogueBox:IsActive() then return nil end
	local x, y     = self._entity:GetPosition()
	-- Dual-mode facing: FPController in FP mode, PlayerController in 2D mode.
	local provider = self._facingProvider or self._playerController
	local facing   = provider:GetFacing()
	-- checkX/checkY: pixel center of the tile directly ahead in the facing direction.
	local checkX = x + (if facing == "right" then TILE_SIZE elseif facing == "left" then -TILE_SIZE else 0)
	local checkY = y + (if facing == "down"  then TILE_SIZE elseif facing == "up"   then -TILE_SIZE else 0)
	-- Manhattan proximity: within one tile's width in both axes counts as "in front of".
	for _, obj in self._interactables do
		if math.abs(obj.x - checkX) < TILE_SIZE and math.abs(obj.y - checkY) < TILE_SIZE then
			return obj
		end
	end
	-- Sprite interactables: omnidirectional radius around the player, not tile-ahead,
	-- so the prompt indicator surfaces from any approach angle.
	if self._spriteManager then
		local nearbySprites = self._spriteManager:GetNearbyInteractables(x, y, 24)
		if #nearbySprites > 0 then
			return nearbySprites[1]
		end
	end
	for _, exit in self._exits do
		if math.abs(exit.x - checkX) < TILE_SIZE and math.abs(exit.y - checkY) <= TILE_SIZE then
			return exit
		end
	end
	return nil
end

function InteractionHandler:_onPressed()
	-- If dialogue is open, Z key advances it rather than checking the world.
	if self._dialogueBox:IsActive() then
		if self._cue then
			self._cue("advance")
		end
		self._dialogueBox:Advance()
		return
	end

	-- Otherwise check for an interactable one tile ahead of the player.
	local x, y     = self._entity:GetPosition()
	-- Same dual-mode facing pattern used in GetNearbyInteractable.
	local provider = self._facingProvider or self._playerController
	local facing   = provider:GetFacing()

	local checkX = x + (if facing == "right" then TILE_SIZE elseif facing == "left" then -TILE_SIZE else 0)
	local checkY = y + (if facing == "down"  then TILE_SIZE elseif facing == "up"   then -TILE_SIZE else 0)

	for _, obj in self._interactables do
		if math.abs(obj.x - checkX) < TILE_SIZE and math.abs(obj.y - checkY) < TILE_SIZE then
			if self._cue then
				self._cue("interact")
			end
			self._dialogueBox:Show(obj.dialogue)
			return
		end
	end
	-- Sprite interactables: same omnidirectional radius as GetNearbyInteractable, so
	-- pressing Z near a sprite triggers it from any approach angle. First match wins.
	if self._spriteManager then
		local nearbySprites = self._spriteManager:GetNearbyInteractables(x, y, 24)
		for _, inst in ipairs(nearbySprites) do
			if self._cue then
				self._cue("interact")
			end
			-- onInteract receives the interaction context (SetContextProvider).
			-- Built lazily inside the wrapper so the dialogue path resolves it
			-- at completion time, not at press time. Callbacks written before
			-- ctx existed take no arguments and simply ignore it.
			local onInteract = inst.onInteract
			local fire = onInteract and function()
				onInteract(self._contextProvider and self._contextProvider(inst) or nil)
			end
			if inst.dialogue then
				self._dialogueBox:Show(inst.dialogue, fire)
			elseif fire then
				fire()
			end
			return
		end
	end
	for _, exit in self._exits do
		if math.abs(exit.x - checkX) < TILE_SIZE and math.abs(exit.y - checkY) <= TILE_SIZE then
			if self._onExit then self._onExit(exit) end
			return
		end
	end
end

return InteractionHandler