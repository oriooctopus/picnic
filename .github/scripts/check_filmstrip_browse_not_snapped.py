#!/usr/bin/env python3
"""Pixel check for test48FilmstripStaysWhereUserScrolledOnCountOnlyChange.

Regression: the deck filmstrip snapped back to the current photo while the
user was browsing it, whenever the strip's cell count changed under an
unchanged current photo (a remote album's downloads growing the loaded-only
list; here the hideSorted toggle going off).

Before shot: the user has flicked the strip away from the current photo, so no
white-bordered (current) cell may be visible (precondition; otherwise the
flick did not scroll and the test proves nothing).
After shot: after the count-only change, still no white-bordered cell may sit
near the viewport center. Old code re-centered on the current photo.

Same pixel method as check_filmstrip_current_cell_recentered.py (white
strokeBorder on BOTH edge columns of a segment).
Usage: check_filmstrip_browse_not_snapped.py <before.png> <after.png>
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_filmstrip_current_cell_recentered as m

MAX_CENTER_OFFSET_FRAC = m.MAX_CENTER_OFFSET_FRAC


def current_cells(path, label):
    im, px, (w, h) = m.load(path)
    bg = m.bg_color(px, w, h)
    fs = m.find_filmstrip(px, w, h, bg, below_y=int(h * 0.4))
    if fs is None:
        print(f"FAIL: could not find the filmstrip row in {path}")
        return None, w
    top, bottom, segs = fs
    print(f"[{label}] filmstrip band y=[{top},{bottom}], {len(segs)} thumbnails")
    cells = []
    for i, (x0, x1) in enumerate(segs):
        left = m.col_white_frac(px, x0 + 2, top, bottom)
        right = m.col_white_frac(px, x1 - 2, top, bottom)
        if left >= m.MIN_EDGE_WHITE_FRAC and right >= m.MIN_EDGE_WHITE_FRAC:
            cells.append((i, (x0 + x1) / 2))
    print(f"[{label}] white-bordered cells: {cells}")
    return cells, w


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    before, w = current_cells(sys.argv[1], "before")
    if before is None:
        return 1
    if before:
        print("FAIL: precondition: the current cell is still visible after the manual flick, "
              "so the strip was not scrolled away from the current photo")
        return 1
    after, w = current_cells(sys.argv[2], "after")
    if after is None:
        return 1
    for i, cx in after:
        frac = abs(cx - w / 2) / w
        if frac <= MAX_CENTER_OFFSET_FRAC:
            print(f"FAIL: after the count-only change the current cell seg[{i}] is {frac:.1%} of the "
                  "width from the center: the strip snapped back while the user was browsing it")
            return 1
    print("PASS: strip stayed where the user scrolled it")
    return 0


if __name__ == "__main__":
    sys.exit(main())
