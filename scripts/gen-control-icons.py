#!/usr/bin/env python3
"""Generate the control app icons (power ring on a solid background).

Deterministic and stdlib only: the same code always yields the same pixels.
Bump APP_VERSION in lambda/control/app.py and CACHE in static/sw.js whenever
the design changes.
"""

import argparse
import struct
import zlib
from pathlib import Path

BG = (15, 23, 42)
FG = (34, 197, 94)
SAMPLES = 4

# name -> (size, symbol outer radius as a fraction of the size)
ICONS = {
    "icon-192.png": (192, 0.30),
    "icon-512.png": (512, 0.30),
    # Maskable: the symbol stays well inside the central 80 % safe zone.
    "maskable-512.png": (512, 0.22),
    "apple-touch-icon-180.png": (180, 0.30),
}


def covered(x, y, cx, cy, r_out, r_in, half_bar):
    """True when the point lies on the power symbol."""
    dx, dy = x - cx, y - cy
    if abs(dx) <= half_bar and -r_out <= dy <= 0:
        return True  # vertical bar, through the ring gap
    d2 = dx * dx + dy * dy
    if not (r_in * r_in <= d2 <= r_out * r_out):
        return False
    return not (abs(dx) < half_bar * 2.2 and dy < 0)  # gap at the top


def render(size, radius_fraction):
    r_out = size * radius_fraction
    r_in = r_out * 0.78
    half_bar = size * 0.03
    cx = cy = size / 2
    near = r_out + 2
    rows = bytearray()
    for py in range(size):
        rows.append(0)  # filter: none
        for px in range(size):
            if abs(px + 0.5 - cx) > near or abs(py + 0.5 - cy) > near:
                rows += bytes(BG) + b"\xff"
                continue
            hits = 0
            for sy in range(SAMPLES):
                for sx in range(SAMPLES):
                    x = px + (sx + 0.5) / SAMPLES
                    y = py + (sy + 0.5) / SAMPLES
                    if covered(x, y, cx, cy, r_out, r_in, half_bar):
                        hits += 1
            total = SAMPLES * SAMPLES
            for bg, fg in zip(BG, FG):
                rows.append((bg * (total - hits) + fg * hits + total // 2) // total)
            rows.append(255)
    return bytes(rows)


def chunk(kind, data):
    body = kind + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)


def png(size, radius_fraction):
    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    pixels = render(size, radius_fraction)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(pixels, 9))
        + chunk(b"IEND", b"")
    )


def main():
    default = Path(__file__).resolve().parents[1] / "lambda" / "control" / "static" / "icons"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=default, help="output directory")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    for name, (size, fraction) in ICONS.items():
        (args.out / name).write_bytes(png(size, fraction))
        print(f"wrote {args.out / name}")


if __name__ == "__main__":
    main()
