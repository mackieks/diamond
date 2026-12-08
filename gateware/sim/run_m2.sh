#!/bin/sh
# M2: replay windows of the hardware captures (captures/*.csv) through
# gc_decoder -> in_timing -> line_store (sim/tb/tb_m2.sv) and check
#  - every in_timing field report against the captured record (timing,
#    window, the flags the field really had) and against a reference model
#    of the classification (blank / interlaced / stable),
#  - every stored line, read back on the LCD clock, against the pattern.
#   sim/run_m2.sh              all scenarios
#   sim/run_m2.sh NAME         one scenario
#   CHECK_ONLY=1 sim/run_m2.sh re-check the existing logs without simulating
set -e
cd "$(dirname "$0")/.."
. sim/pkgs.sh
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
PYTHON=${PYTHON:-py -3}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work/m2
mkdir -p $W

G=captures/2026-11-13_240pts_gauntlet_ntsc_pal.csv
L=captures/2026-11-13_gameload_flightrec.csv
C=captures/2026-11-13_rogueleader_cinematics_flightrec.csv
# name capture time(s) before after
SCEN="
240p_to_480i     $G 1.40 4 8
480i_to_288p     $G 3.27 4 8
288p_to_576i     $G 5.51 4 8
576i_to_480p     $G 7.35 4 8
480p_to_576p     $G 10.14 4 8
576p_to_240p     $G 12.60 4 8
ed_phase_shift   $L 19.36 4 24
ed_480p_to_480i  $L 42.24 4 8
rl_width_flip    $C 29.83 4 6
rl_cine_entry    $C 49.51 4 6
rl_cine_exit     $C 52.50 4 6
"

iverilog -g2012 -o $W/tb_m2.vvp -s tb_m2 $PKGS sim/tb/tb_m2.sv sim/tb/vi_script_gen.sv \
    src/frontend/gc_decoder.sv src/frontend/in_timing.sv src/linestore/line_store.sv \
    > $W/iverilog.log 2>&1 || { cat $W/iverilog.log; exit 1; }

fail=0
echo "$SCEN" | while read name cap at before after; do
    [ -z "$name" ] && continue
    [ -n "$1" ] && [ "$1" != "$name" ] && continue
    if [ -z "$CHECK_ONLY" ]; then
        $PYTHON sim/gen/script_from_records.py $cap --at $at --before $before --after $after $W/$name > /dev/null
        vvp -n $W/tb_m2.vvp +SCRIPT=$W/$name.txt > $W/$name.log
    fi
    $PYTHON - $W/$name.json $W/$name.log $name <<'PY' || echo FAIL > $W/$name.fail
import json, sys
exp = json.load(open(sys.argv[1]))['records']
log = open(sys.argv[2]).read().splitlines()
F = ['lines', 'llen', 'mixed', 'vsofs', 'vs_mid', 'first', 'act', 'dst', 'dew', 'k30', 'prog', 'pal', 'fbit',
     'cad', 'blank', 'interlaced', 'stable', 'fld']
got = [dict(zip(F, map(int, l.split()[1:]))) for l in log if l.startswith('FLD ')]
lines = [l for l in log if l.startswith('LINE')]
errs = [l for l in log if l.startswith('ERROR')]

# reference classification (same rules as in_timing.sv)
def mid(ofs, ln):
    return ln // 4 < ofs < ln - ln // 4
ref, keys, prev_mid, scnt = [], [], False, 0      # the lead-in field's VSync is at a line start
for e in exp:
    vm = mid(e['vsofs'], e['lmax'])
    k30 = e['lmax'] < 2600
    key = (e['lmax'], e['lines'], vm, k30, e['flags_real'] & 1, (e['flags_real'] >> 1) & 1)
    mixed = e['lmin'] != e['lmax']
    plaus = (500 <= e['lines'] <= 650 and 1700 <= e['lmax'] <= 1740) if k30 else             (250 <= e['lines'] <= 330 and 3400 <= e['lmax'] <= 3480)
    ok2 = len(keys) >= 2 and keys[-2] == key and not mixed and plaus
    scnt = scnt + 1 if ok2 else 0
    ref.append(dict(blank=int(e['act'] == 0), interlaced=int(not (e['flags_real'] & 1) and vm != prev_mid),
                    stable=int(scnt >= 4)))
    keys.append(key); prev_mid = vm

# reports in order: start-up reports (the decoder's reset flag byte reads as VSync), the one
# closing the 2-line lead-in (labelled with the first record's field number), then one per record
k = next((n for n, g in enumerate(got) if g['fld'] == exp[0]['index'] % 256 and g['lines'] <= 3), None)
start = None if k is None else k + 1
bad = []
if start is None:
    bad.append('no report for the first record')
else:
    for n, e in enumerate(exp):
        if start + n >= len(got):
            bad.append('missing report for record %d' % e['index']); break
        g = got[start + n]
        mixed = e['lmin'] != e['lmax']
        want = dict(lines=e['lines'], act=e['act'], first=e['first'])
        if not mixed:
            want.update(llen=e['lmax'], dst=e['dst'] if e['act'] else 1023, dew=e['dew'],
                        k30=int(e['lmax'] < 2600), prog=e['flags_real'] & 1, pal=(e['flags_real'] >> 1) & 1,
                        fbit=(e['flags_real'] >> 2) & 1, mixed=0)
            want.update(ref[n])
        diff = {k: (g[k], v) for k, v in want.items() if g[k] != v}
        cpp = 4 if e['lmax'] > 2600 else 2
        if not mixed and abs(g['vsofs'] - e['vsofs']) > cpp:
            diff['vsofs'] = (g['vsofs'], e['vsofs'])
        if diff:
            bad.append('record %d (%s): %s' % (e['index'], 'mixed' if mixed else 'steady',
                       ', '.join('%s got %s want %s' % (k, a, b) for k, (a, b) in diff.items())))
summ = [l for l in log if l.startswith('LINES')]
nline = int(summ[0].split()[1]) if summ else 0
perr = int(summ[0].split()[3]) if summ else -1
ok = not bad and not errs and perr == 0 and nline > 0
print('%-16s %2d fields checked, %5d lines read back, %s' % (sys.argv[3], len(exp), nline, 'ok' if ok else 'FAIL'))
for b in bad[:12]:
    print('    ' + b)
for l in (errs + lines)[:6]:
    print('    ' + l)
sys.exit(0 if ok else 1)
PY
done
if ls $W/*.fail > /dev/null 2>&1; then rm -f $W/*.fail; echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
