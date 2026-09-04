#!/usr/bin/env python3
"""Regenerates SleepControl.icns and the menu bar template PNGs from the source artwork.

Run after replacing either source PNG, then rerun ./build.sh:
    python3 make-icons.py && ./build.sh

Both sources are opaque 1728x2304 renders, so the artwork has to be located and cut out:
  * app icon    - the white rounded plate is found from its drop shadow, then masked to a
                  rounded rect so the Dock icon has real transparent corners.
  * menu bar    - the coloured Z is isolated by saturation (the frosted background bars are
                  desaturated), flattened to black + alpha, which is what a template image is.
"""
import subprocess, sys
from pathlib import Path
from PIL import Image, ImageDraw
import numpy as np

HERE = Path(__file__).parent
APP_SRC = HERE / "app icon sleep control.png"
BAR_SRC = HERE / "menubar icon sleep control.png"

# Plate bounds measured from the shadow trough on each side, and its corner radius fitted
# against the drawn curve (350/1535 = 22.8%, essentially Apple's squircle proportion).
PLATE = (87, 368, 1640, 1902)
RADIUS = 350
SUPERSAMPLE = 4


def build_app_icon() -> Path:
    left, top, right, bottom = PLATE
    plate = Image.open(APP_SRC).convert("RGB").crop((left, top, right + 1, bottom + 1))
    pw, ph = plate.size
    # The plate is a touch wider than it is tall; pad to square rather than crop, which
    # would clip the rounded corners.
    side = max(pw, ph)
    off = ((side - pw) // 2, (side - ph) // 2)

    canvas = Image.new("RGB", (side, side), (255, 255, 255))
    canvas.paste(plate, off)

    big = Image.new("L", (side * SUPERSAMPLE, side * SUPERSAMPLE), 0)
    ImageDraw.Draw(big).rounded_rectangle(
        [off[0] * SUPERSAMPLE, off[1] * SUPERSAMPLE,
         (off[0] + pw) * SUPERSAMPLE - 1, (off[1] + ph) * SUPERSAMPLE - 1],
        radius=RADIUS * SUPERSAMPLE, fill=255)
    mask = big.resize((side, side), Image.LANCZOS)

    icon = Image.merge("RGBA", (*canvas.split(), mask)).resize((1024, 1024), Image.LANCZOS)
    icon.save(HERE / "icon_1024.png")

    iconset = HERE / "SleepControl.iconset"
    subprocess.run(["rm", "-rf", str(iconset)], check=True)
    iconset.mkdir()
    for px, name in [(16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"),
                     (128, "128x128"), (256, "128x128@2x"), (256, "256x256"),
                     (512, "256x256@2x"), (512, "512x512"), (1024, "512x512@2x")]:
        icon.resize((px, px), Image.LANCZOS).save(iconset / f"icon_{name}.png")

    out = HERE / "SleepControl.icns"
    subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(out)], check=True)
    subprocess.run(["rm", "-rf", str(iconset)], check=True)
    return out


def build_menubar_icons() -> list[Path]:
    rgb = np.asarray(Image.open(BAR_SRC).convert("RGB")).astype(float)
    saturation = rgb.max(2) - rgb.min(2)
    # Ramp rather than hard threshold, so the silhouette keeps antialiased edges.
    silhouette = Image.fromarray((np.clip((saturation - 60) / 40.0, 0, 1) * 255).astype(np.uint8))
    silhouette = silhouette.crop(silhouette.point(lambda v: 255 if v > 40 else 0).getbbox())
    w, h = silhouette.size

    stroke, gap = int(h * 0.085), int(h * 0.052)
    # Top-left to bottom-right, crossing the Z's own diagonal rather than echoing it.
    ends = [(int(w * 0.06), int(h * 0.06)), (int(w * 0.94), int(h * 0.94))]
    knock = Image.new("L", (w, h), 0)
    ImageDraw.Draw(knock).line(ends, fill=255, width=stroke + 2 * gap)
    bar = Image.new("L", (w, h), 0)
    ImageDraw.Draw(bar).line(ends, fill=255, width=stroke)

    cleared = np.asarray(silhouette).astype(float) * (1 - np.asarray(knock).astype(float) / 255.0)
    slashed = Image.fromarray(np.maximum(cleared, np.asarray(bar).astype(float)).astype(np.uint8))

    written = []
    # 34px tall = exactly 17pt at 2x, so no resampling on a Retina menu bar.
    for name, img in (("MenuBarZ", silhouette), ("MenuBarZSlash", slashed)):
        height = 34
        width = max(1, round(height * w / h))
        small = img.resize((width, height), Image.LANCZOS)
        black = Image.new("RGBA", small.size, (0, 0, 0, 255))
        black.putalpha(small)
        path = HERE / f"{name}.png"
        black.save(path)
        written.append(path)
    return written


if __name__ == "__main__":
    for src in (APP_SRC, BAR_SRC):
        if not src.exists():
            sys.exit(f"missing source artwork: {src.name}")
    print("wrote", build_app_icon().name)
    print("wrote", ", ".join(p.name for p in build_menubar_icons()))
