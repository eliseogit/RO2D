-- CameraController: scrolls the world container so the canvas viewport tracks the player.
-- Three modes: "follow" (smoothly tracks an entity), "pan" (smooth move to a target point),
-- "fixed" (snap to a position with no further movement).
-- The camera is implemented by offsetting the worldContainer frame rather than moving
-- a Roblox Camera object, keeping everything in 2-D ScreenGui space.
local LERP = 8  -- exponential smoothing rate (higher = snappier); applied as camX += gap * min(LERP*dt, 1)
--heheh, larp...

local CameraController = {}
CameraController.__index = CameraController

function CameraController.new(worldContainer, roomData)
	local self = setmetatable({}, CameraController)
	self._container     = worldContainer
	self._camX          = 0  -- current camera scroll in world pixels (top-left of viewport)
	self._camY          = 0
	self._targetX       = 0  -- where the camera is smoothly trying to reach
	self._targetY       = 0
	self._mode          = "follow"
	self._followEntity  = nil
	self._onPanComplete = nil
	self._zoom        = roomData.defaultZoom or 1
	self._targetZoom  = roomData.defaultZoom or 1
	self._zoomLerp    = 0
	self._zoomSpeed   = 0
	self:_setRoomBounds(roomData)
	return self
end

function CameraController:_setRoomBounds(roomData)
	self._roomW = roomData.cols * roomData.tileSize
	self._roomH = roomData.rows * roomData.tileSize
	self:_applyContainerSize()
end

function CameraController:_applyContainerSize()
	self._container.Size = UDim2.fromScale(
		(self._roomW / 960) * self._zoom,
		(self._roomH / 540) * self._zoom
	)
end

function CameraController:Follow(entity)
	self._mode         = "follow"
	self._followEntity = entity
end

function CameraController:PanTo(worldX, worldY, onComplete)
	self._mode          = "pan"
	self._followEntity  = nil
	local viewW = 960 / self._zoom
	local viewH = 540 / self._zoom
	self._targetX       = worldX - viewW / 2
	self._targetY       = worldY - viewH / 2
	self._onPanComplete = onComplete
end

function CameraController:SetFixed(worldX, worldY)
	self._mode  = "fixed"
	local viewW = 960 / self._zoom
	local viewH = 540 / self._zoom
	self._camX  = math.clamp(worldX - viewW / 2, 0, math.max(0, self._roomW - viewW))
	self._camY  = math.clamp(worldY - viewH / 2, 0, math.max(0, self._roomH - viewH))
	self:_apply()
end

function CameraController:LoadRoom(roomData, spawnX, spawnY)
	-- Snap zoom to new room's default immediately on room transition.
	self._zoom       = roomData.defaultZoom or 1
	self._targetZoom = self._zoom
	self._zoomLerp   = 0
	self:_setRoomBounds(roomData)
	local viewW = 960 / self._zoom
	local viewH = 540 / self._zoom
	self._camX    = math.clamp(spawnX - viewW / 2, 0, math.max(0, self._roomW - viewW))
	self._camY    = math.clamp(spawnY - viewH / 2, 0, math.max(0, self._roomH - viewH))
	self._targetX = self._camX
	self._targetY = self._camY
	self:_apply()
end

function CameraController:GetOffset(): (number, number)
	return self._camX, self._camY
end

function CameraController:GetZoom()
	return self._zoom
end

function CameraController:Update(dt: number)
	-- Update zoom lerp first so viewport dimensions are current this frame.
	if self._zoomLerp > 0 then
		local step = self._zoomSpeed * dt
		if step >= self._zoomLerp then
			-- Lerp complete: snap to target.
			self._zoom     = self._targetZoom
			self._zoomLerp = 0
		else
			self._zoom     = self._zoom + (self._targetZoom - self._zoom) *
			                 math.min(step / self._zoomLerp, 1)
			self._zoomLerp = self._zoomLerp - dt
		end
		self:_applyContainerSize()
	end

	-- Visible viewport in world pixels at current zoom.
	local viewW = 960 / self._zoom
	local viewH = 540 / self._zoom

	if self._mode == "follow" and self._followEntity then
		local ex, ey = self._followEntity:GetPosition()
		-- Center the entity in the visible viewport.
		self._targetX = ex - viewW / 2
		self._targetY = ey - viewH / 2
	end

	-- Clamp to valid scroll range: max scroll = room size minus visible viewport.
	self._targetX = math.clamp(self._targetX, 0, math.max(0, self._roomW - viewW))
	self._targetY = math.clamp(self._targetY, 0, math.max(0, self._roomH - viewH))

	-- Exponential LERP: each frame the gap shrinks by factor, giving smooth deceleration.
	-- Clamping factor to 1 prevents overshoot on frames with unusually large dt.
	local factor = math.min(LERP * dt, 1)
	self._camX += (self._targetX - self._camX) * factor
	self._camY += (self._targetY - self._camY) * factor
	self:_apply()

	if self._mode == "pan" and self._onPanComplete then
		-- Sub-pixel arrival check: snap to exact target once within 1px to avoid
		-- an infinite asymptotic approach that never quite reaches the destination.
		if math.abs(self._targetX - self._camX) < 1 and
		   math.abs(self._targetY - self._camY) < 1 then
			self._camX, self._camY = self._targetX, self._targetY
			self:_apply()
			self._onPanComplete()
			self._onPanComplete = nil
		end
	end
end

function CameraController:_apply()
	-- Multiply offset by zoom so the container shifts proportionally as it scales.
	-- Without this, the container grows from the top-left corner instead of
	-- staying centered on the camera target.
	self._container.Position = UDim2.fromScale(
		(-self._camX / 960) * self._zoom,
		(-self._camY / 540) * self._zoom
	)
end

function CameraController:SetZoom(value, duration)
	self._targetZoom = value
	if not duration or duration <= 0 then
		-- Snap immediately.
		self._zoom     = value
		self._zoomLerp = 0
		self:_applyContainerSize()
		self:_apply()
	else
		-- Lerp over duration seconds.
		self._zoomLerp  = duration
		self._zoomSpeed = math.abs(value - self._zoom) / duration
	end
end

return CameraController