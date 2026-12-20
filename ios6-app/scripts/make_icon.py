#!/usr/bin/env python3
"""AgentDeck app icon generator.

Renders the four icon sizes iOS 6 needs, with the rounded corners and gloss
baked into the bitmaps. That matters: the device rules forbid `UIPrerenderedIcon`
and `CFBundleIcons` in Info.plist, so SpringBoard applies its own mask and the
artwork must already be the right shape.
"""
import os
import sys

try:
    from PIL import Image, ImageDraw, ImageFilter
except ImportError:
    sys.stderr.write("make_icon.py needs Pillow\n")
    raise

SS = 8  # supersampling factor
OUT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Resources")

# iOS 6 icon sizes: 57 (iPhone), 114 (@2x), 29 (settings/spotlight), 58 (@2x).
SIZES = [("Icon.png", 57), ("Icon@2x.png", 114),
         ("Icon-Small.png", 29), ("Icon-Small@2x.png", 58)]

BG_TOP = (0x2E, 0x6B, 0xD6)
BG_BOT = (0x16, 0x3C, 0x8C)
MIC = (0xFF, 0xFF, 0xFF)
WAVE = (0x8F, 0xC4, 0xFF)
GLOSS = (255, 255, 255)


def rounded_mask(size, radius):
    """Anti-aliased rounded-square alpha mask at supersampled scale."""
    mask = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(mask)
    draw.rounded_rectangle([0, 0, size - 1, size - 1], radius=radius, fill=255)
    return mask


def vertical_gradient(size, top, bottom):
    img = Image.new("RGB", (1, size))
    px = img.load()
    for y in range(size):
        t = y / max(1, size - 1)
        px[0, y] = tuple(int(round(top[i] + (bottom[i] - top[i]) * t)) for i in range(3))
    return img.resize((size, size), Image.BILINEAR)


def draw_mic(draw, size):
    """A microphone glyph: capsule, cradle arc, stem and base."""
    cx = size / 2.0
    # Capsule body.
    body_w = size * 0.20
    body_h = size * 0.34
    body_top = size * 0.20
    draw.rounded_rectangle(
        [cx - body_w / 2, body_top, cx + body_w / 2, body_top + body_h],
        radius=body_w / 2,
        fill=MIC,
    )
    # Cradle: an arc under the capsule.
    arc_w = size * 0.34
    arc_top = body_top + body_h * 0.55
    draw.arc(
        [cx - arc_w / 2, arc_top, cx + arc_w / 2, arc_top + arc_w * 0.72],
        start=10,
        end=170,
        fill=MIC,
        width=max(2, int(size * 0.055)),
    )
    # Stem + base.
    stem_w = max(2, int(size * 0.055))
    stem_top = arc_top + arc_w * 0.36
    draw.rectangle([cx - stem_w / 2, stem_top, cx + stem_w / 2, size * 0.76], fill=MIC)
    base_w = size * 0.22
    draw.rectangle(
        [cx - base_w / 2, size * 0.76, cx + base_w / 2, size * 0.76 + stem_w],
        fill=MIC,
    )
    # Two sound waves on the right, to read as "voice".
    for i, scale in enumerate((0.30, 0.42)):
        r = size * scale
        box = [cx - r, size * 0.40 - r * 0.55, cx + r, size * 0.40 + r * 0.55]
        draw.arc(box, start=-55, end=55, fill=WAVE, width=max(1, int(size * 0.030)))


def render(target):
    size = target * SS
    img = vertical_gradient(size, BG_TOP, BG_BOT).convert("RGBA")

    # Glyph layer, drawn on its own so the gloss can go underneath it.
    glyph = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw_mic(ImageDraw.Draw(glyph), size)
    img = Image.alpha_composite(img, glyph)

    # Gloss: a soft white highlight over the top half, the classic iOS look.
    gloss = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    gd = ImageDraw.Draw(gloss)
    gd.ellipse(
        [-size * 0.35, -size * 0.75, size * 1.35, size * 0.62],
        fill=(255, 255, 255, 46),
    )
    gloss = gloss.filter(ImageFilter.GaussianBlur(size * 0.02))
    img = Image.alpha_composite(img, gloss)

    # Rounded mask, then downscale to the exact target size.
    mask = rounded_mask(size, int(size * 0.225))
    img.putalpha(mask)
    return img.resize((target, target), Image.LANCZOS)


def main():
    out = os.path.normpath(OUT_DIR)
    os.makedirs(out, exist_ok=True)
    for name, size in SIZES:
        render(size).save(os.path.join(out, name))
        print("wrote", os.path.join(out, name), f"{size}x{size}")


if __name__ == "__main__":
    main()
