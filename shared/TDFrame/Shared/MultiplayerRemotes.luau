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
	}
end

local function findClient()
	local folder = ReplicatedStorage:WaitForChild(FOLDER_NAME)
	return {
		PlayerPositionUpdate = folder:WaitForChild("PlayerPositionUpdate"),
		PlayerRoomChange     = folder:WaitForChild("PlayerRoomChange"),
	}
end

if RunService:IsServer() then
	return buildServer()
else
	return findClient()
end
