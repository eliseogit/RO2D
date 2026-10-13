#!/usr/bin/env python3
"""Create a new blank starter map: a World/<Name>.luau file with one box
sector, registered in GameManager.luau so it's actually loadable/editable.

    python3 tools/newmap.py Warehouse1
    python3 tools/newmap.py Warehouse1 --size 320x320 --ceil-z 64

Does three things, because doing them by hand is where they stop agreeing (see
the "world file creation gap" this closes: a map that compiles cleanly but
isn't in GameManager's sectorMaps array is simply invisible in-game, with no
error anywhere):

  1. Writes shared/TDFrame/World/<Name>.luau — a real SectorDocument, one
     rectangular sector, textured with known-good defaults (the same ids
     other starter maps already reference directly for floor/ceiling/wall —
     no painted tiles, so no TileSurfaces template is needed), spawn point at
     the box's center. Shape matches what SectorDocument:Serialize() itself
     would produce for an equivalent document, so a later real in-game
     export/re-paste stays a small diff, not a reformat.
  2. Adds `local <Name> = require(TDFrame.World.<Name>)` to GameManager.luau,
     right after the last existing map require.
  3. Adds `<Name>,` to GameManager.luau's `for _, mapData in
     ipairs({...}) do` sectorMaps list.

Refuses to touch an existing World/<Name>.luau — that's real authored
content, never silently overwritten. Safe to re-run on a name that already
has a file, though: each GameManager.luau edit is independently skipped if
already present rather than duplicated, so re-running after a manual partial
registration (or a previous newmap.py run) just fills in whatever's missing.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORLD_DIR = os.path.join(ROOT, "shared", "TDFrame", "World")
GAME_MANAGER = os.path.join(ROOT, "shared", "TDFrame", "Core", "GameManager.luau")

# Same three ids the existing starter maps (SectorStep, SchoolMap_MainFloor1,
# SchoolMap_Classroom1) already reference directly for an untextured-atlas
# base sector — "Wooden Floor" / "White Ceiling" / "brown_wooden_wall" in
# Config/Textures.luau.
DEFAULT_FLOOR_TEX = "rbxassetid://120460518749172"
DEFAULT_CEIL_TEX = "rbxassetid://114444719381176"
DEFAULT_WALL_TEX = "rbxassetid://92767799073559"

NAME_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_]*$")


def parse_size(s):
    m = re.match(r"^(\d+)x(\d+)$", s)
    if not m:
        raise SystemExit(f"not a WxH size: {s!r} (expected e.g. 256x256)")
    return int(m.group(1)), int(m.group(2))


def main():
    args = sys.argv[1:]
    if not args or args[0].startswith("-"):
        raise SystemExit(
            "usage: newmap.py <MapName> [--size WxH] [--ceil-z N] "
            "[--floor-tex ID] [--ceil-tex ID] [--wall-tex ID]")
    name = args[0]
    if not NAME_RE.match(name):
        raise SystemExit(
            f"not a valid map name: {name!r} — must be a bare Luau identifier "
            "(letters/digits/underscore, not starting with a digit): it becomes "
            "both the World/<name>.luau filename and a local variable name in "
            "GameManager.luau")

    width, height = 256, 256
    ceil_z = 48
    floor_tex, ceil_tex, wall_tex = DEFAULT_FLOOR_TEX, DEFAULT_CEIL_TEX, DEFAULT_WALL_TEX

    rest = args[1:]
    i = 0
    while i < len(rest):
        flag = rest[i]
        if flag == "--size" and i + 1 < len(rest):
            width, height = parse_size(rest[i + 1]); i += 2
        elif flag == "--ceil-z" and i + 1 < len(rest):
            ceil_z = int(rest[i + 1]); i += 2
        elif flag == "--floor-tex" and i + 1 < len(rest):
            floor_tex = rest[i + 1]; i += 2
        elif flag == "--ceil-tex" and i + 1 < len(rest):
            ceil_tex = rest[i + 1]; i += 2
        elif flag == "--wall-tex" and i + 1 < len(rest):
            wall_tex = rest[i + 1]; i += 2
        else:
            raise SystemExit(f"unknown or incomplete flag: {flag!r}")

    world_path = os.path.join(WORLD_DIR, name + ".luau")
    file_existed = os.path.exists(world_path)
    if file_existed:
        print(f"  {world_path} already exists — leaving it untouched, "
              "only checking GameManager.luau registration")
    else:
        spawn_x, spawn_y = width // 2, height // 2
        content = (
            'local SectorDocument = require(script.Parent.Parent.Core.SectorDocument)\n'
            f'local B = SectorDocument.new("{name}")\n\n'
            'B:Sector({\n'
            f'\tceilTex = "{ceil_tex}",\n'
            f'\tceilZ = {ceil_z},\n'
            f'\tfloorTex = "{floor_tex}",\n'
            '\tfloorZ = 0,\n'
            '\tpoints = {\n'
            '\t\t{0, 0},\n'
            f'\t\t{{{width}, 0}},\n'
            f'\t\t{{{width}, {height}}},\n'
            f'\t\t{{0, {height}}},\n'
            '\t},\n'
            f'\twallTex = "{wall_tex}",\n'
            '})\n\n'
            'local compiled = B:Compile({\n'
            '\tspawnAngle = 0,\n'
            f'\tspawnX = {spawn_x},\n'
            f'\tspawnY = {spawn_y},\n'
            '})\n'
            'compiled._document = B  -- the live SectorDocument, for the in-game level editor\n'
            'return compiled\n'
        )
        with open(world_path, "w") as f:
            f.write(content)
        print(f"wrote {world_path}  ({width}x{height} box, ceilZ={ceil_z})")

    src = open(GAME_MANAGER).read()
    changed = False

    require_line = f"local {name} = require(TDFrame.World.{name})"
    if require_line in src:
        print(f"  GameManager.luau already requires {name} — skipped")
    else:
        require_block = re.compile(r"(?:local \w+\s*= require\(TDFrame\.World\.\w+\)\n)+")
        m = require_block.search(src)
        if not m:
            raise SystemExit(
                "couldn't find the World-map require block in GameManager.luau "
                f"— add `{require_line}` there by hand")
        insert_at = m.end()
        src = src[:insert_at] + require_line + "\n" + src[insert_at:]
        changed = True
        print("  added require to GameManager.luau")

    array_re = re.compile(r"(for _, mapData in ipairs\(\{)(.*?)(\}\) do)", re.S)
    m = array_re.search(src)
    if not m:
        raise SystemExit(
            "couldn't find the sectorMaps ipairs({...}) list in GameManager.luau "
            f"— add `{name}` to it by hand")
    body = m.group(2)
    if re.search(r"\b" + re.escape(name) + r"\b", body):
        print(f"  {name} already in the sectorMaps list — skipped")
    else:
        new_body = body.rstrip()
        if not new_body.endswith(","):
            new_body += ","
        new_body += f"\n\t\t{name},\n\t"
        src = src[:m.start(2)] + new_body + src[m.end(2):]
        changed = True
        print("  added " + name + " to the sectorMaps list")

    if changed:
        open(GAME_MANAGER, "w").write(src)
        print(f"wrote {GAME_MANAGER}")
    else:
        print(f"{GAME_MANAGER} already fully registered — no changes needed")

    if not file_existed or changed:
        print(f'\nDone. In Studio: B (editor), then N cycles maps until "{name}" '
              "shows up.")


if __name__ == "__main__":
    main()
