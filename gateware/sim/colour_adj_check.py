#!/usr/bin/env python3
"""Check tb_colour_adj output against the colour_adj.sv formulas (and unity exactness)."""
import sys
bad = n = unity = 0
for l in open(sys.argv[1]):
    y, cb, cr, gy, gc, ga, oy, ocb, ocr = map(int, l.split())
    yn = min(max(y - 16, 0), 219)
    p = yn * (219 - yn)
    yg = y - 16 + ((ga * (p >> 6)) >> 9)
    yg = min(max(yg, -16), 255)
    ey = ((yg * gy) >> 7) + 16
    ecb = ((cb - 128) * gc) >> 7
    ecr = ((cr - 128) * gc) >> 7
    n += 1
    if (oy, ocb, ocr) != (ey, ecb, ecr):
        bad += 1
        if bad <= 5:
            print('mismatch', l.strip(), 'expected', ey, ecb, ecr)
    if gy == 128 and gc == 128 and ga == 0:
        unity += 1
        if (oy, ocb, ocr) != (y, cb - 128, cr - 128):
            bad += 1
            print('unity not exact', l.strip())
print('%d vectors (%d at unity), %d mismatches' % (n, unity, bad))
print('RESULT:', 'PASS' if bad == 0 and n > 0 else 'FAIL')
