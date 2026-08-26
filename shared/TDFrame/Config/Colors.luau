-- Colors: named preset palette for the level editor's paint palette Colors
-- tab (SectorTilePalette) — lets a floor/ceiling/wall cell be painted a flat
-- color with no texture asset at all, e.g. a plain green surface.
--
-- Unlike Textures.luau/Sprites.luau, a color needs no `asset` id and no
-- TileSurfaces template: the 6-hex-digit `hex` field IS the complete
-- definition (Core/Tileset.luau's Tileset.FromColor parses it directly, no
-- registry lookup at Get-time). This file exists ONLY to populate the
-- palette's Colors tab with a friendly, named, reusable set — add more
-- entries here as needed, same "grows over time" convention as
-- Sprites.luau/Textures.luau.
--
-- FIELDS:
--   name  (string)  display name shown in the palette
--   hex   (string)  6 hex digits, no leading "#", case-insensitive
--
-- First-person rendering is not yet implemented for color-painted cells —
-- they render correctly in the 2-D top-down view, the editor preview, and
-- the palette itself, but are skipped entirely when compiling first-person
-- geometry (see SectorMeshBuilder.luau's `set.colorR` skip-guard in its
-- floor/ceiling/wall build loops). A color-painted floor/ceiling/wall cell
-- simply doesn't appear in first person yet.

local Colors = {}

Colors["red"]    = { name = "Red",    hex = "C0392B" }
Colors["orange"] = { name = "Orange", hex = "D35400" }
Colors["yellow"] = { name = "Yellow", hex = "F1C40F" }
Colors["green"]  = { name = "Green",  hex = "27AE60" }
Colors["teal"]   = { name = "Teal",   hex = "16A085" }
Colors["blue"]   = { name = "Blue",   hex = "2980B9" }
Colors["purple"] = { name = "Purple", hex = "8E44AD" }
Colors["pink"]   = { name = "Pink",   hex = "D980B0" }
Colors["brown"]  = { name = "Brown",  hex = "6E4A2E" }
Colors["black"]  = { name = "Black",  hex = "1A1A1A" }
Colors["white"]  = { name = "White",  hex = "ECECEC" }
Colors["gray"]   = { name = "Gray",   hex = "7F8C8D" }

return Colors
