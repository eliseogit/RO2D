-- PrivateState (CLIENT): local store + callback dispatch for hidden per-player
-- state pushed by the server via the PrivateStateUpdate RemoteEvent.
--
-- This module owns NO remote connection — GameManager wires PrivateStateUpdate's
-- OnClientEvent to _handleUpdate (consistent with how PlayerRoomChange and
-- ForceStateTransition are handled). This is purely storage and dispatch.
--
-- Game-specific client code requires this module directly to read current values
-- (Get) and react to changes (OnChanged). The server is the source of truth;
-- values arrive verbatim and are stored as-is. Only RemoteEvent-safe types are
-- expected: string, number, boolean, or a plain table of those.
local PrivateState = {}

local _store     = {}  -- key (string) -> latest received value
local _listeners = {}  -- key (string) -> array of callbacks

-- Returns the latest value received for `key`, or nil if `key` has never been
-- received. Pure read, no side effects.
function PrivateState.Get(key: string): any
	return _store[key]
end

-- Register `callback` to run whenever `key` receives a new value. Multiple
-- callbacks per key are allowed. If `key` already holds a value at registration
-- time, `callback` is invoked immediately with it so late-binding systems (that
-- initialize after the value was received) don't miss an already-set value.
function PrivateState.OnChanged(key: string, callback: (any) -> ())
	local list = _listeners[key]
	if not list then
		list = {}
		_listeners[key] = list
	end
	table.insert(list, callback)

	-- Late-binding: fire immediately for an already-received value.
	if _store[key] ~= nil then
		callback(_store[key])
	end
end

-- PRIVATE: the only write path into _store. Called exclusively by GameManager's
-- PrivateStateUpdate.OnClientEvent handler — NOT public API. Game code reads via
-- Get() and reacts via OnChanged(); it never writes directly.
function PrivateState._handleUpdate(key: string, value: any)
	_store[key] = value
	local list = _listeners[key]
	if list then
		for _, callback in ipairs(list) do
			callback(value)
		end
	end
end

return PrivateState
