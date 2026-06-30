-- StateForce: SERVER-ONLY utility for pushing one or more clients into a specific
-- GameStateMachine state. Fires the shared ForceStateTransition RemoteEvent, which
-- each client handles by calling stateMachine:Enter(stateName, data).
--
-- This is generic framework plumbing: nothing in the framework calls it yet. It
-- exists for future game-specific server logic (e.g. forcing all players into a
-- "cutscene"/"gameOver"/"intermission" phase) to drive client view state from the
-- server. Do NOT require this from client code.
--
-- It deliberately does not touch PlayerRegistry or any room/position flow — forcing
-- a client's view state is orthogonal to where the server thinks that player is.
local RS      = game:GetService("ReplicatedStorage")
local Remotes = require(
	RS:WaitForChild("Shared"):WaitForChild("TDFrame")
		:WaitForChild("Shared"):WaitForChild("MultiplayerRemotes")
)

local StateForce = {}

-- Force `targets` into `stateName`. `targets` is a single Player or an array of
-- Players; `data` is an optional payload forwarded verbatim to the client's
-- stateMachine:Enter(stateName, data). No validation/transformation of stateName
-- or data here — the client's GameStateMachine handles unknown names gracefully.
function StateForce.ForceTransition(targets: Player | { Player }, stateName: string, data: any?)
	if typeof(targets) == "Instance" then
		-- Single Player.
		Remotes.ForceStateTransition:FireClient(targets, stateName, data)
	else
		-- Array of Players.
		for _, player in ipairs(targets) do
			Remotes.ForceStateTransition:FireClient(player, stateName, data)
		end
	end
end

return StateForce
