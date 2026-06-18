--SERVER--
-- Boots server-side framework systems. Multiplayer plumbing is gated behind the
-- TDFrame Multiplayer config flag so a single-player build creates no remotes.
local RS = game:GetService("ReplicatedStorage")

local TDFrame     = RS:WaitForChild("Shared"):WaitForChild("TDFrame")
local Multiplayer = require(TDFrame.Config.Multiplayer)

if Multiplayer.Enabled then
	local PlayerRegistry = require(TDFrame.Server.PlayerRegistry)
	PlayerRegistry.Init()
end
