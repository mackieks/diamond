#!/bin/sh
# The JTAGSEL_N test build's LEDs (src/probe/jtagsel_test_top.sv):
# the blink, and LED_75 on a change of TCK, TMS or TDI. About 50 million clocks.
cd "$(dirname "$0")/.."
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
GOWIN_PRIM=${GOWIN_PRIM:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/simlib/gw1n/prim_sim.v}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work/jtagsel
mkdir -p $W
rm -f $W/tb.vvp
iverilog -g2012 -o $W/tb.vvp -s tb_jtagsel_test sim/tb/tb_jtagsel_test.sv "$GOWIN_PRIM" \
    src/probe/jtagsel_test_top.sv src/common/sync_level.sv 2>&1 | grep -v -i timescale
[ -f $W/tb.vvp ] || { echo "RESULT: FAIL (the bench does not compile)"; exit 1; }
vvp -n $W/tb.vvp > $W/run.log 2>&1
grep -E "^(ERROR|LED_75|END|RESULT)" $W/run.log
grep -q "^RESULT: PASS" $W/run.log
