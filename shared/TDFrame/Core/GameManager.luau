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
local Sprites            = require(TDFrame.Config.Sprites)
local SpriteManager      = require(TDFrame.Core.SpriteManager)
local ObjectRenderer     = require(TDFrame.Core.ObjectRenderer)
-- Client-only module, lives in StarterPlayerScripts.Client.TDFrame (replicated to
-- the player as PlayerScripts.Client.TDFrame). GameManager is a client module
-- (required from init.client.luau), so LocalPlayer is valid here.
local ClientTD           = game:GetService("Players").LocalPlayer
	:WaitForChild("PlayerScripts"):WaitForChild("Client"):WaitForChild("TDFrame")
local PrivateState       = require(ClientTD.PrivateState)
local DebugMinimap       = require(TDFrame.Core.DebugMinimap)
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
			fpRenderer:SetRoomData(newRoom)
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
	local NUM_COLS = fpRenderer:GetWallW()  -- matches Medium default wallW = 180
	local fpEngine = RaycastEngine.new(roomManager, NUM_COLS, FP_FOV)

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
			updateQualityButtons()
		end)
	end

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
				renderStates2d = combineStates(roomStates2d, remoteEntityManager:GetStates())
			end
			objectRenderer:Update(renderStates2d, px2d, py2d)
			debugMinimap:Update(
				px2d, py2d,
				FACING_RAD[playerController:GetFacing()] or 0,
				roomStates2d
			)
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
				renderStatesFp = combineStates(roomStatesFp, remoteEntityManager:GetStates())
			end
			local slices = fpEngine:Cast(px, py, fpController:GetAngle(), FP_DIST)
			fpRenderer:RenderWalls(slices, fpController:GetPitchOffset())
			fpRenderer:RenderSurfaces(px, py, fpController:GetAngle(), FP_FOV, fpController:GetPitchOffset())
			-- FP only: resolve view-relative facing for the viewer's current position.
			-- px/py come from fpController (the live FP viewer position); `entity` is not
			-- driven while in FP, so its position is stale here. resolveViewAngles returns
			-- a new array, leaving renderStatesFp untouched for any 2D reuse.
			local fpStates = resolveViewAngles(renderStatesFp, px, py)
			fpRenderer:RenderSprites(
				fpStates,
				px, py, fpController:GetAngle(), FP_FOV, fpController:GetPitchOffset()
			)
			debugMinimap:Update(px, py, fpController:GetAngle(), roomStatesFp)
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
			-- G toggles between 2-D top-down and first-person view.
			if cur == "playing" and not transitioning then
				stateMachine:Enter("firstPerson")
			elseif cur == "firstPerson" then
				stateMachine:Enter("playing")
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
		end
	end)

	stateMachine:Enter("title")  -- initial state; game starts on the title screen

	-- Single game loop: all per-frame logic is routed through the active state's onUpdate.
	RunService.Heartbeat:Connect(function(dt: number)
		stateMachine:Update(dt)
	end)
end

return GameManager
