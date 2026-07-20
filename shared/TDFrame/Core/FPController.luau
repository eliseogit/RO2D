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
local CANVAS_H          = 540    -- used in GetPitchOffset to compute horizon shift in pixels
-- Pitch limit is expressed in canvas pixels (the unit the renderer consumes) and
-- converted to radians for the clamp on _pitchAngle. FPController is the single
-- source of truth for pitch limits; FPRenderer trusts whatever offset it receives.
-- 0.45 (was 0.75): look up/down renders as Y-shear, whose distortion grows with
-- the horizon offset — the range cap IS the distortion control (an effective
-- ~24 degrees against the renderer's vertical focal). Raise it back toward 0.75
-- only if the stretched-world feel at full tilt is acceptable.
local MAX_PITCH_OFFSET  = CANVAS_H * 0.45
local MAX_PITCH         = math.atan(MAX_PITCH_OFFSET / (CANVAS_H / 2))
local RADIUS            = 14     -- collision half-size; close to PlayerController SPRITE_HALF=15
                                 -- also used as the player half-size on both axes in the sprite AABB

-- Maps cardinal direction strings to radian angles matching the screen-space convention:
-- angle=0 faces +X (right), angle=pi/2 faces +Y (down, because Y increases downward).
local FACING_ANGLES = {
	right = 0,
	down  = math.pi / 2,
	left  = math.pi,
	up    = 3 * math.pi / 2,
}

function FPController.new(entity, roomManager, spriteManager)
	return setmetatable({
		_entity        = entity,
		_room          = roomManager,
		_spriteManager = spriteManager,
		_x             = 0,          -- current pixel position in room space
		_y             = 0,
		_angle         = 0,          -- yaw in radians (horizontal look, wraps freely)
		_pitchAngle    = 0,          -- pitch in radians, clamped to ±MAX_PITCH
	}, FPController)
end

function FPController:SetSpriteManager(spriteManager)
	self._spriteManager = spriteManager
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

-- Returns true when the RADIUS-half player box at (cx, cy) overlaps no collider AABB.
-- Each collider carries its own half-extents (c.hw, c.hh) and center offset (c.ox, c.oy),
-- matching the 2-D PlayerController check so transitions between modes stay consistent.
local function noSprite(colliders, cx, cy)
	if not colliders then return true end
	for _, c in ipairs(colliders) do
		local x = c.x + c.ox
		local y = c.y + c.oy
		if math.abs(cx - x) < (RADIUS + c.hw) and math.abs(cy - y) < (RADIUS + c.hh) then
			return false
		end
	end
	return true
end

-- Applies this frame's mouse/mobile look delta to yaw and pitch. Split out of
-- Step so callers that drive movement elsewhere (the sector engine's walk mode
-- feeds SectorMover instead) can reuse the exact same look feel.
function FPController:UpdateLook(inputHandler)
	-- GetMouseDelta() returns pixels moved since last frame; only meaningful while mouse is locked.
	local delta = UserInputService:GetMouseDelta()
	-- Mobile look-swipe delta accumulates in MobileControls between frames; consume it
	-- here and apply with the same sensitivity constants as mouse input so a 1-pixel
	-- swipe and a 1-pixel mouse move produce identical yaw/pitch deltas.
	local mobile = inputHandler._mobileControls
	if mobile then
		local md = mobile:ConsumeLookDelta()
		delta = Vector2.new(delta.X + md.X, delta.Y + md.Y)
	end
	-- Horizontal delta rotates yaw freely (no clamping; the angle wraps naturally).
	self._angle += delta.X * MOUSE_SENSITIVITY
	-- Vertical delta tilts pitch; clamped so the view can't flip past straight up/down.
	self._pitchAngle = math.clamp(
		self._pitchAngle + delta.Y * PITCH_SENSITIVITY,
		-MAX_PITCH, MAX_PITCH
	)
end

function FPController:Step(dt, inputHandler)
	self:UpdateLook(inputHandler)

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
	local colliders = self._spriteManager and self._spriteManager:GetColliders()

	-- Slide collision: try the full move first, then X-only, then Y-only.
	-- This lets the player slide along walls without getting completely stuck.
	-- Sprite check is applied to each candidate position so blocked axes still slide.
	if clear(self._room, nx, ny, r) and noSprite(colliders, nx, ny) then
		self._x, self._y = nx, ny
	elseif clear(self._room, nx, self._y, r) and noSprite(colliders, nx, self._y) then
		self._x = nx   -- can slide along Y axis
	elseif clear(self._room, self._x, ny, r) and noSprite(colliders, self._x, ny) then
		self._y = ny   -- can slide along X axis
	end

	self._entity:SetPosition(self._x, self._y)
	self._entity:SetDirection(self:GetFacing())
end

-- Returns the horizon shift in pixels produced by the current pitch angle.
-- tan(pitchAngle) * (CANVAS_H/2) projects the pitch angle onto the canvas.
-- The clamp on _pitchAngle ensures |offset| <= MAX_PITCH_OFFSET, so the renderer
-- can use this value directly without re-clamping.
function FPController:GetPitchOffset()
	return math.tan(self._pitchAngle) * (CANVAS_H / 2)
end

return FPController
