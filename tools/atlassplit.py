#!/usr/bin/env python3
"""Split a tileset atlas that is too big for Roblox into uploadable pieces.

    python3 tools/atlassplit.py sheet.png out/schoolhorror --tile 32 --scale 2

Roblox caps uploaded images at 1024x1024 and DOWNSCALES anything larger, with
filtering, at a non-integer ratio. For pixel art that is worse than blurry: a
32px tile grid resampled to 0.53x is no longer a 32px tile grid at all, so the
engine's PixelRect math would sample across tile boundaries and every tile would
come out smeared with its neighbours. A sheet wider or taller than 1024 must be
CUT, not shrunk.

Cutting always happens on tile boundaries, so no individual tile is ever split.
A logical group of tiles (one room's wall set, say) may land across two pieces —
that is only a palette-navigation inconvenience, since every tile is addressed
independently anyway.

Fully-empty pieces are skipped, and by default the sheet is first cropped to the
tile-aligned bounding box of its actual content.

Prints a ready-to-paste Config/Tilesets.luau block for every piece it writes.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from nnscale import decode, encode  # noqa: E402

MAX = 1024  # Roblox's upload cap, both axes


def crop(w, h, px, x0, y0, x1, y1):
    """Sub-rectangle as fresh RGBA bytes. Row slicing, not per-pixel."""
    cw = x1 - x0
    out = bytearray((y1 - y0) * cw * 4)
    for y in range(y0, y1):
        s = (y * w + x0) * 4
        d = (y - y0) * cw * 4
        out[d:d + cw * 4] = px[s:s + cw * 4]
    return cw, y1 - y0, out


def upscale(w, h, px, n):
    """Nearest-neighbour by whole-pixel replication. See nnscale.py."""
    if n == 1:
        return w, h, px
    dst_stride = w * n * 4
    out = bytearray(h * n * dst_stride)
    for y in range(h):
        row = px[y * w * 4:(y + 1) * w * 4]
        line = bytearray()
        for x in range(w):
            line += row[x * 4:x * 4 + 4] * n   # repeat one pixel n times
        for k in range(n):
            r = (y * n + k) * dst_stride
            out[r:r + dst_stride] = line
    return w * n, h * n, out


def tile_has_art(w, px, tx, ty, t):
    for y in range(ty * t, ty * t + t):
        b = y * w * 4
        for x in range(tx * t, tx * t + t):
            o = b + x * 4
            if px[o + 3] > 8 and (px[o] > 8 or px[o + 1] > 8 or px[o + 2] > 8):
                return True
    return False


def chunk_count(total_tiles, tile, scale):
    """Fewest equal pieces whose scaled pixel size fits under the cap."""
    n = 1
    while (-(-total_tiles // n)) * tile * scale > MAX:
        n += 1
    return n


def main():
    args = sys.argv[1:]
    if len(args) < 2:
        raise SystemExit(
            "usage: atlassplit.py <in.png> <out-prefix> "
            "[--tile N] [--scale N] [--no-crop]")
    src, prefix = args[0], args[1]
    tile = int(args[args.index("--tile") + 1]) if "--tile" in args else 32
    scale = int(args[args.index("--scale") + 1]) if "--scale" in args else 1
    docrop = "--no-crop" not in args

    w, h, px = decode(src)
    if w % tile or h % tile:
        raise SystemExit(
            f"{w}x{h} is not a whole number of {tile}px tiles "
            f"({w / tile} x {h / tile}). Check --tile.")
    cols, rows = w // tile, h // tile
    print(f"source: {w}x{h} = {cols} x {rows} tiles of {tile}px")

    used = [[tile_has_art(w, px, tx, ty, tile) for tx in range(cols)]
            for ty in range(rows)]
    live = [(tx, ty) for ty in range(rows) for tx in range(cols) if used[ty][tx]]
    if not live:
        raise SystemExit("the sheet is entirely empty")

    ox0 = min(t[0] for t in live)
    oy0 = min(t[1] for t in live)
    ox1 = max(t[0] for t in live) + 1
    oy1 = max(t[1] for t in live) + 1
    if docrop and (ox0, oy0, ox1, oy1) != (0, 0, cols, rows):
        print(f"cropping to content: tile cols {ox0}..{ox1 - 1}, "
              f"rows {oy0}..{oy1 - 1}")
        w, h, px = crop(w, h, px, ox0 * tile, oy0 * tile, ox1 * tile, oy1 * tile)
        used = [row[ox0:ox1] for row in used[oy0:oy1]]
        cols, rows = ox1 - ox0, oy1 - oy0
    else:
        ox0 = oy0 = 0

    ncx = chunk_count(cols, tile, scale)
    ncy = chunk_count(rows, tile, scale)
    cw = -(-cols // ncx)   # tiles per piece, last one may be shorter
    ch = -(-rows // ncy)
    print(f"{scale}x upscale needs {ncx} x {ncy} pieces "
          f"of up to {cw} x {ch} tiles ({cw * tile * scale}x{ch * tile * scale} px)\n")

    os.makedirs(os.path.dirname(prefix) or ".", exist_ok=True)
    blocks, written = [], 0
    for ry in range(ncy):
        for rx in range(ncx):
            tx0, ty0 = rx * cw, ry * ch
            tx1, ty1 = min(tx0 + cw, cols), min(ty0 + ch, rows)
            if not any(used[ty][tx]
                       for ty in range(ty0, ty1) for tx in range(tx0, tx1)):
                print(f"  skip piece {rx},{ry} — no art in it")
                continue
            pw, ph, pxc = crop(w, h, px, tx0 * tile, ty0 * tile,
                               tx1 * tile, ty1 * tile)
            sw, sh, spx = upscale(pw, ph, pxc, scale)
            name = f"{prefix}_{rx}{ry}.png"
            size = encode(name, sw, sh, spx)
            written += 1
            key = f"{os.path.basename(prefix)}_{rx}{ry}"
            print(f"  {os.path.basename(name)}: {sw}x{sh} "
                  f"({tx1 - tx0}x{ty1 - ty0} tiles, {size / 1024:.0f} KB) "
                  f"= source tile cols {ox0 + tx0}..{ox0 + tx1 - 1}, "
                  f"rows {oy0 + ty0}..{oy0 + ty1 - 1}")
            blocks.append((key, sw, sh))

    if not written:
        raise SystemExit("nothing written")

    cell = tile  # world px per painted cell; see the note printed below
    print("\n--- paste into Config/Tilesets.luau ---")
    for key, sw, sh in blocks:
        print(f'''
Tilesets["{key}"] = {{
    name     = "{key}",
    image    = "rbxassetid://REPLACE_AFTER_UPLOAD",
    imageW   = {sw},
    imageH   = {sh},
    tileW    = {tile * scale},
    tileH    = {tile * scale},
    cellW    = {cell},
    cellH    = {cell},
    autoGrid = true,
    tiles    = {{}},
}}'''.rstrip())
    print(f"""
--- and one TileSurfaces template per piece ---
shared/TDFrame/TileSurfaces/<key>.model.json:
  {{"className":"SurfaceAppearance",
   "properties":{{"AlphaMode":"Transparency","ColorMap":"rbxassetid://..."}}}}

cellW/cellH is set to {cell} (the ORIGINAL tile size), so a painted cell keeps
the world footprint the art was drawn for and the upscale changes nothing but
sharpness. Lower it to make tiles smaller in the world AND proportionally
crisper: at cellW={cell} this art carries {tile * scale / cell:g} texels per world px,
at cellW={cell // 2} it carries {tile * scale / (cell // 2):g}.""")


if __name__ == "__main__":
    main()
