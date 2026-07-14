-- ParallelOverlay: client-side manager for the actor-banded top-down darkness overlay.
-- Clones the SurfaceWorkerTemplate Actor N times with Role="overlay" (each clone's script
-- boots OverlayBandWorker in its own VM), splits a bufW x bufH light-field buffer into N
-- horizontal row bands, and forwards init/emitters/render payloads. Workers own their
-- EditableImage strips; this module never touches pixels itself.
--
-- Unlike the FP managers, the 2D room container is DESTROYED and rebuilt on room swaps
-- (TilemapRenderer is recreated), so Attach() re-points every worker's Container ObjectValue
-- at the new container and re-inits — workers recreate their strip labels under it.
local ParallelOverlay = {}
ParallelOverlay.__index = ParallelOverlay

-- template: the SurfaceWorkerTemplate Actor under PlayerScripts (shared with the FP worker
-- managers; the Role attribute picks the module). numWorkers: band count. bufW/bufH: FULL
-- overlay resolution (Performance.overlayResW/H) — affordable because it's split N ways.
function ParallelOverlay.new(template: Actor, numWorkers: number, bufW: number, bufH: number)
	local self = setmetatable({}, ParallelOverlay)
	self._workers     = {}    -- array of { actor, ready, containerRef }
	self._numWorkers  = numWorkers
	self._bufW        = bufW
	self._bufH        = bufH
	self._initArgs    = nil   -- latest per-worker "init" payloads (array; band rows differ)
	self._emitterArgs = nil   -- latest "emitters" payload (shared by all workers)
	self._lastEmap    = nil   -- identity of the last static map sent (skip per-frame re-sends)
	self._configured  = false

	for i = 1, numWorkers do
		local actor = template:Clone()
		actor.Name = "OverlayWorker" .. i
		actor:SetAttribute("BandIndex", i)
		actor:SetAttribute("Role", "overlay")
		local containerRef = Instance.new("ObjectValue")
		containerRef.Name   = "Container"
		containerRef.Parent = actor  -- Value assigned by Attach (2D container is rebuilt per room)
		-- Parent after configuring so the bootstrap script sees the attributes immediately.
		actor.Parent = template.Parent

		local entry = { actor = actor, ready = actor:GetAttribute("Ready") == true, containerRef = containerRef }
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
-- broadcast (worker VMs boot asynchronously relative to Attach).
function ParallelOverlay:_flushPending(entry, index)
	if self._initArgs and self._initArgs[index] then
		entry.actor:SendMessage("init", table.unpack(self._initArgs[index], 1, 6))
	end
	if self._emitterArgs then
		entry.actor:SendMessage("emitters", table.unpack(self._emitterArgs, 1, 4))
	end
end

-- (Re)binds the workers to a room: points their Container ObjectValues at the room's 2D
-- container, splits [0, bufH-1] into contiguous 0-based row bands, and (re)initializes every
-- worker. Called by TilemapRenderer:SetParallelOverlay on construction — i.e. at startup and
-- again on every room swap. roomCols/roomRows are the room size in tiles (workers place
-- their strips in room-fraction space from tile-unit rects).
function ParallelOverlay:Attach(container: Frame, roomCols: number, roomRows: number)
	local n = self._numWorkers
	local bufH = self._bufH
	local base = math.floor(bufH / n)
	local extra = bufH - base * n  -- first `extra` bands get one additional row
	local y0 = 0
	self._initArgs = table.create(n)
	for i = 1, n do
		local rows = base + (if i <= extra then 1 else 0)
		local y1 = y0 + rows - 1
		self._initArgs[i] = { y0, y1, self._bufW, bufH, roomCols, roomRows }
		local entry = self._workers[i]
		entry.containerRef.Value = container
		if entry.ready then
			entry.actor:SendMessage("init", table.unpack(self._initArgs[i], 1, 6))
		end
		y0 = y1 + 1
	end
	self._configured = true
end

-- Pushes the STATIC baked emitter lightmap (or nil for rooms without emitters). Safe to call
-- every frame with the same map — only an identity CHANGE is forwarded to the workers.
-- Dynamic (remote-player) beams travel with each render dispatch and are evaluated
-- analytically per chunk boundary instead (no lightmap quantization).
function ParallelOverlay:SetStaticEmitters(map)
	if map == self._lastEmap and self._emitterArgs then return end
	self._lastEmap = map
	self._emitterArgs = if map
		then { map.data, map.rows, map.cols, map.res }
		else { nil, 0, 0, 1 }
	for _, entry in ipairs(self._workers) do
		if entry.ready then
			entry.actor:SendMessage("emitters", table.unpack(self._emitterArgs, 1, 4))
		end
	end
end

function ParallelOverlay:IsConfigured(): boolean
	return self._configured
end

-- Per-frame dispatch. All rect/position args in TILE UNITS; cfg is the flat lighting table
-- TilemapRenderer builds; dyn is the prepared dynamic-emitter list (always a table — empty
-- when none — so the argument tuple has no nil holes). Fire-and-forget: strips may trail
-- input by one frame, which the caller's rect padding keeps invisible at screen edges.
function ParallelOverlay:Dispatch(camX, camY, viewW, viewH, posX, posY, facing, cfg, dyn)
	for _, entry in ipairs(self._workers) do
		if entry.ready then
			entry.actor:SendMessage("render", camX, camY, viewW, viewH, posX, posY, facing, cfg, dyn)
		end
	end
end

-- Hides every strip (lighting disabled — the full-bright state draws no darkness).
function ParallelOverlay:Hide()
	for _, entry in ipairs(self._workers) do
		if entry.ready then
			entry.actor:SendMessage("hide")
		end
	end
end

function ParallelOverlay:Destroy()
	for _, entry in ipairs(self._workers) do
		entry.actor:Destroy()
	end
	self._workers = {}
	self._configured = false
end

return ParallelOverlay
