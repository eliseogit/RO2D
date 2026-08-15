# TileSurfaces

One `SurfaceAppearance` per tileset, named **exactly** after its
`Config/Tilesets.luau` key. `SectorMeshBuilder.Build` clones the matching one
onto each painted-tile MeshPart so the atlas's alpha channel actually cuts out
in first person.

## Why these exist as files instead of being created at runtime

`SurfaceAppearance.ColorMap` / `ColorMapContent` are **Plugin-security**. A
runtime script cannot write them:

```
The current thread cannot write 'ColorMap' (lacking capability Plugin)
```

Cloning an instance that *already* has the property set sidesteps that
completely — no assignment ever happens. Rojo writes the place file directly, so
it is not subject to runtime script security and can set the property from these
JSON models.

Without a template, painted tiles still render — a tile's transparent margin
(cliff edges, corners, side blocks) just comes out **opaque black** instead of
showing the floor beneath, and `Build` warns once naming the missing key.

## Adding one for a new tileset

Create `<tilesetKey>.model.json` alongside these:

```json
{
  "className": "SurfaceAppearance",
  "properties": {
    "AlphaMode": "Transparency",
    "ColorMap": "rbxassetid://YOUR_ATLAS_ID"
  }
}
```

`AlphaMode` must be `Transparency` — the default (`Overlay`) blends against the
surface instead of cutting out. Rojo migrates `ColorMap` to `ColorMapContent`
when it builds; write `ColorMap` here.

The filename is the contract: `grass_1.model.json` serves
`Tilesets["grass_1"]`. Renaming a tileset key means renaming its template too.

## Sector light still applies (verified 2026-08-12)

The open question when this landed was whether a `SurfaceAppearance` taking over
the part's surface would also defeat `part.Color`, which is where sector light
rides. **It does not** — Studio-verified: painted tiles dim with a dark sector
and render full-bright in a lit one, matching the floor around them.

That is what makes `SectorMeshBuilder`'s per-`(texture, light)` grouping
worthwhile rather than merely expensive. It is also why painting costs one extra
mesh group **per light level** instead of one per map: collapsing every painted
cell into a single group would be cheaper against the live-EditableMesh budget,
but tiles would then all render at one brightness. The budget cost is the price
of correct lighting, not an oversight.
