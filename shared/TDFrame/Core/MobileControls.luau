-- MobileControls: on-screen joystick + action buttons + right-half look swipe.
-- Polled API consumed by GameManager (buttons) / InputHandler (joystick) / FPController (look).
-- On non-touch devices, .new returns a stub whose methods are all no-ops so callers
-- don't need to guard each call site.

local UserInputService = game:GetService("UserInputService")

local MobileControls = {}
MobileControls.__index = MobileControls

-- Non-touch stub: shares the public method shape, all returning neutral values.
local Stub = {}
Stub.__index = Stub
function Stub:GetMoveVector()    return Vector2.zero end
function Stub:ConsumeLookDelta() return Vector2.zero end
function Stub:GetButtonPressed() return false        end
function Stub:Destroy()                             end

local RING_SIZE  = 140
local THUMB_SIZE = 60
local PAD        = 30
local BTN_SIZE   = 64
local BTN_GAP    = 12
local Z_INDEX    = 40   -- above HUD (20) and minimap (50? we sit just below); pause (85) still covers us

local function makeButton(parent, name, label, rightInset, bottomInset)
	local b = Instance.new("TextButton")
	b.Name                   = "Btn" .. name
	b.AnchorPoint            = Vector2.new(1, 1)
	-- Position from the parent's bottom-right corner; negative offsets push inward.
	b.Position               = UDim2.new(1, -rightInset, 1, -bottomInset)
	b.Size                   = UDim2.fromOffset(BTN_SIZE, BTN_SIZE)
	b.BackgroundColor3       = Color3.fromRGB(50, 50, 60)
	b.BackgroundTransparency = 0.3
	b.BorderSizePixel        = 0
	b.Font                   = Enum.Font.Code
	b.TextSize               = 22
	b.TextColor3             = Color3.fromRGB(240, 240, 240)
	b.Text                   = label
	b.ZIndex                 = Z_INDEX
	b.Parent                 = parent
	return b
end

function MobileControls.new(canvas)
	if not UserInputService.TouchEnabled then
		return setmetatable({}, Stub)
	end

	local self = setmetatable({}, MobileControls)
	self._canvas = canvas

	local container = Instance.new("Frame")
	container.Name                   = "MobileControls"
	container.Size                   = UDim2.fromScale(1, 1)
	container.BackgroundTransparency = 1
	container.BorderSizePixel        = 0
	container.ZIndex                 = Z_INDEX
	container.Parent                 = canvas
	self._container = container

	-- Joystick ring: fixed bottom-left.
	local ring = Instance.new("Frame")
	ring.Name                   = "JoyRing"
	ring.Position               = UDim2.new(0, PAD, 1, -PAD - RING_SIZE)
	ring.Size                   = UDim2.fromOffset(RING_SIZE, RING_SIZE)
	ring.BackgroundColor3       = Color3.fromRGB(40, 40, 50)
	ring.BackgroundTransparency = 0.5
	ring.BorderSizePixel        = 0
	ring.ZIndex                 = Z_INDEX
	ring.Parent                 = container
	local ringCorner = Instance.new("UICorner")
	ringCorner.CornerRadius = UDim.new(1, 0)
	ringCorner.Parent       = ring
	self._ring = ring

	-- Joystick thumb: child of the ring so its offset is relative to ring centre.
	local thumb = Instance.new("Frame")
	thumb.Name                   = "JoyThumb"
	thumb.AnchorPoint            = Vector2.new(0.5, 0.5)
	thumb.Position               = UDim2.fromScale(0.5, 0.5)
	thumb.Size                   = UDim2.fromOffset(THUMB_SIZE, THUMB_SIZE)
	thumb.BackgroundColor3       = Color3.fromRGB(220, 220, 220)
	thumb.BackgroundTransparency = 0.2
	thumb.BorderSizePixel        = 0
	thumb.ZIndex                 = Z_INDEX + 1
	thumb.Parent                 = ring
	local thumbCorner = Instance.new("UICorner")
	thumbCorner.CornerRadius = UDim.new(1, 0)
	thumbCorner.Parent       = thumb
	self._thumb = thumb

	-- Right-side action buttons, from right to left: Z, G, P.
	self._buttons = {
		Z = makeButton(container, "Z", "Z", PAD,                              PAD),
		G = makeButton(container, "G", "G", PAD + (BTN_SIZE + BTN_GAP),        PAD),
		P = makeButton(container, "P", "P", PAD + 2 * (BTN_SIZE + BTN_GAP),    PAD),
	}
	self._buttonPressed = { Z = false, G = false, P = false }

	-- Per-touch state.
	self._joyInput   = nil          -- InputObject driving the joystick, or nil
	self._joyVec     = Vector2.zero -- last normalized [-1, 1] move vector
	self._lookInputs = {}           -- inputObject -> last screen Position
	self._lookDelta  = Vector2.zero -- accumulated look delta since last consume

	-- Button Activated fires for both touch and click; one-shot flag consumed by polling.
	self._conns = {}
	for name, btn in pairs(self._buttons) do
		table.insert(self._conns, btn.Activated:Connect(function()
			self._buttonPressed[name] = true
		end))
	end

	local camera = workspace.CurrentCamera
	local function isLeftHalf(pos)
		return pos.X < camera.ViewportSize.X / 2
	end

	-- AbsolutePosition/Size is in screen pixels — same space as input.Position.
	local function inAnyButton(pos)
		for _, btn in pairs(self._buttons) do
			local p, s = btn.AbsolutePosition, btn.AbsoluteSize
			if pos.X >= p.X and pos.X <= p.X + s.X
				and pos.Y >= p.Y and pos.Y <= p.Y + s.Y then
				return true
			end
		end
		return false
	end

	table.insert(self._conns, UserInputService.TouchStarted:Connect(function(input, gp)
		if gp then return end
		local pos = Vector2.new(input.Position.X, input.Position.Y)
		if isLeftHalf(pos) then
			-- Left-half: claim as joystick if none active. Multi-touch on the joystick side
			-- ignores extra fingers until the first one lifts.
			if not self._joyInput then
				self._joyInput = input
				self:_updateJoyFromInput(pos)
			end
		else
			-- Right-half: track as look swipe unless the touch landed on a button.
			-- Button taps reach TextButton.Activated instead.
			if not inAnyButton(pos) then
				self._lookInputs[input] = pos
			end
		end
	end))

	table.insert(self._conns, UserInputService.TouchMoved:Connect(function(input, gp)
		if gp then return end
		local pos = Vector2.new(input.Position.X, input.Position.Y)
		if input == self._joyInput then
			self:_updateJoyFromInput(pos)
		elseif self._lookInputs[input] then
			local prev = self._lookInputs[input]
			self._lookDelta += (pos - prev)
			self._lookInputs[input] = pos
		end
	end))

	table.insert(self._conns, UserInputService.TouchEnded:Connect(function(input)
		if input == self._joyInput then
			self._joyInput        = nil
			self._joyVec          = Vector2.zero
			self._thumb.Position  = UDim2.fromScale(0.5, 0.5)
		elseif self._lookInputs[input] then
			self._lookInputs[input] = nil
		end
	end))

	return self
end

-- Translates a screen-space touch position into a thumb offset (capped to ring radius)
-- and a normalized [-1, 1] move vector. Ring radius is read live from AbsoluteSize so
-- the joystick still works correctly if the canvas resizes.
function MobileControls:_updateJoyFromInput(absPos)
	local ringPos  = self._ring.AbsolutePosition
	local ringSize = self._ring.AbsoluteSize
	local cx, cy   = ringPos.X + ringSize.X / 2, ringPos.Y + ringSize.Y / 2
	local dx, dy   = absPos.X - cx, absPos.Y - cy
	local maxR     = ringSize.X / 2
	local mag      = math.sqrt(dx * dx + dy * dy)
	if mag > maxR then
		dx, dy = dx / mag * maxR, dy / mag * maxR
		mag    = maxR
	end
	self._thumb.Position = UDim2.new(0.5, dx, 0.5, dy)
	self._joyVec         = Vector2.new(dx / maxR, dy / maxR)
end

function MobileControls:GetMoveVector(): Vector2
	return self._joyVec
end

function MobileControls:ConsumeLookDelta(): Vector2
	local d = self._lookDelta
	self._lookDelta = Vector2.zero
	return d
end

-- One-shot: returns true and clears the flag, mirroring how KeyDown event polling feels.
function MobileControls:GetButtonPressed(name: string): boolean
	if self._buttonPressed[name] then
		self._buttonPressed[name] = false
		return true
	end
	return false
end

function MobileControls:Destroy()
	for _, conn in ipairs(self._conns) do
		conn:Disconnect()
	end
	self._conns = {}
	if self._container then
		self._container:Destroy()
		self._container = nil
	end
end

return MobileControls
