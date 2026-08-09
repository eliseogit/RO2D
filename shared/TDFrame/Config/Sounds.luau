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
	asset  = "rbxassetid://109369741859638",
	looped = false,
	volume = 1,
}

Sounds["test_loop"] = {
	name   = "Test Loop",
	asset  = "rbxassetid://1228230799",
	looped = true,
	volume = 0.6,
}

Sounds["i_see_u"] = {
	name   = "Whisper: 'I see you' ",
	asset  = "rbxassetid://136833080474934",
	looped = false,
	volume = 0.6,
}

Sounds["ui_interact"] = {
	name   = "UI Interact Blip",
	asset  = "rbxassetid://6351509719",
	looped = false,
	volume = 0.8,
}

Sounds["ui_advance"] = {
	name   = "UI Dialogue Advance",
	asset  = "rbxassetid://70853056321940",
	looped = false,
	volume = 0.6,
}

Sounds["map_transition"] = {
	name   = "Map Transition",
	asset  = "rbxassetid://125209584906878",
	looped = false,
	volume = 0.9,
}

Sounds["music_theme_a"] = {
	name   = "Theme A",
	asset  = "rbxassetid://135768960171473",
	looped = true,
	volume = 0.5,
	music  = true,
}

return Sounds
