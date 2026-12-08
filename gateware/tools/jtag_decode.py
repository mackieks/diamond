"""Decode a JTAG logic-analyser capture (DSView .dsl) into TAP operations.

  py -3 tools/jtag_decode.py capture.dsl [--lanes TCK,TMS,TDI,TDO] [--json OUT] [--bits OUT]

Made for the captures of the Gowin Programmer and its USB cable programming the
GW1NR-9, so that a programmer without TDO can replay what works.

  - the .dsl is a zip: a header (sample rate, probes) and per probe blocks L-<probe>/<n>
    of packed samples, the first sample in bit 0
  - TCK is the lane with the most edges. The other three are told apart by running the
    TAP state machine with each assignment: the right one shifts 8-bit instructions
    that Gowin documents (UG290 7.2)
  - the TAP is followed edge by edge: TMS and TDI are taken at each TCK rise, and so is
    TDO (the device drives it after the fall before)
  - TCK pulses of a sample or two are glitches of the probing, not clocks (--glitch)

Each operation printed: its start time, the time and TCK clocks since the previous one
(clocks in Run-Test/Idle mostly), and for an instruction (Shift-IR) its value; for a data
shift (Shift-DR) its length, the bits in (TDI) and out (TDO), short ones whole, long ones
as their first and last bytes and a CRC. --bits writes every Shift-DR's TDI bits, one
line per shift, for comparing with a bitstream.
"""
import argparse
import configparser
import json
import sys
import zipfile
import zlib

import numpy as np

# TAP states
(RESET, IDLE, SELECT_DR, CAPTURE_DR, SHIFT_DR, EXIT1_DR, PAUSE_DR, EXIT2_DR, UPDATE_DR,
 SELECT_IR, CAPTURE_IR, SHIFT_IR, EXIT1_IR, PAUSE_IR, EXIT2_IR, UPDATE_IR) = range(16)
NEXT = {
    RESET: (IDLE, RESET), IDLE: (IDLE, SELECT_DR),
    SELECT_DR: (CAPTURE_DR, SELECT_IR), CAPTURE_DR: (SHIFT_DR, EXIT1_DR),
    SHIFT_DR: (SHIFT_DR, EXIT1_DR), EXIT1_DR: (PAUSE_DR, UPDATE_DR),
    PAUSE_DR: (PAUSE_DR, EXIT2_DR), EXIT2_DR: (SHIFT_DR, UPDATE_DR),
    UPDATE_DR: (IDLE, SELECT_DR),
    SELECT_IR: (CAPTURE_IR, RESET), CAPTURE_IR: (SHIFT_IR, EXIT1_IR),
    SHIFT_IR: (SHIFT_IR, EXIT1_IR), EXIT1_IR: (PAUSE_IR, UPDATE_IR),
    PAUSE_IR: (PAUSE_IR, EXIT2_IR), EXIT2_IR: (SHIFT_IR, UPDATE_IR),
    UPDATE_IR: (IDLE, SELECT_DR),
}
# Gowin's instructions (UG290 7.2), for naming them
INSTRUCTIONS = {0x02: 'Noop', 0x03: 'Reprogram?', 0x13: 'Read UserCode', 0x05: 'SRAM Erase', 0x09: 'SRAM Erase Done',
                0x11: 'Read ID Code', 0x12: 'Address Initialize', 0x15: 'ConfigEnable',
                0x17: 'Transfer Configuration Data', 0x3A: 'Config Disable', 0x3C: 'Reprogram',
                0x41: 'Read Status', 0x71: 'EF-Program', 0x73: 'EF-Read', 0x75: 'EFlash Erase'}


# ---------------------------------------------------------------- reading the capture
def load_edges(path):
    """per probe: (initial level, sample indices where it changes); the sample rate"""
    z = zipfile.ZipFile(path)
    cfg = configparser.ConfigParser()
    cfg.read_string(z.read('header').decode())
    h = cfg['header']
    rate = h['samplerate'].split()
    hz = float(rate[0]) * {'Hz': 1, 'KHz': 1e3, 'kHz': 1e3, 'MHz': 1e6, 'GHz': 1e9}[rate[1]]
    total = int(h['total samples'])
    probes = int(h['total probes'])
    blocks = int(h['total blocks'])
    out = []
    for p in range(probes):
        edges = []
        first = None
        last = None
        offset = 0
        for b in range(blocks):
            raw = np.frombuffer(z.read('L-%d/%d' % (p, b)), dtype=np.uint8)
            bits = np.unpackbits(raw, bitorder='little')
            bits = bits[:max(0, min(len(bits), total - offset))]
            if len(bits) == 0:
                break
            if first is None:
                first = int(bits[0])
                last = first
            change = np.flatnonzero(np.diff(np.concatenate(([last], bits))).astype(bool))
            edges.append(change + offset)
            last = int(bits[-1])
            offset += len(bits)
        out.append((first, np.concatenate(edges) if edges else np.zeros(0, np.int64)))
    return out, hz, total


def level_at(first, edges, times):
    """each lane's level at the given sample times"""
    count = np.searchsorted(edges, times, side='right')
    return (first ^ (count & 1)).astype(np.uint8)


def drop_glitches(first, edges, rises, longest):
    """the rises whose high pulse is longer than `longest` samples, and the dropped ones.
    The Programmer's captures have one-sample TCK pulses where TMS and TDI
    change together on a falling edge: crosstalk in the probing, not clocks (the bits
    without them are the bitstream exactly)"""
    level = level_at(first, edges, edges)
    falls = edges[level == 0]
    k = np.searchsorted(falls, rises, side='right')
    width = np.where(k < len(falls), falls[np.minimum(k, len(falls) - 1)] - rises, longest + 1)
    keep = width > longest
    return rises[keep], rises[~keep]


# ---------------------------------------------------------------- the TAP
def tap_walk(tms, tdi, tdo, rise_times):
    """follow the TAP over every TCK rise; return the operations"""
    ops = []
    state = RESET
    shift = None              # (kind, start index, tdi bits, tdo bits)
    idle_clocks = 0
    last_end = 0
    for i in range(len(tms)):
        if state in (SHIFT_IR, SHIFT_DR):
            shift[2].append(int(tdi[i]))
            shift[3].append(int(tdo[i]))
        nxt = NEXT[state][tms[i]]
        if nxt in (SHIFT_IR, SHIFT_DR) and state in (CAPTURE_IR, CAPTURE_DR, EXIT2_IR, EXIT2_DR):
            if shift is None or state in (CAPTURE_IR, CAPTURE_DR):
                shift = ['IR' if nxt == SHIFT_IR else 'DR', i, [], []]
        if state in (UPDATE_IR, UPDATE_DR) and shift is not None:
            ops.append({'kind': shift[0], 'clock': shift[1], 'time': rise_times[shift[1]],
                        'idle_before': idle_clocks, 'gap_clocks': shift[1] - last_end,
                        'tdi': shift[2], 'tdo': shift[3]})
            last_end = i
            shift = None
            idle_clocks = 0
        if nxt == RESET and state != RESET:
            ops.append({'kind': 'RESET', 'clock': i, 'time': rise_times[i], 'idle_before': idle_clocks,
                        'gap_clocks': i - last_end, 'tdi': [], 'tdo': []})
            last_end = i
            idle_clocks = 0
        if nxt == IDLE:
            idle_clocks += 1
        state = nxt
    return ops


def value(bits):
    """LSB first"""
    return sum(b << k for k, b in enumerate(bits))


def plausible(ops):
    """how many different documented Gowin instructions the 8-bit instruction shifts hold.
    Different ones: the device's side of every instruction shift is the same value (0x11
    here, itself an instruction), so a count of all of them can pick TDO for TDI"""
    return len({value(o['tdi']) for o in ops if o['kind'] == 'IR' and len(o['tdi']) == 8
                and value(o['tdi']) in INSTRUCTIONS})


# ---------------------------------------------------------------- report
def describe(ops, hz, rise_times):
    prev_end_time = None
    for n, o in enumerate(ops):
        t = o['time'] / hz
        gap = '' if prev_end_time is None else '+%.3f ms' % ((o['time'] - prev_end_time) / hz * 1e3)
        if o['kind'] == 'IR':
            v = value(o['tdi'])
            text = 'IR %02X %-28s out %02X' % (v, INSTRUCTIONS.get(v, '?'), value(o['tdo']))
        elif o['kind'] == 'DR':
            nbits = len(o['tdi'])
            if nbits <= 64:
                text = 'DR %5d bits in %0*X out %0*X' % (nbits, (nbits + 3) // 4, value(o['tdi']),
                                                           (nbits + 3) // 4, value(o['tdo']))
            else:
                ins = np.packbits(np.array(o['tdi'], np.uint8)).tobytes()
                text = 'DR %7d bits in %s .. %s crc %08X; out ones %d' % (
                    nbits, ins[:6].hex(' '), ins[-4:].hex(' '), zlib.crc32(ins), sum(o['tdo']))
        else:
            text = 'TAP reset'
        print('%5d  %10.6f s  %-12s idle %7d  %s' % (n, t, gap, o['idle_before'], text))
        end_clock = o['clock'] + max(len(o['tdi']), 1)
        prev_end_time = rise_times[min(end_clock, len(rise_times) - 1)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('dsl')
    ap.add_argument('--lanes', help='probe numbers of TCK,TMS,TDI,TDO (default: found)')
    ap.add_argument('--json')
    ap.add_argument('--bits')
    ap.add_argument('--glitch', type=int, default=2,
                    help='TCK high pulses this many samples long or shorter are not clocks (default 2)')
    a = ap.parse_args()
    lanes, hz, total = load_edges(a.dsl)
    counts = [len(e) for _, e in lanes]
    print('%s: %d samples at %.0f MHz (%.3f s); edges per probe %s' % (a.dsl, total, hz / 1e6, total / hz, counts))
    if a.lanes:
        tck, tms_p, tdi_p, tdo_p = map(int, a.lanes.split(','))
        choices = [(tms_p, tdi_p, tdo_p)]
    else:
        tck = int(np.argmax(counts))
        rest = [p for p in range(len(lanes)) if p != tck]
        import itertools
        choices = list(itertools.permutations(rest))
    first, edges = lanes[tck]
    rises = edges[level_at(first, edges, edges) == 1]          # the samples where TCK went high
    rises, glitches = drop_glitches(first, edges, rises, a.glitch)
    if len(glitches):
        print('TCK: %d pulses of at most %d samples high dropped as glitches, first at %s s' % (
            len(glitches), a.glitch, ', '.join('%.6f' % (g / hz) for g in glitches[:4])))
    period = np.median(np.diff(rises)) / hz if len(rises) > 1 else 0
    print('TCK: probe %d, %d rising edges, typical period %.3f us (%.3f MHz)' % (
        tck, len(rises), period * 1e6, 1e-6 / period if period else 0))
    best = None
    for tms_p, tdi_p, tdo_p in choices:
        # TMS and TDI a little before the rise (they change on the fall), TDO likewise
        at = np.maximum(rises - 2, 0)
        tms = level_at(*lanes[tms_p], at)
        tdi = level_at(*lanes[tdi_p], at)
        tdo = level_at(*lanes[tdo_p], at)
        ops = tap_walk(tms, tdi, tdo, rises)
        score = plausible(ops)
        if best is None or score > best[0]:
            best = (score, (tms_p, tdi_p, tdo_p), ops)
    score, (tms_p, tdi_p, tdo_p), ops = best
    print('lanes: TCK %d, TMS %d, TDI %d, TDO %d (%d instructions recognised)\n' % (tck, tms_p, tdi_p, tdo_p, score))
    describe(ops, hz, rises)
    if a.json:
        with open(a.json, 'w') as f:
            json.dump({'hz': hz, 'lanes': [tck, tms_p, tdi_p, tdo_p],
                       'ops': [{**o, 'time': int(o['time'])} for o in ops]}, f)
    if a.bits:
        with open(a.bits, 'w') as f:
            for o in ops:
                if o['kind'] == 'DR':
                    f.write(''.join(map(str, o['tdi'])) + '\n')


if __name__ == '__main__':
    main()
