#!/usr/bin/env python3
"""Compare tb_osd frame dumps with the reference renderer (tools/osd_gen.py).

usage: python sim/osd_check.py sim/work/osd/frames.txt
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'tools'))
import osd_gen as G  # noqa: E402

LIVE = {'MODE': 'NTSC 480p', 'HTOT': '858', 'HACT': '640', 'VTOT': '525', 'VACT': '480',
        'HSYNC': '31.47kHz', 'VSYNC': '59.94Hz', 'LAG': '30.0 lines', 'LAGUS': '953us',
        'IN': '640x480p', 'OUT': '640x480p', 'HBP': '122', 'HFP': '96', 'VBP': '35', 'VFP': '10'}
TESTS = [1, 1, 0, 1, 1, 1, 1, 1, 1, 1]
S = G.SID
P = G.PID
D = G.DEFAULTS      # the settings' defaults, read from src/osd/settings_pkg.sv

# what tb_osd.sv's presses make of the defaults, so that this check follows them:
PAL_H = 1 - D['DEFAULT_PAL_CROP_640']               # RIGHT on PAL Horizontal Mode (640 panel)
MODES = D['DEFAULT_SCANLINE_MODES'] ^ 0b100000      # A on the grid's last cell
BRIGHT = max(D['DEFAULT_BACKLIGHT'] - 2, 0)         # LEFT twice on Brightness
BRIGHT_CHORD = max(BRIGHT - 1, 0)                   # ... then the brightness-down chord
CTRL = 1 - D['DEFAULT_CONTROLLER_POLL']             # RIGHT on Controller

# expected menu state per dumped frame (tb_osd.sv)
STATES = {
    'closed': dict(),
    'main': dict(open=1, page=P['MAIN'], row=0),
    'scaling0': dict(open=1, page=P['SCALING'], row=0),
    'scaling_palh_crop': dict(open=1, page=P['SCALING'], row=2, set={S['PAL_H']: PAL_H}),
    'picture0': dict(open=1, page=P['PICTURE'], row=0, set={S['PAL_H']: PAL_H}),
    'picture_grid0': dict(open=1, page=P['PICTURE'], row=5, grid=1, cell=0, set={S['PAL_H']: PAL_H}),
    'picture_grid5_on': dict(open=1, page=P['PICTURE'], row=5, grid=1, cell=5,
                             set={S['PAL_H']: PAL_H, S['SCANMODES']: MODES}),
    'picture_back': dict(open=1, page=P['PICTURE'], row=6, set={S['PAL_H']: PAL_H, S['SCANMODES']: MODES}),
    'options0': dict(open=1, page=P['OPTIONS'], row=0, set={S['PAL_H']: PAL_H, S['SCANMODES']: MODES}),
    'options_reset_confirm': dict(open=1, page=P['OPTIONS'], row=5, confirm=1,
                                  set={S['PAL_H']: PAL_H, S['SCANMODES']: MODES, S['BRIGHT']: BRIGHT,
                                       S['CTRL']: CTRL}),
    'status': dict(open=1, page=P['STATUS'], row=0,
                   set={S['PAL_H']: PAL_H, S['SCANMODES']: MODES, S['BRIGHT']: BRIGHT, S['CTRL']: CTRL}),
    'status_ovl': dict(open=1, page=P['STATUS'], row=0, ovl=1,
                       set={S['PAL_H']: PAL_H, S['SCANMODES']: MODES, S['BRIGHT']: BRIGHT_CHORD,
                            S['CTRL']: CTRL}),
    'ovl_alone': dict(ovl=1, set={S['PAL_H']: PAL_H, S['SCANMODES']: MODES, S['BRIGHT']: BRIGHT_CHORD,
                                  S['CTRL']: CTRL}),
}
# the overlay shows for 2 s (120 frames) after each open and brightness change: every
# open frame here is within that
for _k, _v in STATES.items():
    if _v.get('open'):
        _v['ovl'] = 1
CH = {'.': -1, '0': 0, '1': 1, '2': 2, '3': 3, '?': 9}


def main():
    g = G.Gen(os.environ.get('OSD_UI', os.path.join(G.ROOT, 'ui')), False).build()
    frames, cur = {}, None
    for l in open(sys.argv[1]):
        l = l.rstrip('\n')
        if l.startswith('FRAME'):
            cur = l.split()[1]
            frames[cur] = []
        elif cur:
            frames[cur].append([CH[c] for c in l])
    ok = True
    for name, st in STATES.items():
        if name not in frames:
            print('%-24s MISSING' % name)
            ok = False
            continue
        got = np.array(frames[name])
        st = dict(st)
        st['live'] = LIVE
        st['tests'] = TESTS
        st.setdefault('set', {})
        exp = g.render(st)
        if got.shape != exp.shape:
            print('%-24s shape %s' % (name, got.shape))
            ok = False
            continue
        d = got != exp
        if d.any():
            ok = False
            ys, xs = np.nonzero(d)
            print('%-24s DIFF %d px, x %d-%d y %d-%d (window %d,%d first)' % (
                name, d.sum(), xs.min(), xs.max(), ys.min(), ys.max(), xs[0] - G.WIN_X640, ys[0] - G.WIN_Y))
        else:
            print('%-24s ok' % name)
    print('RESULT:', 'PASS' if ok else 'FAIL')
    sys.exit(0 if ok else 1)


if __name__ == '__main__':
    main()
