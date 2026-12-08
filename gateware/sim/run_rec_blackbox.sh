#!/bin/sh
# Unit test of src/probe/rec_blackbox.sv (sim/tb/tb_rec_blackbox.sv): long random
# record streams (ring wrap, progressive / interlaced runs, timeouts, KEY
# markers); the replayed ring, expanded by tools/rec_decode.py, must equal the
# raw records it covers. Several seeds and GAO trigger latencies (<= LEAD).
set -e
cd "$(dirname "$0")/.."
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
PYTHON=${PYTHON:-py -3}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work
mkdir -p $W
rm -f $W/tb_rec_blackbox.vvp
iverilog -g2012 -o $W/tb_rec_blackbox.vvp -s tb_rec_blackbox src/probe/rec_pkg.sv \
    sim/tb/tb_rec_blackbox.sv src/probe/rec_blackbox.sv
[ -f $W/tb_rec_blackbox.vvp ] || { echo "RESULT: FAIL (the bench does not compile)"; exit 1; }
fail=0
for seed in 1 2 3 4 5 6 7 8; do
    for lat in 0 3 8; do
        vvp -n $W/tb_rec_blackbox.vvp +SEED=$seed +GAO_LAT=$lat > $W/bb.log
        grep '^GAO ' $W/bb.log > $W/bb.log.gao || true
        grep -v '^GAO ' $W/bb.log > $W/bb.raw
        $PYTHON - $W/bb.raw $W/bb.log.gao $seed $lat <<'PY' || fail=1
import sys
sys.path.insert(0, 'tools')
import rec_decode as rd
raw = [r for r in rd.load(sys.argv[1]) if 'mark' not in r]
rep = rd.load(sys.argv[2])
errs = [l for l in open(sys.argv[1]) if l.startswith('ERROR')]
reals = [r for r in rep if 'mark' not in r]
marks = [r['mark'] for r in rep if 'mark' in r]
def same(a, b):
    return all(a[f] == b[f] for f in rd.FIELDS if f not in ('dt', 'flags')) and (a['flags'] & ~0x44) == (b['flags'] & ~0x44)
# the replay starts at a stored entry; find it by seq + content (seq wraps at 64: try all)
j0 = None
for j in range(len(raw)):
    if j + len(reals) <= len(raw) and all(same(raw[j + n], x) for n, x in enumerate(reals)):
        j0 = j
        break
ok = (j0 is not None and not errs and any(m.startswith('TRIGGER') for m in marks)
      and any(m.startswith("END") for m in marks) and len(reals) > 48)
print('seed %s lat %s: %d raw, replay %d records (%d from runs) = raw[%s..], %s%s'
      % (sys.argv[3], sys.argv[4], len(raw), len(reals), sum(1 for r in reals if r.get('synth')), j0,
         'ok' if ok else 'FAIL', ''.join(' | ' + e.strip() for e in errs)))
sys.exit(0 if ok else 1)
PY
    done
done
[ $fail = 0 ] && echo "RESULT: PASS" || { echo "RESULT: FAIL"; exit 1; }
