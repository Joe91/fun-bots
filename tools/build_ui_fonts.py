#!/usr/bin/env python3
"""Builds the fallback fonts of the UI (WebUI/fonts/NotoSansCJKsc-*.otf) for the characters Purista doesn't have.

Noto Sans CJK SC (SIL Open Font License), cut down to Latin, Greek, Cyrillic, punctuation, kana and the Chinese and
Japanese characters of GB 2312 and Shift JIS. The whole font has 16 MB per weight, and every player loads the UI.

Needs fonttools. Usage: build_ui_fonts.py [folder with NotoSansCJK-Regular.ttc and NotoSansCJK-Bold.ttc]
Afterwards build the UI (npm run build in WebUI).
"""
import sys
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTCollection

SOURCE = Path(sys.argv[1] if len(sys.argv) > 1 else "/usr/share/fonts/noto-cjk")
TARGET = Path(__file__).resolve().parents[1] / "WebUI/fonts"
RANGES = [(0x20, 0x250), (0x370, 0x530), (0x1E00, 0x2200), (0x3000, 0x3130), (0xFF00, 0xFFF0)]


def characters():
    """The code points the fonts keep."""
    points = {point for first, last in RANGES for point in range(first, last)}
    for encoding in ("gb2312", "shift_jis"):
        for lead in range(0x81, 0xFF):
            for trail in range(0x40, 0xFF):
                try:
                    text = bytes([lead, trail]).decode(encoding)
                except UnicodeDecodeError:
                    continue
                if len(text) == 1:
                    points.add(ord(text))
    return points


def main():
    points = characters()
    for weight in ("Regular", "Bold"):
        fonts = TTCollection(str(SOURCE / f"NotoSansCJK-{weight}.ttc"), lazy=True).fonts
        font = next(f for f in fonts if f["name"].getDebugName(1).startswith("Noto Sans CJK SC"))
        options = subset.Options()
        options.layout_features = ["kern"]
        options.hinting = False
        options.name_IDs = ["*"]
        subsetter = subset.Subsetter(options)
        subsetter.populate(unicodes=points)
        subsetter.subset(font)
        target = TARGET / f"NotoSansCJKsc-{weight}.otf"
        font.save(target)
        print(f"{target.name}: {len(font.getBestCmap())} characters, {target.stat().st_size / 1e6:.1f} MB")


if __name__ == "__main__":
    main()
