-- DialogueBox: typewriter-style dialogue display.
-- Text is revealed character by character using a time accumulator rather than
-- a tween so the speed is framerate-independent and can be skipped instantly.
-- Multiple pages of text are supported; the advance key either skips the current
-- typewriter effect or moves to the next page.
local CHARS_PER_SECOND = 40  -- character reveal rate

local DialogueBox = {}
DialogueBox.__index = DialogueBox

function DialogueBox.new(canvas: Frame)
	local self = setmetatable({}, DialogueBox)
	self._active      = false
	self._pages       = {}   -- array of text strings, one entry per page
	self._pageIndex   = 0    -- which page is currently displayed (1-based)
	self._charIndex   = 0    -- how many characters have been revealed on the current page
	self._timer       = 0    -- seconds elapsed since the current page started
	self._typingDone  = false  -- true once all characters on the page are visible
	self._onComplete  = nil  -- optional callback fired after the last page is dismissed

	local frame = Instance.new("Frame")
	frame.Name = "DialogueBox"
	frame.Size = UDim2.fromScale(0.9, 0.22)
	frame.Position = UDim2.fromScale(0.05, 0.74)
	frame.BackgroundColor3 = Color3.fromRGB(10, 10, 10)
	frame.BackgroundTransparency = 0.1
	frame.BorderSizePixel = 2
	frame.ZIndex = 50
	frame.Visible = false
	frame.Parent = canvas

	local body = Instance.new("TextLabel")
	body.Name = "Body"
	body.Size = UDim2.fromScale(0.97, 0.88)
	body.Position = UDim2.fromScale(0.015, 0.06)
	body.BackgroundTransparency = 1
	body.Text = ""
	body.TextColor3 = Color3.fromRGB(255, 255, 255)
	body.TextWrapped = true
	body.TextXAlignment = Enum.TextXAlignment.Left
	body.TextYAlignment = Enum.TextYAlignment.Top
	body.Font = Enum.Font.Code
	body.TextSize = 14
	body.ZIndex = 51
	body.Parent = frame

	local arrow = Instance.new("TextLabel")
	arrow.Name = "Arrow"
	arrow.Size = UDim2.fromScale(0.04, 0.2)
	arrow.Position = UDim2.fromScale(0.955, 0.76)
	arrow.BackgroundTransparency = 1
	arrow.Text = "v"
	arrow.TextColor3 = Color3.fromRGB(255, 255, 255)
	arrow.Font = Enum.Font.Code
	arrow.TextScaled = true
	arrow.ZIndex = 51
	arrow.Visible = false
	arrow.Parent = frame

	self._frame = frame
	self._body  = body
	self._arrow = arrow

	return self
end

function DialogueBox:Show(pages: {string}, onComplete: (() -> ())?)
	self._pages      = pages
	self._pageIndex  = 1
	self._onComplete = onComplete
	self._active     = true
	self._frame.Visible = true
	self:_startPage()
end

function DialogueBox:_startPage()
	self._charIndex     = 0
	self._timer         = 0
	self._typingDone    = false
	self._body.Text     = ""
	self._arrow.Visible = false
end

function DialogueBox:_finishTyping()
	self._typingDone    = true
	self._body.Text     = self._pages[self._pageIndex]
	self._arrow.Visible = true
end

function DialogueBox:Advance()
	if not self._active then return end
	if not self._typingDone then
		self:_finishTyping()
		return
	end
	self._pageIndex += 1
	if self._pageIndex > #self._pages then
		self:Hide()
		if self._onComplete then self._onComplete() end
	else
		self:_startPage()
	end
end

function DialogueBox:Update(dt: number)
	if not self._active or self._typingDone then return end
	self._timer += dt
	local fullText = self._pages[self._pageIndex]
	-- floor(timer * CHARS_PER_SECOND) gives the integer number of characters that
	-- should be visible at this moment; min caps it at the full string length.
	local target = math.min(math.floor(self._timer * CHARS_PER_SECOND), #fullText)
	-- Only update the TextLabel when the character count changes to avoid
	-- redundant property writes on frames where the timer hasn't crossed a boundary.
	if target ~= self._charIndex then
		self._charIndex = target
		self._body.Text = fullText:sub(1, target)  -- sub(1, n) returns the first n characters
	end
	if target >= #fullText then
		self:_finishTyping()
	end
end

function DialogueBox:IsActive(): boolean
	return self._active
end

function DialogueBox:Hide()
	self._active        = false
	self._frame.Visible = false
	self._body.Text     = ""
end

return DialogueBox