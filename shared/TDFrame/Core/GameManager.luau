-- GameManager: master orchestrator for the native-3D sector engine.
-- Constructs every system in dependency order, registers the FSM states, and
-- drives the single Heartbeat game loop. Nothing else should own the game loop
-- or create top-level instances.
--
-- The world is a sector map compiled to EditableMesh geometry (SectorMeshBuilder,
-- wedge fallback), viewed through a Scriptable camera, moved by SectorMover, with
-- sprites as SectorBillboards. The software column renderer and the tile 2-D
-- world are gone — see the "snapshot/scrapped" archive or git history before the
-- deletion commit.
--
-- Dual view (native): "topdown" (canvas UI, SectorTopDown) <-> "fp" (compiled
-- 3-D world, Scriptable camera), G-switched, one SectorMover driving both.
-- Lighting (sector lights/emitters), interaction/dialogue/map exits, and
-- remote-player rendering are all wired; see sector-engine-migration.md for
-- what's still open.
local RunService       = game:GetService("RunService")
local TweenService     = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local RS               = game:GetService("ReplicatedStorage")

local TDFrame = RS:WaitForChild("Shared"):WaitForChild("TDFrame")

local Renderer           = require(TDFrame.Core.Renderer)
local InputHandler       = require(TDFrame.Core.InputHandler)
local MobileControls     = require(TDFrame.Core.MobileControls)
local GameStateMachine   = require(TDFrame.Core.GameStateMachine)
local FPController       = require(TDFrame.Core.FPController)
local Profiler           = require(TDFrame.Core.Profiler)
local SpriteManager      = require(TDFrame.Core.SpriteManager)
local SectorMap          = require(TDFrame.Core.SectorMap)
local SectorMapViewer    = require(TDFrame.Core.SectorMapViewer)
local SectorMover        = require(TDFrame.Core.SectorMover)
local SectorWorldBuilder = require(TDFrame.Core.SectorWorldBuilder)
local SectorMeshBuilder  = require(TDFrame.Core.SectorMeshBuilder)
local SectorBillboards   = require(TDFrame.Core.SectorBillboards)
local SectorTopDown      = require(TDFrame.Core.SectorTopDown)
local SectorEditOverlay  = require(TDFrame.Core.SectorEditOverlay)
local SectorPicking3D    = require(TDFrame.Core.SectorPicking3D)
local SectorEditPanel    = require(TDFrame.Core.SectorEditPanel)
local DialogueBox        = require(TDFrame.Core.DialogueBox)
local InteractionHandler = require(TDFrame.Core.InteractionHandler)
local Sprites            = require(TDFrame.Config.Sprites)
local LightingConfig     = require(TDFrame.Config.LightingConfig)
local Multiplayer        = require(TDFrame.Config.Multiplayer)
local PlayerAnimations   = require(TDFrame.Player.PlayerAnimations)
-- Each world module returns its compiled map data with an extra `_document`
-- field attached — the live SectorDocument it came from, kept around for the
-- in-game level editor (needs the live document to edit, not just its
-- one-shot compiled output). Not a second require() return value: Roblox
-- enforces exactly one return value per ModuleScript.
local SectorFlat     = require(TDFrame.World.SectorFlat)
local SectorStep     = require(TDFrame.World.SectorStep)
local SectorGauntlet = require(TDFrame.World.SectorGauntlet)
-- Client-only module (StarterPlayerScripts.Client.TDFrame, replicated to
-- PlayerScripts). GameManager is required from init.client.luau, so LocalPlayer
-- is valid here.
local ClientTD     = game:GetService("Players").LocalPlayer
	:WaitForChild("PlayerScripts"):WaitForChild("Client"):WaitForChild("TDFrame")
local PrivateState = require(ClientTD.PrivateState)
-- MultiplayerRemotes / RemoteEntityManager are required lazily inside Init()
-- only when the flag is on — requiring MultiplayerRemotes on the client
-- WaitForChilds the replicated remotes, so it must not run in a flag-off build.

-- ============================================================
-- View-relative (Doom-style) sprite facing for billboards.
-- ============================================================
-- Cardinal facing string → angle in radians. Standard math convention (+X = 0,
-- CCW positive), but the map's +Y points DOWN, so "down"/"south" map to +π/2.
-- Two tables: room sprites use Sprites.luau keys (north/south/east/west),
-- remote players use movement keys (up/down/left/right).
local SPRITE_FACING_TO_ANGLE = { east = 0, south = math.pi / 2, west = math.pi, north = -math.pi / 2 }
local PLAYER_FACING_TO_ANGLE = { right = 0, down  = math.pi / 2, left = math.pi, up    = -math.pi / 2 }

local SPRITE_DIRS = { "east", "south", "west", "north" }
local PLAYER_DIRS = { "right", "down", "left", "up" }
local function angleToDir(angle, isRemote)
	local a = angle % (2 * math.pi)
	if a < 0 then a = a + 2 * math.pi end
	local idx = math.floor(a / (math.pi / 2) + 0.5) % 4
	return (if isRemote then PLAYER_DIRS else SPRITE_DIRS)[idx + 1]
end

-- Returns a NEW array where opted-in sprites have their `asset` replaced by the
-- frame matching the viewer's angle relative to the sprite's front. The input
-- array is never mutated. vx/vy is the viewer's current world position.
local function resolveViewAngles(states, vx, vy)
	local out = table.create(#states)
	for i, state in ipairs(states) do
		local def        = state.spriteDef
		local isRemote   = state.viewAngles ~= nil               -- remote players: top-level flag
		local isRoomView = def ~= nil and def.viewAngles ~= nil  -- room sprites: flag on spriteDef

		if not isRemote and not isRoomView then
			out[i] = state
			continue
		end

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

		-- rel = the sprite's facing measured against the line of sight:
		-- 0 → front view, ±π → back view, ±π/2 → side views.
		local dx            = vx - state.x
		local dy            = vy - state.y
		local angleToViewer = math.atan2(dy, dx)
		local rel           = (angleToViewer - facingAngle + 3 * math.pi) % (2 * math.pi) - math.pi

		-- rel is negated so the viewer's left/right match the sprite's drawn
		-- sides; front (rel=0) and back (±π) are unaffected by the sign flip.
		local resolvedAngle = math.pi / 2 - rel
		local resolvedDir   = angleToDir(resolvedAngle, isRemote)
		if not resolvedDir then
			out[i] = state
			continue
		end

		local resolvedAsset
		if isRemote then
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
				out[i] = state
				continue
			end
			if def.sheet then
				resolvedAsset = {
					kind      = "sheet",
					sheet     = (state.asset and state.asset.sheet) or def.sheet,
					frameSize = (state.asset and state.asset.frameSize) or def.frameSize,
					offset    = dirData[state.frameIndex] or dirData[1],
				}
			elseif type(dirData) == "table" then
				resolvedAsset = { kind = "asset", asset = dirData[state.frameIndex] or dirData[1] }
			else
				resolvedAsset = { kind = "asset", asset = dirData }
			end
		end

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
	-- Build tag: bump when changing engine code so published-place runs are
	-- attributable to a specific build.
	print("[TDFrame] native engine build 2026-07-19a")

	-- The level editor is an in-game mode, not a Studio plugin, so it must be
	-- structurally absent from a published game rather than merely hidden.
	-- IS_STUDIO gates BOTH the "editing" state's registration below AND the
	-- B keybind that enters it — registration alone isn't enough, since
	-- GameStateMachine:Enter() sets _current even for an unregistered name,
	-- which would silently freeze onUpdate forever if B fired in a live
	-- game with no matching registration.
	local IS_STUDIO = RunService:IsStudio()

	-- 1. UI shell: the canvas hosts the title/pause/fade UI. It is HIDDEN
	-- while playing — the native 3-D viewport is the game view.
	local renderer  = Renderer.new()
	local screenGui = renderer.ScreenGui
	local canvas    = renderer:GetCanvas()

	-- 2. Multiplayer plumbing (opt-in): tracking, position broadcast, and
	-- rendering (folded into both views via combineStates below).
	local MP_ENABLED = Multiplayer.Enabled
	local remotes
	local remoteEntityManager
	if MP_ENABLED then
		remotes = require(TDFrame.Shared.MultiplayerRemotes)
		local RemoteEntityManager = require(TDFrame.Core.RemoteEntityManager)
		remoteEntityManager = RemoteEntityManager.new(canvas)
		remotes.PlayerRoomChange.OnClientEvent:Connect(function(payload)
			remoteEntityManager:HandleRoomChange(payload)
		end)
		remotes.PlayerPositionUpdate.OnClientEvent:Connect(function(player, x, y, direction, isMoving)
			remoteEntityManager:HandlePositionUpdate(player, x, y, direction, isMoving)
		end)
	end

	-- Folds remote-player states into the room sprite states for rendering.
	-- Returns roomStates untouched when there is nothing to add.
	local function combineStates(roomStates, remoteStates)
		if not remoteStates or #remoteStates == 0 then
			return roomStates
		end
		local out = table.create(#roomStates + #remoteStates)
		table.move(roomStates, 1, #roomStates, 1, out)
		table.move(remoteStates, 1, #remoteStates, #roomStates + 1, out)
		return out
	end

	-- Throttled position broadcast: 10Hz while moving/turning, 1Hz heartbeat.
	local POS_SEND_FAST = 0.1
	local POS_SEND_SLOW = 1.0
	local sentX, sentY, sentDir
	local sendAccum = 0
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

	-- 3. Sector maps: compile through the loud validator at boot. A broken map
	-- warns and drops out of the rotation instead of killing the client.
	-- mapDocuments[i] is the live SectorDocument sectorMaps[i] compiled from
	-- (read off mapData._document — see the requires above), kept alongside
	-- for the level editor, indexed identically to sectorMaps.
	local sectorMaps = {}
	local mapDocuments = {}
	for _, mapData in ipairs({ SectorFlat, SectorStep, SectorGauntlet }) do
		local ok, result = pcall(SectorMap.new, mapData)
		if ok then
			sectorMaps[#sectorMaps + 1] = result
			mapDocuments[#sectorMaps] = mapData._document
			print(string.format(
				"[TDFrame] sector map %s: %d sectors, %d linedefs, %d vertices",
				result.name, #result.sectors, #result.lines, #result.vertices))
		else
			warn(string.format("[TDFrame] sector map %s failed validation: %s",
				tostring(mapData.name), tostring(result)))
		end
	end
	if #sectorMaps == 0 then
		error("[TDFrame] no sector maps compiled — nothing to play")
	end
	local mapIndex   = 1
	local currentMap = sectorMaps[mapIndex]
	local mapsByName = {}
	for i, m in ipairs(sectorMaps) do
		mapsByName[m.name] = i
	end
	-- The live SectorDocument backing currentMap — kept in lockstep by
	-- enterMap below (derived from map.name, not mapIndex, so it's correct
	-- regardless of whether the caller already updated mapIndex first).
	local currentDocument = mapDocuments[mapIndex]

	-- Map debug viewer parents to the ScreenGui (NOT the canvas) so the M key
	-- works over the native viewport while the canvas is hidden.
	local sectorViewer    = SectorMapViewer.new(screenGui)
	local sectorViewIndex = 0

	-- 4. Input. Mobile controls also live on the ScreenGui so touch buttons
	-- and the look/move areas stay usable while the canvas is hidden.
	local inputHandler   = InputHandler.new()
	local mobileControls = MobileControls.new(screenGui)
	inputHandler:SetMobileControls(mobileControls)

	-- 5. Player systems. FPController provides mouse/touch look (yaw + pitch)
	-- and collisionless fly movement; SectorMover owns walking physics. The
	-- entity/room stubs satisfy FPController's tile-era constructor.
	local look = FPController.new(
		{ SetPosition = function() end, SetDirection = function() end },
		{ IsWalkable = function() return true end },
		nil
	)
	local mover = SectorMover.new(currentMap)
	local spriteManager = SpriteManager.new(Sprites)
	-- The 2-D presentation lives on the canvas (visible in top-down mode).
	local topDown = SectorTopDown.new(canvas)
	-- commitDocumentEdit is assigned much later (once enterMap/buildWorld
	-- exist), but editOverlay needs to invoke it on every drag release from
	-- day one — the wrapper closure captures the local as an upvalue BY
	-- REFERENCE, so it correctly sees the real function once assigned below,
	-- unlike passing the (currently nil) local directly.
	local commitDocumentEdit
	-- Level editor's top-down camera/vector overlay (Studio-only mode; see
	-- IS_STUDIO). Harmless to always construct — it only ever shows/reacts
	-- to input once "editing" state's onEnter calls :Show(), which only
	-- happens when IS_STUDIO gated the state into existing at all.
	local editOverlay = SectorEditOverlay.new(canvas, topDown, function() commitDocumentEdit() end)
	-- Property panel for whatever editOverlay currently has selected (same
	-- deferred-upvalue reasoning as editOverlay's own onCommit above).
	local editPanel = SectorEditPanel.new(canvas, function() commitDocumentEdit() end)

	-- Dialogue lives on the ScreenGui so it renders over BOTH views (the canvas
	-- is hidden in first person). Constructed early; wired to the interaction
	-- handler after the UI section below.
	local dialogueBox = DialogueBox.new(screenGui)
	local interactionHandler  -- assigned after switchMap exists
	local transitioning = false

	-- [Z] prompt indicator, top-down only (the old game's affordance).
	local indicator = Instance.new("TextLabel")
	indicator.Size                   = UDim2.fromScale(32 / 960, 14 / 540)
	indicator.BackgroundTransparency = 1
	indicator.TextColor3             = Color3.fromRGB(255, 255, 255)
	indicator.Font                   = Enum.Font.Code
	indicator.TextSize               = 11
	indicator.Text                   = "[Z]"
	indicator.ZIndex                 = 45  -- above the darkness overlay (40)
	indicator.Visible                = false
	indicator.Parent                 = canvas

	local eyeZ = 0.5        -- camera height in TILE units (mover-driven in walk mode)
	local EYE_PX = 8        -- eye height above the feet, px
	local WALK_SPEED = 100  -- px/s in first person
	local WALK_SPEED_2D = 120  -- px/s in top-down (the old 2-D game's speed)
	local EDIT_PICK_MAX_DIST = 600  -- px (37.5 tiles); how far 3-D edit-mode picking reaches
	local flyMode = false   -- F toggles noclip flight (first person only)
	local jumpHeld = false  -- Space edge detection

	-- The framework's signature dual view: "topdown" (the 2-D game, canvas UI)
	-- <-> "fp" (the native 3-D world). One SectorMover drives both, so the
	-- G-key switch never moves the player.
	local viewMode = "topdown"  -- boots as a 2-D game, like the original
	local facing2d = "down"     -- cardinal facing in top-down; seeds FP yaw on switch

	local function dominantFacing(v: Vector2): string
		if math.abs(v.X) >= math.abs(v.Y) then
			return if v.X > 0 then "right" else "left"
		else
			return if v.Y > 0 then "down" else "up"
		end
	end

	-- Live-editable copy of the lighting defaults (kept as a table so future
	-- tuning UI — roadmap step 3 — can mutate it in place).
	local lightingCfg = {
		enabled      = LightingConfig.enabled,
		ambientLight = LightingConfig.ambientLight,
		playerLight  = LightingConfig.playerLight,
	}

	-- 6. Native world state.
	local worldFolder = nil
	local billboards  = nil
	local flashlight  = nil
	local savedLighting   = nil
	local savedCameraType = nil

	-- EditableMesh compiler with the wedge-blockout fallback: an API surprise
	-- degrades to untextured geometry instead of a black screen.
	local function buildWorld(map)
		local ok, result = pcall(SectorMeshBuilder.Build, map)
		local folder
		if ok then
			folder = result
		else
			warn("[TDFrame] EditableMesh build failed (wedge fallback): " .. tostring(result))
			folder = SectorWorldBuilder.Build(map)
		end
		-- Map-authored emitters as real lights, hovering 10 px over their
		-- sector's floor (works over either builder's geometry).
		if map.data.emitters then
			for _, e in ipairs(map.data.emitters) do
				local fz = map:GetHeightsAt(e.x, e.y) or 0
				local holder = Instance.new("Part")
				holder.Name         = "Emitter"
				holder.Size         = Vector3.new(0.1, 0.1, 0.1)
				holder.Transparency = 1
				holder.Anchored     = true
				holder.CanCollide   = false
				holder.CanQuery     = false
				holder.CanTouch     = false
				holder.CFrame = CFrame.new(SectorWorldBuilder.ToWorld(e.x, e.y, fz + 10))
				local light = Instance.new("PointLight")
				light.Range      = (e.radius or 6) * 4  -- tiles -> studs
				light.Brightness = (e.intensity or 1) * 2
				light.Color      = Color3.fromRGB(255, 220, 170)  -- warm torch tone
				light.Parent     = holder
				holder.Parent = folder
			end
		end
		return folder
	end

	-- Dim sun + short black fog (80 studs = the classic 20-tile fade) and a
	-- SpotLight flashlight shaped from the lighting config. Values save/restore
	-- around the playing state so the title/pause shell keeps normal lighting.
	local function applyNativeLighting()
		-- Master switch off = leave Roblox lighting untouched (bright world,
		-- no flashlight); restoreNativeLighting no-ops via the savedLighting guard.
		if lightingCfg.enabled == false then return end
		local L = game:GetService("Lighting")
		savedLighting = {
			Brightness = L.Brightness, OutdoorAmbient = L.OutdoorAmbient,
			Ambient = L.Ambient, FogColor = L.FogColor,
			FogStart = L.FogStart, FogEnd = L.FogEnd,
		}
		L.Brightness     = 0.2
		L.OutdoorAmbient = Color3.fromRGB(45, 45, 50)
		L.Ambient        = Color3.fromRGB(25, 25, 30)
		L.FogColor       = Color3.new(0, 0, 0)
		L.FogStart       = 0
		L.FogEnd         = 80

		local pl = lightingCfg.playerLight
		flashlight = Instance.new("Part")
		flashlight.Name         = "SectorFlashlight"
		flashlight.Size         = Vector3.new(0.1, 0.1, 0.1)
		flashlight.Transparency = 1
		flashlight.Anchored     = true
		flashlight.CanCollide   = false
		flashlight.CanQuery     = false
		flashlight.CanTouch     = false
		local spot = Instance.new("SpotLight")
		spot.Angle      = math.deg(((pl and pl.coneAngle) or math.rad(30)) + ((pl and pl.coneEdge) or 0)) * 2
		spot.Range      = ((pl and pl.radius) or 10) * 4
		spot.Brightness = 2
		spot.Parent     = flashlight
		flashlight.Parent = workspace
	end

	local function restoreNativeLighting()
		if savedLighting then
			local L = game:GetService("Lighting")
			for k, v in pairs(savedLighting) do
				(L :: any)[k] = v
			end
			savedLighting = nil
		end
		if flashlight then
			flashlight:Destroy()
			flashlight = nil
		end
	end

	-- Forward declarations for the map-switch helper (stateMachine is created
	-- below; enterMap is used by both the state and the N key).
	local stateMachine

	-- First-person presentation on/off: compiled world, atmosphere, scriptable
	-- camera, locked mouse, hidden canvas. The 2-D side needs none of this —
	-- it is just the canvas showing the topDown container. Guarded so the
	-- G switch, pause round-trips, and state exits compose safely.
	local fpActive = false
	local function enterFpView()
		if fpActive then return end
		fpActive = true
		topDown:Hide()
		if not worldFolder then
			worldFolder = buildWorld(currentMap)
		end
		if not billboards then
			billboards = SectorBillboards.new(currentMap)
		end
		applyNativeLighting()
		local cam = workspace.CurrentCamera
		savedCameraType = cam.CameraType
		cam.CameraType = Enum.CameraType.Scriptable
		UserInputService.MouseBehavior = Enum.MouseBehavior.LockCenter
		canvas.Visible = false
	end
	local function exitFpView()
		if not fpActive then return end
		fpActive = false
		UserInputService.MouseBehavior = Enum.MouseBehavior.Default
		restoreNativeLighting()
		workspace.CurrentCamera.CameraType = savedCameraType or Enum.CameraType.Custom
		canvas.Visible = true
	end

	-- 2-D lighting inputs: the live config plus the map's emitters (radius
	-- authored in tiles, the overlay works in px). Shared by enterMap and the
	-- edit-commit pipeline (Phase 7) — both need to re-derive this whenever
	-- the active map's compiled data changes.
	local function prepareEmitters(mapData)
		if not mapData.emitters then return nil end
		local prepared = {}
		for _, e in ipairs(mapData.emitters) do
			prepared[#prepared + 1] = {
				x = e.x, y = e.y,
				radiusPx  = (e.radius or 6) * 16,
				intensity = e.intensity or 1,
			}
		end
		return prepared
	end

	-- Loads `map` as the active world: physics, sprites, the 2-D raster, and —
	-- when the FP view is live — the compiled geometry and billboards.
	local function enterMap(map)
		currentMap = map
		currentDocument = mapDocuments[mapsByName[map.name]]
		mover = SectorMover.new(map)
		mover:Teleport(map.data.spawnX or 0, map.data.spawnY or 0)
		look:SetPosition(mover:GetPosition())
		look:SetAngle(map.data.spawnAngle or 0)
		eyeZ = mover:GetEyeZ() / 16
		spriteManager:LoadRoom(map.data)
		mover:SetColliders(spriteManager:GetColliders())
		topDown:LoadMap(map)
		topDown:SetLighting(lightingCfg, prepareEmitters(map.data))
		if worldFolder then
			worldFolder:Destroy()
			worldFolder = nil
		end
		if billboards then
			billboards:Destroy()
			billboards = nil
		end
		if fpActive then
			worldFolder = buildWorld(map)
			billboards  = SectorBillboards.new(map)
		end
		-- Announce the map as our "room" so the server groups us with players
		-- in the same map (rendered from step 5 on).
		if MP_ENABLED then
			remoteEntityManager:ClearAll()
			remotes.PlayerRoomChange:FireServer(map.name)
		end
		if interactionHandler then
			interactionHandler:SetRoom(map.data)
		end
		print("[TDFrame] map: " .. map.name)
	end

	-- Recompiles currentDocument and, only if that succeeds, rebuilds both
	-- views around the new map — the level editor's live-edit commit point
	-- (vertex drag release, property panel field commit, etc.). Wrapped in
	-- pcall: a transiently-invalid document (an open loop mid-drag, two
	-- sectors briefly overlapping) must fail SAFELY, leaving the last-good
	-- currentMap/worldFolder/topDown raster completely untouched — nothing
	-- here is reassigned until compile+validate has already succeeded,
	-- mirroring buildWorld's existing pcall-fallback philosophy. Unlike
	-- enterMap, this does NOT reset spawn/teleport the player, reload sprites,
	-- or reset MP room membership — only geometry/lighting actually needs to
	-- change on a routine edit; SectorMover's map reference has no setter, so
	-- it's recreated at the SAME position (not spawn) to stay valid against
	-- the new SectorMap instance.
	commitDocumentEdit = function()
		local ok, result = pcall(function()
			return SectorMap.new(currentDocument:Compile())
		end)
		if not ok then
			warn("[TDFrame] edit commit failed validation, keeping the last good map: " .. tostring(result))
			return
		end
		currentMap = result

		local px, py = mover:GetPosition()
		local pz = mover:GetZ()
		mover = SectorMover.new(currentMap)
		mover:Teleport(px, py, pz)
		mover:SetColliders(spriteManager:GetColliders())
		if interactionHandler then
			interactionHandler:SetRoom(currentMap.data)
		end

		topDown:LoadMap(currentMap)
		topDown:SetLighting(lightingCfg, prepareEmitters(currentMap.data))

		if fpActive then
			if worldFolder then
				worldFolder:Destroy()
			end
			worldFolder = buildWorld(currentMap)
		end
	end

	-- 7. UI: fade overlay, title screen, pause screen.
	local overlay = Instance.new("Frame")
	overlay.Size                   = UDim2.fromScale(1, 1)
	overlay.BackgroundColor3       = Color3.fromRGB(0, 0, 0)
	overlay.BackgroundTransparency = 1
	overlay.BorderSizePixel        = 0
	overlay.ZIndex                 = 100
	overlay.Parent                 = canvas
	local tweenInfo = TweenInfo.new(0.4, Enum.EasingStyle.Linear)

	local titleFrame = Instance.new("Frame")
	titleFrame.Size                   = UDim2.fromScale(1, 1)
	titleFrame.BackgroundColor3       = Color3.fromRGB(0, 0, 0)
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
	pauseLabel.Position               = UDim2.fromScale(0.5, 0.45)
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

	-- Level editor chrome (Studio-only mode, see IS_STUDIO above). Parented to
	-- screenGui, not canvas, so it stays visible/usable in both FP (canvas
	-- hidden) and top-down — same reasoning as SectorMapViewer/DialogueBox/
	-- MobileControls. Just a presence banner for now; the property panel and
	-- picking overlays land in later phases.
	local editorBanner = Instance.new("TextLabel")
	editorBanner.Size                   = UDim2.fromScale(0.3, 0.05)
	editorBanner.Position               = UDim2.fromScale(0.02, 0.02)
	editorBanner.BackgroundColor3       = Color3.fromRGB(20, 20, 25)
	editorBanner.BackgroundTransparency = 0.2
	editorBanner.BorderSizePixel        = 0
	editorBanner.TextColor3             = Color3.fromRGB(255, 210, 90)
	editorBanner.Font                   = Enum.Font.Code
	editorBanner.TextSize               = 14
	editorBanner.TextXAlignment          = Enum.TextXAlignment.Left
	editorBanner.Text                   = "  EDITING MODE — B to exit"
	editorBanner.ZIndex                 = 70
	editorBanner.Visible                = false
	editorBanner.Parent                 = screenGui

	-- 3-D editing selection feedback (Studio-only mode). Coarse by design: a
	-- SelectionBox around the whole per-texture mesh GROUP the hit belongs to
	-- (compiled geometry isn't addressable more precisely than that — see
	-- meshPartNameForHit below), an exact marker at the true hit point, and
	-- editorBanner's own text naming precisely what's targeted. Reused across
	-- frames rather than recreated (SelectionBox best practice — retarget
	-- Adornee, don't Instance.new per frame).
	local editSelectionBox = Instance.new("SelectionBox")
	editSelectionBox.Color3 = Color3.fromRGB(255, 210, 90)
	editSelectionBox.LineThickness = 0.05
	editSelectionBox.Parent = workspace

	local editMarker = Instance.new("Part")
	editMarker.Name = "EditMarker"
	editMarker.Shape = Enum.PartType.Ball
	editMarker.Size = Vector3.new(1, 1, 1)
	editMarker.Anchored = true
	editMarker.CanCollide = false
	editMarker.CanQuery = false
	editMarker.CanTouch = false
	editMarker.CastShadow = false
	editMarker.Color = Color3.fromRGB(255, 210, 90)
	editMarker.Material = Enum.Material.Neon
	editMarker.Transparency = 1  -- hidden until a pick lands
	editMarker.Parent = workspace

	-- Coarse mesh-group lookup for a SectorPicking3D hit: SectorMeshBuilder
	-- names each compiled Part "SectorMesh_<texture>" (grouped by texture+
	-- light — see its own header note), so two different light levels
	-- sharing a texture can collide on this name; FindFirstChild then picks
	-- whichever comes first. Accepted imprecision for the v1 coarse
	-- highlight (see the plan's Phase 6 tradeoff) — exact per-face selection
	-- needs mesh un-batching, deferred to the future Phase 9.
	local function meshPartNameForHit(map, hit)
		local tex
		if hit.kind == "floor" then
			tex = map.sectors[hit.sectorIndex].floorTex
		elseif hit.kind == "ceiling" then
			tex = map.sectors[hit.sectorIndex].ceilTex
		else
			local L = map.lines[hit.linedefIndex]
			local sd = map.sidedefs[L.front]
			tex = sd.midTex or sd.lowerTex or sd.upperTex
		end
		return "SectorMesh_" .. (tex or "untextured")
	end

	-- 8. Interaction: the tile-era handler works on sector maps unchanged (its
	-- "one tile ahead" checks are plain pixel math; map.data carries the same
	-- interactables/exits shapes). It binds Z/Return/E itself. Adapters bridge
	-- its entity/controller expectations to the mover and the 2-D facing;
	-- entering FP swaps the facing provider to the look controller (old pattern).
	local function switchMap(exit)
		if transitioning then return end
		local idx = mapsByName[exit.targetMap]
		if not idx then
			warn("[TDFrame] exit targets unknown map: " .. tostring(exit.targetMap))
			return
		end
		transitioning = true
		TweenService:Create(overlay, tweenInfo, { BackgroundTransparency = 0 }):Play()
		task.delay(0.4, function()
			mapIndex = idx
			enterMap(sectorMaps[idx])
			-- The exit chooses where you arrive; enterMap spawned at the map
			-- default, so re-place onto the exit's landing point.
			if exit.spawnX then
				mover:Teleport(exit.spawnX, exit.spawnY or 0)
				look:SetPosition(mover:GetPosition())
				eyeZ = mover:GetEyeZ() / 16
			end
			TweenService:Create(overlay, tweenInfo, { BackgroundTransparency = 1 }):Play()
			task.delay(0.4, function()
				transitioning = false
			end)
		end)
	end

	interactionHandler = InteractionHandler.new(
		{ GetPosition = function() return mover:GetPosition() end },
		{ GetFacing = function() return facing2d end },
		currentMap.data,
		dialogueBox,
		switchMap
	)
	interactionHandler:SetSpriteManager(spriteManager)

	-- 9. States.
	stateMachine = GameStateMachine.new()

	if MP_ENABLED then
		remotes.ForceStateTransition.OnClientEvent:Connect(function(stateName, data)
			stateMachine:Enter(stateName, data)
		end)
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
		onEnter = function()
			if viewMode == "fp" then
				enterFpView()
			else
				topDown:Show()
			end
		end,
		onExit = function()
			exitFpView()
			-- The compiled world is torn down on exit and rebuilt on re-entry;
			-- mesh compiles are fast enough that pause round-trips are fine.
			-- Pausing from top-down leaves the topDown container visible, so the
			-- pause overlay sits on the 2-D world (like the old game); pausing
			-- from FP shows it over a blank canvas instead — accepted jank.
			if worldFolder then
				worldFolder:Destroy()
				worldFolder = nil
			end
			if billboards then
				billboards:Destroy()
				billboards = nil
			end
		end,
		onUpdate = function(dt)
			if transitioning then return end
			-- Mobile buttons: P pause, Z interact (keyboard Z/Return/E are
			-- bound inside InteractionHandler itself).
			if mobileControls:GetButtonPressed("P") then
				stateMachine:Enter("paused")
				return
			end
			if mobileControls:GetButtonPressed("Z") then
				interactionHandler:_onPressed()
			end
			dialogueBox:Update(dt)
			local dialogueActive = dialogueBox:IsActive()

			-- ============ top-down (2-D) branch ============
			if viewMode == "topdown" then
				-- Dialogue freezes movement (idle sprite), old-game behavior.
				local v = if dialogueActive then Vector2.zero else inputHandler:GetMoveVector()
				local moving = v ~= Vector2.zero
				if moving then
					if v.Magnitude > 1 then
						v = v.Unit  -- diagonal speed parity, old 2-D behavior
					end
					facing2d = dominantFacing(v)
				end
				mover:Move(dt, v.X * WALK_SPEED_2D, v.Y * WALK_SPEED_2D, false)
				local px, py = mover:GetPosition()
				spriteManager:Update(dt, px, py)
				local states2d = spriteManager:GetSpriteStates()
				if MP_ENABLED then
					states2d = combineStates(states2d, remoteEntityManager:GetStates())
				end
				topDown:Update(dt, px, py, facing2d, moving, states2d)
				-- [Z] prompt over the player when something is in reach
				-- (GetNearbyInteractable returns nil while dialogue is open).
				local nearby = interactionHandler:GetNearbyInteractable()
				if nearby then
					local camX, camY, zoom = topDown:GetCamera()
					indicator.Position = UDim2.fromScale(
						((px - camX - 16) * zoom) / 960,
						((py - camY - 36) * zoom) / 540
					)
					indicator.Visible = true
				else
					indicator.Visible = false
				end
				if MP_ENABLED then
					remoteEntityManager:Update(dt)
					maybeSendPosition(dt, px, py, facing2d, moving)
				end
				return
			end

			-- ============ first-person (3-D) branch ============
			indicator.Visible = false
			local spaceDown = UserInputService:IsKeyDown(Enum.KeyCode.Space)
			if dialogueActive then
				-- Dialogue freezes look and movement; the frame below still
				-- drives the camera/flashlight/billboards from current state.
			elseif flyMode then
				-- Noclip flight: Space up, LeftShift down, collisionless
				-- planar movement via FPController.
				local fly = 0
				if spaceDown then fly += 1 end
				if UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) then fly -= 1 end
				eyeZ += fly * 4 * dt  -- tiles/second
				look:Step(dt, inputHandler)
			else
				-- Walk: FPController looks, SectorMover moves (slide collision,
				-- auto-step, gravity; Space jumps on the press edge).
				look:UpdateLook(inputHandler)
				local v = inputHandler:GetMoveVector()
				local yaw = look:GetAngle()
				local fwd = -v.Y
				local velX = (math.cos(yaw) * fwd - math.sin(yaw) * v.X) * WALK_SPEED
				local velY = (math.sin(yaw) * fwd + math.cos(yaw) * v.X) * WALK_SPEED
				mover:Move(dt, velX, velY, spaceDown and not jumpHeld)
				local mx, my = mover:GetPosition()
				look:SetPosition(mx, my)
				eyeZ = mover:GetEyeZ() / 16
			end
			jumpHeld = spaceDown

			local px, py = look:GetPosition()
			local angle  = look:GetAngle()
			local pitch  = look:GetPitchOffset()

			-- Camera: true pitch (the offset is tan(pitchAngle) * 270 from the
			-- shear era — inverted back to an angle for the 3-D camera).
			local pitchRad = math.atan(pitch / 270)
			local cp = math.cos(pitchRad)
			local dir = Vector3.new(
				math.cos(angle) * cp,
				-math.sin(pitchRad),
				math.sin(angle) * cp
			)
			local pos = SectorWorldBuilder.ToWorld(px, py, eyeZ * 16)
			local camCF = CFrame.lookAt(pos, pos + dir)
			workspace.CurrentCamera.CFrame = camCF
			if flashlight then
				flashlight.CFrame = camCF
			end

			-- Sprites: animation + view-angle frame resolution, then billboards.
			-- Remote players fold in here too — resolveViewAngles gives them
			-- Doom-style rotation frames (front/side/back by viewing angle).
			spriteManager:Update(dt, px, py)
			if billboards then
				local statesFp = spriteManager:GetSpriteStates()
				if MP_ENABLED then
					statesFp = combineStates(statesFp, remoteEntityManager:GetStates())
				end
				billboards:Update(resolveViewAngles(statesFp, px, py))
			end

			-- Multiplayer: track remotes and broadcast our position.
			if MP_ENABLED then
				remoteEntityManager:Update(dt)
				local moving = inputHandler:GetMoveVector() ~= Vector2.zero
				maybeSendPosition(dt, px, py, look:GetFacing(), moving)
			end
		end,
	})

	stateMachine:Register("paused", {
		onEnter = function()
			pauseFrame.Visible = true
		end,
		onExit = function()
			pauseFrame.Visible = false
		end,
		onUpdate = function()
			if mobileControls:GetButtonPressed("P") then
				stateMachine:Enter("playing")
			end
		end,
	})

	-- Level editor: entered/exited exactly like "playing" <-> "paused" today
	-- (GameStateMachine always fires the old state's onExit before the new
	-- state's onEnter, so this is a full world teardown/rebuild round-trip,
	-- same cost as a pause toggle — already established as fast enough).
	-- onEnter mirrors "playing"'s view setup so editing picks up whichever
	-- view (topdown/fp) was active; onUpdate is a placeholder until picking/
	-- camera-override land in later phases. Registered only in Studio — see
	-- IS_STUDIO's note on why the B keybind below ALSO needs its own gate.
	if IS_STUDIO then
		stateMachine:Register("editing", {
			onEnter = function()
				if viewMode == "fp" then
					-- Editing always free-flies in FP — walk physics don't
					-- make sense while placing/moving geometry.
					flyMode = true
					enterFpView()
				else
					-- editOverlay owns the whole top-down editing view now
					-- (own black background + grid, no dependency on the
					-- gameplay raster — see its header note on why layering
					-- on top of topDown never actually worked), so the normal
					-- raster is hidden rather than shown.
					topDown:Hide()
				end
				editorBanner.Visible = true
				editorBanner.Text = "  EDITING MODE — B to exit"  -- clear any stale pick text from a prior FP session
				editOverlay:Show(currentDocument)
				editPanel:SetDocument(currentDocument)
			end,
			onExit = function()
				if viewMode == "fp" and flyMode then
					-- Ground the mover under the flight position, same
					-- flight-to-walk handoff the F/G handlers already use —
					-- flying is an editing-only affordance, not something
					-- that should persist back into normal play.
					flyMode = false
					local px, py = look:GetPosition()
					mover:Teleport(px, py, eyeZ * 16 - EYE_PX)
				end
				exitFpView()
				if worldFolder then
					worldFolder:Destroy()
					worldFolder = nil
				end
				if billboards then
					billboards:Destroy()
					billboards = nil
				end
				editorBanner.Visible = false
				editOverlay:Hide()
				editPanel:Update(nil)
				editSelectionBox.Adornee = nil
				editMarker.Transparency = 1
			end,
			onUpdate = function(dt)
				editOverlay:Update(dt, mover:GetPosition())

				if viewMode ~= "fp" then
					editPanel:Update(editOverlay:GetSelection())
					editSelectionBox.Adornee = nil
					editMarker.Transparency = 1
					return
				end
				editPanel:Update(nil)  -- panel edits 2-D-addressable entities only; hidden in FP (see its own header note)

				-- Free-fly navigation: same yaw/pitch + WASD-plane + Space/
				-- Shift up-down as the F-key noclip flight in "playing" — no
				-- walk-mode branch here, editing is always flying.
				local spaceDown = UserInputService:IsKeyDown(Enum.KeyCode.Space)
				local fly = 0
				if spaceDown then fly += 1 end
				if UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) then fly -= 1 end
				eyeZ += fly * 4 * dt
				look:Step(dt, inputHandler)

				local px, py = look:GetPosition()
				local angle  = look:GetAngle()
				local pitch  = look:GetPitchOffset()
				local pitchRad = math.atan(pitch / 270)
				local cp = math.cos(pitchRad)
				local dir = Vector3.new(math.cos(angle) * cp, -math.sin(pitchRad), math.sin(angle) * cp)
				local pos = SectorWorldBuilder.ToWorld(px, py, eyeZ * 16)
				workspace.CurrentCamera.CFrame = CFrame.lookAt(pos, pos + dir)

				-- Picking: same ray, in MAP-space (dir's axes permuted back —
				-- see SectorPicking3D's header on why this matches the world
				-- dir above component-for-component).
				local hit = SectorPicking3D.Cast(currentMap, px, py, eyeZ * 16, dir.X, dir.Z, dir.Y, EDIT_PICK_MAX_DIST)
				if hit then
					local part = worldFolder and worldFolder:FindFirstChild(meshPartNameForHit(currentMap, hit))
					editSelectionBox.Adornee = part
					editMarker.Transparency = 0
					editMarker.CFrame = CFrame.new(SectorWorldBuilder.ToWorld(hit.x, hit.y, hit.z))
					local what = if hit.kind == "wall"
						then string.format("wall (linedef %d)", hit.linedefIndex)
						else string.format("sector %d · %s", hit.sectorIndex, hit.kind)
					editorBanner.Text = string.format("  EDITING MODE — %s — B to exit", what)
				else
					editSelectionBox.Adornee = nil
					editMarker.Transparency = 1
					editorBanner.Text = "  EDITING MODE — B to exit"
				end
			end,
		})
	end

	-- 9. Boot flow + keybinds.
	playButton.Activated:Connect(function()
		if stateMachine:GetCurrent() ~= "title" then return end
		TweenService:Create(overlay, tweenInfo, { BackgroundTransparency = 0 }):Play()
		task.delay(0.4, function()
			enterMap(sectorMaps[mapIndex])
			stateMachine:Enter("playing")
			TweenService:Create(overlay, tweenInfo, { BackgroundTransparency = 1 }):Play()
		end)
	end)

	UserInputService.InputBegan:Connect(function(input, gp)
		if gp then return end
		local cur = stateMachine:GetCurrent()
		if input.KeyCode == Enum.KeyCode.Q then
			if cur == "playing" then
				stateMachine:Enter("paused")
			elseif cur == "paused" then
				stateMachine:Enter("playing")
			end
		elseif input.KeyCode == Enum.KeyCode.B and IS_STUDIO then
			-- Level editor toggle (Studio-only; see IS_STUDIO). B, not Tab —
			-- Tab is Roblox's own default leaderboard-toggle keybind at the
			-- client level and fires regardless of what this handler does,
			-- so it can never be repurposed for something else. Bare
			-- state-name check, not IS_STUDIO here too — "editing" was never
			-- registered outside Studio, so this branch itself already can't
			-- fire there (the `and IS_STUDIO` above is what guarantees that).
			if cur == "playing" then
				stateMachine:Enter("editing")
			elseif cur == "editing" then
				stateMachine:Enter("playing")
			end
		elseif input.KeyCode == Enum.KeyCode.G then
			-- THE framework switch: 2-D top-down <-> first person, in place.
			-- One mover drives both views, so only facing needs translating.
			if cur == "playing" or cur == "editing" then
				if viewMode == "topdown" then
					viewMode = "fp"
					look:SetPosition(mover:GetPosition())
					look:SetFacingFromString(facing2d)
					eyeZ = mover:GetEyeZ() / 16
					-- Editing always free-flies in FP (there's nothing to walk
					-- on while placing/moving geometry); normal play starts
					-- walking, as before.
					flyMode = cur == "editing"
					interactionHandler:SetFacingProvider(look)
					enterFpView()
				else
					viewMode = "topdown"
					facing2d = look:GetFacing()
					interactionHandler:SetFacingProvider(nil)
					if flyMode then
						-- Ground the mover under the flight position first.
						flyMode = false
						local px, py = look:GetPosition()
						mover:Teleport(px, py, eyeZ * 16 - EYE_PX)
					end
					exitFpView()
					topDown:Show()
				end
			end
		elseif input.KeyCode == Enum.KeyCode.N then
			-- Debug: cycle through the compiled maps in place.
			if cur == "playing" and #sectorMaps > 1 then
				mapIndex = mapIndex % #sectorMaps + 1
				enterMap(sectorMaps[mapIndex])
			end
		elseif input.KeyCode == Enum.KeyCode.F then
			-- Debug (first person only): walk <-> noclip flight. Dropping out
			-- of flight hands the position/height to the mover, which falls.
			if cur == "playing" and viewMode == "fp" then
				flyMode = not flyMode
				if not flyMode then
					local px, py = look:GetPosition()
					mover:Teleport(px, py, eyeZ * 16 - EYE_PX)
				end
				print("[TDFrame] movement: " .. (if flyMode then "fly" else "walk"))
			end
		elseif input.KeyCode == Enum.KeyCode.M then
			-- Debug: cycle the sector-map viewer overlay, then hide.
			if cur == "playing" or cur == "paused" then
				sectorViewIndex += 1
				if sectorViewIndex > #sectorMaps then
					sectorViewIndex = 0
					sectorViewer:Hide()
				else
					sectorViewer:ShowMap(sectorMaps[sectorViewIndex])
				end
			end
		end
	end)

	stateMachine:Enter("title")

	-- Single game loop: all per-frame logic routes through the active state.
	RunService.Heartbeat:Connect(function(dt: number)
		Profiler.Begin("frame")
		stateMachine:Update(dt)
		Profiler.End("frame")
		Profiler.FrameEnd()
	end)
end

return GameManager
