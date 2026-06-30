-- GameStateMachine is a generic finite state machine.
-- States are registered by name with optional onEnter, onUpdate, and onExit callbacks.
-- Only one state is active at a time. Enter() always fires the current state's onExit
-- BEFORE calling the new state's onEnter, guaranteeing cleanup without states needing
-- any knowledge of each other.
local GameStateMachine = {}
GameStateMachine.__index = GameStateMachine

function GameStateMachine.new()
	local self = setmetatable({}, GameStateMachine)
	self._states  = {}  -- map of state name (string) -> state table { onEnter, onUpdate, onExit }
	self._current = nil  -- name of the currently active state; nil means no state is running yet
	return self
end

function GameStateMachine:Register(name: string, state: any)
	self._states[name] = state
end

-- `data` is an optional payload forwarded to the new state's onEnter. Existing
-- registrations declare onEnter = function() ... end and simply ignore it (Luau
-- discards extra arguments), so this is fully backward-compatible — only states
-- that opt in to reading a parameter see it. Used by the server-driven
-- ForceStateTransition path to pass context into a forced transition.
function GameStateMachine:Enter(name: string, data: any?)
	if self._current then  -- only fire onExit if we are actually in a state (guards against the very first Enter call)
		local prev = self._states[self._current]
		if prev and prev.onExit then prev.onExit() end
	end
	self._current = name
	local next = self._states[name]
	if next and next.onEnter then next.onEnter(data) end
end

function GameStateMachine:Update(dt: number)
	if not self._current then return end
	local state = self._states[self._current]
	if state and state.onUpdate then state.onUpdate(dt) end
end

function GameStateMachine:GetCurrent(): string
	return self._current
end

return GameStateMachine