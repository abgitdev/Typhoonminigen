"""Check opaque semantic UI colours; translucent/image backgrounds also need native UI review."""
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
source = (root / "Sources/Typhoonminigen/Views/DesignSystem/Theme.swift").read_text()
colours = {name: [int(value, 16) for value in re.findall(r"0x([0-9A-F]+)", values)]
           for name, values in re.findall(r"var (fx\w+): Color \{ palette\(([^)]+)\)", source)}

def rgb(number):
    return [(number >> shift & 255) / 255 for shift in (16, 8, 0)]

def luminance(colour):
    return sum(weight * (x / 12.92 if x <= .04045 else ((x + .055) / 1.055) ** 2.4)
               for weight, x in zip((.2126, .7152, .0722), colour))

def contrast(a, b):
    dark, light = sorted([luminance(a), luminance(b)])
    return (light + .05) / (dark + .05)

pairs = [(fg, bg) for fg in ["fxText", "fxText2", "fxText3"] for bg in ["fxPanel", "fxInset", "fxBg"]]
pairs += [("fxHdrFaint", "fxHdrBg"), ("fxHdrMuted", "fxHdrBg"), ("fxOnAccent", "fxAccent"),
          ("fxOnAccent", "fxAccentDeep"), ("fxOk", "fxPanel"), ("fxDanger", "fxPanel")]
minimum = 100
for index, theme in enumerate(["Amber", "Storm", "Porcelain", "Aurora", "Glass"]):
    for fg, bg in pairs:
        value = contrast(rgb(colours[fg][index]), rgb(colours[bg][index]))
        assert value >= 4.5, f"{theme} {fg}/{bg}: {value:.2f} < 4.5"
        minimum = min(minimum, value)
    chip = [accent * .13 + background * .87 for accent, background in
            zip(rgb(colours["fxEmber"][index]), rgb(colours["fxHdrBg"][index]))]
    for fg in ["fxEmberHi", "fxHdrMuted"]:
        value = contrast(rgb(colours[fg][index]), chip)
        assert value >= 4.5, f"{theme} {fg}/model chip: {value:.2f} < 4.5"
        minimum = min(minimum, value)
print(f"PASS: {5 * (len(pairs) + 2)} semantic text pairs across five themes; minimum {minimum:.2f}:1")
