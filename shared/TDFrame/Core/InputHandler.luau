-- InputHandler: translates raw key state into a normalized direction Vector2.
-- It is stateless — GetMoveVector() polls the current frame's key state every call
-- rather than tracking press/release events, which keeps it in sync with Heartbeat.
local UserInputService = game:GetService("UserInputService")

local InputHandler = {}
InputHandler.__index = InputHandler

-- Y=-1 for W/Up because Roblox screen space has Y increasing downward.
-- 'Forward' in game space (up on screen) therefore corresponds to -Y.
local KEY_VECTORS: {[Enum.KeyCode]: Vector2} = {
	[Enum.KeyCode.W]    = Vector2.new( 0, -1),
	[Enum.KeyCode.S]    = Vector2.new( 0,  1),
	[Enum.KeyCode.A]    = Vector2.new(-1,  0),
	[Enum.KeyCode.D]    = Vector2.new( 1,  0),
	[Enum.KeyCode.Up]   = Vector2.new( 0, -1),
	[Enum.KeyCode.Down] = Vector2.new( 0,  1),
	[Enum.KeyCode.Left] = Vector2.new(-1,  0),
	[Enum.KeyCode.Right]= Vector2.new( 1,  0),
}

function InputHandler.new()
	return setmetatable({}, InputHandler)
end

-- Optional MobileControls reference; its joystick vector is summed into the move vector.
function InputHandler:SetMobileControls(mobileControls)
	self._mobileControls = mobileControls
end

-- Returns a raw (possibly diagonal) direction vector with components in {-1, 0, 1}.
-- Normalization of diagonals is the responsibility of PlayerController.
-- In FP mode, X is strafe and -Y is forward (FPController interprets the same vector).
function InputHandler:GetMoveVector(): Vector2
	local x = 0
	local y = 0
	for keyCode, vec in KEY_VECTORS do
		if UserInputService:IsKeyDown(keyCode) then
			x += vec.X
			y += vec.Y
		end
	end
	if self._mobileControls then
		local mv = self._mobileControls:GetMoveVector()
		x += mv.X
		y += mv.Y
	end
	-- Clamp to [-1, 1] in case opposing keys are both held (W+S → sums to 0 naturally,
	-- but extra keys added in the future could exceed 1 without this guard).
	x = math.clamp(x, -1, 1)
	y = math.clamp(y, -1, 1)
	return Vector2.new(x, y)
end

return InputHandler
