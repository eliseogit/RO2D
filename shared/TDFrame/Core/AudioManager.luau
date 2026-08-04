-- AudioManager: the spatial-audio system — one view-independent virtual
-- listener + a persistent set of world audio sources, driven every frame
-- from the same map-space state both renderers already consume. Built on
-- Roblox's modern Audio API node graph (AudioPlayer -> Wire -> AudioEmitter,
-- one AudioListener -> effects -> AudioDeviceOutput).
--
-- WHY ITS OWN PERSISTENT FOLDER (workspace.TDFrameAudio), never worldFolder:
-- the 3-D world only exists while the FP view is active and is destroyed on
-- every state exit / enterMap / commitDocumentEdit — audio parented there
-- would be silent in 2-D and restart constantly. This folder is created once
-- in GameManager.Init and survives every view/state/map change, which is
-- exactly what makes a G-key view switch audibly seamless: the emitters and
-- listener never notice the view changed.
--
-- ACOUSTICS: all environment simulation (wall occlusion muffle, sound-
-- through-the-doorway attenuation, per-room reverb) comes from the pure
-- SectorAcoustics module against the sector map — NOT Roblox's native
-- Acoustic Simulation, which senses geometry via BasePart.AudioCanCollide on
-- real Parts and is therefore structurally blind in the 2-D view (no world
-- Parts exist there). Native simulation is explicitly disabled below so the
-- two views can never sound different.
--
-- Node graph:
--   per source:  AudioPlayer ->W-> AudioEqualizer (occlusion muffle)
--                            ->W-> AudioEmitter (in its own anchor Part)
--   master:      AudioListener.Output ->W-> AudioReverb ->W-> masterFader
--                (AudioFader) ->W-> AudioDeviceOutput
--   music:       two AudioPlayers (A/B crossfade slots) ->W-> musicFader
--                ->W-> masterFader  (non-spatial: never touches the listener)
--   UI one-shot: AudioPlayer ->W-> masterFader (non-spatial, temp)
local TweenService = game:GetService("TweenService")
local SoundService = game:GetService("SoundService")

local SectorAcoustics    = require(script.Parent.SectorAcoustics)
local SectorWorldBuilder = require(script.Parent.SectorWorldBuilder)

local AudioManager = {}
AudioManager.__index = AudioManager

local GROUP = "TDFrame"  -- AudioInteractionGroup: keeps this graph's
                         -- emitters/listener isolated from character voice
                         -- or any other audio the platform wires up

local SMOOTH_RATE     = 10    -- 1/s, exponential approach for gain/muffle/reverb
local STAGGER_N       = 4     -- sources re-Evaluated per frame (round-robin)
local SECTOR_RETRY    = 0.25  -- s between GetSectorAt rescans while in the void
local MUSIC_FADE      = 1.0   -- s music crossfade
local DUCK_VOLUME     = 0.25  -- ~-12 dB while paused
local DEFAULT_RADIUS  = 6     -- tiles, when a source record has no radius
local MUFFLE_HIGH_DB  = -30   -- eq HighGain at full muffle
local MUFFLE_MID_DB   = -12   -- eq MidGain at full muffle (LowGain stays 0 —
                              -- bass leaking through walls is the classic cue)

-- Reverb presets per SectorAcoustics.RoomAcoustics class: DecayTime (s),
-- WetLevel (dB). DryLevel stays 0 so preset switches never color the direct
-- path (occlusion/pan must come only from the per-source chain).
local REVERB_PRESETS = {
	tiny   = { decay = 0.3, wet = -20 },
	room   = { decay = 0.8, wet = -14 },
	hall   = { decay = 1.6, wet = -10 },
	cavern = { decay = 3.0, wet = -6 },
}

local PX_TO_STUDS = SectorWorldBuilder.SCALE  -- 0.25: map px -> world studs

local function makeAnchorPart(name, parent)
	local part = Instance.new("Part")
	part.Name         = name
	part.Size         = Vector3.new(0.1, 0.1, 0.1)
	part.Transparency = 1
	part.Anchored     = true
	part.CanCollide   = false
	part.CanQuery     = false
	part.CanTouch     = false
	part.Parent       = parent
	return part
end

local function wire(source, target)
	local w = Instance.new("Wire")
	w.SourceInstance = source
	w.TargetInstance = target
	w.Parent = target
	return w
end

-- Native Acoustic Simulation off — beta property, may not exist on every
-- client build, so every write is pcall-guarded.
local function disableAcousticSim(inst)
	pcall(function()
		inst.AcousticSimulationEnabled = false
	end)
end

function AudioManager.new(soundsConfig, spritesConfig)
	local self = setmetatable({}, AudioManager)
	self._sounds = soundsConfig
	self._sprites = spritesConfig

	local folder = Instance.new("Folder")
	folder.Name = "TDFrameAudio"
	folder.Parent = workspace
	self._folder = folder

	pcall(function()
		SoundService.AcousticSimulationEnabled = false
	end)

	-- Listener + master chain.
	self._listenerPart = makeAnchorPart("AudioListener", folder)
	local listener = Instance.new("AudioListener")
	listener.AudioInteractionGroup = GROUP
	disableAcousticSim(listener)
	listener.Parent = self._listenerPart
	self._listener = listener

	local reverb = Instance.new("AudioReverb")
	reverb.DryLevel = 0
	reverb.Parent = folder
	self._reverb = reverb

	local masterFader = Instance.new("AudioFader")
	masterFader.Volume = 1
	masterFader.Parent = folder
	self._masterFader = masterFader

	local deviceOut = Instance.new("AudioDeviceOutput")
	deviceOut.Parent = folder

	wire(listener, reverb)
	wire(reverb, masterFader)
	wire(masterFader, deviceOut)

	-- Music: two crossfade slots into their own fader, joining the master
	-- chain at the masterFader — AFTER the reverb (music is non-spatial and
	-- must never pick up the room's reverb tail) but BEFORE the duck, so
	-- pausing dips music and world audio together.
	local musicFader = Instance.new("AudioFader")
	musicFader.Volume = 1
	musicFader.Parent = folder
	wire(musicFader, masterFader)
	self._musicFader = musicFader
	self._musicSlots = {}
	for i = 1, 2 do
		local p = Instance.new("AudioPlayer")
		p.Looping = true
		p.Volume = 0
		p.Parent = folder
		wire(p, musicFader)
		self._musicSlots[i] = { player = p, cur = 0, target = 0 }
	end
	self._musicKey = nil
	self._musicActiveSlot = 1

	-- Per-source records, id-keyed (see LoadRoom). Namespaced string ids:
	-- "snd:<docId>" placed sound entities, "obj:<docId>" sprite-attached;
	-- "remote:<userId>" is reserved for future multiplayer footsteps.
	self._sources = {}
	self._sourceIds = {}   -- array mirror of keys, for round-robin staggering
	self._staggerIdx = 0

	self._map = nil
	self._adjacency = nil
	self._depths = nil
	self._listenerSector = nil
	self._sectorRetryT = 0
	self._reverbCur = { decay = REVERB_PRESETS.room.decay, wet = REVERB_PRESETS.room.wet }
	self._reverbTarget = { decay = REVERB_PRESETS.room.decay, wet = REVERB_PRESETS.room.wet }
	self._ducked = false

	return self
end

-- Resolves a Sounds config entry, warning (and returning nil) on unknown
-- keys and untouched "YOUR_..." placeholder templates — matching
-- SpriteManager's unknown-type warn-and-skip convention.
function AudioManager:_resolveSound(key)
	local cfg = self._sounds[key]
	if not cfg then
		warn("[TDFrame] audio: unknown Sounds key '" .. tostring(key) .. "'")
		return nil
	end
	if string.find(cfg.asset, "YOUR_", 1, true) then
		warn("[TDFrame] audio: Sounds entry '" .. key .. "' still has a placeholder asset id")
		return nil
	end
	return cfg
end

local function destroySource(self, id)
	local src = self._sources[id]
	if src then
		src.part:Destroy()  -- the whole per-source chain lives under the part
		self._sources[id] = nil
	end
end

-- Creates or updates one spatial source. rec: { key (Sounds key), x, y,
-- volume, radius }. Static-position by design (sound entities and sprites
-- never move at runtime; an editor drag flows back through LoadRoom's diff).
local function upsertSource(self, id, rec)
	local cfg = self:_resolveSound(rec.key)
	if not cfg then
		destroySource(self, id)
		return
	end

	local map = self._map
	local floorZ = map:GetHeightsAt(rec.x, rec.y) or 0
	local zPx = floorZ + 8
	local radius = rec.radius or DEFAULT_RADIUS
	local maxStuds = radius * 16 * PX_TO_STUDS
	local baseVolume = (cfg.volume or 1) * (rec.volume or 1)

	local src = self._sources[id]
	if src and src.key ~= rec.key then
		-- Different sound on the same id: rebuild (a fresh player must load
		-- the new asset anyway).
		destroySource(self, id)
		src = nil
	end

	if not src then
		local part = makeAnchorPart("Sound_" .. id, self._folder)

		local player = Instance.new("AudioPlayer")
		player.Asset = cfg.asset
		player.Looping = cfg.looped ~= false
		player.Parent = part

		local eq = Instance.new("AudioEqualizer")
		eq.Parent = part

		local emitter = Instance.new("AudioEmitter")
		emitter.AudioInteractionGroup = GROUP
		disableAcousticSim(emitter)
		emitter.Parent = part

		wire(player, eq)
		wire(eq, emitter)
		player:Play()

		src = {
			part = part, player = player, eq = eq, emitter = emitter,
			key = rec.key,
			curGain = 1, curMuffle = 0, targetGain = 1, targetMuffle = 0,
		}
		self._sources[id] = src
	end

	src.x, src.y, src.zPx = rec.x, rec.y, zPx
	src.sector = map:GetSectorAt(rec.x, rec.y)
	src.baseVolume = baseVolume
	src.player.Volume = baseVolume
	src.emitter:SetDistanceAttenuation({ [0] = 1, [maxStuds * 0.2] = 1, [maxStuds] = 0 })
	src.part.CFrame = CFrame.new(SectorWorldBuilder.ToWorld(rec.x, rec.y, zPx))
end

-- Rebuilds the source set for a (re)compiled map — DIFF-based by id, so a
-- commitDocumentEdit that didn't touch a given source never restarts its
-- loop (upsert updates position/volume in place). Also rebuilds the portal
-- adjacency (geometry may have changed) and handles the music bed.
function AudioManager:LoadRoom(map)
	self._map = map
	self._adjacency = SectorAcoustics.BuildAdjacency(map)
	self._depths = nil
	self._listenerSector = nil
	self._sectorRetryT = 0

	-- Desired set: placed sound entities + sprite-attached sounds.
	local desired = {}
	for _, s in ipairs(map.data.sounds or {}) do
		desired["snd:" .. s._docId] = { key = s.sound, x = s.x, y = s.y, volume = s.volume, radius = s.radius }
	end
	for _, obj in ipairs(map.data.objects or {}) do
		local spriteDef = self._sprites[obj.type]
		if spriteDef and spriteDef.sound then
			desired["obj:" .. obj._docId] = { key = spriteDef.sound, x = obj.x, y = obj.y }
		end
	end

	for id in pairs(self._sources) do
		if not desired[id] then
			destroySource(self, id)
		end
	end
	for id, rec in pairs(desired) do
		upsertSource(self, id, rec)
	end

	self._sourceIds = {}
	for id in pairs(self._sources) do
		self._sourceIds[#self._sourceIds + 1] = id
	end
	self._staggerIdx = 0

	-- Music: same key keeps playing untouched across map switches (seamless
	-- same-theme transitions); a changed key crossfades slots; nil fades out.
	local key = map.data.music
	if key ~= self._musicKey then
		self._musicKey = key
		local cfg = key and self:_resolveSound(key) or nil
		local active = self._musicSlots[self._musicActiveSlot]
		active.target = 0
		if cfg then
			local nextIdx = 3 - self._musicActiveSlot
			local slot = self._musicSlots[nextIdx]
			slot.player.Asset = cfg.asset
			slot.player.Volume = 0
			slot.cur = 0
			slot.target = cfg.volume or 1
			slot.player:Play()
			self._musicActiveSlot = nextIdx
		end
	end
end

-- Per-frame update — the only listener/acoustics driver. px/py/zPx are map
-- px (the same mover/look positions both renderers use); camCF is the FP
-- camera CFrame, or nil in the 2-D top-down view.
function AudioManager:Update(dt, px, py, zPx, camCF)
	if not self._map then
		return
	end
	local map = self._map

	-- Listener pose. FP: exactly the camera (position AND orientation, so
	-- head-turning pans). 2-D: position only, IDENTITY rotation — the
	-- top-down camera never rotates (screen-up is always map north), so ear
	-- space must be SCREEN space: LookVector -Z = map north = screen-up,
	-- RightVector +X = map east = screen-right, and a sound east of the
	-- player pans right no matter which way the sprite faces. Deliberately
	-- NOT facing2d-relative — that would flip left/right ears whenever the
	-- player faces south. This is the one place the two views' listeners
	-- differ, and it is by design, not an omission.
	if camCF then
		self._listenerPart.CFrame = camCF
	else
		self._listenerPart.CFrame = CFrame.new(SectorWorldBuilder.ToWorld(px, py, zPx))
	end

	-- Listener sector, self-tracked (PointInSector fast-path, then a full
	-- GetSectorAt scan). In the void (editor fly mode above the map) keep
	-- the last known sector and only rescan at a low rate — GetSectorAt is a
	-- full-map scan, not something to spam every frame while flying around.
	local si = self._listenerSector
	if si and map:PointInSector(si, px, py) then
		self._sectorRetryT = 0
	else
		self._sectorRetryT -= dt
		if self._sectorRetryT <= 0 then
			self._sectorRetryT = SECTOR_RETRY
			local found = map:GetSectorAt(px, py)
			if found and found ~= si then
				self._listenerSector = found
				self._depths = SectorAcoustics.SectorDepths(self._adjacency, found)
				local class = SectorAcoustics.RoomAcoustics(map, found)
				local preset = REVERB_PRESETS[class]
				self._reverbTarget.decay = preset.decay
				self._reverbTarget.wet = preset.wet
			end
		end
	end

	local a = 1 - math.exp(-dt * SMOOTH_RATE)

	-- Stagger: re-Evaluate a few sources per frame; a dozen sources means a
	-- full acoustics refresh every ~3 frames, and the per-frame cost stays
	-- flat as source counts grow.
	local n = #self._sourceIds
	if n > 0 and self._depths then
		local lx, ly, lz = px, py, zPx
		for _ = 1, math.min(STAGGER_N, n) do
			self._staggerIdx = self._staggerIdx % n + 1
			local src = self._sources[self._sourceIds[self._staggerIdx]]
			if src then
				local gain, muffle = SectorAcoustics.Evaluate(
					map, self._depths, lx, ly, lz, src.x, src.y, src.zPx, src.sector)
				src.targetGain, src.targetMuffle = gain, muffle
			end
		end
	end

	-- Smooth EVERY source EVERY frame (values move through the exponential
	-- approach, never jump — the anti-zipper-noise rule). Gain is applied on
	-- the PLAYER at the head of the chain — AudioEmitter has no Volume
	-- property (Studio-confirmed), and scaling the player scales everything
	-- downstream of it anyway.
	for _, src in pairs(self._sources) do
		src.curGain += (src.targetGain - src.curGain) * a
		src.curMuffle += (src.targetMuffle - src.curMuffle) * a
		src.player.Volume = src.baseVolume * src.curGain
		src.eq.HighGain = MUFFLE_HIGH_DB * src.curMuffle
		src.eq.MidGain = MUFFLE_MID_DB * src.curMuffle
	end

	-- Reverb toward the current room's preset. DecayTime/WetLevel are
	-- doc-verified AudioReverb members (no pcall needed — only the beta
	-- AcousticSimulationEnabled writes stay guarded).
	local rv = self._reverbCur
	rv.decay += (self._reverbTarget.decay - rv.decay) * a
	rv.wet += (self._reverbTarget.wet - rv.wet) * a
	self._reverb.DecayTime = rv.decay
	self._reverb.WetLevel = rv.wet

	-- Music crossfade ramp.
	local step = dt / MUSIC_FADE
	for _, slot in ipairs(self._musicSlots) do
		if slot.cur < slot.target then
			slot.cur = math.min(slot.target, slot.cur + step)
		elseif slot.cur > slot.target then
			slot.cur = math.max(slot.target, slot.cur - step)
		end
		slot.player.Volume = slot.cur
		if slot.cur == 0 and slot.target == 0 and slot.player.IsPlaying then
			slot.player:Stop()
		end
	end
end

-- Non-spatial one-shot on the master bus (UI blips, transitions). Unknown/
-- placeholder keys warn and no-op.
function AudioManager:PlayUI(key)
	local cfg = self:_resolveSound(key)
	if not cfg then
		return
	end
	local p = Instance.new("AudioPlayer")
	p.Asset = cfg.asset
	p.Volume = cfg.volume or 1
	p.Parent = self._folder
	wire(p, self._masterFader)
	p:Play()
	p.Ended:Once(function()
		p:Destroy()
	end)
	task.delay(30, function()  -- safety net for assets that never fire Ended
		if p.Parent then
			p:Destroy()
		end
	end)
end

-- Spatial one-shot at a map-px position. Occlusion is evaluated ONCE at
-- spawn (a blip is too short for per-frame tracking to matter).
function AudioManager:PlayAt(key, x, y, z)
	local cfg = self:_resolveSound(key)
	if not cfg or not self._map then
		return
	end
	local map = self._map
	local floorZ = map:GetHeightsAt(x, y) or 0
	local zPx = z or floorZ + 8

	local part = makeAnchorPart("OneShot", self._folder)
	part.CFrame = CFrame.new(SectorWorldBuilder.ToWorld(x, y, zPx))

	local p = Instance.new("AudioPlayer")
	p.Asset = cfg.asset
	p.Volume = cfg.volume or 1
	p.Parent = part
	local eq = Instance.new("AudioEqualizer")
	eq.Parent = part
	local emitter = Instance.new("AudioEmitter")
	emitter.AudioInteractionGroup = GROUP
	disableAcousticSim(emitter)
	emitter.Parent = part
	local maxStuds = DEFAULT_RADIUS * 16 * PX_TO_STUDS
	emitter:SetDistanceAttenuation({ [0] = 1, [maxStuds * 0.2] = 1, [maxStuds] = 0 })
	wire(p, eq)
	wire(eq, emitter)

	if self._depths then
		local lp = self._listenerPart.Position
		local lx, ly = lp.X / PX_TO_STUDS, lp.Z / PX_TO_STUDS
		local lz = (lp.Y - SectorWorldBuilder.Y_OFFSET) / PX_TO_STUDS
		local gain, muffle = SectorAcoustics.Evaluate(
			map, self._depths, lx, ly, lz, x, y, zPx, map:GetSectorAt(x, y))
		-- Gain rides the player, not the emitter (AudioEmitter has no
		-- Volume property — same rule as Update's smoothing loop).
		p.Volume = (cfg.volume or 1) * gain
		eq.HighGain = MUFFLE_HIGH_DB * muffle
		eq.MidGain = MUFFLE_MID_DB * muffle
	end

	p:Play()
	p.Ended:Once(function()
		part:Destroy()
	end)
	task.delay(30, function()
		if part.Parent then
			part:Destroy()
		end
	end)
end

-- Pause duck: the whole game mix (spatial + music + one-shots) dips to
-- ~-12 dB while paused — "held", not dead — and restores instantly on
-- unpause. Tweened, not stepped, per the no-zipper rule.
function AudioManager:SetDucked(ducked)
	if self._ducked == ducked then
		return
	end
	self._ducked = ducked
	TweenService:Create(self._masterFader, TweenInfo.new(0.15), {
		Volume = if ducked then DUCK_VOLUME else 1,
	}):Play()
end

function AudioManager:Destroy()
	self._folder:Destroy()
	self._sources = {}
	self._sourceIds = {}
end

return AudioManager
