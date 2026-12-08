#!/usr/bin/env python3
"""Scanline dark-line rules on tb_m3 logs (DK lines):
  vstep = 0.5 (exact 2x): the second of two consecutive lines showing the same
  source line is dark, the first bright (an edge fill shown three times is
  exempt); the dark lines keep one parity per frame, and in 480i / 576i it
  alternates between fields (it follows the bob offset);
  otherwise: odd active lines (0-based) dark.
usage: scan_check.py LOG..."""
import sys
from collections import defaultdict
ok = True
for f in sys.argv[1:]:
    fr = defaultdict(list)
    for l in open(f):
        if l.startswith('DK '):
            _, n, line, dark, src, vstep, vmid = l.split()
            fr[int(n)].append((int(line), int(dark), int(src), int(vstep), int(vmid)))
    bad, frames, par = 0, 0, {}
    for n, ls in sorted(fr.items()):
        ls.sort()
        if len(ls) < 100:
            continue
        frames += 1
        vstep = ls[0][3]
        if vstep == 32768:
            src = {l: s_ for l, _, s_, _, _ in ls}
            for (l0, d0, s0, _, _), (l1, d1, s1, _, _) in zip(ls, ls[1:]):
                # a source line shown three times is the top / bottom edge fill of the
                # lower bob field (field line -1 missing): only its last two copies pair up
                triple = src.get(l0 - 1) == s0 or src.get(l1 + 1) == s1
                if l1 == l0 + 1 and s1 == s0 and not triple and not (d1 == 1 and d0 == 0):
                    bad += 1
            darkpar = {l % 2 for l, d, *_ in ls if d}
            par[n] = (darkpar, ls[0][4])
        else:
            bad += sum(1 for l, d, *_ in ls if d != (l % 2))
    # bob: frames with different mid-line flags have opposite dark parity
    for n, (p, vm) in par.items():
        if n + 1 in par and par[n + 1][1] != vm and len(p) == 1 and par[n + 1][0] == p:
            bad += 1
    print('%-40s frames %3d  violations %d' % (f.split('/')[-1], frames, bad))
    ok = ok and bad == 0 and frames > 0
print('RESULT:', 'PASS' if ok else 'FAIL')
sys.exit(0 if ok else 1)
