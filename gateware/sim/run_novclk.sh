#!/bin/sh
# M6c: lcd_top without VClock at power-on (+NOVCLK): OSC raster, OSD on Status
# after the 10 s timer (shortened in SIM), then VClock -> PLL, video.
cd "$(dirname "$0")/.."
. sim/pkgs.sh
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
GOWIN_PRIM=${GOWIN_PRIM:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/simlib/gw1n/prim_sim.v}
PYTHON=${PYTHON:-py -3}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work/novclk
mkdir -p $W
$PYTHON sim/gen/script_from_records.py captures/2026-11-13_240pts_gauntlet_ntsc_pal.csv --index 470 \
    --before 2 --after 30 $W/p480 > /dev/null
$PYTHON tools/osd_gen.py > /dev/null || exit 1
rm -f $W/tb.vvp
iverilog -g2012 -o $W/tb.vvp -s tb_top -I src/output -I src/osd -I src/osd/gen -I src/config/main sim/tb/tb_top.sv sim/tb/vi_script_gen.sv "$GOWIN_PRIM" \
    $PKGS src/top/lcd_top.sv src/top/lcd_clock.sv src/frontend/vi_input_capture.sv src/frontend/gc_decoder.sv \
    src/frontend/in_timing.sv src/linestore/line_store.sv src/output/udiv.sv src/output/out_ctrl.sv src/output/report_crossing.sv src/output/window_policy.sv src/output/frame_timing.sv src/output/lcd_raster.sv src/output/line_mapper.sv \
    src/common/sync_level.sv src/common/sync_level_clr.sv src/common/sync_toggle.sv \
    src/top/vclk_watchdog.sv src/top/key_button.sv src/top/settings_boot.sv src/top/panel_select.sv src/top/pll_reset_ctrl.sv src/top/clock_source.sv \
    src/top/lcd_pins.sv src/output/raster_position.sv src/output/test_pattern.sv src/common/toggle_on_pulse.sv src/common/sync_event.sv \
    src/output/scaler.sv src/video/colour_ctl.sv src/video/colour_adj.sv src/output/lcd_spi_init.sv src/output/backlight_pwm.sv \
    src/osd/osd_render.sv src/osd/osd_memory.sv src/osd/osd_compositor.sv src/osd/osd_draw.sv src/osd/osd_text.sv src/osd/osd_bar.sv src/osd/osd_logo.sv src/osd/osd_fill.sv src/osd/osd_menu.sv src/osd/osd_settings.sv src/osd/osd_demo.sv src/osd/osd_status.sv src/osd/status_values.sv src/osd/status_format.sv src/osd/status_number.sv src/osd/osd_selftest.sv src/osd/settings_flash.sv src/osd/flash_read.sv src/osd/flash_erase.sv src/osd/flash_program.sv src/ctrl/gc_joybus.sv src/ctrl/gc_events.sv 2>&1 | grep -v -i timescale | grep -v "sorry: constant selects"
[ -f $W/tb.vvp ] || { echo "RESULT: FAIL (the bench does not compile)"; exit 1; }
vvp -n $W/tb.vvp +SCRIPT=$W/p480.txt +NOVCLK > $W/novclk.log 2>&1
$PYTHON - $W/novclk.log <<'PY'
import sys
log = open(sys.argv[1]).read().splitlines()
def kv(l):
    w = l.split(); return {w[i]: w[i + 1] for i in range(1, len(w) - 1)}
nov = [kv(l) for l in log if l.startswith('NOV ')]
nov2 = [kv(l) for l in log if l.startswith('NOV2 ')]
end = [l for l in log if l.startswith('END')]
src = [l for l in log if l.startswith('SRC')]
frm = [kv(l) for l in log if l.startswith('PFRM')]
ok = bool(nov and nov2 and end)
if ok:
    a, b = nov[0], nov2[0]
    # OSC raster: full 480-line frames with 864-clock lines before VClock
    osc_frames = [f for f in frm if f['llen'] == '864-864' and f['lines'] == '480']
    pll_frames = [f for f in frm if f['showing'] == '1' and f['lines'] == '480' and f['width'] == '640-640']
    checks = {
        'on OSC without VClock': a['src_osc'] == '1',
        'OSC frames (480 lines, 864 clocks)': len(osc_frames) >= 3,
        'OSD opened on Status': a['open'] == '1' and a['page'] == '1',
        'status not valid (unknown)': a['valid'] == '0',
        'self-test VCLK X': a['tests'][0] == '0',
        'panel init done (386 words, A2 0C 06 14 14)': a['spi_words'] == '386' and a['p1regs'] == 'a20c061414',
        'back on the PLL': b['src_osc'] == '0',
        'video shown': b['showing'] == '1' and len(pll_frames) >= 2,
        'menu still open on Status, valid': b['open'] == '1' and b['page'] == '1' and b['valid'] == '1',
        'no early edges / underruns / OSD overrun': end[0].split()[2] == '0' and end[0].split()[4] == '0' and end[0].split()[6] == '0',
    }
    for k, v in checks.items():
        print('%-45s %s' % (k, 'ok' if v else 'FAIL'))
    print(' '.join(src))
    ok = all(checks.values())
print('RESULT:', 'PASS' if ok else 'FAIL')
sys.exit(0 if ok else 1)
PY
