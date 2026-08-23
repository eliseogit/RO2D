# RO2D / TDFrame

A Roblox game framework built on a **Doom-style sector engine**. One authored
world renders in two live-switchable views:

- **2-D top-down** — a GUI raster drawn onto a `ScreenGui` canvas
- **3-D first-person** — native `EditableMesh` geometry in `Workspace`

Press **G** in game to switch between them. Both views read the same compiled
map, so geometry, movement, lighting and audio are identical in each.

---

## ⚠️ This repository is not self-contained

The repo root is the **`src/` subtree** of a larger Rojo project. The build
tooling lives in the **parent directory and is not tracked here**:

```
2DProject/                    <-- NOT in git
├── default.project.json      <-- Rojo project file; $path entries read "src/..."
├── aftman.toml               <-- pins rojo 7.7.0-rc.1
├── rojo                      <-- vendored binary
└── src/                      <-- THIS REPOSITORY
    ├── client/  server/  shared/  plugin/  tests/
```

**A fresh clone cannot be built as-is.** To work on it you need to place the
clone at `<project>/src/` alongside a `default.project.json` whose paths point
at `src/shared`, `src/server`, `src/client` and
`src/plugin/MapEditor.server.luau`, mapping to `ReplicatedStorage.Shared`,
`ServerScriptService.Server`, `StarterPlayer.StarterPlayerScripts.Client` and
`Plugins` respectively.

The headless test suites below have **no such dependency** — they run against a
bare clone with only the Luau CLI installed.

---

## Running the game

```sh
aftman install                 # or use the vendored ./rojo
rojo build default.project.json -o 2DProject.rbxlx
rojo serve                     # then connect from the Rojo Studio plugin
```

Open the built place in Studio and press Play. The client entry point is
[`client/init.client.luau`](client/init.client.luau), which requires
`Shared.TDFrame.Core.GameManager` and calls `GameManager.Init()`. The server
entry point is [`server/init.server.luau`](server/init.server.luau); it only
does anything when `Config/Multiplayer.luau` has `Enabled = true`.

## Running the tests

Both suites are pure Luau — **no Studio, no Rojo, no Roblox runtime**. They
inline the engine modules under tiny Roblox-global shims and run them under the
[Luau CLI](https://github.com/luau-lang/luau) (`brew install luau`).

```sh
sh tests/sector-smoke.sh              # ~590 assertions across the whole engine
sh tests/sector-serialize-roundtrip.sh # SectorDocument:Serialize() fidelity
```

Both exit non-zero on failure. Run them before every commit — the engine's
geometry, movement, raycasting, acoustics and editor math are all covered here,
and this is the only automated check that exists (there is no CI yet).

### Mutation testing

An assertion that passes both before and after a deliberate break is not testing
anything. `tests/mutate.sh` breaks the implementation on purpose and reports
whether the suite noticed:

```sh
sh tests/mutate.sh shared/TDFrame/Core/SectorGeometry.luau \
    's|local z0 = math.max(quadZ0, cellZ0)|local z0 = cellZ0|' \
    "wall clip ignores the quad bottom"
```

It prints `caught (N)`, `SURVIVED`, or `NOT-APPLIED`, and always restores the
file. **`NOT-APPLIED` is why the script exists**: a `sed` with the wrong
indentation silently changes nothing, the suite passes, and the result looks
identical to a mutation that was correctly caught.

This has found a real gap in every stage of the surface-painting work. Note that
`SectorEditOverlay`, `SectorTopDown` and the rest of the Roblox-dependent UI are
not in the headless harness, so mutations there always survive — that is a
coverage boundary, not a test failure.

### Adding tests: the 200-register ceiling

`tests/sector-asserts.luau` is appended to a large generated chunk, and Luau
caps a function at **200 local registers**. Chunk-level locals are never freed
before end-of-chunk, so they accumulate for the whole file. New sections should
wrap their body:

```lua
do
    local run = function()
    -- a function body is a separate compilation unit with a fresh register frame
    end
    run()
end
```

`do ... end` alone is **not** enough — a bare block recycles registers between
blocks, but each block still sees the same small chunk-level budget. Only a
function body gets a fresh 200-register frame.

Adding a module to `sector-smoke.sh` costs a chunk-level register plus the
temporaries its inlined initializer needs, so budget a few rather than exactly
one.

**Measuring headroom** (do this before adding a module — don't guess):

```sh
# append N genuinely-live locals to the generated chunk and see if it still compiles
for i in $(seq 1 N); do echo "local __z$i = {$i}"; done >> chunk.luau
printf 'print('; for i in $(seq 1 N); do printf '__z%d[1]+' $i; done; echo '0)'
```

They must be **live at end of chunk** (used in that trailing `print`) — Luau
optimizes unused constant locals away, so a naive probe reports far more
headroom than exists. Current headroom is **~34** registers.

---

## Structure

```
shared/TDFrame/
  Config/     Sprites, Textures, Sounds, Tilesets, LightingConfig, Multiplayer
              (key-indexed registries; the KEY is the identity, not the asset id)
  Core/       the engine — see the pipeline below
  World/      authored maps (SectorFlat, SectorStep, SectorGauntlet)
  Player/     player animation frame tables
  Shared/     RemoteEvent definitions
client/       client entry + PrivateState store
server/       PlayerRegistry (room/position authority), StateForce, PrivateState
plugin/       legacy Studio plugin — targets the DELETED tile format; unused
tests/        headless suites + mutate.sh
tools/        nnscale.py (atlas upscaler) + the add-your-own-tileset guide
```

### The map pipeline

```
SectorDocument            live, mutable, ID-keyed. What the editor edits.
    │  :Compile(extra)    merges `extra` verbatim; entity lists need no builder change
    ▼
compiled table            plain data; also what a World/*.luau module returns
    │  SectorMap.new()    validates LOUDLY — bad geometry throws here, not at render
    ▼
SectorMap                 immutable runtime: sectors, linedefs, sidedefs, blockmap
    ├─ SectorGeometry / SectorMeshBuilder   → 3-D EditableMesh
    ├─ SectorTopDown / SectorRaycaster      → 2-D raster
    ├─ SectorMover                          → movement, steps, portals
    └─ SectorAcoustics / AudioManager       → occlusion, reverb, spatial audio
```

`GameManager.commitDocumentEdit` is the single mutate→recompile path. It is
`pcall`-guarded: a transiently invalid document (an open loop mid-drag) fails
safely and leaves the last-good map untouched.

Each `World/*.luau` module ends with:

```lua
compiled._document = B  -- the live SectorDocument, for the in-game level editor
return compiled
```

`_document` is attached to the single returned table because Roblox's
`require()` allows exactly one return value. `GameManager`'s boot loop reads it
to find the document backing each map.

---

## Map authoring

Maps are authored **in game**, not in the Studio plugin (`plugin/` is dead code
from the tile era and does not produce a usable format).

1. Run in Studio and press **B** to enter the level editor.
2. Edit geometry and entities (see the on-screen legend for the full keymap:
   `V` draw sector, `H` draw hole, `R` draw room, `1`-`7` place object /
   emitter / interactable / exit / decal / sound / camera cue, `J` split
   edge, `C`/`P` copy-paste, `Delete` remove).
3. Press **Y** for Surface Paint to paint per-cell art from a tileset, and
   **L** to cycle which surface the brush writes to (floor / ceiling / wall).
   Floors and ceilings paint in **both views** — drag over the map in 2-D, or
   hold the mouse and aim at that surface in first person. Walls are
   first-person only. `Shift` erases, `Alt` eyedrops. See below.
4. Press **X** to export. This serializes the live document to the console.
5. Paste the result over the corresponding `World/*.luau`, keeping the
   `compiled._document = B` tail.
6. Run `sh tests/sector-smoke.sh` — the shipped-map invariants will catch a
   spawn that has fallen into the void or geometry that fails to weld.

### Surface painting (tilesets)

Sector geometry stays authoritative for topology, collision, portals, heights
and wall boundaries. Painted tiles are a **visual surface layer over** it — a
sector's `floorTex` remains the fallback wherever no cell is painted, so maps
authored before this existed are unaffected.

**Adding your own tileset — including the nearest-neighbour upscale that keeps
pixel art from going blurry in first person — is written up step by step in
[`tools/README.md`](tools/README.md).**

Tilesets live in [`Config/Tilesets.luau`](shared/TDFrame/Config/Tilesets.luau):
one image holding a grid of tiles, with `imageW`/`imageH`, an optional
`tileW`/`tileH` (default 16), and named `tiles` entries carrying 0-based
`col`/`row`. Columns and rows are derived, not stored.

A painted cell stores the tileset KEY and the tile KEY — never an asset id and
never a column/row — so re-laying-out an atlas doesn't silently repaint every
map. This is the same key-indirection `Sprites`/`Sounds` use, and the opposite
of `Textures` (which stores raw ids).

An entry whose `image` is missing or still a `YOUR_..._HERE` placeholder is
**paintable anyway**: it renders as a per-tile colour swatch, so a level can be
blocked out before any artwork exists. Point `image` at the real atlas later and
the same map picks it up.

**Clipping.** By default a cell is cut to its sector's polygon, so paint can
never bleed past a wall, into a hole, or across a concave notch. That is right
for flooring and wrong for detail — a cliff lip or a grass tuft straddling a
boundary gets sliced in half mid-tile. `Shift+L` turns clipping off: cells then
render whole, and can be painted over open void entirely, anchored to the
nearest sector for their height and light. It is a per-cell property, so one map
mixes both freely. Purely visual either way — painting over void does not create
floor there, and the player falls straight through.

Unclipped *painting* is **2-D only**: first person paints by raycasting onto
a surface, and over void there is nothing to hit. Already-painted unclipped
cells still *render* in both views — `SectorMeshBuilder` draws them as an
unclipped quad in FP — it's only the act of creating one that needs 2-D.

An unclipped floor cell can also carry a **background tile**, painted on the
`L`-cycle's fourth layer (Floor Background) — requires a foreground tile at
that cell already. It's what shows through that tile's own transparent
margin instead of the map's flat void fill, and is 2-D-only in the same
sense: FP has no equivalent "flat backdrop" to replace, since a transparent
margin there just shows empty space.

**Three layers.** Floor and ceiling cells are addressed by GLOBAL grid
coordinates (`floor(worldX / cellW)`) plus an owning sector, so reshaping a
sector doesn't shift the art inside it. Cells that end up outside their sector
after an edit are **kept and reported**, never deleted —
`SectorDocument:ValidateTiles()` lists them (tagged by layer), and the renderers
clip them away until the sector covers them again.

A wall has no map-plane area, so wall cells use the wall's own frame instead:
`(sectorId, holeIndex, edgePos, part, cu, cv)`, where `part` is `mid` / `lower` /
`upper` — the three quad kinds a linedef can contribute — `cu` counts along the
edge from its first vertex and `cv` counts up from the painting sector's own
floor. Front and back of a shared boundary are separate surfaces, told apart by
which sector's edge addresses them.

Because a wall cell IS an `edgePos`, **`SectorDocument:SplitEdge` renumbers wall
cells as part of the split** — every cell past the split point follows its edge,
and the split edge's own cells are divided between the two halves by their
centres. Without that, splitting a painted wall would silently relocate art onto
a different wall.

Painted floors render in **both** views: the top-down raster composites them over
the sector floor, and first person clips each cell to its sector and maps it into
one atlas rectangle (`SectorGeometry.ClipCellToSector` + `SectorMeshBuilder`).
Ceilings and walls are 3-D only — the gameplay top-down view draws neither, and
the level editor's own 2-D view swaps to showing the ceiling layer while it is
armed. Cells inherit their surface's light everywhere.

Tiles with a transparent margin — cliff edges, corners, side blocks — show the
floor beneath rather than a black square. In 3-D that requires a
`SurfaceAppearance` cloned from
[`TDFrame/TileSurfaces/`](shared/TDFrame/TileSurfaces/README.md); **every new
tileset needs a matching template there**, or its transparent margins render
opaque (with a warning naming the missing file).

Painting is **session-only until exported**. Press `X` and paste over the
matching `World/*.luau`, same as any other edit — ending the playtest discards
unexported paint.

**Budget.** The binding constraint is Roblox's ~8 live `EditableMesh` per client.
`SectorMeshBuilder` emits one mesh group per distinct `(texture, light)` pair, so
every cell of one atlas at one light level shares a single group no matter which
layer it is on or how many are painted. `BuildPlan` reports `liveGroups` and
warns past the budget; painting from several atlases across several light levels
is where it bites.

### The editor is Studio-only by construction

`GameManager` reads `RunService:IsStudio()` into `IS_STUDIO`, which gates both
the `"editing"` state's registration **and** the `B` keybind that enters it.
The editor is meant to be structurally absent from a published game, not merely
hidden.

## Scripted camera control

`Core/CameraDirector.luau` is a pure, view-agnostic camera override shared by
both 2-D and FP: `PanTo(x, y, duration, opts?)` eases (smoothstep) the camera
to a map-space point, `Follow(duration)` eases it back onto the live player —
`duration = 0` is an instant cut either way. `opts` (`zoom?`, `z?`, `lookAtX?`,
`lookAtY?`) are independent optional channels: only the ones a call actually
sets are touched, so a 2-D-only pan (`opts.zoom`) never nudges FP eye height,
and vice versa. It's callable directly from script (`GameManager` owns the one
instance), and the level editor's **camera cue** entity (`7` in the keymap
above) is a thin authored wrapper over the same calls — place one, set its
target/duration/hold time in the property panel, and it fires `PanTo`
automatically when the player enters its radius, `Follow` when they leave (or
once `Hold Seconds` elapses, if set above 0). `Freeze Player` (on by default)
suspends movement/look for the duration and points FP at the cue's target;
turn it off for a purely decorative pan that doesn't interrupt play.

A per-map **default camera pose** (`SectorDocument:SetDefaultCameraPose`) is a
separate, simpler thing: where the 2-D camera *starts* on load instead of
snapping straight to spawn — the existing follow-lerp then eases onto the
player for free, for an establishing shot. 2-D only; FP's camera is the
player's eye by construction, and `spawnAngle` already covers initial facing
there.

## Multiplayer

Opt-in via `Config/Multiplayer.luau` (`Enabled`). When off, no remotes are
created and the single-player path is unchanged.

The current trust model is **cosmetic presence only**: remote players are
rendered from server-relayed position/facing and have `collision = false`, so
no remote input affects local movement, collision or map state. The server
relays position within a room and does not simulate. Room membership and
position are client-declared and only lightly validated — treat remote state as
untrusted decoration, not as game authority.
