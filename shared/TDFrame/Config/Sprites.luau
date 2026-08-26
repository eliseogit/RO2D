-- Sprites: defines all billboard sprite types for the TDFrame 2D framework.
-- Sprites render in both 2D topdown view (ImageLabel) and FP view (billboard projection).
--
-- PATTERNS SUPPORTED:
--   Single static        — one asset, no animation, no direction
--   Animated             — frames array + fps
--   Directional static   — directions table, one asset per direction (1, 4, or 8 dirs)
--   Directional animated — directions table, array of assets per direction
--   Sprite sheet         — sheet + frameSize + directions as Vector2 offset arrays
--
-- FIELDS:
--   name         (string)   display name
--   asset        (string)   single asset ID — used when no directions/frames defined
--   frames       (table)    array of asset IDs for non-directional animation
--   sheet        (string)   sprite sheet asset ID — used with frameSize + directions
--   frameSize    (Vector2)  pixel size of one frame on the sheet
--   directions   (table)    keyed by "north"/"south"/"east"/"west" (and diagonals for 8-dir)
--                           value is asset ID (static) or array of asset IDs (animated)
--                           or array of Vector2 offsets (sprite sheet)
--   viewAngles   (number)   optional — 4 or 8. When set, FP view selects the
--                           displayed frame based on the viewer's angle relative
--                           to this sprite's facing direction (Doom-style rotation).
--                           The directions table must contain the corresponding
--                           cardinal keys (north/south/east/west). When nil/absent,
--                           current behavior: the direction key follows the sprite's
--                           own world-facing, no viewer-angle computation.
--                           2D top-down view is unaffected regardless of this field.
--   fps          (number)   animation frames per second (0 or nil = no animation)
--   animated     (boolean)  true = cycles through frames; false = static
--   width        (number)   sprite width in tile units
--   height       (number)   sprite height in tile units
--   collision    (boolean)  true = blocks player movement
--   collider     (table)    optional AABB tuning for collision: { width, height, offsetX, offsetY }
--                           all fields optional — width/height default to 16 px, offsetX/offsetY to 0
--                           e.g. collider = { width = 12, height = 20, offsetX = 0, offsetY = 4 }
--   interactable (boolean)  true = player can press Z to interact
--   dialogue     (table)    optional default pages shown on interact, e.g.
--                           { "Hello!", "How are you?" } — a per-room obj.dialogue
--                           override on the instance still wins when set
--   onInteract   (function) optional callback; fires after the dialogue completes,
--                           or immediately when no dialogue is present.
--                           Receives ONE argument, `ctx`, the interaction
--                           context (InteractionHandler:SetContextProvider,
--                           built in GameManager) — a config module can't
--                           require its way to the live AudioManager, so this
--                           table is the path to it:
--                             ctx.PlaySound(key, x?, y?, z?)
--                                 spatial one-shot of a Config/Sounds.luau KEY,
--                                 at this sprite's own position unless a map-px
--                                 position is given; gets the same occlusion +
--                                 reverb treatment as any world source
--                             ctx.PlayUI(key)
--                                 non-spatial one-shot on the master bus (no
--                                 distance falloff) — for UI-style cues
--                             ctx.x, ctx.y   this sprite's map-px position
--                             ctx.sprite     the live sprite instance
--                           Callbacks that declare no parameters keep working
--                           unchanged — they just ignore the argument.
--   sound        (string)   optional Config/Sounds.luau KEY (not an asset id —
--                           same key-indirection as objects' `type` field into
--                           THIS table): every placed object of this sprite
--                           type automatically emits that sound as a looping
--                           spatial source at its position (AudioManager
--                           creates/destroys these alongside the room's
--                           placed sound entities; sprite positions are
--                           static, so the emitter never needs to move)
--   imageW, imageH  (number, OPTIONAL) the sprite's `asset` texture's REAL
--     PIXEL dimensions — NOT the same thing as width/height above, which are
--     the billboard's on-screen size in TILE units. Declaring BOTH on an
--     entry that also has a single real `asset` (no directions/frames/sheet)
--     makes it paintable as a whole floor/ceiling/wall tile from the level
--     editor's Decals tab (Core/Tileset.luau's Tileset.FromTexture
--     synthesizes a real single-tile tileset from them) — the same
--     declaration Config/Textures.luau entries use for the same reason:
--     nothing in this pipeline can learn an image's real pixel size on its
--     own. Leaving them unset changes nothing about this entry's existing
--     use as a placeable sprite — it just isn't offered as a paintable tile.
--   cellW, cellH  (number, OPTIONAL) world px per painted cell, default 16
--     if omitted. Only meaningful alongside imageW/imageH, and unrelated to
--     width/height (which stay in TILE units for the billboard).
--
-- Also needs a shared/TDFrame/TileSurfaces/@sprite_<key>.model.json template
-- before it renders correctly in first person — same requirement and reason
-- (SurfaceAppearance.ColorMap is Plugin-security) a Tilesets.luau entry
-- already has. `tools/settileids.py --sprite` writes an entry's
-- imageW/imageH/asset and its template together; see tools/README.md.

local Sprites = {}

-- ============================================================
-- EXAMPLE: Single static sprite (barrel, crate, lamp, etc.)
-- ============================================================
Sprites["barrel"] = {
	name         = "Barrel",
	asset        = "rbxassetid://YOUR_ASSET_ID_HERE",
	width        = 1,
	height       = 1,
	animated     = false,
	collision    = true,
	collider     = { width = 12, height = 20, offsetX = 0, offsetY = 4 },
	interactable = false,
}

-- ============================================================
-- EXAMPLE: Animated non-directional sprite (torch, fire, etc.)
-- ============================================================
Sprites["torch"] = {
	name         = "Torch",
	frames       = {
		"rbxassetid://YOUR_FRAME_1_HERE",
		"rbxassetid://YOUR_FRAME_2_HERE",
		"rbxassetid://YOUR_FRAME_3_HERE",
	},
	fps          = 8,
	width        = 0.5,
	height       = 1,
	animated     = true,
	collision    = false,
	interactable = false,
}

-- ============================================================
-- EXAMPLE: Directional static sprite (simple NPC, sign, etc.)
-- ============================================================
Sprites["npc_simple"] = {
	name         = "Villager",
	directions   = {
		south = "rbxassetid://YOUR_SOUTH_ASSET_HERE",
		north = "rbxassetid://YOUR_NORTH_ASSET_HERE",
		east  = "rbxassetid://YOUR_EAST_ASSET_HERE",
		west  = "rbxassetid://YOUR_WEST_ASSET_HERE",
	},
	width        = 1,
	height       = 1,
	animated     = false,
	collision    = false,
	interactable = true,
}

-- ============================================================
-- EXAMPLE: Directional animated sprite (walking NPC, enemy)
-- ============================================================
Sprites["npc_guard"] = {
	name         = "Guard",
	animated     = true,
	fps          = 8,
	directions   = {
		south = {
			"rbxassetid://YOUR_SOUTH_FRAME_1_HERE",
			"rbxassetid://YOUR_SOUTH_FRAME_2_HERE",
		},
		north = {
			"rbxassetid://YOUR_NORTH_FRAME_1_HERE",
			"rbxassetid://YOUR_NORTH_FRAME_2_HERE",
		},
		east  = {
			"rbxassetid://YOUR_EAST_FRAME_1_HERE",
			"rbxassetid://YOUR_EAST_FRAME_2_HERE",
		},
		west  = {
			"rbxassetid://YOUR_WEST_FRAME_1_HERE",
			"rbxassetid://YOUR_WEST_FRAME_2_HERE",
		},
	},
	width        = 1,
	height       = 1,
	collision    = false,
	interactable = true,
}

-- ============================================================
-- EXAMPLE: Sprite sheet (efficient for many frames/directions)
-- ============================================================
Sprites["npc_sheet"] = {
	name      = "Sheet NPC",
	sheet     = "rbxassetid://YOUR_SHEET_ASSET_HERE",
	frameSize = Vector2.new(24, 32),
	animated  = true,
	fps       = 8,
	viewAngles = 4,
	directions = {
		south = { Vector2.new(0,0),  Vector2.new(24,0),  Vector2.new(48,0)  },
		north = { Vector2.new(0,32), Vector2.new(24,32), Vector2.new(48,32) },
		east  = { Vector2.new(0,64), Vector2.new(24,64), Vector2.new(48,64) },
		west  = { Vector2.new(0,96), Vector2.new(24,96), Vector2.new(48,96) },
	},
	width        = 1,
	height       = 1,
	collision    = false,
	interactable = false,
}

-- The old module-scope test Sound Instance (played via onInteract) is gone:
-- a side-effecting require that parented a raw Sound into Workspace, outside
-- the AudioManager's master bus (so it ignored pause-ducking and every other
-- mix control). Replaced by the `sound` field below — a proper looping
-- spatial source — and the interact blip now comes from AudioManager's own
-- ui_interact cue.
Sprites["sp"] = {
	name         = "Test Sprite Decal",
	width        = 1,
	height       = 1,
	animated     = false,
	collision    = false,
	interactable = false,
	asset = "rbxassetid://114794457469422",
	imageW = 480,
	imageH = 360,
}

Sprites["test_object"] = {
	name         = "Test Object",
	asset        = "rbxassetid://114794457469422",
	width        = 1.5,
	height       = 1.5,
	animated     = false,
	collision    = true,
	collider     = { width = 10, height = 10, offsetX = 0, offsetY = 0 },
	interactable = true,
	dialogue     = {"Why was 6 afraid of 7?", "7 8 9!", "AHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHH"},
	sound        = "test_loop",
	onInteract	 = function(ctx)
		print("I can execute functions too!")
		-- Fires once the dialogue finishes, spatially from this object.
		ctx.PlaySound("i_see_u")

	end,
}

return Sprites
