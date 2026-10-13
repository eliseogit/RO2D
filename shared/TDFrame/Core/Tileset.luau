-- Tileset: pure atlas math for the surface-painting system — resolves a
-- (tileset, tileKey) pair into either an exact pixel rectangle or a normalized
-- UV rectangle, and converts between world px and grid cells.
--
-- No Roblox APIs and no Roblox datatypes anywhere in this module (in
-- particular NOT Vector2, which Config/Sprites.luau uses for its sheet
-- frameSize): every value in and out is a plain number, so the whole thing runs
-- under the luau CLI in tests/sector-smoke.sh with no new global shim. Same
-- headless-testable discipline as SectorGeometry/SectorEditPicking2D.
--
-- TWO RECT FLAVORS, deliberately not interchangeable:
--
--   PixelRect  exact integer atlas pixels, NO inset. For ImageLabel's
--              ImageRectOffset/ImageRectSize (top-down editor + gameplay
--              raster) and for the CPU blit in SectorTopDown.buildRaster.
--              These are discrete pixel operations — insetting would hand the
--              blit a 15px source for a 16px tile and shear the output.
--
--   UVRect     normalized 0..1 corners, inset by HALF A TEXEL. For
--              EditableMesh UVs (SectorMeshBuilder). The GPU samples
--              bilinearly, so a UV exactly on the tile's boundary blends in
--              the neighbouring atlas entry's texels — the classic atlas
--              bleed. Half a texel is the standard inset that keeps every
--              sample strictly inside the intended tile. This is a mitigation,
--              not a cure: atlases should also ship with 1-2px gutters.
--
-- Do not "simplify" these into one function. The bleed fix is required for one
-- and harmful to the other.
--
-- WHY SUBDIVISION MAKES ATLASES SAFE AT ALL: today's flat UVs are unbounded
-- planar map coordinates (SectorMeshBuilder emits t[1]/TILE_PX, so a vertex at
-- map x=512 gets u=32) and rely on the sampler WRAPPING a whole texture. An
-- atlas cannot survive that — u=32 wraps to the same texel as u=0, i.e. some
-- arbitrary other tile. The painted-cell pipeline never asks a UV to wrap:
-- each emitted triangle lies inside exactly one cell, so its UVs are generated
-- directly into that tile's rect and never leave it. Wrapping is avoided
-- structurally rather than clamped after the fact.
--
-- CORNER ORDER: UVRect returns 4 corners matching a cell quad's own corner
-- order in MAP space, y increasing south:
--     1 = (x0, y0) top-left      2 = (x1, y0) top-right
--     3 = (x1, y1) bottom-right  4 = (x0, y1) bottom-left
-- A consumer assigns corner i to vertex i with no further bookkeeping — the
-- same "permute the corner list, don't branch" shape SectorGeometry's
-- DECAL_LOCAL_CORNERS already uses. v=0 is the TOP of the source image, per
-- the convention DecalQuad established and the user confirmed in Studio.
local Tilesets = require(script.Parent.Parent.Config.Tilesets)
local Textures = require(script.Parent.Parent.Config.Textures)
local Sprites  = require(script.Parent.Parent.Config.Sprites)

local Tileset = {}

-- Matches the engine's TILE_PX (SectorMeshBuilder/SectorTopDown) and
-- SectorEditOverlay.BASE_GRID, so an undeclared tile size lines up with every
-- existing grid in the editor.
Tileset.DEFAULT_TILE_PX = 16

-- Half a source texel, in atlas pixels. See the header's UVRect note.
local UV_INSET_PX = 0.5

-- Namespace prefix for a raw Config/Textures.luau entry addressed as a
-- paintable "tileset" of exactly one tile, keyed TEXTURE_TILE_KEY (see
-- below). Chosen to be unrepresentable as a real Tilesets.luau key (Lua
-- table keys never contain "@" by this project's own naming convention), so
-- there is no collision risk between the two registries. Deliberately NOT
-- ":" as the separator despite reading naturally that way — this exact
-- string doubles as a TileSurfaces/<key>.model.json FILENAME
-- (SectorMeshBuilder looks the painted cell's `set` field up verbatim via
-- FindFirstChild), and ":" is forbidden in a Windows filename; "_" isn't.
-- Exposed publicly so SectorTilePalette/SectorEditOverlay build the SAME
-- "@texture_<key>" string this module parses, rather than each hardcoding
-- the convention independently.
Tileset.TEXTURE_PREFIX = "@texture_"
Tileset.TEXTURE_TILE_KEY = "whole"

-- Same idea as TEXTURE_PREFIX, one namespace over for Config/Sprites.luau —
-- lets a decal-eligible sprite (single `.asset`, no directions/frames/sheet)
-- with declared imageW/imageH be painted as a whole tile too, via the SAME
-- Tileset.FromTexture below (it's already generic over any
-- {name,asset,imageW,imageH,cellW,cellH}-shaped entry, regardless of which
-- config table it came from). A separate prefix rather than reusing
-- TEXTURE_PREFIX because Textures.luau and Sprites.luau keys are independent
-- namespaces that could otherwise collide on the same string.
Tileset.SPRITE_PREFIX = "@sprite_"

-- Same idea once more, but self-describing: the hex digits IN THE KEY are
-- the whole definition, so a color needs no Config table entry to exist at
-- all — unlike TEXTURE_PREFIX/SPRITE_PREFIX, Get's color branch never looks
-- anything up in a registry.
Tileset.COLOR_PREFIX = "@color_"

-- Parses a 6-hex-digit color string (case-insensitive) into three 0..1
-- floats. Returns nil — not an error — for anything malformed, the same
-- non-error framing FromTexture already uses for missing dimensions.
local function parseHex(hex: string): (number?, number?, number?)
	if type(hex) ~= "string" or #hex ~= 6 or hex:match("%X") then
		return nil
	end
	local n = tonumber(hex, 16)
	if not n then return nil end
	return
		math.floor(n / 65536) % 256 / 255,
		math.floor(n / 256) % 256 / 255,
		n % 256 / 255
end

-- Synthesizes a REAL single-tile tileset from a plain 6-hex-digit color
-- string — no Config lookup needed, a color is self-describing. Same result
-- shape as FromTexture (tiles = {whole = ...}, cellW/cellH default to the
-- standard tile size) so every OTHER function in this module treats it
-- identically to a real or texture-backed tileset, no per-consumer
-- special-casing.
--
-- imageW/imageH are DUMMY but REAL numbers (DEFAULT_TILE_PX), not nil —
-- required, not decorative: UVRect below unconditionally divides by
-- set.imageW/imageH with no nil-guard, and SectorMeshBuilder calls UVRect
-- for every painted floor/ceiling/wall cell before checking anything else —
-- nil here would crash the first-person mesh compiler the instant a color
-- cell exists in a map, even though nothing RENDERS colors in first person
-- yet (SectorMeshBuilder's own IsPlaceholder skip-guard is what actually
-- keeps a color cell out of the compiled mesh — see that file).
function Tileset.FromColor(hex: string, cellW: number?, cellH: number?)
	local r, g, b = parseHex(hex)
	if not r then return nil end
	return {
		name = "#" .. hex:upper(), image = nil,
		colorR = r, colorG = g, colorB = b,
		imageW = Tileset.DEFAULT_TILE_PX, imageH = Tileset.DEFAULT_TILE_PX,
		tileW = Tileset.DEFAULT_TILE_PX, tileH = Tileset.DEFAULT_TILE_PX,
		cellW = cellW or Tileset.DEFAULT_TILE_PX,
		cellH = cellH or Tileset.DEFAULT_TILE_PX,
		autoGrid = false,
		tiles = { [Tileset.TEXTURE_TILE_KEY] = { col = 0, row = 0 } },
	}
end

-- Synthesizes a REAL single-tile tileset from a Config/Textures.luau-SHAPED
-- entry ({name, asset, imageW?, imageH?, cellW?, cellH?}) — not a degenerate
-- placeholder. tileW/tileH are set to the texture's own REAL declared
-- imageW/imageH (never e.g. 1x1), which is what makes the result
-- indistinguishable from an author hand-writing a genuine one-tile
-- Tilesets.luau entry to every OTHER function in this module (PixelRect/
-- UVRect math, and everything built on them) — no per-consumer special-
-- casing required anywhere else. Requires BOTH imageW and imageH; returns
-- nil otherwise — a texture not yet paintable-as-a-tile is exactly like an
-- unconfigured tileset, not an error.
--
-- Takes the entry TABLE directly, not a registry key, so it's a pure
-- function testable with a plain fixture the same way every other function
-- here already is — this codebase deliberately never binds its headless
-- tests to live Config data (see this file's own header, and
-- sector-smoke.sh's, on why); the registry lookup lives only in Get below.
function Tileset.FromTexture(entry)
	if not entry or not entry.imageW or not entry.imageH then
		return nil
	end
	return {
		name = entry.name, image = entry.asset,
		imageW = entry.imageW, imageH = entry.imageH,
		tileW = entry.imageW, tileH = entry.imageH,
		cellW = entry.cellW or Tileset.DEFAULT_TILE_PX,
		cellH = entry.cellH or Tileset.DEFAULT_TILE_PX,
		autoGrid = false,
		tiles = { [Tileset.TEXTURE_TILE_KEY] = { col = 0, row = 0 } },
	}
end

-- Synthesized-tileset cache, keyed by the full "@texture_<key>" name. The
-- inputs (a Config/Textures.luau entry's own fields) are static for the
-- lifetime of the process, so a synthesized entry never needs to be rebuilt
-- once created — this is purely to avoid reallocating an identical table on
-- every single Get() call across a raster build (called per painted cell,
-- not per pixel, but still worth avoiding needless garbage).
local textureTilesetCache = {}

function Tileset.Get(setName: string?)
	if not setName then return nil end
	local real = Tilesets[setName]
	if real then return real end
	if setName:sub(1, #Tileset.TEXTURE_PREFIX) == Tileset.TEXTURE_PREFIX then
		local cached = textureTilesetCache[setName]
		if cached then return cached end
		local key = setName:sub(#Tileset.TEXTURE_PREFIX + 1)
		local synthesized = Tileset.FromTexture(Textures[key])
		if synthesized then
			textureTilesetCache[setName] = synthesized
		end
		return synthesized
	end
	if setName:sub(1, #Tileset.SPRITE_PREFIX) == Tileset.SPRITE_PREFIX then
		local cached = textureTilesetCache[setName]
		if cached then return cached end
		local key = setName:sub(#Tileset.SPRITE_PREFIX + 1)
		local synthesized = Tileset.FromTexture(Sprites[key])
		if synthesized then
			textureTilesetCache[setName] = synthesized
		end
		return synthesized
	end
	if setName:sub(1, #Tileset.COLOR_PREFIX) == Tileset.COLOR_PREFIX then
		-- Cache key normalized to uppercase hex so "@color_ff0000" and
		-- "@color_FF0000" (e.g. from a hand-edited world file) resolve to
		-- the SAME cache entry instead of silently fragmenting into two.
		local key = setName:sub(#Tileset.COLOR_PREFIX + 1):upper()
		local cacheKey = Tileset.COLOR_PREFIX .. key
		local cached = textureTilesetCache[cacheKey]
		if cached then return cached end
		local synthesized = Tileset.FromColor(key)
		if synthesized then
			textureTilesetCache[cacheKey] = synthesized
		end
		return synthesized
	end
	return nil
end

-- (tileW, tileH): the size of one tile IN THE ATLAS IMAGE, in source pixels.
-- Drives PixelRect/UVRect only.
function Tileset.TileSize(set): (number, number)
	return set.tileW or Tileset.DEFAULT_TILE_PX, set.tileH or Tileset.DEFAULT_TILE_PX
end

-- (cellW, cellH): the size of one painted cell IN THE WORLD, in world px.
-- Drives WorldToCell/CellBounds/CellCenter/CellRange only.
--
-- Separate from TileSize because the two coincide only for a 1:1 atlas. Roblox
-- exposes NO texture-filtering control on any 3-D surface (verified against the
-- API: MeshPart, SurfaceAppearance, Texture and Decal all lack ResampleMode —
-- it exists only on GUI ImageLabel/ImageButton, which is why the top-down view
-- can be crisp and first person cannot). The standard remedy for pixel art is
-- to upscale the SOURCE atlas with nearest-neighbour so bilinear magnification
-- has far less to smear.
--
-- That remedy must not move the world. If `cellW` didn't exist, re-exporting a
-- 16px atlas at 4x would mean tileW = 64, which would silently quadruple every
-- painted cell's footprint and shift every map already painted. With the two
-- split, an upscale is `tileW = 64, cellW = 16` and nothing in the world moves.
--
-- Defaults to TileSize, so every tileset authored before this existed — and
-- every ordinary 1:1 atlas — behaves exactly as it did.
function Tileset.CellSize(set): (number, number)
	local tw, th = Tileset.TileSize(set)
	return set.cellW or tw, set.cellH or th
end

-- Grid extent DERIVED from the atlas dimensions rather than stored on the
-- tileset — see Config/Tilesets.luau's header on why there is no cols/rows
-- field to fall out of sync. A partial trailing column/row is simply not
-- addressable.
function Tileset.Grid(set): (number, number)
	local tw, th = Tileset.TileSize(set)
	return math.floor((set.imageW or 0) / tw), math.floor((set.imageH or 0) / th)
end

-- True when this tileset has no usable artwork yet: no image, an empty id, or
-- one of the "YOUR_..._HERE" template ids Config/Sprites.luau established for
-- unfinished entries. Painting against a placeholder is legal by design (block
-- out the level first, draw the art later); it is the RENDERER's job to
-- substitute a checker, which is why this module only reports the fact and
-- generates nothing — a generated image would need Roblox APIs and would cost
-- this module its headless-testable character.
function Tileset.IsPlaceholder(set): boolean
	local img = set.image
	if type(img) ~= "string" or img == "" then return true end
	return string.find(img, "YOUR_", 1, true) ~= nil
end

-- Stand-in colour for a tile whose atlas has no artwork yet, as PLAIN h,s,v
-- numbers in 0..1 — not a Color3, which would be a Roblox datatype and would
-- cost this module its headless-testable character (see the header). Callers
-- build Color3.fromHSV from it.
--
-- Hashed from the tile key so a placeholder tile is the same colour in the
-- palette, the editor overlay and the gameplay raster, and stays that colour
-- across sessions — blocking out a level needs tiles to be TELLABLE APART, and
-- one flat grey for everything would defeat the whole point of painting before
-- the art exists.
function Tileset.PlaceholderHSV(tileKey: string): (number, number, number)
	local h = 0
	for i = 1, #tileKey do
		h = (h * 31 + string.byte(tileKey, i)) % 360
	end
	return h / 360, 0.45, 0.85
end

-- AUTO-GRID keys: "r<row>c<col>", 0-based, e.g. "r0c0", "r9c15". A tileset with
-- `autoGrid = true` makes every cell of its atlas addressable without naming
-- them one by one — a 256x160 sheet of 16px tiles is 160 cells, and hand-
-- authoring 160 config entries to paint with any of them is not a workflow.
--
-- Deliberately NOT zero-padded. Padding would make sorting trivial but ties the
-- key to the atlas's current dimensions, so growing a 10-row sheet to 100 rows
-- would silently invalidate every painted cell. Unpadded keys stay valid
-- forever; TileKeys sorts them numerically instead (see below).
local AUTO_PATTERN = "^r(%d+)c(%d+)$"

function Tileset.AutoKey(col: number, row: number): string
	return "r" .. row .. "c" .. col
end

-- Resolves a tile key to its { col, row } definition — an explicit `tiles`
-- entry if there is one, otherwise an auto-grid cell when the tileset opted in.
-- Explicit entries WIN, so a sheet can carry friendly aliases ("grass_edge_n")
-- for the cells that earn a name while the rest stay addressable by position.
function Tileset.TileDef(set, tileKey: string?)
	if not tileKey then return nil end
	local explicit = set.tiles and set.tiles[tileKey]
	if explicit then return explicit end
	if not set.autoGrid then return nil end
	local row, col = string.match(tileKey, AUTO_PATTERN)
	if not row then return nil end
	col, row = tonumber(col), tonumber(row)
	local cols, rows = Tileset.Grid(set)
	if col >= cols or row >= rows then return nil end
	return { col = col, row = row }
end

-- Sorted tile keys — deterministic palette ordering, and deterministic test
-- expectations. pairs() order over the tiles table is not stable.
--
-- Auto-grid keys sort by (row, col) NUMERICALLY, so the palette reads in the
-- atlas's own reading order. A plain string sort would put "r0c10" before
-- "r0c2", scattering the sheet.
function Tileset.TileKeys(set): { string }
	local keys, claimed = {}, {}
	for k, def in pairs(set.tiles or {}) do
		keys[#keys + 1] = k
		-- A named entry CLAIMS its cell, so the same tile is not also listed
		-- under its positional key — one cell, one palette entry, named if it
		-- has earned a name. The positional key still RESOLVES (see TileDef):
		-- suppressing it from the listing must not orphan cells already painted
		-- with it before the alias existed.
		if type(def) == "table" and type(def.col) == "number" and type(def.row) == "number" then
			claimed[Tileset.AutoKey(def.col, def.row)] = true
		end
	end
	if set.autoGrid then
		local cols, rows = Tileset.Grid(set)
		for row = 0, rows - 1 do
			for col = 0, cols - 1 do
				local k = Tileset.AutoKey(col, row)
				if not claimed[k] and not (set.tiles and set.tiles[k]) then
					keys[#keys + 1] = k
				end
			end
		end
	end
	table.sort(keys, function(a, b)
		local ar, ac = string.match(a, AUTO_PATTERN)
		local br, bc = string.match(b, AUTO_PATTERN)
		-- Named aliases sort first, alphabetically; auto cells follow in
		-- reading order, so hand-named tiles stay at the top of the palette.
		if ar and br then
			ar, ac, br, bc = tonumber(ar), tonumber(ac), tonumber(br), tonumber(bc)
			if ar ~= br then return ar < br end
			return ac < bc
		end
		if ar then return false end
		if br then return true end
		return a < b
	end)
	return keys
end

-- ============================================================
-- SHEETS: one virtual tileset over several uploaded pieces
-- ============================================================
--
-- A source sheet bigger than Roblox's 1024px upload cap has to be cut into
-- pieces (tools/atlassplit.py), and each piece is its own Tilesets entry. Cut
-- lines follow the cap, not the art, so one wall set routinely straddles two or
-- three pieces — and painting it meant hopping between them in the palette.
--
-- A SHEET entry describes the original, uncut sheet instead:
--
--   Tilesets["schoolhorror"] = {
--       name  = "...", cellW = 16, cellH = 16,
--       sheet = {
--           cols = 60, rows = 32,              -- the ORIGINAL sheet's tile grid
--           pieces = {                         -- first match wins
--               { set = "schoolhorror_1hi_00", col = 2, row = 0 },
--               { set = "schoolhorror_1",      col = 2, row = 0 },
--           },
--           used    = { "..##..", ... },       -- optional, tools/sheetmask.py
--           regions = { { name, col, row, cols, rows }, ... },  -- optional
--       },
--   }
--
-- A piece covers the sheet rect starting at its (col, row), sized by that
-- piece's OWN grid (Tileset.Grid) — so a 4x hi-res piece and a 2x piece can
-- overlap and the earlier one wins, which is how a partially re-exported sheet
-- is described without re-listing what moved.
--
-- Cells painted from a sheet store SHEET coordinates ("r10c5" on the original
-- grid). SectorDocument:Compile translates them to (piece, piece-local key)
-- before anything renders, so renderers, mesh grouping and TileSurfaces
-- template lookup all keep seeing ordinary piece tilesets. The payoff is that
-- re-cutting or re-scaling a sheet becomes a config edit: stored paint never
-- names a piece, so it never needs migrating.

function Tileset.IsSheet(set): boolean
	return type(set) == "table" and type(set.sheet) == "table"
end

function Tileset.SheetGrid(set): (number, number)
	return set.sheet.cols or 0, set.sheet.rows or 0
end

-- Parses an auto-grid key into 0-based (col, row), or nil.
function Tileset.ParseAutoKey(tileKey: string?): (number?, number?)
	if type(tileKey) ~= "string" then return nil end
	local row, col = string.match(tileKey, AUTO_PATTERN)
	if not row then return nil end
	return tonumber(col), tonumber(row)
end

-- The piece covering sheet cell (col, row): its tileset name and the
-- piece-local auto key. nil when no piece covers it, or when a listed piece is
-- missing from the registry (Validate reports that case by name).
function Tileset.SheetPiece(set, col: number, row: number): (string?, string?)
	for _, piece in ipairs(set.sheet.pieces or {}) do
		local p = Tileset.Get(piece.set)
		if p and not Tileset.IsSheet(p) then
			local lc, lr = col - piece.col, row - piece.row
			local pc, pr = Tileset.Grid(p)
			if lc >= 0 and lr >= 0 and lc < pc and lr < pr then
				return piece.set, Tileset.AutoKey(lc, lr)
			end
		end
	end
	return nil
end

-- Resolves a painted (setName, tileKey) to what actually renders it:
-- (set, setName, tileKey). An ordinary tileset passes straight through; a
-- sheet resolves to its covering piece. Returns nil for an unknown set, or a
-- sheet cell no piece covers.
function Tileset.ResolveTile(setName: string?, tileKey: string?)
	local set = Tileset.Get(setName)
	if not set then return nil end
	if not Tileset.IsSheet(set) then
		return set, setName, tileKey
	end
	local col, row = Tileset.ParseAutoKey(tileKey)
	if not col then return nil end
	local pieceName, pieceKey = Tileset.SheetPiece(set, col, row)
	if not pieceName then return nil end
	return Tileset.Get(pieceName), pieceName, pieceKey
end

-- The sheet (if any) that lists `pieceName` as a piece. Iterates the live
-- registry; nil when the set belongs to no sheet.
function Tileset.SheetOfPiece(pieceName: string?): string?
	if not pieceName or not Tilesets then return nil end
	for name, set in pairs(Tilesets) do
		if Tileset.IsSheet(set) then
			for _, piece in ipairs(set.sheet.pieces or {}) do
				if piece.set == pieceName then
					return name
				end
			end
		end
	end
	return nil
end

-- Reverse of ResolveTile for cells painted BEFORE their sheet existed (they
-- store a piece name): (sheetName, sheetKey) for the same spot on the original
-- sheet. Anything not a sheet piece passes through unchanged. Used by the
-- eyedropper, so sampling old paint lands the brush — and the palette — on the
-- sheet. The sheet may resolve that spot to a DIFFERENT piece (a hi-res one
-- listed earlier); it is the same art, so that is an upgrade, not a change.
function Tileset.ToSheetKey(setName: string?, tileKey: string?): (string?, string?)
	local sheetName = Tileset.SheetOfPiece(setName)
	if not sheetName then return setName, tileKey end
	local sheet = Tilesets[sheetName]
	local set = Tileset.Get(setName)
	local def = set and Tileset.TileDef(set, tileKey)
	if not def then return setName, tileKey end
	for _, piece in ipairs(sheet.sheet.pieces) do
		if piece.set == setName then
			return sheetName, Tileset.AutoKey(piece.col + def.col, piece.row + def.row)
		end
	end
	return setName, tileKey
end

-- True when sheet cell (col, row) has art, per the sheet's `used` mask. A sheet
-- without a mask reports every cell used — the mask only ever hides cells.
function Tileset.SheetUsed(set, col: number, row: number): boolean
	local used = set.sheet.used
	if not used then return true end
	local line = used[row + 1]
	return line ~= nil and string.sub(line, col + 1, col + 1) == "#"
end

-- The config block the editor's X export prints for a sheet's regions, ready
-- to paste over the matching REGIONS block in Config/Tilesets.luau. Regions are
-- created in a running playtest, which cannot write source files — this is the
-- same print-and-paste bridge maps use.
function Tileset.SerializeSheetRegions(setName: string, set): string
	local out = {
		"-- REGIONS:" .. setName .. " — the level editor's X export prints this block;",
		"-- paste the printed one over this one.",
		string.format("Tilesets[%q].sheet.regions = {", setName),
	}
	for _, r in ipairs(set.sheet.regions or {}) do
		out[#out + 1] = string.format("\t{ name = %q, col = %d, row = %d, cols = %d, rows = %d },",
			r.name, r.col, r.row, r.cols, r.rows)
	end
	out[#out + 1] = "}"
	out[#out + 1] = "-- END REGIONS:" .. setName
	return table.concat(out, "\n")
end

local function validateSheet(set, bad)
	local sheet = set.sheet
	local cols, rows = sheet.cols, sheet.rows
	if type(cols) ~= "number" or cols < 1 or type(rows) ~= "number" or rows < 1 then
		bad("sheet.cols/rows must be positive numbers (got %s, %s)", tostring(cols), tostring(rows))
		return
	end
	local cw, ch = Tileset.CellSize(set)
	if type(sheet.pieces) ~= "table" or #sheet.pieces == 0 then
		bad("sheet has no pieces")
	end
	for i, piece in ipairs(sheet.pieces or {}) do
		local p = Tileset.Get(piece.set)
		if not p then
			bad("piece %d: tileset %q does not exist", i, tostring(piece.set))
		elseif Tileset.IsSheet(p) then
			bad("piece %d: %q is itself a sheet", i, piece.set)
		elseif type(piece.col) ~= "number" or type(piece.row) ~= "number" then
			bad("piece %d (%s) needs numeric col/row", i, piece.set)
		else
			-- Every piece must agree on world cell size, or the same painted
			-- cell would change footprint depending on which piece renders it.
			local pw, ph = Tileset.CellSize(p)
			if pw ~= cw or ph ~= ch then
				bad("piece %d (%s) has cell size %dx%d, sheet has %dx%d", i, piece.set, pw, ph, cw, ch)
			end
			local pc, pr = Tileset.Grid(p)
			if piece.col < 0 or piece.row < 0 or piece.col + pc > cols or piece.row + pr > rows then
				bad("piece %d (%s) at (col %d, row %d) overhangs the %dx%d sheet",
					i, piece.set, piece.col, piece.row, cols, rows)
			end
		end
	end
	if sheet.used then
		if #sheet.used ~= rows then
			bad("sheet.used has %d rows, sheet has %d", #sheet.used, rows)
		end
		for i, line in ipairs(sheet.used) do
			if #line ~= cols then
				bad("sheet.used row %d is %d chars, sheet has %d cols", i - 1, #line, cols)
				break
			end
		end
	end
	for i, r in ipairs(sheet.regions or {}) do
		if type(r.name) ~= "string" or type(r.col) ~= "number" or type(r.row) ~= "number"
			or type(r.cols) ~= "number" or type(r.rows) ~= "number" or r.cols < 1 or r.rows < 1 then
			bad("region %d needs name, col, row, cols, rows", i)
		elseif r.col < 0 or r.row < 0 or r.col + r.cols > cols or r.row + r.rows > rows then
			bad("region %q overhangs the %dx%d sheet", r.name, cols, rows)
		end
	end
end

-- ok, { errorStrings }. Structural only — it cannot tell whether the asset id
-- resolves to a real image, and deliberately does NOT treat a placeholder as an
-- error (see IsPlaceholder). Called by the palette at open time so a
-- mis-authored tileset reports as a readable list instead of failing later as
-- an arithmetic error deep in the raster.
function Tileset.Validate(set, setName: string?): (boolean, { string })
	local label = setName or "?"
	local errs = {}
	local function bad(fmt, ...)
		errs[#errs + 1] = string.format("[Tileset:%s] " .. fmt, label, ...)
	end

	if type(set) ~= "table" then
		return false, { string.format("[Tileset:%s] not a table", label) }
	end

	-- A sheet has no image or grid of its own — its pieces do.
	if Tileset.IsSheet(set) then
		validateSheet(set, bad)
		return #errs == 0, errs
	end

	local tw, th = Tileset.TileSize(set)
	if type(tw) ~= "number" or tw <= 0 or type(th) ~= "number" or th <= 0 then
		bad("tileW/tileH must be positive numbers (got %s, %s)", tostring(tw), tostring(th))
	end
	if type(set.imageW) ~= "number" or set.imageW <= 0
		or type(set.imageH) ~= "number" or set.imageH <= 0 then
		bad("imageW/imageH must be positive numbers (got %s, %s)",
			tostring(set.imageW), tostring(set.imageH))
	end

	-- Bail before the per-tile range checks if the grid itself is unusable —
	-- otherwise every tile reports a bogus out-of-range error on top of the
	-- real one.
	if #errs > 0 then
		return false, errs
	end

	local cols, rows = Tileset.Grid(set)
	if cols < 1 or rows < 1 then
		bad("atlas %dx%d is smaller than one %dx%d tile", set.imageW, set.imageH, tw, th)
	end
	-- autoGrid makes every cell addressable, so an empty `tiles` table is fine
	-- there; only a set with neither named tiles nor autoGrid has nothing to
	-- paint with. Auto cells need no range check — TileDef derives them from
	-- the grid and rejects out-of-range keys by construction.
	local named = type(set.tiles) == "table" and next(set.tiles) ~= nil
	if not named and not set.autoGrid then
		bad("has no tiles and no autoGrid")
	elseif named then
		for key, t in pairs(set.tiles) do
			if type(t) ~= "table" or type(t.col) ~= "number" or type(t.row) ~= "number" then
				bad("tile %q needs numeric col/row", key)
			elseif t.col < 0 or t.col >= cols or t.row < 0 or t.row >= rows then
				bad("tile %q at (col %s, row %s) is outside the %dx%d grid",
					key, tostring(t.col), tostring(t.row), cols, rows)
			end
		end
	end

	return #errs == 0, errs
end

-- Exact atlas pixel rect (x, y, w, h), or nil for an unknown tile key. No
-- inset — see the header.
function Tileset.PixelRect(set, tileKey: string?): (number?, number?, number?, number?)
	local t = Tileset.TileDef(set, tileKey)
	if not t then return nil end
	local tw, th = Tileset.TileSize(set)
	return t.col * tw, t.row * th, tw, th
end

-- Mirror a corner list horizontally / vertically in TEXEL space: the quad's
-- left vertices come to sample the tile's right texels, and vice versa.
local function mirrorX(c) return { c[2], c[1], c[4], c[3] } end
local function mirrorY(c) return { c[4], c[3], c[2], c[1] } end

-- Rotate the ART clockwise by k quarter-turns, which is a right-shift of the
-- corner list: after one turn the quad's top-left vertex shows what used to be
-- the tile's bottom-left texel.
local function rotate(c, k)
	if k == 0 then return c end
	local out = table.create(4)
	for i = 1, 4 do
		out[i] = c[((i - 1 - k) % 4) + 1]
	end
	return out
end

-- Normalized, half-texel-inset UV corners for one tile, as
-- { {u,v}, {u,v}, {u,v}, {u,v} } in the corner order documented in the header.
-- Returns nil for an unknown tile key.
--
-- rotation is in DEGREES clockwise and is floored to a quarter turn (the paint
-- UI only ever produces multiples of 90; a stray 45 degrades to 0 rather than
-- producing a sheared, unrenderable mapping). Flips are applied BEFORE the
-- rotation, so "flipX then rotate 90" and "rotate 90 then flipX" are different
-- results and this module commits to the former — the order a tile editor
-- conventionally uses.
function Tileset.UVRect(set, tileKey: string?, rotation: number?, flipX: boolean?, flipY: boolean?)
	local px, py, pw, ph = Tileset.PixelRect(set, tileKey)
	if not px then return nil end

	local iw, ih = set.imageW, set.imageH
	local u0 = (px + UV_INSET_PX) / iw
	local u1 = (px + pw - UV_INSET_PX) / iw
	local v0 = (py + UV_INSET_PX) / ih
	local v1 = (py + ph - UV_INSET_PX) / ih

	local corners = { { u0, v0 }, { u1, v0 }, { u1, v1 }, { u0, v1 } }
	if flipX then corners = mirrorX(corners) end
	if flipY then corners = mirrorY(corners) end
	return rotate(corners, math.floor((rotation or 0) / 90) % 4)
end

-- World px -> 0-based grid cell. Uses floor, so negative world coordinates
-- (legal — map bounds are authored, not clamped to the origin) land on
-- negative cell indices rather than folding onto positive ones.
function Tileset.WorldToCell(set, wx: number, wy: number): (number, number)
	local tw, th = Tileset.CellSize(set)
	return math.floor(wx / tw), math.floor(wy / th)
end

-- Grid cell -> world px bounds (x0, y0, x1, y1); x1/y1 are exclusive, matching
-- WorldToCell's floor.
function Tileset.CellBounds(set, cx: number, cy: number): (number, number, number, number)
	local tw, th = Tileset.CellSize(set)
	local x0, y0 = cx * tw, cy * th
	return x0, y0, x0 + tw, y0 + th
end

-- Inclusive range of cell columns (or rows) touching the inclusive world-px
-- span [a, b]. Returns two numbers and allocates nothing: this is called once
-- per scanline inside SectorTopDown's raster inner loop, where returning a
-- table would allocate per pixel row of every painted sector.
--
-- The pairing with CellBounds is the property that matters and the one that is
-- easy to get subtly wrong: iterating cxA..cxB and clamping each cell's bounds
-- to the span must cover every pixel of [a, b] EXACTLY once — no gap at a cell
-- boundary, no doubled pixel where two cells meet.
function Tileset.CellRange(set, a: number, b: number): (number, number)
	local tw = Tileset.CellSize(set)
	return math.floor(a / tw), math.floor(b / tw)
end

-- World px center of a cell — the point paint-clipping tests against
-- SectorEditPicking2D.SectorAt, so a cell is owned by the sector under its
-- MIDDLE rather than under whichever corner happened to be sampled.
function Tileset.CellCenter(set, cx: number, cy: number): (number, number)
	local tw, th = Tileset.CellSize(set)
	return cx * tw + tw / 2, cy * th + th / 2
end

return Tileset
