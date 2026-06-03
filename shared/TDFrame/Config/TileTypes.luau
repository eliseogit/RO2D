-- TileTypes: global tile type definitions for the TDFrame 2D framework.
-- Each tile type has a name, walkable flag, and named texture sets.
-- Rooms reference a textureSet by name — if the set doesn't exist the
-- purple fallback color is used so missing textures are immediately obvious.
return {
	[1] = {
		name     = "Floor",
		walkable = true,
		textureSets = {
			default = {
				color       = Color3.fromRGB(20, 20, 20),
				textures    = { face = "rbxassetid://120460518749172" },
				textureSize = Vector2.new(64, 64),
			},
		},
	},
	[2] = {
		name     = "Wall",
		walkable = false,
		textureSets = {
			default = {
				color       = Color3.fromRGB(255, 255, 255),
				textures    = { face = "rbxassetid://92767799073559" },
				textureSize = Vector2.new(64, 64),
			},
		},
	},
}
