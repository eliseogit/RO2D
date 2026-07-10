-- GetWallAppearance: resolves the visual appearance for a single tile.
-- Lookup priority (highest to lowest):
--   1. tileMeta[row][col]                         — per-tile override authored in the room data
--   2. tileTypes[tileType].textureSets[setName]   — global type default, set by roomData.textureSet
--   3. FALLBACK                                   — magenta sentinel so missing textures are obvious
-- Returns a table { textures: {face?: string}, color: Color3, textureSize: Vector2, light: number? }.
-- `light` is the per-tile ambient override (from tileMeta only); nil means "no override",
-- and the caller (FPRenderer) resolves the ambient from room/global defaults instead.
local FALLBACK = {
	textures    = {},
	color       = Color3.fromRGB(255, 0, 255),
	textureSize = Vector2.new(64, 64),
	light       = nil,  -- no per-tile ambient override
}

local function GetWallAppearance(roomData, tileTypes, row, col)
	local tileType = roomData.tiles and roomData.tiles[row] and roomData.tiles[row][col]
	if not tileType then return FALLBACK end

	if roomData.tileMeta then
		local rowMeta = roomData.tileMeta[row]
		if rowMeta and rowMeta[col] then
			local m = rowMeta[col]
			return {
				textures    = m.textures    or {},
				color       = m.color       or FALLBACK.color,
				textureSize = m.textureSize or FALLBACK.textureSize,
				light       = m.light,  -- per-tile ambient override; nil if absent
			}
		end
	end

	local tileDef = tileTypes and tileTypes[tileType]
	if not tileDef then return FALLBACK end

	local setName = roomData.textureSet
	if not setName then return FALLBACK end

	local textureSet = tileDef.textureSets and tileDef.textureSets[setName]
	if not textureSet then return FALLBACK end

	return {
		textures    = textureSet.textures    or {},
		color       = textureSet.color       or FALLBACK.color,
		textureSize = textureSet.textureSize or FALLBACK.textureSize,
		light       = nil,  -- no per-type light level; ambient resolved from room/global default
	}
end

return GetWallAppearance
