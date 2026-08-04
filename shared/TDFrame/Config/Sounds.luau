-- Sounds: named registry of audio assets for the spatial-audio system —
-- placeable sound entities, sprite-attached loops (Sprites.luau's optional
-- `sound` field), per-map music (SectorDocument:SetMusic), and UI/event
-- one-shots (AudioManager:PlayUI). The level editor's config-driven asset
-- picker (SectorAssetPicker, opened from SectorEditPanel) reads this table so
-- a sound entity's `sound` field can be chosen from a menu.
--
-- The KEY is the identity, like Sprites.luau (a sound entity's `sound` field
-- and the map's `music` field store the TABLE KEY, not an asset id) — the
-- same key-indirection asymmetry Textures.luau's header documents for the
-- texture-vs-sprite pickers. AudioManager resolves keys via this table at
-- LoadRoom/PlayUI time and warns-and-skips unknown keys (SpriteManager's
-- unknown-type convention).
--
-- FIELDS:
--   name    (string)  display name shown in the picker menu
--   asset   (string)  rbxassetid:// audio id
--   looped  (boolean) loop forever (ambient beds) vs one-shot
--   volume  (number)  0..1 base volume, multiplied by a sound entity's own
--                     volume field and the runtime acoustics gain
--   music   (boolean?) informational tag: entry is intended for the per-map
--                     music field (non-spatial master-bus playback)
--
-- Entries with "YOUR_..." placeholder ids are templates — the picker's
-- existing hasPlaceholder filter hides them until a real id is pasted in,
-- same convention as Sprites.luau's npc templates. Grows over time.

local Sounds = {}

Sounds["test_scream"] = {
	name   = "Test Scream",
	asset  = "rbxassetid://134174568137329",
	looped = false,
	volume = 1,
}

Sounds["test_loop"] = {
	name   = "Test Loop",
	asset  = "rbxassetid://134174568137329",
	looped = true,
	volume = 0.6,
}

Sounds["ui_interact"] = {
	name   = "UI Interact Blip",
	asset  = "rbxassetid://YOUR_INTERACT_SOUND_ID_HERE",
	looped = false,
	volume = 0.8,
}

Sounds["ui_advance"] = {
	name   = "UI Dialogue Advance",
	asset  = "rbxassetid://YOUR_ADVANCE_SOUND_ID_HERE",
	looped = false,
	volume = 0.6,
}

Sounds["map_transition"] = {
	name   = "Map Transition",
	asset  = "rbxassetid://YOUR_TRANSITION_SOUND_ID_HERE",
	looped = false,
	volume = 0.9,
}

Sounds["music_theme_a"] = {
	name   = "Theme A",
	asset  = "rbxassetid://YOUR_MUSIC_ASSET_ID_HERE",
	looped = true,
	volume = 0.5,
	music  = true,
}

return Sounds
