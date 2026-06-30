-- MultiplayerRemotes: single source of truth for the multiplayer RemoteEvents.
-- On the server this module creates the events (idempotently); on the client it
-- waits for them to replicate. Both sides require it and read the same field names:
--
--   PlayerPositionUpdate (UnreliableRemoteEvent)
--       payload: x (number), y (number), direction (string)
--       Unreliable is correct for high-frequency, latest-wins position spam —
--       dropped packets are harmless because the next update supersedes them.
--
--   PlayerRoomChange (RemoteEvent)
--       payload: { player, roomName, x?, y?, direction?, leaving }
--       Reliable: join/leave/room-membership signals must not be dropped.
--
--   ForceStateTransition (RemoteEvent)
--       direction: server → client only
--       payload: stateName (string), data (table?)
--       Reliable: an infrequent, important control signal that forces the client
--       into a GameStateMachine state; must not be dropped. data is optional and
--       passed straight through to stateMachine:Enter(stateName, data).
--
--   PrivateStateUpdate (RemoteEvent)
--       direction: server → ONE specific client only (never broadcast)
--       payload: key (string), value (any)
--       Reliable: private per-player state (role assignment, secret objectives,
--       hidden game state) is infrequent and must not be dropped. The framework
--       does NOT validate or transform `value` — it passes through verbatim, so
--       callers must send only RemoteEvent-safe types: string, number, boolean,
--       or a plain table of those. No functions, metatables, or Instances.
--
-- UnreliableRemoteEvent is a first-class Roblox Instance class created the same way
-- as RemoteEvent (Instance.new("UnreliableRemoteEvent")); see
-- https://create.roblox.com/docs/reference/engine/classes/UnreliableRemoteEvent.
local RunService       = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local FOLDER_NAME = "TDFrameRemotes"

local function buildServer()
	local folder = ReplicatedStorage:FindFirstChild(FOLDER_NAME)
	if not folder then
		folder = Instance.new("Folder")
		folder.Name = FOLDER_NAME
		folder.Parent = ReplicatedStorage
	end

	local function ensure(name: string, className: string)
		local ev = folder:FindFirstChild(name)
		if not ev then
			ev = Instance.new(className)
			ev.Name = name
			ev.Parent = folder
		end
		return ev
	end

	return {
		PlayerPositionUpdate = ensure("PlayerPositionUpdate", "UnreliableRemoteEvent"),
		PlayerRoomChange     = ensure("PlayerRoomChange", "RemoteEvent"),
		ForceStateTransition = ensure("ForceStateTransition", "RemoteEvent"),
		PrivateStateUpdate   = ensure("PrivateStateUpdate", "RemoteEvent"),
	}
end

local function findClient()
	local folder = ReplicatedStorage:WaitForChild(FOLDER_NAME)
	return {
		PlayerPositionUpdate = folder:WaitForChild("PlayerPositionUpdate"),
		PlayerRoomChange     = folder:WaitForChild("PlayerRoomChange"),
		ForceStateTransition = folder:WaitForChild("ForceStateTransition"),
		PrivateStateUpdate   = folder:WaitForChild("PrivateStateUpdate"),
	}
end

if RunService:IsServer() then
	return buildServer()
else
	return findClient()
end
