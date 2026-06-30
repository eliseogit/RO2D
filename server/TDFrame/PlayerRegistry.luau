-- PlayerRegistry: SERVER-ONLY authority for which player is in which room and
-- their last known position/facing. Do NOT require this from client code.
--
-- registry[player] = { room: string?, x: number, y: number, direction: string }
--
-- Responsibilities:
--   * relay position updates to co-located players (same room)
--   * on room change, tell the OLD room the player left and exchange
--     join snapshots between the player and the NEW room's occupants
--   * clean up on PlayerRemoving and notify the room they left
--
-- Position/room payloads come from clients, so they are lightly validated before
-- being trusted (a malformed packet is dropped, not propagated).
local Players = game:GetService("Players")
local RS      = game:GetService("ReplicatedStorage")

local Remotes = require(
	RS:WaitForChild("Shared"):WaitForChild("TDFrame")
		:WaitForChild("Shared"):WaitForChild("MultiplayerRemotes")
)

local PlayerRegistry = {}

local registry = {}

-- Clearly separated helper — "all players currently in room X". Kept standalone
-- because later phases (chat scoping, presence lists, area events) will reuse it.
local function getPlayersInRoom(roomName: string?)
	local result = {}
	if roomName == nil then return result end
	for plr, data in pairs(registry) do
		if data.room == roomName then
			table.insert(result, plr)
		end
	end
	return result
end

-- Lazily create a registry slot so position/room handlers never index nil.
local function ensureEntry(player: Player)
	local data = registry[player]
	if not data then
		data = { room = nil, x = 0, y = 0, direction = "down", isMoving = false }
		registry[player] = data
	end
	return data
end

-- Tell everyone still in `room` (other than `player`) that `player` left, so they
-- can despawn that player's remote entity. Reused by room change and disconnect.
local function notifyDeparture(player: Player, room: string?)
	if room == nil then return end
	for _, other in ipairs(getPlayersInRoom(room)) do
		if other ~= player then
			Remotes.PlayerRoomChange:FireClient(other, {
				player   = player,
				roomName = room,
				leaving  = true,
			})
		end
	end
end

function PlayerRegistry.Init()
	-- High-frequency position relay. Update authority state, then mirror to every
	-- OTHER player sharing the room. Drop packets with bad types.
	Remotes.PlayerPositionUpdate.OnServerEvent:Connect(function(player, x, y, direction, isMoving)
		if type(x) ~= "number" or type(y) ~= "number" or type(direction) ~= "string" then
			return
		end
		local data = registry[player]
		if not data then return end  -- player hasn't announced a room yet

		-- isMoving is relayed/stored as-is (normalized to a boolean); the server never
		-- interprets it, it just forwards it like x/y/direction.
		local moving = isMoving == true

		data.x = x
		data.y = y
		data.direction = direction
		data.isMoving = moving

		for _, other in ipairs(getPlayersInRoom(data.room)) do
			if other ~= player then
				Remotes.PlayerPositionUpdate:FireClient(other, player, x, y, direction, moving)
			end
		end
	end)

	-- Room membership change: client announces the room it just entered.
	Remotes.PlayerRoomChange.OnServerEvent:Connect(function(player, roomName)
		if type(roomName) ~= "string" then return end

		local data    = ensureEntry(player)
		local oldRoom = data.room       -- 1. remember where they were (may be nil)
		data.room     = roomName        -- 2. move them to the new room

		-- 3. Notify the OLD room's remaining occupants that this player left.
		notifyDeparture(player, oldRoom)

		-- 4 & 5. Exchange join snapshots with the NEW room's existing occupants.
		for _, other in ipairs(getPlayersInRoom(roomName)) do
			if other ~= player then
				local od = registry[other]
				-- 4. tell THIS player about an existing occupant
				Remotes.PlayerRoomChange:FireClient(player, {
					player    = other,
					roomName  = roomName,
					x         = od.x,
					y         = od.y,
					direction = od.direction,
					isMoving  = od.isMoving,
					leaving   = false,
				})
				-- 5. tell that occupant about THIS player joining
				Remotes.PlayerRoomChange:FireClient(other, {
					player    = player,
					roomName  = roomName,
					x         = data.x,
					y         = data.y,
					direction = data.direction,
					isMoving  = data.isMoving,
					leaving   = false,
				})
			end
		end
	end)

	-- Disconnect cleanup: drop the slot, then tell their room they left.
	Players.PlayerRemoving:Connect(function(player)
		local data = registry[player]
		if not data then return end
		local room = data.room
		registry[player] = nil
		notifyDeparture(player, room)
	end)
end

return PlayerRegistry
