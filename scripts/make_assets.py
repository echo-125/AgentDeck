#!/usr/bin/env python3
"""VoiceMic PoC asset generator.

All fixed-size UI bitmaps are rendered at 4x supersampling and downscaled to
exact @1x/@2x pixel sizes.  Corners, borders and gloss are baked into the
bitmaps, so the app never uses layer.cornerRadius or masksToBounds.
"""
import os, sys
try:
    from PIL import Image, ImageDraw, ImageFilter, ImageChops
except ImportError:
    sys.stderr.write("make_assets.py needs Pillow\n")
    raise

SS = 4
BG_TOP = (0x16, 0x1D, 0x28)
BG_BOT = (0x0B, 0x10, 0x18)
PANEL_TOP = (0x22, 0x2C, 0x3A)
PANEL_BOT = (0x17, 0x1F, 0x2B)
BORDER = (0x4A, 0x5A, 0x70)
BLUE_TOP = (0x3F, 0x8D, 0xFF)
BLUE_BOT = (0x1F, 0x5F, 0xD8)
BLUE_DARK_TOP = (0x2A, 0x63, 0xC9)
BLUE_DARK_BOT = (0x17, 0x42, 0x94)
RED_TOP = (0xF0, 0x55, 0x4E)
RED_BOT = (0xB8, 0x20, 0x28)
RED_DARK_TOP = (0xC9, 0x38, 0x39)
RED_DARK_BOT = (0x8E, 0x16, 0x1E)
GRAY_TOP = (0x3B, 0x45, 0x54)
GRAY_BOT = (0x24, 0x2C, 0x38)
TEXT = (0xEE, 0xF4, 0xFC)

def mix(a, b, t):
    t = max(0.0, min(1.0, t))
    return tuple(int(round(a[i] + (b[i] - a[i]) * t)) for i in range(3))

def gradient(size, top, bottom):
    w, h = size
    strip = Image.new("RGB", (1, h))
    px = strip.load()
    for y in range(h):
        px[0, y] = mix(top, bottom, y / float(max(1, h - 1)))
    return strip.resize((w, h), Image.BILINEAR)

def rounded_mask(size, radius):
    w, h = size
    m = Image.new("L", (w * SS, h * SS), 0)
    ImageDraw.Draw(m).rounded_rectangle(
        [0, 0, w * SS - 1, h * SS - 1], radius=max(0, int(radius * SS)), fill=255)
    return m

def glass(size, radius, top, bottom, border=BORDER, border_alpha=115, gloss=True):
    w, h = size
    W, H = w * SS, h * SS
    img = gradient((W, H), top, bottom).convert("RGBA")
    d = ImageDraw.Draw(img)
    # 1 px inner border, drawn at supersampled scale so it stays crisp.
    d.rounded_rectangle([SS, SS, W - SS - 1, H - SS - 1],
                        radius=max(0, (radius - 1) * SS),
                        outline=border + (border_alpha,), width=SS)
    if gloss:
        # Soft vertical highlight (alpha fades to zero) — no hard seam.
        band = Image.new("RGBA", (W, H), (0, 0, 0, 0))
        bp = band.load()
        for yy in range(H):
            t = yy / float(max(1, H - 1))
            av = int(13 * max(0.0, 1.0 - t / 0.42) ** 2)
            if av:
                for xx in range(W):
                    bp[xx, yy] = (255, 255, 255, av)
        img.alpha_composite(band)
    mask = rounded_mask(size, radius)
    img.putalpha(ImageChops.multiply(img.getchannel("A"), mask))
    return img.resize((w, h), Image.LANCZOS)

def save(img, out_dir, name, opaque=False):
    if opaque:
        img = img.convert("RGB")
    path = os.path.join(out_dir, name)
    img.save(path, "PNG", optimize=True)
    print("  %-28s %dx%d" % (name, img.size[0], img.size[1]))

def pair(out_dir, name, size, make, opaque=False):
    for scale in (1, 2):
        target = (size[0] * scale, size[1] * scale)
        img = make(target)
        save(img, out_dir, name if scale == 1 else name.replace(".png", "@2x.png"), opaque)

def app_bg(size):
    w, h = size
    img = gradient((w, h), BG_TOP, BG_BOT).convert("RGBA")
    # A soft blue glow behind the upper status card.
    glow = Image.new("L", (w, h), 0)
    gd = ImageDraw.Draw(glow)
    gd.ellipse([-w * 0.25, -h * 0.15, w * 1.05, h * 0.55], fill=55)
    glow = glow.filter(ImageFilter.GaussianBlur(max(8, w // 18)))
    layer = Image.new("RGBA", (w, h), (0x2C, 0x6D, 0xC9, 0))
    layer.putalpha(glow)
    img.alpha_composite(layer)
    return img.convert("RGB")

def topbar(size):
    w, h = size
    img = gradient((w, h), (0x1E, 0x27, 0x34), (0x12, 0x18, 0x22)).convert("RGBA")
    d = ImageDraw.Draw(img)
    d.line([(0, h - max(1, h // 44)), (w, h - max(1, h // 44))], fill=(0x4A, 0x5A, 0x70, 110))
    d.line([(0, 0), (w, 0)], fill=(0xFF, 0xFF, 0xFF, 20))
    return img

def icon(size):
    s = size[0] / 57.0
    img = gradient(size, (0x1B, 0x55, 0xB8), (0x0B, 0x20, 0x4C)).convert("RGBA")
    d = ImageDraw.Draw(img)
    # subtle top gloss
    d.rectangle([0, 0, size[0], int(size[1] * 0.45)], fill=(255, 255, 255, 16))
    cx, cy = size[0] / 2.0, size[1] / 2.0
    col = (245, 250, 255, 255)
    shadow = (0, 0, 0, 80)
    # mic capsule
    body = [cx - 7.0 * s, cy - 18.0 * s, cx + 7.0 * s, cy + 4.0 * s]
    d.rounded_rectangle([body[0] + 1.2 * s, body[1] + 1.2 * s, body[2] + 1.2 * s, body[3] + 1.2 * s],
                        radius=7.0 * s, fill=shadow)
    d.rounded_rectangle(body, radius=7.0 * s, fill=col)
    # stand arc
    arc = [cx - 13.0 * s, cy - 5.0 * s, cx + 13.0 * s, cy + 19.0 * s]
    d.arc(arc, start=0, end=180, fill=col, width=max(1, int(3.0 * s)))
    # stem and base
    d.line([(cx, cy + 19.0 * s), (cx, cy + 26.0 * s)], fill=col, width=max(1, int(3.0 * s)))
    d.line([(cx - 8.0 * s, cy + 26.0 * s), (cx + 8.0 * s, cy + 26.0 * s)],
           fill=col, width=max(1, int(3.0 * s)))
    return img.convert("RGB")

def main(argv):
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = argv[1] if len(argv) > 1 else os.path.join(root, "ios6-poc-app", "Resources")
    os.makedirs(out, exist_ok=True)
    print("VoiceMic assets -> %s" % out)
    save(app_bg((320, 460)), out, "bg_app.png", opaque=True)
    pair(out, "bg_topbar.png", (320, 44), topbar)
    pair(out, "panel_status.png", (296, 92), lambda s: glass(s, 14, PANEL_TOP, PANEL_BOT))
    pair(out, "panel_log.png", (296, 128), lambda s: glass(s, 14, PANEL_TOP, PANEL_BOT))
    pair(out, "btn_exit.png", (60, 30), lambda s: glass(s, 8, GRAY_TOP, GRAY_BOT))
    pair(out, "btn_exit_pressed.png", (60, 30), lambda s: glass(s, 8, (0x24, 0x2B, 0x36), (0x14, 0x19, 0x22)))
    pair(out, "btn_secondary.png", (140, 36), lambda s: glass(s, 9, (0x35, 0x4A, 0x66), (0x20, 0x2D, 0x40)))
    pair(out, "btn_secondary_pressed.png", (140, 36), lambda s: glass(s, 9, (0x24, 0x33, 0x48), (0x14, 0x1D, 0x29)))
    pair(out, "btn_ptt_idle.png", (296, 100), lambda s: glass(s, 18, BLUE_TOP, BLUE_BOT, border=(0x8C, 0xBE, 0xFF), border_alpha=150))
    pair(out, "btn_ptt_pressed.png", (296, 100), lambda s: glass(s, 18, BLUE_DARK_TOP, BLUE_DARK_BOT, border=(0x6E, 0x9F, 0xE8), border_alpha=150))
    pair(out, "btn_ptt_active.png", (296, 100), lambda s: glass(s, 18, RED_TOP, RED_BOT, border=(0xFF, 0xB0, 0xA8), border_alpha=160))
    pair(out, "meter_track.png", (264, 12), lambda s: glass(s, 6, (0x12, 0x18, 0x22), (0x09, 0x0D, 0x13), border=(0x3A, 0x47, 0x5A), border_alpha=90, gloss=False))
    for name, px in (("Icon.png", 57), ("Icon@2x.png", 114), ("Icon-Small.png", 29), ("Icon-Small@2x.png", 58)):
        save(icon((px, px)), out, name, opaque=True)
    print("done")
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv))
