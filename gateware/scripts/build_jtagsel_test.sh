#!/bin/sh
# Builds the two JTAGSEL_N tests:
#   probe_jtagsel/impl/pnr/jtagsel_test.fs        the JTAG pins as I/O; a button on pin 4
#   probe_jtagsel_self/impl/pnr/jtagsel_self.fs   and pin 4 driven by the design (KEY)
cd "$(dirname "$0")/.." || exit 1
GW_SH="${1:-${GW_SH:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/bin/gw_sh.exe}}"
status=0
for name in test self; do
    dir=probe_jtagsel
    [ $name = self ] && dir=probe_jtagsel_self
    mkdir -p $dir
    rm -f $dir/impl/pnr/jtagsel_$name.fs
    (cd $dir && "$GW_SH" ../scripts/build_jtagsel_$name.tcl > ../build_jtagsel_$name.log 2>&1)
    if [ -f $dir/impl/pnr/jtagsel_$name.fs ]; then
        echo "$dir/impl/pnr/jtagsel_$name.fs: $(grep -E 'JTAGAsRegularIO|CheckSum' $dir/impl/pnr/jtagsel_$name.fs | tr '\n' ' ')"
    else
        echo "jtagsel_$name: build failed, see build_jtagsel_$name.log"
        grep '^ERROR' build_jtagsel_$name.log | head
        status=1
    fi
done
exit $status
