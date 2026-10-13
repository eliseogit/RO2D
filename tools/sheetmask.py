#!/usr/bin/env python3
"""Print the used-cell mask for a full-sheet tileset entry.

    python3 tools/sheetmask.py "Horror School CLIP FILE v1.4.png" --tile 32

A running Roblox game cannot cheaply read pixels out of an uploaded image, so the
level editor's palette has no way to tell an empty atlas cell from a painted
one. This reads the ORIGINAL (unsplit, unscaled) sheet once, offline, and prints
one string per tile row: '#' where the cell has any visible pixel, '.' where it
is fully transparent. Paste the block into the sheet's `used` field in
Config/Tilesets.luau; the palette then draws only the '#' cells.

Coordinates are the original sheet's own tile grid, uncropped — the same grid
the sheet's `pieces` offsets are written in. A visible pixel is alpha > 8, the
same faint-pixel cutoff atlassplit.py uses, but colour is NOT checked: black art
(cracks, holes, outlines) is still art.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from nnscale import decode  # noqa: E402

ALPHA_MIN = 8


def cell_used(w, px, tx, ty, t):
    for y in range(ty * t, ty * t + t):
        b = y * w * 4
        for x in range(tx * t, tx * t + t):
            if px[b + x * 4 + 3] > ALPHA_MIN:
                return True
    return False


def main():
    args = sys.argv[1:]
    if not args:
        raise SystemExit("usage: sheetmask.py <sheet.png> [--tile N]")
    tile = int(args[args.index("--tile") + 1]) if "--tile" in args else 32

    w, h, px = decode(args[0])
    if w % tile or h % tile:
        raise SystemExit(
            f"{w}x{h} is not a whole number of {tile}px tiles. Check --tile.")
    cols, rows = w // tile, h // tile

    lines = []
    used = 0
    for ty in range(rows):
        row = "".join("#" if cell_used(w, px, tx, ty, tile) else "."
                      for tx in range(cols))
        used += row.count("#")
        lines.append(row)

    print(f"-- {cols} x {rows} cells, {used} used "
          f"({used * 100 // (cols * rows)}%)")
    print(f"cols = {cols},")
    print(f"rows = {rows},")
    print("used = {")
    for row in lines:
        print(f'\t"{row}",')
    print("},")


if __name__ == "__main__":
    main()
