#!/usr/bin/env python3
"""Fill in a tileset's (or texture's) uploaded asset id, and generate its
TileSurfaces template.

    python3 tools/settileids.py schoolhorror_1=88881111 schoolhorror_2=88882222 ...

An id may be a bare number or a full "rbxassetid://..." string.

Does two things per tileset key, because they must agree and doing them by hand
is where they stop agreeing:

  1. Rewrites that key's `image` in Config/Tilesets.luau.
  2. Writes shared/TDFrame/TileSurfaces/<key>.model.json pointing at the SAME id.

The second is what makes a tile's transparent margin cut out instead of rendering
as opaque black. SurfaceAppearance.ColorMap is Plugin-security, so a runtime
script can never assign it — SectorMeshBuilder clones this checked-in template
onto the MeshPart instead, which carries the property across without assigning
it. A template whose id does not match its tileset's is the classic failure:
everything loads, nothing errors, and the tiles render with the wrong texture.

--texture MODE: makes a Config/Textures.luau entry paintable as a whole tile
(Core/Tileset.luau's Tileset.FromTexture) instead of touching Config/Tilesets.luau.
Needs the texture's REAL pixel dimensions too — nothing in this pipeline can
learn an image's size on its own, the same reason a Tilesets.luau entry
declares imageW/imageH by hand — so each pair also carries a WxH:

    python3 tools/settileids.py --texture \\
        brown_wooden_wall=88881111:512x256 "Wooden Floor"=99992222:1024x1024

Writes/updates that key's `asset`, `imageW`, `imageH` in Config/Textures.luau,
and a template at shared/TDFrame/TileSurfaces/@texture_<key>.model.json — the
"@texture_" prefix is Core/Tileset.luau's own TEXTURE_PREFIX constant,
deliberately not a colon despite reading naturally that way, since this
string is also this file's own name and colons are forbidden in a Windows
filename.

Idempotent — safe to re-run with corrected ids or dimensions, in either mode.
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TILESETS_CONFIG = os.path.join(ROOT, "shared", "TDFrame", "Config", "Tilesets.luau")
TEXTURES_CONFIG = os.path.join(ROOT, "shared", "TDFrame", "Config", "Textures.luau")
SURFACES = os.path.join(ROOT, "shared", "TDFrame", "TileSurfaces")
TEXTURE_PREFIX = "@texture_"  # must match Core/Tileset.luau's Tileset.TEXTURE_PREFIX


def normalize(asset):
    a = asset.strip()
    if a.startswith("rbxassetid://"):
        a = a[len("rbxassetid://"):]
    if not a.isdigit():
        raise SystemExit(f"not an asset id: {asset!r} "
                         "(expected a number, or rbxassetid://<number>)")
    return "rbxassetid://" + a


def write_template(path, asset):
    with open(path, "w") as f:
        json.dump({
            "className": "SurfaceAppearance",
            "properties": {"AlphaMode": "Transparency", "ColorMap": asset},
        }, f, indent=2)
        f.write("\n")


def main():
    args = sys.argv[1:]
    texture_mode = "--texture" in args
    if texture_mode:
        args = [a for a in args if a != "--texture"]

    pairs = []
    for arg in args:
        if "=" not in arg:
            raise SystemExit(f"expected key=id, got {arg!r}")
        key, rest = arg.split("=", 1)
        if texture_mode:
            if ":" not in rest:
                raise SystemExit(
                    f"--texture needs a size too: {arg!r} "
                    "(expected key=assetid:WxH, e.g. brown_wooden_wall=88881111:512x256)")
            asset_part, size_part = rest.rsplit(":", 1)
            m = re.match(r"^(\d+)x(\d+)$", size_part.strip())
            if not m:
                raise SystemExit(f"not a WxH size: {size_part!r} in {arg!r}")
            pairs.append((key.strip(), normalize(asset_part), int(m.group(1)), int(m.group(2))))
        else:
            pairs.append((key.strip(), normalize(rest), None, None))

    if not pairs:
        if texture_mode:
            raise SystemExit(
                "usage: settileids.py --texture <key>=<assetid>:<W>x<H> [...]")
        raise SystemExit("usage: settileids.py <key>=<assetid> [<key>=<assetid> ...]")

    os.makedirs(SURFACES, exist_ok=True)

    if texture_mode:
        src = open(TEXTURES_CONFIG).read()
        for key, asset, w, h in pairs:
            block_re = re.compile(
                r'(Textures\[' + re.escape(json.dumps(key)) + r'\]\s*=\s*\{)(.*?)(\n\})',
                re.S)
            match = block_re.search(src)
            if not match:
                raise SystemExit(
                    f"no Textures[{key!r}] entry found in Config/Textures.luau — "
                    "add the entry first (name + asset), then re-run")

            def set_field(body, field, value):
                field_re = re.compile(r'(\b' + re.escape(field) + r'\s*=\s*)[^,\n]*')
                if field_re.search(body):
                    return field_re.sub(lambda m: m.group(1) + value, body, count=1)
                return body + "\n\t" + field + " = " + value + ","

            body = match.group(2)
            body = set_field(body, "asset", '"' + asset + '"')
            body = set_field(body, "imageW", str(w))
            body = set_field(body, "imageH", str(h))
            src = src[:match.start()] + match.group(1) + body + match.group(3) + src[match.end():]

            path = os.path.join(SURFACES, TEXTURE_PREFIX + key + ".model.json")
            write_template(path, asset)
            print(f"  {key}: {asset} ({w}x{h})  -> Config/Textures.luau + {os.path.basename(path)}")

        open(TEXTURES_CONFIG, "w").write(src)
        print(f"\nwrote {TEXTURES_CONFIG}")
        print(f"wrote {len(pairs)} template(s) to {SURFACES}")
        return

    src = open(TILESETS_CONFIG).read()
    for key, asset, _w, _h in pairs:
        # Two shapes are patchable, in this order:
        #   1. `<key> = "rbxassetid://..."` — an entry in an id table, which is
        #      how sheets split across several atlases keep their ids greppable.
        #   2. `Tilesets["<key>"] = { ... image = "..." }` — a hand-written block.
        # Anything else is reported rather than guessed at, because silently
        # patching the wrong line would point a tileset at another one's art.
        table_entry = re.compile(
            r'(\b' + re.escape(key) + r'\s*=\s*)"rbxassetid://[^"]*"')
        new, n = table_entry.subn(r'\1"' + asset + '"', src)
        if n == 0:
            literal = re.compile(
                r'(Tilesets\["' + re.escape(key) + r'"\]\s*=\s*\{.*?image\s*=\s*)"[^"]*"',
                re.S)
            new, n = literal.subn(r'\1"' + asset + '"', src)
        if n == 0:
            print(f"  ! no id entry found for {key} in Tilesets.luau — "
                  "wrote the template only, set `image` by hand")
        elif n > 1:
            raise SystemExit(
                f"{key} matched {n} id entries — refusing to guess which is meant")
        src = new

        path = os.path.join(SURFACES, key + ".model.json")
        write_template(path, asset)
        print(f"  {key}: {asset}"
              + (f"  -> Tilesets.luau + {os.path.basename(path)}" if n else ""))

    open(TILESETS_CONFIG, "w").write(src)
    print(f"\nwrote {TILESETS_CONFIG}")
    print(f"wrote {len(pairs)} template(s) to {SURFACES}")


if __name__ == "__main__":
    main()
