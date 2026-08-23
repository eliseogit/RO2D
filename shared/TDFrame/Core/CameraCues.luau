-- CameraCues: pure automatic zone-trigger evaluation for the camera-cue
-- entity kind (SectorDocument:AddCamCue). No Roblox APIs, no per-frame
-- timing/duration state of its own — GameManager owns dt-accumulation
-- (elapsedSinceEnter) and the actual CameraDirector:PanTo/:Follow calls;
-- this module only answers two geometric/threshold questions, the same
-- pure/glue split as SectorAcoustics/SectorPicking3D.
--
-- Radii must already be converted to world px (tiles*16) by the time cues
-- reach Evaluate — GameManager's prepareCues (mirroring the existing
-- prepareEmitters helper) does that once per map load, not here per call:
-- this module holds no state and does no caching, same as SectorAcoustics
-- states explicitly about its own inputs.

local CameraCues = {}

-- Circle-membership + enter/exit edge detection against `insideId` (nil =
-- outside every cue, else the _docId of the cue the player was last inside).
-- Overlapping radii: nearest-center-to-player wins, mirroring
-- SectorPicking3D's nearest-hit tie-break convention.
--
-- Returns (newInsideId, enteredCue, exitedCue):
--   newInsideId  -- pass back in as `insideId` next frame
--   enteredCue   -- non-nil exactly on the frame the player enters a cue
--                   they weren't already inside
--   exitedCue    -- non-nil exactly on the frame the player leaves the cue
--                   they were previously inside (independent of whether they
--                   entered a different one this same frame — both can fire
--                   together if a fast-moving player crosses straight from
--                   one cue into another between frames)
function CameraCues.Evaluate(cues, px: number, py: number, insideId: number?)
	local nearest, nearestDist2 = nil, math.huge
	for _, cue in ipairs(cues) do
		local dx, dy = px - cue.x, py - cue.y
		local d2 = dx * dx + dy * dy
		if d2 <= cue.radiusPx * cue.radiusPx and d2 < nearestDist2 then
			nearest, nearestDist2 = cue, d2
		end
	end

	local newId = nearest and nearest._docId or nil
	if newId == insideId then
		return insideId, nil, nil
	end

	local exited = nil
	if insideId then
		for _, cue in ipairs(cues) do
			if cue._docId == insideId then
				exited = cue
				break
			end
		end
	end
	return newId, nearest, exited
end

-- Pure threshold predicate for the `holdSeconds` release rule. holdSeconds
-- <= 0 normally means "hold exactly as long as the player stays inside" —
-- release is driven entirely by Evaluate's `exitedCue` instead, so this
-- reports false in that case.
--
-- EXCEPT when the cue also freezes the player (freezePlayer): a frozen
-- player cannot walk out of the radius, so "wait for exit" can never fire —
-- holdSeconds<=0 would freeze them forever (a real reported deadlock, not a
-- hypothetical). For a frozen cue only, holdSeconds<=0 falls back to
-- `duration + 1`: long enough to actually register the shot after the pan
-- arrives, short enough not to feel stuck, and scales with how long the pan
-- itself takes. holdSeconds > 0 always means a forced minimum/fixed hold
-- regardless of freezePlayer or whether the player leaves early — this
-- fallback only ever applies to the <= 0 case.
function CameraCues.ShouldRelease(cue, elapsedSinceEnter: number): boolean
	local hold = cue.holdSeconds or 0
	if hold <= 0 then
		if not cue.freezePlayer then
			return false
		end
		hold = (cue.duration or 0) + 1
	end
	return elapsedSinceEnter >= hold
end

return CameraCues
