-- PlayerEntity: owns the ImageLabel sprite and drives sprite sheet animation.
-- Position is stored as raw pixels in room space (not canvas scale), and converted
-- to UDim2 scale on every SetPosition call so the sprite always aligns with the
-- collision grid regardless of room size.
-- Sheet/frame constants and the ANIMATIONS frame table live in PlayerAnimations so
-- remote players can reuse them; the values below are pulled from that module.
local PlayerAnimations = require(script.Parent.PlayerAnimations)

local SHEET      = PlayerAnimations.SHEET
local FRAME_W    = PlayerAnimations.FRAME_W   -- pixel width of one frame
local FRAME_H    = PlayerAnimations.FRAME_H   -- pixel height of one frame
local ANIMATIONS = PlayerAnimations.ANIMATIONS
local WALK_FPS   = PlayerAnimations.WALK_FPS   -- frames per second while walking
local IDLE_FPS   = PlayerAnimations.IDLE_FPS   -- frames per second while idle (single frame states)
local DISPLAY_W  = 32   -- display width in pixels (set 32)
local DISPLAY_H  = 32   -- display height in pixels (set 32)

local PlayerEntity = {}
PlayerEntity.__index = PlayerEntity

function PlayerEntity.new(canvas: Frame, startX: number, startY: number, roomData)
	local self = setmetatable({}, PlayerEntity)

	self._x         = startX
	self._y         = startY
	-- _roomW/_roomH: total pixel dimensions of the room. Stored so pixel positions
	-- can be divided by them to produce the [0,1] scale values UDim2.fromScale expects.
	self._roomW     = roomData.cols * roomData.tileSize
	self._roomH     = roomData.rows * roomData.tileSize
	self._state     = "idle_down"
	self._animFrame = 1
	self._animTimer = 0  -- accumulates dt; triggers frame advance when ≥ 1/fps

	local label = Instance.new("ImageLabel")
	label.Name                   = "Player"
	-- Size as fraction of room: DISPLAY_W/DISPLAY_H over room dimensions = fraction [0,1].
	label.Size                   = UDim2.fromScale(DISPLAY_W / self._roomW, DISPLAY_H / self._roomH)
	-- AnchorPoint (0.5, 0.5) centers the label on its Position, so (x,y) is the sprite center,
	-- matching the collision origin used by PlayerController.
	label.AnchorPoint            = Vector2.new(0.5, 0.5)
	label.BackgroundTransparency = 1
	-- Image and ImageRectSize are set once and never changed after construction.
	label.Image                  = SHEET
	label.ImageRectSize          = Vector2.new(FRAME_W, FRAME_H)
	label.ImageRectOffset        = ANIMATIONS["idle_down"][1]
	label.Position               = UDim2.fromScale(startX / self._roomW, startY / self._roomH)
	label.ZIndex                 = 10
	label.Parent                 = canvas

	self._label = label

	return self
end

function PlayerEntity:SetPosition(x: number, y: number)
	self._x = x
	self._y = y
	-- Divide pixel coords by room dimensions to get [0,1] scale for UDim2.
	self._label.Position = UDim2.fromScale(x / self._roomW, y / self._roomH)
end

function PlayerEntity:SetRoomSize(w: number, h: number)
	self._roomW = w
	self._roomH = h
	self._label.Size = UDim2.fromScale(DISPLAY_W / w, DISPLAY_H / h)
	self:SetPosition(self._x, self._y)
end

function PlayerEntity:GetPosition(): (number, number)
	return self._x, self._y
end

-- Resets animation to frame 1 whenever the state changes.
-- Early-return when state is unchanged avoids resetting a mid-cycle animation.
function PlayerEntity:SetDirection(state: string)
	if state == self._state then return end
	local frames = ANIMATIONS[state]
	if not frames then return end
	self._state     = state
	self._animFrame = 1
	self._animTimer = 0
	self._label.ImageRectOffset = frames[1]
end

-- Advances the frame cycle. Called every Heartbeat from GameManager.
function PlayerEntity:Update(dt: number)
	local frames = ANIMATIONS[self._state]
	if not frames or #frames <= 1 then return end  -- single-frame states never animate

	-- sub(1,5)=="idle_" distinguishes idle from walk states without an extra lookup table.
	local fps = if self._state:sub(1, 5) == "idle_" then IDLE_FPS else WALK_FPS
	self._animTimer += dt

	if self._animTimer >= 1 / fps then
		self._animTimer -= 1 / fps  -- subtract (not reset) to preserve carry-over time
		-- (frame % #frames) wraps to 0-based, then +1 restores 1-based index, cycling 1→2→…→N→1.
		self._animFrame = (self._animFrame % #frames) + 1
		self._label.ImageRectOffset = frames[self._animFrame]
	end
end

-- Tints the sprite by an environmental brightness scalar [0, 1] (1 = untinted). Multiplies the sheet
-- texture the same way ObjectRenderer shades other sprites, so the local player sits in the same
-- lighting as everything else in the top-down view. Called each frame by GameManager.
function PlayerEntity:SetBrightness(b: number)
	self._label.ImageColor3 = Color3.new(b, b, b)
end

function PlayerEntity:GetLabel(): ImageLabel
	return self._label
end

return PlayerEntity
