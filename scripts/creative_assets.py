#!/usr/bin/env python3
"""Render the App Store product page header and search results images.

Both show the iPhone and Apple Watch remotes on the screenshot glow
background, built from the cached en-US captures in
`$TMPDIR/auto-screenshots`. They carry no text, so one image serves every
locale.

Usage:
    python3 scripts/creative_assets.py [OUT_DIR]   # default: scripts/creative-assets
    GUIDE=1 python3 scripts/creative_assets.py     # outline Apple's safe area
"""

import os
import sys
import tempfile
from pathlib import Path

import frame_screenshots as fs

HERE = Path(__file__).resolve().parent
CAPTURES = Path(tempfile.gettempdir()) / "auto-screenshots"

PHONE_ASPECT = 1320 / 2868
WATCH_ASPECT = 416 / 496


def capture(device: str, name: str) -> str:
    root = CAPTURES / device / "en-US.export"
    for path in sorted(root.rglob(f"en-US{name}_*.png")):
        return path.as_uri()
    raise SystemExit(f"No en-US {name} capture for {device} under {root}")


def device_html(src, x, y, w, aspect, radius, bezel, z, shadow=1.0) -> str:
    h = w / aspect
    b = w * bezel
    r = w * radius
    return f"""<div style="position:absolute;left:{x - b}px;top:{y - b}px;width:{w}px;height:{h}px;padding:{b}px;
  border-radius:{r + b}px;background:linear-gradient(160deg,#3b3550,#121018 40%,#1d1a26);z-index:{z};
  box-shadow:0 {w * 0.05 * shadow}px {w * 0.16 * shadow}px rgba(8,4,30,0.55),0 {w * 0.012}px {w * 0.03}px rgba(8,4,30,0.4),
  inset 0 0 0 {max(2, b * 0.12)}px rgba(255,255,255,0.16);">
  <img src="{src}" style="display:block;width:{w}px;height:{h}px;border-radius:{r}px;"></div>"""


def page_html(size, devices, safe_area) -> str:
    w, h = size
    sx, sy, sw, sh = safe_area
    guide = ""
    if os.environ.get("GUIDE"):
        guide = f'<div style="position:absolute;left:{sx}px;top:{sy}px;width:{sw}px;height:{sh}px;outline:6px dashed red;z-index:99"></div>'
    return f"""<!DOCTYPE html><html><head><meta charset="utf-8"><style>
html, body {{ margin: 0; width: {w}px; height: {h}px; overflow: hidden; }}
body {{ position: relative; background:
  radial-gradient(ellipse 38% 75% at 50% 64%, rgba(139,98,255,0.85), rgba(139,98,255,0) 75%),
  linear-gradient(180deg, #2a1d5c 0%, #3a2780 55%, #4a32a3 100%); }}
</style></head><body>{''.join(devices)}{guide}</body></html>"""


# Each phone is tall enough that the channel row (third-party logos, which
# Apple bars from these assets) falls below the canvas.
def layout(size, safe_area, phone_w, phone_top, watch_w, gap):
    phone, watch = capture("iPhone 17 Pro Max", "1Primary"), capture("Apple Watch Series 11 (46mm)", "1Primary")
    w, _ = size
    px = (w - (phone_w + gap + watch_w)) / 2
    safe_mid = safe_area[1] + safe_area[3] / 2
    devices = [
        device_html(phone, px, phone_top, phone_w, PHONE_ASPECT, 0.13, 0.035, 3),
        device_html(watch, px + phone_w + gap, safe_mid - watch_w / WATCH_ASPECT / 2,
                    watch_w, WATCH_ASPECT, 0.22, 0.09, 2, 0.8),
    ]
    return page_html(size, devices, safe_area)


ASSETS = {
    "header-3840x1646": ((3840, 1646), (1097, 493, 1646, 661), 900, 300, 430, 150),
    "search-results-3840x2560": ((3840, 2560), (836, 765, 2168, 1030), 1240, 710, 560, 190),
}


def main() -> None:
    out_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "creative-assets"
    out_dir.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="roam-creative-"))
    suffix = "-guide" if os.environ.get("GUIDE") else ""
    for name, (size, safe, phone_w, phone_top, watch_w, gap) in ASSETS.items():
        html_path = work / f"{name}.html"
        html_path.write_text(layout(size, safe, phone_w, phone_top, watch_w, gap), encoding="utf-8")
        out = out_dir / f"{name}{suffix}.png"
        fs.render(str(html_path), str(out), size, str(work / f"profile-{name}"))
        print(out)


if __name__ == "__main__":
    main()
