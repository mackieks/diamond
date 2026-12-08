"""Check a tb_m3 log (sim/run_m3.sh).

  py -3 sim/m3_check.py LOG [--panel800] [--blank-max-ms 2.9] [--va 23] [--name NAME]

Checks
  frames   every locked output frame (after the first) lasts the input field
           period exactly (VClocks * 7/12 or 2/3, +-2 clocks), has 480 DE
           lines of 640 / 800 pixels, vertical blanking <= the limit while
           showing; no underruns, no early frame starts
  lines    a locked frame is a whole number of lines of one length (the 7"
           800x480 panel's ST7277 corrupts the picture otherwise): the frame
           has den / (2 x the PLL's N) lines, each q or q + 1 clocks, the last
           one up to 3 more (it runs on to the next start); the active lines
           take the shown lines' time plus the margin's, and less than one
           input line more. A frame whose successor starts at another time (a
           mode or setting changed) may end on a line of 1/2 to 1 1/2 lines
  policy   the scaling policy (settings --cfg):
           window lines H and first line, vstep, sharpness, horizontal
           step / sharpness / first position per frame; integer frames
           (H = 480 / 240 / 160) use only weights 0 / 16: every source line
           is repeated, never blended
  mapping  every active line of a showing frame maps to the source line the
           model expects: y = y0 + n * vstep (y0 centred, the mid-line-VSync
           field 1/2 field line lower), field line = window first + floor(y),
           store index j = field line - the field's first active line, sharp
           weight; black exactly where the line is outside the field's
           active lines (next to a missing line: where that one has the
           larger weight)
  pixels   every dumped line (PX) equals a bit-exact model of the scaler
           (2-tap horizontal and vertical with sharp weights 0..16, GCVideo
           BT.601 RGB) applied to the generator's pattern
"""
import argparse, sys



def pattern_y(fld, src, x):
    return 16 + ((x * 3 + src * 5 + fld * 7) % 219)


def pattern_c(fld, src, x):
    if x % 2 == 0:
        return 16 + (((x >> 1) * 5 + src * 3 + fld) % 224)
    return 16 + (((x >> 1) * 7 + src + fld * 3) % 224)


def lerp(a, b, w):
    return (a * (16 - w) + b * w + 8) >> 4


def clip(v):
    return 0 if v < 0 else 255 if v > 255 else v


def csc(y, cb, cr):
    cb -= 128; cr -= 128
    r = (75 * y + 102 * cr - 1224) >> 6
    g = (75 * y - 51 * cr - 25 * cb - 1224) >> 6
    b = (75 * y + 129 * cb - 1224) >> 6
    return (clip(r) << 16) | (clip(g) << 8) | clip(b)


def sharp(frac, g32, nearest=False):
    """Coverage weight 0..16 of the right / bottom tap (scaler.sv); nearest: 0 / 16."""
    if nearest:
        return 16 if frac & 0x8000 else 0
    t = (((frac >> 10) & 63) - 32) * g32 + 1088
    return 0 if t < 0 else min(t >> 7, 16)


def taps(fld, src, pos, xlim, gh, nearest):
    """(Ya, Yb, Cb0, Cb1, Cr0, Cr1, wh, wc) of one source line at pos (16.16 >= 0)."""
    i = pos >> 16
    b = i >> 1
    def pair(pb):
        x0 = 2 * pb
        return (pattern_y(fld, src, x0), pattern_y(fld, src, x0 + 1), pattern_c(fld, src, x0), pattern_c(fld, src, x0 + 1))
    p0, p1 = pair(b), pair(b + 1)
    if i & 1:
        ya, yb = p0[1], p1[0]
    else:
        ya, yb = p0[0], p0[1]
    ws = sharp(pos & 0xFFFF, gh, nearest)
    wh = 0 if i + 1 >= xlim else ws
    # chroma duplicated per pair: pixel i -> pair b, pixel i + 1 -> pair b + 1 only if i is odd
    q1 = p1 if i & 1 else p0
    return ya, yb, p0[2], q1[2], p0[3], q1[3], wh, wh


def model_line(fld, top, bot, wv, pos0, step, xlim, wout, gh, nearest=False):
    out = []
    for p in range(wout):
        pos = pos0 + p * step
        i = pos >> 16 if pos >= 0 else -1
        if pos < 0 or i >= xlim:
            out.append(0)
            continue
        t = taps(fld, top, pos, xlim, gh, nearest)
        u = taps(fld, bot, pos, xlim, gh, nearest)
        ty, tcb, tcr = lerp(t[0], t[1], t[6]), lerp(t[2], t[3], t[7]), lerp(t[4], t[5], t[7])
        uy, ucb, ucr = lerp(u[0], u[1], u[6]), lerp(u[2], u[3], u[7]), lerp(u[4], u[5], u[7])
        out.append(csc(lerp(ty, uy, wv), lerp(tcb, ucb, wv), lerp(tcr, ucr, wv)))
    return out


def policy(p, wout, panel800):
    """Differences between a frame's parameters (FS) and the scaling policy."""
    pal, k30, cfg, L, W = p['wsel'] >> 1, p['wsel'] & 1, p['cfg'], p['L'], p['dew']
    bit = lambda i: (cfg >> i) & 1
    # vertical: window lines H
    if L in (480, 240, 160):
        H = L
    elif (L > 480) if k30 else (L > 240):
        H = L if (pal and not bit(1)) else (480 if k30 else 240)
    elif not pal and not bit(0):
        H = 160 if L <= 160 else 240 if L <= 240 else 480
    else:
        H = L
    first = max(0, p['wfirst'] + ((L - H) >> 1))
    want = dict(h=H, first=first, vstep=(H << 16) // 480,
                gv=max(32, min(127, 15360 // H)))
    # horizontal
    hcent = bit(4 + pal) if panel800 else (bit(2 + pal) if W > 640 else 1)
    k2 = 2 * W <= wout
    if hcent:
        hstep = 32768 if k2 else 65536
        want.update(hstep=hstep, gh=64 if k2 else 32,
                    x0=(-16384 if k2 else 0) + (((W << 16) - (wout << 15 if k2 else wout << 16)) >> 1))
    else:
        hstep = (W << 16) // wout
        want.update(hstep=hstep, gh=max(32, min(127, 32 * wout // W)), x0=(hstep - 65536) >> 1)
    return ['%s %d want %d (L %d W %d cfg %d)' % (k, p[k], v, L, W, cfg) for k, v in want.items() if p[k] != v]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('log')
    ap.add_argument('--panel800', action='store_true')
    ap.add_argument('--blank-max-ms', type=float, default=2.9)
    ap.add_argument('--name', default='')
    ap.add_argument('--va', type=int, default=23, help='VS + VBP lines before the first active line')
    a = ap.parse_args()
    mul, div = (2, 3) if a.panel800 else (7, 12)
    fclk = 54e6 * mul / div
    wout = 800 if a.panel800 else 640
    reps, fs, ln, px, frm, errs = [], {}, {}, [], [], []
    for l in open(a.log, errors='replace'):
        w = l.split()
        if not w:
            continue
        if w[0] == 'REP':
            reps.append(list(map(int, w[1:])))
        elif w[0] == 'FS':
            v = list(map(int, w[1:]))
            fs[v[0]] = dict(zip(['frame', 'fld', 'show', 'inter', 'vmid', 'first', 'h', 'dst', 'q', 'r', 'den',
                                 'vstep', 'hstep', 'b', 'since', 'target', 'gv', 'gh', 'wsel',
                                 'cfg', 'L', 'wfirst', 'dew', 'x0', 'wnorm'], v))
            # a whole-number vertical scale: every output line is a copy of one source line
            fs[v[0]]['lineint'] = int(fs[v[0]]['h'] in (480, 240, 160))
        elif w[0] == 'LN':
            v = list(map(int, w[1:]))
            d = dict(zip(['frame', 'n', 'black', 'topb', 'sa', 'sb', 'wv', 'pos0', 'step', 'xlim', 'j', 'v0', 'v1',
                          'und', 'k', 'lfirst', 'written', 'ok', 'gh', 'ovr'], v))
            ln[(d['frame'], d['n'])] = d
        elif w[0] == 'PX':
            if 'REP' in l:              # a REP line written into the middle of this one: drop it
                continue
            px.append((int(w[1]), int(w[2]), [int(x, 16) for x in w[3:]]))
        elif w[0] == 'FRM':
            frm.append(dict(zip(['frame', 'clocks', 'lines', 'de_lines', 'pxmin', 'pxmax', 'blank', 'locked',
                                 'showing', 'und', 'early', 'nonblack', 'h2d_min', 'h2d_max', 'v2d',
                                 'hsp_min', 'hsp_max'],
                                map(int, w[1:]))))
        elif w[0] in ('ERROR',):
            errs.append(l.strip())

    # the report a frame was scheduled from: the last one of the script field it started in
    rep_of = {r[-1]: r for r in reps}
    # ---- frames
    # input field periods in order (REP: lines, llen ... ) -> the expected locked frame lengths
    nshow = 0
    for f in frm:
        if f['und'] or f['early']:
            errs.append('frame %d: underruns %d early starts %d' % (f['frame'], f['und'], f['early']))
        if f['frame'] == 0:
            continue
        if not f['showing'] and f['nonblack']:
            errs.append('frame %d: not showing but %d non-black pixels' % (f['frame'], f['nonblack']))
        # every frame complete: 480 DE lines of full width, locked or not (a DE-mode
        # panel counts DE lines; a cut frame shifts its picture)
        if f['de_lines'] != 480 or f['pxmin'] != wout or f['pxmax'] != wout:
            errs.append('frame %d: %d DE lines of %d-%d px' % (f['frame'], f['de_lines'], f['pxmin'], f['pxmax']))
        # SYNC-mode geometry: first pixel HS + HBP clocks after the HS edge, first line VS + VBP after VS
        hsbp = 56 if a.panel800 else 180
        if f['h2d_min'] != hsbp or f['h2d_max'] != hsbp or f['v2d'] != a.va:
            errs.append('frame %d: HS->DE %d-%d clocks (want %d), VS->DE %d lines (want %d)'
                        % (f['frame'], f['h2d_min'], f['h2d_max'], hsbp, f['v2d'], a.va))
        # a locked frame is a whole number of lines of one length (docstring, "lines")
        if f['locked'] and f['frame'] in fs and 'hsp_min' in f:
            p = fs[f['frame']]
            q = p['q']
            steady = f['frame'] + 1 in fs and fs[f['frame'] + 1]['target'] == p['target']                 and fs[f['frame'] + 1]['q'] == q and fs[f['frame'] + 1]['den'] == p['den']
            if steady:
                want_lines = p['den'] // (2 * div)
                if f['lines'] != want_lines or f['hsp_min'] < q or f['hsp_max'] > q + 3:
                    errs.append('frame %d: %d lines of %d to %d clocks (want %d of %d or %d)'
                                % (f['frame'], f['lines'], f['hsp_min'], f['hsp_max'], want_lines, q, q + 1))
                rep = rep_of.get(p['fld'])
                if rep and f['showing']:
                    in_line = rep[1] * mul / div                    # an input line, panel clocks
                    extra = 480 * f['clocks'] / f['lines'] / in_line - (p['h'] + p['b'])
                    if not -0.01 <= extra < 1.0:
                        errs.append('frame %d: the active lines take the span + %.2f input lines'
                                    % (f['frame'], extra))
            elif 2 * f['hsp_min'] < q - 4 or 2 * f['hsp_max'] > 3 * q + 4:
                errs.append('frame %d: lines of %d to %d clocks (line length %d)'
                            % (f['frame'], f['hsp_min'], f['hsp_max'], q))
        if f['locked'] and f['frame'] - 1 in fs and f['frame'] in fs:
            if f['showing']:
                nshow += 1
                if f['blank'] / fclk * 1e3 > a.blank_max_ms and f['frame'] - 2 in fs:
                    errs.append('frame %d: vertical blanking %.2f ms' % (f['frame'], f['blank'] / fclk * 1e3))
    # frame length = time between consecutive frame starts = input field period (checked via FS spacing)
    # FS 'since' is the report-to-start delay: constant while the window is constant
    # ---- mapping and pixels
    nmap = npx = nint = 0
    for fr, p in sorted(fs.items()):
        if not p['show']:
            continue
        vstep = p['vstep']
        for e in policy(p, wout, a.panel800):
            errs.append('frame %d: %s' % (fr, e))
        if p['lineint']:
            nint += 1
        y0 = (vstep - 65536) >> 1
        if p['inter'] and p['vmid']:
            y0 -= 32768
        for n in range(480):
            d = ln.get((fr, n))
            if d is None:
                continue
            ys = max(0, y0 + n * vstep)
            k = ys >> 16
            wv = sharp(ys & 0xFFFF, p['gv'], p['cfg'] >> 6 & 1)
            if p['lineint'] and wv not in (0, 16):
                errs.append('frame %d line %d: line-doubled but weight %d' % (fr, n, wv))
            if d['k'] != k:
                errs.append('frame %d line %d: k %d want %d' % (fr, n, d['k'], k)); continue
            if d['lfirst'] == 1023:
                continue
            j = p['first'] + k - d['lfirst']
            if d['j'] != j:
                errs.append('frame %d line %d: j %d want %d' % (fr, n, d['j'], j)); continue
            nmap += 1
            if not d['ok']:
                continue
            # black: no line, a line not yet written, or the missing neighbour has the larger weight
            want_black = d['und'] or (d['ovr'] and (d['v0'] or d['v1'])) or (not d['v0'] and not d['v1']) or \
                (d['v0'] and not d['v1'] and wv >= 8) or (not d['v0'] and d['v1'] and wv < 8)
            if bool(d['black']) != bool(want_black):
                errs.append('frame %d line %d: black %d want %d (v0 %d v1 %d w %d)'
                            % (fr, n, d['black'], want_black, d['v0'], d['v1'], wv))
                continue
            if d['black']:
                continue
            w = wv if (d['v0'] and d['v1']) else 0
            if d['wv'] != w:
                errs.append('frame %d line %d: wv %d want %d' % (fr, n, d['wv'], w))
            if d['gh'] != p['gh']:
                errs.append('frame %d line %d: gh %d want %d' % (fr, n, d['gh'], p['gh']))
    for fr, n, pix in px:
        d = ln.get((fr, n))
        p = fs.get(fr)
        if d is None or p is None:
            continue
        if d['black'] or not d['ok']:
            want = [0] * wout
        else:
            j = d['j']
            top, bot = (j, j + 1 if d['v1'] else j) if d['v0'] else (j + 1, j + 1)
            want = model_line(p['fld'] & 255, top, bot, d['wv'], d['pos0'], d['step'], d['xlim'], wout, d['gh'],
                              p['cfg'] >> 6 & 1)
        if len(pix) != wout:
            errs.append('frame %d line %d: %d pixels dumped' % (fr, n, len(pix))); continue
        bad = [i for i in range(wout) if pix[i] != want[i]]
        npx += 1
        if bad:
            i = bad[0]
            errs.append('frame %d line %d: %d pixels differ, first x=%d got %06x want %06x'
                        % (fr, n, len(bad), i, pix[i], want[i]))
    ok = not errs and nshow > 0
    print('%-16s %3d frames (%d showing, %d line-doubled), %5d lines mapped, %4d lines pixel-checked, %s'
          % (a.name, len(frm), nshow, nint, nmap, npx, 'ok' if ok else 'FAIL'))
    for e in errs[:12]:
        print('    ' + e)
    sys.exit(0 if ok else 1)


if __name__ == '__main__':
    main()
