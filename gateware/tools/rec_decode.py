"""Decode timing records from the rec_capture build.

  py -3 tools/rec_decode.py capture.csv          GAO CSV export (rec_capture core)
  py -3 tools/rec_decode.py sim.log              "REC ..." lines from sim/tb/tb_rec_capture.sv
  options: --raw   one line per record (default: also collapse runs of identical fields)
           --json OUT  write the records as JSON (input for the replay stimulus generator)

Record fields (all integers):
  type   0 VSync, 1 timeout (no VSync for ~40 ms; stats stale), 2 KEY marker (optional)
  seq    6-bit record counter (gaps = lost records)
  dt     OSC cycles (25 MHz +-5 %, calibrated against VClock for the time axis) since the previous record
  fper   VClock cycles from the previous VSync start to this one (saturates at 4194303)
  lines  HSync starts in that interval;  act  lines with DE
  first  HSync count at the first DE line (1023 = none)
  lmin / lmax  shortest / longest complete line, VClock cycles
  dew    widest DE run, pixels;  dst  pixels from HSync start to DE (first active line)
  vsofs  VClock cycles from the last HSync start to the VSync start
  flags  b0 progressive, b1 PAL, b2 field bit, b3 30 kHz bus, b4 cadence fault,
         b5 CSel stall >= 32 cycles, b6 KEY held, b7 VClock alive
  (black-box builds with the entry extension; absent in older captures)
  chg    HSync count at the first flag byte inside the field whose progressive / PAL bits differ
         from the byte at the VSync that started it (1023 = none)
  chgfl  flag bits at the change, {b6 F, b3 B, b2 K, b1 N, b0 I};  fchg  the field bit changed inside the field
"""
import argparse
import json
import re
import sys

FIELDS = ['type', 'seq', 'dt', 'fper', 'lines', 'act', 'first', 'lmin', 'lmax', 'dew', 'dst', 'vsofs', 'flags']
GAO = {'r_type': 'type', 'r_seq': 'seq', 'r_dt': 'dt', 'r_fper': 'fper', 'r_lines': 'lines', 'r_act': 'act',
       'r_first': 'first', 'r_lmin': 'lmin', 'r_lmax': 'lmax', 'r_dew': 'dew', 'r_dst': 'dst',
       'r_vsofs': 'vsofs', 'r_flags': 'flags'}
VCLK_HZ = 54e6
OSC_HZ = 25e6


def load(path):
    text = open(path, encoding='utf-8', errors='replace').read()
    if 'time unit' in text:
        return load_gao(text)
    if chr(10) + 'GAO ' in chr(10) + text:            # sim log of the black-box replay (sim/tb/tb_rec_capture.sv)
        samples = []
        for l in text.splitlines():
            if l.startswith('GAO '):
                f, v, h = l.split()[1:4]
                samples.append({'g_first': int(f), 'g_valid': int(v), 'g_ent': int(h, 16)})
        return from_replay(samples)
    recs = []
    for l in text.splitlines():
        if l.startswith('REC '):
            recs.append(dict(zip(FIELDS, map(int, l.split()[1:]))))
        elif l.startswith('MARK '):
            recs.append({'mark': l[5:].strip()})
    return recs


def from_replay(samples):
    """Black-box replay (rec_blackbox.sv): from the first g_first, the g_valid samples are
    the ring entries {trig, skip16, record144}, oldest first. Expand the skipped runs: a
    skipped record repeats the record two back (progressive A A A / interlaced A B A B)."""
    if not any(x['g_valid'] for x in samples):
        return [{'mark': 'no replay in this capture (recorder not frozen: LED_76 off?)'}]
    # GAO triggers on g_first; with trigger latency the capture may start just after it
    k = next((n for n, x in enumerate(samples) if x['g_first']), -1)
    if k > 0 and any(x['g_valid'] for x in samples[:k]):
        k = -1
    ents = []
    for x in samples[k + 1:]:
        if x['g_first']:
            break
        if x['g_valid']:
            ents.append(x['g_ent'])
    out, real = [], []
    for e in ents:
        trig, skip, r = (e >> 160) & 1, (e >> 144) & 0xFFFF, unpack(e & ((1 << 144) - 1))
        x = e >> 161
        if x:      # extension (zero in older captures; chg 0 cannot occur, none = 1023)
            r.update(chg=x >> 6, chgfl=(x >> 1) & 31, fchg=x & 1)
        if skip:
            if len(real) < 2:
                out.append({'mark': '%d records before the oldest entry (not in the buffer)' % skip})
            else:
                for _ in range(skip):
                    c = dict(real[-2], seq=(real[-1]['seq'] + 1) % 64, synth=True)
                    real.append(c)
                    out.append(c)
        if r['type'] == 3:
            out.append({'mark': 'END: recorder froze here'})
            break
        if trig:
            out.append({'mark': 'TRIGGER: first change after the recorder armed'})
        real.append(r)
        out.append(r)
    return out


WIDTHS = [2, 6, 20, 22, 10, 10, 10, 12, 12, 10, 10, 12, 8]   # FIELDS, MSB first: one 144-bit record


def unpack(word):
    r = {}
    pos = 144
    for name, w in zip(FIELDS, WIDTHS):
        pos -= w
        r[name] = (word >> pos) & ((1 << w) - 1)
    return r


def load_gao(text):
    """GAO CSV: group columns are hex, so rebuild every bus from its bit columns.

    Current build: black-box replay (g_first, g_valid, g_ent), see from_replay().
    Older builds: segmented capture (4 samples per record, 36-bit chunk g_dat with
    its number g_idx), and the first build's whole record (r_* buses) per sample."""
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
            elif re.match(r'\w+$', name) and val in ('0', '1'):     # single-bit signal
                bits.setdefault(name, {})[0] = int(val)
        rows.append({b: sum(x << k for k, x in bv.items()) for b, bv in bits.items()})
    recs = []
    if rows and 'g_ent' in rows[0]:
        return from_replay(rows)
    if rows and 'g_dat' in rows[0]:
        buf = []
        for row in rows:
            buf.append(row)
            if len(buf) == 4:
                if sorted(x['g_idx'] for x in buf) == [0, 1, 2, 3]:
                    word = 0
                    for x in buf:
                        word |= x['g_dat'] << (36 * (3 - x['g_idx']))
                    recs.append(unpack(word))
                    buf = []
                else:
                    buf.pop(0)      # resync on a damaged segment
        return recs
    for row in rows:
        r = {GAO[b]: v for b, v in row.items() if b in GAO}
        if len(r) == len(FIELDS):
            recs.append(r)
    return recs


def describe(r):
    """One-line human summary of a VSync record."""
    f = r['flags']
    khz30 = bool(f & 8)
    hz = VCLK_HZ / r['fper'] if 0 < r['fper'] < 4194303 else 0.0
    lpix = r['lmax'] / (2 if khz30 else 4)
    inter = (r['vsofs'] > r['lmax'] // 4) and (r['vsofs'] < 3 * r['lmax'] // 4)
    kind = '%s%s' % ('30k' if khz30 else '15k', ' mid-line VS' if inter else '')
    flag = ''.join(c for c, b in (('P', 0), ('N', 1), ('F', 2), ('C', 4), ('S', 5), ('K', 6)) if f & (1 << b))
    if not f & 128:
        flag += ' noVCLK'
    ext = ''
    if r.get('chg', 1023) != 1023:
        c = r['chgfl']
        cfl = ''.join(n for n, b in (('P', 0), ('N', 1), ('F', 4)) if c & (1 << b)) or '-'
        ext += ' | FLAGS CHANGE at line %d -> %s' % (r['chg'], cfl)
    if r.get('fchg'):
        ext += ' | field bit changed in field'
    return ('%6.2f Hz %4d lines %4d act from %4d | line %4d-%4d clk (%.0f px) | de %3d px at %3d | vs@%4d | %s %s%s'
            % (hz, r['lines'], r['act'], r['first'], r['lmin'], r['lmax'], lpix, r['dew'], r['dst'], r['vsofs'],
               kind, flag, ext))


def osc_estimate(recs):
    """The on-chip oscillator is only +-5 %: calibrate it against VClock (exact 54 MHz) using
    consecutive VSync records (dt and fper then cover the same interval)."""
    sdt = sfp = 0
    prev = None
    for r in recs:
        if 'mark' in r:
            prev = None
            continue
        if r['type'] == 0 and prev is not None and prev['type'] == 0 and 0 < r['fper'] < 4194303                 and (prev['seq'] + 1) % 64 == r['seq']:
            sdt += r['dt']
            sfp += r['fper']
        prev = r
    return sdt * VCLK_HZ / sfp if sfp > VCLK_HZ else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('file')
    ap.add_argument('--raw', action='store_true')
    ap.add_argument('--json')
    a = ap.parse_args()
    recs = load(a.file)
    if a.json:
        json.dump([r for r in recs if 'mark' not in r], open(a.json, 'w'), indent=0)
    osc = osc_estimate(recs) or OSC_HZ
    t = 0.0
    prev_seq = None
    pattern = []          # keys of the current run: one (progressive) or two alternating (interlaced)
    run = 0
    fields = set()
    out = []

    def flush():
        if run > max(len(pattern), 1):
            out.append('          ... x%d%s' % (run, ' (field bit alternating)' if len(fields) > 1 else ''))

    for r in recs:
        if 'mark' in r:
            flush(); run = 0; pattern = []
            out.append('---- %s' % r['mark'])
            continue
        t += r['dt'] / osc
        lost = '' if prev_seq is None or (prev_seq + 1) % 64 == r['seq'] else '  (LOST %d)' % ((r['seq'] - prev_seq - 1) % 64)
        prev_seq = r['seq']
        if r['type'] == 0:
            d = describe(r)
            key = describe(dict(r, flags=r['flags'] & ~4))   # runs ignore the field bit
        elif r['type'] == 1:
            d = 'timeout: no VSync for %.1f ms%s' % (r['dt'] / osc * 1e3, '' if r['flags'] & 128 else ', VClock dead')
            key = ('timeout', bool(r['flags'] & 128))
        else:
            d = 'KEY marker'
            key = None
        line = '%9.4f s  #%2d  %s%s' % (t, r['seq'], d, lost)
        if not a.raw and key is not None and not lost and pattern:
            if key == pattern[run % len(pattern)]:
                run += 1
                fields.add(r['flags'] & 4)
                continue
            if len(pattern) == 1 and run == 1 and r['type'] == 0:
                pattern.append(key)          # maybe an interlaced pair
                run = 2
                fields.add(r['flags'] & 4)
                out.append(line)
                continue
        flush()
        run = 1
        fields = {r['flags'] & 4}
        pattern = [key] if key is not None else []
        out.append(line)
    flush()
    n = sum(1 for r in recs if 'mark' not in r)
    keys = sum(1 for r in recs if r.get('type') == 2)
    outs = sum(1 for r in recs if r.get('type') == 1)
    out.append('%d records, %.2f s (OSC %.3f MHz, %s), %d KEY markers, %d timeouts'
               % (n, t, osc / 1e6, 'calibrated on VClock' if osc != OSC_HZ else 'nominal', keys, outs))
    print(chr(10).join(out))


if __name__ == '__main__':
    main()
