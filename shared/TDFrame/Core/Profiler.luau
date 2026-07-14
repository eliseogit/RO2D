-- Profiler: lightweight frame-time instrumentation for ranking the framework's hot passes.
-- Usage: Profiler.Begin("label") / Profiler.End("label") around a section, and
-- Profiler.FrameEnd() once per Heartbeat. Every REPORT_INTERVAL seconds a summary table
-- is printed to Output: per-label ms/frame (averaged over ALL frames in the window, so
-- passes that skip frames — e.g. RenderSurfaces at surfaceRate 2 — show their true
-- amortized cost), ms/call, worst single call, and call count.
--
-- Labels are also emitted as debug.profilebegin/profileend tags, so the same sections
-- appear in Studio's MicroProfiler (Ctrl+F6) for flame-graph inspection. Sections may
-- nest (e.g. fp.walls.commit inside fp.walls); nested labels are reported flat, so a
-- parent's ms/frame INCLUDES its children — read commits as "portion of the pass".
--
-- Set Profiler.enabled = false to make every call a no-op (report state is untouched).
-- Begin/End cost ~a few hundred ns per pair; only wrap per-frame sections, never per-pixel.
local Profiler = {}
Profiler.enabled = false

local REPORT_INTERVAL = 5  -- seconds between printed reports

local sums   = {}  -- label -> accumulated seconds this window
local maxes  = {}  -- label -> worst single sample (seconds) this window
local counts = {}  -- label -> samples this window
local order  = {}  -- labels in first-seen order, for stable report rows
local starts = {}  -- label -> os.clock() captured by Begin
local windowStart = os.clock()
local frames = 0

function Profiler.Begin(label: string)
	if not Profiler.enabled then return end
	debug.profilebegin(label)
	starts[label] = os.clock()
end

function Profiler.End(label: string)
	if not Profiler.enabled then return end
	debug.profileend()
	local t0 = starts[label]
	if not t0 then return end
	starts[label] = nil
	local dt = os.clock() - t0
	local s = sums[label]
	if s == nil then
		sums[label]   = dt
		maxes[label]  = dt
		counts[label] = 1
		order[#order + 1] = label
	else
		sums[label]   = s + dt
		counts[label] += 1
		if dt > maxes[label] then maxes[label] = dt end
	end
end

-- Call once per Heartbeat, after all instrumented work. Prints and resets the window
-- once REPORT_INTERVAL has elapsed. Windows with no instrumented sections print nothing.
function Profiler.FrameEnd()
	if not Profiler.enabled then return end
	frames += 1
	local now     = os.clock()
	local elapsed = now - windowStart
	if elapsed < REPORT_INTERVAL then return end

	if #order > 0 and frames > 0 then
		print(string.format(
			"=== Profiler: %.1fs window, %d frames (%.1f fps) ===",
			elapsed, frames, frames / elapsed
		))
		print(string.format(
			"%-20s %10s %10s %10s %8s",
			"label", "ms/frame", "ms/call", "max ms", "calls"
		))
		for _, label in ipairs(order) do
			local total = sums[label]
			local n     = counts[label]
			print(string.format(
				"%-20s %10.3f %10.3f %10.3f %8d",
				label,
				total / frames * 1000,
				total / n * 1000,
				maxes[label] * 1000,
				n
			))
		end
	end

	table.clear(sums)
	table.clear(maxes)
	table.clear(counts)
	table.clear(order)
	windowStart = now
	frames = 0
end

return Profiler
