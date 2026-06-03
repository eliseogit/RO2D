--!native
-- FPController: first-person movement and look controller.
-- Yaw (horizontal look) and pitch (vertical look) are driven by mouse delta.
-- WASD provides forward/back/strafe movement relative to the current yaw angle.
-- Collision uses four-corner checking identical to PlayerController so positions
-- are always valid when switching back to 2-D mode.
local UserInputService = game:GetService("UserInputService")

local FPController = {}
FPController.__index = FPController

local MOVE_SPEED        = 100    -- px/sec; slightly slower than 2-D (120) for better FP feel
local MOUSE_SENSITIVITY = 0.003  -- radians per pixel of horizontal mouse delta
local PITCH_SENSITIVITY = 0.003  -- radians per pixel of vertical mouse delta
local MAX_PITCH         = math.pi / 3  -- + or -, 60 deg; beyond this strips collapse and view inverts
local CANVAS_H          = 540    -- used only in GetPitchOffset to compute horizon shift in pixels
local RADIUS            = 14     -- collision half-size; close to PlayerController SPRITE_HALF=15

-- Maps cardinal direction strings to radian angles matching the screen-space convention:
-- angle=0 faces +X (right), angle=pi/2 faces +Y (down, because Y increases downward).
local FACING_ANGLES = {
	right = 0,
	down  = math.pi / 2,
	left  = math.pi,
	up    = 3 * math.pi / 2,
}

function FPController.new(entity, roomManager)
	return setmetatable({
		_entity     = entity,
		_room       = roomManager,
		_x          = 0,          -- current pixel position in room space
		_y          = 0,
		_angle      = 0,          -- yaw in radians (horizontal look, wraps freely)
		_pitchAngle = 0,          -- pitch in radians, clamped to ±MAX_PITCH
	}, FPController)
end

function FPController:SetPosition(x, y) self._x = x ; self._y = y end
function FPController:GetPosition()      return self._x, self._y   end
function FPController:SetAngle(a)        self._angle = a            end
function FPController:GetAngle()         return self._angle         end

-- Initialises yaw from the 2-D player's cardinal facing when entering FP mode.
function FPController:SetFacingFromString(facing)
	self._angle = FACING_ANGLES[facing] or 0
end

-- Converts the continuous yaw angle to a cardinal string for InteractionHandler.
-- The circle [0, 2pi) is divided into four equal 90 degree sectors, each centred on a cardinal.
-- Normalise to [0, 2pi) first because _angle is never clamped and may be negative.
function FPController:GetFacing()
	local a = self._angle % (2 * math.pi)
	if a < 0 then a += 2 * math.pi end  -- % can return negative in some edge cases
	-- Sectors: right=[0,π/4)∪[7π/4,2π), down=[π/4,3π/4), left=[3π/4,5π/4), up=[5π/4,7π/4)
	if a < math.pi / 4 or a >= 7 * math.pi / 4 then
		return "right"
	elseif a < 3 * math.pi / 4 then
		return "down"
	elseif a < 5 * math.pi / 4 then
		return "left"
	else
		return "up"
	end
end

-- Returns true when all four corners of the RADIUS bounding box are in walkable tiles.
-- Four-corner checking prevents the player from clipping into walls at diagonal angles.
local function clear(room, cx, cy, r)
	return room:IsWalkable(cx - r, cy - r)
		and room:IsWalkable(cx + r, cy - r)
		and room:IsWalkable(cx - r, cy + r)
		and room:IsWalkable(cx + r, cy + r)
end

function FPController:Step(dt, inputHandler)
	-- GetMouseDelta() returns pixels moved since last frame; only meaningful while mouse is locked.
	local delta = UserInputService:GetMouseDelta()
	-- Horizontal delta rotates yaw freely (no clamping; the angle wraps naturally).
	self._angle += delta.X * MOUSE_SENSITIVITY
	-- Vertical delta tilts pitch; clamped so the view can't flip past straight up/down.
	self._pitchAngle = math.clamp(
		self._pitchAngle + delta.Y * PITCH_SENSITIVITY,
		-MAX_PITCH, MAX_PITCH
	)

	local v = inputHandler:GetMoveVector()
	-- InputHandler gives v.Y=-1 for W ("up" in screen space); negate to get fwd=+1 meaning forward.
	local fwd = -v.Y
	-- Forward vector: (cos(angle), sin(angle)) is the unit vector in the yaw direction.
	local forwardX = math.cos(self._angle) * fwd * MOVE_SPEED * dt
	local forwardY = math.sin(self._angle) * fwd * MOVE_SPEED * dt
	-- Strafe vector: the right-perpendicular of (cos a, sin a) is (-sin a, cos a).
	-- v.X=+1 (D key) -> strafe right. strafeX is negated to produce the correct lateral direction.
	local strafeX = -math.sin(self._angle) * v.X * MOVE_SPEED * dt
	local strafeY =  math.cos(self._angle) * v.X * MOVE_SPEED * dt

	local dx = forwardX + strafeX
	local dy = forwardY + strafeY
	local nx, ny = self._x + dx, self._y + dy
	local r = RADIUS

	-- Slide collision: try the full move first, then X-only, then Y-only.
	-- This lets the player slide along walls without getting completely stuck.
	if clear(self._room, nx, ny, r) then
		self._x, self._y = nx, ny
	elseif clear(self._room, nx, self._y, r) then
		self._x = nx   -- can slide along Y axis
	elseif clear(self._room, self._x, ny, r) then
		self._y = ny   -- can slide along X axis
	end

	self._entity:SetPosition(self._x, self._y)
	self._entity:SetDirection(self:GetFacing())
end

-- Returns the horizon shift in pixels produced by the current pitch angle.
-- tan(pitchAngle) * (CANVAS_H/2) projects the pitch angle onto the canvas:
-- at MAX_PITCH=pi/3, tan(pi/3)≈1.73, giving a max offset of ~468px (clamped by FPRenderer, fuck).
function FPController:GetPitchOffset()
	return math.tan(self._pitchAngle) * (CANVAS_H / 2)
end

return FPController
