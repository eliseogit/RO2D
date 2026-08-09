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
sh tests/sector-smoke.sh              # ~310 assertions across the whole engine
sh tests/sector-serialize-roundtrip.sh # SectorDocument:Serialize() fidelity
```

Both exit non-zero on failure. Run them before every commit — the engine's
geometry, movement, raycasting, acoustics and editor math are all covered here,
and this is the only automated check that exists (there is no CI yet).

### Adding tests: the 200-register ceiling

`tests/sector-asserts.luau` is appended to a large generated chunk, and Luau
caps a function at **200 local registers**. Top-level locals are never freed
before end-of-chunk, so the tail of the file has no headroom. New sections must
either sit mid-file or wrap their body:

```lua
do
    local run = function()
    -- a function body is a separate compilation unit with a fresh register frame
    end
    run()
end
```

Adding a module to `sector-smoke.sh` also costs one top-level register. The
convention is documented in-file at the SectorAcoustics section banner.

---

## Structure

```
shared/TDFrame/
  Config/     Sprites, Textures, Sounds, LightingConfig, Multiplayer
              (key-indexed registries; the KEY is the identity, not the asset id)
  Core/       the engine — see the pipeline below
  World/      authored maps (SectorFlat, SectorStep, SectorGauntlet)
  Player/     player animation frame tables
  Shared/     RemoteEvent definitions
client/       client entry + PrivateState store
server/       PlayerRegistry (room/position authority), StateForce, PrivateState
plugin/       legacy Studio plugin — targets the DELETED tile format; unused
tests/        headless suites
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
   `V` draw sector, `H` draw hole, `R` draw room, `1`-`6` place object /
   emitter / interactable / exit / decal / sound, `J` split edge, `C`/`P`
   copy-paste, `Delete` remove).
3. Press **X** to export. This serializes the live document to the console.
4. Paste the result over the corresponding `World/*.luau`, keeping the
   `compiled._document = B` tail.
5. Run `sh tests/sector-smoke.sh` — the shipped-map invariants will catch a
   spawn that has fallen into the void or geometry that fails to weld.

### The editor is Studio-only by construction

`GameManager` reads `RunService:IsStudio()` into `IS_STUDIO`, which gates both
the `"editing"` state's registration **and** the `B` keybind that enters it.
The editor is meant to be structurally absent from a published game, not merely
hidden.

## Multiplayer

Opt-in via `Config/Multiplayer.luau` (`Enabled`). When off, no remotes are
created and the single-player path is unchanged.

The current trust model is **cosmetic presence only**: remote players are
rendered from server-relayed position/facing and have `collision = false`, so
no remote input affects local movement, collision or map state. The server
relays position within a room and does not simulate. Room membership and
position are client-declared and only lightly validated — treat remote state as
untrusted decoration, not as game authority.
