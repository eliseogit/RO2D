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

--sprite MODE: the exact same idea, one config table over — makes a
Config/Sprites.luau entry (a decal-eligible one: real single `asset`, no
directions/frames/sheet) paintable as a whole tile, via Core/Tileset.luau's
SPRITE_PREFIX ("@sprite_") instead of TEXTURE_PREFIX:

    python3 tools/settileids.py --sprite test_object=88883333:256x256

Same WxH requirement, same idempotent update behavior, writes into
Config/Sprites.luau and shared/TDFrame/TileSurfaces/@sprite_<key>.model.json
instead. --texture and --sprite are mutually exclusive per invocation.

Idempotent — safe to re-run with corrected ids or dimensions, in any mode.
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TILESETS_CONFIG = os.path.join(ROOT, "shared", "TDFrame", "Config", "Tilesets.luau")
TEXTURES_CONFIG = os.path.join(ROOT, "shared", "TDFrame", "Config", "Textures.luau")
SPRITES_CONFIG = os.path.join(ROOT, "shared", "TDFrame", "Config", "Sprites.luau")
SURFACES = os.path.join(ROOT, "shared", "TDFrame", "TileSurfaces")
TEXTURE_PREFIX = "@texture_"  # must match Core/Tileset.luau's Tileset.TEXTURE_PREFIX
SPRITE_PREFIX = "@sprite_"    # must match Core/Tileset.luau's Tileset.SPRITE_PREFIX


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
    sprite_mode = "--sprite" in args
    if texture_mode and sprite_mode:
        raise SystemExit("--texture and --sprite are mutually exclusive — run one mode at a time")
    dim_mode = texture_mode or sprite_mode
    if dim_mode:
        args = [a for a in args if a not in ("--texture", "--sprite")]
    mode_flag = "--texture" if texture_mode else "--sprite"

    pairs = []
    for arg in args:
        if "=" not in arg:
            raise SystemExit(f"expected key=id, got {arg!r}")
        key, rest = arg.split("=", 1)
        if dim_mode:
            if ":" not in rest:
                raise SystemExit(
                    f"{mode_flag} needs a size too: {arg!r} "
                    "(expected key=assetid:WxH, e.g. brown_wooden_wall=88881111:512x256)")
            asset_part, size_part = rest.rsplit(":", 1)
            m = re.match(r"^(\d+)x(\d+)$", size_part.strip())
            if not m:
                raise SystemExit(f"not a WxH size: {size_part!r} in {arg!r}")
            pairs.append((key.strip(), normalize(asset_part), int(m.group(1)), int(m.group(2))))
        else:
            pairs.append((key.strip(), normalize(rest), None, None))

    if not pairs:
        if dim_mode:
            raise SystemExit(f"usage: settileids.py {mode_flag} <key>=<assetid>:<W>x<H> [...]")
        raise SystemExit("usage: settileids.py <key>=<assetid> [<key>=<assetid> ...]")

    os.makedirs(SURFACES, exist_ok=True)

    if dim_mode:
        config_path = TEXTURES_CONFIG if texture_mode else SPRITES_CONFIG
        table_name = "Textures" if texture_mode else "Sprites"
        prefix = TEXTURE_PREFIX if texture_mode else SPRITE_PREFIX
        config_rel = os.path.basename(config_path)

        src = open(config_path).read()
        for key, asset, w, h in pairs:
            block_re = re.compile(
                r'(' + table_name + r'\[' + re.escape(json.dumps(key)) + r'\]\s*=\s*\{)(.*?)(\n\})',
                re.S)
            match = block_re.search(src)
            if not match:
                raise SystemExit(
                    f"no {table_name}[{key!r}] entry found in Config/{config_rel} — "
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

            path = os.path.join(SURFACES, prefix + key + ".model.json")
            write_template(path, asset)
            print(f"  {key}: {asset} ({w}x{h})  -> Config/{config_rel} + {os.path.basename(path)}")

        open(config_path, "w").write(src)
        print(f"\nwrote {config_path}")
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
