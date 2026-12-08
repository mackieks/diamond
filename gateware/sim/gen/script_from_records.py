"""Turn captured timing records into a raster script for sim/tb/vi_script_gen.sv.

  py -3 script_from_records.py CAPTURE --at SECONDS [--before N] [--after N] OUT
  py -3 script_from_records.py CAPTURE --index I    [--before N] [--after N] OUT

CAPTURE is anything tools/rec_decode.py reads (GAO CSV of the flight
recorder, ...). The window is the field at time SECONDS (or record index I)
with N fields before / after it. Writes:

  OUT.txt   one raster line per text line:
            1 len_px cpp de_start de_w src vs_on vs_px fl fl2 fld
              len_px   pixels in the line (HSync start to HSync start)
              cpp      VClocks per pixel: 2 (30 kHz) or 4 (15 kHz)
              de_start first active pixel (from the HSync pixel), de_w width (0 = none)
              src      active line index within the field (pattern input)
              vs_on    pixel where VSync starts in this line (-1 = none), vs_px its length
              fl / fl2 flag bits {F, PAL, progressive} before / from vs_on
              fld      field number (pattern input)
  OUT.json  the records the script reproduces (expected in_timing reports),
            with the flags each field really has (the capture latched them
            one field late)

Raster model (vi_field_stats / in_timing semantics): field i runs from
VSync i-1 to VSync i and contains `lines` HSync starts; an HSync on the
VSync pixel belongs to the field that starts there. VSync i sits `vsofs`
VClocks after the last HSync start of field i (vsofs = whole line: at the
next line start). Active lines are HSync counts first .. first+act-1, the
active run starts at pixel dst+1 after the HSync pixel. Lines of a mixed
field (lmin != lmax) are split old-length-first so the field period fits.
"""
import argparse, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, '..', '..', 'tools'))
import rec_decode as rd

HS_PX = 64


def cpp_of(clk):
    return 4 if clk > 2600 else 2


def window(recs, a):
    osc = rd.osc_estimate(recs) or rd.OSC_HZ
    reals = [r for r in recs if 'mark' not in r]
    if a.index is not None:
        k = a.index
    else:
        t, k = 0.0, None
        for n, r in enumerate(reals):
            t += r['dt'] / osc
            if t >= a.at:
                k = n
                break
        if k is None:
            sys.exit('time beyond the capture')
    lo, hi = max(1, k - a.before), min(len(reals), k + a.after + 1)
    for r in reals[lo - 1:hi]:
        if r['type'] != 0:
            sys.exit('window contains a non-VSync record (timeout / KEY / END): not supported yet')
    return reals, lo, hi


def build(reals, lo, hi):
    """Raster lines for records lo..hi-1; record lo-1 only places the first VSync."""
    lines = []          # dicts
    exp = []

    def new_line(clk):
        cpp = cpp_of(clk)
        lines.append(dict(len=round(clk / cpp), cpp=cpp, de_s=0, de_w=0, src=0,
                          vs_on=-1, vs_px=0, fl=None, fl2=None, fld=0))
        return len(lines) - 1

    prev = reals[lo - 1]
    L0 = prev['lmax']
    for _ in range(2):                       # lead-in: the decoder sees flag bytes before the first VSync
        new_line(L0)
        lines[-1]['fl'] = lines[-1]['fl2'] = prev['flags'] & 7
    j0 = new_line(L0)
    o0 = 0                                   # first VSync at the start of line 0
    flags_now = prev['flags'] & 7            # {F, PAL, prog} latched at VSync lo-1
    vs_lines = 6 if (prev['flags'] & 9) == 9 else 3
    lines[j0]['vs_on'], lines[j0]['vs_px'] = 0, vs_lines * lines[j0]['len']
    lines[j0]['fl'] = lines[j0]['fl2'] = flags_now
    prev_len = L0
    for i in range(lo, hi):
        r = reals[i]
        c0 = j0 if o0 == 0 else j0 + 1
        n = r['lines']
        # line lengths (VClocks): old length first in a mixed field
        if r['lmin'] == r['lmax']:
            lens = [r['lmax']] * n
        else:
            old, new = (r['lmin'], r['lmax']) if abs(prev_len - r['lmin']) < abs(prev_len - r['lmax']) else (r['lmax'], r['lmin'])
            best = None
            rest0 = (lines[j0]['len'] * lines[j0]['cpp'] - o0) if o0 else 0
            for k in range(n + 1):
                ls = [old] * k + [new] * (n - k)
                tot = rest0 + sum(ls[:-1]) + min(r['vsofs'], ls[-1])
                if best is None or abs(tot - r['fper']) < best[0]:
                    best = (abs(tot - r['fper']), ls)
            lens = best[1]
        for m in range(n):
            j = c0 + m
            if j < len(lines):
                # line j0 (o0 == 0) already exists: give it this field's length
                cpp = cpp_of(lens[m])
                lines[j].update(len=round(lens[m] / cpp), cpp=cpp)
            else:
                new_line(lens[m])
            if lines[j]['fl'] is None:
                lines[j]['fl'] = lines[j]['fl2'] = flags_now
            lines[j]['fld'] = i
        # active window
        if r['act'] and r['first'] != 1023:
            for a_ in range(r['act']):
                j = c0 + r['first'] - 1 + a_
                if j >= len(lines):
                    break
                ln = lines[j]
                ln.update(de_s=r['dst'] + 1, de_w=r['dew'], src=a_)
                if ln['de_s'] % 2:
                    ln['de_s'] += 1                  # Cb on an even pixel (CSel parity)
                if ln['de_s'] + ln['de_w'] > ln['len']:
                    ln['de_w'] = ln['len'] - ln['de_s']
        # ending VSync
        jl = c0 + n - 1
        Ljl = lines[jl]['len'] * lines[jl]['cpp']
        new_flags = r['flags'] & 7               # latched at this VSync: the NEXT field's flags
        vs_lines = 6 if (r['flags'] & 9) == 9 else 3
        if r['vsofs'] >= Ljl:
            j0, o0 = jl + 1, 0
            if j0 >= len(lines):
                new_line(lens[-1])
            lines[j0].update(vs_on=0, vs_px=vs_lines * lines[j0]['len'], fl=new_flags, fl2=new_flags)
        else:
            j0, o0 = jl, r['vsofs']
            ln = lines[jl]
            ln.update(vs_on=round(o0 / ln['cpp']), vs_px=vs_lines * ln['len'], fl2=new_flags)
        # expected report: timing of this field, flags it really had
        exp.append(dict(r, flags_real=flags_now, index=i))
        flags_now = new_flags
        prev_len = lens[-1]
    # finish: one more field of the last timing so the last VSync is reported
    last = reals[hi - 1]
    for m in range(last['lines'] + 2):
        j = new_line(last['lmax'])
        lines[j]['fl'] = lines[j]['fl2'] = flags_now
        lines[j]['fld'] = hi
    for ln in lines:
        if ln['fl'] is None:
            ln['fl'] = ln['fl2'] = flags_now
    return lines, exp


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('capture')
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument('--at', type=float)
    g.add_argument('--index', type=int)
    ap.add_argument('--before', type=int, default=6)
    ap.add_argument('--after', type=int, default=8)
    ap.add_argument('out')
    a = ap.parse_args()
    reals, lo, hi = window(rd.load(a.capture), a)
    lines, exp = build(reals, lo, hi)
    with open(a.out + '.txt', 'w', newline='\n') as f:
        for ln in lines:
            fl = lambda v: ((v >> 2) & 1) << 2 | ((v >> 1) & 1) << 1 | (v & 1)
            f.write('1 %d %d %d %d %d %d %d %d %d %d\n' % (
                ln['len'], ln['cpp'], ln['de_s'], ln['de_w'], ln['src'], ln['vs_on'], ln['vs_px'],
                fl(ln['fl']), fl(ln['fl2']), ln['fld'] & 255))
    json.dump(dict(capture=a.capture, lo=lo, hi=hi, records=exp), open(a.out + '.json', 'w'), indent=0)
    cyc = sum(ln['len'] * ln['cpp'] for ln in lines)
    print('%s: records %d..%d, %d lines, %d VClocks (%.1f ms)' % (a.out, lo, hi - 1, len(lines), cyc, cyc / 54e3))


if __name__ == '__main__':
    main()
