#!/bin/sh
# Formal check that a clean-up didn't change a module: every register's next-state
# function and every output must equal those of the same module in another copy of the
# sources (yosys equiv_make / equiv_simple / equiv_induct), every register must be on the
# same clock (sim/equiv_clocks.py) and start with the same value (sim/equiv_init.py).
#
# Registers, ports and black boxes are matched by name. That covers edits that keep a
# module's registers: widths, expressions, constants, restructured always blocks, and
# logic moved into submodules (the module is flattened first). For a pass that renames
# or moves signals, RENAMES names a file of "module old new" lines: those names are
# changed in the gold copy first, by yosys and not by the edit being checked. A line
# "module join new old:width old:width ..." is for registers that became the fields of one
# record: in the gold copy, new is the old registers side by side, the first at the top
# bits, as a packed struct lays out its fields; an old part may be a slice, old[hi:lo].
# A line "module drop old[bit]" names an old register bit that the new version leaves
# out on purpose (a constant bit of a word that became a record without it).
# A register that's removed or added needs the benches. GOLD_PRE and GATE_PRE are yosys
# commands for one side before it's elaborated: "chparam -set ADDR_BITS 4 rec_blackbox"
# compares a parameterised module at a size the proof can handle.
#
#   [RENAMES=file] [VARIANT=name] sim/equiv.sh <gold src dir> [module ...]
#
# VARIANT is the build variant (src/config/<name>, default main); the variants differ
# only in lcd_top, whose test pattern and probe logic the main variant leaves out.
#
# <gold src dir> is the src/ of the version to compare with, generated OSD files
# included, e.g. from a second checkout:
#   git worktree add --detach ../gold HEAD && (cd ../gold && py -3 tools/osd_gen.py)
#   sim/equiv.sh ../gold/src
#
# lcd_top is compared with the large modules it instances as boxes (sim/equiv_boxes.py):
# what's proven is its own glue (clocking, panel switching, the pins) and every signal it
# feeds each box, with the boxes' outputs free.
# Not covered: line_store (its memories are too large to compare flop by flop),
# lcd_clock and vi_input_capture (clock and I/O primitives).
# The probe modules (vi_field_stats, rec_blackbox, rec_capture_top) are known but not in
# the default list: the flight recorder's ring needs GOLD_PRE / GATE_PRE to be small.
# gc_decoder is known too, and not in the list either: sim/run_decoder_equiv.sh checks
# it against the VHDL it follows.
cd "$(dirname "$0")/.."
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
[ $# -ge 1 ] || { echo "usage: sim/equiv.sh <gold src dir> [module ...]"; exit 1; }
VARIANT=${VARIANT:-main}
# the Windows yosys wants C:/ style paths
winpath() { if command -v cygpath > /dev/null 2>&1; then cygpath -m "$1"; else echo "$1"; fi; }
GOLD=$(winpath "$(cd "$1" && pwd)"); shift
GATE=$(winpath "$(pwd)/src")
STUB=$(winpath "$(pwd)/sim/equiv_prims.v")
W=sim/work/equiv
mkdir -p $W
MODULES="udiv out_ctrl scaler colour_ctl lcd_spi_init backlight_pwm in_timing gc_joybus gc_events
         osd_menu osd_status osd_selftest settings_flash osd_render lcd_top"
[ $# -gt 0 ] && MODULES="$*"

# the packages come first in every module's list (sim/pkgs.sh has the same ones)
PKGS="common/math_pkg.sv output/panel_pkg.sv frontend/in_timing_pkg.sv linestore/line_store_pkg.sv
      osd/settings_pkg.sv output/scaler_pkg.sv video/colour_pkg.sv output/out_ctrl_pkg.sv"
COMMON="common/sync_level.sv common/sync_level_clr.sv common/sync_toggle.sv common/sync_event.sv
        common/toggle_on_pulse.sv"

# the files a module is built from (a file that one of the two versions doesn't have is
# left out for that version)
files_of() {
    case $1 in
        udiv)           echo "output/udiv.sv" ;;
        gc_decoder)     echo "frontend/gc_decoder.sv" ;;
        out_ctrl)       echo "output/out_ctrl.sv output/report_crossing.sv output/window_policy.sv output/frame_timing.sv
                              output/lcd_raster.sv output/line_mapper.sv output/udiv.sv $COMMON" ;;
        scaler)         echo "output/scaler.sv video/colour_adj.sv" ;;
        colour_ctl)     echo "video/colour_ctl.sv" ;;
        lcd_spi_init)   echo "output/lcd_spi_init.sv" ;;
        backlight_pwm)  echo "output/backlight_pwm.sv $COMMON" ;;
        in_timing)      echo "frontend/in_timing.sv" ;;
        gc_joybus)      echo "ctrl/gc_joybus.sv $COMMON" ;;
        gc_events)      echo "ctrl/gc_events.sv" ;;
        osd_menu)       echo "osd/osd_menu.sv osd/osd_settings.sv osd/osd_demo.sv $COMMON" ;;
        osd_status)     echo "osd/osd_status.sv osd/status_values.sv osd/status_format.sv osd/status_number.sv
                              output/udiv.sv" ;;
        osd_selftest)   echo "osd/osd_selftest.sv $COMMON" ;;
        settings_flash) echo "osd/settings_flash.sv osd/flash_read.sv osd/flash_erase.sv osd/flash_program.sv" ;;
        osd_render)     echo "osd/osd_render.sv osd/osd_memory.sv osd/osd_compositor.sv osd/osd_draw.sv
                              osd/osd_text.sv osd/osd_bar.sv osd/osd_logo.sv osd/osd_fill.sv" ;;
        lcd_top)        echo "top/lcd_top.sv top/vclk_watchdog.sv top/key_button.sv top/settings_boot.sv
                              top/panel_select.sv top/pll_reset_ctrl.sv top/clock_source.sv top/lcd_pins.sv
                              output/raster_position.sv output/test_pattern.sv $COMMON" ;;
        vi_field_stats) echo "probe/rec_pkg.sv probe/vi_field_stats.sv" ;;
        rec_blackbox)   echo "probe/rec_pkg.sv probe/rec_blackbox.sv" ;;
        rec_capture_top) echo "probe/rec_pkg.sv probe/rec_capture_top.sv probe/vi_field_stats.sv $COMMON" ;;
        *)              echo "" ;;
    esac
}

# the modules replaced by stand-ins
boxes_of() {
    case $1 in
        lcd_top) echo "frontend/vi_input_capture.sv frontend/gc_decoder.sv frontend/in_timing.sv
                       linestore/line_store.sv output/out_ctrl.sv output/scaler.sv output/lcd_spi_init.sv
                       output/backlight_pwm.sv video/colour_ctl.sv osd/osd_render.sv osd/osd_menu.sv
                       osd/osd_status.sv osd/osd_selftest.sv osd/settings_flash.sv ctrl/gc_joybus.sv
                       ctrl/gc_events.sv top/lcd_clock.sv" ;;
        rec_capture_top) echo "frontend/vi_input_capture.sv frontend/gc_decoder.sv probe/rec_blackbox.sv" ;;
        *)       echo "" ;;
    esac
}

# a file of one version: as named, or under its Verilog name in a copy from before the
# move to SystemVerilog (nothing if that version doesn't have it)
in_tree() {
    if [ -f "$1/$2" ]; then echo "$1/$2"
    elif [ -f "$1/${2%.sv}.v" ]; then echo "$1/${2%.sv}.v"
    fi
}

fail=0
for m in $MODULES; do
    f=$(files_of $m)
    [ -n "$f" ] || { echo "$m: not a module this script knows"; fail=1; continue; }
    case $m in vi_field_stats|rec_blackbox|rec_capture_top) ;; *) f="$PKGS $f" ;; esac
    gold_files=""; gate_files=""; gold_boxes=""; gate_boxes=""
    for x in $f; do
        y=$(in_tree "$GOLD" $x); [ -n "$y" ] && gold_files="$gold_files $y"
        y=$(in_tree "$GATE" $x); [ -n "$y" ] && gate_files="$gate_files $y"
    done
    for x in $(boxes_of $m); do
        gold_boxes="$gold_boxes $(in_tree "$GOLD" $x)"
        gate_boxes="$gate_boxes $(in_tree "$GATE" $x)"
    done
    gold_inc="-I$GOLD/osd -I$GOLD/osd/gen -I$GOLD/output -I$GOLD/config/$VARIANT"
    gate_inc="-I$GATE/osd -I$GATE/osd/gen -I$GATE/output -I$GATE/config/$VARIANT"
    if [ -n "$gold_boxes" ]; then
        py -3 sim/equiv_boxes.py $W/${m}_gold_boxes.v $gold_boxes || { fail=1; continue; }
        py -3 sim/equiv_boxes.py $W/${m}_gate_boxes.v $gate_boxes || { fail=1; continue; }
        gold_files="$gold_files $W/${m}_gold_boxes.v"
        gate_files="$gate_files $W/${m}_gate_boxes.v"
    fi
    renames=""; dropped=""
    if [ -n "$RENAMES" ]; then
        dropped=$(awk -v m=$m '$1 == m && $2 == "drop" { print $3 }' "$RENAMES")
        renames=$(awk -v m=$m '
            $1 == m && $2 != "join" && $2 != "drop" { print "rename " $2 " " $3 }
            $1 == m && $2 == "join" {
                total = 0
                for (i = 4; i <= NF; i = i + 1) { n = split($i, part, ":"); total = total + part[n] }
                print "add -wire " $3 " " total
                left = total
                for (i = 4; i <= NF; i = i + 1) {
                    n = split($i, part, ":")
                    old = part[1]; width = part[n]
                    if (n == 3) { old = part[1] ":" part[2] }       # a slice, name[hi:lo]
                    if (width == 1) { range = "[" (left - 1) "]" }
                    else { range = "[" (left - 1) ":" (left - width) "]" }
                    print "connect -set " $3 range " " old
                    left = left - width
                    sub(/\[.*/, "", old)
                    if (!(old in hidden)) { hidden[old] = 1; hide = hide "rename -hide w:" old "\n" }
                }
                printf "%s", hide
                hide = ""
            }' "$RENAMES")
    fi
    cat > $W/$m.ys <<EOF
read_verilog -lib $STUB
read_verilog -sv $gold_inc $gold_files
$GOLD_PRE
hierarchy -top $m
proc; flatten; memory_map
cd $m
$renames
cd ..
opt_clean
write_json $W/${m}_gold.json
async2sync; opt_clean
rename $m gold
design -stash gold
read_verilog -lib $STUB
read_verilog -sv $gate_inc $gate_files
$GATE_PRE
hierarchy -top $m
proc; flatten; memory_map; opt_clean
write_json $W/${m}_gate.json
async2sync; opt_clean
rename $m gate
design -stash gate
design -copy-from gold -as gold gold
design -copy-from gate -as gate gate
read_verilog -lib $STUB
equiv_make gold gate equiv
hierarchy -top equiv
equiv_struct
equiv_simple -seq 1
equiv_status
equiv_induct -seq 1
equiv_status -assert
EOF
    if ! yosys -q -l $W/$m.log $W/$m.ys > /dev/null 2>&1; then
        echo "$m: NOT PROVEN (see $W/$m.log)"
        # the signals still unproven at the last count, or else the error
        awk '/Executing EQUIV_STATUS/ { n = 0 } /Unproven/ { n = n + 1; line[n] = $0 }
             END { for (i = 1; i <= n && i <= 6; i = i + 1) print substr(line[i], 1, 160) }' $W/$m.log
        grep -E "^ERROR" $W/$m.log | grep -v "No SAT model" | head -3
        fail=1
    elif ! py -3 sim/equiv_clocks.py $W/${m}_gold.json $W/${m}_gate.json $dropped > $W/${m}_clocks.log; then
        echo "$m: logic equivalent, but REGISTER CLOCKS DIFFER (see $W/${m}_clocks.log)"
        head -6 $W/${m}_clocks.log
        fail=1
    elif ! py -3 sim/equiv_init.py $W/${m}_gold.json $W/${m}_gate.json $dropped > $W/${m}_init.log; then
        echo "$m: logic equivalent, but START VALUES DIFFER (see $W/${m}_init.log)"
        head -6 $W/${m}_init.log
        fail=1
    else
        echo "$m: equivalent"
    fi
done
[ $fail -eq 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $fail
