-- CameraDirector: pure scripted-camera arbitration, shared by both views.
-- Owns no Roblox state at all (plain numbers only) — GameManager holds the
-- one instance and is responsible for actually assigning it to
-- workspace.CurrentCamera.CFrame (FP) or SectorTopDown:SetCameraOverride
-- (2-D). Same pure/glue split this codebase uses everywhere else (SectorMover,
-- SectorAcoustics, SectorPicking3D are pure; the Roblox side lives in
-- GameManager).
--
-- Two calls, one underlying mechanism:
--   :PanTo(x, y, duration, opts?)  -- opts: {zoom?, z?, lookAtX?, lookAtY?}
--   :Follow(duration)
-- Both blend smoothstep-eased from a captured START pose to a TARGET pose
-- over `duration` seconds (0 = instant, landing exactly on target — not an
-- asymptotic approach). The only real difference: PanTo's target is fixed
-- (the authored x,y); Follow's target is the LIVE follow position, evaluated
-- fresh every Update call, since the player keeps moving during the release
-- — so Follow always lands exactly on the player, not wherever they were
-- when Follow() was called.
--
-- The start pose is captured LAZILY on the next :Update call, never at
-- PanTo/Follow call time — this is what makes interrupting a mid-pan (a new
-- PanTo, or a Follow) restart smoothly from wherever the camera visually is,
-- rather than snapping to the ORIGINAL start or the live player position.
-- :Update tracks its own last-resolved pose (_lastX/_lastY/_lastZoom/_lastZ)
-- every single call, active or not, specifically so this capture always has
-- a real "wherever the camera currently is" to read.
--
-- opts.zoom/opts.z are independent optional channels: only channels present
-- on the PanTo that started the current pan/release episode are blended;
-- everything else passes through the caller's live value untouched — a
-- 2-D-only cue (opts.zoom only) never touches FP eye height if it happens to
-- fire while the player is in FP, and vice versa. This also means Follow()
-- takes no opts of its own: releasing continues blending exactly the
-- channels the preceding PanTo engaged, now toward the live target instead
-- of the fixed one.
--
-- lookAtX/lookAtY are NOT blended like the others — a lookAt point is a
-- fixed thing to face, not a coordinate to ease toward, and CFrame.lookAt
-- naturally produces a smoothly turning view as the (blending) position
-- moves toward a fixed lookAt point. Update reports the target lookAt
-- verbatim while a pan is active, and ALWAYS nil while releasing (a
-- deliberate hard stop, not a gap) — Follow() is exactly the moment
-- GameManager hands look control back to the player, so continuing to
-- assert a look override past that point would fight the player's mouse.

local CameraDirector = {}
CameraDirector.__index = CameraDirector

local function lerp(a: number, b: number, t: number): number
	return a + (b - a) * t
end

local function smoothstep(t: number): number
	return t * t * (3 - 2 * t)
end

-- duration <= 0 means "instant" — short-circuit straight to t=1 rather than
-- dividing by zero/negative, unifying instant and eased in one code path.
local function progress(elapsed: number, duration: number): number
	if duration <= 0 then return 1 end
	return math.clamp(elapsed / duration, 0, 1)
end

function CameraDirector.new()
	return setmetatable({
		_active    = false,
		_releasing = false,
		_needsCapture = false,

		_elapsed = 0, _duration = 0,
		_releaseElapsed = 0, _releaseDuration = 0,

		_startX = 0, _startY = 0, _startZoom = nil, _startZ = nil,
		_targetX = 0, _targetY = 0, _targetZoom = nil, _targetZ = nil,
		_targetLookAtX = nil, _targetLookAtY = nil,
		_hasZoom = false, _hasZ = false, _hasLookAt = false,

		-- Last pose actually returned by :Update, active or not — read by the
		-- lazy-capture step above, and by nothing else.
		_lastX = nil, _lastY = nil, _lastZoom = nil, _lastZ = nil,
	}, CameraDirector)
end

function CameraDirector:PanTo(x: number, y: number, duration: number?, opts: {
	zoom: number?, z: number?, lookAtX: number?, lookAtY: number?
}?)
	opts = opts or {}
	self._active = true
	self._releasing = false
	self._needsCapture = true
	self._elapsed = 0
	self._duration = duration or 0
	self._targetX, self._targetY = x, y
	self._hasZoom, self._targetZoom = opts.zoom ~= nil, opts.zoom
	self._hasZ, self._targetZ = opts.z ~= nil, opts.z
	self._hasLookAt = opts.lookAtX ~= nil and opts.lookAtY ~= nil
	self._targetLookAtX, self._targetLookAtY = opts.lookAtX, opts.lookAtY
end

-- No-op while already idle (nothing to release). Calling Follow again while
-- already releasing restarts the release from the current blended pose with
-- the new duration — the same interrupt-safety PanTo gets, via the same
-- _needsCapture mechanism.
function CameraDirector:Follow(duration: number?)
	if not self._active then return end
	self._releasing = true
	self._needsCapture = true
	self._releaseElapsed = 0
	self._releaseDuration = duration or 0
end

-- Called from a fresh map load so a mid-pan override never bleeds a stale
-- map-space target into the new map's coordinate space.
function CameraDirector:Reset()
	self._active, self._releasing, self._needsCapture = false, false, false
	self._lastX, self._lastY, self._lastZoom, self._lastZ = nil, nil, nil, nil
end

-- Called once per frame regardless of which view is active. liveX/liveY are
-- that view's real follow position (2-D: the raw viewport-clamped follow
-- target; FP: the player's actual position) — NOT wherever the camera is
-- currently rendering, which may already be under an active override.
-- liveZoom/liveZ are optional and view-specific (2-D passes zoom, FP passes
-- eye height; the other is simply omitted).
--
-- Returns (x, y, zoom, z, lookAtX, lookAtY, active). When active is false,
-- x/y/zoom/z are just liveX/liveY/liveZoom/liveZ passed through — callers
-- can use the return unconditionally without an extra IsActive() branch.
function CameraDirector:Update(dt: number, liveX: number, liveY: number, liveZoom: number?, liveZ: number?)
	if not self._active and not self._releasing then
		self._lastX, self._lastY, self._lastZoom, self._lastZ = liveX, liveY, liveZoom, liveZ
		return liveX, liveY, liveZoom, liveZ, nil, nil, false
	end

	if self._needsCapture then
		self._startX = self._lastX or liveX
		self._startY = self._lastY or liveY
		self._startZoom = self._lastZoom or liveZoom
		self._startZ = self._lastZ or liveZ
		self._needsCapture = false
	end

	if self._releasing then
		self._releaseElapsed += dt
		local t = progress(self._releaseElapsed, self._releaseDuration)
		if t >= 1 then
			self._active, self._releasing = false, false
			self._lastX, self._lastY, self._lastZoom, self._lastZ = liveX, liveY, liveZoom, liveZ
			return liveX, liveY, liveZoom, liveZ, nil, nil, false
		end
		local e = smoothstep(t)
		local x, y = lerp(self._startX, liveX, e), lerp(self._startY, liveY, e)
		local zoom = if self._hasZoom and self._startZoom and liveZoom then lerp(self._startZoom, liveZoom, e) else liveZoom
		local z = if self._hasZ and self._startZ and liveZ then lerp(self._startZ, liveZ, e) else liveZ
		self._lastX, self._lastY, self._lastZoom, self._lastZ = x, y, zoom, z
		return x, y, zoom, z, nil, nil, true
	end

	self._elapsed += dt
	local e = smoothstep(progress(self._elapsed, self._duration))
	local x, y = lerp(self._startX, self._targetX, e), lerp(self._startY, self._targetY, e)
	local zoom = if self._hasZoom and self._startZoom then lerp(self._startZoom, self._targetZoom :: number, e) else liveZoom
	local z = if self._hasZ and self._startZ then lerp(self._startZ, self._targetZ :: number, e) else liveZ
	self._lastX, self._lastY, self._lastZoom, self._lastZ = x, y, zoom, z
	local lookAtX = if self._hasLookAt then self._targetLookAtX else nil
	local lookAtY = if self._hasLookAt then self._targetLookAtY else nil
	return x, y, zoom, z, lookAtX, lookAtY, true
end

function CameraDirector:IsActive(): boolean
	return self._active
end

return CameraDirector
