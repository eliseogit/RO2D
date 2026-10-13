-- Tilesets: named registry of tile ATLASES — one image holding a grid of tiles,
-- each addressed by a named key. Backs the level editor's Surface Paint mode
-- (SectorTilePalette), where a creator paints individual floor cells instead of
-- giving a whole sector one repeating floorTex.
--
-- KEY INDIRECTION (matches Sprites.luau/Sounds.luau, NOT Textures.luau):
-- a painted cell stores the tileset key AND the tile key —
-- { set = "interior", tile = "carpet_c" } — never an asset id and never a
-- column/row pair. Two reasons, both learned from the existing registries:
--   1. Textures.luau writes entry.asset straight into the field (see its own
--      header note on that asymmetry). That works for a whole-surface texture
--      because the id IS the identity. A tile's identity is "which cell of
--      which atlas", which no single string can carry.
--   2. Storing col/row instead of a name would freeze the atlas layout: moving
--      "carpet_c" one cell to the right while reorganising the sheet would
--      silently repaint every map that used it. A name survives re-layout;
--      coordinates do not.
--
-- FIELDS (per tileset):
--   name    (string)  display name shown in the palette
--   image   (string)  rbxassetid:// of the atlas. May be absent or a
--                     "YOUR_..._HERE" placeholder — see PLACEHOLDERS below
--   imageW  (number)  atlas width in pixels
--   imageH  (number)  atlas height in pixels
--   tileW   (number)  tile width in the ATLAS IMAGE, px (optional, default 16)
--   tileH   (number)  tile height in the ATLAS IMAGE, px (optional, default 16)
--   cellW   (number)  world px one painted cell covers (optional, default tileW)
--   cellH   (number)  world px one painted cell covers (optional, default tileH)
--
-- BLURRY TILES IN FIRST PERSON — why cellW/cellH exist:
-- Roblox exposes no texture-filtering control on any 3-D surface (MeshPart,
-- SurfaceAppearance, Texture and Decal all lack ResampleMode; it exists only on
-- GUI ImageLabel/ImageButton, which is why the top-down view is crisp). A 16px
-- tile magnified across 4 studs is bilinear-filtered into mush, and there is no
-- switch to turn that off.
--
-- The remedy is to re-export the atlas UPSCALED with NEAREST-NEIGHBOUR — 4x is
-- a good start — so magnification has far less to smear. Then set tileW/tileH
-- to the new source tile size and pin cellW/cellH to the world size you had:
--
--   16px art at 1x:  imageW = 256,  imageH = 160,  tileW = 16,  (cellW defaults to 16)
--   same art at 4x:  imageW = 1024, imageH = 640,  tileW = 64,  cellW = 16, cellH = 16
--
-- Nothing else changes: the tile grid, every tile key, every normalized UV and
-- every already-painted cell's world footprint stay identical. Without cellW,
-- bumping tileW to 64 would quadruple each painted cell's size in the world and
-- shift every map you had already painted.
--   tiles   (table)   [tileKey] = { col, row, name?, category? }
--                     col/row are 0-BASED grid coordinates into the atlas
--
-- Columns/rows are NOT stored — Core/Tileset.luau derives them from
-- imageW/tileW and imageH/tileH. One less field that can disagree with itself,
-- and one less thing to update when an atlas is re-exported at a new size.
--
-- Tile size is per-TILESET, not global: a 16px floor set and a 32px rug set can
-- coexist in one map. 16 is the default because it matches the engine's
-- TILE_PX / SectorEditOverlay.BASE_GRID everywhere else.
--
-- PLACEHOLDERS: an entry with a missing or "YOUR_..._HERE" image is legal and
-- paintable — Tileset.IsPlaceholder reports it and the renderers substitute a
-- generated checker, so level layout can be blocked out before any finished
-- artwork exists. Same "template entry" convention Sprites.luau already uses.
--
-- OPTIONAL METADATA: `name` and `category` on a tile are presentation only
-- (palette label and grouping); nothing in the engine reads them. Rotation and
-- flipping are NOT declared here — they are per-CELL paint state, since the
-- same tile is routinely placed at several orientations.

local Tilesets = {}

-- Grass_Tiles_1 — the first real atlas. A 16x10 grid, 160 cells. `autoGrid`
-- makes every one of them paintable as "r<row>c<col>" (r0c0 .. r9c15) without
-- hand-authoring 160 entries.
--
-- Sourced from a 256x160 sheet of 16px tiles, re-exported 4x with NEAREST-
-- NEIGHBOUR to 1024x640 (each source pixel became an exact 4x4 block — the art
-- is bit-identical, there is just more of it). This is the fix for blurry tiles
-- in first person: see the cellW/cellH note in the header. 4x is the ceiling,
-- not a starting point — Roblox caps uploaded images at 1024x1024, and 256x4 is
-- exactly 1024, so an 8x export would be downscaled on upload and gain nothing.
--
-- tileW/tileH are the 4x SOURCE tile size; cellW/cellH pin the WORLD cell back
-- to 16, so nothing already painted moved.
--
-- Name the cells you actually use as you go, by adding them to `tiles` below:
-- an explicit entry overrides the auto key for that cell and sorts to the TOP
-- of the palette. A painted cell stores whichever key it was painted with, so
-- adding an alias does NOT retro-rename existing paint — and RENAMING or
-- removing a key that maps already-painted cells will orphan them (they render
-- magenta in the editor and are skipped in 3-D). Add aliases freely; change
-- them before you have painted much.
Tilesets["grass_1"] = {
	name     = "Grass Tiles 1",
	image    = "rbxassetid://133275643882597",  -- Grass_Tiles_1@4x
	imageW   = 1024,
	imageH   = 640,
	tileW    = 64,   -- atlas px per tile (4x source)
	tileH    = 64,
	cellW    = 16,   -- WORLD px per painted cell — unchanged by the upscale
	cellH    = 16,
	autoGrid = true,
	tiles    = {
		-- e.g. grass_plain = { col = 0, row = 0, name = "Plain Grass" },
	},
}

-- Japanese School Horror — a 32px sheet, split across EIGHT atlases because the
-- source is 1920x1024 and Roblox refuses anything over 1024 in either axis.
-- WHY SPLIT RATHER THAN SHRINK: an oversized upload is downscaled by Roblox, with
-- filtering, at whatever non-integer ratio makes it fit (1920 -> 1024 is 0.533x).
-- That is worse than blurry — a 32px tile grid resampled to 0.533x is no longer a
-- tile grid, so PixelRect/UVRect would address fractional tiles and every tile
-- would sample its neighbours' edges. Cutting on tile boundaries loses nothing:
-- each tile is addressed independently, so the only cost is that one visual group
-- of tiles may live in two atlases.
--
-- Regenerate (or re-cut at a different scale) with:
--   python3 tools/atlassplit.py "Horror School CLIP FILE v1.4.png" \
--       out/schoolhorror --tile 32 --scale 2
-- then rename the pieces into reading order. See tools/README.md.
--
-- tileW/tileH = 64 is the 2x-upscaled SOURCE tile size; cellW/cellH = 16 is the
-- WORLD size of a painted cell. That pairing is deliberate and is what makes
-- these read as sharp as Grass_Tiles_1: 64 atlas px across 16 world px is 4
-- texels per world px, exactly what the grass sheet carries. Raising cellW to 32
-- would make each tile twice as big in the world and half as sharp; nothing needs
-- re-uploading to try it, it is one number per entry.
--
-- Every entry is paintable RIGHT NOW against the placeholder ids below (hashed
-- colour swatches stand in for the art) — but each one needs its real id AND a
-- matching shared/TDFrame/TileSurfaces/<key>.model.json before the artwork or its
-- transparent margins will render. `python3 tools/settileids.py` does both.
-- The eight uploaded ids, one per piece, in the sheet's own reading order. Kept
-- as a plain literal table — one line per id, each greppable by its key — rather
-- than built from the loop index below: an id is the one field that is edited by
-- hand (or by tools/settileids.py) after every re-upload, and a value spliced
-- together at runtime is neither searchable nor patchable.
local SCHOOL_IDS = {
	schoolhorror_1 = "rbxassetid://98868667352454",
	schoolhorror_2 = "rbxassetid://103529363713374",
	schoolhorror_3 = "rbxassetid://72090938812472",
	schoolhorror_4 = "rbxassetid://102309666524081",
	schoolhorror_5 = "rbxassetid://122978278687587",
	schoolhorror_6 = "rbxassetid://89148497656331",
	schoolhorror_7 = "rbxassetid://YOUR_SCHOOLHORROR_7_HERE",
	schoolhorror_8 = "rbxassetid://YOUR_SCHOOLHORROR_8_HERE",
}

-- Which slice of the original sheet each piece came from, so a tile can be found
-- again in the source art.
local SCHOOL_REGIONS = {
	"cols 2-15, rows 0-15",   "cols 16-29, rows 0-15",
	"cols 30-43, rows 0-15",  "cols 44-57, rows 0-15",
	"cols 2-15, rows 16-31",  "cols 16-29, rows 16-31",
	"cols 30-43, rows 16-31", "cols 44-57, rows 16-31",
}

-- The STRUCTURE is generated because all eight pieces are identical in every
-- field that matters — eight hand-copied blocks differing only in a name and an
-- id is eight chances for one to disagree about tileW or cellW, which renders as
-- that atlas alone being subtly the wrong size.
for i, region in ipairs(SCHOOL_REGIONS) do
	local key = "schoolhorror_" .. i
	Tilesets[key] = {
		name     = string.format("School Horror %d/8  (%s)", i, region),
		image    = SCHOOL_IDS[key],
		imageW   = 896,
		imageH   = 1024,
		tileW    = 64,   -- atlas px per tile (32px source, exported 2x)
		tileH    = 64,
		cellW    = 16,   -- WORLD px per painted cell — matches Grass_Tiles_1
		cellH    = 16,
		autoGrid = true, -- 14x16 = 224 cells per atlas, all paintable as r<row>c<col>
		tiles    = {},
	}
end

-- schoolhorror_1hi_00/_10 — schoolhorror_1's TOP HALF (source tile cols 2-15,
-- rows 0-7) re-exported at 4x instead of 2x (2026-08-26), doubling texel
-- density to 8/world-px. schoolhorror_1's own 14x16-tile region at 4x is
-- 1792x2048px, over Roblox's 1024 cap, so it split into a 2x2 grid — but only
-- the TOP half's two pieces are kept at 4x here. Regenerate with:
--   python3 tools/atlassplit.py <cropped-to-schoolhorror_1's-region>.png \
--       out/schoolhorror_1hi --tile 32 --scale 4 --no-crop
--
-- cellW/cellH = 16, NOT the 32 atlassplit.py prints by default (its own
-- generic "cellW = source tile size" assumption) — every other tileset here
-- fixes cellW at 16 regardless of source tile size; using 32 would double the
-- world size of every cell painted with this art.
--
-- WHY ONLY THE TOP HALF: the bottom half's two pieces (_01/_11 in the 2x2
-- split) were built and shipped too (2026-08-26), but Studio testing hit
-- SectorMeshBuilder's live-EditableMesh budget hard — SchoolMap went from 5
-- groups (pre-upscale) to 8 with all four hi-res pieces, and a real session
-- landed at a ceiling of 7, sometimes less. Reverted _01/_11 back to sharing
-- the ORIGINAL 2x schoolhorror_1 piece below (its id was never deleted from
-- Roblox, just unreferenced — no new upload needed) to bring SchoolMap back
-- to 7 groups with real margin. _00/_10 cover 330 of 425 painted placements
-- (78%) so this keeps the sharpest art where it's actually used most; revisit
-- if EDITABLE_BUDGET ever gets real headroom (fewer OTHER groups, or a higher
-- verified platform cap).
--
-- Old-schoolhorror_1 (14x16 grid) -> new-piece tile key mapping, for anything
-- that still needs to translate an r<row>c<col>: 2x2 split at old-local col 7
-- / row 8 — top-left (_00) keeps (row,col); top-right (_10) subtracts 7 from
-- col. (Bottom-left/bottom-right would subtract 8 from row, and 8+7
-- respectively, but those two pieces were reverted — see above.)
-- SchoolMap.luau's placements were migrated this way, pixel-verified against
-- the real split pieces before the migration ran, in the same pass that
-- added this block.
Tilesets["schoolhorror_1hi_00"] = {
	name     = "School Horror 1hi (top-left)  (cols 2-8, rows 0-7)",
	image    = "rbxassetid://80124242191352",
	imageW   = 896,
	imageH   = 1024,
	tileW    = 128,  -- atlas px per tile (32px source, exported 4x)
	tileH    = 128,
	cellW    = 16,   -- WORLD px per painted cell — matches every other tileset here
	cellH    = 16,
	autoGrid = true, -- 7x8 = 56 cells, paintable as r<row>c<col>
	tiles    = {},
}
Tilesets["schoolhorror_1hi_10"] = {
	name     = "School Horror 1hi (top-right)  (cols 9-15, rows 0-7)",
	image    = "rbxassetid://131743657255685",
	imageW   = 896,
	imageH   = 1024,
	tileW    = 128,
	tileH    = 128,
	cellW    = 16,
	cellH    = 16,
	autoGrid = true,
	tiles    = {},
}
-- schoolhorror — the WHOLE original sheet as ONE paintable tileset. This is
-- what the palette shows: the source art in its own 60x32 layout, so a wall
-- set is found where it is drawn instead of scattered across the pieces above.
-- The pieces stay exactly as they are (they are what gets uploaded and
-- rendered); this entry only says where each one sits on the original grid.
-- See Core/Tileset.luau's SHEETS section for how a painted sheet cell resolves.
--
-- Piece ORDER is priority: the 4x hi-res top half is listed before the 2x
-- schoolhorror_1 it overlaps, so sheet rows 0-7 of cols 2-15 render hi-res and
-- rows 8-15 fall through to the 2x piece — the same split SchoolMap uses today.
-- Re-cut or re-scale the sheet by editing this list; painted cells store sheet
-- coordinates, so nothing already painted needs migrating.
--
-- `used` hides empty cells in the palette (a running game can't read pixels
-- out of an uploaded image). Regenerate after editing the source art with:
--   python3 tools/sheetmask.py "Horror School CLIP FILE v1.4.png" --tile 32
--
-- The schoolhorror_N / _1hi_* entries are hidden from the palette's tileset
-- cycler (they belong to this sheet) but still resolve, so cells painted
-- against them before this existed keep rendering. Alt+click on one moves the
-- brush onto this sheet.
Tilesets["schoolhorror"] = {
	name  = "School Horror (full sheet)",
	cellW = 16,
	cellH = 16,
	sheet = {
		cols = 60,
		rows = 32,
		pieces = {
			{ set = "schoolhorror_1hi_00", col = 2,  row = 0 },
			{ set = "schoolhorror_1hi_10", col = 9,  row = 0 },
			{ set = "schoolhorror_1",      col = 2,  row = 0 },
			{ set = "schoolhorror_2",      col = 16, row = 0 },
			{ set = "schoolhorror_3",      col = 30, row = 0 },
			{ set = "schoolhorror_4",      col = 44, row = 0 },
			{ set = "schoolhorror_5",      col = 2,  row = 16 },
			{ set = "schoolhorror_6",      col = 16, row = 16 },
			{ set = "schoolhorror_7",      col = 30, row = 16 },
			{ set = "schoolhorror_8",      col = 44, row = 16 },
		},
		-- 1187 of 1920 cells have art.
		used = {
		"..##############################..########################..",
		"..##############################..########################..",
		"..#######.##########.###########..#######.######..####..##..",
		"..#######.##########.###########..#######.######..####..##..",
		"..#..######..##.........####......##....#.#..#..............",
		"..##.######.##########.#####.###..#########.##.#######......",
		"..##.######.##########.###.#.####.#########.##.#######......",
		"..#..........##.######..##.#.###..#.##.......#.#######......",
		"..#######################.........############.#######......",
		"..#######################.####.###############.#######......",
		"..#######################.####.###############.#######......",
		"..#######################.####.###############.#######......",
		"..#######################.####.###############.#######......",
		"............................................................",
		"...............#######....########............########......",
		"..############.#######....########.##.##..##.#########......",
		"..############.##.........########.##.##...###########......",
		"..######.#####............########.##.##..############......",
		"..######.#####.########.................######.#######......",
		"..#..........#...####.....########....################......",
		"..##........##.###.#####..########.#.#.##..###########......",
		"..##........##.###.#####..########.#.####.############......",
		"..#..........#.#########..########.....#..#.................",
		"..############....######..........############.#######......",
		"..############.###..###..########.############.#######......",
		"..############.#.#####...########.############.#######......",
		"..############.####.####.########.############.#######......",
		"..############.####.####.#############.####....#######......",
		"...................##..#####...#.###########...#######......",
		"...##.##..######################.###########...#######......",
		"...##.##..######################......#....#................",
		"....................#####.##................................",
		},
		regions = {},
	},
}

-- REGIONS:schoolhorror — the level editor's X export prints this block;
-- paste the printed one over this one.
Tilesets["schoolhorror"].sheet.regions = {
}
-- END REGIONS:schoolhorror

-- Starter placeholder set: a 8x8 grid of 16px tiles. Every key here is real
-- and paintable today (rendering falls back to the checker until `image` is
-- pointed at finished art), so the editor is usable before any atlas is drawn.
Tilesets["interior"] = {
	name   = "Interior",
	image  = "rbxassetid://YOUR_INTERIOR_ATLAS_HERE",
	imageW = 128,
	imageH = 128,
	tileW  = 16,
	tileH  = 16,
	tiles  = {
		floor_plain  = { col = 0, row = 0, name = "Plain Floor",   category = "floor" },
		floor_tiled  = { col = 1, row = 0, name = "Tiled Floor",   category = "floor" },
		carpet_c     = { col = 2, row = 0, name = "Carpet Center", category = "carpet" },
		carpet_edge  = { col = 3, row = 0, name = "Carpet Edge",   category = "carpet" },
		carpet_inner = { col = 4, row = 0, name = "Carpet Corner", category = "carpet" },
		wood_h       = { col = 0, row = 1, name = "Wood Boards H", category = "wood" },
		wood_v       = { col = 1, row = 1, name = "Wood Boards V", category = "wood" },
		stone_rough  = { col = 2, row = 1, name = "Rough Stone",   category = "stone" },
	},
}

return Tilesets
