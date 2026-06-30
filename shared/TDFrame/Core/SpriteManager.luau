-- SpriteManager: owns all active sprite instances for the current room.
-- Tracks world position, animation timer, current frame, and current direction
-- for each sprite instance. Renderers query GetSpriteStates() each frame to
-- get current visual data without any animation logic of their own.
--
-- Sprite instances come from roomData.objects:
--   { type = "barrel", x = 480, y = 272 }
--   { type = "npc_guard", x = 320, y = 144, dialogue = {...} }
--
-- Direction is resolved from the angle between player and sprite:
--   1-dir  → always "none" (single asset used)
--   4-dir  → "north" / "south" / "east" / "west"
--   8-dir  → adds "northeast" / "northwest" / "southeast" / "southwest"

local SpriteManager = {}
SpriteManager.__index = SpriteManager

-- Direction name lookup for 4-directional sprites.
-- Angle from sprite to player in radians → direction the sprite faces toward player.
local DIR4 = {
	{ min = -math.pi/4,    max = math.pi/4,    dir = "east"  },
	{ min = math.pi/4,     max = 3*math.pi/4,  dir = "south" },
	{ min = -3*math.pi/4,  max = -math.pi/4,   dir = "north" },
	-- south and north cover angles; west covers remainder
}

-- Direction name lookup for 8-directional sprites.
local DIR8 = {
	{ min = -math.pi/8,    max = math.pi/8,    dir = "east"      },
	{ min = math.pi/8,     max = 3*math.pi/8,  dir = "southeast" },
	{ min = 3*math.pi/8,   max = 5*math.pi/8,  dir = "south"     },
	{ min = 5*math.pi/8,   max = 7*math.pi/8,  dir = "southwest" },
	{ min = -3*math.pi/8,  max = -math.pi/8,   dir = "northeast" },
	{ min = -5*math.pi/8,  max = -3*math.pi/8, dir = "north"     },
	{ min = -7*math.pi/8,  max = -5*math.pi/8, dir = "northwest" },
	-- west covers remainder
}

local function resolveDirection(spriteDef, dx, dy)
	-- If no directions table, sprite is non-directional.
	if not spriteDef.directions then return "none" end

	-- Count directions to determine resolution mode.
	local dirCount = 0
	for _ in pairs(spriteDef.directions) do dirCount += 1 end

	if dirCount <= 1 then return "none" end

	-- Angle from sprite toward player (dx, dy = player - sprite).
	local angle = math.atan2(dy, dx)

	local lookup = if dirCount >= 8 then DIR8 else DIR4
	for _, entry in ipairs(lookup) do
		if angle >= entry.min and angle < entry.max then
			return entry.dir
		end
	end
	return "west"  -- remainder direction
end

local function getCurrentAsset(spriteDef, direction, frameIndex)
	-- Sprite sheet: return Vector2 offset for ImageRectOffset.
	if spriteDef.sheet then
		if spriteDef.directions then
			local dirFrames = spriteDef.directions[direction]
			if dirFrames and #dirFrames > 0 then
				return { kind = "sheet", sheet = spriteDef.sheet,
				         frameSize = spriteDef.frameSize,
				         offset = dirFrames[frameIndex] or dirFrames[1] }
			end
		end
		return { kind = "sheet", sheet = spriteDef.sheet,
		         frameSize = spriteDef.frameSize,
		         offset = Vector2.new(0, 0) }
	end

	-- Directional sprite.
	if spriteDef.directions then
		local dirData = spriteDef.directions[direction] or
		                spriteDef.directions["south"] or
		                next(spriteDef.directions)
		if type(dirData) == "table" then
			-- Animated directional: array of asset IDs.
			return { kind = "asset", asset = dirData[frameIndex] or dirData[1] }
		else
			-- Static directional: single asset ID.
			return { kind = "asset", asset = dirData }
		end
	end

	-- Animated non-directional.
	if spriteDef.frames then
		return { kind = "asset", asset = spriteDef.frames[frameIndex] or spriteDef.frames[1] }
	end

	-- Single static asset.
	return { kind = "asset", asset = spriteDef.asset or "" }
end

function SpriteManager.new(sprites)
	local self = setmetatable({}, SpriteManager)
	self._sprites   = sprites   -- Sprites config table
	self._instances = {}        -- active sprite instances for current room
	return self
end

-- Load sprite instances from roomData.objects.
-- Clears any existing instances from the previous room.
function SpriteManager:LoadRoom(roomData)
	self._instances = {}
	if not roomData.objects then return end

	for i, obj in ipairs(roomData.objects) do
		local spriteDef = self._sprites[obj.type]
		if not spriteDef then
			warn("SpriteManager: unknown sprite type:", obj.type)
			continue
		end

		-- Count frames for animation.
		local frameCount = 1
		if spriteDef.frames then
			frameCount = #spriteDef.frames
		elseif spriteDef.directions then
			-- Use first direction's frame count.
			local first = next(spriteDef.directions)
			if first and type(spriteDef.directions[first]) == "table" then
				frameCount = #spriteDef.directions[first]
			end
		end

		self._instances[i] = {
			id           = i,
			type         = obj.type,
			x            = obj.x,
			y            = obj.y,
			-- Per-room override wins; otherwise fall back to the sprite definition.
			-- nil for both fields when neither level supplies a value.
			dialogue     = obj.dialogue   or spriteDef.dialogue,
			onInteract   = obj.onInteract or spriteDef.onInteract,
			spriteDef    = spriteDef,
			animTimer    = 0,
			frameIndex   = 1,
			frameCount   = frameCount,
			direction    = "south",          -- default; updated each frame
			-- Optional fixed world orientation ("north"/"south"/"east"/"west") for
			-- Doom-style FP rotation. nil when the room object omits `facing` — most
			-- sprites keep viewer-tracking. Stored as-is; SpriteManager never uses it.
			worldFacing  = obj.facing or nil,
		}
	end
end

-- Update animation timers and resolve directions from player position.
-- Call every Heartbeat from GameManager.
function SpriteManager:Update(dt, playerX, playerY)
	for _, inst in ipairs(self._instances) do
		local def = inst.spriteDef

		-- Resolve direction from player position.
		local dx = playerX - inst.x
		local dy = playerY - inst.y
		inst.direction = resolveDirection(def, dx, dy)

		-- Advance animation timer.
		if def.animated and def.fps and def.fps > 0 and inst.frameCount > 1 then
			inst.animTimer += dt
			if inst.animTimer >= 1 / def.fps then
				inst.animTimer -= 1 / def.fps
				inst.frameIndex = (inst.frameIndex % inst.frameCount) + 1
			end
		end
	end
end

-- Returns a snapshot of all sprite visual states for this frame.
-- Renderers call this once per frame — never touch instance data directly.
-- Returns array of state tables:
-- {
--   id, type, x, y, dialogue, spriteDef,
--   asset    (table): { kind="asset"|"sheet", asset?, sheet?, frameSize?, offset? }
--   direction, frameIndex
-- }
function SpriteManager:GetSpriteStates()
	local states = table.create(#self._instances)
	for i, inst in ipairs(self._instances) do
		states[i] = {
			id         = inst.id,
			type       = inst.type,
			x          = inst.x,
			y          = inst.y,
			dialogue   = inst.dialogue,
			spriteDef  = inst.spriteDef,
			asset      = getCurrentAsset(inst.spriteDef, inst.direction, inst.frameIndex),
			direction  = inst.direction,
			frameIndex = inst.frameIndex,
			-- Fixed world orientation for FP view-angle resolution; nil for
			-- viewer-tracking sprites. resolveViewAngles reads this; renderers ignore it.
			worldFacing = inst.worldFacing,
		}
	end
	return states
end

-- Returns all interactable sprite instances within range of a world position.
-- Used by InteractionHandler to find nearby sprites. Each returned entry exposes
-- both `dialogue` and `onInteract` (resolved in LoadRoom against per-room overrides
-- and the sprite definition); either or both may be nil.
function SpriteManager:GetNearbyInteractables(x, y, range)
	local results = {}
	for _, inst in ipairs(self._instances) do
		if inst.spriteDef.interactable then
			local dx = inst.x - x
			local dy = inst.y - y
			if math.sqrt(dx*dx + dy*dy) <= range then
				table.insert(results, inst)
			end
		end
	end
	return results
end

-- Returns all sprite collider boxes for the current room.
-- Each entry resolves the optional spriteDef.collider table to a concrete AABB:
--   hw, hh — collider half-extents (default 8, from width/height 16)
--   ox, oy — center offset relative to inst.x/inst.y (default 0)
-- Used by PlayerController and FPController for collision detection.
function SpriteManager:GetColliders()
	local results = {}
	for _, inst in ipairs(self._instances) do
		if inst.spriteDef.collision then
			local collider = inst.spriteDef.collider
			local hw = ((collider and collider.width)  or 16) / 2
			local hh = ((collider and collider.height) or 16) / 2
			local ox = (collider and collider.offsetX) or 0
			local oy = (collider and collider.offsetY) or 0
			table.insert(results, { x = inst.x, y = inst.y, hw = hw, hh = hh, ox = ox, oy = oy })
		end
	end
	return results
end

return SpriteManager
