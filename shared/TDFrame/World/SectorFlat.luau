-- SectorFlat: Room01 rebuilt as a sector map — the REGRESSION BASELINE for the
-- sector engine. One flat sector (floorZ 0, ceilZ 16 = the tile renderer's implied
-- one-tile-tall walls) whose outline and pillar holes reproduce Room01's walkable
-- region exactly, so phase-2 renderer output and performance can be A/B'd against
-- the tile engine on identical geometry. Keep in sync with Room01's isObstacle().
--
-- Coordinate mapping from Room01's 1-based inclusive tile ranges (16 px tiles):
-- tiles c0..c1 x r0..r1 -> px rect ((c0-1)*16, (r0-1)*16) to (c1*16, r1*16).
-- The border wall ring occupies the outermost tile row/col, so the floor outline
-- is (16, 16)-(1904, 528).
local SectorDocument = require(script.Parent.Parent.Core.SectorDocument)

local B = SectorDocument.new("SectorFlat")
B:SetMusic("music_theme_a")
B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 24,
	floorTex = "rbxassetid://120460518749172",
	floorZ = 0,
	holes = {
		{
			{384, 80},
			{432, 80},
			{432, 160},
			{384, 160},
		},
		{
			{384, 384},
			{432, 384},
			{432, 464},
			{384, 464},
		},
		{
			{624, 208},
			{736, 208},
			{736, 240},
			{624, 240},
		},
		{
			{832, 208},
			{896, 208},
			{896, 240},
			{832, 240},
		},
		{
			{1024, 144},
			{1072, 144},
			{1072, 240},
			{1024, 240},
		},
		{
			{1024, 304},
			{1072, 304},
			{1072, 400},
			{1024, 400},
		},
		{
			{1392, 64},
			{1408, 64},
			{1408, 288},
			{1392, 288},
		},
		{
			{1392, 320},
			{1408, 320},
			{1408, 480},
			{1392, 480},
		},
		{
			{1584, 112},
			{1632, 112},
			{1632, 192},
			{1584, 192},
		},
		{
			{1584, 352},
			{1632, 352},
			{1632, 432},
			{1584, 432},
		},
		{
			{1248, 272},
			{1200, 272},
			{1168, 304},
			{1168, 352},
			{1200, 384},
			{1248, 384},
			{1280, 352},
			{1280, 304},
		},
	},
	points = {
		{16, 16},
		{1904, 16},
		{1904, 528},
		{16, 528},
	},
	wallTex = "rbxassetid://92767799073559",
})

B:Sector({
	ceilTex = "rbxassetid://92767799073559",
	ceilZ = 40,
	floorTex = "rbxassetid://120460518749172",
	floorZ = -12,
	points = {
		{1248, 272},
		{1200, 272},
		{1168, 304},
		{1168, 352},
		{1200, 384},
		{1248, 384},
		{1280, 352},
		{1280, 304},
	},
	wallTex = "rbxassetid://92767799073559",
})

local compiled = B:Compile({
	emitters = {
		{
			intensity = 1,
			radius = 6,
			x = 1226.5115496241665,
			y = 332.6249852642313,
		},
	},
	exits = {
		{
			spawnX = 64,
			spawnY = 160,
			targetMap = "SectorStep",
			x = 1900,
			y = 272,
		},
	},
	interactables = {
		{
			dialogue = {"The old Room01, for those who know :)", "Please speed I need this"},
			x = 480,
			y = 24,
		},
	},
	spawnAngle = 0,
	spawnX = 480,
	spawnY = 272,
}) 

compiled._document = B
return compiled