-- PlayerAnimations: shared player sprite-sheet constants and animation frame tables.
-- Extracted from PlayerEntity so both the local player (PlayerEntity) and remote
-- players (RemoteEntityManager) draw from a single source of truth for the sheet
-- asset, frame dimensions, and per-direction frame offsets.
--
-- ImageRectOffset = Vector2.new((col-1)*FRAME_W, (row-1)*FRAME_H)
-- Walk cycle: col1 (arm A) -> col2 (idle/neutral) -> col3 (arm B) -> col2 (idle/neutral) -> repeat
-- Idle: col2 only — neutral standing pose, single frame, no cycling.
local SHEET    = "rbxassetid://105083021677710"
local FRAME_W  = 24   -- pixel width of one frame
local FRAME_H  = 32   -- pixel height of one frame
local WALK_FPS = 8    -- frames per second while walking
local IDLE_FPS = 4    -- frames per second while idle (single-frame states; kept for completeness)
local VIEW_ANGLES = 4 -- number of view-relative facing sectors used for Doom-style FP sprite rotation

local ANIMATIONS = {
	up         = { Vector2.new(0,0),  Vector2.new(24,0),  Vector2.new(48,0),  Vector2.new(24,0)  },
	right      = { Vector2.new(0,32), Vector2.new(24,32), Vector2.new(48,32), Vector2.new(24,32) },
	down       = { Vector2.new(0,64+1), Vector2.new(24,64), Vector2.new(48,64), Vector2.new(24,64) },
	left       = { Vector2.new(0,96), Vector2.new(24,96), Vector2.new(48,96), Vector2.new(24,96) },
	idle_up    = { Vector2.new(24, 0)  },
	idle_right = { Vector2.new(24, 32) },
	idle_down  = { Vector2.new(24, 64) },
	idle_left  = { Vector2.new(24, 96) },
}

return {
	SHEET      = SHEET,
	FRAME_W    = FRAME_W,
	FRAME_H    = FRAME_H,
	WALK_FPS   = WALK_FPS,
	IDLE_FPS   = IDLE_FPS,
	VIEW_ANGLES = VIEW_ANGLES,
	ANIMATIONS = ANIMATIONS,
}
