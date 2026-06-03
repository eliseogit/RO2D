-- PlayerEntity: owns the ImageLabel sprite and drives sprite sheet animation.
-- Position is stored as raw pixels in room space (not canvas scale), and converted
-- to UDim2 scale on every SetPosition call so the sprite always aligns with the
-- collision grid regardless of room size.
local SHEET     = "rbxassetid://105083021677710"
local FRAME_W   = 24   -- pixel width of one frame
local FRAME_H   = 32   -- pixel height of one frame
local DISPLAY_W = 32   -- display width in pixels (was 32)
local DISPLAY_H = 32   -- display height in pixels
local WALK_FPS  = 8    -- frames per second while walking
local IDLE_FPS  = 4    -- frames per second while idle (single frame states, kept for future use)

local PlayerEntity = {}
PlayerEntity.__index = PlayerEntity

-- Walk cycle: col1 (arm A) -> col2 (idle/neutral) -> col3 (arm B) -> col2 (idle/neutral) -> repeat
-- Idle: col2 only — neutral standing pose, single frame, no cycling
-- ImageRectOffset = Vector2.new((col-1)*FRAME_W, (row-1)*FRAME_H)
local ANIMATIONS = {
	up         = { Vector2.new(0,0),  Vector2.new(24,0),  Vector2.new(48,0),  Vector2.new(24,0)  },
	right      = { Vector2.new(0,32), Vector2.new(24,32), Vector2.new(48,32), Vector2.new(24,32) },
	down       = { Vector2.new(0,64+1), Vector2.new(24,64), Vector2.new(48,64), Vector2.new(24,64) },
	left       = { Vector2.new(0,96), Vector2.new(24,96), Vector2.new(48,96), Vector2.new(24,96) },
	idle_up    = { Vector2.new(24, 0)  },
	idle_right = { Vector2.new(24, 32) },
	idle_down  = { Vector2.new(24, 64) },
	idle_left  = { Vector2.new(24, 96) },
}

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

function PlayerEntity:GetLabel(): ImageLabel
	return self._label
end

return PlayerEntity
