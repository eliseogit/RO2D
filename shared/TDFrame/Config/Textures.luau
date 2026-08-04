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
--   name   (string) display name shown in the picker menu
--   asset  (string) rbxassetid:// texture id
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

return Textures
