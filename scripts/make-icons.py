"""Make the home-screen app icons in pwa/: a circle cut from the book cover
(images/cover.jpg) around the dragon at its laptop, on UNC Navy, with a
highlighted "215" badge across the bottom of the circle (the same idea as
the GEOG 370 app icon, which puts "370" over that book's dragon).

Run from the repo root, then commit pwa/*.png:
    python3 scripts/make-icons.py [path/to/AtkinsonHyperlegibleNext-Bold.ttf]
Needs Pillow. The font defaults to the Atkinson Hyperlegible Next Bold TTF
already in assets/pdf-fonts/atkinson/. If the cover changes, adjust CIRCLE.
"""
import sys
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

COVER = Path("images/cover.jpg")
FONT = Path("assets/pdf-fonts/atkinson/AtkinsonHyperlegibleNext-Bold.ttf")
OUT = Path("pwa")
# Circle around the dragon, in cover pixels (the cover is 1792 x 2400):
# centre x, centre y, radius.
CIRCLE = (990, 1445, 490)
NAVY = (0x13, 0x29, 0x4B)       # UNC Navy (background, badge text)
GINKGO = (0xFF, 0xD3, 0x40)     # UNC Ginkgo (the "215" highlight)
WHITE = (255, 255, 255)
SIZE = 1024
SS = 2  # draw at 2x and shrink, for smooth circle edges


def centered(draw, text, font, cx, cy, fill):
    box = draw.textbbox((0, 0), text, font=font)
    w, h = box[2] - box[0], box[3] - box[1]
    draw.text((cx - w / 2 - box[0], cy - h / 2 - box[1]), text, font=font, fill=fill)


def icon(font_path, radius, background=True):
    """radius is the outer radius of the ring, as a share of the icon width.
    Android's maskable safe zone is a circle of radius 0.40."""
    S = SIZE * SS
    c = S / 2
    r_out = radius * S
    ring = 0.022 * S
    r_in = r_out - ring

    im = Image.new("RGBA", (S, S), NAVY + (255,) if background else (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    d.ellipse([c - r_out, c - r_out, c + r_out, c + r_out], fill=WHITE)

    cx, cy, cr = CIRCLE
    art = Image.open(COVER).convert("RGB").crop((cx - cr, cy - cr, cx + cr, cy + cr))
    side = round(2 * r_in)
    art = art.resize((side, side), Image.LANCZOS)
    mask = Image.new("L", (side, side), 0)
    ImageDraw.Draw(mask).ellipse([0, 0, side - 1, side - 1], fill=255)
    im.paste(art, (round(c - r_in), round(c - r_in)), mask)

    # "215" badge: a Ginkgo pill with a Navy outline, centred on the
    # bottom of the circle so it stays inside the outer ring's reach.
    font = ImageFont.truetype(str(font_path), round(0.19 * radius / 0.46 * S))
    half_w, half_h = 0.225 * radius / 0.46 * S, 0.1 * radius / 0.46 * S
    outline = 0.014 * S
    mid = c + r_out - half_h - outline
    d.rounded_rectangle([c - half_w - outline, mid - half_h - outline,
                         c + half_w + outline, mid + half_h + outline],
                        radius=half_h + outline, fill=NAVY)
    d.rounded_rectangle([c - half_w, mid - half_h, c + half_w, mid + half_h],
                        radius=half_h, fill=GINKGO)
    centered(d, "215", font, c, mid, NAVY)
    return im.resize((SIZE, SIZE), Image.LANCZOS)


def main():
    font = Path(sys.argv[1]) if len(sys.argv) > 1 else FONT
    full = icon(font, 0.46)                    # fills most of the square
    safe = icon(font, 0.38)                    # whole circle in the safe zone
    tab = icon(font, 0.50, background=False)   # browser-tab favicon, no square
    for name, img, px in [("icon-192.png", full, 192), ("icon-512.png", full, 512),
                          ("apple-touch-icon.png", full, 180), ("favicon-32.png", tab, 32),
                          ("icon-maskable-512.png", safe, 512)]:
        out = img.resize((px, px), Image.LANCZOS)
        if name != "favicon-32.png":
            out = out.convert("RGB")  # iOS turns transparency black
        out.save(OUT / name, optimize=True)
    print("Wrote icons to", OUT)


if __name__ == "__main__":
    main()
