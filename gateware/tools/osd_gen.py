#!/usr/bin/env python3
"""OSD content generator and reference renderer.

Builds the two OSD ROM images and the Verilog definitions from
  - the pixel fonts (ui/assets),
  - the page layouts below (measured from the mockups in ui/mockups,
    tools/osd_measure.py),
  - the icons and the logo dot map (from the mockups; the logo from header.png).
The generated files go to src/osd/gen/. They are tracked: the main branch has no
generator, only these files, so after a change here they are copied over.

  python3 tools/osd_gen.py [--ui DIR] [--out DIR] [--demo] [--check]

--check renders the five mockup states with the mockups' own (quirky)
positions and compares them with the PNGs pixel for pixel, then renders them
with the normalised layout and reports where they differ (expected: the
quirks of OSD.md section 11 and nothing else).

Formats (layout RAM words are 18 bits):
  element  w0 = y[8:0] | h[4:0] << 9 | kind[3:0] << 14      (LOGO: h unused, 35)
           w1 = x[8:0] | arg[8:0] << 9
           list ends with w0 = 0 (kind END); lists are sorted by x
  string   three glyph ids per word, id0 | id1 << 6 | id2 << 12, END = 63
  lists    the header (rows < HDR_ROWS) is one list shared by all pages. A page's list
           ends with w0 = kind FOOTER: the list goes on in the footer's, which all share
  init     NV3052C init sequence (tools/lcd_init_rom.vh): kind[1:0] << 16 |
           a << 8 | b; kind 0 = command a + data b, 1 = delay a ms, 2 = end
           (read by lcd_spi_init through the layout RAM's second port, OSC clock)
  index    start[9:0] | width[4:0] << 10 | colour[1:0] << 15 (Verdana glyphs, icons;
           PureProg is mono: glyph n at PCOL_BASE + 6 n)
  enum     word 0 = setting id, word 1 + v = string address of value v
  logo     40 words: mask[11:0] | gapcode[1:0] << 12 (gap after the 2-px dot)
  fmt      op[3:0] << 14 | arg[13:0]   (status formatter program)
glyph ROM words are 16-bit glyph / icon columns, bit i = row i, then (osddemo)
  demo     event[3:0] | delay[9:0] << 4 (frames before the event)
"""
import argparse
import os
import re
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

# ----------------------------------------------------------------- constants
WIN_W, WIN_H = 345, 278
WIN_X640, WIN_X800, WIN_Y = 147, 227, 101
OVL_W, OVL_H = 197, 13
OVL_X640, OVL_X800, OVL_Y = 436, 596, 7
END_ID = 63                 # 6-bit glyph ids, three per layout RAM word
HDR_ROWS = 61               # window rows of the shared header list
FTR_ROW = 254               # the footer's first window row
V_TOP, V_H = 2, 16          # Verdana: ink rows text origin + 2 .. + 17
P_H = 10                    # PureProg: 10-row cell from the text origin
PP_ADVANCE = 6              # PureProg is mono: every glyph is 6 px wide
BAR_CELLS = 10              # a bar: 10 cells...
BAR_PITCH = 13              # ...each 12 px wide plus a 1 px gap
FW_VERSION = '1.0'

# element kinds
(K_END, K_STRV, K_STRP, K_ICON, K_ENUM, K_BAR, K_CHECK, K_CURSOR, K_CIRCLE, K_TEST, K_LOGO, K_FILL,
 K_CONFIRM, K_FOOTER) = range(14)
KIND_NAMES = 'END STRV STRP ICON ENUM BAR CHECK CURSOR CIRCLE TEST LOGO FILL CONFIRM FOOTER'.split()

# pixel classes (line buffer / reference): 0 backdrop, 1 white, 2 red, 3 blue
C_BACK, C_WHITE, C_RED, C_BLUE = 0, 1, 2, 3

# settings (osd_settings.sv). The last column is what the reference renderer shows where a
# state doesn't set a value: the setting's default, by the name it has in
# src/osd/settings_pkg.sv, which is the one place the defaults are written
SETTINGS = [
    # id, kind, nvals / (min, max), default
    ('NTSC_V', 'enum', 2, 'DEFAULT_NTSC_STRETCH'),
    ('PAL_V', 'enum', 2, 'DEFAULT_PAL_CROP'),
    # the two horizontal rows show the choice of the panel in use: (640x480, 800x480)
    ('NTSC_H', 'enum', 2, ('DEFAULT_NTSC_CROP_640', 'DEFAULT_NTSC_PILLARBOX_800')),
    ('PAL_H', 'enum', 2, ('DEFAULT_PAL_CROP_640', 'DEFAULT_PAL_PILLARBOX_800')),
    # mirror of the panel type (writes request a switch): 0 800x480, 1 640x480 SPI,
    # 2 640x480 no SPI, 3 640x480 SPI 180. Not a default: 1 is the panel the OSD bench
    # drives (sim/tb/tb_osd.sv)
    ('PANEL', 'enum', 4, 1),
    ('BRIGHT', 'bar', (0, 10), 'DEFAULT_BACKLIGHT'),     # 0: dimmer than 1
    ('CHROMA', 'enum', 2, 'DEFAULT_CHROMA_SOFT'),
    ('TIMEOUT', 'enum', 4, 'DEFAULT_OSD_TIMEOUT'),
    ('CONTRAST', 'bar', (0, 10), 'DEFAULT_CONTRAST'),
    ('SAT', 'bar', (0, 10), 'DEFAULT_SATURATION'),
    ('GAMMA', 'bar', (0, 10), 'DEFAULT_GAMMA'),
    ('SCAN', 'bar', (0, 10), 'DEFAULT_SCANLINE_LEVEL'),
    ('SCANMODES', 'bits', 6, 'DEFAULT_SCANLINE_MODES'),
    ('CTRL', 'enum', 2, 'DEFAULT_CONTROLLER_POLL'),      # GameCube controller: Sniff / Sniff + Poll
    ('CTEMP', 'bar', (0, 10), 'DEFAULT_COLOUR_TEMP'),    # 0 warm .. 5 neutral .. 10 cool
]
SID = {s[0]: i for i, s in enumerate(SETTINGS)}


def package_defaults(path):
    """The DEFAULT_* constants of settings_pkg.sv, as numbers."""
    with open(path, encoding='utf-8') as f:
        text = re.sub(r'//.*', '', f.read())
    names = {}
    # an enum's members count up from 0
    for body in re.findall(r'typedef\s+enum[^{]*\{([^}]*)\}', text):
        for number, member in enumerate(body.split(',')):
            names[member.strip()] = number

    def value(expression):
        literal = re.fullmatch(r"(?:\d+)?'([bdh])([0-9a-fA-F_]+)", expression)
        if literal:
            base = {'b': 2, 'd': 10, 'h': 16}[literal.group(1)]
            return int(literal.group(2).replace('_', ''), base)
        if expression.isdigit():
            return int(expression)
        return names[expression]        # another constant, or an enum's member

    for name, expression in re.findall(r'localparam\s[^=;]*?(\w+)\s*=\s*([^;]+);', text):
        try:
            names[name] = value(expression.strip())
        except KeyError:
            pass                        # a sum of other constants: nothing here needs it
    return {name: number for name, number in names.items() if name.startswith('DEFAULT_')}


DEFAULTS = package_defaults(os.path.join(ROOT, 'src', 'osd', 'settings_pkg.sv'))
for setting in SETTINGS:
    for name in (setting[3] if isinstance(setting[3], tuple) else (setting[3],)):
        if isinstance(name, str) and name not in DEFAULTS:
            raise SystemExit('settings_pkg.sv: %s is not there as a plain value' % name)

# menu row types
R_SUB, R_ENUM, R_BAR, R_GRID, R_SAVE, R_RESET, R_BACK = range(7)
PAGES = ['MAIN', 'STATUS', 'SCALING', 'PICTURE', 'OPTIONS']
PID = {p: i for i, p in enumerate(PAGES)}

# events (osd_menu.sv)
EVENTS = ['NONE', 'OPEN', 'CLOSE', 'UP', 'DOWN', 'LEFT', 'RIGHT', 'A', 'B', 'BRIGHT_UP', 'BRIGHT_DN', 'STOP']
EV = {e: i for i, e in enumerate(EVENTS)}

# status formatter: number sources and conditions (osd_status.sv)
SRC = {n: i for i, n in enumerate(['HTOT', 'HACT', 'VTOT', 'VACT', 'HSYNC', 'VSYNC', 'LAG', 'LAGUS',
                                   'OUTW', 'OUTH', 'HFP', 'HBP', 'VFP', 'VBP'])}
COND = {n: i for i, n in enumerate(['VALID', 'PAL', 'INTER', 'CIN', 'SHOW'])}
F_STOP, F_ORG, F_LIT, F_NUM, F_END, F_JZ, F_JMP, F_STR = range(8)

# ----------------------------------------------------------------- icons (from the mockups)
ICONS_ART = {
    'CURSOR': (C_WHITE, """
.#######.....
#########....
##########...
###########..
############.
#############
#############
############.
###########..
##########...
#########....
.#######.....
"""),
    'CIRCLE': (C_WHITE, """
.##.
####
####
.##.
"""),
    'CHECK': (C_WHITE, """
.........##
........##.
.......##..
#.....##...
##...##....
###.###....
.#####.....
..###......
"""),
    # the cross sits 1 px lower than the check: blank top row
    'CROSS': (C_WHITE, """
.........
###....##
.###.###.
..#####..
..####...
.##.###..
##...###.
#......#.
"""),
    'HEART': (C_RED, """
..###...###..
.#####.#####.
#############
#############
#############
.###########.
..#########..
...#######...
....#####....
.....###.....
......#......
"""),
    # the X sits 1 px right of the heart: blank first column
    'XBLUE': (C_BLUE, """
.##.......##
.###.....###
..###...###.
...###.###..
....#####...
.....###....
....#####...
...###.###..
..###...###.
.###.....###
.##.......##
"""),
    'CELL_ON': (C_WHITE, """
############
############
############
############
############
############
############
############
############
"""),
    'CELL_OFF': (C_WHITE, """
############
#..........#
#..........#
#..........#
#..........#
#..........#
#..........#
#..........#
############
"""),
}
ICON_NAMES = list(ICONS_ART)
ICON_ID = {n: i for i, n in enumerate(ICON_NAMES)}


def icon_bitmap(name):
    col, art = ICONS_ART[name]
    rows = [r for r in art.strip('\n').split('\n')]
    a = np.array([[c == '#' for c in r] for r in rows], bool)
    return a, col


# logo: dot columns (window x) and 12-row masks (from mockups/header.png, OSD.md 1.1)
LOGO_X = [14, 17, 20, 23, 26, 29, 34, 37, 42, 45, 48, 51, 54, 57, 62, 65, 68, 71, 74, 77, 80,
          85, 88, 91, 94, 97, 100, 105, 108, 111, 114, 117, 120, 123, 128, 131, 134, 137, 140, 143]
LOGO_Y = 15
LOGO_MAP = """
####..##.####.#.....#.####.#....######..
#####.##########...##########...#######.
##..######..#####.#####..#####..####..##
##..######..###########..#####..####..##
##..######..###########..######.####..##
##..############.#.####..######.####..##
##..############...####..####.######..##
##..######..####...####..####.######..##
##..######..####...####..####..#####..##
##..######..####...####..####..#####..##
#####.####..####...##########...#######.
####..####..####...##.####.##....#####..
"""
LOGO_DOT_ROWS = 12            # the logo is a grid of 2 x 2 px dots...
LOGO_DOT_PITCH = 3            # ...one every 3 rows (a dark row after each)
LOGO_H = LOGO_DOT_ROWS * LOGO_DOT_PITCH - 1


def logo_masks():
    rows = LOGO_MAP.strip('\n').split('\n')
    masks = []
    for c in range(len(LOGO_X)):
        m = 0
        for r in range(LOGO_DOT_ROWS):
            if rows[r][c] == '#':
                m |= 1 << r
        masks.append(m)
    gaps = [LOGO_X[i + 1] - LOGO_X[i] - 2 for i in range(len(LOGO_X) - 1)] + [0]
    code = {1: 0, 3: 1, 4: 2, 0: 3}
    return masks, [code[g] for g in gaps]


GAP_PX = [1, 3, 4, 0]

# ----------------------------------------------------------------- fonts


class Font:
    def __init__(self, path, size, top, height, name):
        from PIL import ImageFont
        self.f = ImageFont.truetype(path, size)
        self.top, self.h, self.name = top, height, name
        self.cache = {}

    def glyph(self, ch):
        if ch not in self.cache:
            from PIL import Image, ImageDraw
            adv = self.f.getlength(ch)
            assert adv == int(adv), (self.name, ch, adv)
            adv = int(adv)
            im = Image.new('L', (80, 80), 0)
            d = ImageDraw.Draw(im)
            d.fontmode = '1'
            d.text((20, 20), ch, font=self.f, fill=255)
            a = np.array(im) > 127
            g = a[20 + self.top:20 + self.top + self.h, 20:20 + adv]
            assert g.sum() == a.sum(), ('ink outside the cell', self.name, ch)
            self.cache[ch] = g
        return self.cache[ch]

    def text(self, s):
        if not s:
            return np.zeros((self.h, 0), bool)
        return np.concatenate([self.glyph(c) for c in s], axis=1)

    def check_string(self, s):
        """the glyph-by-glyph rendering equals PIL's string rendering"""
        from PIL import Image, ImageDraw
        im = Image.new('L', (600, 80), 0)
        d = ImageDraw.Draw(im)
        d.fontmode = '1'
        d.text((20, 20), s, font=self.f, fill=255)
        a = np.array(im) > 127
        t = self.text(s)
        ref = a[20 + self.top:20 + self.top + self.h, 20:20 + t.shape[1]]
        assert ref.sum() == a.sum() and (ref == t).all(), ('string differs', self.name, s)


# ----------------------------------------------------------------- page model
# element: dict(x, y, h, kind, ...)  (window-relative; y = top of the element box)


def E(kind, x, y, h, **kw):
    d = dict(kind=kind, x=x, y=y, h=h)
    d.update(kw)
    return d


def SV(x, oy, s):            # Verdana string at text origin (x, oy)
    return E(K_STRV, x, oy + V_TOP, V_H, s=s)


def SP(x, oy, s):            # PureProg string at text origin
    return E(K_STRP, x, oy, P_H, s=s)


def LIVE(x, oy, field):      # PureProg live text field
    return E(K_STRP, x, oy, P_H, live=field)


def ICON(x, y, name):
    return E(K_ICON, x, y, icon_bitmap(name)[0].shape[0], icon=name)


def CUR(x, y, row):
    return E(K_CURSOR, x, y, 12, row=row)


def ENUMV(x, oy, sid, strings):
    return E(K_ENUM, x, oy + V_TOP, V_H, sid=sid, strings=strings)


def BAR(x, y, sid):
    return E(K_BAR, x, y, 9, sid=sid)


# live text fields: name -> max characters
LIVE_FIELDS = [('MODE', 21), ('HTOT', 4), ('HACT', 4), ('HFP', 4), ('HBP', 4), ('HSYNC', 8),
               ('VTOT', 4), ('VACT', 4), ('VFP', 4), ('VBP', 4), ('VSYNC', 7), ('LAG', 10),
               ('LAGUS', 6), ('IN', 8), ('OUT', 8)]
# MODE: "NTSC 480i - cinematic" is 21; LAG: "10.5 lines" (average of two fields, half lines);
# IN, OUT: "640x480p" is 8, and so is "    none", which keeps the right edge


def common_elements(quirk=False):
    return header_elements(quirk) + footer_elements(quirk)


def header_elements(quirk=False):
    els = [E(K_LOGO, LOGO_X[0], LOGO_Y, LOGO_H),
           SP(151, 22, 'digital'), SP(151, 32, 'video'), SP(151, 42, 'processor'),
           SP(296, 43, 'fw')]
    if quirk:     # Q-d: '.' advances 5 px
        els += [SP(314, 43, '1.'), SP(325, 43, '0')]
    else:
        els += [SP(314, 43, FW_VERSION)]
    els += [E(K_FILL, 5, 58, 1, w=335)]
    return els


def footer_elements(quirk=False):
    """in: / out: and their values. The mockups have them 6 px further left, with room for
    a ninth letter that the readout never has (closer to the edge):
    an 8-letter value now ends 4 px from the window's edge."""
    if quirk:     # the mockups' places, and Q-e: 'in' 1 px left
        return [SP(266, FTR_ROW, 'in'), SP(279, FTR_ROW, ':'), LIVE(287, FTR_ROW, 'IN'),
                SP(261, FTR_ROW + 12, 'out:'), LIVE(287, FTR_ROW + 12, 'OUT')]
    return [SP(273, FTR_ROW, 'in:'), LIVE(293, FTR_ROW, 'IN'),
            SP(267, FTR_ROW + 12, 'out:'), LIVE(293, FTR_ROW + 12, 'OUT')]


def row_els(x, oy, label, row, cur_dx=18):
    return [SV(x, oy, label), CUR(x - cur_dx, oy + 3, row)]


def page_main(q=False):
    els = [SV(18, 73, 'Main Menu')]
    for i, (lab, oy) in enumerate([('Status', 98), ('Scaling', 119), ('Picture Adjustment', 140),
                                   ('Options', 161), ('Save & Exit', 195)]):
        els += row_els(28, oy, lab, i)
    rows = [(R_SUB, 0, PID['STATUS']), (R_SUB, 0, PID['SCALING']), (R_SUB, 0, PID['PICTURE']),
            (R_SUB, 0, PID['OPTIONS']), (R_SAVE, 0, 0)]
    return els, rows


H_STR = ['Squash', 'Crop', 'Stretch', 'Pillarbox']    # value + 2 * panel800


def page_scaling(q=False):
    els = [SV(18, 73, 'Scaling'), SV(31, 98, 'NTSC'), SV(31, 170, 'PAL')]
    items = [('Horizontal Mode', 116, 'NTSC_H', H_STR), ('Vertical Mode', 134, 'NTSC_V', ['Letterbox', 'Stretch']),
             ('Horizontal Mode', 188, 'PAL_H', H_STR), ('Vertical Mode', 206, 'PAL_V', ['Squash', 'Crop'])]
    rows = []
    for i, (lab, oy, sid, st) in enumerate(items):
        els += row_els(43, oy, lab, i)
        els += [ENUMV(231, oy, SID[sid], st)]
        rows.append((R_ENUM, SID[sid], 0))
    els += [SV(31, 242, 'Back'), CUR(12 if q else 13, 245, 4)]
    rows.append((R_BACK, 0, 0))
    return els, rows


# Scanlines, its mode grid and Back sit one row (21 px) lower than in
# picture-adjustment.png: Color Temp takes y 161, above Scanlines, so the scanline
# strength bar and its mode grid stay together
GRID_LABELS = [('240p', 43, 206), ('288p', 114, 206), ('480i', 43, 218), ('576i', 114, 218),
               ('480p', 43, 230), ('576p', 114, 230)]


def page_picture(q=False):
    els = [SV(18, 73, 'Picture Adjustment')]
    rows = []
    for i, (lab, oy, sid) in enumerate([('Contrast', 98, 'CONTRAST'), ('Saturation', 119, 'SAT'),
                                        ('Gamma', 140, 'GAMMA'), ('Color Temp', 161, 'CTEMP'),
                                        ('Scanlines', 182, 'SCAN')]):
        els += row_els(28, oy, lab, i)
        els += [BAR(196, oy + 6, SID[sid])]
        rows.append((R_BAR, SID[sid], 0))
    for k, (lab, x, oy) in enumerate(GRID_LABELS):
        els += [SP(x, oy, lab), E(K_CHECK, x + 29, oy, 8, bit=k), E(K_CIRCLE, x - 7, oy + 2, 4, cell=k)]
    rows.append((R_GRID, SID['SCANMODES'], 0))
    els += row_els(28, 256, 'Back', 6)
    rows.append((R_BACK, 0, 0))
    return els, rows


def page_options(q=False):
    els = [SV(18, 73, 'Options')]
    rows = []
    # Panel: the value sits in the Brightness bar's column (x 196, up to 130 px):
    # "640x480 (No SPI)" does not fit the x 231 column of the other values
    spec = [('Panel', 98, ('enum', 'PANEL', ['800x480', '640x480 (SPI)', '640x480 (No SPI)',
                                             '640x480 (180°)'])),
            ('Brightness', 119, ('bar', 'BRIGHT')),
            ('Chroma Interpolation', 140, ('enum', 'CHROMA', ['Sharp (Off)', 'Soft (On)'])),
            ('OSD Timeout', 161, ('enum', 'TIMEOUT', ['Off', '10 s', '30 s', '60 s'])),
            ('Controller', 182, ('enum', 'CTRL', ['Sniff', 'Sniff + Poll']))]
    for i, (lab, oy, it) in enumerate(spec):
        els += row_els(28, oy, lab, i)
        if it[0] == 'enum':
            els += [ENUMV(196 if it[1] == 'PANEL' else 231, oy, SID[it[1]], it[2])]
            rows.append((R_ENUM, SID[it[1]], 0))
        else:
            els += [BAR(196, oy + 6, SID[it[1]])]
            rows.append((R_BAR, SID[it[1]], 0))
    els += row_els(28, 212, 'Reset to Defaults', 5)
    rows.append((R_RESET, 0, 0))
    els += [E(K_CONFIRM, 28, 233 + V_TOP, V_H, s='Reset all settings?  A = yes  B = no')]
    els += row_els(28, 254, 'Back', 6)
    rows.append((R_BACK, 0, 0))
    return els, rows


def page_status(q=False):
    els = [SV(18, 73, 'Status'), SP(25, 96, 'mode:')]
    els += [LIVE(61, 96, 'MODE')]
    for i, (lab, f) in enumerate([('hTotal:', 'HTOT'), ('hActive:', 'HACT'), ('hFP:', 'HFP'),
                                  ('hBP:', 'HBP'), ('hSync:', 'HSYNC')]):
        oy = 116 + 10 * i
        vx = 25 + PP_ADVANCE * (len(lab) + 1)
        if q and f == 'HSYNC':
            vx = 65
        els += [SP(25, oy, lab), LIVE(vx, oy, f)]
    for i, (lab, f) in enumerate([('vTotal:', 'VTOT'), ('vActive:', 'VACT'), ('vFP:', 'VFP'),
                                  ('vBP:', 'VBP'), ('vSync:', 'VSYNC')]):
        oy = 116 + 10 * i
        vx = 139 + PP_ADVANCE * (len(lab) + 1)
        if q and f == 'VSYNC':
            vx = 180
        els += [SP(139, oy, lab), LIVE(vx, oy, f)]
    els += [SP(237, 116, 'Lag:'), LIVE(267, 116, 'LAG'), LIVE(267, 128, 'LAGUS')]
    els += [SV(18, 175, 'Self-Test')]
    labs = [('D0', 25, 199), ('D1', 65, 199), ('D2', 105, 199), ('D3', 145, 199), ('D4', 185, 199),
            ('D5', 25, 217), ('D6', 65, 217), ('D7', 105, 217), ('CSEL', 145, 217), ('VCLK', 196, 217)]
    for k, (lab, x, oy) in enumerate(labs):
        hx = x + PP_ADVANCE * len(lab) + 4
        if q and lab == 'CSEL':
            hx -= 1
        els += [SP(x, oy, lab), E(K_TEST, hx, oy - 2, 11, test=k)]
    els += [SV(31, 242, 'Back'), CUR(12 if q else 13, 245, 0)]
    rows = [(R_BACK, 0, 0)]
    return els, rows


PAGE_FUNCS = [page_main, page_status, page_scaling, page_picture, page_options]
PARENT = {'MAIN': ('MAIN', 0), 'STATUS': ('MAIN', 0), 'SCALING': ('MAIN', 1), 'PICTURE': ('MAIN', 2),
          'OPTIONS': ('MAIN', 3)}


def overlay_elements():
    return [SP(3, 2, 'brightness'), BAR(66, 2, SID['BRIGHT'])]


# ----------------------------------------------------------------- status formatter program
FMT_STRINGS = ['NTSC', 'PAL', ' - cinematic', 'unknown', '    none', 'kHz', 'Hz', ' lines', 'us']


def fmt_program():
    """list of (op, arg) with symbolic labels / strings, assembled later"""
    P = []

    def field(name):
        P.append((F_ORG, ('live', name)))

    # MODE: standard, the active lines as sent ("PAL 528i"), i / p
    V = True                                     # op flag: only with a valid input
    field('MODE')
    P += [(F_JZ, ('VALID', 'unk')), (F_JZ, ('PAL', 'ntsc')), (F_STR, 'PAL'), (F_JMP, 'm1'),
          ('label', 'ntsc'), (F_STR, 'NTSC'), ('label', 'm1'), (F_LIT, ' '), (F_NUM, ('VACT', 0)),
          (F_LIT, ('ip', 'i', 'p')),
          (F_JZ, ('CIN', 'm3')), (F_STR, ' - cinematic'), ('label', 'm3'), (F_END, 0),
          (F_JMP, 'f2'), ('label', 'unk'), (F_STR, 'unknown'), (F_END, 0), ('label', 'f2')]
    # numbers, blank without a valid input (the ops' valid flag)
    for f, src, dec, suf in [('HTOT', 'HTOT', 0, None), ('HACT', 'HACT', 0, None), ('HSYNC', 'HSYNC', 2, 'kHz'),
                             ('VTOT', 'VTOT', 0, None), ('VACT', 'VACT', 0, None), ('VSYNC', 'VSYNC', 2, 'Hz'),
                             ('LAG', 'LAG', 1, ' lines'), ('LAGUS', 'LAGUS', 0, 'us'),
                             ('HFP', 'HFP', 0, None), ('HBP', 'HBP', 0, None),     # BP includes the sync pulse
                             ('VFP', 'VFP', 0, None), ('VBP', 'VBP', 0, None)]:  # (no sync width on the bus)
        field(f)
        P += [(F_NUM, (src, dec, V))]
        if suf:
            P += [(F_STR, (suf, V))]
        P += [(F_END, 0)]
    # footer: "in: 660x528i", "out: 640x480p"
    field('IN')
    P += [(F_JZ, ('VALID', 'in0')), (F_NUM, ('HACT', 0)), (F_LIT, 'x'), (F_NUM, ('VACT', 0)),
          (F_LIT, ('ip', 'i', 'p')), (F_END, 0),
          (F_JMP, 'in1'), ('label', 'in0'), (F_STR, '    none'), (F_END, 0), ('label', 'in1')]
    field('OUT')
    P += [(F_JZ, ('SHOW', 'o0')), (F_NUM, ('OUTW', 0)), (F_LIT, 'x'), (F_NUM, ('OUTH', 0)), (F_LIT, 'p'),
          (F_END, 0), (F_JMP, 'o1'), ('label', 'o0'), (F_STR, '    none'), (F_END, 0), ('label', 'o1')]
    P += [(F_STOP, 0)]
    return P


# ----------------------------------------------------------------- demo script
def demo_script():
    """(event, delay frames). ~0.7 s per step; visits every page and row type."""
    S = []
    T = 42

    def ev(e, d=T, n=1):
        for _ in range(n):
            S.append((EV[e], d))
    ev('OPEN', 30)
    # Status, back
    ev('A'); ev('B', 150)
    # Scaling: every row, change each value and back
    ev('DOWN'); ev('A')
    for _ in range(4):
        ev('RIGHT'); ev('LEFT'); ev('DOWN')
    ev('A')                       # Back row
    # Picture: bars step and clamp, grid walk
    ev('DOWN'); ev('A')
    ev('RIGHT', T, 6); ev('LEFT', T, 6)              # contrast 5 -> 10 (clamp at 10) -> 4
    ev('RIGHT')
    ev('DOWN'); ev('LEFT', 20, 6); ev('RIGHT', 20, 5)  # saturation 0 (clamp) -> 5
    ev('DOWN')                                        # gamma
    ev('DOWN'); ev('LEFT', T, 2); ev('RIGHT', T, 4); ev('LEFT', T, 2)    # color temp: warmer, cooler, neutral
    ev('DOWN')                                        # scanlines
    ev('DOWN')                                        # into the grid (240p)
    ev('RIGHT'); ev('DOWN'); ev('LEFT'); ev('DOWN'); ev('RIGHT')
    ev('A'); ev('A')                                  # toggle 576p and back
    ev('DOWN')                                        # out to Back
    ev('UP'); ev('UP'); ev('UP'); ev('UP')            # grid bottom -> top -> Scanlines
    ev('B')
    # Options: brightness, chroma, timeout, panel switch and back, reset cancelled
    ev('DOWN'); ev('A')
    ev('DOWN'); ev('LEFT', 30, 9); ev('RIGHT', 30, 9)  # brightness 10 -> 1 -> 10
    ev('DOWN'); ev('A'); ev('A')                      # chroma on, off
    ev('DOWN'); ev('RIGHT'); ev('LEFT')               # timeout 60 s, 30 s
    ev('DOWN'); ev('A', T); ev('B', 90)               # reset: confirm shown, cancelled
    ev('UP', T); ev('UP'); ev('UP'); ev('UP')         # back to Panel
    ev('LEFT'); ev('A', 60); ev('RIGHT'); ev('A', 150)  # panel switch (800x480: browse, A) and back
    ev('B', 150)
    # Main: close by chord, brightness overlay alone, reopen
    ev('CLOSE', 60)
    ev('BRIGHT_DN', 60, 3); ev('BRIGHT_UP', 30, 3)
    ev('OPEN', 200)
    # timeout closes the menu once (30 s): wait ~32 s, reopen, Save & Exit
    ev('OPEN', 1900)
    ev('UP', 60); ev('A', 60)                         # Save & Exit (no flash in osddemo)
    ev('STOP', 300)
    return S


# ----------------------------------------------------------------- assembly
class Gen:
    def __init__(self, ui, demo):
        A = os.path.join(ui, 'assets')
        self.fv = Font(os.path.join(A, 'Verdana_12.ttf'), 8, V_TOP, V_H, 'verdana')
        self.fp = Font(os.path.join(A, 'pureprog-12.ttf'), 16, 0, P_H, 'pureprog')
        self.demo = demo

    def build(self):
        pages = [f(False) for f in PAGE_FUNCS]
        # glyph sets
        vchars, pchars = set(), set('0123456789.')
        def scan(els):
            for e in els:
                if e['kind'] in (K_STRV, K_CONFIRM):
                    vchars.update(e['s'])
                elif e['kind'] == K_ENUM:
                    for s in e['strings']:
                        vchars.update(s)
                elif e['kind'] == K_STRP and 's' in e:
                    pchars.update(e['s'])
        for els, _ in pages:
            scan(els)
        scan(common_elements())
        scan(overlay_elements())
        for s in FMT_STRINGS:
            pchars.update(s)
        pchars.update('ipx ')     # formatter literals (F_LIT)
        # digits first (glyph id = digit), then '.', then the rest
        self.plist = list('0123456789.') + sorted(pchars - set('0123456789.'))
        self.vlist = sorted(vchars)
        self.pid = {c: i for i, c in enumerate(self.plist)}
        assert len(self.vlist) < END_ID and len(self.plist) < END_ID, (len(self.vlist), len(self.plist))
        self.vid = {c: i for i, c in enumerate(self.vlist)}
        # glyph ROM: columns
        romc = []
        self.vidx, self.pidx, self.iidx = [], [], []
        for c in self.vlist:
            g = self.fv.glyph(c)
            self.vidx.append((len(romc), g.shape[1]))
            romc += [col_word(g[:, k]) for k in range(g.shape[1])]
        self.pcol_base = len(romc)          # PureProg is mono: glyph id n at base + PP_ADVANCE n
        for c in self.plist:
            g = self.fp.glyph(c)
            assert g.shape[1] == PP_ADVANCE, c
            romc += [col_word(g[:, k]) for k in range(PP_ADVANCE)]
        for n in ICON_NAMES:
            g, col = icon_bitmap(n)
            assert g.shape[0] <= 16
            self.iidx.append((len(romc), g.shape[1], col))
            romc += [col_word(g[:, k]) for k in range(g.shape[1])]
        self.romc = romc
        # layout RAM
        T = []
        strings = {}           # (font, text) -> word address (relative to STR_BASE)
        S = []                 # string words
        def string(font, text):
            key = (font, text)
            if key not in strings:
                ids = [(self.vid if font == 'v' else self.pid)[c] for c in text] + [END_ID]
                while len(ids) % 3:
                    ids.append(END_ID)
                strings[key] = len(S)
                S.extend(ids[i] | ids[i + 1] << 6 | ids[i + 2] << 12 for i in range(0, len(ids), 3))
            return strings[key]
        live = {}
        enums = []             # (sid, [string addr]) -> table address relative to TAB_BASE
        TB = []
        def enum_table(sid, strs):
            addr = len(TB)
            TB.append(sid)
            TB.extend(string('v', s) for s in strs)
            return addr
        # live region first in the strings area (fixed addresses)
        for name, n in LIVE_FIELDS:
            live[name] = len(S)
            S.extend([END_ID * 0x1041] * ((n + 3) // 3))
        self.live = live
        self.live_words = len(S)

        def enc_list(els):
            out = []
            for e in sorted(els, key=lambda e: (e['x'], e['y'])):
                k = e['kind']
                if k in (K_STRV, K_CONFIRM):
                    arg = string('v', e['s'])
                elif k == K_STRP:
                    arg = live[e['live']] if 'live' in e else string('p', e['s'])
                elif k == K_ICON:
                    arg = ICON_ID[e['icon']]
                elif k == K_ENUM:
                    arg = enum_table(e['sid'], e['strings'])
                elif k == K_BAR:
                    arg = e['sid']
                elif k == K_CHECK:
                    arg = e['bit']
                elif k == K_CURSOR:
                    arg = e['row']
                elif k == K_CIRCLE:
                    arg = e['cell']
                elif k == K_TEST:
                    arg = e['test']
                elif k == K_FILL:
                    arg = e['w']
                else:
                    arg = 0
                assert 0 <= arg < 512 and 0 <= e['x'] < 512 and 0 <= e['y'] < 512, e
                h = 0 if k == K_LOGO else e['h']
                assert h < 32
                out.append(e['y'] | h << 9 | k << 14)
                out.append(e['x'] | arg << 9)
            out.append(0)
            return out

        # check: elements on a common row do not overlap
        lists = []
        for p, (els, rows) in enumerate(pages):
            self.check_overlap(common_elements() + els, PAGES[p])
            assert all(e['y'] >= HDR_ROWS for e in els), PAGES[p]
            # the footer's list follows a page's own: everything of the page that shares a
            # row with the footer has to be left of it, since a row is drawn left to right
            footer_x = min(e['x'] for e in footer_elements())
            assert all(e['x'] + self.elem_width(e) <= footer_x for e in els
                       if e['y'] + e['h'] > FTR_ROW), PAGES[p]
            lists.append(els)
        assert all(e['y'] + (LOGO_H if e['kind'] == K_LOGO else e['h']) <= HDR_ROWS for e in header_elements())
        self.check_overlap(overlay_elements(), 'overlay')
        # a page's list ends by going on to the footer's (the last list), not with END
        enc = [enc_list(l)[:-1] + [K_FOOTER << 14] for l in lists]
        enc += [enc_list(overlay_elements()), enc_list(header_elements()), enc_list(footer_elements())]
        # layout: lists, strings, tables, indices, logo, fmt, demo
        self.list_base = []
        for l in enc:
            self.list_base.append(len(T))
            T.extend(l)
        # fmt strings
        for s in FMT_STRINGS:
            string('p', s)
        self.str_base = len(T)
        T.extend(S)
        self.tab_base = len(T)
        T.extend(TB)
        self.vidx_base = len(T)
        T.extend(st | w << 10 for st, w in self.vidx)
        self.iidx_base = len(T)
        T.extend(st | w << 10 | c << 15 for st, w, c in self.iidx)
        self.init_base = len(T)
        T.extend(init_words())
        self.logo_base = len(T)
        masks, gaps = logo_masks()
        T.extend(m | g << 12 for m, g in zip(masks, gaps))
        # formatter program
        self.fmt_base = len(T)
        prog = fmt_program()
        labels, addr = {}, 0
        for op in prog:
            if op[0] == 'label':
                labels[op[1]] = addr
            else:
                addr += 1
        for op, arg in [p for p in prog if p[0] != 'label']:
            if op == F_ORG:
                a = live[arg[1]]
            elif op == F_LIT:
                # ('ip', a, b): a when interlaced, else b (flag bit 12)
                a = (self.pid[arg[1]] | self.pid[arg[2]] << 6 | 1 << 12) if isinstance(arg, tuple)                     else self.pid[arg]
            elif op == F_NUM:
                a = SRC[arg[0]] | arg[1] << 5 | (1 << 13 if len(arg) > 2 and arg[2] else 0)
                assert SRC[arg[0]] < 32
            elif op == F_JZ:
                a = COND[arg[0]] | labels[arg[1]] << 4
            elif op == F_JMP:
                a = labels[arg]
            elif op == F_STR:
                a = (strings[('p', arg[0])] | 1 << 13) if isinstance(arg, tuple) else strings[('p', arg)]
            else:
                a = 0
            assert a < (1 << 14)
            T.append(op << 14 | a)
        self.romt_len = len(T)
        # demo script in glyph ROM (read in the frame's idle lines)
        self.demo_base = len(romc)
        self.demo_len = 0
        if self.demo:
            ds = demo_script()
            self.demo_len = len(ds)
            romc.extend(e | d << 4 for e, d in ds)
        assert len(T) <= 1024, ('layout RAM overflow', len(T))
        assert len(romc) <= 1024, ('glyph ROM overflow', len(romc))
        self.romt = T + [0] * (1024 - len(T))
        self.romc = romc + [0] * (1024 - len(romc))
        self.pages = pages
        self.strings = strings
        return self

    def elem_width(self, e):
        k = e['kind']
        if k in (K_STRV, K_CONFIRM):
            return self.fv.text(e['s']).shape[1]
        if k == K_STRP:
            if 'live' in e:
                return PP_ADVANCE * dict(LIVE_FIELDS)[e['live']]
            return self.fp.text(e['s']).shape[1]
        if k == K_ENUM:
            return max(self.fv.text(s).shape[1] for s in e['strings'])
        if k == K_BAR:
            return 130
        if k == K_LOGO:
            return LOGO_X[-1] + 2 - LOGO_X[0]
        if k == K_FILL:
            return e['w']
        name = {K_ICON: e.get('icon'), K_CHECK: 'CHECK', K_CURSOR: 'CURSOR', K_CIRCLE: 'CIRCLE',
                K_TEST: 'HEART'}[k]
        return icon_bitmap(name)[0].shape[1]

    def check_overlap(self, els, name):
        spans = [(e['y'], e['y'] + (LOGO_H if e['kind'] == K_LOGO else e['h']), e['x'],
                  e['x'] + self.elem_width(e), e) for e in els]
        for i, a in enumerate(spans):
            for b in spans[i + 1:]:
                if a[0] < b[1] and b[0] < a[1] and a[2] < b[3] and b[2] < a[3]:
                    raise SystemExit('overlap on %s: %r / %r' % (name, a[4], b[4]))

    # ------------------------------------------------------------- output files
    def write(self, out):
        os.makedirs(out, exist_ok=True)
        with open(os.path.join(out, 'osd_glyph_rom.vh'), 'w', newline='\n') as f:
            f.write('// generated by tools/osd_gen.py - do not edit\n')
            f.write('// glyph and icon columns (bit i = pixel row i), then the demo script\n')
            for i, w in enumerate(self.romc):
                f.write("glyph_rom[%d] = 16'h%04X;\n" % (i, w))
        with open(os.path.join(out, 'osd_layout_ram.vh'), 'w', newline='\n') as f:
            f.write('// generated by tools/osd_gen.py - do not edit\n')
            f.write('// element lists, strings, enum tables, glyph index, panel init, logo, formatter\n')
            for i, w in enumerate(self.romt):
                f.write("layout_ram[%d] = 18'h%05X;\n" % (i, w))
        L = ['// generated by tools/osd_gen.py - do not edit',
             '//',
             "// the OSD's layout and content as constants and small lookup functions. Include it",
             '// inside a module body']

        def group(title):
            L.append('')
            L.append('// ---- ' + title)

        def lp(n, v, w=None, note=None):
            L.append('localparam %s = %s;%s' % (n, ("%d'd%d" % (w, v)) if w else str(v),
                                                ('    // ' + note) if note else ''))

        group('window geometry, in panel pixels')
        lp('OSD_WIN_W', WIN_W); lp('OSD_WIN_H', WIN_H)
        lp('OSD_WIN_X640', WIN_X640); lp('OSD_WIN_X800', WIN_X800); lp('OSD_WIN_Y', WIN_Y)
        lp('OSD_OVERLAY_W', OVL_W); lp('OSD_OVERLAY_H', OVL_H)
        lp('OSD_OVERLAY_X640', OVL_X640); lp('OSD_OVERLAY_X800', OVL_X800); lp('OSD_OVERLAY_Y', OVL_Y)
        lp('HEADER_ROWS', HDR_ROWS, 9, 'the window rows drawn from the header list')

        group('element kinds (word 0 of a list element)')
        kind_out = {'STRV': 'TEXT_VERDANA', 'STRP': 'TEXT_PUREPROG', 'FILL': 'RULE'}
        for i, k in enumerate(KIND_NAMES):
            lp('KIND_' + kind_out.get(k, k), i, 4)

        group("pages, and where each page's element list starts in the layout RAM")
        for i, p in enumerate(PAGES):
            lp('PAGE_' + p, i, 3)
        for i, p in enumerate(PAGES):
            lp('LIST_' + p, self.list_base[i], 10)
        lp('LIST_OVERLAY', self.list_base[-3], 10)
        lp('LIST_HEADER', self.list_base[-2], 10)
        lp('LIST_FOOTER', self.list_base[-1], 10, "where every page's list goes on (KIND_FOOTER)")

        group("the layout RAM's other regions")
        lp('STRINGS_BASE', self.str_base, 10, 'three glyph ids per word')
        lp('ENUM_TABLES_BASE', self.tab_base, 10, "a setting's id, then a string address per value")
        lp('VERDANA_INDEX_BASE', self.vidx_base, 10, 'per glyph: first column | width << 10')
        lp('INIT_BASE', self.init_base, 10, "the panel's init sequence")
        lp('LOGO_BASE', self.logo_base, 10, 'one mask word per dot column')
        lp('FORMAT_BASE', self.fmt_base, 10, "the Status formatter's program")

        group("the glyph ROM's regions")
        lp('PUREPROG_BASE', self.pcol_base, 10, 'glyph n at base + n x PUREPROG_ADVANCE')
        lp('PUREPROG_ADVANCE', PP_ADVANCE, 3, 'columns per PureProg glyph')
        lp('DEMO_BASE', self.demo_base, 10, 'the demo script')
        lp('DEMO_STEPS', self.demo_len, 10)

        group('glyph ids')
        lp('GLYPH_END', END_ID, 6, 'ends a string')
        lp('GLYPH_DOT', self.pid['.'], 6)

        group('the logo and the bars')
        lp('LOGO_COLUMNS', len(LOGO_X), 6)
        lp('LOGO_HEIGHT', LOGO_H, 6)
        lp('LOGO_DOT_ROWS', LOGO_DOT_ROWS, 4)
        lp('LOGO_DOT_PITCH', LOGO_DOT_PITCH, 2)
        lp('BAR_CELLS', BAR_CELLS, 4)
        lp('BAR_PITCH', BAR_PITCH, 4, 'columns per cell, the last one a gap')

        group('pixel classes: what a pixel of the line buffer shows')
        lp('PX_BACKDROP', C_BACK, 2, 'the video, dimmed')
        lp('PX_WHITE', C_WHITE, 2); lp('PX_RED', C_RED, 2); lp('PX_BLUE', C_BLUE, 2)

        group('icons: first column in the glyph ROM, width, pixel class')
        class_names = {C_BACK: 'PX_BACKDROP', C_WHITE: 'PX_WHITE', C_RED: 'PX_RED', C_BLUE: 'PX_BLUE'}
        for n, (st, w, c) in zip(ICON_NAMES, self.iidx):
            lp('ICON_%s_START' % n, st, 10); lp('ICON_%s_WIDTH' % n, w, 5)
            L.append('localparam ICON_%s_CLASS = %s;' % (n, class_names[c]))

        group('settings')
        for i, s in enumerate(SETTINGS):
            lp('SET_' + s[0], i, 4)

        group('events')
        for i, e in enumerate(EVENTS):
            lp('EVENT_' + e, i, 4)

        group("the Status formatter: operations, the values it can print, the conditions it can test")
        for i, n in enumerate(['STOP', 'ORG', 'LIT', 'NUM', 'END', 'JZ', 'JMP', 'STR']):
            lp('OP_' + n, i, 4)
        for n, i in SRC.items():
            lp('VALUE_' + n, i, 5)
        for n, i in COND.items():
            lp('COND_' + n, i, 4)

        group('menu row types')
        ROW_TYPES = ['SUB', 'ENUM', 'BAR', 'GRID', 'SAVE', 'RESET', 'BACK']
        for i, n in enumerate(ROW_TYPES):
            lp('ROW_' + n, i, 3)

        def table(name, width, arg, cases, default, note):
            L.append('')
            L.append('// ' + note)
            L.append('function [%d:0] %s(%s);' % (width - 1, name, arg))
            L.append('    case (%s)' % ('{page, row}' if 'row' in arg else arg.split()[-1]))
            pad = max(len(c) for c, v in cases) if cases else 0
            for c, v in cases:
                L.append('        %-*s %s = %s;' % (pad + 1, c + ':', name, v))
            L.append('        %-*s %s = %s;' % (pad + 1, 'default:', name, default))
            L.append('    endcase')
            L.append('endfunction')

        group("the menu's structure")
        PR = 'input [2:0] page, input [2:0] row'
        table('page_last_row', 3, 'input [2:0] page',
              [('PAGE_' + PAGES[i], "3'd%d" % (len(rows) - 1)) for i, (_, rows) in enumerate(self.pages)],
              "3'd0", 'the last row of each page')
        # every page hangs off the main page, so the parent is a constant. A menu with a
        # second level needs the table back (and osd_menu.sv to use it)
        parents = set(PARENT[p][0] for p in PAGES)
        assert parents == {'MAIN'}, 'a page has a parent other than Main: emit a parent_page table'
        L.append('')
        L.append('// Back (or B) on a page returns to this page ...')
        L.append('localparam PARENT_PAGE = PAGE_MAIN;')
        table('parent_row', 3, 'input [2:0] page', [('PAGE_' + p, "3'd%d" % PARENT[p][1]) for p in PAGES],
              "3'd0", '... and this row of it')
        rows_all = [(PAGES[i], j, t, s, tg) for i, (_, rows) in enumerate(self.pages)
                    for j, (t, s, tg) in enumerate(rows)]
        # only enum, bar and grid rows carry a setting, only submenu rows a target
        assert all(s == 0 for p, j, t, s, tg in rows_all if ROW_TYPES[t] not in ('ENUM', 'BAR', 'GRID'))
        assert all(tg == 0 for p, j, t, s, tg in rows_all if ROW_TYPES[t] != 'SUB')
        table('row_type_at', 3, PR,
              [("{PAGE_%s, 3'd%d}" % (p, j), 'ROW_' + ROW_TYPES[t]) for p, j, t, s, tg in rows_all],
              'ROW_BACK', "each row's type")
        table('row_setting_at', 4, PR,
              [("{PAGE_%s, 3'd%d}" % (p, j), 'SET_' + SETTINGS[s][0]) for p, j, t, s, tg in rows_all
               if ROW_TYPES[t] in ('ENUM', 'BAR', 'GRID')],
              "4'd0", 'the setting an enum, bar or grid row changes')
        table('row_target_at', 3, PR,
              [("{PAGE_%s, 3'd%d}" % (p, j), 'PAGE_' + PAGES[tg]) for p, j, t, s, tg in rows_all
               if ROW_TYPES[t] == 'SUB'],
              'PAGE_MAIN', 'the page a submenu row opens')
        table('page_list', 10, 'input [2:0] page', [('PAGE_' + p, 'LIST_' + p) for p in PAGES],
              'LIST_MAIN', "each page's element list")
        table('setting_max', 4, 'input [3:0] setting',
              [('SET_' + s[0], "4'd%d" % (s[2] - 1 if s[1] == 'enum' else (s[2][1] if s[1] == 'bar' else 0)))
               for s in SETTINGS],
              "4'd0", "a setting's largest value: an enum's last choice, a bar's top level")
        with open(os.path.join(out, 'osd_defs.vh'), 'w', newline='\n') as f:
            f.write('\n'.join(L) + '\n')
        print('osd_gen: glyph ROM %d / 1024 words (demo %d), layout RAM %d / 1024 words (lists %d, strings %d incl. '
              'live %d, tables %d, fmt %d), glyphs V %d P %d' %
              (self.demo_base + self.demo_len, self.demo_len, self.romt_len, self.str_base,
               self.tab_base - self.str_base, self.live_words, self.vidx_base - self.tab_base,
               self.romt_len - self.fmt_base, len(self.vlist), len(self.plist)))

    # ------------------------------------------------------------- reference renderer
    def render(self, st, quirk=False):
        """640x480 classes: -1 video (transparent), 0 backdrop, 1 white, 2 red, 3 blue.
        st: dict(open, page, row, grid, cell, confirm, set{sid: v}, panel800, live{field: text
        or [(dx, text)]}, tests[10], ovl, both_cursors)"""
        img = np.full((480, 800 if st.get('panel800') else 640), -1, int)
        p800 = st.get('panel800', 0)
        if st.get('open'):
            els = common_elements(quirk) + PAGE_FUNCS[st['page']](quirk)[0]
            self.draw_window(img, WIN_X800 if p800 else WIN_X640, WIN_Y, WIN_W, WIN_H, els, st)
        if st.get('ovl'):
            self.draw_window(img, OVL_X800 if p800 else OVL_X640, OVL_Y, OVL_W, OVL_H, overlay_elements(), st)
        return img

    def setting(self, st, sid):
        """A setting's value in a state: what the state says, else its default."""
        if sid in st['set']:
            return st['set'][sid]
        default = SETTINGS[sid][3]
        if isinstance(default, tuple):
            default = default[1 if st.get('panel800') else 0]
        return DEFAULTS[default] if isinstance(default, str) else default

    def draw_window(self, img, x0, y0, w, h, els, st):
        win = np.zeros((h, w), int)
        for e in els:
            for (dx, g, col) in self.elem_pixels(e, st):
                gh, gw = g.shape
                x, y = e['x'] + dx, e['y']
                win[y:y + gh, x:x + gw][g[:h - y, :w - x]] = col
        for (cy, cx) in [(0, 0), (0, w - 1), (h - 1, 0), (h - 1, w - 1)]:
            win[cy, cx] = -1
        reg = img[y0:y0 + h, x0:x0 + w]
        m = win >= 0
        reg[m] = win[m]

    def elem_pixels(self, e, st):
        k = e['kind']
        if k == K_STRV:
            return [(0, self.fv.text(e['s']), C_WHITE)]
        if k == K_CONFIRM:
            return [(0, self.fv.text(e['s']), C_WHITE)] if st.get('confirm') else []
        if k == K_STRP:
            if 'live' in e:
                v = st.get('live', {}).get(e['live'], '')
                if isinstance(v, str):
                    v = [(0, v)]
                return [(dx, self.fp.text(t), C_WHITE) for dx, t in v]
            return [(0, self.fp.text(e['s']), C_WHITE)]
        if k == K_ENUM:
            v = self.setting(st, e['sid'])
            if e['sid'] in (SID['NTSC_H'], SID['PAL_H']):
                v += 2 * st.get('panel800', 0)
            return [(0, self.fv.text(e['strings'][v]), C_WHITE)]
        if k == K_BAR:
            v = self.setting(st, e['sid'])
            out = []
            for c in range(BAR_CELLS):
                g, col = icon_bitmap('CELL_ON' if c < v else 'CELL_OFF')
                out.append((BAR_PITCH * c, g, col))
            return out
        if k == K_CHECK:
            on = (self.setting(st, SID['SCANMODES']) >> e['bit']) & 1
            g, col = icon_bitmap('CHECK' if on else 'CROSS')
            return [(0, g, col)]
        if k == K_CURSOR:
            show = st.get('row') == e['row'] and (not st.get('grid') or st.get('both_cursors'))
            return [(0, icon_bitmap('CURSOR')[0], C_WHITE)] if show else []
        if k == K_CIRCLE:
            show = st.get('grid') and st.get('cell') == e['cell']
            return [(0, icon_bitmap('CIRCLE')[0], C_WHITE)] if show else []
        if k == K_TEST:
            ok = st.get('tests', [1] * 10)[e['test']]
            g, col = icon_bitmap('HEART' if ok else 'XBLUE')
            return [(0, g, col)]
        if k == K_ICON:
            g, col = icon_bitmap(e['icon'])
            return [(0, g, col)]
        if k == K_FILL:
            return [(0, np.ones((1, e['w']), bool), C_WHITE)]
        if k == K_LOGO:
            rows = LOGO_MAP.strip('\n').split('\n')
            g = np.zeros((LOGO_H, LOGO_X[-1] + 2 - LOGO_X[0]), bool)
            for c, x in enumerate(LOGO_X):
                for r in range(LOGO_DOT_ROWS):
                    if rows[r][c] == '#':
                        g[LOGO_DOT_PITCH * r:LOGO_DOT_PITCH * r + 2, x - LOGO_X[0]:x - LOGO_X[0] + 2] = True
            return [(0, g, C_WHITE)]
        return []


def init_words():
    """NV3052C init sequence, packed: command + data pairs, delays, end"""
    import re
    src = open(os.path.join(ROOT, 'tools', 'lcd_init_rom.vh')).read()
    e = [int(v, 16) for _, v in re.findall(r"9'd(\d+): rom = 10'h([0-9A-Fa-f]+)", src)]
    out, i = [], 0
    while i < len(e):
        t, v = e[i] >> 8, e[i] & 0xFF
        if t == 1:
            assert e[i + 1] >> 8 == 0, i
            out.append(v << 8 | (e[i + 1] & 0xFF))
            i += 2
        elif t == 2:
            out.append(1 << 16 | v << 8)
            i += 1
        elif t == 3:
            out.append(2 << 16)
            break
        else:
            raise SystemExit('init: data without a command at %d' % i)
    assert out[-1] == 2 << 16
    # the charge-pump levels the vendor sequence lacks, right after the page-1 0x27 write
    # VGH 15 V (0x99 = 0x54), VGL -13 V (0x9B = 0x5B; VGH - VGL 28 V vs 32 V max)
    pg, ins = None, []
    for x in out:
        if x >> 8 == 0xFF:
            pg = x & 0xFF
        ins.append(x)
        if pg == 0x01 and x >> 16 == 0 and (x >> 8) & 0xFF == 0x27:
            ins += [0x9954, 0x9B5B]
    assert len(ins) == len(out) + 2
    out = ins
    # page selects (FF 30, FF 52, FF p) as one word of kind 3 (lcd_spi_init expands them)
    pk, i = [], 0
    while i < len(out):
        if (i + 2 < len(out) and out[i] == 0xFF30 and out[i + 1] == 0xFF52
                and out[i + 2] >> 8 == 0xFF):
            pk.append(3 << 16 | (out[i + 2] & 0xFF))
            i += 3
        else:
            pk.append(out[i])
            i += 1
    return pk


def col_word(col):
    w = 0
    for i, b in enumerate(col):
        if b:
            w |= 1 << i
    return w


# ----------------------------------------------------------------- mockup check
MOCK_STATES = {
    'main-menu.png': dict(open=1, page=PID['MAIN'], row=0, ovl=1, set={SID['BRIGHT']: 4},
                          live={'IN': '660 x 448', 'OUT': '640 x 480'}),
    'scaling.png': dict(open=1, page=PID['SCALING'], row=2, set={SID['PAL_H']: 1},
                        live={'IN': '660 x 448', 'OUT': '640 x 480'}),
    'picture-adjustment.png': dict(open=1, page=PID['PICTURE'], row=0, grid=1, cell=0, both_cursors=1, ovl=1,
                                   set={SID['BRIGHT']: 4, SID['CONTRAST']: 4, SID['SAT']: 4, SID['GAMMA']: 4,
                                        SID['SCAN']: 4, SID['SCANMODES']: 0b000011},
                                   live={'IN': '660 x 448', 'OUT': '640 x 480'}),
    'status-ntsc.png': dict(open=1, page=PID['STATUS'], row=0, tests=[1, 1, 0, 1, 1, 1, 1, 1, 1, 1],
                            live={'MODE': 'NTSC 480p', 'HTOT': '858', 'VTOT': '525', 'HSYNC': '15kHz',
                                  'VSYNC': '50Hz', 'LAG': '8 lines', 'LAGUS': '256us',
                                  'IN': '660 x 448', 'OUT': '640 x 480'}),
    'status-pal.png': dict(open=1, page=PID['STATUS'], row=0, tests=[1, 1, 0, 1, 1, 1, 1, 1, 1, 1],
                           live={'MODE': [(4, 'PAL 576i'), (59, '-'), (71, 'cinematic')], 'HTOT': '858',
                                 'VTOT': '625', 'HSYNC': '15kHz', 'VSYNC': '50Hz', 'LAG': '8 lines',
                                 'LAGUS': '256us', 'IN': '660 x 448', 'OUT': '640 x 480'}),
    # the header as it is now: the DIAMOND logo. The window is empty
    # between header and footer
    'header.png': dict(open=1, page=PID['MAIN'], row=0, live={'IN': '660 x 448', 'OUT': '640 x 480'}),
}
# header.png came after the page mockups, which still have the logo before it: in those
# the logo and the three lines beside it (left of this window x) are not compared, and
# header.png is compared in the header's rows and from the footer's first row on
HEADER_MOCKUP = 'header.png'
HEADER_LOGO_END = 290


def mock_classes(path):
    from PIL import Image
    im = np.array(Image.open(path).convert('RGBA')).astype(int)
    c = np.full(im.shape[:2], -1, int)
    c[im[..., 3] == 186] = 0
    op = im[..., 3] == 255
    c[op & (im[..., 0] == 255) & (im[..., 1] == 255)] = 1
    c[op & (im[..., 0] == 255) & (im[..., 1] == 0)] = 2
    c[op & (im[..., 0] == 0)] = 3
    return c


# departures from a mockup: Picture gets a Color Temp row at
# window y 161; Scanlines, its grid and Back moved 21 px down, the footer (right, from
# y 254) stays; the new row's band is not compared.
#   mockup: (band y0, dy, [(src y0, src y1, x0, x1) moved by dy])
SHIFTED = {'picture-adjustment.png': (161, 21, [(161, 254, 0, 261), (161, 233, 261, 345)])}


def mock_expect(name, m):
    """the mockup with an approved shift applied, and the mask of pixels to compare"""
    mask = np.ones(m.shape, dtype=bool)
    rows = mask.reshape(480, 640)
    if name == HEADER_MOCKUP:
        rows[WIN_Y + HDR_ROWS:WIN_Y + FTR_ROW, WIN_X640:WIN_X640 + WIN_W] = False
    else:
        rows[WIN_Y:WIN_Y + HDR_ROWS, WIN_X640:WIN_X640 + HEADER_LOGO_END] = False
    if name not in SHIFTED:
        return m, mask
    y0, dy, rects = SHIFTED[name]
    e = m.copy().reshape(480, 640)
    src = m.reshape(480, 640)
    mk = mask.reshape(480, 640)
    for a0, a1, x0, x1 in rects:
        a1 = min(a1, WIN_H - 1 - dy)          # the window's last row (edge, corner cuts) stays
        e[WIN_Y + a0 + dy:WIN_Y + a1 + dy, WIN_X640 + x0:WIN_X640 + x1] =             src[WIN_Y + a0:WIN_Y + a1, WIN_X640 + x0:WIN_X640 + x1]
    mk[WIN_Y + y0:WIN_Y + y0 + dy, WIN_X640:WIN_X640 + WIN_W] = False
    return e.reshape(m.shape), mk.reshape(m.shape)


def check(g, ui):
    ok = True
    for name, st in MOCK_STATES.items():
        m0 = mock_classes(os.path.join(ui, 'mockups', name))
        m, mask = mock_expect(name, m0)
        q = np.where(mask, g.render(st, quirk=True), m)
        nd = int((q != m).sum())
        n = np.where(mask, g.render(st, quirk=False), m)
        ys, xs = np.nonzero(n != m)
        where = ''
        if len(xs):
            where = ' normalised layout differs in x %d-%d, y %d-%d (%d px)' % (
                xs.min() - WIN_X640, xs.max() - WIN_X640, ys.min() - WIN_Y, ys.max() - WIN_Y, len(xs))
        print('%-24s quirk-mode diff %d px%s' % (name, nd, where))
        if nd:
            ok = False
            yy, xx = np.nonzero(q != m)
            print('   first diffs (window x, y):', list(zip((xx - WIN_X640)[:10], (yy - WIN_Y)[:10])))
    # glyph strings equal PIL string rendering
    for els, _ in g.pages:
        for e in els + common_elements() + overlay_elements():
            if e['kind'] in (K_STRV, K_CONFIRM):
                g.fv.check_string(e['s'])
            elif e['kind'] == K_STRP and 's' in e:
                g.fp.check_string(e['s'])
            elif e['kind'] == K_ENUM:
                for s in e['strings']:
                    g.fv.check_string(s)
    print('mockup check:', 'PASS' if ok else 'FAIL')
    return ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--ui', default=os.environ.get('OSD_UI', os.path.join(ROOT, 'ui')))
    ap.add_argument('--out', default=os.path.join(ROOT, 'src', 'osd', 'gen'))
    ap.add_argument('--demo', action='store_true', help='include the demo script (osddemo build)')
    ap.add_argument('--check', action='store_true')
    a = ap.parse_args()
    g = Gen(a.ui, a.demo).build()
    g.write(a.out)
    if a.check and not check(g, a.ui):
        sys.exit(1)


if __name__ == '__main__':
    main()
