#!/bin/sh
# The frame-buffer capture build (src/probe/xfb_capture_top.sv) against its bench:
# sim/tb/tb_xfb_capture.sv. Prints the bench's checks and RESULT: PASS / FAIL.
# VVP_ARGS=+GAOLOG also prints the GAO samples of the first read (for tools/xfb_decode.py).
cd "$(dirname "$0")/.." || exit 1
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
GOWIN_PRIM=${GOWIN_PRIM:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/simlib/gw1n/prim_sim.v}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work
mkdir -p $W
rm -f $W/tb_xfb_capture.vvp
iverilog -g2012 -o $W/tb_xfb_capture.vvp -s tb_xfb_capture sim/tb/tb_xfb_capture.sv "$GOWIN_PRIM" \
    src/probe/xfb_capture_top.sv src/probe/joybus_sniff.sv src/common/sync_toggle.sv \
    src/common/sync_level.sv src/frontend/vi_input_capture.sv src/frontend/gc_decoder.sv \
    2>&1 | grep -v -i timescale | grep -v "sorry: constant selects"
[ -f $W/tb_xfb_capture.vvp ] || { echo "RESULT: FAIL (the bench does not compile)"; exit 1; }
vvp -n $W/tb_xfb_capture.vvp $VVP_ARGS | grep -v "VCD info"
