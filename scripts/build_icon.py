#!/usr/bin/env python3
"""Export the original AK logo as a Pocket core-author icon (requires ImageMagick).

Format: https://www.analogue.co/developer/docs/packaging-a-core#core-author-graphic-icon
36x36 monochrome pixels, rotated 90 degrees counter-clockwise, brightness then 0.
"""

from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "assets" / "apple_touch_icon.png"
OUTPUT = ROOT / "pkg" / "lynx" / "Cores" / "andrewkendall.Lynx" / "icon.bin"


def main():
    pixels = subprocess.run(
        [
            "magick", str(SOURCE), "-background", "black", "-alpha", "remove",
            "-alpha", "off", "-colorspace", "Gray", "-filter", "Lanczos",
            "-resize", "36x36", "-gravity", "center", "-extent", "36x36",
            "-rotate", "-90", "-depth", "8", "gray:-",
        ],
        check=True, capture_output=True,
    ).stdout
    if len(pixels) != 36 * 36:
        raise ValueError(f"Expected 1296 grayscale pixels; got {len(pixels)}")
    icon = bytearray(36 * 36 * 2)
    icon[::2] = pixels
    OUTPUT.write_bytes(icon)
    print(f"Wrote {OUTPUT.relative_to(ROOT)} ({len(icon)} bytes)")


if __name__ == "__main__":
    main()
