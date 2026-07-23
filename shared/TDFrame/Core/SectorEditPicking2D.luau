-- SectorEditPicking2D: pure hit-testing for the top-down level editor. No
-- Roblox APIs — headless-testable like the rest of the sector pipeline.
--
-- Works against a LIVE SectorDocument directly (not a compiled SectorMap), so
-- sector/vertex/edge picking works mid-edit, before any recompile. Screen
-- coordinates are canvas-space px, matching the 960x540 convention every 2-D
-- UI element in this framework is authored against (Renderer.CANVAS_WIDTH/
-- HEIGHT); camX/camY/zoom are the same three numbers SectorTopDown:GetCamera
-- returns and SetEditCamera consumes, so a picker built from the live edit
-- camera and one built from the normal follow camera behave identically.
local SectorEditPicking2D = {}

function SectorEditPicking2D.ScreenToWorld(camX, camY, zoom, sx, sy): (number, number)
	return camX + sx / zoom, camY + sy / zoom
end

function SectorEditPicking2D.WorldToScreen(camX, camY, zoom, wx, wy): (number, number)
	return (wx - camX) * zoom, (wy - camY) * zoom
end

-- Nearest vertex to world point (wx, wy) within maxDist world px. Returns
-- vertexId, distance — or nil if nothing is close enough. O(vertices): fine
-- for a click-driven pick against maps this small, the same "cheap enough for
-- interactive use" precedent SectorMapViewer's per-pixel debug fill already
-- set.
function SectorEditPicking2D.NearestVertex(doc, wx: number, wy: number, maxDist: number)
	local bestId, bestDist2 = nil, nil
	local maxDist2 = maxDist * maxDist
	for id, v in pairs(doc:Vertices()) do
		local dx, dy = v.x - wx, v.y - wy
		local d2 = dx * dx + dy * dy
		if d2 <= maxDist2 and (not bestDist2 or d2 < bestDist2) then
			bestId, bestDist2 = id, d2
		end
	end
	if not bestId then return nil end
	return bestId, math.sqrt(bestDist2)
end

-- Squared perpendicular distance from (wx,wy) to segment (x1,y1)-(x2,y2),
-- clamped to the segment's extent — the same closest-point-on-segment
-- formula SectorMover already uses for wall pushout.
local function pointSegmentDist2(wx, wy, x1, y1, x2, y2)
	local dx, dy = x2 - x1, y2 - y1
	local len2 = dx * dx + dy * dy
	local t = if len2 > 1e-9 then ((wx - x1) * dx + (wy - y1) * dy) / len2 else 0
	if t < 0 then t = 0 elseif t > 1 then t = 1 end
	local cx, cy = x1 + t * dx, y1 + t * dy
	local ox, oy = wx - cx, wy - cy
	return ox * ox + oy * oy
end

-- Nearest edge to world point (wx, wy) within maxDist world px. Returns
-- sectorId, holeIndex (nil = outer loop), edgePos, distance — exactly the
-- (sectorId, edgePos, holeIndex) addressing SetEdgeTexture/SetEdgeOffset
-- already use, so a picked edge is immediately editable with no translation.
function SectorEditPicking2D.NearestEdge(doc, wx: number, wy: number, maxDist: number)
	local bestSectorId, bestHoleIndex, bestPos, bestDist2 = nil, nil, nil, nil
	local maxDist2 = maxDist * maxDist
	local vertices = doc:Vertices()

	local function scanLoop(sectorId, loop, holeIndex)
		local n = #loop
		for i = 1, n do
			local v1 = vertices[loop[i]]
			local v2 = vertices[loop[i % n + 1]]
			local d2 = pointSegmentDist2(wx, wy, v1.x, v1.y, v2.x, v2.y)
			if d2 <= maxDist2 and (not bestDist2 or d2 < bestDist2) then
				bestSectorId, bestHoleIndex, bestPos, bestDist2 = sectorId, holeIndex, i, d2
			end
		end
	end

	for sectorId, sec in pairs(doc:Sectors()) do
		scanLoop(sectorId, sec.loop, nil)
		if sec.holes then
			for hi, hloop in ipairs(sec.holes) do
				scanLoop(sectorId, hloop, hi)
			end
		end
	end
	if not bestDist2 then return nil end
	return bestSectorId, bestHoleIndex, bestPos, math.sqrt(bestDist2)
end

-- Sector containing world point (wx, wy), or nil. Even-odd ray-cast over the
-- sector's boundary edge SET, mirroring SectorMap:PointInSector's technique
-- but run directly against the LIVE document (no compile needed) so
-- sector-click-select works mid-edit.
function SectorEditPicking2D.SectorAt(doc, wx: number, wy: number)
	local vertices = doc:Vertices()

	local function loopCrossings(loop)
		local n = #loop
		local crossings = 0
		for i = 1, n do
			local v1 = vertices[loop[i]]
			local v2 = vertices[loop[i % n + 1]]
			if (v1.y > wy) ~= (v2.y > wy) then
				local t = (wy - v1.y) / (v2.y - v1.y)
				local cx = v1.x + t * (v2.x - v1.x)
				if cx > wx then
					crossings += 1
				end
			end
		end
		return crossings
	end

	for sectorId, sec in pairs(doc:Sectors()) do
		local inside = loopCrossings(sec.loop) % 2 == 1
		if inside and sec.holes then
			for _, hloop in ipairs(sec.holes) do
				if loopCrossings(hloop) % 2 == 1 then
					inside = false
					break
				end
			end
		end
		if inside then return sectorId end
	end
	return nil
end

return SectorEditPicking2D
