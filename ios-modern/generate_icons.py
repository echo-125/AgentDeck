"""Generate a clean, minimalist modern AppIcon set for AgentDeckModern."""

import json
import math
from pathlib import Path
from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parent
APPICON_DIR = ROOT / "Resources" / "Assets.xcassets" / "AppIcon.appiconset"

ICON_SPECS = [
    ("iphone", "20x20", "2x", 40),
    ("iphone", "20x20", "3x", 60),
    ("iphone", "29x29", "2x", 58),
    ("iphone", "29x29", "3x", 87),
    ("iphone", "40x40", "2x", 80),
    ("iphone", "40x40", "3x", 120),
    ("iphone", "60x60", "2x", 120),
    ("iphone", "60x60", "3x", 180),
    ("ios-marketing", "1024x1024", "1x", 1024),
]


def lerp(a: float, b: float, t: float) -> float:
    return a + (b - a) * t


def create_master_icon(size: int = 1024) -> Image.Image:
    # Draw at 1x of target 1024 (no alpha channel for App Store / Xcode compliance)
    img = Image.new("RGB", (size, size), (15, 23, 42))
    px = img.load()

    # Smooth diagonal slate-indigo to deep blue-cyan gradient
    c1 = (15, 23, 42)     # #0F172A
    c2 = (30, 58, 138)    # #1E3A8A
    c3 = (14, 116, 144)   # #0E7490
    for y in range(size):
        fy = y / (size - 1)
        for x in range(size):
            fx = x / (size - 1)
            t = 0.55 * fy + 0.45 * fx
            if t < 0.6:
                k = t / 0.6
                r = int(lerp(c1[0], c2[0], k))
                g = int(lerp(c1[1], c2[1], k))
                b = int(lerp(c1[2], c2[2], k))
            else:
                k = (t - 0.6) / 0.4
                r = int(lerp(c2[0], c3[0], k))
                g = int(lerp(c2[1], c3[1], k))
                b = int(lerp(c2[2], c3[2], k))

            # Subtle radial glow near center-top
            dx = (fx - 0.5) * 1.4
            dy = (fy - 0.42) * 1.4
            dist = math.sqrt(dx * dx + dy * dy)
            glow = max(0.0, 1.0 - dist) ** 2.6
            r = min(255, int(r + glow * 34))
            g = min(255, int(g + glow * 64))
            b = min(255, int(b + glow * 95))
            px[x, y] = (r, g, b)

    # Use RGBA overlay for clean rounded geometry
    overlay = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(overlay)

    # Subtle outer glass ring
    ring_margin = 112
    draw.ellipse(
        [ring_margin, ring_margin, size - ring_margin, size - ring_margin],
        outline=(255, 255, 255, 38),
        width=6,
    )

    # Soft inner circle halo
    halo_margin = 190
    draw.ellipse(
        [halo_margin, halo_margin, size - halo_margin, size - halo_margin],
        fill=(255, 255, 255, 18),
        outline=(186, 230, 253, 52),
        width=4,
    )

    # Modern minimalist voice wave bars flanking a crisp pill capsule
    cx, cy = size // 2, size // 2 - 12
    bars = [
        (-216, 130, 48, (186, 230, 253, 220)),
        (-132, 236, 52, (224, 242, 254, 242)),
        (0, 356, 76, (255, 255, 255, 255)),
        (132, 236, 52, (224, 242, 254, 242)),
        (216, 130, 48, (186, 230, 253, 220)),
    ]
    for ox, h, w, color in bars:
        x0 = cx + ox - w // 2
        y0 = cy - h // 2
        x1 = cx + ox + w // 2
        y1 = cy + h // 2
        draw.rounded_rectangle([x0, y0, x1, y1], radius=w // 2, fill=color)

    # Minimal deck indicator bar below the waveform (suggests control deck)
    deck_w, deck_h = 280, 28
    deck_y = cy + 258
    draw.rounded_rectangle(
        [cx - deck_w // 2, deck_y, cx + deck_w // 2, deck_y + deck_h],
        radius=deck_h // 2,
        fill=(255, 255, 255, 215),
    )

    # Small cyan dot accent at right end of the deck bar
    dot_r = 14
    dot_x = cx + deck_w // 2 + 44
    dot_y = deck_y + deck_h // 2
    draw.ellipse(
        [dot_x - dot_r, dot_y - dot_r, dot_x + dot_r, dot_y + dot_r],
        fill=(56, 189, 248, 255),
    )

    composed = Image.alpha_composite(img.convert("RGBA"), overlay).convert("RGB")
    return composed


def main() -> None:
    APPICON_DIR.mkdir(parents=True, exist_ok=True)
    master = create_master_icon(1024)

    images_meta = []
    for idiom, pt_size, scale, px_size in ICON_SPECS:
        filename = f"AppIcon-{px_size}.png" if idiom == "ios-marketing" else f"AppIcon-{pt_size}@{scale}.png"
        out_path = APPICON_DIR / filename
        if px_size == 1024:
            master.save(out_path, format="PNG", optimize=True)
        else:
            resized = master.resize((px_size, px_size), Image.Resampling.LANCZOS)
            resized.save(out_path, format="PNG", optimize=True)
        images_meta.append({
            "filename": filename,
            "idiom": idiom,
            "scale": scale,
            "size": pt_size,
        })

    contents = {
        "images": images_meta,
        "info": {
            "author": "xcode",
            "version": 1,
        },
    }
    (APPICON_DIR / "Contents.json").write_text(
        json.dumps(contents, indent=2) + "\n",
        encoding="utf-8",
    )
    print(f"Generated {len(images_meta)} AppIcon PNGs in {APPICON_DIR}")


if __name__ == "__main__":
    main()
