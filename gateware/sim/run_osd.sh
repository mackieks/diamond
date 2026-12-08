#!/bin/sh
# OSD unit test: menu + status formatter + renderer on a synthetic raster,
# frames compared with the reference renderer (tools/osd_gen.py).
cd "$(dirname "$0")/.."
. sim/pkgs.sh
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
PYTHON=${PYTHON:-py -3}
$PYTHON tools/osd_gen.py > /dev/null || exit 1
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work/osd
mkdir -p $W
rm -f $W/tb_osd.vvp
iverilog -g2012 -o $W/tb_osd.vvp -s tb_osd -I src/osd -I src/osd/gen $PKGS sim/tb/tb_osd.sv src/output/udiv.sv \
    src/osd/osd_render.sv src/osd/osd_memory.sv src/osd/osd_compositor.sv src/osd/osd_draw.sv src/osd/osd_text.sv src/osd/osd_bar.sv src/osd/osd_logo.sv src/osd/osd_fill.sv src/osd/osd_menu.sv src/osd/osd_settings.sv src/osd/osd_demo.sv src/osd/osd_status.sv src/osd/status_values.sv src/osd/status_format.sv src/osd/status_number.sv src/common/sync_toggle.sv 2>&1 | grep -v -i timescale | grep -v "sorry: constant selects"
[ -f $W/tb_osd.vvp ] || { echo "RESULT: FAIL (the bench does not compile)"; exit 1; }
vvp -n $W/tb_osd.vvp > $W/osd.log 2>&1
tail -2 $W/osd.log
$PYTHON sim/osd_check.py $W/frames.txt
