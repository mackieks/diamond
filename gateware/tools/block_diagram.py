"""Diamond RTL block diagram (lcd_top), plain schematic-style SVG.

usage: py -3 tools/block_diagram.py OUT.svg

Drawn by hand from src/top/lcd_top.sv on main; update the coordinates when the
top level changes.

Layout: block edges sit on a 10 px grid. The blocks stand in six columns
(A..F) that the three clock domains share, and in rows whose tops line up;
the picture path runs along one line (SPINE) from the VData pin to the LCD
pins. Text comes in three sizes: 13 px block titles, 12 px prose and module
names, 11 px signal names. Prose is sans, every RTL name is monospace.
A clock input points between two lines of a block's text (40 px below its
top); a bus's bit count stands to the upper right of its tick
"""
import math
import sys
from xml.sax.saxutils import escape

W, H = 1690, 1250

# ---- columns
PIN_L = 110                 # input pins
TRUNK = 130                 # VClock, down the outside of the domains
DOM_L, DOM_R = 150, 1540    # the domains' outer borders
SPLIT_L, SPLIT_R = 690, 710  # VClock | clk_lcd border, behind the line store
A0, AW = 180, 160
B0, BW = 400, 150
C0, CW = 620, 160
D0, DW = 830, 180
E0, EW = 1070, 180
F0, FW = 1360, 150
A1, B1, C1, D1, E1, F1 = A0 + AW, B0 + BW, C0 + CW, D0 + DW, E0 + EW, F0 + FW
PIN_R = 1580                # output pins

# ---- rows
DOM_T, DOM_B = 40, 630      # VClock and clk_lcd domains
Y0 = 80                     # colour_ctl, and the net labels above the OSD
Y1, H1 = 160, 150           # the picture path
SPINE = Y1 + 75             # its bus
SIDE = Y1 + 115             # second port of the row (addr, src_line, menu state)
Y2 = 380                    # in_timing, out_ctrl, OSD status
GAP = 640                   # between the domains: VClock runs here
OSC_T, OSC_B = 650, 1120    # oscillator domain
O1 = 690                    # its first row

STUB = 20                   # wire between a block and its net label
PAD = 12                    # text inset in a block; sub-blocks sit at the same inset
INK = "#1f2328"

out = []


def emit(s):
    out.append(s)


def n(v):
    return f"{v:g}"


def text(x, y, s, cls="bl", anchor="start"):
    a = "" if anchor == "start" else f' text-anchor="{anchor}"'
    emit(f'<text x="{n(x)}" y="{n(y)}" class="{cls}"{a}>{escape(s)}</text>')


def label(x, y, lines, anchor="start"):
    """signal name(s) beside a wire, 13 px line pitch"""
    if isinstance(lines, str):
        lines = [lines]
    for i, s in enumerate(lines):
        text(x, y + i * 13, s, "m", anchor)


def rect(x, y, w, h, cls="blk"):
    emit(f'<rect x="{n(x)}" y="{n(y)}" width="{n(w)}" height="{n(h)}" class="{cls}"/>')


# each block's fill says what kind of job it does (legend at the bottom)
KIND = {
    "VI_INPUT_CAPTURE": "kvin", "GC_DECODER": "kvin", "IN_TIMING": "kvin",
    "LINE_STORE": "kmem", "SETTINGS STORE": "kmem",
    "OUT_CTRL": "kout", "SCALER": "kout", "COLOUR_CTL": "kout", "LCD_PINS": "kout",
    "OSD_RENDER": "kosd", "OSD_STATUS": "kosd", "OSD_MENU": "kosd", "OSD_SELFTEST": "kosd",
    "LCD_CLOCK": "kclk", "CLOCK + PANEL SEQUENCING": "kclk", "VCLK_WATCHDOG": "kclk",
    "KEY_BUTTON": "kper", "CONTROLLER": "kper", "LCD_SPI_INIT": "kper", "BACKLIGHT_PWM": "kper",
}
LEGEND_KINDS = [("kvin", "video input"), ("kmem", "memory"), ("kout", "output path"),
                ("kosd", "OSD"), ("kclk", "clocks, control"), ("kper", "board I/O")]


def block(x, y, w, h, title, lines=()):
    """title and prose from the top left: 18 px to the title, then 15 px a line"""
    rect(x, y, w, h, "blk " + KIND.get(title, ""))
    text(x + PAD, y + 18, title, "bt")
    for i, ln in enumerate(lines):
        if ln:
            text(x + PAD, y + 36 + i * 15, ln)


def group(x, y, w, h, title, note=None):
    rect(x, y, w, h, "blk " + KIND.get(title, ""))
    text(x + PAD, y + 18, title, "bt")
    if note:
        text(x + w - PAD, y + 18, note, "bl", "end")


def sub(x, y, w, h, name, note=None, below=None):
    rect(x, y, w, h, "sub")
    text(x + 8, y + 19, name, "id")
    if note:
        text(x + w - 8, y + 19, note, "bl", "end")
    if below:
        text(x + 8, y + 35, below)


def head(tip, frm, bus):
    """arrowhead at `tip` for a segment coming from `frm`; returns where the line stops"""
    length, half = (11, 4.5) if bus else (8, 3)
    d = math.hypot(tip[0] - frm[0], tip[1] - frm[1])
    ux, uy = (tip[0] - frm[0]) / d, (tip[1] - frm[1]) / d
    bx, by = tip[0] - ux * length, tip[1] - uy * length
    pts = [tip, (bx - uy * half, by + ux * half), (bx + uy * half, by - ux * half)]
    emit('<polygon points="' + " ".join(f"{n(a)},{n(b)}" for a, b in pts) + '" class="ah"/>')
    return (tip[0] - ux * (length - 1), tip[1] - uy * (length - 1))


def wire(pts, end=True, start=False, bus=False):
    line = list(pts)
    heads = len(out)
    if end:
        line[-1] = head(pts[-1], pts[-2], bus)
    if start:
        line[0] = head(pts[0], pts[1], bus)
    d = "M " + " L ".join(f"{n(x)} {n(y)}" for x, y in line)
    out.insert(heads, f'<path d="{d}" class="{"bus" if bus else "w"}"/>')


def slash(x, y, count, vertical=False):
    """bus-width tick with its bit count"""
    if vertical:
        emit(f'<path d="M {n(x-5)} {n(y+4)} L {n(x+5)} {n(y-4)}" class="tk"/>')
        text(x + 10, y + 4, str(count), "m")
    else:
        emit(f'<path d="M {n(x-4)} {n(y+5)} L {n(x+4)} {n(y-5)}" class="tk"/>')
        text(x + 6, y - 5, str(count), "m")


def dot(x, y):
    emit(f'<circle cx="{n(x)}" cy="{n(y)}" r="3" class="dot"/>')


def flag(x, y, name, side, kind):
    """net label attached at (x, y), body extending to `side` ("left" / "right").
    kind "in":  the net arrives here, the point touches the wire end
    kind "out": the net leaves here, the point is at the far end
    kind "io":  both ends pointed
    Returns the x of the far end"""
    near_pt = kind in ("in", "io")
    far_pt = kind in ("out", "io")
    w = round(6.6 * len(name)) + 12 + 7 * (near_pt + far_pt)
    s = 1 if side == "right" else -1
    far = x + s * w
    h = 8
    pts = []
    if near_pt:
        pts += [(x + s * 7, y - h), (x, y), (x + s * 7, y + h)]
    else:
        pts += [(x, y - h), (x, y + h)]
    if far_pt:
        pts += [(far - s * 7, y + h), (far, y), (far - s * 7, y - h)]
    else:
        pts += [(far, y + h), (far, y - h)]
    emit('<polygon points="' + " ".join(f"{n(a)},{n(b)}" for a, b in pts) + '" class="flag"/>')
    # the name sits in the middle of the straight part
    mid = ((x + s * 7 * near_pt) + (far - s * 7 * far_pt)) / 2
    text(mid, y + 4, name, "m", "middle")
    return far


def net(x, y, name, side, kind):
    """net label on a block's left or right edge at (x, y), with its wire"""
    s = 1 if side == "right" else -1
    tip = x + s * STUB
    if kind == "out":
        wire([(x, y), (tip, y)], end=False)
    else:
        wire([(tip, y), (x, y)], start=(kind == "io"))
    return flag(tip, y, name, side, kind)


def pin(x, y, name, side="left"):
    emit(f'<circle cx="{n(x)}" cy="{n(y)}" r="3.5" class="pin"/>')
    if side == "left":
        text(x - 10, y + 4, name, "pn", "end")
    else:
        text(x + 10, y + 4, name, "pn")


def domain(x, y, w, h, name, what):
    rect(x, y, w, h, "dom")
    emit(f'<text x="{n(x+10)}" y="{n(y+19)}" class="dt">{escape(name)}'
         f'<tspan class="dd" dx="10">{escape(what)}</tspan></text>')


def clk_left(x, y):
    emit(f'<path d="M {n(x)} {n(y-5)} L {n(x+7)} {n(y)} L {n(x)} {n(y+5)}" class="tk"/>')


# ------------------------------------------------------------------ header
SANS = "Arial,Helvetica,'Liberation Sans',sans-serif"
MONO = "Consolas,Menlo,'DejaVu Sans Mono','Liberation Mono',monospace"
emit(f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" '
     f'viewBox="0 0 {W} {H}" font-family="{SANS}">')
emit(f"""<title>Diamond RTL block diagram</title>
<defs><style>
.frame{{fill:none;stroke:{INK};stroke-width:1.2}}
.dom{{fill:none;stroke:#8b929a;stroke-width:1;stroke-dasharray:7 4}}
.blk{{stroke:{INK};stroke-width:1.2}}
.kvin{{fill:#C7F2EE}}
.kmem{{fill:#FFE2CA}}
.kout{{fill:#D6E5FF}}
.kosd{{fill:#FADAEE}}
.kclk{{fill:#F9F4C6}}
.kper{{fill:#D4F1D4}}
.sub{{fill:#fff;stroke:{INK};stroke-width:.8}}
.w,.tk{{fill:none;stroke:{INK};stroke-width:1}}
.bus{{fill:none;stroke:{INK};stroke-width:2.4}}
.ah,.dot{{fill:{INK}}}
.pin{{fill:#fff;stroke:{INK};stroke-width:1.2}}
.flag{{fill:#fff;stroke:{INK};stroke-width:.9}}
text{{fill:{INK}}}
.bt{{font-size:13px;font-weight:bold}}
.bl{{font-size:12px}}
.id{{font-size:12px;font-family:{MONO}}}
.m{{font-size:11px;font-family:{MONO}}}
.pn{{font-size:12px;font-weight:bold;font-family:{MONO}}}
.dt{{font-size:12px;font-weight:bold;letter-spacing:.6px;fill:#454c54}}
.dd{{font-weight:normal;letter-spacing:0}}
.tb{{font-size:14px;font-weight:bold}}
.ts{{font-size:10px;letter-spacing:.6px;fill:#5b626a}}
</style></defs>""")
emit(f'<rect x="0" y="0" width="{W}" height="{H}" fill="#fff"/>')
rect(10, 10, W - 20, H - 20, "frame")

# ------------------------------------------------------------------ clock domains
domain(DOM_L, DOM_T, SPLIT_L - DOM_L, DOM_B - DOM_T, "VCLOCK DOMAIN", "54 MHz, Wii VClock")
domain(SPLIT_R, DOM_T, DOM_R - SPLIT_R, DOM_B - DOM_T, "CLK_LCD DOMAIN",
       "31.5 / 36 MHz from the PLL, or 25 MHz without VClock")
domain(DOM_L, OSC_T, DOM_R - DOM_L, OSC_B - OSC_T, "OSC DOMAIN", "25 MHz on-chip oscillator")

# ================================================================== VClock side
VCK = SPINE + 60
pin(PIN_L, SPINE, "VData[7:0]")
pin(PIN_L, SPINE + 30, "CSel")
pin(PIN_L, VCK, "VClock")
# VClock trunk: down outside the domains to the PLL, the watchdog and the self-test
wire([(PIN_L + 3.5, VCK), (A0, VCK)], end=False)
dot(TRUNK, VCK)
wire([(TRUNK, VCK), (TRUNK, GAP), (C0 - 20, GAP), (C0 - 20, O1 + 40), (C0, O1 + 40)], end=False)
label(C0 - 10, OSC_T + 24, "VClock")
dot(TRUNK, GAP)
wire([(TRUNK, GAP), (TRUNK, O1 + 40), (A0, O1 + 40)], end=False)
dot(TRUNK, O1 + 40)
wire([(TRUNK, O1 + 40), (TRUNK, O1 + 130), (A0, O1 + 130)], end=False)

block(A0, Y1, AW, H1, "VI_INPUT_CAPTURE", ["IODELAY + IDDR x 9", "in the I/O cells,", "CSel cadence check"])
clk_left(A0, VCK)
wire([(PIN_L + 3.5, SPINE), (A0, SPINE)], bus=True)
slash(PIN_L + 18, SPINE, 8)
wire([(PIN_L + 3.5, SPINE + 30), (A0, SPINE + 30)])

block(B0, Y1, BW, H1, "GC_DECODER", ["GCVideo Lite decoder:", "Y / Cb / Cr, flags,", "syncs, pixel enable"])
wire([(A1, SPINE), (B0, SPINE)], bus=True)
slash(A1 + 12, SPINE, 9)
# the captured bus also goes to the self-test
dot(A1 + 36, SPINE)
wire([(A1 + 36, SPINE), (A1 + 36, Y2 - 35), (A1 + 36 + STUB, Y2 - 35)], end=False)
flag(A1 + 36 + STUB, Y2 - 35, "VBUS", "right", "out")

block(C0, Y1, CW, H1, "LINE_STORE",
      ["32-line ring,", "YCbCr 4:2:2 pairs", "bank A even / B odd", "6 x BSRAM 2K x 32", "",
       "write: VClock", "read: clk_lcd"])
wire([(B1, SPINE), (C0, SPINE)], bus=True)
label((B1 + C0) / 2, SPINE - 10, "Y,C,DE", "middle")

block(B0, Y2, BW, 110, "IN_TIMING",
      ["per-field measure:", "lines, line length,", "first line, DE window;", "mode / stable", "classification"])
wire([(B0 + 75, Y1 + H1), (B0 + 75, Y2)])
label(B0 + 85, Y2 - 39, ["HS, VS, DE,", "flag byte"])
wire([(A0 + 40, Y1 + H1), (A0 + 40, Y2 + 80), (B0, Y2 + 80)])
label(A0 + 50, Y2 + 73, "cadence_err")
wire([(B1, Y2 + 15), (B1 + 30, Y2 + 15), (B1 + 30, SIDE), (C0, SIDE)], bus=True)
slash(B1 + 30, Y1 + H1 + 12, 10, vertical=True)
label(B1 + 40, Y2 - 28, "src_line")

# ================================================================== clk_lcd side
block(D0, Y0, DW, 50, "COLOUR_CTL", ["menu levels -> gains"])
net(D0, Y0 + 25, "SETTINGS", "left", "in")
wire([(D0 + 90, Y0 + 50), (D0 + 90, Y1)], bus=True)
label(D0 + 100, Y1 - 11, "gains")

block(D0, Y1, DW, H1, "SCALER",
      ["2-tap H x 2-tap V blend", "colour_adj: gamma,", "contrast, saturation", "YCbCr -> RGB,",
       "colour temperature", "latency 12 clk"])
wire([(C1, SPINE), (D0, SPINE)], bus=True)
slash(C1 + 16, SPINE, 64)
wire([(D0, SIDE), (C1, SIDE)])
label((C1 + D0) / 2, SIDE - 7, "addr", "middle")

block(E0, Y1, EW, H1, "OSD_RENDER",
      ["osd_compositor: 2-line", "pixel-class buffer", "osd_draw: text, bar,", "logo, fill machines",
       "osd_memory: glyph ROM", "1K x 16, layout RAM", "1K x 18 (dual port)"])
wire([(D1, SPINE), (E0, SPINE)], bus=True)
slash(D1 + 22, SPINE, 25)
label(D1 + 30, SPINE + 18, "RGB,DE", "middle")
# net labels into the renderer's top edge
wire([(E0 + 30 - STUB, Y0 + 25), (E0 + 30, Y0 + 25), (E0 + 30, Y1)])
flag(E0 + 30 - STUB, Y0 + 25, "TESTS", "left", "in")
wire([(E1 - 30 - STUB, Y0 + 25), (E1 - 30, Y0 + 25), (E1 - 30, Y1)], start=True)
flag(E1 - 30 - STUB, Y0 + 25, "INIT_ROM", "left", "io")

block(F0, Y1, FW, H1, "LCD_PINS",
      ["quiet gate: starts at", "VSync, stops in the", "front porch", "", "ODDR x 28", "(data, syncs, DOTCLK)"])
wire([(E1, SPINE), (F0, SPINE)], bus=True)
slash(E1 + 62, SPINE, 27)
label(E1 + 70, SPINE + 18, ["HS,VS,", "DE,RGB"], "middle")
wire([(F0 + 20, Y1 + H1), (F0 + 20, Y1 + H1 + 35), (F0 + 20 + STUB, Y1 + H1 + 35)], start=True)
flag(F0 + 20 + STUB, Y1 + H1 + 35, "PINS_CTRL", "right", "io")

# the panel's pins
for i, (nm, bits) in enumerate([("LCD_R[7:0]", 8), ("LCD_G[7:0]", 8), ("LCD_B[7:0]", 8),
                               ("LCD_HS", 1), ("LCD_VS", 1), ("LCD_DE", 1), ("LCD_DOTCLK", 1)]):
    y = SPINE - 60 + i * 20
    wire([(F1, y), (PIN_R - 3.5, y)], bus=(bits > 1), end=False)
    if bits > 1:
        slash(DOM_R + 14, y, bits)
    pin(PIN_R, y, nm, "right")

group(D0, Y2, DW, 220, "OUT_CTRL")
SUBS = [("report_crossing", "CDC"), ("window_policy", None), ("frame_timing", "+ udiv"),
        ("lcd_raster", None), ("line_mapper", None)]
for i, (nm, note) in enumerate(SUBS):
    sub(D0 + PAD, Y2 + 28 + i * 38, DW - 2 * PAD, 30, nm, note)
# from the VClock side, into report_crossing
wire([(C1 - 30, Y1 + H1), (C1 - 30, Y2 + 36), (D0 + PAD, Y2 + 36)])
label(C1 - 20, Y2 + 29, "line_done")
wire([(B1, Y2 + 50), (D0 + PAD, Y2 + 50)], bus=True)
label(B1 + 40, Y2 + 29, ["field report,", "live values"])
# to the scaler
wire([(D0 + 30, Y2), (D0 + 30, Y1 + H1)], bus=True)
label(D0 + 40, Y2 - 46, ["line params:", "slots, weight,", "pos0, step"])
# raster syncs up to the OSD
wire([(D1 - 20, Y2), (D1 - 20, Y2 - 35), (E0 + 20, Y2 - 35), (E0 + 20, Y1 + H1)])
label((D1 + E0) / 2, Y2 - 42, "HS, VS", "middle")
# status to the Status page
wire([(D1, Y2 + 30), (E0, Y2 + 30)], bus=True)
label((D1 + E0) / 2, Y2 + 22, "status", "middle")
# net labels
net(D0, Y2 + 160, "PANEL_TYPE", "left", "in")
net(D0, Y2 + 180, "SETTINGS", "left", "in")
net(D0, Y2 + 200, "SHOWING", "left", "out")

block(E0, Y2, EW, 60, "OSD_STATUS", ["Status page text: values,", "format program, digits"])
wire([(E0 + 80, Y2), (E0 + 80, Y1 + H1)], start=True, bus=True)
label(E0 + 90, Y2 - 46, ["layout RAM", "read / write", "(idle lines)"])

MENU_Y = Y2 + 90
block(E0, MENU_Y, EW, 130, "OSD_MENU",
      ["menu engine (events)", "osd_settings: every", "OSD setting, applied", "at once"])
wire([(E1, MENU_Y + 15), (E1 + 30, MENU_Y + 15), (E1 + 30, SIDE), (E1, SIDE)], bus=True)
label(E1 + 40, Y2 + 10, ["page, row,", "cursor,", "setting", "values"])
for i, (nm, kind) in enumerate([("GC_EVENT", "in"), ("VCLK_GONE", "in"), ("PANEL_TYPE", "in"),
                                ("PANEL_REQ", "out"), ("SETTINGS", "out")]):
    net(E1, MENU_Y + 35 + i * 20, nm, "right", kind)

# clk_lcd up from the PLL
wire([(C1 - 30, O1), (C1 - 30, DOM_B - 18)], bus=True)
label(C1 - 20, OSC_T + 24, "clk_lcd (to every clk_lcd block)")

# ================================================================== oscillator side
block(A0, O1, AW, 60, "VCLK_WATCHDOG", ["heartbeat rate check,", "10 s 'gone' timer"])
clk_left(A0, O1 + 40)
net(A1, O1 + 20, "VCLK_ALIVE", "right", "out")
net(A1, O1 + 40, "VCLK_GONE", "right", "out")
wire([(A0 + 40, O1 + 60), (A0 + 40, O1 + 90)])
label(A0 + 50, O1 + 79, "heartbeat")

block(A0, O1 + 90, AW, 80, "OSD_SELFTEST", ["D0-D7, CSel toggle and", "aren't shorted;", "VClock 54 MHz +-10 %"])
clk_left(A0, O1 + 130)
net(A1, O1 + 120, "VBUS", "right", "in")
net(A1, O1 + 140, "TESTS", "right", "out")

KEY_Y = O1 + 200
block(A0, KEY_Y, AW, 60, "KEY_BUTTON", ["debounce,", "short / long press"])
pin(PIN_L, KEY_Y + 30, "KEY")
wire([(PIN_L + 3.5, KEY_Y + 30), (A0, KEY_Y + 30)])

PAD_Y = O1 + 290
group(A0, PAD_Y, B0 - A0, 110, "CONTROLLER", "GameCube")
sub(A0 + PAD, PAD_Y + 28, B0 - A0 - 2 * PAD, 30, "gc_joybus", "sniff or poll")
sub(A0 + PAD, PAD_Y + 70, B0 - A0 - 2 * PAD, 30, "gc_events", "buttons -> events")
pin(PIN_L, PAD_Y + 43, "GC_DATA")
wire([(PIN_L + 3.5, PAD_Y + 43), (A0 + PAD, PAD_Y + 43)], start=True)
label(PIN_L - 10, PAD_Y + 61, "open drain", "end")
wire([(A0 + 60, PAD_Y + 58), (A0 + 60, PAD_Y + 70)])
wire([(B0 - PAD, PAD_Y + 85), (B0 + STUB, PAD_Y + 85)], end=False)
flag(B0 + STUB, PAD_Y + 85, "GC_EVENT", "right", "out")

# PLL and DCS
block(C0, O1, CW, 110, "LCD_CLOCK",
      ["rPLL on VClock:", "x7/12 = 31.5 MHz (640)", "x2/3 = 36 MHz (800)", "DCS: PLL or OSC", "(forced switch)"])
clk_left(C0, O1 + 40)

SEQ_Y, SEQ_W = O1 + 190, 300
SEQ_R = C0 + SEQ_W
group(C0, SEQ_Y, SEQ_W, 160, "CLOCK + PANEL SEQUENCING")
sub(C0 + PAD, SEQ_Y + 28, SEQ_W - 2 * PAD, 30, "panel_select", "type; switch when quiet")
sub(C0 + PAD, SEQ_Y + 66, SEQ_W - 2 * PAD, 30, "pll_reset_ctrl", "PLL reset, init start")
sub(C0 + PAD, SEQ_Y + 104, SEQ_W - 2 * PAD, 30, "clock_source", "PLL <-> OSC, LCD reset")
text(C0 + PAD, SEQ_Y + 150, "start-up: settings read first, then PLL and init")
wire([(A1, KEY_Y + 30), (C0, KEY_Y + 30)])
label(A1 + 10, KEY_Y + 23, "short, long")
wire([(C0 + 40, SEQ_Y), (C0 + 40, O1 + 110)])
label(C0 + 50, SEQ_Y - 44, ["reset,", "select"])
wire([(C1 - 30, O1 + 110), (C1 - 30, SEQ_Y)])
label(C1 - 20, SEQ_Y - 37, "lock")
net(C0, SEQ_Y + 80, "VCLK_ALIVE", "left", "in")
# right side of the sequencer
net(SEQ_R, SEQ_Y + 20, "PANEL_REQ", "right", "in")
net(SEQ_R, SEQ_Y + 40, "PANEL_TYPE", "right", "out")
net(SEQ_R, SEQ_Y + 60, "PINS_CTRL", "right", "io")

group(E0, O1, EW, 120, "SETTINGS STORE")
sub(E0 + PAD, O1 + 28, EW - 2 * PAD, 30, "settings_boot")
sub(E0 + PAD, O1 + 66, EW - 2 * PAD, 44, "settings_flash", below="FLASH608K, 2-page log")
# menu <-> settings store, across the domain border
wire([(E0 + 40, MENU_Y + 130), (E0 + 40, O1)], bus=True)
label(E0 + 30, OSC_T + 24, "settings, save", "end")
wire([(E0 + 140, O1), (E0 + 140, MENU_Y + 130)], bus=True)
label(E0 + 150, OSC_T + 24, "stored, load")
# boot -> sequencer
wire([(E0, O1 + 90), (SEQ_R - 40, O1 + 90), (SEQ_R - 40, SEQ_Y)])
label((SEQ_R - 40 + E0) / 2, O1 + 83, "booted, stored panel type", "middle")

# LEDs (each net reaches the oscillator domain through sync_level)
for i, (nm, name) in enumerate([("RAN_LED", "VCLK_ALIVE"), ("LED_75", "SHOWING"), ("LED_76", "PANEL_800")]):
    y = O1 + 100 + i * 20
    wire([(F1, y), (PIN_R - 3.5, y)], end=False)
    flag(F1, y, name, "left", "in")
    pin(PIN_R, y, nm, "right")

PWM_Y = O1
block(F0, PWM_Y, FW, 50, "BACKLIGHT_PWM", ["1 kHz PWM, 11 levels"])
net(F0, PWM_Y + 25, "SETTINGS", "left", "in")
wire([(F1, PWM_Y + 25), (PIN_R - 3.5, PWM_Y + 25)], end=False)
pin(PIN_R, PWM_Y + 25, "LCD_PWM", "right")

SPI_Y = SEQ_Y
block(F0, SPI_Y, FW, 100, "LCD_SPI_INIT", ["NV3052C init over", "3-wire 9-bit SPI;", "sequence read from", "the layout RAM"])
for i, nm in enumerate(["spi_res", "spi_cs", "spi_clk", "spi_di"]):
    y = SPI_Y + 20 + i * 20
    wire([(F1, y), (PIN_R - 3.5, y)], end=False)
    pin(PIN_R, y, nm, "right")
net(F0, SPI_Y + 40, "INIT_ROM", "left", "io")
# pll_reset_ctrl starts the init, clock_source waits for it
wire([(SEQ_R, SEQ_Y + 80), (F0, SEQ_Y + 80)], start=True)
label((SEQ_R + 110 + F0) / 2, SEQ_Y + 73, "init start / done", "middle")

# ================================================================== legend
lx, ly = 30, OSC_B + 30
text(lx, ly, "LEGEND", "bt")
wire([(lx, ly + 20), (lx + 40, ly + 20)])
text(lx + 52, ly + 24, "signal, arrow = direction")
wire([(lx, ly + 42), (lx + 40, ly + 42)], bus=True, end=False)
slash(lx + 20, ly + 42, "n")
text(lx + 52, ly + 46, "bus of n bits")
wire([(lx, ly + 64), (lx + 40, ly + 64)], end=False)
dot(lx + 20, ly + 64)
text(lx + 52, ly + 68, "junction")
lx2 = 260
rect(lx2, ly + 13, 40, 14, "dom")
text(lx2 + 52, ly + 24, "clock domain")
flag(lx2, ly + 42, "NET", "right", "out")
text(lx2 + 52, ly + 46, "net label: same name, same net")
wire([(lx2 + 16, ly + 55), (lx2 + 16, ly + 73)], end=False)
clk_left(lx2 + 16, ly + 64)
text(lx2 + 52, ly + 68, "clock input")
lx3 = 540
text(lx3, ly + 24, "Every signal that crosses a domain border passes a synchronizer")
text(lx3, ly + 39, "from src/common (sync_level, sync_toggle, sync_event).")
text(lx3, ly + 54, "out_ctrl's report_crossing carries the field report as a held")
text(lx3, ly + 69, "bundle with a toggle; the line store is dual-clock BSRAM")

lx4 = 960
text(lx4, ly, "BLOCKS", "bt")
for i, (k, name) in enumerate(LEGEND_KINDS):
    cx = lx4 + (i // 3) * 120
    cy = ly + 13 + (i % 3) * 22
    rect(cx, cy, 20, 14, "blk " + k)
    text(cx + 28, cy + 11, name)

# ================================================================== title block
tw, th = 450, 100
tx, ty = W - 10 - tw, H - 10 - th
rect(tx, ty, tw, th, "frame")
emit(f'<path d="M {tx} {ty+38} L {tx+tw} {ty+38} M {tx} {ty+69} L {tx+tw} {ty+69} '
     f'M {tx+225} {ty+38} L {tx+225} {ty+100}" class="w"/>')
text(tx + PAD, ty + 17, "DIAMOND-LCD", "tb")
text(tx + PAD, ty + 31, "RTL block diagram, top level lcd_top")
for i, (what, value) in enumerate([("DEVICE", "GW1NR-LV9QN88 (Gowin)"), ("SOURCE", "gateware/src, main"),
                                   ("DATE", "-"), ("SHEET", "1 / 1")]):
    cx, cy = tx + PAD + (i % 2) * 225, ty + 38 + (i // 2) * 31
    text(cx, cy + 11, what, "ts")
    text(cx, cy + 24, value)

emit("</svg>")
with open(sys.argv[1], "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
