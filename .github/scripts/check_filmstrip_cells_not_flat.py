#!/usr/bin/env python3
"""Stricter flat-gray check for the cold-open filmstrip regression.

check_filmstrip_content.py samples each cell with a 3px inset, which picks up
the rounded-corner edge pixels and the current-photo white stroke, so a cell
that is entirely the placeholder fill (Color(white: 0.15) = 38,38,38) still
reads stddev 5-80 and passes. This samples only the central region of each
cell (inset well past the corner radius and stroke) and fails if any cell is
flat (stddev < MIN_STDDEV) or is the placeholder gray.

Usage: check_filmstrip_cells_not_flat.py <screenshot.png>
Exit 0 on PASS, 1 on FAIL.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_filmstrip_content as base  # noqa: E402

INSET_X = 18
INSET_Y = 30
MIN_STDDEV = 4.0
PLACEHOLDER = 38


def main():
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <screenshot.png>")
        return 2
    path = sys.argv[1]
    im, px, (w, h) = base.load(path)
    bg = base.bg_color(px, w, h)
    fs = base.find_filmstrip(px, w, h, bg, below_y=int(h * 0.4))
    if fs is None:
        print(f"FAIL: could not find the filmstrip row in {path}")
        return 1
    top, bottom, segs = fs
    print(f"Filmstrip row: y=[{top},{bottom}] ({len(segs)} cells found)")
    flat = []
    for i, (x0, x1) in enumerate(segs):
        samples = []
        for x in range(x0 + INSET_X, x1 - INSET_X, 2):
            for y in range(top + INSET_Y, bottom - INSET_Y, 2):
                r, g, b = px[x, y]
                samples.append((r + g + b) / 3)
        sd = base.stddev(samples)
        mean = sum(samples) / len(samples)
        print(f"  cell[{i}] center stddev={sd:.2f} mean={mean:.1f}")
        if sd < MIN_STDDEV or abs(mean - PLACEHOLDER) < 3 and sd < 10:
            flat.append(i)
    if flat:
        print(f"FAIL: cell(s) {flat} are flat placeholder gray (center stddev < {MIN_STDDEV}) — thumbnails never loaded")
        return 1
    print("PASS: every filmstrip cell shows photo content in its center")
    return 0


if __name__ == "__main__":
    sys.exit(main())
