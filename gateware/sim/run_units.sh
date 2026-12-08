#!/bin/sh
# The small unit benches, each a few seconds:
#   gc           gc_joybus and gc_events against console and controller models
#   flash        settings_flash with Gowin's model of the user flash
#   line_store   lines that begin or end on half a chroma pair
#   colour_adj   colour_adj against its formulas (sim/colour_adj_check.py)
#
#   sim/run_units.sh              all four
#   sim/run_units.sh gc flash     some
#
# Tools: EDA_BIN (OSS CAD Suite's bin), GOWIN_PRIM (Gowin's primitive models), PYTHON
cd "$(dirname "$0")/.." || exit 1
. sim/pkgs.sh
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
GOWIN_PRIM=${GOWIN_PRIM:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/simlib/gw1n/prim_sim.v}
PYTHON=${PYTHON:-py -3}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work/units
mkdir -p $W sim/work/cadj
UNITS="${*:-gc flash line_store colour_adj}"

# the files each bench needs besides its own
files_of() {
    case $1 in
        gc)         echo "src/ctrl/gc_joybus.sv src/ctrl/gc_events.sv src/common/sync_level.sv" ;;
        flash)      echo "src/osd/settings_flash.sv src/osd/flash_read.sv src/osd/flash_erase.sv
                          src/osd/flash_program.sv $GOWIN_PRIM" ;;
        line_store) echo "src/linestore/line_store.sv" ;;
        colour_adj) echo "src/video/colour_adj.sv" ;;
    esac
}

fail=0
for u in $UNITS; do
    f=$(files_of $u)
    [ -n "$f" ] || { echo "$u: not a unit bench"; fail=1; continue; }
    if ! iverilog -g2012 -o $W/tb_$u.vvp -s tb_$u -I src/osd -I src/osd/gen $PKGS sim/tb/tb_$u.sv $f \
            > $W/tb_$u.compile 2>&1; then
        echo "$u: does not compile"
        grep -v -i timescale $W/tb_$u.compile | grep -v "sorry: constant selects" | head
        fail=1
        continue
    fi
    vvp -n $W/tb_$u.vvp > $W/tb_$u.log 2>&1
    if [ $u = colour_adj ]; then
        # the bench writes its vectors to a file; the script recomputes them
        result=$($PYTHON sim/colour_adj_check.py sim/work/cadj/out.txt | tail -2 | tr '\n' ' ')
    else
        result=$(grep "RESULT" $W/tb_$u.log | tail -1)
    fi
    echo "$u: $result"
    case "$result" in *"RESULT: PASS"*) ;; *) fail=1; grep "ERROR" $W/tb_$u.log | head -5 ;; esac
done
[ $fail -eq 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $fail
