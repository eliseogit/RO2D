-- GameManager: master orchestrator.
-- Constructs every system in dependency order, wires them together, registers all
-- FSM states, and drives the single Heartbeat game loop. Nothing else should own
-- the game loop or create top-level instances — all of that lives here.
local RunService       = game:GetService("RunService")
local TweenService     = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local RS               = game:GetService("ReplicatedStorage")

local TDFrame = RS:WaitForChild("Shared"):WaitForChild("TDFrame")

local Renderer           = require(TDFrame.Core.Renderer)
local RoomManager        = require(TDFrame.Core.RoomManager)
local TilemapRenderer    = require(TDFrame.Core.TilemapRenderer)
local DialogueBox        = require(TDFrame.Core.DialogueBox)
local InteractionHandler = require(TDFrame.Core.InteractionHandler)
local InputHandler       = require(TDFrame.Core.InputHandler)
local PlayerEntity       = require(TDFrame.Player.PlayerEntity)
local PlayerController   = require(TDFrame.Player.PlayerController)
local CameraController   = require(TDFrame.Core.CameraController)
local GameStateMachine   = require(TDFrame.Core.GameStateMachine)
local Room01             = require(TDFrame.World.Room01)
local RaycastEngine      = require(TDFrame.Core.RaycastEngine)
local FPRenderer         = require(TDFrame.Core.FPRenderer)
local FPController       = require(TDFrame.Core.FPController)
local TileTypes          = require(TDFrame.Config.TileTypes)
local LightingConfig     = require(TDFrame.Config.LightingConfig)
local Performance        = require(TDFrame.Config.Performance)
local ParallelSurfaces   = require(TDFrame.Core.ParallelSurfaces)
local ParallelWalls      = require(TDFrame.Core.ParallelWalls)
local ParallelOverlay    = require(TDFrame.Core.ParallelOverlay)
local Lighting           = require(TDFrame.Core.Lighting)
local Sprites            = require(TDFrame.Config.Sprites)
local Profiler           = require(TDFrame.Core.Profiler)
local SpriteManager      = require(TDFrame.Core.SpriteManager)
local ObjectRenderer     = require(TDFrame.Core.ObjectRenderer)
-- Client-only module, lives in StarterPlayerScripts.Client.TDFrame (replicated to
-- the player as PlayerScripts.Client.TDFrame). GameManager is a client module
-- (required from init.client.luau), so LocalPlayer is valid here.
local ClientTD           = game:GetService("Players").LocalPlayer
	:WaitForChild("PlayerScripts"):WaitForChild("Client"):WaitForChild("TDFrame")
local PrivateState       = require(ClientTD.PrivateState)
local DebugMinimap       = require(TDFrame.Core.DebugMinimap)
-- Sector engine (phase 1): compiled test maps + the debug viewer that renders
-- them. Compiling at boot makes SectorMap's validation errors loud on startup
-- while the maps are still hand-authored against a renderer that can't show them.
local SectorMap          = require(TDFrame.Core.SectorMap)
local SectorMapViewer    = require(TDFrame.Core.SectorMapViewer)
local SectorRaycaster    = require(TDFrame.Core.SectorRaycaster)
local SectorFlat         = require(TDFrame.World.SectorFlat)
local SectorStep         = require(TDFrame.World.SectorStep)
local SectorGauntlet     = require(TDFrame.World.SectorGauntlet)
local MobileControls     = require(TDFrame.Core.MobileControls)
local Multiplayer        = require(TDFrame.Config.Multiplayer)
local PlayerAnimations   = require(TDFrame.Player.PlayerAnimations)
-- MultiplayerRemotes / RemoteEntityManager are required lazily inside Init() only
-- when the flag is on — requiring MultiplayerRemotes on the client WaitForChilds the
-- replicated remotes, so it must not run in a single-player (flag-off) build.

-- Cardinal facing → radian angle, matching FPController FACING_ANGLES.
-- Used by the playing onUpdate to feed the minimap a uniform angle representation.
local FACING_RAD = {
	right = 0,
	down  = math.pi / 2,
	left  = math.pi,
	up    = 3 * math.pi / 2,
}

-- ============================================================
-- View-relative (Doom-style) FP sprite facing.
-- ============================================================
-- Cardinal facing string → angle in radians. Standard math convention (+X = 0,
-- CCW positive), but Roblox's +Y points DOWN, so "down"/"south" map to +π/2.
-- Two separate tables: room sprites use Sprites.luau keys (north/south/east/west),
-- remote players use PlayerController keys (up/down/left/right).
local SPRITE_FACING_TO_ANGLE = { east = 0, south = math.pi / 2, west = math.pi, north = -math.pi / 2 }
local PLAYER_FACING_TO_ANGLE = { right = 0, down  = math.pi / 2, left = math.pi, up    = -math.pi / 2 }

-- Snap an angle (radians) to the nearest cardinal direction key, in whichever
-- convention the sprite uses. 0°=east/right, 90°=south/down, 180°=west/left,
-- 270°=north/up — matching FACING_TO_ANGLE with +Y pointing down.
local SPRITE_DIRS = { "east", "south", "west", "north" }
local PLAYER_DIRS = { "right", "down", "left", "up" }
local function angleToDir(angle, isRemote)
	local a = angle % (2 * math.pi)
	if a < 0 then a = a + 2 * math.pi end
	local idx = math.floor(a / (math.pi / 2) + 0.5) % 4
	return (if isRemote then PLAYER_DIRS else SPRITE_DIRS)[idx + 1]
end

-- Pre-pass for the FP render only: returns a NEW array where opted-in sprites have
-- their `asset` replaced by the frame matching the viewer's angle relative to the
-- sprite's front. The input `states` array is never mutated (2D reuses it as-is).
-- vx/vy is the viewer's current world position.
local function resolveViewAngles(states, vx, vy)
	local out = table.create(#states)
	for i, state in ipairs(states) do
		local def        = state.spriteDef
		local isRemote   = state.viewAngles ~= nil           -- remote players: top-level flag
		local isRoomView = def ~= nil and def.viewAngles ~= nil  -- room sprites: flag on spriteDef

		-- Not opted in → pass through unchanged.
		if not isRemote and not isRoomView then
			out[i] = state
			continue
		end

		-- The reference facing. Remotes always use state.direction (their authoritative
		-- world-facing from PlayerController). Room sprites prefer a declared fixed
		-- world orientation (state.worldFacing) so the view-angle math is meaningful,
		-- falling back to the viewer-tracked state.direction when none is authored.
		-- A nil/non-directional ("none") facing, or a key absent from the convention
		-- table, passes through unchanged.
		local facingKey
		if isRemote then
			facingKey = state.direction
		else
			facingKey = state.worldFacing or state.direction
		end
		local facingAngle = facingKey and (if isRemote then PLAYER_FACING_TO_ANGLE[facingKey] else SPRITE_FACING_TO_ANGLE[facingKey])
		if not facingAngle then
			out[i] = state
			continue
		end

		-- Angle from sprite to viewer, then the viewer-relative angle in [-π, π]:
		-- rel is the sprite's facing measured against the line of sight.
		--   rel = 0  → viewer is in the direction the sprite faces → show FRONT view
		--   rel = ±π → viewer is behind the sprite → BACK view
		--   rel = ±π/2 → viewer is to a side → side view
		local dx            = vx - state.x
		local dy            = vy - state.y
		local angleToViewer = math.atan2(dy, dx)
		local rel           = (angleToViewer - facingAngle + 3 * math.pi) % (2 * math.pi) - math.pi

		-- Map the RELATIVE angle to a sprite key. The front/camera-facing frame is the
		-- +π/2 key in both conventions ("down" for players, "south" for room sprites).
		-- rel is negated so the viewer's left/right match the sprite's drawn sides
		-- (the sheet's side views are mirror images relative to the line of sight);
		-- front (rel=0) and back (rel=±π) are unaffected by the sign flip. This depends
		-- on the sprite's facing relative to the viewer, so a spinning sprite cycles
		-- front/side/back/side.
		local resolvedAngle = math.pi / 2 - rel
		local resolvedDir   = angleToDir(resolvedAngle, isRemote)
		if not resolvedDir then
			out[i] = state
			continue
		end

		-- Build the resolved asset from the resolved direction.
		local resolvedAsset
		if isRemote then
			-- Remote players draw from the shared player sheet; PlayerAnimations is
			-- their effective directions table. Pick walk vs idle the same way
			-- RemoteEntityManager:GetStates does, but for the rotated direction.
			local frames = if state.isMoving
				then (PlayerAnimations.ANIMATIONS[resolvedDir] or PlayerAnimations.ANIMATIONS.down)
				else (PlayerAnimations.ANIMATIONS["idle_" .. resolvedDir] or PlayerAnimations.ANIMATIONS.idle_down)
			resolvedAsset = {
				kind      = "sheet",
				sheet     = state.asset.sheet,
				frameSize = state.asset.frameSize,
				offset    = frames[state.frameIndex] or frames[1],
			}
		else
			local dirData = def.directions and def.directions[resolvedDir]
			if not dirData then
				-- Resolved key missing (e.g. a diagonal absent on a 4-dir sprite).
				out[i] = state
				continue
			end
			if def.sheet then
				-- Sheet sprite: dirData is an array of Vector2 offsets, indexed by frame.
				resolvedAsset = {
					kind      = "sheet",
					sheet     = (state.asset and state.asset.sheet) or def.sheet,
					frameSize = (state.asset and state.asset.frameSize) or def.frameSize,
					offset    = dirData[state.frameIndex] or dirData[1],
				}
			elseif type(dirData) == "table" then
				-- Animated directional: array of asset IDs.
				resolvedAsset = { kind = "asset", asset = dirData[state.frameIndex] or dirData[1] }
			else
				-- Static directional: single asset ID.
				resolvedAsset = { kind = "asset", asset = dirData }
			end
		end

		-- Shallow copy with only `asset` replaced; every other field is preserved.
		local copy = {}
		for k, v in pairs(state) do
			copy[k] = v
		end
		copy.asset = resolvedAsset
		out[i] = copy
	end
	return out
end

local GameManager = {}

function GameManager.Init()
	-- Build tag: bump when changing render-path code so published-place profiler runs are
	-- attributable to a specific build (a stale publish is indistinguishable from a no-op
	-- optimization otherwise).
	print("[TDFrame] render build 2026-07-14d")

	-- 1. Canvas
	local renderer = Renderer.new()
	local canvas   = renderer:GetCanvas()

	-- 2. WorldContainer: a Frame that holds the tilemap and player sprite.
	-- Kept separate from canvas so it can be hidden wholesale (worldContainer.Visible=false)
	-- when entering FP mode, without affecting dialogue, pause, or fade overlays.
	local worldContainer = Instance.new("Frame")
	worldContainer.Name                   = "WorldContainer"
	worldContainer.BackgroundTransparency = 1
	worldContainer.BorderSizePixel        = 0
	worldContainer.Parent                 = canvas

	-- 2b. Multiplayer plumbing (opt-in). Everything multiplayer-related is gated on
	-- MP_ENABLED so the single-player path is byte-for-byte unchanged when the flag
	-- is off — no remotes required, no remote entities, no extra renderer work.
	local MP_ENABLED          = Multiplayer.Enabled
	local remotes             -- MultiplayerRemotes module (server-created RemoteEvents)
	local remoteEntityManager -- tracks/renders other players in our room
	local currentRoomName     = Room01.name  -- room the local player currently occupies

	-- Builds the array fed to renderers: room sprites plus, when multiplayer is on,
	-- remote-player states. Returns roomStates untouched when there are none, so the
	-- single-player path allocates nothing extra.
	local function combineStates(roomStates, remoteStates)
		if not remoteStates or #remoteStates == 0 then return roomStates end
		local out = table.create(#roomStates + #remoteStates)
		table.move(roomStates, 1, #roomStates, 1, out)
		table.move(remoteStates, 1, #remoteStates, #roomStates + 1, out)
		return out
	end

	-- FPRenderer caches sprite textures per room from the states handed to
	-- InitSpriteTextures. Remote players use the shared player sheet, which is not a
	-- room object, so append a sheet-only state to seed it into the FP texture cache.
	local function spriteTexInitStates(roomStates)
		if not MP_ENABLED then return roomStates end
		local out = table.create(#roomStates + 1)
		table.move(roomStates, 1, #roomStates, 1, out)
		out[#out + 1] = { asset = { kind = "sheet", sheet = PlayerAnimations.SHEET } }
		return out
	end

	if MP_ENABLED then
		remotes = require(TDFrame.Shared.MultiplayerRemotes)
		local RemoteEntityManager = require(TDFrame.Core.RemoteEntityManager)
		remoteEntityManager = RemoteEntityManager.new(worldContainer)

		-- Room join/leave snapshots: add, refresh, or remove a remote player.
		remotes.PlayerRoomChange.OnClientEvent:Connect(function(payload)
			remoteEntityManager:HandleRoomChange(payload)
		end)
		-- High-frequency position relay for players sharing our room.
		remotes.PlayerPositionUpdate.OnClientEvent:Connect(function(player, x, y, direction, isMoving)
			remoteEntityManager:HandlePositionUpdate(player, x, y, direction, isMoving)
		end)
	end

	-- Throttled position broadcast shared by the 2D and FP states. Sends at up to
	-- 10Hz while the position/facing is changing, and drops to a 1Hz heartbeat when
	-- nothing has changed (keeps the server's last-known value fresh without spam).
	local POS_SEND_FAST = 0.1   -- min interval between sends when x/y/direction changed
	local POS_SEND_SLOW = 1.0   -- heartbeat interval when unchanged
	local sentX, sentY, sentDir  -- last-sent values (nil until first send)
	local sendAccum = 0          -- time since last send
	local function maybeSendPosition(dt, x, y, direction, isMoving)
		sendAccum += dt
		local changed  = x ~= sentX or y ~= sentY or direction ~= sentDir
		local interval = if changed then POS_SEND_FAST else POS_SEND_SLOW
		if sendAccum >= interval then
			remotes.PlayerPositionUpdate:FireServer(x, y, direction, isMoving)
			sentX, sentY, sentDir = x, y, direction
			sendAccum = 0
		end
	end

	-- 3. Room + tilemap
	local roomManager     = RoomManager.new()
	roomManager:SetTileTypes(TileTypes)  -- enables walkable lookup via TileTypes flag
	roomManager:LoadRoom(Room01)
	local tilemapRenderer = TilemapRenderer.new(worldContainer, Room01, TileTypes, Room01.defaultZoom or 1)

	-- 3b. Sprites: SpriteManager owns instance state; ObjectRenderer draws them in 2D topdown.
	local spriteManager  = SpriteManager.new(Sprites)
	spriteManager:LoadRoom(Room01)
	local spriteStates   = spriteManager:GetSpriteStates()
	local objectRenderer = ObjectRenderer.new(worldContainer, Room01, spriteStates)
	local debugMinimap   = DebugMinimap.new(canvas, Room01, TileTypes)

	-- 3c. Sector test maps (phase 1). Each compiles through SectorMap.new, whose
	-- validator errors on malformed geometry — pcall'd so a broken test map warns
	-- loudly at boot instead of killing the client; it's simply skipped in the
	-- viewer cycle until fixed.
	local sectorViewer   = SectorMapViewer.new(canvas)
	local sectorTestMaps = {}
	for _, mapData in ipairs({ SectorFlat, SectorStep, SectorGauntlet }) do
		local ok, result = pcall(SectorMap.new, mapData)
		if ok then
			sectorTestMaps[#sectorTestMaps + 1] = result
			print(string.format(
				"[TDFrame] sector map %s: %d sectors, %d linedefs, %d vertices",
				result.name, #result.sectors, #result.lines, #result.vertices))
		else
			warn(string.format("[TDFrame] sector map %s failed validation: %s",
				tostring(mapData.name), tostring(result)))
		end
	end
	local sectorViewIndex = 0  -- 0 = viewer hidden; 1..#sectorTestMaps = shown map

	-- 4. Player
	local entity = PlayerEntity.new(worldContainer, Room01.spawnX, Room01.spawnY, Room01)

	-- 5. Controllers
	local inputHandler     = InputHandler.new()
	local mobileControls   = MobileControls.new(canvas)
	inputHandler:SetMobileControls(mobileControls)
	local playerController = PlayerController.new(entity, roomManager, spriteManager)
	local dialogueBox      = DialogueBox.new(canvas)
	local camera           = CameraController.new(worldContainer, Room01)
	camera:Follow(entity)

	-- 6. Indicator (HUD)
	local indicator = Instance.new("TextLabel")
	indicator.Size                   = UDim2.fromScale(32/960, 14/540)
	indicator.BackgroundTransparency = 1
	indicator.TextColor3             = Color3.fromRGB(255, 255, 255)
	indicator.Font                   = Enum.Font.Code
	indicator.TextSize               = 11
	indicator.Text                   = "[Z]"
	indicator.ZIndex                 = 20
	indicator.Visible                = false
	indicator.Parent                 = canvas

	-- 7. Fade overlay (ZIndex 100)
	local overlay = Instance.new("Frame")
	overlay.Size                   = UDim2.fromScale(1, 1)
	overlay.BackgroundColor3       = Color3.fromRGB(0, 0, 0)
	overlay.BackgroundTransparency = 1
	overlay.BorderSizePixel        = 0
	overlay.ZIndex                 = 100
	overlay.Parent                 = canvas

	-- 8. Title screen (ZIndex 90)
	local titleFrame = Instance.new("Frame")
	titleFrame.Size                   = UDim2.fromScale(1, 1)
	titleFrame.BackgroundColor3       = Color3.fromRGB(0, 0, 0)
	titleFrame.BackgroundTransparency = 0
	titleFrame.BorderSizePixel        = 0
	titleFrame.ZIndex                 = 90
	titleFrame.Visible                = false
	titleFrame.Parent                 = canvas

	local titleLabel = Instance.new("TextLabel")
	titleLabel.Size                   = UDim2.fromScale(0.6, 0.2)
	titleLabel.AnchorPoint            = Vector2.new(0.5, 0.5)
	titleLabel.Position               = UDim2.fromScale(0.5, 0.42)
	titleLabel.BackgroundTransparency = 1
	titleLabel.TextColor3             = Color3.fromRGB(255, 255, 255)
	titleLabel.Font                   = Enum.Font.Code
	titleLabel.TextSize               = 36
	titleLabel.Text                   = "2D Project"
	titleLabel.ZIndex                 = 91
	titleLabel.Parent                 = titleFrame

	local playButton = Instance.new("TextButton")
	playButton.Size                   = UDim2.fromScale(0.15, 0.08)
	playButton.AnchorPoint            = Vector2.new(0.5, 0.5)
	playButton.Position               = UDim2.fromScale(0.5, 0.62)
	playButton.BackgroundColor3       = Color3.fromRGB(30, 30, 30)
	playButton.BorderSizePixel        = 0
	playButton.TextColor3             = Color3.fromRGB(220, 220, 220)
	playButton.Font                   = Enum.Font.Code
	playButton.TextSize               = 14
	playButton.Text                   = "PLAY"
	playButton.ZIndex                 = 91
	playButton.Parent                 = titleFrame

	-- 9. Pause screen (ZIndex 85)
	local pauseFrame = Instance.new("Frame")
	pauseFrame.Size                   = UDim2.fromScale(1, 1)
	pauseFrame.BackgroundColor3       = Color3.fromRGB(0, 0, 0)
	pauseFrame.BackgroundTransparency = 0.55
	pauseFrame.BorderSizePixel        = 0
	pauseFrame.ZIndex                 = 85
	pauseFrame.Visible                = false
	pauseFrame.Parent                 = canvas

	local pauseLabel = Instance.new("TextLabel")
	pauseLabel.Size                   = UDim2.fromScale(0.3, 0.15)
	pauseLabel.AnchorPoint            = Vector2.new(0.5, 0.5)
	pauseLabel.Position               = UDim2.fromScale(0.5, 0.42)
	pauseLabel.BackgroundTransparency = 1
	pauseLabel.TextColor3             = Color3.fromRGB(255, 255, 255)
	pauseLabel.Font                   = Enum.Font.Code
	pauseLabel.TextSize               = 28
	pauseLabel.Text                   = "PAUSED"
	pauseLabel.ZIndex                 = 86
	pauseLabel.Parent                 = pauseFrame

	local resumeLabel = Instance.new("TextLabel")
	resumeLabel.Size                   = UDim2.fromScale(0.3, 0.08)
	resumeLabel.AnchorPoint            = Vector2.new(0.5, 0.5)
	resumeLabel.Position               = UDim2.fromScale(0.5, 0.58)
	resumeLabel.BackgroundTransparency = 1
	resumeLabel.TextColor3             = Color3.fromRGB(160, 160, 160)
	resumeLabel.Font                   = Enum.Font.Code
	resumeLabel.TextSize               = 12
	resumeLabel.Text                   = "Q to resume"
	resumeLabel.ZIndex                 = 86
	resumeLabel.Parent                 = pauseFrame

	-- 10. Room transitions
	local tweenInfo      = TweenInfo.new(0.4, Enum.EasingStyle.Linear)
	local transitioning  = false
	-- Forward-declared upvalues: swapRoom is defined next but references interactionHandler
	-- and stateMachine, which are assigned after swapRoom. Declaring them here as locals
	-- creates the upvalue slots so the closure captures them; assignments below fill those slots.
	local interactionHandler
	local stateMachine
	local fpRenderer
	local fpController
	local parallelSurfaces       -- forward-declared: swapRoom re-pushes the new room's static emitters
	local parallelOverlay        -- forward-declared: swapRoom re-attaches it to the rebuilt tilemap
	local currentLightingConfig  -- forward-declared so swapRoom can re-push it to the rebuilt tilemap
	local currentEmitterMap      -- forward-declared: baked static-emitter lightmap, re-baked per room
	local currentRoom            -- forward-declared: active room table (for tileSize/dims in dynamic emitters)
	local combinedMap            -- forward-declared: reused per-frame static+dynamic lightmap buffer
	local currentDynamicEmitters -- forward-declared: this frame's remote-player emitters (nil = none)
	local prevState = "playing"

	local function swapRoom(exit)
		-- If a room transition fires while in FP mode (e.g. walking into an exit),
		-- force back to "playing" first so the FP view and mouse lock are cleaned up.
		if stateMachine and stateMachine:GetCurrent() == "firstPerson" then
			stateMachine:Enter("playing")
		end
		if transitioning then return end
		transitioning = true
		-- Fade to black over 0.4s, swap room data mid-fade, then fade back in.
		TweenService:Create(overlay, tweenInfo, {BackgroundTransparency = 0}):Play()
		task.delay(0.4, function()
			local newRoom = require(exit.targetRoom)
			tilemapRenderer:Destroy()  -- remove old wall frames from the hierarchy
			roomManager:LoadRoom(newRoom)
			-- tilemapRenderer is an upvalue; reassigning it here replaces the old reference.
			tilemapRenderer = TilemapRenderer.new(worldContainer, newRoom, TileTypes, newRoom.defaultZoom or 1)
			tilemapRenderer:SetLightingConfig(currentLightingConfig)  -- rebuilt instance needs the config re-pushed
			-- Re-attach the overlay band workers: the old room container (and their strip
			-- labels with it) was just destroyed; Attach re-inits them under the new one.
			if parallelOverlay then
				tilemapRenderer:SetParallelOverlay(parallelOverlay)
			end
			fpRenderer:SetRoomData(newRoom)
			-- Re-bake static emitters for the new room and push to both views (rebuilt tilemap + fp).
			currentEmitterMap = Lighting.bakeEmitters(newRoom)
			fpRenderer:SetEmitters(currentEmitterMap)
			tilemapRenderer:SetEmitters(currentEmitterMap)
			objectRenderer:SetEmitters(currentEmitterMap)
			-- Band workers hold the STATIC map only (dynamics are sent per dispatch).
			if parallelSurfaces then
				parallelSurfaces:SetStaticEmitters(currentEmitterMap)
			end
			fpRenderer:SetSpriteEmitters(currentEmitterMap, nil)
			objectRenderer:SetSpriteEmitters(currentEmitterMap, nil)
			-- Reset the active room + resize the reused dynamic-emitter buffer for the new cell grid.
			currentRoom = newRoom
			combinedMap = Lighting.newLightmap(newRoom)
			spriteManager:LoadRoom(newRoom)
			interactionHandler:SetSpriteManager(spriteManager)
			playerController:SetSpriteManager(spriteManager)
			fpController:SetSpriteManager(spriteManager)
			local newSpriteStates = spriteManager:GetSpriteStates()
			objectRenderer:LoadRoom(newRoom, newSpriteStates)
			debugMinimap:LoadRoom(newRoom, TileTypes)
			local newCeilingData  = newRoom.ceiling
			local newCeilingTexId = newCeilingData and newCeilingData.textures and newCeilingData.textures.face
			task.spawn(function()
				fpRenderer:InitSurfaceTextures(newRoom, TileTypes, newCeilingTexId)
				fpRenderer:InitWallTextures(newRoom, TileTypes)
				fpRenderer:InitSpriteTextures(spriteTexInitStates(newSpriteStates))
			end)
			interactionHandler:SetRoom(newRoom)
			local newRoomW = newRoom.cols * newRoom.tileSize
			local newRoomH = newRoom.rows * newRoom.tileSize
			entity:SetRoomSize(newRoomW, newRoomH)
			camera:LoadRoom(newRoom, exit.spawnX, exit.spawnY)
			playerController:Teleport(exit.spawnX, exit.spawnY)
			-- Announce the new room so the server moves us, despawns our entity for
			-- the old room's occupants, and hands us the new room's current occupants.
			currentRoomName = newRoom.name
			if MP_ENABLED then
				-- Clear old-room remote players first so they don't render as frozen
				-- ghosts for the frame before the new room's snapshot arrives.
				remoteEntityManager:ClearAll()
				remotes.PlayerRoomChange:FireServer(currentRoomName)
			end
			TweenService:Create(overlay, tweenInfo, {BackgroundTransparency = 1}):Play()
			task.delay(0.4, function()
				transitioning = false
			end)
		end)
	end

	interactionHandler = InteractionHandler.new(entity, playerController, Room01, dialogueBox, swapRoom)
	interactionHandler:SetSpriteManager(spriteManager)

	-- 12. FP systems
	local FP_FOV   = math.rad(66) -- 66° field of view; approximates Wolfenstein and feels natural
	local FP_DIST  = 20           -- max ray distance in tile units

	fpRenderer         = FPRenderer.new(canvas, Room01)
	fpRenderer:SetTileTypes(TileTypes)

	-- Parallel surface rendering: actor band workers take over the FP floor/ceiling pass
	-- (production clients get no native codegen, so the single-threaded pass dominates the
	-- frame there — see Config/Performance). The template Actor lives in the client tree.
	if Performance.parallelSurfaces then
		local workerTemplate = ClientTD:WaitForChild("SurfaceWorkerTemplate")
		parallelSurfaces = ParallelSurfaces.new(
			fpRenderer:GetContainer(), workerTemplate, Performance.surfaceWorkers
		)
		fpRenderer:SetParallelSurfaces(parallelSurfaces)
	end

	-- Parallel wall+sprite rendering: vertical strip workers take over the FP wall/sprite
	-- pass (the close-up flashlight worst case is otherwise ~7-13ms of interpreted pixel
	-- work on the main thread). Shares the same template Actor; Role="walls" picks the module.
	if Performance.parallelWalls then
		local workerTemplate = ClientTD:WaitForChild("SurfaceWorkerTemplate")
		local parallelWalls = ParallelWalls.new(
			fpRenderer:GetContainer(), workerTemplate, Performance.wallWorkers
		)
		fpRenderer:SetParallelWalls(parallelWalls)
	end

	-- Parallel top-down light field: band workers render the darkness overlay at
	-- Performance.overlayResW/H (the single-thread pass is stuck at 240x135, whose stretched
	-- cells make the 2D flashlight pool blocky). Re-attached to each rebuilt tilemap on swaps.
	if Performance.parallelOverlay then
		local workerTemplate = ClientTD:WaitForChild("SurfaceWorkerTemplate")
		parallelOverlay = ParallelOverlay.new(
			workerTemplate, Performance.overlayWorkers,
			Performance.overlayResW, Performance.overlayResH
		)
		tilemapRenderer:SetParallelOverlay(parallelOverlay)
	end

	-- Live-editable copy of the global lighting defaults. The debug panel mutates this
	-- table in place and re-pushes it via SetLightingConfig; keeping it separate avoids
	-- mutating the shared LightingConfig module singleton.
	currentLightingConfig = {
		enabled      = LightingConfig.enabled,   -- master switch; false = full-bright (both views)
		ambientLight = LightingConfig.ambientLight,
		litPlayerSprite = LightingConfig.litPlayerSprite,  -- shade the local player sprite (top-down)
		playerLight  = {
			enabled   = LightingConfig.playerLight.enabled,
			mode      = LightingConfig.playerLight.mode,
			radius    = LightingConfig.playerLight.radius,
			intensity = LightingConfig.playerLight.intensity,
			coneAngle = LightingConfig.playerLight.coneAngle,
			coneEdge  = LightingConfig.playerLight.coneEdge,
			coneAspect = LightingConfig.playerLight.coneAspect,
			coneFollow = LightingConfig.playerLight.coneFollow,
			worldConeAngle = LightingConfig.playerLight.worldConeAngle,
			worldConeEdge  = LightingConfig.playerLight.worldConeEdge,
		},
	}
	fpRenderer:SetLightingConfig(currentLightingConfig)
	-- Same live config drives the top-down view so both views stay in brightness sync.
	tilemapRenderer:SetLightingConfig(currentLightingConfig)
	objectRenderer:SetLightingConfig(currentLightingConfig)

	-- Bake the room's static emitters into a lightmap once. It's both the SURFACE map baseline and the
	-- sprite lighting base (sprites are lit by static + OTHER players' beams, never their own).
	currentEmitterMap = Lighting.bakeEmitters(Room01)
	fpRenderer:SetEmitters(currentEmitterMap)
	tilemapRenderer:SetEmitters(currentEmitterMap)
	objectRenderer:SetEmitters(currentEmitterMap)
	-- Band workers hold the STATIC map only; dynamic beams are sent per dispatch instead.
	if parallelSurfaces then
		parallelSurfaces:SetStaticEmitters(currentEmitterMap)
	end
	-- Sprite lighting sources (static + dynamics). No dynamics at load / in single-player, so sprites
	-- start lit by static emitters only; the per-frame MP path below supplies live remote beams.
	fpRenderer:SetSpriteEmitters(currentEmitterMap, nil)
	objectRenderer:SetSpriteEmitters(currentEmitterMap, nil)

	-- Dynamic emitters (remote-player flashlights): a reused per-frame buffer holding the static map
	-- plus each remote player's moving light. currentRoom supplies tileSize/dims; both are re-set on
	-- swapRoom. Sized to the room's cell grid.
	currentRoom = Room01
	combinedMap = Lighting.newLightmap(Room01)

	-- Rebuilds the emitter light for this frame and pushes it: surfaces sample the combined static+dynamic
	-- map; sprites are lit by the static map + a live sum of OTHER players' beams (own id skipped), so no
	-- player self-glows. Called each frame in whichever loop is active; no remotes → static map only.
	local function applyDynamicEmitters(remoteStates)
		local pl = currentLightingConfig.playerLight
		local dynamic = nil
		if pl and pl.enabled and remoteStates and #remoteStates > 0 then
			local tileSize  = currentRoom.tileSize
			local mode      = if pl.mode == "radial" then "radial" else "cone"  -- flashlight → world cone
			-- Remote beams use the WORLD-cone angle/edge (wider/softer than the local screen pool).
			local coneAngle = pl.worldConeAngle or pl.coneAngle or 0
			local coneEdge  = pl.worldConeEdge or pl.coneEdge or 0
			dynamic = table.create(#remoteStates)
			for _, s in ipairs(remoteStates) do
				dynamic[#dynamic + 1] = {
					id        = s.id,   -- matches the remote's sprite state.id, for exclude-self
					ex        = s.x / tileSize,
					ey        = s.y / tileSize,
					radius    = pl.radius,
					intensity = pl.intensity,
					mode      = mode,
					facing    = PLAYER_FACING_TO_ANGLE[s.direction] or 0,
					coneAngle = coneAngle,
					coneEdge  = coneEdge,
				}
			end
		end

		-- Surfaces: combined static+dynamic map (or the static map when there are no dynamics).
		local surfaceMap = currentEmitterMap
		if dynamic then
			surfaceMap = Lighting.accumulateEmitters(dynamic, currentEmitterMap, combinedMap)
		end
		fpRenderer:SetEmitters(surfaceMap)
		-- 2D overlay: STATIC map + the live dynamic list, evaluated analytically at overlay
		-- sample points (fallback and band workers alike) — remote beams stay smooth instead
		-- of quantized to the combined map's lightmap cells. Other consumers keep `surfaceMap`.
		tilemapRenderer:SetEmitters(currentEmitterMap)
		tilemapRenderer:SetDynamicEmitters(dynamic)
		objectRenderer:SetEmitters(surfaceMap)

		-- Sprites: static map + live others (exclude self) — passed straight through to the sprite paths.
		fpRenderer:SetSpriteEmitters(currentEmitterMap, dynamic)
		objectRenderer:SetSpriteEmitters(currentEmitterMap, dynamic)
		-- Band workers evaluate dynamic beams analytically per chunk boundary; hand them the
		-- prepared list (nil clears) instead of the accumulated combined map.
		if parallelSurfaces then
			parallelSurfaces:SetDynamicEmitters(dynamic)
		end
		currentDynamicEmitters = dynamic  -- reused by applyPlayerLighting below
	end

	-- Shades the LOCAL player's sprite by the ENVIRONMENTAL light at their feet: ambient + static
	-- emitters + other players' flashlights. Their own player light is excluded on purpose (else they'd
	-- sit in their own beam and stay full-bright — the same self-glow rule remote players follow).
	-- The player stands at distance 0 from themselves, so there is no distance fog to apply here.
	-- Gated by LightingConfig.litPlayerSprite; full-bright when that or the master switch is off.
	-- Top-down only: FP hides worldContainer, so the tint is harmless there.
	local function applyPlayerLighting(px, py)
		local cfg    = currentLightingConfig
		local roomLt = currentRoom.lighting or {}
		local lightingOn = if roomLt.enabled ~= nil then roomLt.enabled else cfg.enabled
		if lightingOn == false or cfg.litPlayerSprite == false then
			entity:SetBrightness(1)
			return
		end

		local tileSize = currentRoom.tileSize
		local wx = px / tileSize
		local wy = py / tileSize
		local b = roomLt.ambientLight or cfg.ambientLight or 1.0
		b = b + Lighting.sampleEmitters(currentEmitterMap, wx, wy)
		if currentDynamicEmitters then
			for _, e in ipairs(currentDynamicEmitters) do
				b = b + Lighting.emitterContrib(
					e.ex, e.ey, wx, wy,
					e.radius, e.intensity, e.mode, e.facing, e.coneAngle, e.coneEdge
				)
			end
		end
		entity:SetBrightness(math.clamp(b, 0, 1))
	end
	local NUM_COLS = fpRenderer:GetWallW()  -- matches Medium default wallW = 180
	local fpEngine = RaycastEngine.new(roomManager, NUM_COLS, FP_FOV)

	-- ============================================================
	-- Sector-engine FP dev mode (phase 2a): portal-march raycaster over the
	-- compiled sector test maps. N enters/cycles maps, G returns to 2-D.
	-- ============================================================
	local sectorRaycaster = SectorRaycaster.new(nil, NUM_COLS, FP_FOV)
	-- Noclip: FPController reused with a pass-through "room" (everything
	-- walkable — sector collision is phase 3) and a throwaway entity, so the
	-- real 2-D player never moves while flying around a test map.
	local sectorFpController = FPController.new(
		{ SetPosition = function() end, SetDirection = function() end },
		{ IsWalkable = function() return true end },
		nil
	)
	local sectorFpMapIndex = 1
	local sectorFpEyeZ = 0.5  -- camera height in TILE units; reset per map, flown with Space/Shift
	local SECTOR_EYE_PX = 8   -- eye height above the floor (px); 8 = the tile engine's implied mid-wall eye
	-- Which world's textures the FP renderer currently holds ("room" or a sector
	-- map name). The FP texture caches are singletons, so switching between the
	-- tile room and a sector map swaps them (async — brief grey fog while loading).
	local fpTexSource = "room"

	local function enterSectorFpMap(map)
		sectorRaycaster:SetMap(map)
		fpRenderer:SetSectorMap(map)
		local sx = map.data.spawnX or 0
		local sy = map.data.spawnY or 0
		sectorFpController:SetPosition(sx, sy)
		sectorFpController:SetAngle(map.data.spawnAngle or 0)
		local floorZ = map:GetHeightsAt(sx, sy)
		sectorFpEyeZ = ((floorZ or 0) + SECTOR_EYE_PX) / 16
		if fpTexSource ~= map.name then
			fpTexSource = map.name
			-- Collect every unique texture the map references — wall sidedefs AND
			-- per-sector flats; the unified column pass shades flats through the
			-- same colormap-LUT cache as walls.
			local ids, seen = {}, {}
			local function collect(id)
				if id and not seen[id] then
					seen[id] = true
					ids[#ids + 1] = id
				end
			end
			for _, sd in ipairs(map.sidedefs) do
				collect(sd.midTex)
				collect(sd.upperTex)
				collect(sd.lowerTex)
			end
			for _, s in ipairs(map.sectors) do
				collect(s.floorTex)
				collect(s.ceilTex)
			end
			task.spawn(function()
				fpRenderer:InitWallTexturesFromIds(ids)
			end)
		end
		print("[TDFrame] sectorFP map: " .. map.name)
	end

	-- Restores the tile room's FP texture caches after leaving sector mode, so
	-- re-entering the regular first-person view renders the room again.
	local function restoreRoomFpAssets()
		if fpTexSource == "room" then return end
		fpTexSource = "room"
		local ceil = currentRoom.ceiling
		local ceilTexId = ceil and ceil.textures and ceil.textures.face
		task.spawn(function()
			fpRenderer:InitSurfaceTextures(currentRoom, TileTypes, ceilTexId)
			fpRenderer:InitWallTextures(currentRoom, TileTypes)
			fpRenderer:InitSpriteTextures(spriteTexInitStates(spriteManager:GetSpriteStates()))
		end)
	end

	local qualityTiers   = { "Low", "Medium", "High", "Ultra" }
	local qualityButtons = {}
	local currentQuality = "Medium"
	local xPositions     = { 0.3, 0.42, 0.58, 0.7 }

	for i, tier in ipairs(qualityTiers) do
		local btn = Instance.new("TextButton")
		btn.Size            = UDim2.fromScale(0.08, 0.06)
		btn.AnchorPoint     = Vector2.new(0.5, 0.5)
		btn.Position        = UDim2.fromScale(xPositions[i], 0.72)
		btn.BorderSizePixel = 0
		btn.Font            = Enum.Font.Code
		btn.TextSize        = 12
		btn.Text            = tier
		btn.ZIndex          = 86
		btn.Parent          = pauseFrame
		qualityButtons[tier] = btn
	end

	local function updateQualityButtons()
		for tier, btn in pairs(qualityButtons) do
			if tier == currentQuality then
				btn.BackgroundColor3 = Color3.fromRGB(80, 80, 80)
				btn.TextColor3       = Color3.fromRGB(255, 255, 255)
			else
				btn.BackgroundColor3 = Color3.fromRGB(30, 30, 30)
				btn.TextColor3       = Color3.fromRGB(160, 160, 160)
			end
		end
	end

	updateQualityButtons()

	for tier, btn in pairs(qualityButtons) do
		btn.Activated:Connect(function()
			currentQuality = tier
			fpRenderer:SetQuality(tier, fpEngine)
			-- The sector caster's column count must track the new wall width too.
			sectorRaycaster:RebuildRays(fpRenderer:GetWallW(), FP_FOV)
			updateQualityButtons()
		end)
	end

	-- ============================================================
	-- Lighting debug panel (pause screen). Live sliders for tuning ambient + player
	-- light. Parented to pauseFrame so it's automatically shown/hidden with the pause
	-- overlay. Only affects FP rendering, so it's only visually meaningful when pausing
	-- from firstPerson mode — that's expected, no guard needed.
	-- ============================================================
	local pl = currentLightingConfig.playerLight

	-- Pushes the mutated live config to the renderers; call after any control change. Both views
	-- hold the same table by reference, so this is only strictly needed for renderers created later,
	-- but re-pushing keeps intent explicit.
	local function pushLighting()
		fpRenderer:SetLightingConfig(currentLightingConfig)
		tilemapRenderer:SetLightingConfig(currentLightingConfig)
		objectRenderer:SetLightingConfig(currentLightingConfig)
	end

	-- Builds a stepper row: title label, [<] decrement, value label, [>] increment.
	-- `format` maps the current numeric value to display text. `apply` receives a sign
	-- (-1 or +1) and must mutate the config and return the new value for the label.
	-- `yTitle` positions the title (default 0.84); the controls sit 0.04 below it.
	-- Returns nothing; the row wires its own Activated handlers.
	local function makeStepper(xCenter, title, format, getValue, apply, yTitle)
		yTitle = yTitle or 0.84
		local yCtrl = yTitle + 0.04
		local titleLabel = Instance.new("TextLabel")
		titleLabel.Size                   = UDim2.fromScale(0.15, 0.025)
		titleLabel.AnchorPoint            = Vector2.new(0.5, 0.5)
		titleLabel.Position               = UDim2.fromScale(xCenter, yTitle)
		titleLabel.BackgroundTransparency = 1
		titleLabel.TextColor3             = Color3.fromRGB(200, 200, 200)
		titleLabel.Font                   = Enum.Font.Code
		titleLabel.TextSize               = 11
		titleLabel.Text                   = title
		titleLabel.ZIndex                 = 86
		titleLabel.Parent                 = pauseFrame

		local valueLabel = Instance.new("TextLabel")
		valueLabel.Size                   = UDim2.fromScale(0.07, 0.03)
		valueLabel.AnchorPoint            = Vector2.new(0.5, 0.5)
		valueLabel.Position               = UDim2.fromScale(xCenter, yCtrl)
		valueLabel.BackgroundTransparency = 1
		valueLabel.TextColor3             = Color3.fromRGB(255, 255, 255)
		valueLabel.Font                   = Enum.Font.Code
		valueLabel.TextSize               = 12
		valueLabel.Text                   = format(getValue())
		valueLabel.ZIndex                 = 86
		valueLabel.Parent                 = pauseFrame

		local decBtn = Instance.new("TextButton")
		decBtn.Size                   = UDim2.fromScale(0.025, 0.03)
		decBtn.AnchorPoint            = Vector2.new(0.5, 0.5)
		decBtn.Position               = UDim2.fromScale(xCenter - 0.055, yCtrl)
		decBtn.BackgroundColor3       = Color3.fromRGB(40, 40, 40)
		decBtn.BorderSizePixel        = 0
		decBtn.TextColor3             = Color3.fromRGB(220, 220, 220)
		decBtn.Font                   = Enum.Font.Code
		decBtn.TextSize               = 14
		decBtn.Text                   = "<"
		decBtn.ZIndex                 = 86
		decBtn.Parent                 = pauseFrame

		local incBtn = Instance.new("TextButton")
		incBtn.Size                   = UDim2.fromScale(0.025, 0.03)
		incBtn.AnchorPoint            = Vector2.new(0.5, 0.5)
		incBtn.Position               = UDim2.fromScale(xCenter + 0.055, yCtrl)
		incBtn.BackgroundColor3       = Color3.fromRGB(40, 40, 40)
		incBtn.BorderSizePixel        = 0
		incBtn.TextColor3             = Color3.fromRGB(220, 220, 220)
		incBtn.Font                   = Enum.Font.Code
		incBtn.TextSize               = 14
		incBtn.Text                   = ">"
		incBtn.ZIndex                 = 86
		incBtn.Parent                 = pauseFrame

		decBtn.Activated:Connect(function()
			valueLabel.Text = format(apply(-1))
			pushLighting()
		end)
		incBtn.Activated:Connect(function()
			valueLabel.Text = format(apply(1))
			pushLighting()
		end)
	end

	-- Row 1: general lighting. Row 2: flashlight beam shape. yTitle selects the row.
	local ROW1, ROW2 = 0.82, 0.90

	-- Ambient [0, 1], step 0.05.
	makeStepper(0.12, "Ambient",
		function(v) return string.format("%.2f", v) end,
		function() return currentLightingConfig.ambientLight end,
		function(sign)
			currentLightingConfig.ambientLight =
				math.clamp(currentLightingConfig.ambientLight + sign * 0.05, 0, 1)
			return currentLightingConfig.ambientLight
		end, ROW1)

	-- Player light intensity [0, 1], step 0.05.
	makeStepper(0.30, "PL Intensity",
		function(v) return string.format("%.2f", v) end,
		function() return pl.intensity end,
		function(sign)
			pl.intensity = math.clamp(pl.intensity + sign * 0.05, 0, 1)
			return pl.intensity
		end, ROW1)

	-- Player light radius [1, 20], step 0.5.
	makeStepper(0.48, "PL Radius",
		function(v) return string.format("%.1f", v) end,
		function() return pl.radius end,
		function(sign)
			pl.radius = math.clamp(pl.radius + sign * 0.5, 1, 20)
			return pl.radius
		end, ROW1)

	-- Cone half-angle [10°, 90°], step 5°. Stored internally in radians.
	makeStepper(0.66, "Cone Angle",
		function(v) return string.format("%d°", math.floor(math.deg(v) + 0.5)) end,
		function() return pl.coneAngle end,
		function(sign)
			local deg = math.clamp(math.deg(pl.coneAngle) + sign * 5, 10, 90)
			pl.coneAngle = math.rad(deg)
			return pl.coneAngle
		end, ROW1)

	-- Cone aspect / roundness [0.3, 3.0], step 0.1 (flashlight mode). 1.0 ≈ round pool.
	makeStepper(0.12, "Cone Aspect",
		function(v) return string.format("%.1f", v) end,
		function() return pl.coneAspect or 1.0 end,
		function(sign)
			pl.coneAspect = math.clamp((pl.coneAspect or 1.0) + sign * 0.1, 0.3, 3.0)
			return pl.coneAspect
		end, ROW2)

	-- Cone follow [0, 1], step 0.1 (flashlight mode). 1 = beam tracks pitch (crosshair);
	-- 0 = beam stays on the horizon line.
	makeStepper(0.30, "Cone Follow",
		function(v) return string.format("%.1f", v) end,
		function() return pl.coneFollow or 1.0 end,
		function(sign)
			pl.coneFollow = math.clamp((pl.coneFollow or 1.0) + sign * 0.1, 0, 1)
			return pl.coneFollow
		end, ROW2)

	-- Mode toggle: RADIAL / CONE / FLASHLIGHT.
	local modeLabel = Instance.new("TextLabel")
	modeLabel.Size                   = UDim2.fromScale(0.15, 0.025)
	modeLabel.AnchorPoint            = Vector2.new(0.5, 0.5)
	modeLabel.Position               = UDim2.fromScale(0.84, ROW1)
	modeLabel.BackgroundTransparency = 1
	modeLabel.TextColor3             = Color3.fromRGB(200, 200, 200)
	modeLabel.Font                   = Enum.Font.Code
	modeLabel.TextSize               = 11
	modeLabel.Text                   = "Mode"
	modeLabel.ZIndex                 = 86
	modeLabel.Parent                 = pauseFrame

	local modeBtn = Instance.new("TextButton")
	modeBtn.Size                   = UDim2.fromScale(0.11, 0.03)
	modeBtn.AnchorPoint            = Vector2.new(0.5, 0.5)
	modeBtn.Position               = UDim2.fromScale(0.84, ROW1 + 0.04)
	modeBtn.BackgroundColor3       = Color3.fromRGB(40, 40, 40)
	modeBtn.BorderSizePixel        = 0
	modeBtn.TextColor3             = Color3.fromRGB(255, 255, 255)
	modeBtn.Font                   = Enum.Font.Code
	modeBtn.TextSize               = 12
	modeBtn.Text                   = string.upper(pl.mode)
	modeBtn.ZIndex                 = 86
	modeBtn.Parent                 = pauseFrame
	modeBtn.Activated:Connect(function()
		-- Cycle radial → cone → flashlight → radial.
		pl.mode = if pl.mode == "radial" then "cone"
			elseif pl.mode == "cone" then "flashlight"
			else "radial"
		modeBtn.Text = string.upper(pl.mode)
		pushLighting()
	end) 

	-- Print button: dumps the current config to output in copy-paste-ready form.
	local printBtn = Instance.new("TextButton")
	printBtn.Size                   = UDim2.fromScale(0.16, 0.035)
	printBtn.AnchorPoint            = Vector2.new(0.5, 0.5)
	printBtn.Position               = UDim2.fromScale(0.62, ROW2 + 0.04)
	printBtn.BackgroundColor3       = Color3.fromRGB(50, 50, 70)
	printBtn.BorderSizePixel        = 0
	printBtn.TextColor3             = Color3.fromRGB(220, 220, 255)
	printBtn.Font                   = Enum.Font.Code
	printBtn.TextSize               = 12
	printBtn.Text                   = "[Print Lighting]"
	printBtn.ZIndex                 = 86
	printBtn.Parent                 = pauseFrame
	printBtn.Activated:Connect(function()
		local coneAngleDeg = math.floor(math.deg(pl.coneAngle) + 0.5)
		local coneEdgeDeg  = math.floor(math.deg(pl.coneEdge) + 0.5)
		print("=== TDFrame Lighting Config ===")
		print(string.format("enabled = %s", tostring(currentLightingConfig.enabled)))
		print(string.format("ambientLight = %.2f", currentLightingConfig.ambientLight))
		print(string.format("playerLight.enabled = %s", tostring(pl.enabled)))
		print(string.format("playerLight.mode = \"%s\"", pl.mode))
		print(string.format("playerLight.radius = %.1f", pl.radius))
		print(string.format("playerLight.intensity = %.2f", pl.intensity))
		print(string.format("playerLight.coneAngle = math.rad(%d)", coneAngleDeg))
		print(string.format("playerLight.coneEdge = math.rad(%d)", coneEdgeDeg))
		print(string.format("playerLight.coneAspect = %.1f", pl.coneAspect or 1.0))
		print(string.format("playerLight.coneFollow = %.1f", pl.coneFollow or 1.0))
	end)

	fpController = FPController.new(entity, roomManager, spriteManager)

	local ceilingData  = Room01.ceiling
	local ceilingTexId = ceilingData and ceilingData.textures and ceilingData.textures.face
	task.spawn(function()
		fpRenderer:InitSurfaceTextures(Room01, TileTypes, ceilingTexId)
		fpRenderer:InitWallTextures(Room01, TileTypes)
		fpRenderer:InitSpriteTextures(spriteTexInitStates(spriteStates))
	end)

	-- 11. State machine
	stateMachine = GameStateMachine.new()

	-- Server-driven state transitions. Connected here (rather than in the MP_ENABLED
	-- block above) because stateMachine must already exist to be captured as an
	-- upvalue. No stateName validation: GameStateMachine:Enter handles an unknown
	-- name gracefully (no registered state → onEnter skipped, _current still updates).
	if MP_ENABLED then
		remotes.ForceStateTransition.OnClientEvent:Connect(function(stateName, data)
			stateMachine:Enter(stateName, data)
		end)

		-- Private per-player state channel. GameManager owns the connection; the
		-- PrivateState module is pure storage/dispatch. Client game code requires
		-- PlayerScripts.Client.TDFrame.PrivateState directly to Get()/OnChanged().
		remotes.PrivateStateUpdate.OnClientEvent:Connect(function(key, value)
			PrivateState._handleUpdate(key, value)
		end)
	end

	stateMachine:Register("title", {
		onEnter = function()
			titleFrame.Visible = true
		end,
		onExit = function()
			titleFrame.Visible = false
		end,
	})

	stateMachine:Register("playing", {
		onUpdate = function(dt)
			if transitioning then return end
			-- Mobile button polls: same actions as keyboard Z (interact), G (view), Q (pause).
			if mobileControls:GetButtonPressed("Z") then
				interactionHandler:_onPressed()
			end
			if mobileControls:GetButtonPressed("G") then
				stateMachine:Enter("firstPerson")
				return
			end
			if mobileControls:GetButtonPressed("P") then
				prevState = "playing"
				stateMachine:Enter("paused")
				return
			end
			local dialogueActive = dialogueBox:IsActive()
			local moveVector     = inputHandler:GetMoveVector()
			if not dialogueActive then
				playerController:Step(dt, moveVector)
			else
				-- Freeze player animation to idle while dialogue is open.
				entity:SetDirection("idle_" .. playerController:GetFacing())
			end
			entity:Update(dt)
			dialogueBox:Update(dt)
			camera:Update(dt)
			-- Sprite system: advance animation/direction state, then push to 2D renderer.
			local px2d, py2d = entity:GetPosition()
			spriteManager:Update(dt, px2d, py2d)
			local roomStates2d   = spriteManager:GetSpriteStates()
			local renderStates2d = roomStates2d
			if MP_ENABLED then
				-- Advance remote players (smoothing + walk cycle), report our own
				-- position (throttled), then fold remote players into the 2D draw set.
				remoteEntityManager:Update(dt)
				local moving = (not dialogueActive) and moveVector ~= Vector2.zero
				maybeSendPosition(dt, px2d, py2d, playerController:GetFacing(), moving)
				local remoteStates2d = remoteEntityManager:GetStates()
					renderStates2d = combineStates(roomStates2d, remoteStates2d)
					-- Rebuild the emitter map with remote players' flashlights before the renderers sample it.
					Profiler.Begin("2d.emitters")
					applyDynamicEmitters(remoteStates2d)
					Profiler.End("2d.emitters")
			end
			-- Cardinal facing as radians; drives cone/flashlight direction in top-down lighting.
			local facing2d = FACING_RAD[playerController:GetFacing()] or 0
			-- Camera offset/zoom for the floor light pass (viewport → world mapping). camera:Update
			-- ran above this block, so these are current for this frame.
			local camX2d, camY2d = camera:GetOffset()
			local zoom2d = camera:GetZoom()
			-- Shade the local player sprite by the environment (runs after applyDynamicEmitters above,
			-- so this frame's remote beams are already resolved).
			applyPlayerLighting(px2d, py2d)
			Profiler.Begin("2d.sprites")
			objectRenderer:Update(renderStates2d, px2d, py2d, facing2d)
			Profiler.End("2d.sprites")
			Profiler.Begin("2d.overlay")
			tilemapRenderer:Update(px2d, py2d, facing2d, camX2d, camY2d, zoom2d)
			Profiler.End("2d.overlay")
			debugMinimap:Update(px2d, py2d, facing2d, roomStates2d)
			local nearby = interactionHandler:GetNearbyInteractable()
			if nearby then
				local px, py     = entity:GetPosition()
				local camX, camY = camera:GetOffset()
				-- Convert player world position to canvas position by subtracting camera scroll,
				-- then offset -16px left and -36px up to place the [Z] label above the sprite.
				-- Dividing by canvas dims (960, 540) converts pixels to [0,1] UDim2 scale.
				local zoom = camera:GetZoom()
				indicator.Position = UDim2.fromScale(
					((px - camX - 16) * zoom) / 960,
					((py - camY - 36) * zoom) / 540
				)
				indicator.Visible  = true
			else
				indicator.Visible = false
			end
		end,
	})

	stateMachine:Register("paused", {
		onEnter = function()
			pauseFrame.Visible = true
			indicator.Visible  = false
		end,
		onExit = function()
			pauseFrame.Visible = false
		end,
		onUpdate = function()
			-- Mobile P button mirrors the keyboard Q resume behaviour while paused.
			if mobileControls:GetButtonPressed("P") then
				stateMachine:Enter(prevState)
			end
		end,
	})

	stateMachine:Register("firstPerson", {
		onEnter = function()
			local px, py = entity:GetPosition()
			-- Seed FP position and angle from the current 2-D state so the view
			-- opens facing the same direction the player was walking.
			fpController:SetPosition(px, py)
			fpController:SetFacingFromString(playerController:GetFacing())
			-- Wire FPController as the facing provider so InteractionHandler
			-- uses the continuous yaw angle rather than the 4-direction 2-D facing.
			interactionHandler:SetFacingProvider(fpController)
			-- LockCenter pins the cursor to the screen centre; GetMouseDelta() then
			-- returns meaningful pixel deltas for mouse-look.
			UserInputService.MouseBehavior = Enum.MouseBehavior.LockCenter
			fpRenderer:Show()
			worldContainer.Visible = false  -- hide 2-D tilemap and sprite
			objectRenderer:Hide()            -- independent sprite control for FP transitions
			indicator.Visible = false
		end,
		onExit = function()
			local fx, fy = fpController:GetPosition()
			-- Write the FP position back to the 2-D controller so the player
			-- reappears at the correct location when returning to 2-D view.
			-- FindSafePosition nudges out of any collider the FP capsule grazed
			-- but the 2-D box would otherwise be stuck inside.
			local sx, sy = playerController:FindSafePosition(fx, fy)
			playerController:Teleport(sx, sy)
			interactionHandler:SetFacingProvider(nil)  -- revert to PlayerController facing
			UserInputService.MouseBehavior = Enum.MouseBehavior.Default
			fpRenderer:Hide()
			worldContainer.Visible = true
			objectRenderer:Show()
		end,
		onUpdate = function(dt)
			if transitioning then return end
			-- Mobile button polls in FP mode: Z (interact), G (back to 2-D), P (pause).
			if mobileControls:GetButtonPressed("Z") then
				interactionHandler:_onPressed()
			end
			if mobileControls:GetButtonPressed("G") then
				stateMachine:Enter("playing")
				return
			end
			if mobileControls:GetButtonPressed("P") then
				prevState = "firstPerson"
				stateMachine:Enter("paused")
				return
			end
			if not dialogueBox:IsActive() then
				fpController:Step(dt, inputHandler)
			end
			entity:Update(dt)
			dialogueBox:Update(dt)
			local px, py = fpController:GetPosition()
			-- Advance sprite animation/direction from FP position before drawing.
			spriteManager:Update(dt, px, py)
			local roomStatesFp   = spriteManager:GetSpriteStates()
			local renderStatesFp = roomStatesFp
			if MP_ENABLED then
				remoteEntityManager:Update(dt)
				-- FP movement comes from the same InputHandler move vector that
				-- FPController:Step consumes; gated by dialogue like the Step call above.
				local moving = (not dialogueBox:IsActive()) and inputHandler:GetMoveVector() ~= Vector2.zero
				maybeSendPosition(dt, px, py, fpController:GetFacing(), moving)
				local remoteStatesFp = remoteEntityManager:GetStates()
					renderStatesFp = combineStates(roomStatesFp, remoteStatesFp)
					-- Rebuild the emitter map with remote players' flashlights before the FP renderer samples it.
					Profiler.Begin("fp.emitters")
					applyDynamicEmitters(remoteStatesFp)
					Profiler.End("fp.emitters")
			end
			local angle  = fpController:GetAngle()
			Profiler.Begin("fp.cast")
			local slices = fpEngine:Cast(px, py, angle, FP_DIST)
			Profiler.End("fp.cast")
			Profiler.Begin("fp.walls")
			fpRenderer:RenderWalls(slices, fpController:GetPitchOffset(), px, py, angle, FP_FOV)
			Profiler.End("fp.walls")
			Profiler.Begin("fp.surfaces")
			fpRenderer:RenderSurfaces(px, py, angle, FP_FOV, fpController:GetPitchOffset())
			Profiler.End("fp.surfaces")
			-- FP only: resolve view-relative facing for the viewer's current position.
			-- px/py come from fpController (the live FP viewer position); `entity` is not
			-- driven while in FP, so its position is stale here. resolveViewAngles returns
			-- a new array, leaving renderStatesFp untouched for any 2D reuse.
			Profiler.Begin("fp.sprites")
			local fpStates = resolveViewAngles(renderStatesFp, px, py)
			fpRenderer:RenderSprites(
				fpStates,
				px, py, angle, FP_FOV, fpController:GetPitchOffset()
			)
			Profiler.End("fp.sprites")
			debugMinimap:Update(px, py, angle, roomStatesFp)
		end,
	})

	-- Sector-engine FP dev mode: the unified column pass (RenderSectorView)
	-- replaces RenderWalls + RenderSurfaces entirely — walls, upper/lower steps,
	-- and per-sector floor/ceiling heights in one zero-overdraw pass. Noclip
	-- movement with vertical flight; no sprites/emitters yet.
	stateMachine:Register("sectorFP", {
		onEnter = function()
			enterSectorFpMap(sectorTestMaps[sectorFpMapIndex])
			-- The renderer must not resolve tile appearance or sample the tile
			-- room's emitter lightmap while the sector pass drives it.
			fpRenderer:SetRoomData(nil)
			fpRenderer:SetEmitters(nil)
			fpRenderer:SetSpriteEmitters(nil, nil)
			if parallelSurfaces then
				parallelSurfaces:SetStaticEmitters(nil)
			end
			fpRenderer:SetSectorMode(true)
			UserInputService.MouseBehavior = Enum.MouseBehavior.LockCenter
			fpRenderer:Show()
			worldContainer.Visible = false
			objectRenderer:Hide()
			indicator.Visible = false
		end,
		onExit = function()
			UserInputService.MouseBehavior = Enum.MouseBehavior.Default
			fpRenderer:SetSectorMode(false)
			fpRenderer:Hide()
			worldContainer.Visible = true
			objectRenderer:Show()
			-- Restore the tile room's data, emitters, and texture caches so the
			-- regular FP view works again.
			fpRenderer:SetRoomData(currentRoom)
			fpRenderer:SetEmitters(currentEmitterMap)
			fpRenderer:SetSpriteEmitters(currentEmitterMap, nil)
			if parallelSurfaces then
				parallelSurfaces:SetStaticEmitters(currentEmitterMap)
			end
			restoreRoomFpAssets()
		end,
		onUpdate = function(dt)
			-- Vertical flight (noclip dev controls): Space up, LeftShift down.
			local fly = 0
			if UserInputService:IsKeyDown(Enum.KeyCode.Space) then fly += 1 end
			if UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) then fly -= 1 end
			sectorFpEyeZ += fly * 4 * dt  -- tiles/second

			sectorFpController:Step(dt, inputHandler)
			local px, py = sectorFpController:GetPosition()
			local angle  = sectorFpController:GetAngle()
			local pitch  = sectorFpController:GetPitchOffset()
			Profiler.Begin("fp.cast")
			local events = sectorRaycaster:CastColumns(px, py, angle, FP_DIST)
			Profiler.End("fp.cast")
			Profiler.Begin("fp.sector")
			fpRenderer:RenderSectorView(events, px, py, sectorFpEyeZ, angle, FP_FOV, pitch)
			Profiler.End("fp.sector")
		end,
	})

	-- PLAY button starts the game
	playButton.Activated:Connect(function()
		if stateMachine:GetCurrent() ~= "title" then return end
		TweenService:Create(overlay, tweenInfo, {BackgroundTransparency = 0}):Play()
		task.delay(0.4, function()
			stateMachine:Enter("playing")
			-- Announce our starting room so the server registers us and exchanges
			-- occupant snapshots with anyone already in Room01.
			if MP_ENABLED then
				remotes.PlayerRoomChange:FireServer(currentRoomName)
			end
			TweenService:Create(overlay, tweenInfo, {BackgroundTransparency = 1}):Play()
		end)
	end)

	UserInputService.InputBegan:Connect(function(input, gp)
		if gp then return end  -- gp=true means the engine consumed the input (e.g. chat box)
		local cur = stateMachine:GetCurrent()
		if input.KeyCode == Enum.KeyCode.Q then
			if (cur == "playing" or cur == "firstPerson") and not transitioning then
				prevState = cur
				stateMachine:Enter("paused")
			elseif cur == "paused" then
				stateMachine:Enter(prevState)
			end
		elseif input.KeyCode == Enum.KeyCode.G then
			-- G toggles between 2-D top-down and first-person view, and exits
			-- the sector-engine dev view back to 2-D.
			if cur == "playing" and not transitioning then
				stateMachine:Enter("firstPerson")
			elseif cur == "firstPerson" or cur == "sectorFP" then
				stateMachine:Enter("playing")
			end
		elseif input.KeyCode == Enum.KeyCode.N then
			-- N enters the sector-engine FP dev mode; pressing it again cycles
			-- through the compiled test maps in place (no state re-entry, so the
			-- mouse lock and canvas visibility are untouched).
			if cur == "playing" and not transitioning and #sectorTestMaps > 0 then
				stateMachine:Enter("sectorFP")
			elseif cur == "sectorFP" then
				sectorFpMapIndex = sectorFpMapIndex % #sectorTestMaps + 1
				enterSectorFpMap(sectorTestMaps[sectorFpMapIndex])
			end
		elseif input.KeyCode == Enum.KeyCode.T then
			-- T toggles the debug minimap; works in both 2-D and FP modes.
			if cur == "playing" or cur == "firstPerson" then
				debugMinimap:SetVisible(not debugMinimap:IsVisible())
			end
		elseif input.KeyCode == Enum.KeyCode.B then
			-- B toggles the 2-D sprite hitbox overlay. Hitboxes are a world-space
			-- debug aid, so they are only meaningful in the top-down view.
			if cur == "playing" then
				objectRenderer:SetHitboxVisible(not objectRenderer:IsHitboxVisible())
			end
		elseif input.KeyCode == Enum.KeyCode.M then
			-- M cycles the sector-map debug viewer through the compiled test maps
			-- (phase 1 authoring aid), then back to hidden. Available wherever the
			-- minimap is; the overlay covers the screen but doesn't pause the game.
			if cur == "playing" or cur == "firstPerson" or cur == "sectorFP" then
				sectorViewIndex += 1
				if sectorViewIndex > #sectorTestMaps then
					sectorViewIndex = 0
					sectorViewer:Hide()
				else
					sectorViewer:ShowMap(sectorTestMaps[sectorViewIndex])
				end
			end
		end
	end)

	stateMachine:Enter("title")  -- initial state; game starts on the title screen

	-- Single game loop: all per-frame logic is routed through the active state's onUpdate.
	RunService.Heartbeat:Connect(function(dt: number)
		Profiler.Begin("frame")
		stateMachine:Update(dt)
		Profiler.End("frame")
		Profiler.FrameEnd()
	end)
end

return GameManager
