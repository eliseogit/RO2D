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
local RunService            = game:GetService("RunService")
local TweenService          = game:GetService("TweenService")
local UserInputService      = game:GetService("UserInputService")
local ContextActionService  = game:GetService("ContextActionService")
local RS                    = game:GetService("ReplicatedStorage")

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
local SectorEditPicking2D = require(TDFrame.Core.SectorEditPicking2D) -- Don't pmo.
local SectorEditDefaults = require(TDFrame.Core.SectorEditDefaults)
local SectorPicking3D    = require(TDFrame.Core.SectorPicking3D)
local SectorEditPanel    = require(TDFrame.Core.SectorEditPanel)
local SectorTilePalette  = require(TDFrame.Core.SectorTilePalette)
local SectorMinimap      = require(TDFrame.Core.SectorMinimap)
local DialogueBox        = require(TDFrame.Core.DialogueBox)
local InteractionHandler = require(TDFrame.Core.InteractionHandler)
local AudioManager       = require(TDFrame.Core.AudioManager)
local CameraDirector     = require(TDFrame.Core.CameraDirector)
local CameraCues         = require(TDFrame.Core.CameraCues)
local Sprites            = require(TDFrame.Config.Sprites)
local Sounds             = require(TDFrame.Config.Sounds)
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
local SchoolMap      = require(TDFrame.World.SchoolMap)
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
	-- B keybind that enters it. The keybind gate is defence in depth, not the
	-- safety net it once was: GameStateMachine:Enter() used to set _current
	-- even for an unregistered name, which silently froze onUpdate forever if
	-- B fired in a live game. Enter() now validates the destination before
	-- exiting the current state and returns false instead (2026-08-08), so an
	-- ungated B would warn and keep playing rather than wedge the client. The
	-- gate stays because the editor should be structurally absent from a
	-- published game, not merely unreachable.
	local IS_STUDIO = RunService:IsStudio()

	-- This engine never wants Roblox's default third-person camera behavior
	-- in ANY state — 2-D top-down doesn't touch workspace.CurrentCamera at
	-- all (it's a UI overlay), and FP already drives the camera directly
	-- every frame. Scriptable from the very start (not just during FP,
	-- which enterFpView/exitFpView already toggle) so the default
	-- PlayerModule/CameraModule steps back entirely, including its default
	-- keyboard bindings — confirmed via Roblox's own default control scheme
	-- that "I"/"O" are the stock camera zoom-in/zoom-out keys, which is
	-- exactly why level-editor object/interactable placement on those two
	-- keys went nowhere: the default camera script was consuming them
	-- while CameraType was still the default Custom (only ever flipped to
	-- Scriptable during FP, never during 2-D top-down editing/playing).
	workspace.CurrentCamera.CameraType = Enum.CameraType.Scriptable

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
	for _, mapData in ipairs({ SectorFlat, SectorStep, SectorGauntlet, SchoolMap }) do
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
	-- Radius-in-tiles -> world-px-prepared camera cues for the current map
	-- (see prepareCues below) — re-derived on every enterMap/commitDocumentEdit,
	-- read every frame by both "playing" onUpdate branches.
	local currentCues = nil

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
	-- Spatial audio: persistent, view-independent (its own workspace folder,
	-- NOT worldFolder — see AudioManager's header). Constructed once here and
	-- never torn down across state/view/map changes; enterMap and
	-- commitDocumentEdit re-point it at the current map via LoadRoom.
	local audio = AudioManager.new(Sounds, Sprites)
	-- Scripted camera control (CameraDirector): one instance, shared by both
	-- views, since the "playing" state's topdown/fp onUpdate branches are
	-- mutually exclusive per frame. camCuesInside tracks which camcue (by
	-- _docId, nil = none) the player is currently standing inside, and
	-- camCueElapsed how long they've been there — both reset on every map
	-- switch alongside cameraDirector:Reset() (see enterMap).
	local cameraDirector = CameraDirector.new()
	-- camCueActive is the same cue's PREPARED record (nil once released, even
	-- during the Follow() release blend — see updateCameraCues below for why).
	local camCuesInside, camCueActive, camCueElapsed = nil, nil, 0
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
	local editPanel = SectorEditPanel.new(screenGui, function() commitDocumentEdit() end)
	-- Tileset chooser for Surface Paint mode. Same "harmless to always
	-- construct" reasoning as editOverlay: it stays hidden until the editor's
	-- Y toggle opens it, and the editor itself only exists under IS_STUDIO.
	-- Wired to the overlay in BOTH directions — the palette pushes the picked
	-- tile down, and the overlay's eyedropper pushes a discovered tile back up
	-- so the highlight follows what you just sampled.
	local tilePalette = SectorTilePalette.new(screenGui)
	tilePalette:SetPickCallback(function(setName, tileKey)
		editOverlay:SetPaintTile(setName, tileKey)
	end)
	editOverlay:SetEyedropCallback(function(setName, tileKey)
		tilePalette:SetSelection(setName, tileKey)
	end)
	-- Layer switch, same one-owner discipline: the overlay holds the brush's
	-- layer, the palette only shows it. Both the button and the L keybind route
	-- through this one function so they can't disagree about the cycle order.
	local function cyclePaintLayer()
		tilePalette:SetLayer(editOverlay:CyclePaintLayer())
	end
	tilePalette:SetLayerCallback(cyclePaintLayer)
	-- Clip toggle, same shape. `not` because the overlay stores "unclipped"
	-- (the exception) while the button reads "Clip" (the normal state).
	local function togglePaintClip()
		tilePalette:SetClip(not editOverlay:TogglePaintUnclipped())
	end
	tilePalette:SetClipCallback(togglePaintClip)
	-- Always-on-during-play HUD minimap (not Studio-gated — distinct from the
	-- full-screen editor view). screenGui-parented so it survives
	-- canvas.Visible=false in FP, same reasoning as editPanel above.
	local minimap = SectorMinimap.new(screenGui)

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
	local minimapVisible = true   -- T toggles the HUD minimap (playing state only)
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
	-- Every key is listed explicitly rather than cloned, so it is obvious what
	-- the runtime actually reads. Forgetting one is silent: the field simply
	-- resolves to nil and its consumer falls back to a built-in default, which
	-- is exactly how `native` came to have no effect on its first outing.
	local lightingCfg = {
		enabled       = LightingConfig.enabled,
		ambientLight  = LightingConfig.ambientLight,
		playerLight   = LightingConfig.playerLight,
		native        = LightingConfig.native,        -- FP Roblox Lighting values
		sectorShading = LightingConfig.sectorShading,  -- shared 2-D/3-D floor shade ramp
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
		local ok, result = pcall(SectorMeshBuilder.Build, map, lightingCfg)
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
		-- Every value comes from Config/LightingConfig.native, scaled by the
		-- ambientLight master dimmer. These used to be hardcoded here, which is
		-- why raising ambientLight or the sector shade ramp brightened the 2-D
		-- view and left first person exactly as dark as before.
		--
		-- ambientLight scales BRIGHTNESS and the two ambient colours only — not
		-- fog, whose distance is a spatial/art decision rather than an intensity
		-- one, and would read as the world shrinking rather than dimming.
		local nat = lightingCfg.native or {}
		local amb = lightingCfg.ambientLight or 1
		local function dim(c: Color3): Color3
			return Color3.new(c.R * amb, c.G * amb, c.B * amb)
		end
		L.Brightness     = (nat.brightness or 2) * amb
		L.OutdoorAmbient = dim(nat.outdoorAmbient or Color3.fromRGB(140, 140, 150))
		L.Ambient        = dim(nat.ambient or Color3.fromRGB(120, 120, 128))
		L.FogColor       = nat.fogColor or Color3.fromRGB(0, 0, 0)
		L.FogStart       = nat.fogStart or 0
		L.FogEnd         = nat.fogEnd or 400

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

	-- Camera cues (radius authored in tiles, CameraCues.Evaluate works in px)
	-- — same shape/reasoning as prepareEmitters above. _docId doubles as the
	-- CameraCues.Evaluate `insideId`/`entered/exitedCue._docId` identity.
	local function prepareCues(mapData)
		if not mapData.camcues then return nil end
		local prepared = {}
		for _, c in ipairs(mapData.camcues) do
			prepared[#prepared + 1] = {
				x = c.x, y = c.y, radiusPx = (c.radius or 4) * 16,
				targetX = c.targetX or c.x, targetY = c.targetY or c.y,
				duration = c.duration or 1, zoom = c.zoom,
				holdSeconds = c.holdSeconds or 0, returnDuration = c.returnDuration or 0.6,
				freezePlayer = c.freezePlayer ~= false,
				_docId = c._docId,
			}
		end
		return prepared
	end

	-- Evaluates camera cues against the caller's own position source (2-D:
	-- mover; FP: look — they can diverge during noclip fly, so each branch
	-- passes its own, mirroring how audio:Update already sources position
	-- per-branch). Owns the imperative dt/hold-timer bookkeeping the pure
	-- CameraCues module deliberately doesn't (same split as SectorAcoustics).
	--
	-- camCueActive is cleared to nil the INSTANT Follow() is called (entry or
	-- exit or hold-timeout alike) — not once the release blend finishes —
	-- because that's the exact moment freezePlayer's suspension of
	-- movement/look must end too (see the "playing" onUpdate branches below).
	-- Only lookAt is conditioned on freezePlayer here: a non-freezing cue
	-- still pans the camera (opts.zoom/position), it just never asks
	-- CameraDirector for a lookAt target, so FP's mouse-driven look is never
	-- fought — see the module header comment on CameraDirector for why.
	local function updateCameraCues(dt, px, py)
		if not currentCues then return end
		local newInside, entered, exited = CameraCues.Evaluate(currentCues, px, py, camCuesInside)
		camCuesInside = newInside
		if entered then
			camCueActive = entered
			camCueElapsed = 0
			local opts = { zoom = entered.zoom }
			if entered.freezePlayer then
				opts.lookAtX, opts.lookAtY = entered.targetX, entered.targetY
			end
			cameraDirector:PanTo(entered.targetX, entered.targetY, entered.duration, opts)
		end
		if exited and camCueActive and exited._docId == camCueActive._docId then
			cameraDirector:Follow(exited.returnDuration)
			camCueActive = nil
		end
		if camCueActive then
			camCueElapsed += dt
			if CameraCues.ShouldRelease(camCueActive, camCueElapsed) then
				cameraDirector:Follow(camCueActive.returnDuration)
				camCueActive = nil
			end
		end
	end

	-- Loads `map` as the active world: physics, sprites, the 2-D raster, and —
	-- when the FP view is live — the compiled geometry and billboards.
	-- Resolves a spawn point, recovering from one that landed in the void (an
	-- authored spawn the map's geometry later grew over — see SectorGauntlet,
	-- 2026-08-08). Loud on purpose: the snap keeps the player playable, but the
	-- map data is still wrong and someone has to fix it.
	--
	-- Applied ONLY at the two spawn sites (here and switchMap), never inside
	-- SectorMover:Teleport — commitDocumentEdit teleports to the player's
	-- CURRENT position, and an FP-editing fly camera is legitimately in the
	-- void, so snapping there would yank the author across the map mid-edit.
	local function resolveSpawn(map, sx, sy, label)
		if map:GetSectorAt(sx, sy) then
			return sx, sy
		end
		local nx, ny = map:NearestSectorPoint(sx, sy)
		if not nx then
			warn(string.format(
				"[TDFrame] %s spawn (%s, %s) on %s is in the void and no sector is near it",
				label, tostring(sx), tostring(sy), map.name))
			return sx, sy
		end
		warn(string.format(
			"[TDFrame] %s spawn (%s, %s) on %s is in the void — snapped to (%d, %d). Fix the map.",
			label, tostring(sx), tostring(sy), map.name, nx, ny))
		return nx, ny
	end

	local function enterMap(map)
		currentMap = map
		currentDocument = mapDocuments[mapsByName[map.name]]
		mover = SectorMover.new(map)
		mover:Teleport(resolveSpawn(map, map.data.spawnX or 0, map.data.spawnY or 0, "map"))
		look:SetPosition(mover:GetPosition())
		look:SetAngle(map.data.spawnAngle or 0)
		eyeZ = mover:GetEyeZ() / 16
		spriteManager:LoadRoom(map.data)
		mover:SetColliders(spriteManager:GetColliders())
		topDown:LoadMap(map)
		topDown:SetLighting(lightingCfg, prepareEmitters(map.data))
		currentCues = prepareCues(map.data)
		-- A mid-pan/frozen override never carries into a freshly loaded map's
		-- coordinate space (see CameraDirector:Reset's own doc comment).
		cameraDirector:Reset()
		camCuesInside, camCueActive, camCueElapsed = nil, nil, 0
		minimap:LoadMap(map)
		audio:LoadRoom(map)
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
		-- Reload sprite instances from the recompiled document — spriteManager
		-- otherwise still holds whatever objects existed at the last
		-- enterMap/buildWorld, so a freshly-created object (level editor)
		-- never reaches SpriteManager:GetSpriteStates() and stays invisible in
		-- both the 2-D top-down and FP billboard renderers, which both read
		-- from this same spriteManager every frame.
		spriteManager:LoadRoom(currentMap.data)
		mover:SetColliders(spriteManager:GetColliders())
		if interactionHandler then
			interactionHandler:SetRoom(currentMap.data)
		end

		topDown:LoadMap(currentMap)
		topDown:SetLighting(lightingCfg, prepareEmitters(currentMap.data))
		currentCues = prepareCues(currentMap.data)
		minimap:LoadMap(currentMap)
		-- Diff-based inside LoadRoom: an edit that didn't touch a given sound
		-- source updates it in place without restarting its loop, so
		-- commit-heavy editing (vertex drag) never stutters the audio.
		audio:LoadRoom(currentMap)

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
	titleLabel.Text                   = "RO2D: DEMO"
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

	-- Always-visible keybind legend (per explicit user request — "somewhere
	-- that shows what the keys do", not just code comments). Static text, no
	-- per-frame updates needed; shown/hidden alongside editorBanner's own
	-- Visible lifecycle in "editing"'s onEnter/onExit, positioned below it so
	-- the two never overlap.
	local editorKeyLegend = Instance.new("TextLabel")
	editorKeyLegend.Size                   = UDim2.fromScale(0.22, 0.44)
	editorKeyLegend.Position               = UDim2.fromScale(0.02, 0.08)
	editorKeyLegend.BackgroundColor3       = Color3.fromRGB(20, 20, 25)
	editorKeyLegend.BackgroundTransparency = 0.2
	editorKeyLegend.BorderSizePixel        = 0
	editorKeyLegend.TextColor3             = Color3.fromRGB(220, 220, 220)
	editorKeyLegend.Font                   = Enum.Font.Code
	editorKeyLegend.TextSize               = 12
	editorKeyLegend.TextXAlignment         = Enum.TextXAlignment.Left
	editorKeyLegend.TextYAlignment         = Enum.TextYAlignment.Top
	editorKeyLegend.Text                   = table.concat({
		"  B: exit editor   G: swap view",
		"  K: unlock mouse (FP)",
		"  X: export map    T: minimap",
		"  M: map viewer",
		"  -- create/edit --",
		"  V: draw sector (U cancel/Bksp undo)",
		"  H: draw hole/pillar (U cancel/Bksp undo)",
		"  R: draw room — paired hole,",
		"     independently editable (pits/short walls)",
		"  1: object      2: emitter",
		"  3: interactable  4: exit",
		"  5: decal (floor/wall)  6: sound",
		"  7: camera cue",
		"  J: split selected edge",
		"  Shift+click: multi-select",
		"    (click+drag any selected item to move all)",
		"  C: copy selected   P: paste at cursor",
		"  Delete: delete selected",
		"  -- surface paint (both views) --",
		"  Y: toggle paint (palette on right)",
		"  L: layer — floor / ceiling / wall / floor bg",
		"     floor bg: tile behind an existing floor tile's",
		"     own transparent margin (needs one there first)",
		"  Shift+L: clip to sector on/off",
		"     off = draw past edges + over void (2-D)",
		"     2-D: click/drag (floor + ceiling)",
		"     FP:  hold click, aim at that surface",
		"     walls are FP-only",
		"     Shift: erase   Alt: eyedrop",
	}, "\n")
	editorKeyLegend.ZIndex                 = 70
	editorKeyLegend.Visible                = false
	editorKeyLegend.Parent                 = screenGui

	-- Grid-snap control (per explicit user request — "allow me to snap to
	-- grid with the tiles and allow me to change it such that if I set it to
	-- 0 then there should be no grid snapping"). A single TextBox, same
	-- commit-on-FocusLost convention as SectorEditPanel's own field rows (see
	-- its header note on why: typing "16" would otherwise recompile/rebuild
	-- on every keystroke). The actual snap value lives on editOverlay
	-- (SetGridSize/GetGridSize) — this is just its screenGui-parented
	-- control, positioned right below the key legend.
	local gridControl = Instance.new("Frame")
	gridControl.Name                   = "GridControl"
	gridControl.Size                   = UDim2.fromScale(0.22, 0.04)
	gridControl.Position               = UDim2.fromScale(0.02, 0.55)
	gridControl.BackgroundColor3       = Color3.fromRGB(20, 20, 25)
	gridControl.BackgroundTransparency = 0.2
	gridControl.BorderSizePixel        = 0
	gridControl.ZIndex                 = 70
	gridControl.Visible                = false
	gridControl.Parent                 = screenGui

	local gridLabel = Instance.new("TextLabel")
	gridLabel.Size                   = UDim2.fromScale(0.55, 1)
	gridLabel.Position               = UDim2.fromScale(0, 0)
	gridLabel.BackgroundTransparency = 1
	gridLabel.TextColor3             = Color3.fromRGB(220, 220, 220)
	gridLabel.Font                   = Enum.Font.Code
	gridLabel.TextSize               = 12
	gridLabel.TextXAlignment         = Enum.TextXAlignment.Left
	gridLabel.Text                   = "  Grid (0=off):"
	gridLabel.ZIndex                 = 70
	gridLabel.Parent                 = gridControl

	local gridBox = Instance.new("TextBox")
	gridBox.Size                   = UDim2.fromScale(0.4, 0.8)
	gridBox.Position               = UDim2.fromScale(0.57, 0.1)
	gridBox.BackgroundColor3       = Color3.fromRGB(35, 35, 40)
	gridBox.BorderSizePixel        = 0
	gridBox.TextColor3             = Color3.fromRGB(240, 240, 240)
	gridBox.Font                   = Enum.Font.Code
	gridBox.TextSize               = 12
	gridBox.ClearTextOnFocus       = false
	gridBox.ZIndex                 = 70
	gridBox.Parent                 = gridControl
	gridBox.FocusLost:Connect(function()
		local n = tonumber(gridBox.Text)
		if not n or n < 0 then
			-- Unparseable or negative: revert to the live value rather than
			-- commit garbage — same "revert on bad input" convention
			-- SectorEditPanel's own rows use.
			gridBox.Text = tostring(editOverlay:GetGridSize())
			return
		end
		editOverlay:SetGridSize(n)
		gridBox.Text = tostring(n)
	end)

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

	-- FP editing selection (Phase 12): mirrors editOverlay's own tagged-union
	-- _selection, but sourced from SectorPicking3D instead of a 2-D click.
	-- lastFpHit is the most recent Cast() result (nil included, so a click
	-- into empty space correctly clears the selection); fpSelection is only
	-- (re)classified on an actual click, not every frame, and is what the
	-- (now screenGui-parented, see SectorEditPanel's own header note)
	-- property panel reads while in FP editing. No FREE-CURSOR drag support
	-- here — the mouse is LockCenter-locked for camera look by default, so
	-- the crosshair (not a free cursor) is what picks; K (see fpMouseUnlocked
	-- below) frees the cursor to actually click INTO the panel's TextBoxes,
	-- at the cost of freezing camera/movement while unlocked. Vertex/edge/
	-- sector/object/emitter/interactable/exit edits in FP stay click-to-
	-- select + edit-via-panel only, the same half of the paradigm edges/
	-- sectors already use in the 2-D view. Decals are the one exception —
	-- see fpDraggingDecal below — draggable by turning the camera (which
	-- moves the crosshair) with the mouse held down, since aiming IS the only
	-- form of "cursor movement" FP has.
	local fpSelection = nil
	local lastFpHit = nil
	-- K toggles this: while true, MouseBehavior is Default (free cursor, so
	-- the panel's TextBoxes are actually clickable/typeable) and the FP
	-- look/fly-movement step is skipped entirely (camera stays exactly where
	-- it was — moving the mouse to reach the panel shouldn't also spin the
	-- view). Reset to false whenever a new FP session starts (both G's
	-- topdown->fp branch and "editing"'s own onEnter) so a session always
	-- starts locked/lookable, matching every other view-entry convention.
	local fpMouseUnlocked = false
	-- Set on MouseButton1-down over a decal (only while the mouse is LOCKED —
	-- an unlocked cursor can't turn the camera, so it can't move the
	-- crosshair, so a drag started then could never go anywhere): { id,
	-- surface }. lastFpHit is already recomputed every "editing" onUpdate
	-- frame regardless of mouse state (see below), so no separate per-frame
	-- update step is needed here — the InputEnded handler just reads
	-- whatever lastFpHit currently is at release time. Deliberately NOT a
	-- live visual preview (decals are baked into a shared per-texture
	-- EditableMesh, not redrawn per frame like the 2-D overlay's Frames) —
	-- the existing editSelectionBox/editMarker (already tracking lastFpHit
	-- every frame) is the only positional feedback while dragging; the decal
	-- itself jumps to its new spot only on release. Cleared defensively
	-- (never left armed across a state/view change) everywhere fpSelection
	-- itself already gets cleared, plus the G-key fp->topdown branch.
	local fpDraggingDecal = nil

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

	-- FP mirrors of SectorEditOverlay's 2-D instant-creation/split actions
	-- (Phase F — point-entity creation and edge-splitting work in both views;
	-- sector-DRAWING stays 2-D-only, no FP equivalent here, since multi-click
	-- polygon authoring doesn't make sense against a locked/crosshair
	-- camera). lastFpHit.x/y stands in for the 2-D mouse position — it
	-- already lands exactly on the target surface (see the FP click-select
	-- connection above), so no new correlation step is needed here either.
	-- texOverride (decal only): see SectorEditOverlay:_createAtMouse's own
	-- doc comment — the palette's Decals section passes a picked texture
	-- through here; every other caller (including the `5` keybind) omits it
	-- and gets today's inherit-from-surface behavior unchanged.
	local function createAtFpHit(kind: string, texOverride: string?)
		if not lastFpHit then
			warn("[TDFrame] can't place " .. kind .. ": crosshair isn't hitting anything within range")
			return
		end
		local wx, wy = lastFpHit.x, lastFpHit.y
		local newId
		if kind == "object" then
			newId = currentDocument:AddObject(SectorEditDefaults.Object(wx, wy))
		elseif kind == "emitter" then
			newId = currentDocument:AddEmitter(SectorEditDefaults.Emitter(wx, wy))
		elseif kind == "interactable" then
			newId = currentDocument:AddInteractable(SectorEditDefaults.Interactable(wx, wy))
		elseif kind == "exit" then
			newId = currentDocument:AddExit(SectorEditDefaults.Exit(wx, wy))
		elseif kind == "sound" then
			newId = currentDocument:AddSound(SectorEditDefaults.Sound(wx, wy))
		elseif kind == "camcue" then
			newId = currentDocument:AddCamCue(SectorEditDefaults.CamCue(wx, wy))
		elseif kind == "decal" then
			-- Floor and wall — resolved via the same SectorAt/NearestEdge
			-- techniques the FP click-select connection already uses.
			if lastFpHit.kind == "floor" then
				local sectorId = SectorEditPicking2D.SectorAt(currentDocument, wx, wy)
				if not sectorId then
					warn("[TDFrame] can't place a decal: crosshair isn't over any sector")
					return
				end
				local floorTex = texOverride or currentDocument:GetSector(sectorId).floorTex
				newId = currentDocument:AddDecal(SectorEditDefaults.Decal(wx, wy, sectorId, floorTex))
			elseif lastFpHit.kind == "wall" then
				local tol = 12  -- world px; matches the FP click-select handler's own edge tolerance
				local sectorId, holeIndex, edgePos = SectorEditPicking2D.NearestEdge(currentDocument, wx, wy, tol)
				if not sectorId then
					warn("[TDFrame] can't place a decal: crosshair isn't over any wall edge")
					return
				end
				local sec = currentDocument:GetSector(sectorId)
				local u = SectorEditPicking2D.EdgeProjection(currentDocument, sectorId, holeIndex, edgePos, wx, wy)
				local width, height = 16, 16
				local u0 = u - width / 2
				local v0 = lastFpHit.z - sec.floorZ - height / 2  -- real aim height from the 3-D ray hit
				newId = currentDocument:AddDecal(SectorEditDefaults.DecalWall(
					sectorId, holeIndex, edgePos, u0, v0, texOverride or sec.wallTex))
			else
				warn("[TDFrame] can't place a decal here — aim at a floor or wall")
				return
			end
		end
		print(string.format("[TDFrame] editor: placed %s #%s at (%.1f, %.1f)", kind, tostring(newId), wx, wy))
		fpSelection = { kind = kind, id = newId }
		commitDocumentEdit()
	end

	-- ---- Surface Paint, first person ----
	--
	-- Whether the crosshair is currently over something the ACTIVE brush layer
	-- can write to. Floor and ceiling map straight onto the hit kind; walls need
	-- more, so paintTargetFp below resolves them.
	local function fpHitPaintable(hit): boolean
		if not hit then return false end
		local layer = editOverlay:GetPaintLayer()
		if layer == "wall" then return hit.kind == "wall" end
		return hit.kind == layer
	end

	-- Which DOCUMENT sector a wall hit was painted from — i.e. which of a
	-- two-sided linedef's two faces the camera is looking at. Both faces occupy
	-- the identical (x, y), so the hit point alone cannot answer this; the side
	-- of the line the CAMERA sits on can, exactly.
	--
	-- (dy, -dx) is the linedef's front normal by the SectorMap convention, so a
	-- positive dot with (camera - hit) means the front sidedef's sector. A
	-- one-sided line has no back sidedef and always answers with its front.
	-- Compiled sector index maps back to a document id through SectorOrder(),
	-- which IS the compile-time ordering (see SectorDocument:Compile).
	local function wallPaintSectorFp(hit, camX, camY): number?
		local L = currentMap.lines[hit.linedefIndex]
		if not L then return nil end
		local side = (camX - hit.x) * (L.y2 - L.y1) - (camY - hit.y) * (L.x2 - L.x1)
		local sd = if side >= 0 then L.front else L.back
		if not sd then return nil end
		return currentDocument:SectorOrder()[currentMap.sidedefs[sd].sector]
	end

	-- One brush action against the current crosshair hit, for whichever layer is
	-- armed. Shared by the click that starts a stroke and the per-frame advance
	-- while it is held, so the two can never diverge on what "paintable" means.
	local function paintStrokeAtFp(hit, camX, camY)
		if editOverlay:GetPaintLayer() == "wall" then
			local sectorId = wallPaintSectorFp(hit, camX, camY)
			if sectorId then
				editOverlay:PaintWallStrokeAt(hit.x, hit.y, hit.z, sectorId)
			end
		else
			editOverlay:PaintStrokeAt(hit.x, hit.y)
		end
	end

	local function splitSelectedEdgeFp()
		if not fpSelection or fpSelection.kind ~= "edge" or not lastFpHit then return end
		local px, py = SectorEditPicking2D.ClosestPointOnEdge(
			currentDocument, fpSelection.sectorId, fpSelection.holeIndex, fpSelection.pos, lastFpHit.x, lastFpHit.y)
		local newVid = currentDocument:SplitEdge(fpSelection.sectorId, fpSelection.pos, px, py, fpSelection.holeIndex)
		fpSelection = { kind = "vertex", id = newVid }
		commitDocumentEdit()
	end

	-- Delete keybind support (level-editor creation/deletion tooling): removes
	-- whatever's currently selected, in whichever view is active. Vertices
	-- need a safety check FIRST — SectorDocument:RemoveVertex hard-asserts
	-- (uncaught, not pcall-guarded) if the vertex is still part of a sector
	-- loop, so CanRemoveVertex must gate the call, not just handle its
	-- failure. Edges aren't independently deletable (no RemoveEdge, and none
	-- should exist — delete the sector or use its texture fields instead).
	-- Clears the selection immediately on success, BEFORE the next frame's
	-- editPanel:Update — the panel has no nil-guard around
	-- doc:GetObject(sel.id) etc. and would hard-error on a stale id.
	--
	-- Multi-select (2-D only — editOverlay:GetSelection() is array-shaped,
	-- fpSelection is not) deliberately stays OUT of scope here: with 0 or >1
	-- items selected, this warns (or silently no-ops on 0) instead of
	-- batch-deleting — there's still no RemoveHole primitive, and "delete a
	-- whole shift-selected pillar/room as a unit" wasn't asked for.
	local function deleteSelected()
		local sel
		if viewMode == "fp" then
			sel = fpSelection
		else
			local selArray = editOverlay:GetSelection()
			if #selArray > 1 then
				warn("[TDFrame] delete: select exactly one item (multi-select delete isn't supported)")
				return
			elseif #selArray == 0 then
				return
			end
			sel = selArray[1]
		end
		if not sel then return end

		if sel.kind == "loop" then
			warn("[TDFrame] can't delete a shift-selected pillar/room as a whole — delete its vertices individually")
			return
		elseif sel.kind == "vertex" then
			if not currentDocument:CanRemoveVertex(sel.id) then
				warn("[TDFrame] can't delete vertex " .. sel.id .. ": still in use by a sector")
				return
			end
			currentDocument:RemoveVertex(sel.id)
		elseif sel.kind == "sector" then
			currentDocument:RemoveSector(sel.id)
		elseif sel.kind == "object" then
			currentDocument:RemoveObject(sel.id)
		elseif sel.kind == "emitter" then
			currentDocument:RemoveEmitter(sel.id)
		elseif sel.kind == "interactable" then
			currentDocument:RemoveInteractable(sel.id)
		elseif sel.kind == "exit" then
			currentDocument:RemoveExit(sel.id)
		elseif sel.kind == "decal" then
			currentDocument:RemoveDecal(sel.id)
		elseif sel.kind == "sound" then
			currentDocument:RemoveSound(sel.id)
		elseif sel.kind == "camcue" then
			currentDocument:RemoveCamCue(sel.id)
		else -- "edge"
			warn("[TDFrame] edges aren't independently deletable — delete the sector, or edit its texture fields")
			return
		end

		if viewMode == "fp" then
			fpSelection = nil
		else
			editOverlay:ClearSelection()
		end
		commitDocumentEdit()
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
		audio:PlayUI("map_transition")  -- fires at fade START, non-spatial
		TweenService:Create(overlay, tweenInfo, { BackgroundTransparency = 0 }):Play()
		task.delay(0.4, function()
			mapIndex = idx
			enterMap(sectorMaps[idx])
			-- The exit chooses where you arrive; enterMap spawned at the map
			-- default, so re-place onto the exit's landing point.
			if exit.spawnX then
				local target = sectorMaps[idx]
				mover:Teleport(resolveSpawn(target, exit.spawnX, exit.spawnY or 0, "exit"))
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
	-- Interaction cues: the handler owns its own InputBegan connection, so
	-- GameManager can't observe presses externally — a callback injection
	-- (its own setter precedent) is the only clean hook.
	interactionHandler:SetCueCallback(function(cue)
		audio:PlayUI("ui_" .. cue)
	end)
	-- Interaction context: the table every sprite `onInteract` receives. This
	-- is how a Config/Sprites.luau callback reaches the live audio system —
	-- the AudioManager instance is created here and is not requirable from a
	-- config module, so it has to be handed down.
	interactionHandler:SetContextProvider(function(inst)
		return {
			sprite = inst,
			x      = inst.x,
			y      = inst.y,
			-- Spatial one-shot (full occlusion/reverb treatment), defaulting to
			-- the sprite's own map-px position; pass x/y/z to place it elsewhere.
			PlaySound = function(key, x, y, z)
				audio:PlayAt(key, x or inst.x, y or inst.y, z)
			end,
			-- Non-spatial one-shot straight onto the master bus — same path the
			-- UI blips take. Use for cues that shouldn't attenuate with distance.
			PlayUI = function(key)
				audio:PlayUI(key)
			end,
		}
	end)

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
			if minimapVisible then
				minimap:Show()
			end
		end,
		onExit = function()
			exitFpView()
			minimap:Hide()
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
				local prePx, prePy = mover:GetPosition()
				updateCameraCues(dt, prePx, prePy)
				local cueFreezing = camCueActive ~= nil and camCueActive.freezePlayer == true
				-- Dialogue (or a freezing camera cue) freezes movement (idle
				-- sprite), old-game behavior.
				local v = if dialogueActive or cueFreezing then Vector2.zero else inputHandler:GetMoveVector()
				local moving = v ~= Vector2.zero
				if moving then
					if v.Magnitude > 1 then
						v = v.Unit  -- diagonal speed parity, old 2-D behavior
					end
					facing2d = dominantFacing(v)
				end
				mover:Move(dt, v.X * WALK_SPEED_2D, v.Y * WALK_SPEED_2D, false)
				local px, py = mover:GetPosition()
				-- No camCF: the 2-D listener is position-only with a FIXED
				-- screen-relative orientation (see AudioManager:Update).
				audio:Update(dt, px, py, mover:GetEyeZ())
				if minimapVisible then
					minimap:Update(dt, px, py, PLAYER_FACING_TO_ANGLE[facing2d] or 0)
				end
				spriteManager:Update(dt, px, py)
				local states2d = spriteManager:GetSpriteStates()
				if MP_ENABLED then
					states2d = combineStates(states2d, remoteEntityManager:GetStates())
				end
				topDown:Update(dt, px, py, facing2d, moving, states2d)
				-- px,py (the player's actual position, what ordinary follow
				-- targets) — NOT a viewport corner. SetCameraOverride/PanTo
				-- both deal in this same world-point-CENTER convention; see
				-- SectorTopDown's clampToViewport for the corner conversion.
				local dcx, dcy, dzoom, _, _, _, dactive =
					cameraDirector:Update(dt, px, py, currentMap.data.zoom2d or 2)
				if dactive then
					topDown:SetCameraOverride(dcx, dcy, dzoom)
				else
					topDown:ClearCameraOverride()
				end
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
			local prePx, prePy = look:GetPosition()
			updateCameraCues(dt, prePx, prePy)
			local cueFreezing = camCueActive ~= nil and camCueActive.freezePlayer == true
			if dialogueActive or cueFreezing then
				-- Dialogue (or a freezing camera cue) freezes look and
				-- movement; the frame below still drives the camera/
				-- flashlight/billboards from current state — CameraDirector
				-- supplies the override pose/lookAt in that case.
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
			if minimapVisible then
				minimap:Update(dt, px, py, angle)
			end

			-- Camera: true pitch (the offset is tan(pitchAngle) * 270 from the
			-- shear era — inverted back to an angle for the 3-D camera).
			local pitchRad = math.atan(pitch / 270)
			local cp = math.cos(pitchRad)
			local dir = Vector3.new(
				math.cos(angle) * cp,
				-math.sin(pitchRad),
				math.sin(angle) * cp
			)
			-- CameraDirector override: position only by default; a
			-- freezePlayer cue also supplies a lookAt point (opts.lookAtX/Y —
			-- see updateCameraCues above), which replaces the mouse-derived
			-- `dir` with a level look toward it. liveZ is eyeZ in TILES,
			-- matching what SectorMover/GetEyeZ already use everywhere else
			-- in this branch.
			local dcx, dcy, _, dcz, lookAtX, lookAtY, dactive = cameraDirector:Update(dt, px, py, nil, eyeZ)
			local camPx, camPy, camEyeZ = px, py, eyeZ
			if dactive then
				camPx, camPy = dcx, dcy
				if dcz then camEyeZ = dcz end
				if lookAtX then
					local dlx, dly = lookAtX - camPx, lookAtY - camPy
					local dist = math.sqrt(dlx * dlx + dly * dly)
					if dist > 1e-4 then
						dir = Vector3.new(dlx / dist, 0, dly / dist)
					end
				end
			end
			local pos = SectorWorldBuilder.ToWorld(camPx, camPy, camEyeZ * 16)
			local camCF = CFrame.lookAt(pos, pos + dir)
			workspace.CurrentCamera.CFrame = camCF
			if flashlight then
				flashlight.CFrame = camCF
			end
			-- FP listener rides the exact camera CFrame — head-turning pans.
			audio:Update(dt, px, py, eyeZ * 16, camCF)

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
			-- Duck, don't mute: the game feels "held", not dead. The audio
			-- system itself keeps running (its folder is persistent), only
			-- the master fader dips.
			audio:SetDucked(true)
		end,
		onExit = function()
			pauseFrame.Visible = false
			audio:SetDucked(false)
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
				-- Bind the document BEFORE the view branch. The FP branch below
				-- calls Hide(), never Show(), so this is the only thing that
				-- gives the overlay a document when the editor is entered while
				-- already in first person — and FP painting routes through the
				-- overlay's paint methods, which need one.
				editOverlay:SetDocument(currentDocument)
				if viewMode == "fp" then
					-- Editing always free-flies in FP — walk physics don't
					-- make sense while placing/moving geometry.
					flyMode = true
					enterFpView()
					-- editOverlay's OWN InputBegan connection is gated purely
					-- on its container's Visible flag, independent of
					-- viewMode — if left visible here, EVERY 2-D-scoped
					-- keybind (1-5/J, mouse clicks) fires a SECOND time
					-- on top of GameManager's FP-mirror handlers below, each
					-- using a stale mouse position read through the now-
					-- hidden canvas. That double-fire is what was flooding
					-- the workspace with duplicate world-geometry rebuilds
					-- (each keypress triggered TWO commitDocumentEdit calls)
					-- and could poison the document with a bogus entity at a
					-- garbage (possibly NaN, from a zero-sized hidden canvas)
					-- position. Hide() is a safe no-op if it wasn't visible, and
					-- flushes any in-flight paint stroke. Paint mode and the
					-- palette persist — FP painting is supported (see the Y
					-- handler), so entering the editor in FP must not disarm a
					-- brush the author left armed.
					editOverlay:Hide()
				else
					-- editOverlay owns the whole top-down editing view now
					-- (own black background + grid, no dependency on the
					-- gameplay raster — see its header note on why layering
					-- on top of topDown never actually worked), so the normal
					-- raster is hidden rather than shown.
					topDown:Hide()
					editOverlay:Show(currentDocument)
				end
				editorBanner.Visible = true
				editorBanner.Text = "  EDITING MODE — B to exit"  -- clear any stale pick text from a prior FP session
				editorKeyLegend.Visible = true
				gridControl.Visible = true
				gridBox.Text = tostring(editOverlay:GetGridSize())
				editPanel:SetDocument(currentDocument)
				-- A map switch could have happened while not editing (N-key
				-- debug cycle, an exit) — don't carry a stale FP selection
				-- from a different document into this session.
				fpSelection = nil
				lastFpHit = nil
				fpMouseUnlocked = false
				fpDraggingDecal = nil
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
				fpMouseUnlocked = false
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
				editorKeyLegend.Visible = false
				gridControl.Visible = false
				-- Paint mode is per-editing-session, not a persistent
				-- preference: leaving it armed would mean the next B press
				-- silently reinterprets left-click as paint with no palette
				-- visible to explain why nothing selects. Hide() itself flushes
				-- any pending stroke commit.
				editOverlay:SetPaintMode(false)
				tilePalette:Close()
				editOverlay:Hide()
				editPanel:Update(nil)
				editSelectionBox.Adornee = nil
				editMarker.Transparency = 1
				fpSelection = nil
				lastFpHit = nil
				fpDraggingDecal = nil
			end,
			onUpdate = function(dt)
				editOverlay:Update(dt, mover:GetPosition())

				if viewMode ~= "fp" then
					-- Audio keeps running while editing 2-D so a placed sound
					-- entity is audible immediately after its commit. The
					-- listener stays on the PLAYER marker (not the pan/zoom
					-- overlay camera) — simplest, and still lets volumes be
					-- auditioned by walking the player there before B.
					do
						local apx, apy = mover:GetPosition()
						audio:Update(dt, apx, apy, mover:GetEyeZ())
					end
					editPanel:Update(editOverlay:GetSelection())
					editSelectionBox.Adornee = nil
					editMarker.Transparency = 1
					local drawKind, pointCount = editOverlay:GetDrawState()
					local closeKey = if drawKind == "hole" then "H" elseif drawKind == "room" then "R" else "V"
					if drawKind then
						editorBanner.Text = string.format("  Drawing %s: %d point%s — %s to close, U to cancel",
							drawKind, pointCount, if pointCount == 1 then "" else "s", closeKey)
					elseif editOverlay:GetPaintMode() then
						-- Naming the active tile matters more here than in the
						-- other modes: the brush preview is a plain coloured
						-- square, so it can't itself show WHICH tile would land.
						local setName, tileKey = editOverlay:GetPaintTile()
						local layer = editOverlay:GetPaintLayer()
						local clip = if editOverlay:GetPaintUnclipped() then " NO-CLIP" else ""
						editorBanner.Text = if layer == "wall"
							then "  SURFACE PAINT [wall]: first-person only (G) — L to switch layer, Y to exit"
							elseif not tileKey
							then "  SURFACE PAINT: no tile selected — pick one from the palette, Y to exit"
							else string.format(
								"  SURFACE PAINT [%s%s]: %s / %s — drag paint, Shift erase, Alt eyedrop, "
									.. "L layer, Shift+L clip, Y to exit",
								layer, clip, tostring(setName), tostring(tileKey))
					else
						editorBanner.Text = "  EDITING MODE — B to exit"
					end
					return
				end
				-- Phase 12: driven by the last FP click, not the 2-D overlay's
				-- selection — FP never multi-selects, so this is always 0 or 1
				-- items; wrapped to match editPanel:Update's array contract
				-- (editOverlay:GetSelection() is already array-shaped).
				editPanel:Update(fpSelection and { fpSelection } or {})

				-- Free-fly navigation: same yaw/pitch + WASD-plane + Space/
				-- Shift up-down as the F-key noclip flight in "playing" — no
				-- walk-mode branch here, editing is always flying. Skipped
				-- entirely while fpMouseUnlocked (K) — the camera/position
				-- freeze exactly where they were so a free mouse can reach the
				-- panel's TextBoxes without also spinning the view or flying
				-- off; look:Step reads GetMouseDelta(), which is only
				-- meaningful while the mouse is actually LockCenter-locked
				-- anyway.
				if not fpMouseUnlocked then
					local spaceDown = UserInputService:IsKeyDown(Enum.KeyCode.Space)
					local fly = 0
					if spaceDown then fly += 1 end
					if UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) then fly -= 1 end
					eyeZ += fly * 4 * dt
					look:Step(dt, inputHandler)
				end

				local px, py = look:GetPosition()
				local angle  = look:GetAngle()
				local pitch  = look:GetPitchOffset()
				local pitchRad = math.atan(pitch / 270)
				local cp = math.cos(pitchRad)
				local dir = Vector3.new(math.cos(angle) * cp, -math.sin(pitchRad), math.sin(angle) * cp)
				local pos = SectorWorldBuilder.ToWorld(px, py, eyeZ * 16)
				local editCamCF = CFrame.lookAt(pos, pos + dir)
				workspace.CurrentCamera.CFrame = editCamCF
				-- FP-editing listener rides the fly camera — hearing a sound
				-- entity while flying over to place/adjust it is the main
				-- editor payoff of keeping audio live here.
				audio:Update(dt, px, py, eyeZ * 16, editCamCF)

				-- Picking: same ray, in MAP-space (dir's axes permuted back —
				-- see SectorPicking3D's header on why this matches the world
				-- dir above component-for-component).
				local hit = SectorPicking3D.Cast(currentMap, px, py, eyeZ * 16, dir.X, dir.Z, dir.Y, EDIT_PICK_MAX_DIST)
				lastFpHit = hit  -- read by the MouseButton1 click handler below; updated every frame, nil included

				-- FP drag painting: the crosshair IS the brush, so a stroke advances
				-- by turning the camera rather than by moving a mouse. Painting per
				-- frame here (document only) with the commit deferred to release
				-- matches the 2-D stroke exactly, and matches the FP decal drag's own
				-- precedent — the world geometry catches up on release rather than
				-- rebuilding the whole map every frame of the drag.
				if editOverlay:IsPaintStrokeActive() and fpHitPaintable(hit) then
					paintStrokeAtFp(hit, px, py)
				end

				local kHint = if fpMouseUnlocked then "K to re-lock" else "K to unlock mouse"
				-- Paint mode owns the banner while armed: WHICH TILE is loaded matters
				-- more than what the crosshair is over, and the marker already shows
				-- the latter. Only a hit MATCHING the armed layer is paintable, so the
				-- banner names the layer and says what to aim at rather than letting a
				-- click silently do nothing.
				if editOverlay:GetPaintMode() then
					local setName, tileKey = editOverlay:GetPaintTile()
					local layer = editOverlay:GetPaintLayer()
					local clip = if editOverlay:GetPaintUnclipped() then " NO-CLIP" else ""
					local aim = if fpHitPaintable(hit)
						then "aim to paint"
						else "aim at a " .. string.upper(layer)
					editorBanner.Text = if tileKey
						then string.format(
							"  SURFACE PAINT [%s%s]: %s / %s — %s, Shift erase, Alt eyedrop, L layer, Y to exit",
							layer, clip, tostring(setName), tostring(tileKey), aim)
						else "  SURFACE PAINT: no tile selected — pick one from the palette, Y to exit"
					editSelectionBox.Adornee = nil
					if hit then
						editMarker.Transparency = 0
						editMarker.CFrame = CFrame.new(SectorWorldBuilder.ToWorld(hit.x, hit.y, hit.z))
					else
						editMarker.Transparency = 1
					end
					return
				end
				if hit then
					editMarker.Transparency = 0
					editMarker.CFrame = CFrame.new(SectorWorldBuilder.ToWorld(hit.x, hit.y, hit.z))
					local what
					if hit.kind == "wall" then
						local part = worldFolder and worldFolder:FindFirstChild(meshPartNameForHit(currentMap, hit))
						editSelectionBox.Adornee = part
						what = string.format("wall (linedef %d)", hit.linedefIndex)
					elseif hit.kind == "floor" or hit.kind == "ceiling" then
						local part = worldFolder and worldFolder:FindFirstChild(meshPartNameForHit(currentMap, hit))
						editSelectionBox.Adornee = part
						what = string.format("sector %d · %s", hit.sectorIndex, hit.kind)
					else
						-- Entity/decal hit (Phase 14): no compiled mesh Part to
						-- adorn (billboards/decal quads aren't separately
						-- named Parts in worldFolder) — the marker alone shows
						-- where the pick landed.
						editSelectionBox.Adornee = nil
						what = string.format("%s %d", hit.kind, hit.docId)
					end
					editorBanner.Text = string.format("  EDITING MODE — %s — %s — B to exit", what, kHint)
				else
					editSelectionBox.Adornee = nil
					editMarker.Transparency = 1
					editorBanner.Text = string.format("  EDITING MODE — %s — B to exit", kHint)
				end
			end,
		})

		-- FP editing click-to-select (Phase 12): classifies the last ray hit
		-- (lastFpHit, refreshed every "editing" onUpdate frame in FP) against
		-- the live document, using the SAME pure pickers the 2-D overlay
		-- already uses/tests — a wall hit's x,y lands exactly on the document
		-- edge (edges span constant x,y across all z), and a floor/ceiling
		-- hit's x,y lands inside the document sector polygon, so no new
		-- compiled-index-to-document-id correlation is needed here at all.
		-- Mouse clicks have no other binding anywhere in the codebase.
		UserInputService.InputBegan:Connect(function(input, gp)
			if gp then return end
			if input.UserInputType ~= Enum.UserInputType.MouseButton1 then return end
			if stateMachine:GetCurrent() ~= "editing" or viewMode ~= "fp" then return end
			-- Surface Paint claims the click before any selection happens, the
			-- same precedence the 2-D overlay uses — painting and picking both
			-- want a plain left click, so one has to yield while the other is
			-- active. Only a hit matching the ARMED LAYER is paintable: the
			-- crosshair landing on a ceiling while the floor brush is armed has
			-- no floor cell under it, and guessing one from the hit's x,y would
			-- paint a cell the author can't see.
			if editOverlay:GetPaintMode() then
				if not fpHitPaintable(lastFpHit) then return end
				local cx, cy = look:GetPosition()
				if UserInputService:IsKeyDown(Enum.KeyCode.LeftAlt)
					or UserInputService:IsKeyDown(Enum.KeyCode.RightAlt) then
					if editOverlay:GetPaintLayer() == "wall" then
						local sectorId = wallPaintSectorFp(lastFpHit, cx, cy)
						if sectorId then
							editOverlay:EyedropWallAt(lastFpHit.x, lastFpHit.y, lastFpHit.z, sectorId)
						end
					else
						editOverlay:EyedropAt(lastFpHit.x, lastFpHit.y)
					end
					return
				end
				local erase = UserInputService:IsKeyDown(Enum.KeyCode.LeftShift)
					or UserInputService:IsKeyDown(Enum.KeyCode.RightShift)
				editOverlay:BeginPaintStroke(erase)
				paintStrokeAtFp(lastFpHit, cx, cy)
				return
			end
			if not lastFpHit or lastFpHit.kind == "object" or lastFpHit.kind == "emitter"
				or lastFpHit.kind == "interactable" or lastFpHit.kind == "exit" or lastFpHit.kind == "decal"
				or lastFpHit.kind == "sound" or lastFpHit.kind == "camcue" then
				-- nil, or an entity/decal kind (Phase 14 sets fpSelection for
				-- those directly from hit.docId, no 2-D-picker classification).
				if lastFpHit then
					fpSelection = { kind = lastFpHit.kind, id = lastFpHit.docId }
					-- Begin a decal drag (see fpDraggingDecal's header note) —
					-- only while the mouse is locked (only then does turning
					-- the camera move the crosshair at all) and only for a
					-- floor/wall decal (a ceiling decal has no FP-aimable
					-- target surface to drop onto — creation doesn't produce
					-- one yet either, this just doesn't newly break on a
					-- hand-authored one).
					if lastFpHit.kind == "decal" and not fpMouseUnlocked then
						local surface = currentDocument:GetDecal(lastFpHit.docId).surface
						if surface == "floor" or surface == "wall" then
							fpDraggingDecal = { id = lastFpHit.docId, surface = surface }
						end
					end
				else
					fpSelection = nil
				end
				return
			end
			local tol = 12  -- world px; fixed tolerance, no zoom concept in FP
			local vid = SectorEditPicking2D.NearestVertex(currentDocument, lastFpHit.x, lastFpHit.y, tol)
			if vid then
				fpSelection = { kind = "vertex", id = vid }
				return
			end
			local eSectorId, eHoleIndex, ePos = SectorEditPicking2D.NearestEdge(currentDocument, lastFpHit.x, lastFpHit.y, tol)
			if eSectorId then
				fpSelection = { kind = "edge", sectorId = eSectorId, holeIndex = eHoleIndex, pos = ePos }
				return
			end
			local secId = SectorEditPicking2D.SectorAt(currentDocument, lastFpHit.x, lastFpHit.y)
			fpSelection = if secId then { kind = "sector", id = secId } else nil
		end)

		-- FP decal drag release: commits fpDraggingDecal (armed above) to
		-- wherever the crosshair (lastFpHit, continuously refreshed every
		-- "editing" onUpdate frame) is AT THE MOMENT of release — no live
		-- preview while dragging, see fpDraggingDecal's header note. Refuses
		-- (warns, leaves the decal untouched) rather than guessing if the
		-- crosshair isn't over a compatible surface at release, mirroring
		-- createAtFpHit's own floor/wall validation for decal creation.
		UserInputService.InputEnded:Connect(function(input, gp)
			if gp then return end
			if input.UserInputType ~= Enum.UserInputType.MouseButton1 then return end
			if stateMachine:GetCurrent() ~= "editing" or viewMode ~= "fp" then return end
			-- One commit for the whole crosshair stroke, released here. Checked
			-- before the decal drag because paint mode suppressed the click that
			-- would have armed one, so the two can never both be live.
			if editOverlay:IsPaintStrokeActive() then
				editOverlay:EndPaintStroke()
				return
			end
			if not fpDraggingDecal then return end
			local drag = fpDraggingDecal
			fpDraggingDecal = nil
			if drag.surface == "floor" then
				if not lastFpHit or lastFpHit.kind ~= "floor" then
					warn("[TDFrame] can't drop the decal here — aim at a floor")
					return
				end
				local sectorId = SectorEditPicking2D.SectorAt(currentDocument, lastFpHit.x, lastFpHit.y)
				if not sectorId then
					warn("[TDFrame] can't drop the decal here — aim at a floor")
					return
				end
				currentDocument:SetDecal(drag.id, { sectorId = sectorId, x = lastFpHit.x, y = lastFpHit.y })
			else -- "wall"
				if not lastFpHit or lastFpHit.kind ~= "wall" then
					warn("[TDFrame] can't drop the decal here — aim at a wall")
					return
				end
				local tol = 12  -- world px; matches the FP click-select handler's own edge tolerance
				local sectorId, holeIndex, edgePos = SectorEditPicking2D.NearestEdge(currentDocument, lastFpHit.x, lastFpHit.y, tol)
				if not sectorId then
					warn("[TDFrame] can't drop the decal here — aim at a wall")
					return
				end
				local sec = currentDocument:GetSector(sectorId)
				local existing = currentDocument:GetDecal(drag.id)
				local u = SectorEditPicking2D.EdgeProjection(currentDocument, sectorId, holeIndex, edgePos, lastFpHit.x, lastFpHit.y)
				local u0 = u - existing.width / 2
				local v0 = lastFpHit.z - sec.floorZ - existing.height / 2
				-- `holeIndex or false`, not a bare `holeIndex`: SetDecal merges
				-- fields via `for k,v in pairs(fields)`, and a Lua table
				-- literal with a nil value simply omits that key — so a plain
				-- `holeIndex = nil` here would silently fail to CLEAR a
				-- previously-set holeIndex when dragging a wall decal off a
				-- hole edge onto the outer loop. `false` survives pairs() and
				-- is exactly as falsy as nil everywhere else in this codebase
				-- reads `d.holeIndex` (always `if holeIndex then`, never a
				-- strict nil check — confirmed by grep).
				currentDocument:SetDecal(drag.id, { sectorId = sectorId, holeIndex = holeIndex or false, edgePos = edgePos, u = u0, v = v0 })
			end
			commitDocumentEdit()
		end)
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
		-- Temporary disable (2026-08): No need for it at the moment.
		--if input.UserInputType == Enum.UserInputType.Keyboard then
			-- Temporary diagnostic (2026-07): O/I placed nothing and didn't
			-- even reach createAtFpHit's own print. Root cause found:
			-- Roblox's default camera scripts bind O/I to zoom out/in, and
			-- only step back once workspace.CurrentCamera.CameraType is
			-- Scriptable — which GameManager.Init now sets globally
			-- (previously only set during FP). This print is a safety net
			-- confirming that actually landed — `gp` should now read false
			-- for O/I here; if it still doesn't, this pinpoints exactly
			-- where it's still being eaten instead of requiring another guess.
			--print(string.format("[TDFrame] raw input (main): %s gameProcessed=%s",
			--	tostring(input.KeyCode), tostring(gp)))
		--end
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
					fpMouseUnlocked = false
					interactionHandler:SetFacingProvider(look)
					enterFpView()
					-- Same reasoning as "editing"'s onEnter: editOverlay's own
					-- input connection is gated only on container visibility,
					-- not viewMode, so it must be explicitly hidden here too
					-- or every 2-D-scoped keybind double-fires against the
					-- FP-mirror handlers below.
					if cur == "editing" then
						-- Paint MODE and the palette survive the view switch —
						-- painting works in FP too, so dropping them here would
						-- make G silently disarm the brush. Hide() still flushes
						-- any in-flight stroke, so a drag interrupted by G
						-- commits what it already painted rather than leaving
						-- those cells uncompiled.
						editOverlay:Hide()
					end
				else
					viewMode = "topdown"
					facing2d = look:GetFacing()
					interactionHandler:SetFacingProvider(nil)
					-- Leaving FP mid-drag must not leave a stale drag armed —
					-- same defensive-reset category as "editing"'s own onEnter/
					-- onExit (see fpDraggingDecal's header note).
					fpDraggingDecal = nil
					if flyMode then
						-- Ground the mover under the flight position first.
						flyMode = false
						local px, py = look:GetPosition()
						mover:Teleport(px, py, eyeZ * 16 - EYE_PX)
					end
					exitFpView()
					if cur == "editing" then
						-- editOverlay owns the top-down editing view, not
						-- topDown's gameplay raster (see its own header note
						-- on why layering on top of topDown never worked) —
						-- topDown:Show() here would reveal a frozen raster
						-- instead, since nothing calls topDown:Update() while
						-- editing.
						editOverlay:Show(currentDocument)
					else
						topDown:Show()
					end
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
		elseif input.KeyCode == Enum.KeyCode.X and IS_STUDIO then
			-- Editor: export the live document as Luau source (paste into the
			-- matching World/*.luau file to persist the edit). Printed rather
			-- than written to disk — this toolchain's Serialize() already
			-- round-trips through the real luau CLI (see
			-- tests/sector-serialize-roundtrip.sh); the Output console is the
			-- copy-paste bridge to that.
			if cur == "editing" then
				print("[TDFrame] === Export: " .. currentMap.name .. " ===")
				print(currentDocument:Serialize())
				print("[TDFrame] === End Export ===")
			end
		elseif input.KeyCode == Enum.KeyCode.T then
			-- HUD minimap toggle (not Studio-gated — a normal-play feature).
			-- T is the old (deleted) tile-era minimap's keybind, confirmed
			-- free of collision with every current binding.
			if cur == "playing" then
				minimapVisible = not minimapVisible
				minimap:SetVisible(minimapVisible)
			end
		elseif input.KeyCode == Enum.KeyCode.K and IS_STUDIO then
			-- Unlock the mouse cursor while editing in FP (Studio-only,
			-- "editing"+fp only) — LockCenter otherwise hides/re-centers the
			-- cursor every frame, so the (screenGui-parented, see Phase 10)
			-- property panel's TextBoxes are physically unclickable without
			-- this. Camera look + fly movement freeze while unlocked (see the
			-- fpMouseUnlocked check in "editing"'s onUpdate) — K again
			-- re-locks and resumes normal fly control.
			if cur == "editing" and viewMode == "fp" then
				fpMouseUnlocked = not fpMouseUnlocked
				UserInputService.MouseBehavior = if fpMouseUnlocked
					then Enum.MouseBehavior.Default
					else Enum.MouseBehavior.LockCenter
			end
		elseif (input.KeyCode == Enum.KeyCode.Delete or input.KeyCode == Enum.KeyCode.Backspace) and IS_STUDIO then
			-- Delete whatever's currently selected, in either view — see
			-- deleteSelected's own header note for the vertex-safety and
			-- stale-selection details. Backspace is not just a convenience
			-- alias: on a Mac keyboard, the key labeled "delete" sends
			-- Enum.KeyCode.Backspace (there's no physical forward-delete key
			-- without Fn), so Delete-only binding left mac users unable to
			-- delete anything. Safe alongside SectorEditOverlay's own
			-- Backspace-as-undo-draw-point binding: that one only fires while
			-- actively drawing a sector, at which point _selection is always
			-- nil (cleared on draw-start), so deleteSelected()'s `if not sel`
			-- guard makes the two connections non-conflicting.
			if cur == "editing" then
				deleteSelected()
			end
		-- FP mirror of the 2-D split key (Phase F). The SAME KeyCode is also
		-- handled inside SectorEditOverlay's own InputBegan connection, but
		-- that one only ever acts while its container is visible (top-down
		-- editing) — mutually exclusive with the viewMode=="fp" guard here,
		-- so there's no double-firing either way. The 1-5 instant-creation
		-- keys (object/emitter/interactable/exit/decal) are NOT handled
		-- here — Roblox reserves number keys for its own default tool-
		-- hotbar selection (same class of problem O/I's default camera zoom
		-- binding had). See the ContextActionService bindings near the end
		-- of this function, which claim 1-5 at a higher priority than the
		-- default binding and dispatch to createAtFpHit/editOverlay directly.
		elseif input.KeyCode == Enum.KeyCode.Y and IS_STUDIO then
			-- Surface Paint toggle. Y was free of every existing binding
			-- (E/I/L/O/Y/Z are the only unclaimed letters) and, unlike O/I, has
			-- no Roblox default-camera binding to fight for it.
			--
			-- Works in BOTH views: the 2-D overlay paints the cell under the
			-- mouse, FP paints the cell under the crosshair (lastFpHit). The
			-- palette is screenGui-parented, so it survives canvas.Visible =
			-- false and is usable either way.
			if cur == "editing" then
				local on = not editOverlay:GetPaintMode()
				editOverlay:SetPaintMode(on)
				if on then
					tilePalette:Open()
					-- Adopt whatever the palette already had selected, so the
					-- first click paints instead of silently doing nothing.
					local setName, tileKey = tilePalette:GetSelection()
					editOverlay:SetPaintTile(setName, tileKey)
					-- Push the LAYER the other way: the overlay is the owner, so
					-- reopening the palette must show whatever layer the brush is
					-- actually on, not reset the button to its constructed label.
					tilePalette:SetLayer(editOverlay:GetPaintLayer())
					tilePalette:SetClip(not editOverlay:GetPaintUnclipped())
				else
					tilePalette:Close()
				end
			end
		elseif input.KeyCode == Enum.KeyCode.L and IS_STUDIO then
			-- Surface Paint: L cycles the layer (floor -> ceiling -> wall),
			-- Shift+L toggles clip-to-sector. Both gated on paint mode being
			-- armed rather than just on "editing" — L is otherwise a free
			-- letter, but a key that silently changes hidden state while the
			-- palette isn't even open is a trap.
			--
			-- Shift is also the erase modifier, which does NOT collide: that one
			-- is read at mouse-down, this at a keypress.
			if cur == "editing" and editOverlay:GetPaintMode() then
				if UserInputService:IsKeyDown(Enum.KeyCode.LeftShift)
					or UserInputService:IsKeyDown(Enum.KeyCode.RightShift) then
					togglePaintClip()
				else
					cyclePaintLayer()
				end
			end
		elseif input.KeyCode == Enum.KeyCode.J and IS_STUDIO then
			if cur == "editing" and viewMode == "fp" then
				splitSelectedEdgeFp()
			end
		end
	end)

	-- Instant-creation placement (object/emitter/interactable/exit/decal),
	-- via ContextActionService instead of UserInputService: originally
	-- these were letter keys (O/L/I/P/C), but O and I specifically never
	-- worked — Roblox's default camera scripts bind them to zoom out/in and
	-- claim them before UserInputService.InputBegan ever fires (confirmed
	-- with a raw, unconditional InputBegan diagnostic that never printed
	-- for either key, and CameraType=Scriptable, which stops every OTHER
	-- default camera behavior, does not stop this specific binding).
	-- Switched the whole set to number keys 1-5 for a consistent scheme —
	-- but Roblox ALSO reserves 1-9 by default (tool/hotbar equip-slot
	-- selection), the same category of conflict, so this applies the same
	-- fix proactively instead of waiting to discover it's needed again: the
	-- documented pattern for the O/I conflict (Roblox DevForum: "Disabling
	-- I and O keys to zoom the camera in and out") is to out-priority the
	-- default binding — BindActionAtPriority above its priority (default
	-- BindAction calls use ContextActionPriority.Default = 2000; this uses
	-- High = 3000) and Sink the input so the default binding never sees it.
	-- Sinks unconditionally (not just while editing) — this engine has no
	-- other use for number-key tool-hotbar selection in any state, so
	-- permanently claiming 1-5 is correct, not just a workaround for
	-- editing mode. NOTE: if Roblox's default number-key binding turns out
	-- to be implemented at a lower level than ContextActionService can
	-- reach (same open question as O/I — see the raw diagnostic prints
	-- still in SectorEditOverlay/GameManager's InputBegan handlers), this
	-- won't fully fix it either; that would need falling back to keys with
	-- no default Roblox binding at all instead.
	local function bindEditorKey(actionName: string, keyCode: Enum.KeyCode, kind: string)
		ContextActionService:BindActionAtPriority(actionName, function(_, inputState)
			if inputState == Enum.UserInputState.Begin and IS_STUDIO and stateMachine:GetCurrent() == "editing" then
				if viewMode == "fp" then
					createAtFpHit(kind)
				else
					editOverlay:CreateAtMouse(kind)
				end
			end
			return Enum.ContextActionResult.Sink
		end, false, 3000, keyCode)
	end
	bindEditorKey("TDFrame_ObjectKey", Enum.KeyCode.One, "object")
	bindEditorKey("TDFrame_EmitterKey", Enum.KeyCode.Two, "emitter")
	bindEditorKey("TDFrame_InteractableKey", Enum.KeyCode.Three, "interactable")
	bindEditorKey("TDFrame_ExitKey", Enum.KeyCode.Four, "exit")
	bindEditorKey("TDFrame_DecalKey", Enum.KeyCode.Five, "decal")
	bindEditorKey("TDFrame_SoundKey", Enum.KeyCode.Six, "sound")
	bindEditorKey("TDFrame_CamCueKey", Enum.KeyCode.Seven, "camcue")

	-- Palette-driven decal placement (SectorTilePalette's Decals tab): the
	-- SAME one-shot creation `bindEditorKey` above uses for key `5`, just
	-- triggered by a grid click instead of a keypress, with an explicit
	-- texture instead of inheriting the surface's own. Placed here (not with
	-- the palette's other callback wiring earlier in Init) because it needs
	-- `createAtFpHit` and `viewMode`, both declared later in this function
	-- than the palette itself is constructed.
	tilePalette:SetDecalPickCallback(function(entry)
		if viewMode == "fp" then
			createAtFpHit("decal", entry.asset)
		else
			editOverlay:CreateAtMouse("decal", entry.asset)
		end
	end)

	-- Copy (C) / Paste (P): same proactive ContextActionService priority-Sink
	-- insurance as bindEditorKey above, even though neither is a KNOWN
	-- Roblox-reserved key — cheap given this project's own history of
	-- single-letter collisions (O/I, 1-9). Unlike bindEditorKey, this has no
	-- FP-mirror branch at all: copy/paste's source is editOverlay's own
	-- _selection, which is 2-D-only (multi-select/group-drag are 2-D-only
	-- too, matching the existing "drag-to-move is 2-D-only by design"
	-- precedent) and stays FROZEN, not cleared, across a G-key view switch —
	-- so this gates on viewMode=="topdown" explicitly, not just
	-- stateMachine:GetCurrent()=="editing", or C/P pressed in FP would
	-- silently act on a stale 2-D selection from before the switch.
	local function bindEditorAction(actionName: string, keyCode: Enum.KeyCode, handler: () -> ())
		ContextActionService:BindActionAtPriority(actionName, function(_, inputState)
			if inputState == Enum.UserInputState.Begin and IS_STUDIO
				and stateMachine:GetCurrent() == "editing" and viewMode == "topdown" then
				handler()
			end
			return Enum.ContextActionResult.Sink
		end, false, 3000, keyCode)
	end
	bindEditorAction("TDFrame_CopyKey", Enum.KeyCode.C, function() editOverlay:Copy() end)
	bindEditorAction("TDFrame_PasteKey", Enum.KeyCode.P, function() editOverlay:Paste() end)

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
