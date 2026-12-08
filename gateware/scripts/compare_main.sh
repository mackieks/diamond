#!/bin/sh
# Is the main branch still this branch's main build? main is this design with the
# simulation and diagnostic hooks taken out and nothing else, so the two have to give
# the same bitstream.
#
#   scripts/compare_main.sh <main checkout>/gateware
#
# - the generated OSD files (src/osd/gen) have to be the same in both
# - this branch's main build (scripts/build_lcd.sh main) is compared with the main
#   checkout's project (diamond_lcd.gprj, built with gw_sh as the IDE's Run All does)
#
# Run it after carrying a change over to main, before committing there.
cd "$(dirname "$0")/.." || exit 1
MAIN=${1:?usage: scripts/compare_main.sh <main checkout>/gateware}
GW_SH="${GW_SH:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/bin/gw_sh.exe}"
[ -f "$MAIN/diamond_lcd.gprj" ] || { echo "$MAIN has no diamond_lcd.gprj"; exit 1; }

fail=0
sh scripts/build_lcd.sh main > /dev/null || { echo "this branch's main build failed (build_lcd.log)"; exit 1; }
for f in osd_defs.vh osd_glyph_rom.vh osd_layout_ram.vh; do
    if ! cmp -s src/osd/gen/$f "$MAIN/src/osd/gen/$f"; then
        echo "src/osd/gen/$f: main's is not this branch's"
        fail=1
    fi
done

rm -f "$MAIN/impl/pnr/diamond_lcd.fs"
printf 'open_project diamond_lcd.gprj\nrun all\n' > "$MAIN/impl/run_all.tcl"
(cd "$MAIN" && "$GW_SH" impl/run_all.tcl > impl/run_all.log 2>&1)
rm -f "$MAIN/impl/run_all.tcl"
[ -f "$MAIN/impl/pnr/diamond_lcd.fs" ] || { echo "main's project did not build ($MAIN/impl/run_all.log)"; exit 1; }

# the bitstreams without their header lines (file names and dates)
ours=$(grep -v '^//' build_lcd/impl/pnr/lcd.fs | md5sum | cut -c1-32)
theirs=$(grep -v '^//' "$MAIN/impl/pnr/diamond_lcd.fs" | md5sum | cut -c1-32)
if [ "$ours" = "$theirs" ]; then
    echo "bitstreams: the same ($ours)"
else
    echo "bitstreams: DIFFERENT (this branch $ours, main $theirs)"
    fail=1
fi
[ $fail -eq 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $fail
