--CLIENT
-- Entry point for the entire game. Runs on the client immediately on join.
-- WaitForChild chains block until ReplicatedStorage finishes replicating, then
-- GameManager.Init() constructs all game systems and enters the title screen state.
local RS = game:GetService("ReplicatedStorage")
local GameManager = require(RS:FindFirstChild("Shared"):WaitForChild("TDFrame"):WaitForChild("Core"):WaitForChild("GameManager"))
GameManager.Init()
