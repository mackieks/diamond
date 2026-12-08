#!/bin/sh
# Build the LCD design.
#   scripts/build_lcd.sh            -> build_lcd/impl/pnr/lcd.fs                (the design)
#   scripts/build_lcd.sh crop       -> build_lcd_crop/impl/pnr/lcd_crop.fs       (PAL crop mode)
#   scripts/build_lcd.sh testpat    -> build_lcd_testpat/impl/pnr/lcd_testpat.fs (internal test pattern)
#   scripts/build_lcd.sh osddemo    -> build_lcd_osddemo/impl/pnr/lcd_osddemo.fs (OSD driven by the demo script)
#   scripts/build_lcd.sh probe      -> probe_lcd/impl/pnr/lcd_probe.fs           (GAO probe; open
#                                      probe_lcd/lcd_probe.gprj for the Analyzer Oscilloscope)
cd "$(dirname "$0")/.." || exit 1
V="${1:-main}"
GW_SH="${GW_SH:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/bin/gw_sh.exe}"
case "$V" in
    main)    D=build_lcd;          N=lcd ;;
    crop)    D=build_lcd_crop;     N=lcd_crop ;;
    testpat) D=build_lcd_testpat;  N=lcd_testpat ;;
    osddemo) D=build_lcd_osddemo;  N=lcd_osddemo ;;
    probe)   D=probe_lcd;          N=lcd_probe; py -3 scripts/make_lcd_probe_rao.py > /dev/null || exit 1 ;;
    *) echo "unknown variant $V"; exit 1 ;;
esac
# OSD content (font-derived, git-ignored): src/osd/gen
DEMO=""; [ "$V" = osddemo ] && DEMO=--demo
py -3 tools/osd_gen.py $DEMO || { echo "osd_gen failed"; exit 1; }
mkdir -p $D
cd $D || exit 1
rm -f impl/pnr/$N.fs impl/pnr/ao_0.fs
LCD_VARIANT=$V "$GW_SH" ../scripts/build_lcd.tcl > ../$D.log 2>&1
# with GAO the bitstream is written as ao_0.fs
[ -f impl/pnr/ao_0.fs ] && cp impl/pnr/ao_0.fs impl/pnr/$N.fs
if [ -f impl/pnr/$N.fs ]; then
    echo "$D/impl/pnr/$N.fs"
else
    echo "build failed, see $D.log"; grep '^ERROR' ../$D.log | head; exit 1
fi
