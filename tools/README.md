# Adding your own tileset

End-to-end: a PNG of tiles on your disk → paintable art in the level editor.

Steps 1–2 are the ones that are easy to get wrong, and both are about the same
thing: **Roblox will not let you turn off texture filtering in 3-D.** There is no
`ResampleMode` on `MeshPart`, `SurfaceAppearance`, `Texture` or `Decal` — it
exists only on GUI `ImageLabel`/`ImageButton`, which is why the top-down view is
crisp and first person is not. A 16px tile stretched across several studs gets
bilinear-filtered into mush and nothing in the engine can stop it. The only
lever is to hand the GPU more texels to smear.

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

Create `shared/TDFrame/TileSurfaces/<tileset key>.model.json`, matching the key
in `Tilesets.luau` exactly:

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
right — click its header to cycle tilesets. `L` switches layer (floor / ceiling /
wall), `Shift+L` toggles clip-to-sector, `Shift` erases, `Alt` eyedrops.

`X` exports the map; paste the result over the matching `World/*.luau`, keeping
the `compiled._document = B` tail. **Painting is lost when the playtest ends
unless you export.**
