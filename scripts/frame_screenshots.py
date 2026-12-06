#!/usr/bin/env python3
"""Frame raw App Store captures as captioned marketing screenshots.

Each capture is laid out in HTML (violet gradient with a glow behind the device, headline, subline,
the screenshot below it) and rendered at the exact App Store Connect size by
headless Chrome. Captions and the per-device shot list live in
`screenshot-captions.json` next to this file.

Usage:
    python3 scripts/frame_screenshots.py EXPORT_DIR --locale en-US --size 6.9
    python3 scripts/frame_screenshots.py EXPORT_DIR --locale de-DE --size desktop --out /tmp/framed
"""

import argparse
import html
import json
import os
import re
import shutil
import struct
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
CAPTIONS_PATH = HERE / "screenshot-captions.json"
CHROME = os.environ.get(
    "ROAM_CHROME", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
)

# Accepted App Store Connect sizes per device-size key. An input already at
# one of these keeps its size; anything else gets the first entry of its
# orientation.
CANVASES: dict[str, list[tuple[int, int]]] = {
    "6.9": [(1320, 2868), (2868, 1320), (1290, 2796), (2796, 1290)],
    "6.5": [(1242, 2688), (2688, 1242), (1284, 2778), (2778, 1284)],
    "13": [(2064, 2752), (2752, 2064), (2048, 2732), (2732, 2048)],
    "Duo": [(1398, 2034), (2034, 1398), (2007, 2853), (2853, 2007)],
    "Watch46": [(416, 496), (496, 416)],
    "desktop": [(2880, 1800), (2560, 1600), (1440, 900), (1280, 800)],
    "3840_2160": [(3840, 2160)],
}

# Display corner radius as a fraction of the screenshot's shorter side.
CORNER_RADIUS = {
    "6.9": 0.13,
    "6.5": 0.11,
    "13": 0.035,
    "Duo": 0.045,
    "Watch46": 0.2,
    "desktop": 0.012,
    "3840_2160": 0.02,
}

LOCALE_ALIASES = {
    "en-US": "en",
    "ar-SA": "ar",
    "fr-FR": "fr",
    "de-DE": "de",
    "es-ES": "es",
    "es-MX": "es-419",
}
RTL_LANGUAGES = {"ar"}


@dataclass
class Caption:
    headline: str
    subline: str | None


@dataclass
class Layout:
    canvas: tuple[int, int]
    caption_box: tuple[float, float, float, float]
    shot_box: tuple[float, float, float, float]
    headline_px: float
    subline_px: float
    align: str


def load_manifest(path: Path = CAPTIONS_PATH) -> dict:
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def caption_language(locale_id: str, captions: dict) -> str:
    candidates = [locale_id, LOCALE_ALIASES.get(locale_id, ""), locale_id.split("-")[0]]
    for c in candidates:
        if c and c in captions:
            return c
    return "en"


def read_png_info(path: str) -> tuple[int, int, int]:
    """Width, height and PNG colour type from the IHDR chunk."""
    with open(path, "rb") as f:
        head = f.read(26)
    if head[:8] != b"\x89PNG\r\n\x1a\n" or head[12:16] != b"IHDR":
        raise ValueError(f"not a PNG: {path}")
    width, height = struct.unpack(">II", head[16:24])
    return width, height, head[25]


def pick_canvas(size_key: str, dims: tuple[int, int]) -> tuple[int, int]:
    accepted = CANVASES[size_key]
    if dims in accepted:
        return dims
    landscape = dims[0] > dims[1]
    for c in accepted:
        if (c[0] > c[1]) == landscape:
            return c
    return accepted[0]


def compute_layout(size_key: str, canvas: tuple[int, int], shot: tuple[int, int]) -> Layout:
    w, h = canvas
    aspect = w / h
    if size_key == "Watch46":
        cap = (0.06 * w, 0.035 * h, 0.88 * w, 0.2 * h)
        area = (0.06 * w, 0.26 * h, 0.88 * w, 0.71 * h)
        head, sub, align = 0.088 * w, 0.0, "center"
    elif aspect > 1.9:
        unit = h
        cap = (0.06 * w, 0.1 * h, 0.3 * w, 0.8 * h)
        area = (0.4 * w, 0.07 * h, 0.56 * w, 0.86 * h)
        head, sub, align = 0.085 * unit, 0.046 * unit, "start"
    elif aspect > 1:
        unit = h
        cap = (0.08 * w, 0.045 * h, 0.84 * w, 0.18 * h)
        area = (0.06 * w, 0.255 * h, 0.88 * w, 0.705 * h)
        head, sub, align = 0.068 * unit, 0.036 * unit, "center"
    else:
        unit = min(w, h * 0.62)
        cap = (0.07 * w, 0.035 * h, 0.86 * w, 0.18 * h)
        area = (0.07 * w, 0.235 * h, 0.86 * w, 0.73 * h)
        head, sub, align = 0.08 * unit, 0.042 * unit, "center"

    ax, ay, aw, ah = area
    scale = min(aw / shot[0], ah / shot[1])
    sw, sh = shot[0] * scale, shot[1] * scale
    if aspect > 1.9:
        shot_box = (ax + (aw - sw) / 2, ay + (ah - sh) / 2, sw, sh)
    else:
        shot_box = (ax + (aw - sw) / 2, ay, sw, sh)
    return Layout(canvas, cap, shot_box, head, sub, align)


FIT_SCRIPT = """
const cap = document.getElementById('cap');
const parts = [...cap.children];
function lines(el) {
  const lh = parseFloat(getComputedStyle(el).lineHeight);
  return el.getBoundingClientRect().height / lh;
}
function overflows(el, maxLines) {
  return el.scrollWidth > el.clientWidth + 1 || lines(el) > maxLines + 0.01;
}
for (const el of parts) {
  const maxLines = 2;
  let size = parseFloat(getComputedStyle(el).fontSize);
  const floor = size * 0.55;
  while (overflows(el, maxLines) && size > floor) {
    size *= 0.97;
    el.style.fontSize = size + 'px';
  }
}
const head = parts[0];
const headFloor = parseFloat(getComputedStyle(head).fontSize) * 0.8;
let guard = 0;
while (cap.scrollHeight > cap.clientHeight + 1 && guard++ < 60) {
  const shrink = parseFloat(getComputedStyle(head).fontSize) > headFloor ? [head] : parts;
  for (const el of shrink) {
    el.style.fontSize = parseFloat(getComputedStyle(el).fontSize) * 0.97 + 'px';
  }
}
"""


def build_html(layout: Layout, caption: Caption, shot_path: str, size_key: str, lang: str) -> str:
    w, h = layout.canvas
    cx, cy, cw, ch = layout.caption_box
    sx, sy, sw, sh = layout.shot_box
    radius = CORNER_RADIUS[size_key] * min(sw, sh)
    rtl = lang in RTL_LANGUAGES
    tight = lang not in RTL_LANGUAGES and lang not in ("zh-Hans", "vi")
    head_lh = 1.12 if tight else 1.3
    sub_lh = 1.28 if tight else 1.4
    tracking = "-0.022em" if tight else "0"
    align = layout.align if not rtl or layout.align == "center" else "start"
    shadow = max(2.0, 0.025 * min(w, h))
    border = max(1.0, 0.0012 * min(w, h))
    # Arabic glyphs sit small at a given px size next to Latin text.
    scale = 1.1 if rtl else 1.0
    head_px = layout.headline_px * scale
    sub_px = layout.subline_px * scale
    gap = 0.32 * sub_px
    sub_html = ""
    if caption.subline and layout.subline_px:
        sub_html = f'<p>{html.escape(caption.subline)}</p>'
    shot_url = Path(shot_path).resolve().as_uri()
    fonts = '-apple-system, "SF Pro Display", "SF Arabic", "Helvetica Neue", sans-serif'
    word_break = "normal"
    if lang.startswith("zh"):
        # Behind -apple-system Chrome falls back to Hiragino, whose Japanese
        # glyph forms are wrong for zh-Hans, so name PingFang SC first.
        fonts = '"SF Pro Display", "Helvetica Neue", "PingFang SC", sans-serif'
        word_break = "keep-all"
    return f"""<!DOCTYPE html>
<html lang="{lang}"><head><meta charset="utf-8"><style>
html, body {{ margin: 0; width: {w}px; height: {h}px; overflow: hidden; }}
body {{
  position: relative;
  background:
    radial-gradient(ellipse 75% 45% at 50% 70%, rgba(139, 98, 255, 0.75), rgba(139, 98, 255, 0) 75%),
    linear-gradient(180deg, #2a1d5c 0%, #3a2780 55%, #4a32a3 100%);
  color: #fff;
  font-family: {fonts};
  -webkit-font-smoothing: antialiased;
}}
#cap {{
  position: absolute; left: {cx}px; top: {cy}px; width: {cw}px; height: {ch}px;
  display: flex; flex-direction: column; justify-content: center;
  align-items: {'center' if align == 'center' else 'flex-start'};
  text-align: {align}; overflow: hidden; word-break: {word_break};
}}
h1 {{
  margin: 0; max-width: 100%; font-size: {head_px}px; font-weight: 700;
  line-height: {head_lh}; letter-spacing: {tracking}; text-wrap: balance;
}}
p {{
  margin: {gap}px 0 0; max-width: 100%; font-size: {sub_px}px; font-weight: 500;
  line-height: {sub_lh}; color: #cdc2f2; text-wrap: balance;
}}
img {{
  position: absolute; left: {sx}px; top: {sy}px; width: {sw}px; height: {sh}px;
  border-radius: {radius}px;
  box-shadow: 0 {shadow * 0.6}px {shadow * 2.2}px rgba(0, 0, 0, 0.6), 0 0 0 {border}px rgba(255, 255, 255, 0.12);
}}
</style></head><body>
<div id="cap" dir="{'rtl' if rtl else 'ltr'}"><h1>{html.escape(caption.headline)}</h1>{sub_html}</div>
<img src="{shot_url}">
<script>{FIT_SCRIPT}</script>
</body></html>
"""


def render(html_path: str, out_path: str, canvas: tuple[int, int], profile_dir: str) -> None:
    w, h = canvas
    cmd = [
        CHROME,
        "--headless",
        f"--screenshot={out_path}",
        f"--window-size={w},{h}",
        "--force-device-scale-factor=1",
        "--hide-scrollbars",
        "--force-color-profile=srgb",
        "--allow-file-access-from-files",
        "--virtual-time-budget=3000",
        "--no-first-run",
        "--no-default-browser-check",
        f"--user-data-dir={profile_dir}",
        Path(html_path).as_uri(),
    ]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    if result.returncode != 0 or not os.path.isfile(out_path):
        raise RuntimeError(f"Chrome failed for {html_path}: {result.stderr.strip()[-500:]}")
    width, height, colour_type = read_png_info(out_path)
    if (width, height) != canvas:
        raise RuntimeError(f"{out_path} rendered at {width}x{height}, expected {w}x{h}")
    # App Store Connect rejects screenshots with an alpha channel (colour
    # types 4 and 6). Chrome writes opaque RGB for an opaque page.
    if colour_type in (4, 6):
        raise RuntimeError(f"{out_path} has an alpha channel")


def _capture_pattern(locale_id: str) -> re.Pattern:
    return re.compile(
        rf"^{re.escape(locale_id)}(\d+)(.+?)_(\d+)_([0-9A-Fa-f-]+)\.(?:png|jpg|jpeg)$"
    )


def _manifest_name(name: str, wanted: list[str]) -> str | None:
    if name in wanted:
        return name
    # The Duo outer display overlaps its floating buttons with the content, so
    # only the inner display is listed.
    if name.endswith("Outer"):
        return None
    base = re.sub(r"Inner$", "", name)
    return base if base in wanted else None


def frame_export(
    export_dir: str,
    locale_id: str,
    device_size: str,
    out_dir: str | None = None,
    manifest: dict | None = None,
    workers: int = 4,
) -> str | None:
    """Frame the captures for one locale and device size.

    Writes `<locale><order><Name>_<n>_<uuid>.png` files, `order` being the
    shot's position in the manifest, into `out_dir` (a fresh temp directory
    by default) and returns that directory. Returns None when the device size
    has no manifest entry or nothing matched.
    """
    manifest = manifest or load_manifest()
    entries = manifest["devices"].get(device_size)
    if not entries or device_size not in CANVASES:
        return None
    wanted = [name for name, _ in entries]
    pattern = _capture_pattern(locale_id)

    jobs = []
    for root, _, files in os.walk(export_dir):
        for filename in sorted(files):
            m = pattern.match(filename)
            if not m:
                continue
            name = _manifest_name(m.group(2), wanted)
            if name is None:
                continue
            position = wanted.index(name) + 1
            caption_id = entries[position - 1][1]
            per_lang = manifest["captions"][caption_id]
            lang = caption_language(locale_id, per_lang)
            text = per_lang[lang]
            caption = Caption(text[0], text[1] if len(text) > 1 else None)
            out_name = f"{locale_id}{position}{m.group(2)}_{m.group(3)}_{m.group(4)}.png"
            jobs.append((os.path.join(root, filename), out_name, caption, lang))
    if not jobs:
        return None

    out_dir = out_dir or tempfile.mkdtemp(prefix=f"roam-framed-{device_size}-{locale_id}-")
    os.makedirs(out_dir, exist_ok=True)
    work = tempfile.mkdtemp(prefix="roam-frame-work-")

    def run(index_job):
        index, (src, out_name, caption, lang) = index_job
        width, height, _ = read_png_info(src)
        canvas = pick_canvas(device_size, (width, height))
        layout = compute_layout(device_size, canvas, (width, height))
        html_path = os.path.join(work, f"{index}.html")
        with open(html_path, "w", encoding="utf-8") as f:
            f.write(build_html(layout, caption, src, device_size, lang))
        out_path = os.path.join(out_dir, out_name)
        render(html_path, out_path, canvas, os.path.join(work, f"profile-{index}"))
        return out_path

    try:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            written = list(pool.map(run, enumerate(jobs)))
    finally:
        shutil.rmtree(work, ignore_errors=True)
    for path in written:
        print(f"    Framed {os.path.basename(path)}")
    return out_dir


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("export_dir", help="Folder of raw captures (searched recursively)")
    parser.add_argument("--locale", required=True, help="Capture locale prefix, e.g. en-US")
    parser.add_argument("--size", required=True, choices=sorted(CANVASES), help="Device size key")
    parser.add_argument("--out", help="Output folder (default: a new temp folder)")
    parser.add_argument("--manifest", default=str(CAPTIONS_PATH), help="Captions JSON")
    args = parser.parse_args()
    out = frame_export(
        args.export_dir,
        args.locale,
        args.size,
        out_dir=args.out,
        manifest=load_manifest(Path(args.manifest)),
    )
    if out is None:
        raise SystemExit(f"No {args.locale} captures for size {args.size} matched the manifest")
    print(out)


if __name__ == "__main__":
    main()
