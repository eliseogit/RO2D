# Adding your own tileset

End-to-end: a PNG of tiles on your disk → paintable art in the level editor.

Steps 1–2 are the ones that are easy to get wrong, and both are about the same
thing: **Roblox will not let you turn off texture filtering in 3-D.** There is no
`ResampleMode` on `MeshPart`, `SurfaceAppearance`, `Texture` or `Decal` — it
exists only on GUI `ImageLabel`/`ImageButton`, which is why the top-down view is
crisp and first person is not. A 16px tile stretched across several studs gets
bilinear-filtered into mush and nothing in the engine can stop it. The only
lever is to hand the GPU more texels to smear.

The top-down view's own crispness is a choice, not a given: it opts INTO hard
pixel edges (`Enum.ResamplerMode.Pixelated`) everywhere GUI resampling is
possible — the world raster, sprites, decals, the editor's tile preview, and
the palette thumbnails — via one switch,
`shared/TDFrame/Config/RenderSettings.luau`'s `topDownPixelated`. Flip it to
`false` to trade that crispness for Roblox's normal bilinear smoothing
instead, if a map's blockiness at low zoom bothers you more than the softness
would. One flag, read at label-creation time by all of them, so the whole
top-down view/editor always reads consistently either way.

---

## 1. Upscale the atlas with nearest-neighbour

```sh
python3 tools/nnscale.py Grass_Tiles_1.png Grass_Tiles_1@4x.png 4
```

Every source pixel becomes a 4×4 block of identical pixels. The art is
bit-identical — there is just more of it. **Nearest-neighbour is the whole
point**: any other resampling (bilinear, bicubic, Lanczos, "smooth") blurs the
art at export time, which is the exact problem being solved.

The script prints what it did, re-decodes its own output to prove nothing was
lost, and reports the alpha breakdown so you can see transparency survived:

```
256x160 -> 1024x640  (4x nearest-neighbour)  20 KB
verify: every pixel matches its source block
alpha: 35% fully transparent, 4% partial, 59% opaque
```

**Roblox caps uploads at 1024×1024.** Anything larger is downscaled on upload —
with filtering — leaving you worse off than the original. The script refuses and
tells you the largest factor that fits:

```
1600x1000 exceeds Roblox's 1024x1024 upload cap ...
The largest factor that fits this 400x250 image is 2x.
```

So pick the largest factor that stays inside 1024 in both axes. A 256×160 sheet
takes 4× exactly. A 512×512 sheet can only take 2×.

Python 3 only, no packages to install (it uses `zlib` from the standard
library). It needs an **8-bit RGBA non-interlaced PNG**, which is what every
editor produces by default for an image with transparency; if it complains,
re-export as PNG-24/32 with an alpha channel.

### Prefer a GUI?

Any editor can do this — the setting is what matters, not the tool:

| Editor | Where |
|---|---|
| Aseprite | Sprite → Sprite Size → Interpolation: **Nearest-neighbor** |
| Photoshop | Image → Image Size → Resample: **Nearest Neighbor (hard edges)** |
| GIMP | Image → Scale Image → Interpolation: **None** |
| Paint.NET | Image → Resize → Resampling: **Nearest Neighbor** |

Scale by a whole number (2×, 3×, 4×) — a fractional factor puts source pixels
across block boundaries and reintroduces exactly the softness you are removing.

### If the sheet is already bigger than 1024

Most bought tilesets are. `nnscale.py` will refuse, and so should you: an
oversized upload is **downscaled by Roblox, with filtering, at whatever
non-integer ratio makes it fit**. For pixel art that is worse than blurry — a
1920px sheet of 32px tiles squeezed to 1024 is a 0.533× resample, so the tiles
are 17.07px and *no longer a grid at all*. `PixelRect` would address fractional
tiles and every one would sample its neighbours' edges.

Such a sheet has to be **cut**, never shrunk:

```sh
python3 tools/atlassplit.py sheet.png out/myset --tile 32 --scale 2
```

It crops to the tile-aligned bounding box of the actual art, works out the
fewest pieces whose scaled size fits under the cap, cuts on tile boundaries
(never through a tile), skips pieces containing no art, and prints a
ready-to-paste `Tilesets.luau` block plus which source tiles each piece holds.

Each piece is a separate tileset: its own upload, its own registry entry, its
own `TileSurfaces` template. A visual group of tiles may end up split across two
pieces — only a palette-navigation nuisance, since every tile is addressed
independently anyway.

The shipped example is `schoolhorror_1..8`: a 1920×1024 sheet of 32px tiles,
cut into eight 896×1024 pieces at 2×.

## 2. Upload it

Roblox Creator Dashboard → Creations → Decals → upload the **upscaled** file.
Once it is approved, copy its asset id. Note that the id shown on the upload
page is sometimes the *Decal* id rather than the *Image* id; if the atlas
renders as a blank or wrong texture in game, that mismatch is the usual cause —
open the asset in Studio's Toolbox and take the id from there.

## 3. Register it in `Config/Tilesets.luau`

```lua
Tilesets["grass_1"] = {
    name     = "Grass Tiles 1",
    image    = "rbxassetid://133275643882597",
    imageW   = 1024,   -- the UPSCALED size
    imageH   = 640,
    tileW    = 64,     -- atlas px per tile: 16 x 4
    tileH    = 64,
    cellW    = 16,     -- WORLD px per painted cell — the ORIGINAL tile size
    cellH    = 16,
    autoGrid = true,   -- every cell paintable as "r<row>c<col>", no naming needed
    tiles    = {
        -- optional friendly aliases, e.g.
        -- grass_plain = { col = 0, row = 0, name = "Plain Grass" },
    },
}
```

**`tileW` is not `cellW`.** `tileW`/`tileH` say how big a tile is *in the image*;
`cellW`/`cellH` say how big a painted cell is *in the world*. Upscaling changes
the first and must not change the second — set `tileW = 64, cellW = 16` for a 4×
export of 16px art and nothing already painted moves. Forget `cellW` and every
painted cell in every map quadruples in size.

Columns and rows are derived from `imageW / tileW`, so there is no grid size to
keep in sync.

You can register a tileset **before** you have art: leave `image` out, or set it
to `"rbxassetid://YOUR_..._HERE"`. It stays fully paintable and renders as
per-tile colour swatches, so a level can be blocked out first and the artwork
pointed at later.

## 4. Add a transparency template — do not skip this

Tiles that intentionally cover only part of their cell — cliff edges, corners,
side blocks — rely on a transparent margin. A bare `MeshPart` texture renders
those texels as **opaque black**, so the tile comes out in a black box. Honoring
alpha needs a `SurfaceAppearance`, and its `ColorMap` property is Plugin-security
— a runtime script can never write it ("lacking capability Plugin"). So it is
*cloned* from a checked-in template instead.

Steps 3 and 4 are both one command once you have the ids:

```sh
python3 tools/settileids.py schoolhorror_1=88881111 schoolhorror_2=88882222 ...
```

That rewrites each key's `image` in `Tilesets.luau` **and** writes its
`TileSurfaces` template pointing at the same id. Doing it by hand is where the
two stop agreeing — and a template holding another tileset's id is the nastiest
failure mode here, because everything loads, nothing errors, and the tiles just
render with the wrong texture.

If you'd rather do it manually: create
`shared/TDFrame/TileSurfaces/<tileset key>.model.json`, matching the key in
`Tilesets.luau` exactly:

```json
{
  "className": "SurfaceAppearance",
  "properties": {
    "AlphaMode": "Transparency",
    "ColorMap": "rbxassetid://133275643882597"
  }
}
```

Same asset id as the tileset's `image`. Every tileset needs its own file; without
one the console warns and names the missing path, and the margins render opaque.

## 5. Paint

Run in Studio, `B` for the editor, `Y` for Surface Paint. The palette is on the
right, with four tabs:

- **Tiles** — the atlas workflow above. Click the header to cycle tilesets.
  `L` switches layer (floor / ceiling / wall / floor background / wall
  background), `Shift+L` toggles clip-to-sector, `Shift` erases, `Alt`
  eyedrops. Wall background is first-person only, same as the wall layer
  itself — it lets a wall tile's transparent margin show an EXPLICITLY
  chosen texture instead of defaulting to the wall's own assigned one
  (unlike floor background, this isn't fixing a black/void gap — a wall
  already shows its own texture behind any painted tile for free — it's
  purely for choosing something else there).
- **Textures** — paint a `Config/Textures.luau` entry directly as a whole
  tile, skipping the atlas grid entirely. See step 6 below for what an entry
  needs before it shows up here.
- **Decals** — paint a decal-eligible `Config/Sprites.luau` entry as a whole
  tile, the same way the Textures tab paints a `Config/Textures.luau` one.
  See step 7 below. This does NOT place a decal entity — for that, press `5`
  at the cursor/crosshair (inherits the surface's own texture; change it
  afterward via the property panel's texture picker).
- **Colors** — paint a flat color from `Config/Colors.luau`'s named preset
  list, no texture asset needed at all. Renders correctly in the top-down
  view, the editor preview, and the palette itself — **first-person support
  isn't built yet**: a color-painted cell simply doesn't appear when
  compiling first-person geometry, same as leaving a cell unpainted. Add
  more presets to `Config/Colors.luau` (just a `name` + 6-digit `hex`, no id,
  no dimensions, no `TileSurfaces` template — a color is self-describing).

`X` exports the map; paste everything between the `=== Export ===`/`=== End
Export ===` markers over the WHOLE matching `World/*.luau` file — the printed
block is a complete file on its own (require line included), so this also
works for a brand new map that doesn't have an existing file to paste into
yet. **Painting is lost when the playtest ends unless you export.**

## 6. Paint a raw texture as a tile (skip the atlas)

For art that doesn't need a grid — a single seamless wall or floor texture,
say — register it once in `Config/Textures.luau` and it's paintable from the
palette's Textures tab, no `Tilesets.luau` entry at all:

```lua
Textures["brown_wooden_wall"] = {
    name  = "Brown Wooden Wall",
    asset = "rbxassetid://YOUR_ID_HERE",
}
```

Then run, with the texture's REAL pixel dimensions (Creator Dashboard shows
these, or check the source file before upload) — the same declaration a
`Tilesets.luau` entry already needs, and for the same reason: nothing here
can learn an image's size on its own:

```sh
python3 tools/settileids.py --texture brown_wooden_wall=YOUR_ID_HERE:512x256
```

One command does three things, mirroring step 3+4 above exactly: writes the
id into `asset`, writes `imageW`/`imageH` into the same entry, and writes
`shared/TDFrame/TileSurfaces/@texture_brown_wooden_wall.model.json` — without
that template the tile paints and renders fine in the 2-D top-down view (it
decodes the real texture directly, no template involved) but shows a console
warning and renders opaque in first person, the identical missing-template
behavior a `Tilesets.luau` entry gets when its own template is absent.

A texture with only `name`/`asset` (no `imageW`/`imageH`) is unaffected and
keeps working everywhere it already does — sector floor/ceiling/wall texture,
edge wall override, decal `tex` — it just doesn't appear in the Textures tab
until it declares its size.

Optional `cellW`/`cellH` on the same entry set the painted footprint in world
px (default 16, the standard tile size) if you want the texture to paint
larger than one cell — e.g. a big rug spanning 2×2 tiles.

## 7. Paint a sprite/decal image as a tile

The same idea as step 6, one config table over: a `Config/Sprites.luau`
entry with a single real `asset` (no `directions`/`frames`/`sheet`) is
paintable from the palette's Decals tab once it declares its real pixel
dimensions too:

```sh
python3 tools/settileids.py --sprite test_object=YOUR_ID_HERE:256x256
```

Writes `asset`/`imageW`/`imageH` into that `Sprites.luau` entry and
`shared/TDFrame/TileSurfaces/@sprite_test_object.model.json` — same
one-command shape as `--texture`, same missing-template behavior (fine in
2-D, warns and renders opaque in FP) if you skip it.

This is entirely separate from that same sprite's use as a placeable
object/billboard (`width`/`height`, `collision`, `interactable`, etc.) —
declaring `imageW`/`imageH` only adds "paintable as a tile" on top, nothing
about its existing behavior changes. A directional/animated/sheet sprite
(no single top-level `asset`) is never eligible, the same rule the Decals
tab and the property panel's own decal-texture picker already both use.

## 8. Start a new map

```sh
python3 tools/newmap.py Warehouse1
python3 tools/newmap.py Warehouse1 --size 320x320 --ceil-z 64
```

Writes `World/<Name>.luau` (one box sector, spawn at its center) and
registers it in `GameManager.luau` — a map that isn't in `GameManager`'s
`sectorMaps` list is invisible in-game even if it compiles cleanly, with no
error anywhere, so this is one command instead of two easy-to-half-forget
manual edits. Refuses to touch a `World/<Name>.luau` that already exists;
safe to re-run on a name whose file already exists to fill in a
`GameManager.luau` registration that's missing or only half-done.

In Studio: `B` for the editor, `N` cycles maps until the new one shows up,
then draw/paint as usual and `X` to export when done.

## 9. Show a split sheet as one tileset

A sheet cut into pieces by `atlassplit.py` shows up in the palette as one entry
per piece, and the cut lines follow Roblox's 1024px cap, not the art — one wall
set can end up across three pieces. A **full-sheet entry** puts them back
together: the palette shows the original sheet in its own layout, and you paint
from it directly.

```lua
Tilesets["schoolhorror"] = {
    name  = "School Horror (full sheet)",
    cellW = 16, cellH = 16,            -- must match every piece
    sheet = {
        cols = 60, rows = 32,          -- the ORIGINAL sheet's tile grid
        pieces = {                     -- where each piece sits; first match wins
            { set = "schoolhorror_1hi_00", col = 2, row = 0 },
            { set = "schoolhorror_1",      col = 2, row = 0 },
            -- ...
        },
        used = { ... },                -- from sheetmask.py, below
        regions = {},                  -- made in the editor, see below
    },
}
```

Piece `col`/`row` are the "source tile cols/rows" `atlassplit.py` printed for
that piece. Where two pieces overlap (a hi-res re-export of part of a piece),
list the one you want to win first.

Paint from a sheet stores **sheet** coordinates, and the engine looks up the
piece when the map compiles. So re-cutting or re-scaling the sheet later is
an edit to `pieces` — painted maps don't need migrating. The pieces stop
appearing in the palette's tileset list but keep working, so maps painted from
them before the sheet existed are unaffected; Alt+click on such a cell moves the
brush onto the sheet.

**Hide the empty cells.** The game can't read pixels out of an uploaded image,
so generate the `used` mask from the original PNG once:

```sh
python3 tools/sheetmask.py "Horror School CLIP FILE v1.4.png" --tile 32
```

**Regions** are optional named rectangles of the sheet. In the palette, drag
across tiles and click **Save** to name one; pick it from the region menu to
jump to it; **Edit** renames it or redraws it (drag a new rectangle, then
Enter); **Del** (click twice) removes it. Like paint, they last until you
export: `X` prints a `REGIONS:<sheet>` block for each sheet you changed —
paste it over the matching block in `Config/Tilesets.luau`.
