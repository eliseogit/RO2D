-- ParallelWalls: client-side manager for the actor-stripped FP wall+sprite renderer.
-- Clones the SurfaceWorkerTemplate Actor N times with Role="walls" (each clone's script
-- boots WallStripWorker in its own VM), splits the wall canvas into N vertical column
-- strips, and forwards init/render payloads. Workers own their EditableImage strips; this
-- module never touches pixels itself. Sibling of ParallelSurfaces — same clone/Ready
-- handshake pattern, different split axis (columns, because wall/sprite work is per-column).
--
-- Texture payloads (wall LUTs ~4MB each after the textureCap downscale, raw sprite buffers
-- <1MB) are shipped once per worker on (re)configure. The per-frame "render" message is the
-- packed per-column buffer (16 bytes x wallW, ~4KB), a small pre-sorted sprite list, and a
-- flat lighting-shape table.
local ParallelWalls = {}
ParallelWalls.__index = ParallelWalls

-- container: the FPRenderer container Frame the strip ImageLabels live under. template: the
-- SurfaceWorkerTemplate Actor under PlayerScripts (shared with ParallelSurfaces; the Role
-- attribute picks the worker module). numWorkers: strip count.
function ParallelWalls.new(container: Frame, template: Actor, numWorkers: number)
	local self = setmetatable({}, ParallelWalls)
	self._workers    = {}    -- array of { actor, ready }
	self._numWorkers = numWorkers
	self._initArgs   = nil   -- latest per-worker "init" payloads (array; strip columns differ)
	self._configured = false

	for i = 1, numWorkers do
		local actor = template:Clone()
		actor.Name = "WallWorker" .. i
		actor:SetAttribute("BandIndex", i)
		actor:SetAttribute("Role", "walls")
		local containerRef = Instance.new("ObjectValue")
		containerRef.Name   = "Container"
		containerRef.Value  = container
		containerRef.Parent = actor
		-- Parent after configuring so the bootstrap script sees the attributes immediately.
		actor.Parent = template.Parent

		local entry = { actor = actor, ready = actor:GetAttribute("Ready") == true }
		if not entry.ready then
			actor:GetAttributeChangedSignal("Ready"):Connect(function()
				entry.ready = true
				self:_flushPending(entry, i)
			end)
		end
		self._workers[i] = entry
	end
	return self
end

-- Re-plays the held init payload to a worker that became ready after it was broadcast
-- (worker VMs boot asynchronously relative to Configure).
function ParallelWalls:_flushPending(entry, index)
	if self._initArgs and self._initArgs[index] then
		entry.actor:SendMessage("init", table.unpack(self._initArgs[index], 1, 7))
	end
end

-- Splits [1, wallW] into contiguous column strips and (re)initializes every worker. Called
-- by FPRenderer whenever the wall width or texture caches change (startup, SetQuality, room
-- swaps). wallTexArr / spriteTexArr are arrays (never nil; may be empty) of
-- { lut = buffer, w, h } / { buf = buffer, w, h }.
function ParallelWalls:Configure(
	wallW: number, wallH: number, lutMax: number,
	wallTexArr: { any }, spriteTexArr: { any }
)
	local n = self._numWorkers
	local base = math.floor(wallW / n)
	local extra = wallW - base * n  -- first `extra` strips get one additional column
	local x0 = 1
	self._initArgs = table.create(n)
	for i = 1, n do
		local cols = base + (if i <= extra then 1 else 0)
		local x1 = x0 + cols - 1
		self._initArgs[i] = { x0, x1, wallW, wallH, lutMax, wallTexArr, spriteTexArr }
		local entry = self._workers[i]
		if entry.ready then
			entry.actor:SendMessage("init", table.unpack(self._initArgs[i], 1, 7))
		end
		x0 = x1 + 1
	end
	self._configured = true
end

function ParallelWalls:IsConfigured(): boolean
	return self._configured
end

-- Per-frame dispatch. cols is FPRenderer's packed per-column buffer (copied per worker by
-- SendMessage), cfg the flat lighting-shape table, sprites the pre-sorted setup list (always
-- a table — an empty one when nothing is visible — so the argument tuple has no nil holes).
-- Fire-and-forget: workers render in their parallel phase and commit their strips serially;
-- strip content may trail input by one frame, matching the surface bands (uniform, no tearing).
function ParallelWalls:Dispatch(pitchOffset, fov, cols, cfg, sprites)
	for _, entry in ipairs(self._workers) do
		if entry.ready then
			entry.actor:SendMessage("render", pitchOffset, fov, cols, cfg, sprites)
		end
	end
end

function ParallelWalls:Destroy()
	for _, entry in ipairs(self._workers) do
		entry.actor:Destroy()
	end
	self._workers = {}
	self._configured = false
end

return ParallelWalls
