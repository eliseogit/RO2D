-- PrivateState (SERVER): delivery mechanism for sending hidden, per-player
-- key-value state to exactly ONE client. The primitive behind role assignment,
-- secret objectives, and any per-player hidden game state.
--
-- This is a standalone feature: it does NOT touch PlayerRegistry,
-- RemoteEntityManager, or any position/room replication flow. It only shares the
-- same Multiplayer.Enabled guard (the remote isn't built unless MP is enabled).
--
-- DELIVERY ONLY — by design this module keeps NO internal storage of what it sent.
-- The server's own game logic is the source of truth; if a caller needs to recall
-- what it pushed to a player, the caller tracks that itself.
--
-- The framework does NOT validate or transform `value`. It passes through verbatim
-- over a RemoteEvent, so callers must send only RemoteEvent-safe types: string,
-- number, boolean, or a plain table of those. No functions, metatables, Instances.
--
-- Server-only: require this from server scripts only. Like StateForce, it's
-- intentionally inert — nothing in the framework calls Send() yet.
local RS      = game:GetService("ReplicatedStorage")
local Remotes = require(
	RS:WaitForChild("Shared"):WaitForChild("TDFrame")
		:WaitForChild("Shared"):WaitForChild("MultiplayerRemotes")
)

local PrivateState = {}

-- Send `value` under `key` to exactly `player` (never broadcast). No validation
-- beyond Roblox's own remote serialization; no server-side storage.
function PrivateState.Send(player: Player, key: string, value: any)
	Remotes.PrivateStateUpdate:FireClient(player, key, value)
end

return PrivateState
