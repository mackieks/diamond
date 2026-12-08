#!/bin/sh
# Simulate the GAO timing-record capture (src/probe/rec_capture_top.sv) on a
# scenario with mode changes, a VI dropout, a KEY press and a VClock stop,
# then decode the records (tools/rec_decode.py) and check the steady fields.
#
# Tools: EDA_BIN, GOWIN_PRIM (Gowin GW1N primitive models), PYTHON
set -e
cd "$(dirname "$0")/.."
ROOT=$(pwd)
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
GOWIN_PRIM=${GOWIN_PRIM:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/simlib/gw1n/prim_sim.v}
PYTHON=${PYTHON:-py -3}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work
mkdir -p $W

for m in 480p 240p; do
    (cd sim/gen && $PYTHON make_stim.py --mode $m "$ROOT/$W/rc_$m" > /dev/null)
done
echo "== iverilog"
iverilog -g2012 -o $W/tb_rec_capture.vvp -s tb_rec_capture src/probe/rec_pkg.sv sim/tb/tb_rec_capture.sv \
    "$GOWIN_PRIM" src/probe/rec_capture_top.sv src/probe/rec_blackbox.sv src/probe/vi_field_stats.sv \
    src/common/sync_toggle.sv src/common/sync_level.sv src/frontend/vi_input_capture.sv \
    src/frontend/gc_decoder.sv 2> $W/iverilog_rc.log \
    || { grep -v -i timescale $W/iverilog_rc.log | grep -v "sorry: constant selects"; exit 1; }
echo "== vvp"
vvp -n $W/tb_rec_capture.vvp +s480=$W/rc_480p.hex +l480=$(wc -l < $W/rc_480p.hex | tr -d ' ') \
    +s240=$W/rc_240p.hex +l240=$(wc -l < $W/rc_240p.hex | tr -d ' ') +GAO_LAT=${GAO_LAT:-0} > $W/rec_capture.log
grep '^GAO ' $W/rec_capture.log > $W/rec_capture.log.gao || true
grep -v '^GAO ' $W/rec_capture.log > $W/rec_capture.raw && mv $W/rec_capture.raw $W/rec_capture.log
echo "== records (raw)"
$PYTHON tools/rec_decode.py $W/rec_capture.log
echo "== black-box replay"
$PYTHON tools/rec_decode.py --raw $W/rec_capture.log.gao
echo "== check"
$PYTHON - "$W/rec_capture.log" <<'EOF'
import sys
sys.path.insert(0, 'tools')
import rec_decode as rd
recs = rd.load(sys.argv[1])
seg, errors, seen = None, 0, {}
# steady-state expectations (sim/gen/vibus.py: 480p 858x525, 240p 858x263 at 15 kHz)
want = {'480p': dict(lines=525, act=480, lmin=1716, lmax=1716, fper=525 * 1716, dew=720, k30=8),
        '240p': dict(lines=263, act=240, lmin=3432, lmax=3432, fper=263 * 3432, dew=720, k30=0)}
types = [r.get('type') for r in recs if 'mark' not in r]
for r in recs:
    if 'mark' in r:
        seg = r['mark'].split()[0]; n = 0; continue
    if r['type'] != 0 or seg not in want:
        continue
    n += 1
    if n < 3:          # the first VSync after a change closes a partial interval, and the
        continue       # next interval holds the restart line (decoder re-syncs its 15/30 kHz detect)
    w = want[seg]
    got = dict(lines=r['lines'], act=r['act'], lmin=r['lmin'], lmax=r['lmax'], fper=r['fper'], dew=r['dew'],
               k30=r['flags'] & 8)
    if got != w:
        errors += 1
        print('MISMATCH in', seg, got, 'want', w)
    seen[seg] = seen.get(seg, 0) + 1
ok = errors == 0 and seen.get('480p', 0) >= 2 and seen.get('240p', 0) >= 1 and 1 in types and 2 in types
dead = [r for r in recs if 'mark' not in r and r['type'] == 1 and not r['flags'] & 128]
ok = ok and len(dead) > 0
# black box: the replayed ring, expanded, must equal the raw records (except dt / KEY-held)
log = open(sys.argv[1]).read()
errs = [l for l in log.splitlines() if l.startswith('ERROR')]
for l in errs:
    print(l)
raw = [r for r in recs if 'mark' not in r]
rep = rd.load(sys.argv[1] + '.gao')
reals = [r for r in rep if 'mark' not in r]
marks = [r['mark'] for r in rep if 'mark' in r]
def same(a, b):
    return all(a[f] == b[f] for f in rd.FIELDS if f not in ('dt', 'flags')) and (a['flags'] & ~64) == (b['flags'] & ~64)
j0 = next((j for j, r in enumerate(raw) if reals and same(r, reals[0])), None)
bb_ok = (j0 is not None and len(reals) >= 6 and j0 + len(reals) <= len(raw)
         and all(same(raw[j0 + n], x) for n, x in enumerate(reals))
         and any(m.startswith('TRIGGER') for m in marks) and any(m.startswith('END') for m in marks))
trig_at = next((n for n, r in enumerate(rep) if 'mark' in r and r['mark'].startswith('TRIGGER')), None)
trig_rec = rep[trig_at + 1] if trig_at is not None else None
bb_ok = bb_ok and trig_rec is not None and trig_rec['type'] == 1      # the VI-off timeout
print('black box: %d records replayed (%d synthesised from runs), raw %s..%s, trigger on type %s, marks %s'
      % (len(reals), sum(1 for r in reals if r.get('synth')), j0, None if j0 is None else j0 + len(reals) - 1,
         trig_rec and trig_rec['type'], marks))
ok = ok and bb_ok and not errs
print('steady VSync records checked:', seen, '| timeouts:', types.count(1), '(VClock dead: %d)' % len(dead),
      '| KEY markers:', types.count(2))
print('RESULT:', 'PASS' if ok else 'FAIL')
sys.exit(0 if ok else 1)
EOF
