#!/bin/sh
# gc_decoder.sv vs the GCVideo VHDL decoder, cycle by cycle (see
# sim/tb/tb_decoder_equiv.sv).
#
#   sim/run_decoder_equiv.sh [case ...]
#   cases: 480p 240p capture random   (default: all)
#     capture needs CAPTURE=path/to/normal.dsl (default ../normal.dsl)
#
# Tools (override with environment variables):
#   EDA_BIN  OSS CAD Suite bin dir (iverilog, vvp)  default ~/eda/oss-cad-suite/bin
#   GHDL     GHDL executable                        default ~/eda/ghdl/bin/ghdl.exe
#   PYTHON   python 3 with numpy                    default "py -3"
set -e
cd "$(dirname "$0")/.."
ROOT=$(pwd)
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
GHDL=${GHDL:-$HOME/eda/ghdl/bin/ghdl.exe}
PYTHON=${PYTHON:-py -3}
CAPTURE=${CAPTURE:-$ROOT/../normal.dsl}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work
mkdir -p $W
[ $# -gt 0 ] || set -- 480p 240p capture random

# ---- reference: GCVideo VHDL front end, line doubler disabled -> Verilog
REF=sim/ref/gcvideo
FE_SRC="$REF/video_defs.vhd $REF/component_defs.vhd $REF/gcdv_decoder.vhd $REF/Linedoubler.vhd $REF/gc_frontend.vhd"
NET=$W/gc_frontend_noLD.v
if [ ! -f $NET ] || [ -n "$(find $FE_SRC -newer $NET)" ]; then
    echo "== GHDL: gc_frontend (EnableLinedoubler=false) -> Verilog"
    (cd $W && "$GHDL" --synth --std=08 --out=verilog -gEnableLinedoubler=false \
        $(for f in $FE_SRC; do printf '../../%s ' "$f"; done) -e gc_frontend > gc_frontend_noLD.v 2> ghdl_noLD.log) \
        || { cat $W/ghdl_noLD.log; exit 1; }
    sed -i 's/^module gc_frontend$/module gc_frontend #(parameter EnableLinedoubler = 0)/' $NET
    (cd sim/gen && $PYTHON zero_init.py "$ROOT/$NET")
fi

echo "== iverilog"
iverilog -g2012 -o $W/tb_decoder_equiv.vvp -s tb_decoder_equiv \
    sim/tb/tb_decoder_equiv.sv src/frontend/gc_decoder.sv $NET 2> $W/iverilog_equiv.log \
    || { grep -v -i timescale $W/iverilog_equiv.log | grep -v "sorry: constant selects"; exit 1; }

fail=0
for c in "$@"; do
    echo "== $c"
    case $c in
        random)
            args="+random=400000" ;;
        capture)
            if [ ! -f $W/capture_bytes.npy ] || [ "$CAPTURE" -nt $W/capture_bytes.npy ]; then
                (cd sim/gen && $PYTHON dsl_decode.py "$CAPTURE" "$ROOT/$W/capture_bytes.npy")
            fi
            (cd sim/gen && $PYTHON make_stim.py --capture "$ROOT/$W/capture_bytes.npy" "$ROOT/$W/eq_$c" > /dev/null)
            args="+stim=$W/eq_$c.hex +len=$(wc -l < $W/eq_$c.hex | tr -d ' ')" ;;
        vi_*)
            (cd sim/gen && $PYTHON make_stim.py --vi $c "$ROOT/$W/eq_$c" > /dev/null)
            args="+stim=$W/eq_$c.hex +len=$(wc -l < $W/eq_$c.hex | tr -d ' ')" ;;
        *)
            (cd sim/gen && $PYTHON make_stim.py --mode $c "$ROOT/$W/eq_$c" > /dev/null)
            args="+stim=$W/eq_$c.hex +len=$(wc -l < $W/eq_$c.hex | tr -d ' ')" ;;
    esac
    vvp -n $W/tb_decoder_equiv.vvp $args | tee $W/equiv_$c.log | grep -v "^\s*$"
    grep -q "RESULT: PASS" $W/equiv_$c.log || fail=1
done
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "SOME FAILED"; exit 1; }
