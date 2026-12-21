#!/usr/bin/env python3
"""Draw the Setup Wizard's blades-along-the-boom picture (Blade pitch step, issue #2801).

The helicopter from above, nose up and the tail boom down, as rotor-cw.png has it. The grey
dashed blades stand where the blades may be now, the blue ones lie along the boom, where they
go, and a blue arrow joins them. In the line style of the other pictures in
src/rfsuite/app/gfx/setup_wizard/ (a dark body with a light outline, the blue accent, on a
transparent background, one file for both colour schemes). After the EdgeTX suite's
bin/wizard/draw_blades_along_boom.py (rotorflight-lua-edgetx-suite#1223).

Two files: blades-boom.png at 220x160 and blades-boom-200.png at 440x320 for a larger
screen (app/setup_wizard_art.lua's art.image()). Drawn four times larger and scaled down
for smooth edges.

  python3 bin/setup_wizard_art/draw_blades_along_boom.py          # writes the two files
  python3 bin/setup_wizard_art/draw_blades_along_boom.py --check  # exit 1 when a file differs

Requires Pillow.
"""
import argparse
import io
import math
from pathlib import Path

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[2]
GFX = ROOT / 'src/rfsuite/app/gfx/setup_wizard'

# The colours of the other wizard pictures (rotor-cw.png, pitch-0.png).
BODY = (26, 28, 31, 255)
LINE = (172, 179, 185, 255)
DASH = (172, 179, 185, 150)
BLUE = (60, 168, 236, 255)
GLASS = (60, 168, 236, 70)


def draw(width, height):
    s4 = 4
    w4, h4 = width * s4, height * s4
    # The drawing is laid out in units: the rotor head at (0, 0), the tail rotor down to y = 156.
    scale = min((width - 8) / 230.0, (height - 8) / 268.0) * s4
    image = Image.new('RGBA', (w4, h4), (0, 0, 0, 0))
    d = ImageDraw.Draw(image, 'RGBA')
    cx, cy = w4 / 2, (4 + 110 * scale / s4) * s4

    def p(x, y):
        return (cx + x * scale, cy + y * scale)

    line = max(1, round(2.2 * scale))
    # tail boom (tapered), fin and tail rotor
    d.polygon([p(-6, 30), p(6, 30), p(3, 150), p(-3, 150)], fill=BODY, outline=LINE, width=line)
    d.polygon([p(-3, 136), p(-16, 156), p(-3, 152)], fill=BODY, outline=LINE, width=line)
    d.rounded_rectangle([p(5, 128), p(11, 156)], radius=2 * scale, fill=LINE)
    # fuselage with the canopy at the nose, and the skids
    d.ellipse([p(-30, -52), p(30, 44)], fill=BODY, outline=LINE, width=line)
    d.ellipse([p(-19, -47), p(19, -8)], fill=GLASS, outline=LINE, width=max(1, line // 2))
    for sx in (-40, 40):
        d.rounded_rectangle([p(sx - 3, -40), p(sx + 3, 36)], radius=3 * scale, fill=LINE)

    def blade(angle, length, color, dashed=False):
        r = math.radians(angle)
        ux, uy = math.sin(r), -math.cos(r)
        nx, ny = -uy, ux
        root, wr, wt = 10, 6, 4
        if dashed:
            for t0 in range(root, length, 14):
                t1 = min(t0 + 8, length)
                d.line([p(ux * t0, uy * t0), p(ux * t1, uy * t1)], fill=color, width=round(9 * scale))
            return
        d.polygon([p(ux * root + nx * wr, uy * root + ny * wr), p(ux * length + nx * wt, uy * length + ny * wt),
                   p(ux * length - nx * wt, uy * length - ny * wt), p(ux * root - nx * wr, uy * root - ny * wr)],
                  fill=color)
        d.ellipse([p(ux * length - wt, uy * length - wt), p(ux * length + wt, uy * length + wt)], fill=color)

    # where the blades may stand now, and where they go: along the boom
    blade(55, 100, DASH, dashed=True)
    blade(235, 100, DASH, dashed=True)
    blade(0, 104, BLUE)
    blade(180, 104, BLUE)
    d.ellipse([p(-11, -11), p(11, 11)], fill=LINE)
    d.ellipse([p(-4, -4), p(4, 4)], fill=BODY)
    # the curved arrow from the grey blade back to the blue one, both ends of the rotor
    rr = 80
    for base in (0, 180):
        d.arc([p(-rr, -rr), p(rr, rr)], start=base - 90 + 14, end=base - 90 + 50, fill=BLUE,
              width=round(4 * scale))
        a = math.radians(base + 12)
        tx, ty = math.sin(a) * rr, -math.cos(a) * rr
        # the head points back along the arc (towards the blue blade)
        ux, uy = -math.cos(a), -math.sin(a)   # tangent, counter-clockwise on screen
        nx, ny = -uy, ux
        d.polygon([p(tx + ux * 10, ty + uy * 10), p(tx - ux * 4 + nx * 8, ty - uy * 4 + ny * 8),
                   p(tx - ux * 4 - nx * 8, ty - uy * 4 - ny * 8)], fill=BLUE)
    return image.resize((width, height), Image.LANCZOS)


def outputs():
    yield GFX / 'blades-boom.png', draw(220, 160)
    yield GFX / 'blades-boom-200.png', draw(440, 320)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--check', action='store_true', help='compare with the written files instead of writing')
    args = parser.parse_args()
    differing = 0
    for path, image in outputs():
        if args.check:
            same = path.exists() and Image.open(path).convert('RGBA').tobytes() == image.tobytes()
            print(('same    ' if same else 'DIFFERS ') + str(path.relative_to(ROOT)))
            differing += 0 if same else 1
        else:
            buffer = io.BytesIO()
            image.save(buffer, format='PNG', optimize=True)
            path.write_bytes(buffer.getvalue())
            print('wrote ' + str(path.relative_to(ROOT)) + ' %dx%d' % image.size)
    return 1 if differing else 0


if __name__ == '__main__':
    raise SystemExit(main())
