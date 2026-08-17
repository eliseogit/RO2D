#!/usr/bin/env python3
"""Nearest-neighbour PNG upscaler for tileset atlases.

    python3 tools/nnscale.py in.png out.png 4

Each source pixel becomes an NxN block of identical pixels. The art is
bit-identical — there is simply more of it — which is the entire point: Roblox
exposes no texture-filtering control on any 3-D surface, so a 16px tile
magnified across several studs is bilinear-filtered into mush with no switch to
turn it off. Giving the GPU more texels to work with is the only lever. See
tools/README.md for the full workflow and the 1024px upload cap.

Standard library only (zlib is built in), so there is nothing to install.
Accepts 8-bit RGBA non-interlaced PNGs, which is what every image editor
produces by default when the image has transparency. Verifies its own output
before exiting.
"""
import struct
import sys
import zlib


def paeth(a, b, c):
    """PNG's Paeth predictor: pick whichever neighbour the gradient points at."""
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def decode(path):
    """PNG -> (width, height, RGBA bytes). Undoes per-row filtering."""
    data = open(path, "rb").read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise SystemExit(f"{path}: not a PNG")
    w, h, depth, color, _, _, interlace = struct.unpack(">IIBBBBB", data[16:29])
    if (depth, color, interlace) != (8, 6, 0):
        raise SystemExit(
            f"{path}: need an 8-bit RGBA non-interlaced PNG "
            f"(got depth={depth} colorType={color} interlaced={interlace}).\n"
            "Re-export from your editor as PNG-24/32 with an alpha channel.")

    idat, i = b"", 8
    while i < len(data):
        length = struct.unpack(">I", data[i:i + 4])[0]
        if data[i + 4:i + 8] == b"IDAT":
            idat += data[i + 8:i + 8 + length]
        i += 12 + length
    raw = zlib.decompress(idat)

    bpp, stride = 4, w * 4
    out = bytearray(h * stride)
    pos = 0
    for y in range(h):
        ftype = raw[pos]
        pos += 1
        row = bytearray(raw[pos:pos + stride])
        pos += stride
        base = y * stride
        prior = out[base - stride:base] if y else bytearray(stride)
        for x in range(stride):
            left = row[x - bpp] if x >= bpp else 0
            up = prior[x]
            upleft = prior[x - bpp] if x >= bpp else 0
            v = row[x]
            if ftype == 1:
                v += left
            elif ftype == 2:
                v += up
            elif ftype == 3:
                v += (left + up) >> 1
            elif ftype == 4:
                v += paeth(left, up, upleft)
            row[x] = v & 0xFF
        out[base:base + stride] = row
    return w, h, out


def upscale(w, h, px, n):
    """Replicate every pixel into an n x n block. No interpolation, ever."""
    src_stride, dst_stride = w * 4, w * n * 4
    out = bytearray(h * n * dst_stride)
    for y in range(h):
        line = bytearray(dst_stride)
        for x in range(w):
            o = y * src_stride + x * 4
            pixel = px[o:o + 4]
            for k in range(n):
                d = (x * n + k) * 4
                line[d:d + 4] = pixel
        for k in range(n):
            r = (y * n + k) * dst_stride
            out[r:r + dst_stride] = line
    return w * n, h * n, out


def encode(path, w, h, px):
    """RGBA bytes -> PNG, filter type 0 (largest file, zero ambiguity)."""
    stride = w * 4
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        raw += px[y * stride:(y + 1) * stride]

    def chunk(tag, payload):
        return (struct.pack(">I", len(payload)) + tag + payload
                + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF))

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    png += chunk(b"IEND", b"")
    open(path, "wb").write(png)
    return len(png)


def main():
    if len(sys.argv) != 4:
        raise SystemExit("usage: nnscale.py <in.png> <out.png> <factor>")
    src, dst, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
    if n < 1:
        raise SystemExit("factor must be 1 or more")

    w, h, px = decode(src)
    W, H, up = upscale(w, h, px, n)

    # Roblox downscales anything larger on upload, which would undo the whole
    # exercise AND resample the art with the filtering this exists to avoid.
    if W > 1024 or H > 1024:
        best = min(1024 // w, 1024 // h)
        raise SystemExit(
            f"{W}x{H} exceeds Roblox's 1024x1024 upload cap — it would be "
            f"downscaled on upload and end up blurrier than the original.\n"
            f"The largest factor that fits this {w}x{h} image is {best}x.")

    size = encode(dst, W, H, up)
    print(f"{w}x{h} -> {W}x{H}  ({n}x nearest-neighbour)  {size / 1024:.0f} KB")

    # Verify losslessness rather than assuming it: every destination pixel must
    # equal the source pixel whose block it belongs to.
    w2, h2, back = decode(dst)
    assert (w2, h2) == (W, H)
    bad = 0
    for y in range(H):
        for x in range(W):
            s = px[(y // n) * w * 4 + (x // n) * 4:][:4]
            t = back[y * W * 4 + x * 4:][:4]
            if s != t:
                bad += 1
    print("verify:", "every pixel matches its source block" if bad == 0
          else f"{bad} MISMATCHES — do not upload this")
    if bad:
        raise SystemExit(1)

    opaque = sum(1 for i in range(3, len(up), 4) if up[i] == 255)
    clear = sum(1 for i in range(3, len(up), 4) if up[i] == 0)
    total = W * H
    print(f"alpha: {clear * 100 // total}% fully transparent, "
          f"{(total - clear - opaque) * 100 // total}% partial, "
          f"{opaque * 100 // total}% opaque")


if __name__ == "__main__":
    main()
