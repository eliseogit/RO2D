local SectorDocument = require(script.Parent.Parent.Core.SectorDocument)

local B = SectorDocument.new("SectorGauntlet")
B:SetMusic("music_theme_a")
B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 48,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 0,
	holes = {
		{
			{96, 80},
			{192, 80},
			{192, 96},
			{112, 96},
			{112, 192},
			{192, 192},
			{192, 208},
			{96, 208},
		},
	},
	points = {
		{32, 32},
		{352, 32},
		{352, 64},
		{352, 128},
		{352, 160},
		{256, 160},
		{256, 288},
		{64, 288},
		{32, 256},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 72,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 6,
	points = {
		{352, 64},
		{384, 64},
		{384, 128},
		{352, 128},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 72,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 12,
	points = {
		{384, 64},
		{416, 64},
		{416, 128},
		{384, 128},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 72,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 18,
	points = {
		{416, 64},
		{448, 64},
		{448, 128},
		{416, 128},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 72,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 24,
	points = {
		{448, 64},
		{480, 64},
		{480, 128},
		{448, 128},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 72,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 24,
	holes = {
		{
			{544, 176},
			{608, 176},
			{608, 240},
			{544, 240},
		},
	},
	points = {
		{480, 32},
		{544, 32},
		{640, 32},
		{672, 32},
		{672, 288},
		{640, 288},
		{512, 288},
		{480, 288},
		{480, 128},
		{480, 64},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 72,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 8,
	light = 0.55,
	points = {
		{544, 176},
		{608, 176},
		{608, 240},
		{544, 240},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 40,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 24,
	points = {
		{512, 288},
		{640, 288},
		{640, 304},
		{640, 336},
		{640, 352},
		{512, 352},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 30,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 24,
	points = {
		{640, 304},
		{672, 304},
		{672, 336},
		{640, 336},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 72,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 40,
	points = {
		{544, 0},
		{640, 0},
		{640, 32},
		{544, 32},
	},
	wallTex = "rbxassetid://92767799073559",
})

local compiled = B:Compile({
	emitters = {
		{
			intensity = 0.9,
			radius = 6,
			x = 120,
			y = 64,
		},
		{
			intensity = 0.9,
			radius = 6,
			x = 576,
			y = 48,
		},
	},
	exits = {
		{
			spawnX = 760,
			spawnY = 160,
			targetMap = "SectorStep",
			x = 34,
			y = 96,
		},
	},
	objects = {
		{
			type = "test_object",
			x = 176,
			y = 144,
		},
		{
			type = "test_object",
			x = 520,
			y = 64,
		},
		{
			type = "test_object",
			x = 576,
			y = 208,
		},
	},
	spawnAngle = 0,
	-- Was (96, 96) until 2026-08-08. The hall's pillar was re-authored into a
	-- C-shape spanning (96,80)-(192,208), which swallowed that point: it
	-- resolved to NO sector, so entering this map (including via SectorStep's
	-- east exit) dropped the player into the void, ungrounded. Moved to the
	-- nearest open hall floor west of the pillar. Geometry is untouched.
	spawnX = 88,
	spawnY = 96,
})
compiled._document = B  -- the live SectorDocument, for the in-game level editor
return compiled