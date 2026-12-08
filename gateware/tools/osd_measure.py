#!/usr/bin/env python3
"""Measure the OSD mockups.

The mockups and fonts are in ui/ (this branch only):
    ui/mockups/*.png             640x480 RGBA, one OSD state each
    ui/assets/Verdana_12.ttf     pixel font, renders exactly at size 8
    ui/assets/pureprog-12.ttf    5x8 mono pixel font, exactly at size 16

Pixel classes in the mockups: transparent (video), black alpha 186 (dimmed
backdrop), white, red #FF0000, blue #0094FF.

Prints, per page, the window-relative position of every known string (the
PIL draw origin; a Verdana glyph cell's ink starts 3 rows below it, a
PureProg cell at it) and of every icon, plus the icon bitmaps and the logo
dot map.

usage: python3 tools/osd_measure.py [ui_dir]
"""
import os
import sys

import numpy as np
from numpy.lib.stride_tricks import sliding_window_view as swv
from PIL import Image, ImageDraw, ImageFont

UI = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                       '..', 'ui')
MOCK = os.path.join(UI, 'mockups')
ASSETS = os.path.join(UI, 'assets')
FONTS = {'v': ('Verdana_12.ttf', 8), 'p': ('pureprog-12.ttf', 16)}
WX, WY = 147, 101                     # window origin on the 640x480 panel
CH = ' .#RB'                          # class -> character in the dumps


def classes(page):
    im = np.array(Image.open(os.path.join(MOCK, page)).convert('RGBA')).astype(int)
    c = np.zeros(im.shape[:2], int)
    c[im[..., 3] == 186] = 1
    op = im[..., 3] == 255
    c[op & (im[..., 0] == 255) & (im[..., 1] == 255)] = 2
    c[op & (im[..., 0] == 255) & (im[..., 1] == 0)] = 3
    c[op & (im[..., 0] == 0)] = 4
    return c


def render(fk, text):
    fn, sz = FONTS[fk]
    font = ImageFont.truetype(os.path.join(ASSETS, fn), sz)
    im = Image.new('L', (400, 60), 0)
    d = ImageDraw.Draw(im)
    d.fontmode = '1'
    d.text((20, 20), text, font=font, fill=255)
    a = np.array(im) > 127
    ys, xs = np.nonzero(a)
    return a[ys.min():ys.max() + 1, xs.min():xs.max() + 1], xs.min() - 20, ys.min() - 20


def find(fg, tmpl):
    h, w = tmpl.shape
    hits = []
    for y in range(fg.shape[0] - h + 1):
        ok = (swv(fg[y:y + h], (h, w))[0] == tmpl).all(axis=(1, 2))
        hits += [(int(x), y) for x in np.nonzero(ok)[0]]
    return hits


TEXT = {
    'main-menu.png': [('v', s) for s in ['Main Menu', 'Status', 'Scaling', 'Picture Adjustment',
                                         'Options', 'Save & Exit']]
    + [('p', s) for s in ['out:', '660 x 448', '640 x 480', 'brightness', 'fw', 'digital',
                          'video', 'processor']],
    'scaling.png': [('v', s) for s in ['Scaling', 'NTSC', 'PAL', 'Horizontal Mode',
                                       'Vertical Mode', 'Squash', 'Letterbox', 'Crop', 'Back']],
    'picture-adjustment.png': [('v', s) for s in ['Picture Adjustment', 'Contrast', 'Saturation',
                                                  'Gamma', 'Scanlines', 'Back']]
    + [('p', s) for s in ['240p', '288p', '480i', '576i', '480p', '576p']],
    'status-ntsc.png': [('v', s) for s in ['Status', 'Self-Test', 'Back']]
    + [('p', s) for s in ['mode:', 'NTSC 480p', 'hTotal:', '858', 'hActive:', 'hFP:', 'hBP:',
                          'hSync:', '15kHz', 'vTotal:', '525', 'vActive:', 'vFP:', 'vBP:',
                          'vSync:', '50Hz', 'Lag:', '8 lines', '256us', 'D0', 'D1', 'D2', 'D3',
                          'D4', 'D5', 'D6', 'D7', 'CSEL', 'VCLK']],
    'status-pal.png': [('p', s) for s in ['mode:', 'PAL 576i', 'cinematic', '625']],
}

# icon templates: (page, x, y, w, h) on the 640 panel
ICONS = {
    'cursor': ('main-menu.png', 157, 202, 13, 12),
    'circle': ('picture-adjustment.png', 183, 288, 4, 4),
    'check': ('picture-adjustment.png', 219, 286, 11, 8),
    'cross': ('picture-adjustment.png', 219, 299, 8, 7),
    'heart': ('status-ntsc.png', 188, 298, 13, 11),
    'xblue': ('status-ntsc.png', 269, 298, 11, 11),
    'cell_on': ('picture-adjustment.png', 343, 205, 12, 9),
    'cell_off': ('picture-adjustment.png', 395, 205, 12, 9),
}


def main():
    pages = sorted(p for p in os.listdir(MOCK) if p.endswith('.png'))
    for page in pages:
        c = classes(page)
        white = c == 2
        print('==', page)
        for fk, s in TEXT.get(page, []):
            t, bx, by = render(fk, s)
            hits = find(white, t)
            print('  %s %-20r %s' % (fk, s, ' '.join('(%d,%d)' % (x - bx - WX, y - by - WY)
                                                    for x, y in hits) or 'NOT FOUND'))
        for k, (pg, x, y, w, h) in ICONS.items():
            t = classes(pg)[y:y + h, x:x + w] >= 2
            hits = find(c >= 2, t)
            if hits:
                print('  icon %-8s %s' % (k, ' '.join('(%d,%d)' % (x - WX, y - WY) for x, y in hits)))
    print('== icons')
    for k, (pg, x, y, w, h) in ICONS.items():
        t = classes(pg)[y:y + h, x:x + w]
        print('  %s %dx%d' % (k, w, h))
        for r in t:
            print('    ' + ''.join(CH[v] for v in r))
    # logo: 2x2 dots, rows on a 3-px grid, columns placed per letter
    c = classes('main-menu.png')
    w = c == 2
    dots = set()
    for y in range(114, 156):
        for x in range(160, 258):
            if w[y:y + 2, x:x + 2].all() and not w[y - 1, x] and not w[y, x - 1]:
                dots.add((x, y))
    xs = sorted({x for x, _ in dots})
    ys = sorted({y for _, y in dots})
    print('== logo dot columns (window x):', [x - WX for x in xs])
    print('   dot rows (window y):', [y - WY for y in ys])
    for y in ys:
        print('    ' + ''.join('#' if (x, y) in dots else '.' for x in xs))


if __name__ == '__main__':
    main()
