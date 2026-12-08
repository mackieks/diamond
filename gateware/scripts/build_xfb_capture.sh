#!/bin/sh
# Builds the frame-buffer capture: probe_xfb/impl/pnr/xfb_capture.fs
cd "$(dirname "$0")/.." || exit 1
GW_SH="${1:-${GW_SH:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/bin/gw_sh.exe}}"
py -3 scripts/make_xfb_rao.py > /dev/null || python3 scripts/make_xfb_rao.py > /dev/null
mkdir -p probe_xfb
cd probe_xfb || exit 1
rm -f impl/pnr/ao_0.fs impl/pnr/xfb_capture.fs
"$GW_SH" ../scripts/build_xfb_capture.tcl > ../build_xfb_capture.log 2>&1
if [ -f impl/pnr/ao_0.fs ]; then
    cp impl/pnr/ao_0.fs impl/pnr/xfb_capture.fs
    echo "probe_xfb/impl/pnr/xfb_capture.fs"
else
    echo "build failed, see build_xfb_capture.log"; grep '^ERROR' ../build_xfb_capture.log | head; exit 1
fi
