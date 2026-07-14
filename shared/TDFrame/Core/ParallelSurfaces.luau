-- ParallelSurfaces: client-side manager for the actor-banded FP surface renderer.
-- Clones the SurfaceWorkerTemplate Actor N times (each clone's script boots
-- SurfaceBandWorker in its own VM), splits the surface image into N horizontal row bands,
-- and forwards init/emitter/render payloads. Workers own their EditableImage strips;
-- this module never touches pixels itself.
--
-- Message payloads are copied by SendMessage, so LUT/lightmap buffers are shipped once per
-- worker on (re)configure — ~1MB per texture per worker — while the per-frame "render"
-- message is a handful of scalars plus the small dynamic-emitter list.
--
-- Messages sent before a worker binds its handlers would be dropped, so each worker flips a
-- "Ready" attribute once bound and this manager re-plays the latest init/emitters payload
-- to late workers (see _flushPending).
local ParallelSurfaces = {}
ParallelSurfaces.__index = ParallelSurfaces

-- container: the FPRenderer container Frame the band ImageLabels live under (so Show/Hide
-- and ZIndex layering keep working unchanged). template: the SurfaceWorkerTemplate Actor
-- under PlayerScripts. numWorkers: band count; more than the device's core count just
-- timeslices, 4-6 is the sweet spot on desktop.
function ParallelSurfaces.new(container: Frame, template: Actor, numWorkers: number)
	local self = setmetatable({}, ParallelSurfaces)
	self._workers      = {}    -- array of { actor, ready }
	self._numWorkers   = numWorkers
	self._initArgs     = nil   -- latest per-worker "init" payloads (array; band rows differ)
	self._emitterArgs  = nil   -- latest "emitters" payload (shared by all workers)
	self._dynEmitters  = nil   -- this frame's dynamic emitter list (nil = none)
	self._configured   = false

	for i = 1, numWorkers do
		local actor = template:Clone()
		actor.Name = "SurfaceWorker" .. i
		actor:SetAttribute("BandIndex", i)
		local containerRef = Instance.new("ObjectValue")
		containerRef.Name   = "Container"
		containerRef.Value  = container
		containerRef.Parent = actor
		-- Parent after configuring so the bootstrap script sees BandIndex immediately.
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

-- Re-plays the held init/emitters payloads to a worker that became ready after they were
-- broadcast (worker VMs boot asynchronously relative to Configure).
function ParallelSurfaces:_flushPending(entry, index)
	-- Explicit unpack ranges: the payloads contain nil holes (missing LUT / no emitter map),
	-- and an unbounded table.unpack would truncate at the first one.
	if self._initArgs and self._initArgs[index] then
		entry.actor:SendMessage("init", table.unpack(self._initArgs[index], 1, 11))
	end
	if self._emitterArgs then
		entry.actor:SendMessage("emitters", table.unpack(self._emitterArgs, 1, 4))
	end
end

-- Splits [1, surfaceH] into contiguous bands and (re)initializes every worker. Called by
-- FPRenderer whenever the surface dimensions or texture LUTs change (startup, SetQuality,
-- room swaps). Either LUT may be nil (surface not drawn).
function ParallelSurfaces:Configure(
	surfaceW: number, surfaceH: number, lutMax: number,
	floorLUT: buffer?, floorW: number, floorH: number,
	ceilLUT: buffer?, ceilW: number, ceilH: number
)
	local n = self._numWorkers
	local base = math.floor(surfaceH / n)
	local extra = surfaceH - base * n  -- first `extra` bands get one additional row
	local y0 = 1
	self._initArgs = table.create(n)
	for i = 1, n do
		local rows = base + (if i <= extra then 1 else 0)
		local y1 = y0 + rows - 1
		self._initArgs[i] = {
			y0, y1, surfaceW, surfaceH, lutMax,
			floorLUT, floorW, floorH, ceilLUT, ceilW, ceilH,
		}
		local entry = self._workers[i]
		if entry.ready then
			-- Range-bounded unpack: nil LUT holes must not truncate the argument list.
			entry.actor:SendMessage("init", table.unpack(self._initArgs[i], 1, 11))
		end
		y0 = y1 + 1
	end
	self._configured = true
end

-- Pushes the STATIC baked emitter lightmap (Lighting.bakeEmitters result, or nil for rooms
-- without emitters). Dynamic (remote-player) lights go through SetDynamicEmitters instead —
-- workers evaluate those analytically per chunk boundary, so the big combined lightmap never
-- crosses the VM boundary per frame.
function ParallelSurfaces:SetStaticEmitters(map)
	self._emitterArgs = if map
		then { map.data, map.rows, map.cols, map.res }
		else { nil, 0, 0, 1 }
	for _, entry in ipairs(self._workers) do
		if entry.ready then
			entry.actor:SendMessage("emitters", table.unpack(self._emitterArgs, 1, 4))
		end
	end
end

-- Stores this frame's dynamic emitter list (same prepared shape applyDynamicEmitters builds:
-- ex/ey in tile units + radius/intensity/mode/facing/coneAngle/coneEdge). Sent with the next
-- render dispatch; nil clears.
function ParallelSurfaces:SetDynamicEmitters(list)
	self._dynEmitters = if list and #list > 0 then list else nil
end

function ParallelSurfaces:IsConfigured(): boolean
	return self._configured
end

-- Per-frame dispatch. cfg is the flat resolved-lighting table FPRenderer builds (ambient /
-- disabled / player-light scalars). Fire-and-forget: workers render in their parallel phase
-- and commit their strips serially; band content may trail the wall pass by one frame, which
-- is uniform across bands (no tearing) and comparable to Medium's surfaceRate=2 staleness.
function ParallelSurfaces:Dispatch(px, py, angle, fov, pitchOffset, cfg)
	local dyn = self._dynEmitters
	for _, entry in ipairs(self._workers) do
		if entry.ready then
			entry.actor:SendMessage("render", px, py, angle, fov, pitchOffset, cfg, dyn)
		end
	end
end

function ParallelSurfaces:Destroy()
	for _, entry in ipairs(self._workers) do
		entry.actor:Destroy()
	end
	self._workers = {}
	self._configured = false
end

return ParallelSurfaces
