"""Decode GAO CSV exports of the LCD probe build (scripts/build_lcd.sh probe).

  py -3 tools/lcd_probe_decode.py lcd_probe_core0.csv   output line 240 (clk_lcd)
  py -3 tools/lcd_probe_decode.py lcd_probe_core1.csv   input active line 240 (VClock)

Core 0: the scaler parameters of the line (first source position, step,
source width, vertical weight, black) and its output pixels (RGB).
Core 1: the decoded input pixels (Y, Cb / Cr) of the line.
Both print the first pixels and a summary (distinct values, how often
neighbouring pixels differ), which makes a 1-px checkerboard easy to judge.
"""
import collections, re, sys


def load(path):
    lines = open(path, encoding='utf-8', errors='replace').read().splitlines()
    i = next(k for k, l in enumerate(lines) if l.startswith('time unit'))
    cols = [c.strip() for c in lines[i].split(',')]
    rows = []
    for l in lines[i + 1:]:
        v = [c.strip() for c in l.split(',')]
        if len(v) < 2 or 'X' in v[1:len(cols)]:
            continue
        bits = {}
        for name, val in zip(cols[1:], v[1:]):
            m = re.match(r'(\w+)\[(\d+)\]$', name)
            if m and val in ('0', '1'):
                bits.setdefault(m.group(1), {})[int(m.group(2))] = int(val)
            elif re.match(r'\w+$', name) and val in ('0', '1'):
                bits.setdefault(name, {})[0] = int(val)
        rows.append({b: sum(x << k for k, x in bv.items()) for b, bv in bits.items()})
    return rows


def summary(vals, fmt):
    c = collections.Counter(vals)
    diff = sum(1 for a, b in zip(vals, vals[1:]) if a != b)
    print('  %d pixels, %d distinct; neighbours differ %d of %d' % (len(vals), len(c), diff, max(len(vals) - 1, 0)))
    print('  most common: ' + ', '.join('%s x%d' % (fmt(v), n) for v, n in c.most_common(6)))
    print('  first 48: ' + ' '.join(fmt(v) for v in vals[:48]))


def main():
    rows = load(sys.argv[1])
    if not rows:
        sys.exit('no samples')
    if 'dbg_rgb' in rows[0]:
        r = rows[-1]
        pos0 = r['dbg_pos0'] - (1 << 28) if r['dbg_pos0'] >> 27 else r['dbg_pos0']
        print('output line 240: pos0 %.4f px, step %.5f, source width %d px, vertical weight %d/16, black %d'
              % (pos0 / 65536, r['dbg_step'] / 65536, r['dbg_xlim'], r['dbg_wv'], r['dbg_black']))
        px = [x['dbg_rgb'] for x in rows if x['dbg_de']]
        summary(px, lambda v: '%06x' % v)
    else:
        px = [x for x in rows if x['dbg_vce'] and x['dbg_vde']]
        print('input active line 240 (decoder output):')
        print(' Y:')
        summary([x['dbg_vy'] for x in px], lambda v: '%02x' % v)
        print(' C (Cb on Cb pixels, Cr on Cr pixels):')
        summary([x['dbg_vc'] for x in px], lambda v: '%02x' % v)
        print('  first pixel is %s' % ('Cb' if px and px[0]['dbg_vcb'] else 'Cr'))


if __name__ == '__main__':
    main()
