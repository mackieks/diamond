"""Check the Wii app vijtag's JTAG stream against the Programmer's own.

  py -3 tools/vijtag_check.py [--profile standard|fast|turbo] [--pauses PERCENT] [--fs FILE.fs]
                              [--capture captures/jtag/embFlash_erase_program.dsl]

Builds software/vijtag/host/vijtag_host.c with the host's gcc, runs it on the .fs (by default
probe_xfb/impl/pnr/xfb_capture.fs, the bitstream the capture programmed: build it first
with scripts/build_xfb_capture.sh, or name one with --fs) in the profile
asked for, and follows the TAP over the clocks it reads off the modelled video bus. Then
compares, operation by operation, with the capture from its op 11 (the first instruction
after the Programmer's opening reads) to the last Reprogram:

  - every instruction and every data shift's length and bits: the same
  - the Run-Test/Idle clocks before each: the same (standard), or at least as many
  - each wait (from an operation's Update to the TAP leaving Run-Test/Idle for the next)
    at least as long as the shortest the Programmer left before that kind of operation.
    In the turbo profile the waits after the flash's data words are checked against
    UG290's 13 us instead (the Programmer leaves 23.7 us)
  - the capture's long steps (over 5 ms): the erases, clocked in Run-Test/Idle, one for
    one; the pauses (TCK stopped) at least the part --pauses asks for
  - standard only: each whole step at least as long as the Programmer's shortest
  - the X-pages' lengths: printed (UG290 sets no upper limit)
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import jtag_decode as jd     # noqa: E402

BUS_HZ = 54e6
CAPTURE_PERIOD = 37          # the cable's TCK period in the capture's samples (0.74 us)
TURBO_WORD_WAIT = 13e-6      # UG290 7.2, figure 7-21: Run-Test after a Y-page, GW1N-9
EF_PROGRAM = 0x71


def build_host(work):
    exe = os.path.join(work, 'vijtag_host.exe')
    src = os.path.join(os.path.dirname(REPO), 'software', 'vijtag')
    cmd = ['gcc', '-O2', '-std=c99', '-D__USE_MINGW_ANSI_STDIO=1', '-Wall', '-Wextra', '-o', exe,
           os.path.join(src, 'host', 'vijtag_host.c'), os.path.join(src, 'source', 'vijtag_stream.c')]
    subprocess.run(cmd, check=True)
    return exe


def capture_ops(path, cache):
    if not os.path.exists(cache):
        subprocess.run([sys.executable, os.path.join(HERE, 'jtag_decode.py'), path, '--lanes', '0,3,1,2',
                        '--json', cache], check=True, stdout=subprocess.DEVNULL)
    d = json.load(open(cache))
    return d['hz'], d['ops']


def walk(codes, times):
    """jd.tap_walk's operations, but a run of clocks with TMS 0 in Run-Test/Idle is taken
    at once: the fast profiles have tens of millions of those"""
    tms = (codes & 1).tobytes()
    tdi = ((codes >> 1) & 1).tobytes()
    tms_high = np.flatnonzero(codes & 1)
    n = len(tms)
    shifting = (jd.SHIFT_IR, jd.SHIFT_DR)
    captures = (jd.CAPTURE_IR, jd.CAPTURE_DR, jd.EXIT2_IR, jd.EXIT2_DR)
    ops = []
    state = jd.RESET
    shift = None
    idle_clocks = 0
    last_end = 0
    i = 0
    while i < n:
        if state == jd.IDLE and not tms[i]:
            k = np.searchsorted(tms_high, i)
            j = int(tms_high[k]) if k < len(tms_high) else n
            idle_clocks += j - i
            i = j
            continue
        if state in shifting:
            shift[2].append(tdi[i])
        nxt = jd.NEXT[state][tms[i]]
        if nxt in shifting and state in captures:
            if shift is None or state in (jd.CAPTURE_IR, jd.CAPTURE_DR):
                shift = ['IR' if nxt == jd.SHIFT_IR else 'DR', i, []]
        if state in (jd.UPDATE_IR, jd.UPDATE_DR) and shift is not None:
            ops.append({'kind': shift[0], 'clock': shift[1], 'time': int(times[shift[1]]),
                        'idle_before': idle_clocks, 'gap_clocks': shift[1] - last_end, 'tdi': shift[2]})
            last_end = i
            shift = None
            idle_clocks = 0
        if nxt == jd.RESET and state != jd.RESET:
            ops.append({'kind': 'RESET', 'clock': i, 'time': int(times[i]), 'idle_before': idle_clocks,
                        'gap_clocks': i - last_end, 'tdi': []})
            last_end = i
            idle_clocks = 0
        if nxt == jd.IDLE:
            idle_clocks += 1
        state = nxt
        i += 1
    return ops


def kind(o):
    return ('IR', jd.value(o['tdi'])) if o['kind'] == 'IR' else ('DR', len(o['tdi']))


def leave_offset(o):
    """clocks from the TAP leaving Run-Test/Idle to the operation's `clock` (its
    Capture -> Shift edge): Select-DR, Capture for data; Select-IR as well for an instruction"""
    return 3 if o['kind'] == 'IR' else 2


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--profile', default='standard', choices=['standard', 'fast', 'turbo'])
    ap.add_argument('--pauses', type=int, default=100, help="percent of the Programmer's pauses kept")
    ap.add_argument('--fs', default=os.path.join(REPO, 'probe_xfb', 'impl', 'pnr', 'xfb_capture.fs'))
    ap.add_argument('--capture', default=os.path.join(REPO, 'captures', 'jtag', 'embFlash_erase_program.dsl'))
    ap.add_argument('--work', default=os.path.join(tempfile.gettempdir(), 'vijtag_check'))
    a = ap.parse_args()
    os.makedirs(a.work, exist_ok=True)
    exe = build_host(a.work)
    prefix = os.path.join(a.work, 'stream_%s_%d' % (a.profile, a.pauses))
    r = subprocess.run([exe, a.fs, prefix, a.profile, str(a.pauses)], capture_output=True, text=True)
    print(r.stdout.strip())
    if r.returncode:
        print(r.stderr.strip())
        print('RESULT: FAIL (the host run)')
        return 1

    codes = np.fromfile(prefix + '.clk', np.uint8)
    times = np.fromfile(prefix + '.time', np.uint32).astype(np.int64)
    ops = walk(codes, times)
    ok = True
    if a.profile == 'standard':
        # the walker above against jtag_decode's own, clock by clock
        ref = jd.tap_walk(codes & 1, (codes >> 1) & 1, np.zeros_like(codes), times)
        same = len(ref) == len(ops) and all(
            (x['kind'], x['clock'], x['idle_before'], list(x['tdi'])) ==
            (y['kind'], y['clock'], y['idle_before'], list(y['tdi'])) for x, y in zip(ops, ref))
        print('the quick TAP walker gives jtag_decode\'s operations: %s' % same)
        ok = ok and same
    ours = [o for o in ops if o['kind'] != 'RESET']

    hz, cap = capture_ops(a.capture, os.path.join(a.work, 'capture.json'))
    # the capture from op 11 to the Noop after the last Reprogram
    last = max(i for i, o in enumerate(cap) if o['kind'] == 'IR' and jd.value(o['tdi']) == 0x3C) + 1
    theirs = cap[11:last + 1]
    print('ops: ours %d, the capture\'s %d (its ops 11 .. %d)' % (len(ours), len(theirs), last))
    ok = ok and len(ours) == len(theirs)
    n = min(len(ours), len(theirs))

    # ---- the operations and their bits
    mismatch = [i for i in range(n) if (ours[i]['kind'], list(ours[i]['tdi'])) !=
                (theirs[i]['kind'], list(theirs[i]['tdi']))]
    for i in mismatch[:10]:
        o, t = ours[i], theirs[i]
        print('  op %d: ours %s %d bits %X; capture %s %d bits %X' % (
            i, o['kind'], len(o['tdi']), jd.value(o['tdi']), t['kind'], len(t['tdi']), jd.value(t['tdi'])))
    ok = ok and not mismatch
    print('operations and bits the same: %s (%d differ)' % (not mismatch, len(mismatch)))

    # ---- Run-Test/Idle clocks before each
    if a.profile == 'standard':
        bad_idle = [i for i in range(n) if ours[i]['idle_before'] != theirs[i]['idle_before']]
        print('idle clocks the same: %s (%d differ)' % (not bad_idle, len(bad_idle)))
    else:
        bad_idle = [i for i in range(1, n) if ours[i]['idle_before'] < theirs[i]['idle_before']]
        print('idle clocks at least the capture\'s: %s (%d fewer)' % (not bad_idle, len(bad_idle)))
    for i in bad_idle[:10]:
        print('  op %d %s: ours %d, capture %d' % (i, kind(theirs[i]), ours[i]['idle_before'], theirs[i]['idle_before']))
    ok = ok and not bad_idle

    # ---- waits: from an operation's Update to the TAP leaving Run-Test/Idle for the next
    def waits_ours():
        out = [0.0]
        for i in range(1, n):
            p, o = ours[i - 1], ours[i]
            update = times[p['clock'] + len(p['tdi']) + 1]
            leave = times[o['clock'] - leave_offset(o)]
            out.append((leave - update) / BUS_HZ)
        return out

    def waits_theirs():
        out = [0.0]
        for i in range(1, n):
            p, o = theirs[i - 1], theirs[i]
            update = p['time'] + (len(p['tdi']) + 1) * CAPTURE_PERIOD
            leave = o['time'] - leave_offset(o) * CAPTURE_PERIOD
            out.append((leave - update) / hz)
        return out

    wo = waits_ours()
    wt = waits_theirs()
    # which operations are the flash's data words: under EF-Program, after the address
    word = [False] * n
    in_force = None
    count = 0
    for i in range(n):
        if theirs[i]['kind'] == 'IR':
            in_force = jd.value(theirs[i]['tdi'])
            count = 0
        else:
            word[i] = in_force == EF_PROGRAM and count > 0
            count += 1
    floor = {}
    for i in range(1, n):
        k = (kind(theirs[i - 1]), kind(theirs[i]), word[i - 1])
        floor[k] = min(floor.get(k, 1e9), wt[i])
    short = []
    word_waits = []
    for i in range(1, n):
        k = (kind(theirs[i - 1]), kind(theirs[i]), word[i - 1])
        # 5 %: the capture's waits are worked out from its operations' start times and a
        # nominal clock period, and the cable's period varies by a sample or so
        need = floor[k] * 0.95
        # a kind of step the capture only has with a pause in it (TCK stopped, not a
        # clocked wait): the part of the pause that --pauses asks for, 0.9 ms at least
        if floor[k] > 5e-3 and theirs[i]['idle_before'] < 1000:
            need = max(need * a.pauses / 100.0, 0.9e-3)
        if word[i - 1]:
            word_waits.append(wo[i])
            if a.profile == 'turbo':
                need = TURBO_WORD_WAIT
        if wo[i] < need:
            short.append((i, k, wo[i], need))
    for i, k, w, need in short[:10]:
        print('  before op %d %s: ours %.2f us, needed %.2f us' % (i, k, w * 1e6, need * 1e6))
    ok = ok and not short
    print('every wait at least the Programmer\'s shortest of its kind%s: %s (%d shorter; %d kinds)' % (
        ' (after a flash word: 13 us)' if a.profile == 'turbo' else '', not short, len(short), len(floor)))
    word_floor = min(v for k, v in floor.items() if k[2])
    print('after a flash word: ours %.2f .. %.2f us; the Programmer\'s shortest %.2f us' % (
        min(word_waits) * 1e6, max(word_waits) * 1e6, word_floor * 1e6))

    # ---- the capture's long steps (over 5 ms: the erases, the pauses after them) one for one
    so = np.array([o['time'] / BUS_HZ for o in ours[:n]])
    st = np.array([o['time'] / hz for o in theirs[:n]])
    do = np.diff(so)
    dt = np.diff(st)
    # Two kinds: waits the cable clocked through in Run-Test/Idle (the SRAM and flash
    # erases), which stay whole, and its pauses with TCK stopped, of which --pauses says
    # how much is kept (1 ms each at least)
    long_waits = [i for i in range(n - 1) if dt[i] > 5e-3]
    clocked = [i for i in long_waits if theirs[i + 1]['idle_before'] >= 1000]
    paused = [i for i in long_waits if theirs[i + 1]['idle_before'] < 1000]
    print('the capture\'s clocked waits over 5 ms: %d; ours / theirs: %s' % (
        len(clocked), ' '.join('%.2f' % (do[i] / dt[i]) for i in clocked)))
    print('its pauses over 5 ms: %d, %s ms; ours (%d %% asked): %s ms' % (
        len(paused), ' '.join('%.0f' % (dt[i] * 1e3) for i in paused), a.pauses,
        ' '.join('%.1f' % (do[i] * 1e3) for i in paused)))
    ok = ok and all(do[i] >= dt[i] for i in clocked)
    ok = ok and all(do[i] >= max(dt[i] * a.pauses / 100.0, 1e-3) for i in paused)

    # ---- standard: each whole step (one start to the next) at least the Programmer's shortest
    if a.profile == 'standard':
        shortest = {}
        for i in range(n - 1):
            k = (kind(theirs[i]), kind(theirs[i + 1]))
            shortest[k] = min(shortest.get(k, 1e9), dt[i])
        slow = [i for i in range(n - 1) if do[i] < shortest[(kind(theirs[i]), kind(theirs[i + 1]))] * 0.98]
        for i in slow[:10]:
            k = (kind(theirs[i]), kind(theirs[i + 1]))
            print('  after op %d %s: ours %.4f ms, the capture\'s shortest %.4f ms' % (i, k, do[i] * 1e3, shortest[k] * 1e3))
        ok = ok and not slow
        print('every step at least as long as the capture\'s shortest of its kind: %s (%d shorter)' % (
            not slow, len(slow)))

    # ---- X-pages: ConfigEnable's start to the start of the Noop after Config Disable
    def pages(lst, rate):
        out = []
        for i, o in enumerate(lst):
            if o['kind'] == 'IR' and jd.value(o['tdi']) == EF_PROGRAM and i + 67 < len(lst):
                out.append((lst[i + 67]['time'] - lst[i - 1]['time']) / rate)
        return np.array(out)
    po = pages(ours, BUS_HZ)
    pt = pages(theirs, hz)
    print('X-pages: ours %d, %.3f .. %.3f ms; the capture\'s %d, %.3f .. %.3f ms' % (
        len(po), po.min() * 1e3, po.max() * 1e3, len(pt), pt.min() * 1e3, pt.max() * 1e3))
    ok = ok and len(po) == len(pt)
    period = np.diff(times[:200000])
    print('TCK: %.2f MHz while a line is drawn; the whole stream %.2f s (the capture: %.2f s)' % (
        BUS_HZ / np.min(period) / 1e6, (times[-1] - times[0]) / BUS_HZ, (theirs[-1]['time'] - theirs[0]['time']) / hz))
    print('RESULT:', 'PASS' if ok else 'FAIL')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
