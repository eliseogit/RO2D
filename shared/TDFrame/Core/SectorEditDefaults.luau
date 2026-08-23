-- SectorEditDefaults: default field values for every level-editor "create"
-- action, one pure function per kind. Single source of truth so the 2-D
-- (SectorEditOverlay) and FP (GameManager) creation call sites can never
-- drift apart — both just call these and pass the result straight to the
-- matching SectorDocument:Add*/:Sector(). No Roblox APIs — headless-testable
-- like the rest of the sector pipeline.
local SectorEditDefaults = {}

-- "test_object" is the only shared/TDFrame/Config/Sprites.luau entry with a
-- real (non-placeholder) asset today — every other entry there is a template
-- with a "rbxassetid://YOUR_..._HERE" fake id. facing/dialogue/onInteract
-- are left unset: onInteract is a live function value and dialogue an array
-- of page strings, neither editable through the property panel (Phase 13's
-- deliberate scope boundary) — an object falls back to Sprites["test_object"]'s
-- own dialogue/onInteract until a future rich-editing pass exists.
function SectorEditDefaults.Object(x: number, y: number)
	return { type = "test_object", x = x, y = y }
end

-- Matches GameManager's own existing (e.radius or 6) / (e.intensity or 1)
-- fallback constants, so a freshly-placed emitter renders identically before
-- its first field edit.
function SectorEditDefaults.Emitter(x: number, y: number)
	return { x = x, y = y, radius = 6, intensity = 1 }
end

-- dialogue is required by convention (not asserted) and has no panel field
-- (same exclusion reasoning as Object's) — placeholder text, fixed up via
-- Export + hand-edit until a future rich-editing pass, same as objects.
function SectorEditDefaults.Interactable(x: number, y: number)
	return { x = x, y = y, dialogue = { "..." } }
end

-- targetMap left nil — GameManager's switchMap already warns-and-no-ops
-- safely on an unresolved target, so this is non-crashing by construction;
-- the panel's existing "Target Map" field is the intended fix-up.
function SectorEditDefaults.Exit(x: number, y: number)
	return { x = x, y = y, spawnX = x, spawnY = y }
end

-- Floor/ceiling decal creation (wall counterpart: DecalWall, below). Ceiling
-- decals still require Export + hand-edit. 2-D decal selection now covers
-- both surfaces (see SectorEditPicking2D.NearestDecal/DecalPosition), though
-- a wall decal is still only draggable via FP (see
-- SectorEditOverlay._isEntityDraggable). sectorId must already be resolved
-- by the caller (e.g. via
-- SectorEditPicking2D.SectorAt) — this module has no picking logic of its
-- own. 16 = one tile, matching SectorEditOverlay.BASE_GRID. tex defaults to
-- the containing sector's own floorTex (caller reads it off doc:GetSector)
-- rather than nil: SectorMeshBuilder groups geometry per (tex, light) pair,
-- and nil is the SAME group key every untextured floor/ceiling in the whole
-- map shares at that light level — an untextured decal doesn't render as
-- "no texture", it renders as a stray opaque quad merged into unrelated
-- sectors' flats. Inheriting the floor's own texture makes a fresh decal a
-- seamless, invisible copy of what's already there until the user edits its
-- Texture field, mirroring the "inherit from context" pattern
-- SectorEditDefaults.Sector already uses.
function SectorEditDefaults.Decal(x: number, y: number, sectorId: number, tex: string?)
	return { surface = "floor", sectorId = sectorId, x = x, y = y, width = 16, height = 16, tex = tex }
end

-- Wall counterpart to Decal above. sectorId/holeIndex/edgePos must already be
-- resolved by the caller (e.g. via SectorEditPicking2D.NearestEdge) — this
-- module has no picking logic of its own, same convention as Decal.
--
-- IMPORTANT asymmetry with Decal: floor decals store x,y as their CENTER
-- (SectorGeometry.DecalQuad offsets by ±width/2,±height/2), but here u,v are
-- the quad's BOTTOM-LEFT CORNER (DecalQuad's wall branch does
-- `u1 = u0 + width`, no centering). A caller that wants a wall decal
-- centered on a click/aim point must pass u,v already shifted by
-- -width/2,-height/2 — this constructor does not do that shifting itself,
-- mirroring how Decal already expects pre-resolved x,y rather than doing its
-- own picking.
function SectorEditDefaults.DecalWall(sectorId: number, holeIndex: number?, edgePos: number, u: number, v: number, tex: string?)
	return {
		surface = "wall", sectorId = sectorId, holeIndex = holeIndex, edgePos = edgePos,
		u = u, v = v, width = 16, height = 16, tex = tex,
	}
end

-- "test_loop" is the one Config/Sounds.luau entry seeded with a real (non-
-- placeholder) asset id today, same reasoning as Object's "test_object"
-- default above. radius in tiles (matches Emitter's convention — drives the
-- distance-attenuation curve), volume is a 0..1 multiplier on the config
-- entry's own base volume, so a fresh sound plays at the config's intended
-- loudness before its first edit.
function SectorEditDefaults.Sound(x: number, y: number)
	return { x = x, y = y, sound = "test_loop", volume = 1, radius = 6 }
end

-- targetX/targetY default to the cue's OWN position ("look at me" is the
-- common case — the panel's Target X/Y fields are the fix-up for panning
-- somewhere else). radius in tiles (matches Emitter/Sound's convention).
-- duration/returnDuration are seconds, not tiles. holdSeconds = 0 means
-- "hold exactly as long as the player stays inside the radius" (see
-- Core/CameraCues.ShouldRelease) — but freezePlayer defaults true below, and
-- a frozen player can't walk out to trigger that release, so an explicit
-- non-zero default here is the honest one; ShouldRelease's own duration+1
-- fallback exists as a safety net for a hand-authored 0, not as this
-- default's real behavior.
function SectorEditDefaults.CamCue(x: number, y: number)
	return {
		x = x, y = y, radius = 4, targetX = x, targetY = y,
		duration = 1, zoom = nil, holdSeconds = 2, returnDuration = 0.6,
		freezePlayer = true,
	}
end

-- inheritFrom (optional): a sector record as returned by doc:GetSector(id) —
-- when the caller had a sector selected at draw-start, its floorZ/ceilZ/
-- textures/light carry over, which reads much better for extending an
-- existing structure (e.g. an adjoining room at matching height/texture)
-- than a fixed fallback. Otherwise floorZ=0/ceilZ=16 (this codebase's own
-- established baseline — see SectorFlat.luau), untextured.
function SectorEditDefaults.Sector(points: { { number } }, inheritFrom)
	if inheritFrom then
		return {
			floorZ = inheritFrom.floorZ, ceilZ = inheritFrom.ceilZ,
			floorTex = inheritFrom.floorTex, ceilTex = inheritFrom.ceilTex,
			wallTex = inheritFrom.wallTex, light = inheritFrom.light,
			points = points,
		}
	end
	return { floorZ = 0, ceilZ = 16, points = points }
end

return SectorEditDefaults
