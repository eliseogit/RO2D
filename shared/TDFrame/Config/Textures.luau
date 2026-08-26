-- Textures: named registry of texture asset ids for sector floor/ceiling/wall
-- textures, edge wall overrides, and decals — the level editor's config-driven
-- asset picker (SectorAssetPicker, opened from SectorEditPanel) reads this
-- table so those fields can be chosen from a menu instead of hand-typed/
-- copy-pasted `rbxassetid://...` strings.
--
-- IMPORTANT asymmetry with Sprites.luau: picking a texture entry writes
-- entry.asset (the raw id string) into the field — sector floorTex/ceilTex/
-- wallTex, edge wallTex, and decal tex all store the id directly, with no
-- key-indirection. This is the OPPOSITE of Sprites, where an object's `type`
-- field stores the Sprites TABLE KEY itself (SpriteManager looks it up via
-- `self._sprites[obj.type]`), not an asset id. Don't conflate the two pickers.
--
-- FIELDS:
--   name    (string) display name shown in the picker menu
--   asset   (string) rbxassetid:// texture id
--   imageW, imageH  (number, OPTIONAL) the texture's real pixel dimensions.
--     Declaring BOTH makes this entry paintable as a whole floor/ceiling/
--     wall tile from the level editor's Textures tab (Core/Tileset.luau's
--     Tileset.FromTexture synthesizes a real single-tile tileset from
--     them) — the SAME declaration a Config/Tilesets.luau entry already
--     needs, and for the same reason: nothing in this pipeline can learn an
--     image's real pixel size on its own. Leaving them unset changes
--     nothing about this entry's existing uses (sector floorTex/ceilTex/
--     wallTex, edge wallTex, decal tex) — it just isn't offered as a
--     paintable tile yet.
--   cellW, cellH  (number, OPTIONAL) world px per painted cell, default 16
--     (the standard tile footprint) if omitted. Only meaningful alongside
--     imageW/imageH.
--
-- Also needs a shared/TDFrame/TileSurfaces/@texture_<key>.model.json
-- template before it renders correctly in first person — same requirement
-- and same reason (SurfaceAppearance.ColorMap is Plugin-security) a
-- Tilesets.luau entry already has. `tools/settileids.py --texture` writes
-- an entry's imageW/imageH/id and its template together; see
-- tools/README.md for the full workflow.
--
-- Seeded with the two real texture ids currently in use (previously
-- hand-copied as local constants independently in SectorFlat.luau/
-- SectorStep.luau/SectorGauntlet.luau) — add more here as new textures are
-- brought in, same "grows over time" convention as Sprites.luau.

local Textures = {}

Textures["brown_wooden_wall"] = {
	name  = "Brown Wooden Wall",
	asset = "rbxassetid://92767799073559",
}

Textures["Wooden Floor"] = {
	name  = "Wooden Floor",
	asset = "rbxassetid://120460518749172",
}

Textures["White Ceiling"] = {
	name = "White Ceiling",
	asset = "rbxassetid://114444719381176",
}

Textures["SchoolMap Wooden Floor"] = {
	name  = "SchoolMap Wooden Floor",
	asset = "rbxassetid://74757030779562",
}

Textures["jspmfloortex"] = {
	name = "SchoolMap Wooden Floor",
	asset = "rbxassetid://74757030779562",
	imageW = 256,
	imageH = 256,
}

return Textures
