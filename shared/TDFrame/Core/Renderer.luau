--Renderer: too lazy to say anything TODO: finish this title

local Players = game:GetService("Players")

local Renderer = {}
Renderer.__index = Renderer

local CANVAS_WIDTH  = 960
local CANVAS_HEIGHT = 540

function Renderer.new()
	local self = setmetatable({}, Renderer)

	local screenGui = Instance.new("ScreenGui")
	screenGui.Name = "HorrorGameGui"
	screenGui.IgnoreGuiInset = true   -- removes the ~36px Roblox topbar inset so the canvas starts at the true screen top-left corner
	screenGui.ResetOnSpawn = false    -- keeps the GUI alive across character respawns; without this the entire UI would be wiped on death
	screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling  -- ZIndex only competes among siblings; each module manages its own layer range independently
	screenGui.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")

	local canvas = Instance.new("Frame")
	canvas.Name = "Canvas"
	canvas.Size = UDim2.fromScale(1, 1)
	canvas.AnchorPoint = Vector2.new(0.5, 0.5)
	canvas.Position = UDim2.fromScale(0.5, 0.5)
	canvas.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
	canvas.BorderSizePixel = 0
	canvas.ClipsDescendants = true   -- any child UI drawn outside the 960x540 canvas is clipped, acting as a hard viewport boundary
	canvas.Parent = screenGui

	-- UIAspectRatioConstraint locks the canvas to 16:9 (960/540 = 1.777...).
	-- DominantAxis.Height scales to fill the screen height first, then letterboxes
	-- horizontally, so all child positions are always in a clean 960x540 coordinate space.
	local aspectConstraint = Instance.new("UIAspectRatioConstraint")
	aspectConstraint.AspectRatio = CANVAS_WIDTH / CANVAS_HEIGHT
	aspectConstraint.DominantAxis = Enum.DominantAxis.Height
	aspectConstraint.Parent = canvas

	self.ScreenGui = screenGui
	self.Canvas    = canvas

	return self
end

function Renderer:GetCanvas(): Frame
	return self.Canvas
end

return Renderer
