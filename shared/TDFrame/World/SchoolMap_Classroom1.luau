local SectorDocument = require(script.Parent.Parent.Core.SectorDocument)
local B = SectorDocument.new("SchoolMap_Classroom1")

B:Sector({
	ceilTex = "rbxassetid://114444719381176",
	ceilZ = 48,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 0,
	points = {
		{0, 0},
		{256, 0},
		{256, 256},
		{0, 256},
	},
	wallTex = "rbxassetid://92767799073559",
})

local compiled = B:Compile({
	spawnAngle = 0,
	spawnX = 180,
	spawnY = 128,
})
compiled._document = B  -- the live SectorDocument, for the in-game level editor
return compiled
