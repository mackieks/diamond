#!/bin/sh
# Board top (src/top/lcd_top.sv, SIM = 1: behavioural OSC / PLL / ODDR, Gowin
# IODELAY / IDDR models) with a 480p capture window on the pins:
# quiet outputs until PLL lock + NV3052C init, the SPI init, frames as the
# panel samples them (falling DOTCLK edge), LEDs, panel types: KEY short
# -> 640 no SPI -> 800 (no init), the OSD Panel row browsed past 640 SPI (nothing
# sent), A -> 640 no SPI, A -> 640 SPI 180 (init, MADCTL 0x09), KEY held -> 640 SPI
# (init, 0x0A); KEY switches saved to flash.
cd "$(dirname "$0")/.."
. sim/pkgs.sh
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
GOWIN_PRIM=${GOWIN_PRIM:-/c/Gowin/Gowin_V1.9.12.04_x64/IDE/simlib/gw1n/prim_sim.v}
PYTHON=${PYTHON:-py -3}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work/top
mkdir -p $W
$PYTHON sim/gen/script_from_records.py captures/2026-11-13_240pts_gauntlet_ntsc_pal.csv --index 470 \
    --before 2 --after 50 $W/p480 > /dev/null
$PYTHON tools/osd_gen.py > /dev/null || exit 1
rm -f $W/tb_top.vvp
iverilog -g2012 -o $W/tb_top.vvp -s tb_top -I src/output -I src/osd -I src/osd/gen -I src/config/main sim/tb/tb_top.sv sim/tb/vi_script_gen.sv "$GOWIN_PRIM" \
    $PKGS src/top/lcd_top.sv src/top/lcd_clock.sv src/frontend/vi_input_capture.sv src/frontend/gc_decoder.sv \
    src/frontend/in_timing.sv src/linestore/line_store.sv src/output/udiv.sv src/output/out_ctrl.sv src/output/report_crossing.sv src/output/window_policy.sv src/output/frame_timing.sv src/output/lcd_raster.sv src/output/line_mapper.sv \
    src/common/sync_level.sv src/common/sync_level_clr.sv src/common/sync_toggle.sv \
    src/top/vclk_watchdog.sv src/top/key_button.sv src/top/settings_boot.sv src/top/panel_select.sv src/top/pll_reset_ctrl.sv src/top/clock_source.sv \
    src/top/lcd_pins.sv src/output/raster_position.sv src/output/test_pattern.sv src/common/toggle_on_pulse.sv src/common/sync_event.sv \
    src/output/scaler.sv src/video/colour_ctl.sv src/video/colour_adj.sv src/output/lcd_spi_init.sv src/output/backlight_pwm.sv src/osd/osd_render.sv src/osd/osd_memory.sv src/osd/osd_compositor.sv src/osd/osd_draw.sv src/osd/osd_text.sv src/osd/osd_bar.sv src/osd/osd_logo.sv src/osd/osd_fill.sv src/osd/osd_menu.sv src/osd/osd_settings.sv src/osd/osd_demo.sv src/osd/osd_status.sv src/osd/status_values.sv src/osd/status_format.sv src/osd/status_number.sv \
    src/osd/osd_selftest.sv src/osd/settings_flash.sv src/osd/flash_read.sv src/osd/flash_erase.sv src/osd/flash_program.sv src/ctrl/gc_joybus.sv src/ctrl/gc_events.sv 2>&1 | grep -v -i timescale | grep -v "sorry: constant selects"
[ -f $W/tb_top.vvp ] || { echo "RESULT: FAIL (the bench does not compile)"; exit 1; }
vvp -n $W/tb_top.vvp +SCRIPT=$W/p480.txt > $W/top.log 2>&1
$PYTHON - $W/top.log <<'PY'
import sys
log = open(sys.argv[1]).read().splitlines()
st = [l for l in log if l.startswith('STATE')]
end = [l for l in log if l.startswith('END')]
frm = [l.split() for l in log if l.startswith('PFRM')]
errs = [l for l in log if l.startswith('ERROR')]
def val(l, k):
    w = l.split(); return int(w[w.index(k) + 1])
def hx(l, k):
    w = l.split(); return w[w.index(k) + 1]
ok = len(st) == 7 and end and not errs
if ok:
    ws = [val(l, 'spi_words') for l in st]
    w0 = ws[0]
    early = int(end[0].split()[2]); und = int(end[0].split()[4]); saves = val(end[0], 'fl_saves')
    ok = w0 > 300 and ws == [w0, w0, w0, w0, w0, 2 * w0, 3 * w0] and early == 0 and und == 0 and saves == 3
    # MADCTL as received: plain 0x0A, turned 180 0x09
    ok = ok and [hx(st[i], 'r36') for i in (0, 5, 6)] == ['0a', '09', '0a']
    ok = ok and [(val(l, 'panel800'), val(l, 'pvar')) for l in st] ==         [(0, 0), (0, 1), (1, 0), (1, 0), (0, 1), (0, 2), (0, 0)]
    ok = ok and all(val(l, 'showing') == 1 for l in st)
    # NV3052C page-1 0x23..0x27 as received: DE mode, vendor porches (A2 0C 06 14 14)
    p1 = st[0].split()[st[0].split().index('p1regs') + 1]
    ok = ok and p1 == 'a20c061414'
    # full showing frames: 480 lines of 640 (or 800 on the 800 panel)
    # the frame in progress at a KEY switch spans the PLL stop (a line of 10k+ clocks) and is
    # reported after it, with the new panel type: it must be complete (480 DE lines of one
    # width - no cut frame for the panel), otherwise it is left out of the per-panel checks
    llmax = lambda f: int(f[f.index('llen') + 1].split('-')[1])
    sw = [f for f in frm if llmax(f) > 2000 and f[1] != 't=0']
    sw = [f for f in sw if int(f[1][2:]) > 140000000000]          # not the start-up frames
    ok = ok and len(sw) == 5 and all(f[3] == '480' and f[5].split('-')[0] == f[5].split('-')[1] for f in sw)
    frm = [f for f in frm if f not in sw]
    full = [(int(f[5].split('-')[0]), int(f[5].split('-')[1]), int(f[9])) for f in frm if f[3] == '480']
    widths = sorted(set((a, b, p) for a, b, p in full if a == b))
    ok = ok and (640, 640, 0) in widths and (800, 800, 1) in widths
    # raster geometry of the full frames at the pins: HS -> first pixel 180 (640) / 56 (800) DOTCLKs,
    # VS -> first DE line 23 HS edges (the panel runs in DE mode; the raster stays fixed)
    geo = sorted(set((f[9], f[15], f[17]) for f in frm if f[3] == '480'
                     and f[5].split('-')[0] == f[5].split('-')[1]))     # not the frame of a PLL switch
    ok = ok and all(g[1] == ('56-56' if g[0] == '1' else '180-180') and g[2] == '23' for g in geo)
    print('page-1 0x23-0x27 %s, MADCTL %s, SPI words %s, flash saves %d, early edges %d, underruns %d, full frames %s, geometry (panel800, hs2de, vs2de) %s'
          % (p1, [hx(st[i], 'r36') for i in (0, 5, 6)], ws, saves, early, und, widths, geo))
    print('KEY switch frames (complete, spanning the PLL stop): %s' % [(f[3], f[5]) for f in sw])
for e in errs: print(e)
print('RESULT:', 'PASS' if ok else 'FAIL')
sys.exit(0 if ok else 1)
PY
