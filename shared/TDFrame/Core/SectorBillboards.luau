-- SectorBillboards: billboard sprites over the native-3D sector world — the
-- SpriteManager-facing renderer for the EditableMesh path, mirroring
-- ObjectRenderer's contract (consume GetSpriteStates each frame, pool by id,
-- cull departed ids) so sprite content needs no changes to render here.
--
-- Each sprite = an invisible anchored Part carrying a BillboardGui + ImageLabel:
-- native camera-facing behavior, occluded by world geometry (no AlwaysOnTop),
-- lit by world lighting via LightInfluence, Pixelated resampling for the retro
-- read. Sprite z is implicit, same rule as the software sector renderer: feet
-- on the containing sector's floor.
--
-- Sizing: sprite defs give width/height in TILE units; one tile = 16 px *
-- SectorWorldBuilder.SCALE studs, and BillboardGui.Size scale components are
-- studs, so defs translate directly.
local SectorWorldBuilder = require(script.Parent.SectorWorldBuilder)

local SectorBillboards = {}
SectorBillboards.__index = SectorBillboards

local STUDS_PER_TILE = 16 * SectorWorldBuilder.SCALE

function SectorBillboards.new(map)
	local folder = Instance.new("Folder")
	folder.Name = "SectorBillboards_" .. map.name
	folder.Parent = workspace
	return setmetatable({
		_map    = map,
		_folder = folder,
		_slots  = {},  -- state.id -> { part, gui, image, heightTiles }
	}, SectorBillboards)
end

local function makeSlot(self, state)
	local def = state.spriteDef
	-- billboardWidth/Height override the 2-D display size for the 3-D world
	-- (2-D sprites are drawn readability-oversized; 3-D wants physical scale).
	local defW = def.billboardWidth or def.width
	local defH = def.billboardHeight or def.height
	local part = Instance.new("Part")
	part.Name         = "Sprite_" .. tostring(state.id)
	part.Size         = Vector3.new(0.1, 0.1, 0.1)
	part.Transparency = 1
	part.Anchored     = true
	part.CanCollide   = false  -- SectorMover owns collision (SetColliders)
	part.CanQuery     = false
	part.CanTouch     = false
	part.CastShadow   = false

	local gui = Instance.new("BillboardGui")
	gui.Size = UDim2.fromScale(defW * STUDS_PER_TILE, defH * STUDS_PER_TILE)
	gui.LightInfluence = 1  -- shaded by world lighting like the geometry around it
	gui.ResetOnSpawn = false
	gui.Parent = part

	local image = Instance.new("ImageLabel")
	image.Size                   = UDim2.fromScale(1, 1)
	image.BackgroundTransparency = 1
	image.ResampleMode           = Enum.ResamplerMode.Pixelated
	image.Parent                 = gui

	part.Parent = self._folder
	return { part = part, gui = gui, image = image, heightTiles = defH }
end

-- Mirrors ObjectRenderer:_applyAsset for both single assets and sheet frames.
local function applyAsset(image, assetData)
	if not assetData then
		image.Image = ""
		return
	end
	if assetData.kind == "sheet" then
		image.Image           = assetData.sheet or ""
		image.ImageRectSize   = assetData.frameSize or Vector2.new(0, 0)
		image.ImageRectOffset = assetData.offset or Vector2.new(0, 0)
	else
		image.Image           = assetData.asset or ""
		image.ImageRectSize   = Vector2.new(0, 0)
		image.ImageRectOffset = Vector2.new(0, 0)
	end
end

-- Called each native-view frame with fresh (view-angle-resolved) sprite states.
function SectorBillboards:Update(spriteStates)
	local present = {}
	for _, state in ipairs(spriteStates) do
		if not state.spriteDef then continue end
		local slot = self._slots[state.id]
		if not slot then
			slot = makeSlot(self, state)
			self._slots[state.id] = slot
		end
		present[state.id] = true

		-- Feet on the containing sector's floor; billboard centers on its part.
		local floorZ = self._map:GetHeightsAt(state.x, state.y) or 0
		slot.part.Position = SectorWorldBuilder.ToWorld(
			state.x, state.y, floorZ + slot.heightTiles * 16 * 0.5)
		applyAsset(slot.image, state.asset)
	end
	for id, slot in pairs(self._slots) do
		if not present[id] then
			slot.part:Destroy()
			self._slots[id] = nil
		end
	end
end

function SectorBillboards:Destroy()
	self._folder:Destroy()
	self._slots = {}
end

return SectorBillboards
