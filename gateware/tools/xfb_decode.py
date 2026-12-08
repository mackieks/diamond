"""Decode the frame-buffer capture (src/probe/xfb_capture_top.sv).

  py -3 tools/xfb_decode.py pass1.csv pass2.csv ...    GAO CSV exports, one per Start
  py -3 tools/xfb_decode.py sim.log                    "GAO f v ent" lines of the bench
  options: --dump OUT   write every captured sample as text: index, CSel, byte

Each GAO Start reads one pass: the header and one window of the ring. The windows are
put back together; a missing one is reported. Then:
  - the header: the "get ready" packet as the FPGA heard it, why and when it triggered
  - the bus as pixels (Y after each CSel edge, then C), split into blanking (Y 0x00)
    and active runs
  - every active run against xfbtest's pattern (wii/xfbtest/source/main.c): the
    signature rows, and pattern rows, whose number k follows from their first byte
  - which bits of the blanking bytes never change (candidates for a JTAG TCK that stands
    still in blanking)
"""
import argparse
import re
import sys

HEADER = 16
# xfbtest's pattern (wii/xfbtest/source/main.c)
SIGNATURE_RUN = 16
CLEAN_ROWS = 4


# ---------------------------------------------------------------- reading
def gao_rows(text):
    """GAO CSV: one dict per sample, every bus rebuilt from its bit columns"""
    lines = text.splitlines()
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


def log_rows(text):
    """the bench's "GAO first valid ent" lines"""
    rows = []
    for l in text.splitlines():
        if l.startswith('GAO '):
            f, v, e = l.split()[1:4]
            rows.append({'g_first': int(f), 'g_valid': int(v), 'g_ent': int(e, 16)})
    return rows


def passes(rows):
    """every whole pass in the samples: (header list, data list)"""
    out = []
    starts = [i for i, r in enumerate(rows) if r['g_first'] and (i == 0 or not rows[i - 1]['g_first'])]
    for n, s in enumerate(starts):
        end = starts[n + 1] if n + 1 < len(starts) else len(rows)
        header, data = [], []
        for r in rows[s:end]:
            if not r['g_valid']:
                continue
            kind, word = r['g_ent'] >> 18, r['g_ent'] & 0x3FFFF
            (header if kind else data).append(word)
        if len(header) == HEADER:
            out.append((header, data))
    return out


# ---------------------------------------------------------------- the capture
def assemble(all_passes):
    """the ring's entries by their place; for each window, how many of its entries were read"""
    header = None
    entries = {}
    for h, data in all_passes:
        window, per = h[12], h[15]
        header = h
        for i, word in enumerate(data):
            entries[window * per + i] = word
    if header is None:
        sys.exit('no whole pass found (g_first, 16 header entries, a window)')
    windows, per = header[13], header[15]
    total = windows * per
    # the ring's size: what the last window's passes show of it (a whole one ends early)
    last = [len(d) for h, d in all_passes if h[12] == windows - 1]
    if last:
        total = (windows - 1) * per + max(last)
    read = {w: sum(1 for i in range(w * per, min((w + 1) * per, total)) if i in entries)
            for w in range(windows)}
    sizes = {w: min((w + 1) * per, total) - w * per for w in range(windows)}
    return header, entries, total, read, sizes


def describe_header(h):
    cause = {0: 'none', 1: 'the signature', 2: 'the timeout (no signature)'}.get(h[8] & 3, '?')
    packet = ' '.join('%02X' % b for b in (h[1] >> 8, h[1] & 255, h[2] >> 8, h[2] & 255,
                                            h[3] >> 8, h[3] & 255, h[4] >> 8, h[4] & 255))
    mode = h[11] >> 8
    print('header')
    print('  format          %05X%s' % (h[0], '' if h[0] == 0x0A5C1 else '  (unknown format!)'))
    print('  packet          %s  (%d bits, %d packets)' % (packet, h[5] >> 8, h[5] & 255))
    if h[5] & 255 and h[1] == 0x7E44 and h[2] == 0x4C43:
        print('                  its port byte is %d: the FPGA listens on controller port %d' %
              (h[3] >> 8, (h[3] >> 8) + 1))
    print('  transactions    %d on the line; the last other one: first byte %02X, %d bits' %
          (h[6], h[7] >> 8, h[7] & 255))
    print('  arms            %d; trigger: %s' % (h[8] >> 2, cause))
    print('  trigger at      field %d after arming, line %d (HSyncs since VSync)' % (h[9], h[10]))
    print('  bus mode        %s, %s, %s; flag byte %02X' % (
        '30 kHz' if mode & 4 else '15 kHz', 'PAL' if mode & 2 else 'NTSC',
        'progressive' if mode & 1 else 'interlaced', h[11] & 255))
    print('  ring            %d windows of %d entries; %d entries before the trigger' % (h[13], h[15], h[14]))


def samples_of(entries, total):
    out = []
    for i in range(total):
        word = entries.get(i)
        if word is None:
            out += [None, None]
        else:
            out += [(word >> 17 & 1, word >> 9 & 255), (word >> 8 & 1, word & 255)]
    return out


def pixels_of(samples):
    """(sample index, Y, C) per pixel. A pixel is the samples between two CSel edges: two
    on the 30 kHz bus (Y C), four on the 15 kHz bus (Y Y C C). Y is the first sample, C
    the first of the second half"""
    out = []
    edges = [i for i in range(1, len(samples))
             if samples[i] is not None and samples[i - 1] is not None and samples[i][0] != samples[i - 1][0]]
    for i, j in zip(edges, edges[1:]):
        n = j - i
        if n < 2 or any(s is None for s in samples[i:j]):
            continue
        out.append((i, samples[i][1], samples[i + n // 2][1]))
    return out


def runs_of(pixels):
    """split into blanking (Y 0x00) and active runs: (kind, [pixels]). A lone Y 0x00 pixel
    between two active runs is a frame-buffer byte 0x00 in the row (the raw pattern rows
    have some), not blanking: the three are one row"""
    out = []
    for p in pixels:
        kind = 'blank' if p[1] == 0 else 'active'
        if out and out[-1][0] == kind and p[0] - out[-1][1][-1][0] <= 4:
            out[-1][1].append(p)
        else:
            out.append((kind, [p]))
    merged = []
    for run in out:
        if (len(merged) >= 2 and run[0] == 'active' and merged[-1][0] == 'blank' and
                len(merged[-1][1]) == 1 and merged[-2][0] == 'active'):
            lone = merged.pop()
            merged[-1] = ('active', merged[-1][1] + lone[1] + run[1])
        else:
            merged.append(run)
    return merged


# ---------------------------------------------------------------- the pattern
def pattern_row(k, length):
    row = []
    for b in range(length):
        v = (b + 7 * k) & 0xFF
        if k < CLEAN_ROWS and b % 2 == 0 and v == 0:
            v = 1
        row.append(v)
    return row


def signature_row(length):
    return [(0xD0 if (b // 2) // SIGNATURE_RUN == 1 else 0x20) if b % 2 == 0 else 0x80 for b in range(length)]


ROW_MAX = 2048        # bytes: longer than any row (a 720-pixel line is 1440)
# what the VI does to frame-buffer bytes (the first capture, 480i): it limits Y to 16 .. 235
# and C to 16 .. 240, the video ranges, and passes everything inside them unchanged
Y_RANGE = (0x10, 0xEB)
C_RANGE = (0x10, 0xF0)


def clamped(row, offset=0):
    """the row as the bus should carry it: each byte limited to its range (Y at even places)"""
    out = []
    for i, v in enumerate(row):
        lo, hi = Y_RANGE if (offset + i) % 2 == 0 else C_RANGE
        out.append(min(max(v, lo), hi))
    return out


def differences(stream, row):
    return sum(1 for a, b in zip(stream, row) if a != b)


def match_row(stream, cut):
    """the best explanation of an active run: (what, bytes that differ from the frame buffer,
    bytes that differ from it clamped, the frame buffer's bytes). A run that began before
    the capture (or after a gap in it) is a row's tail, tried at every place it can start"""
    n = len(stream)
    # the black rows above the signature: Y 0x10, C 0x80
    candidates = [('black', [0x10 if b % 2 == 0 else 0x80 for b in range(ROW_MAX)]),
                  ('signature', signature_row(ROW_MAX))]
    candidates += [('pattern k=%d' % k, pattern_row(k, ROW_MAX)) for k in range(256)]
    best = None
    for name, row in candidates:
        if not cut:
            offsets = [0]
        elif name in ('black', 'signature'):
            offsets = range(0, ROW_MAX - n + 1, 2)
        else:
            # where the tail can start: its first in-range Y byte is (offset + i + 7 k) mod 256
            k = int(name.split('=')[1])
            i = next((j for j in range(0, n, 2) if Y_RANGE[0] < stream[j] < Y_RANGE[1]), None)
            if i is None:
                continue
            first = (stream[i] - i - 7 * k) % 256
            offsets = [o for o in range(first, ROW_MAX - n + 1, 256) if o % 2 == 0]
        for offset in offsets:
            piece = row[offset:offset + n]
            d_raw = differences(stream, piece)
            d_clamped = differences(stream, clamped(piece))
            if best is None or min(d_raw, d_clamped) < min(best[1], best[2]):
                if not cut:
                    label = name
                elif name in ('black', 'signature'):
                    label = '%s from byte %d' % (name, offset)
                else:
                    # pattern rows differ only by a shift: a tail's k can't be told, its shift can
                    label = 'pattern tail, shift %d' % ((offset + 7 * int(name.split('=')[1])) % 256)
                best = (label, d_raw, d_clamped, piece)
            if d_raw == 0 or d_clamped == 0:
                return best
    return best


def analyse(samples):
    pixels = pixels_of(samples)
    runs = runs_of(pixels)
    print('\nthe bus: %d samples, %d pixels, %d runs' % (sum(s is not None for s in samples), len(pixels), len(runs)))
    exact = clamped_exact = rows = 0
    seen = {'Y': {}, 'C': {}}           # frame-buffer value -> the values the bus carried
    for kind, run in runs:
        if kind != 'active':
            continue
        stream = []
        for _, y, c in run:
            stream += [y, c]
        start = run[0][0]
        cut = start < 4 or any(s is None for s in samples[max(0, start - 8):start])
        what, diff, diff_clamped, row = match_row(stream, cut)
        rows += 1
        exact += (diff == 0)
        clamped_exact += (diff_clamped == 0)
        if diff == 0:
            note = 'exact'
        elif diff_clamped == 0:
            note = 'exact after the clamp (%d bytes clamped)' % diff
        else:
            note = '%d of %d bytes differ, %d after the clamp' % (diff, len(stream), diff_clamped)
        print('  active run at sample %6d: %4d pixels  %-26s %s' % (start, len(run), what, note))
        if diff and diff_clamped:
            shown = 0
            want_clamped = clamped(row)
            for b, (got, want) in enumerate(zip(stream, want_clamped)):
                if got not in (want, row[b]) and shown < 6:
                    print('      byte %4d (%s): got %02X, the frame buffer has %02X (%02X clamped)' %
                          (b, 'Y' if b % 2 == 0 else 'C', got, row[b], want))
                    shown += 1
        else:
            for b, (got, want) in enumerate(zip(stream, row)):
                seen['Y' if b % 2 == 0 else 'C'].setdefault(want, set()).add(got)
    print('  %d active runs: %d exactly as in the frame buffer, %d exactly after the clamp' %
          (rows, exact, clamped_exact))
    for name in 'YC':
        m = seen[name]
        if not m:
            continue
        same = sorted(v for v, got in m.items() if got == {v})
        changed = {v: sorted(got) for v, got in m.items() if got != {v}}
        low = [v for v in changed if v < 0x80]
        high = [v for v in changed if v >= 0x80]
        print('  %s: %d frame-buffer values seen in the matched rows; unchanged: %d (%02X .. %02X)' %
              (name, len(m), len(same), min(same), max(same)))
        if low:
            print('     %02X .. %02X became %s' % (min(low), max(low), ' '.join('%02X' % g for g in
                                                                              sorted({g for v in low for g in changed[v]}))))
        if high:
            print('     %02X .. %02X became %s' % (min(high), max(high), ' '.join('%02X' % g for g in
                                                                                sorted({g for v in high for g in changed[v]}))))
        untested = [v for v in range(256) if v not in m]
        if untested:
            print('     not in the matched rows: %d values (e.g. %s)' %
                  (len(untested), ' '.join('%02X' % v for v in untested[:8])))
    blank = [(y, c) for kind, run in runs if kind == 'blank' for _, y, c in run]
    if blank:
        ys = {y for y, _ in blank}
        cs = {c for _, c in blank}
        always0 = [b for b in range(8) if all(not (v >> b) & 1 for v in ys | cs)]
        always1 = [b for b in range(8) if all((v >> b) & 1 for v in ys | cs)]
        print('\nblanking: %d pixels; Y values %s; flag bytes %s' % (
            len(blank), ' '.join('%02X' % v for v in sorted(ys)), ' '.join('%02X' % v for v in sorted(cs))))
        print('  bits that stay 0 in every blanking byte (Y and flags): %s' % (always0 or 'none'))
        print('  bits that stay 1 in every blanking byte: %s' % (always1 or 'none'))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('files', nargs='+')
    ap.add_argument('--dump')
    a = ap.parse_args()
    all_passes = []
    for path in a.files:
        text = open(path, encoding='utf-8', errors='replace').read()
        rows = gao_rows(text) if 'time unit' in text else log_rows(text)
        all_passes += passes(rows)
    header, entries, total, read, sizes = assemble(all_passes)
    describe_header(header)
    for w in range(header[13]):
        state = 'whole' if read[w] == sizes[w] else ('%d of %d entries: Start again until this pass comes round'
                                                     % (read[w], sizes[w]))
        print('  window %d        %s' % (w, state))
    samples = samples_of(entries, total)
    if a.dump:
        with open(a.dump, 'w') as f:
            for i, s in enumerate(samples):
                f.write('%d %s\n' % (i, '-' if s is None else '%d %02X' % s))
    analyse(samples)


if __name__ == '__main__':
    main()
