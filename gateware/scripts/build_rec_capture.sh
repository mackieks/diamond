#!/bin/sh
# Build the GAO timing-record capture. Outputs: probe_rec/impl/pnr/rec_capture.fs
# (GAO's own copy: ao_0.fs) and src/probe/rec_capture.rao. Open
# probe_rec/rec_capture.gprj in the Gowin IDE for the Analyzer Oscilloscope.
cd "$(dirname "$0")/.." || exit 1
GW_SH="${1:-${GW_SH:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/bin/gw_sh.exe}}"
py -3 scripts/make_rec_rao.py > /dev/null || python3 scripts/make_rec_rao.py > /dev/null
cd probe_rec || exit 1
rm -f impl/pnr/ao_0.fs
"$GW_SH" ../scripts/build_rec_capture.tcl > ../build_rec_capture.log 2>&1
# with GAO enabled the bitstream is written as ao_0.fs
if [ -f impl/pnr/ao_0.fs ]; then
    rm -f impl/pnr/rec_capture.fs
    cp impl/pnr/ao_0.fs impl/pnr/rec_capture.fs
    echo "probe_rec/impl/pnr/rec_capture.fs"
else
    echo "build failed, see build_rec_capture.log"; grep '^ERROR' ../build_rec_capture.log | head; exit 1
fi
