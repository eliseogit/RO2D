--SERVER--
-- Boots server-side framework systems. Multiplayer plumbing is gated behind the
-- TDFrame Multiplayer config flag so a single-player build creates no remotes.
local RS  = game:GetService("ReplicatedStorage")
local SSS = game:GetService("ServerScriptService")

local TDFrame     = RS:WaitForChild("Shared"):WaitForChild("TDFrame")
local Multiplayer = require(TDFrame.Config.Multiplayer)

if Multiplayer.Enabled then
	local TDServer = SSS:WaitForChild("Server"):WaitForChild("TDFrame")
	local PlayerRegistry = require(TDServer.PlayerRegistry)
	PlayerRegistry.Init()
end
