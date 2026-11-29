#!/usr/bin/env python3
"""Draw the Roam app icon from code and render every raster Xcode consumes.

Usage:  python3 AppIcons/generate-icon.py [--preview-only OUT_DIR]

Writes:
  AppIcons/AppIcon.icon/Assets/VisionAppIcon.png      Icon Composer foreground
  AppIcons/AppIcon.icon/Assets/VisionOSBackground.png Icon Composer background
  Shared/AppIcon.xcassets/AppIconVOS.solidimagestack/  the same two layers
  Shared/AppIcon.xcassets/AppIcon.appiconset/          flattened any/dark/tinted/rounded
  AppIcons/AppIcon{,Dark,Tinted,Rounded}.png           1024 masters of the above

Icon Composer adds its own shadow and glass at render time, so the two layers
are flat. Only the flattened appiconset images carry a baked-in shadow.

Rendering goes through Inkscape (no ImageMagick on this machine) and resizing
through `sips`. Inkscape 1.4 rejects `feDropShadow`, so shadows are a blurred
copy of the silhouette.
"""

import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
XCASSETS = os.path.join(REPO, "Shared", "AppIcon.xcassets")
BUILD = os.path.join(HERE, "generated")
INKSCAPE = "/Applications/Inkscape.app/Contents/MacOS/inkscape"

SIZE = 1024
CX = SIZE / 2

PALETTE = {
    "bg_top": "#D9D2FF",
    "bg_bottom": "#C3B8FB",
    "body_top": "#5E4FA0",
    "body_bottom": "#47398A",
    "body_edge": "#2E2266",
    "body_sheen": "#9C8FE0",
    "key": "#F4F1FF",
    "key_shade": "#B9ADEE",
    "accent": "#8F6BFF",
    "accent_shade": "#5B3BD6",
    "glyph": "#F4F1FF",
    "dpad_ring": "#3A2D7A",
}

# Geometry (1024 canvas).
BODY_W = 284
BODY_H = 636
BODY_Y = 190
BODY_R = 92
COL = 67
KEY_R = 23
ROWS_TOP = [280, 350, 412]
DPAD_Y = 510
DPAD_R = 50
ROWS_BOTTOM = [608, 670, 732]


def key(cx, cy, r, fill, shade):
    """A soft, slightly raised button: a shade disc peeking out underneath."""
    return (
        f'<circle cx="{cx}" cy="{cy + 4}" r="{r}" fill="{shade}"/>'
        f'<circle cx="{cx}" cy="{cy - 1}" r="{r - 1}" fill="{fill}"/>'
    )


def power_glyph(cx, cy, r, color):
    a = r * 0.46
    w = r * 0.17
    return (
        f'<path d="M {cx - a * 0.64:.1f} {cy - a * 0.72:.1f} '
        f'A {a:.1f} {a:.1f} 0 1 0 {cx + a * 0.64:.1f} {cy - a * 0.72:.1f}" '
        f'fill="none" stroke="{color}" stroke-width="{w:.1f}" stroke-linecap="round"/>'
        f'<line x1="{cx}" y1="{cy - a * 1.08:.1f}" x2="{cx}" y2="{cy - a * 0.15:.1f}" '
        f'stroke="{color}" stroke-width="{w:.1f}" stroke-linecap="round"/>'
    )


def body_rect(extra=""):
    x = CX - BODY_W / 2
    return f'<rect x="{x}" y="{BODY_Y}" width="{BODY_W}" height="{BODY_H}" rx="{BODY_R}" {extra}/>'


def remote(p=PALETTE):
    x = CX - BODY_W / 2
    inset = 13
    parts = [
        body_rect(f'fill="url(#body)" stroke="{p["body_edge"]}" stroke-width="14"'),
        # Rim light on the upper half of the inner edge.
        f'<rect x="{x + inset}" y="{BODY_Y + inset}" width="{BODY_W - 2 * inset}" '
        f'height="{BODY_H - 2 * inset}" rx="{BODY_R - inset}" fill="none" '
        f'stroke="url(#rim)" stroke-width="5"/>',
    ]

    plain = (p["key"], p["key_shade"])
    accent = (p["accent"], p["accent_shade"])
    left, mid, right = CX - COL, CX, CX + COL
    parts.append(key(left, ROWS_TOP[0], KEY_R + 3, *plain))
    parts.append(key(right, ROWS_TOP[0], KEY_R + 3, *accent))
    parts.append(power_glyph(right, ROWS_TOP[0] - 1, KEY_R + 3, p["glyph"]))
    for cy in ROWS_TOP[1:]:
        for cx in (left, mid, right):
            parts.append(key(cx, cy, KEY_R, *plain))

    parts.append(f'<circle cx="{CX}" cy="{DPAD_Y}" r="{DPAD_R + 12}" fill="{p["dpad_ring"]}"/>')
    parts.append(key(CX, DPAD_Y, DPAD_R, *accent))
    parts.append(key(CX, DPAD_Y, DPAD_R * 0.42, *plain))

    for cy in ROWS_BOTTOM:
        for cx in (left, mid, right):
            parts.append(key(cx, cy, KEY_R, *plain))
    return "".join(parts)


def defs(p=PALETTE):
    return (
        "<defs>"
        f'<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">'
        f'<stop offset="0" stop-color="{p["bg_top"]}"/>'
        f'<stop offset="1" stop-color="{p["bg_bottom"]}"/>'
        "</linearGradient>"
        f'<linearGradient id="body" x1="0" y1="0" x2="0" y2="1">'
        f'<stop offset="0" stop-color="{p["body_top"]}"/>'
        f'<stop offset="1" stop-color="{p["body_bottom"]}"/>'
        "</linearGradient>"
        '<linearGradient id="rim" x1="0" y1="0" x2="0" y2="1">'
        f'<stop offset="0" stop-color="{p["body_sheen"]}" stop-opacity="0.9"/>'
        f'<stop offset="0.45" stop-color="{p["body_sheen"]}" stop-opacity="0"/>'
        "</linearGradient>"
        '<filter id="soft" x="-50%" y="-50%" width="200%" height="200%">'
        '<feGaussianBlur stdDeviation="22"/></filter>'
        '<filter id="gray"><feColorMatrix type="saturate" values="0"/></filter>'
        "</defs>"
    )


def shadow(color="#3B2A9E", opacity=0.35):
    return (
        f'<g transform="translate(0,22)" filter="url(#soft)" opacity="{opacity}">'
        + body_rect(f'fill="{color}"')
        + "</g>"
    )


def doc(body):
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{SIZE}" height="{SIZE}" '
        f'viewBox="0 0 {SIZE} {SIZE}">{defs()}{body}</svg>\n'
    )


def background():
    return f'<rect width="{SIZE}" height="{SIZE}" fill="url(#bg)"/>'


def rounded_mask(inner):
    r = SIZE * 0.225
    return (
        f'<clipPath id="squircle"><rect width="{SIZE}" height="{SIZE}" rx="{r}"/></clipPath>'
        f'<g clip-path="url(#squircle)">{inner}</g>'
    )


VARIANTS = {
    "layer-foreground": lambda: doc(remote()),
    "layer-background": lambda: doc(background()),
    "any": lambda: doc(background() + shadow() + remote()),
    "dark": lambda: doc(shadow("#000000", 0.5) + remote()),
    "tinted": lambda: doc(
        f'<rect width="{SIZE}" height="{SIZE}" fill="#000"/>'
        f'<g filter="url(#gray)">{remote()}</g>'
    ),
    "rounded": lambda: doc(rounded_mask(background() + shadow() + remote())),
}


def run(cmd):
    subprocess.run(cmd, check=True, capture_output=True)


def render(name, out_dir):
    svg_path = os.path.join(out_dir, f"{name}.svg")
    png_path = os.path.join(out_dir, f"{name}.png")
    with open(svg_path, "w") as handle:
        handle.write(VARIANTS[name]())
    run([INKSCAPE, svg_path, "--export-type=png", f"--export-filename={png_path}",
         f"--export-width={SIZE}", f"--export-height={SIZE}"])
    return png_path


def install(pngs):
    icon_assets = os.path.join(HERE, "AppIcon.icon", "Assets")
    vos = os.path.join(XCASSETS, "AppIconVOS.solidimagestack")
    copies = {
        pngs["layer-foreground"]: [
            os.path.join(icon_assets, "VisionAppIcon.png"),
            os.path.join(vos, "Front.solidimagestacklayer", "Content.imageset", "VisionAppIcon.png"),
        ],
        pngs["layer-background"]: [
            os.path.join(icon_assets, "VisionOSBackground.png"),
            os.path.join(vos, "Back.solidimagestacklayer", "Content.imageset", "VisionOSBackground.png"),
        ],
        pngs["any"]: [os.path.join(HERE, "AppIcon.png")],
        pngs["dark"]: [os.path.join(HERE, "AppIconDark.png")],
        pngs["tinted"]: [os.path.join(HERE, "AppIconTinted.png")],
        pngs["rounded"]: [os.path.join(HERE, "AppIconRounded.png")],
    }
    for src, dests in copies.items():
        for dest in dests:
            run(["cp", src, dest])

    iconset = os.path.join(XCASSETS, "AppIcon.appiconset")
    with open(os.path.join(iconset, "Contents.json")) as handle:
        images = json.load(handle)["images"]
    suffix_source = {"any": "any", "dark": "dark", "tinted": "tinted", "rounded": "rounded"}
    for image in images:
        filename = image.get("filename")
        if not filename:
            continue
        size, _, kind = filename.removesuffix(".png").partition("-")
        src = pngs[suffix_source[kind]]
        run(["sips", "-s", "format", "png", "-z", size, size, src,
             "--out", os.path.join(iconset, filename)])


def main():
    if not os.path.exists(INKSCAPE):
        sys.exit(f"Inkscape not found at {INKSCAPE}")
    preview_only = "--preview-only" in sys.argv
    out_dir = sys.argv[sys.argv.index("--preview-only") + 1] if preview_only else BUILD
    os.makedirs(out_dir, exist_ok=True)

    pngs = {name: render(name, out_dir) for name in VARIANTS}
    if not preview_only:
        install(pngs)
    print("\n".join(pngs.values()))


if __name__ == "__main__":
    main()
