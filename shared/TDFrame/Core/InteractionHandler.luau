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
			self._dialogueBox:Show(obj.dialogue)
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