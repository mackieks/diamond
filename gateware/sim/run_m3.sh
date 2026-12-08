#!/bin/sh
# M3: capture windows through the whole LCD path (sim/tb/tb_m3.sv): decoder,
# in_timing, line_store, out_ctrl, scaler. sim/m3_check.py checks frame
# timing / blanking, black when not showing, the source line mapping of every
# active line, and dumped lines bit-exact against a model of the scaler.
#   sim/run_m3.sh            all scenarios (JOBS=8 in parallel)
#   sim/run_m3.sh NAME ...   some
#   CHECK_ONLY=1 sim/run_m3.sh   re-check existing logs
cd "$(dirname "$0")/.."
. sim/pkgs.sh
EDA_BIN=${EDA_BIN:-$HOME/eda/oss-cad-suite/bin}
PYTHON=${PYTHON:-py -3}
JOBS=${JOBS:-8}
export PATH="$EDA_BIN:$EDA_BIN/../lib:$PATH"
W=sim/work/m3
mkdir -p $W

G=captures/2026-11-13_240pts_gauntlet_ntsc_pal.csv
L=captures/2026-11-13_gameload_flightrec.csv
C=captures/2026-11-13_rogueleader_cinematics_flightrec.csv
F=captures/2026-11-13_240pts_15khz_flightrec.csv
# name capture time before after panel(0/1) blank-limit-ms dump-every-line(0/1) scale-cfg [act]
# (act: re-shape every field to that many active lines, sim/gen/stretch_field.py -
#  i572 is the 240p Test Suite's 572-line 576i, which no capture has)
# (sw_ scenarios check every line of every shown frame: no stale content after a switch)
# (scale-cfg: out_ctrl scale_cfg; 1 NTSC V Stretch, 2 PAL V Crop,
#  4 / 8 NTSC / PAL H Crop on 640, 16 / 32 NTSC / PAL H Pillarbox on 800, 64 interpolation
#  off (nearest; diagnostic only). PAL Crop runs ~2.98 ms vertical blanking
#  with the 32-line store (B 26), 576p Crop ~3.8 ms)
SCEN="
p480 $G 9.0 2 7 0 2.9 0 0
p480_800 $G 9.0 2 7 1 2.9 0 0
p576 $G 11.0 2 7 0 2.9 0 0
p240 $G 13.5 2 7 0 2.9 0 0
i480 $G 15.0 2 9 0 2.9 0 0
p288 $G 17.0 2 7 0 2.9 0 0
i576 $G 18.5 2 9 0 2.9 0 0
i572 $G 18.5 2 9 0 2.9 0 0 286
sw_480i_288p $G 3.27 8 10 0 2.9 1 0
sw_576p_240p $G 12.60 8 10 0 2.9 1 0
sw_240p_480i $G 1.40 8 10 0 2.9 1 0
sw_480i_240p $F 68.44 8 10 0 2.9 1 0
sw_288p_576i $F 65.20 8 10 0 2.9 1 0
sw_576i_288p $F 72.90 8 10 0 2.9 1 0
sw_480p_480i $L 42.24 8 10 0 2.9 1 0
ed_phase $L 19.36 6 24 0 2.9 0 0
rl_450i $C 40.0 2 9 0 2.9 0 0
rl_cine_in $C 49.51 9 8 0 2.9 0 0
rl_width $C 29.83 9 6 0 2.9 0 0
p288_crop $G 17.0 2 9 0 3.05 0 2
i576_crop $G 18.5 2 9 0 3.05 0 2
p576_crop $G 11.0 2 9 0 3.9 0 2
sw_288p_576i_crop $F 65.20 8 10 0 3.05 1 2
rl_width_crop $C 29.83 9 6  0 2.9 0 4
p480_800_pbox $G 9.0  2 7  1 2.9 0 16
rl_450i_vstr $C 40.0  2 9  0 2.9 0 1
sw_480i_288p_cfg $G 3.27 8 10 1 3.05 1 63
p480_near $G 9.0 2 7 0 2.9 0 64
i576_near $G 18.5 2 9 0 2.9 0 64
rl_width_near $C 29.83 9 6 0 2.9 0 64
p480_800_near $G 9.0 2 7 1 2.9 0 64
p456_800_vstr $G 9.0 2 7 1 2.9 0 1 456
p448_800_vstr $G 9.0 2 7 1 2.9 0 1 448
p456_vstr $G 9.0 2 7 0 2.9 0 1 456
p456_800_lbox $G 9.0 2 7 1 2.9 0 0 456
sw_480i_288p_near $G 3.27 8 10 0 2.9 1 64
"

if [ -z "$CHECK_ONLY" ]; then
    rm -f $W/tb_m3.vvp
    iverilog -g2012 -o $W/tb_m3.vvp -s tb_m3 -I src/output $PKGS sim/tb/tb_m3.sv sim/tb/vi_script_gen.sv \
        src/frontend/gc_decoder.sv src/frontend/in_timing.sv src/linestore/line_store.sv \
        src/output/udiv.sv src/output/out_ctrl.sv src/output/report_crossing.sv src/output/window_policy.sv src/output/frame_timing.sv src/output/lcd_raster.sv src/output/line_mapper.sv src/output/scaler.sv src/video/colour_adj.sv \
        src/common/sync_toggle.sv 2>&1 | grep -v -i timescale | grep -v "sorry: constant selects"
    [ -f $W/tb_m3.vvp ] || { echo "RESULT: FAIL (the bench does not compile)"; exit 1; }
fi

sel() { [ $# -eq 0 ] && return 0; for x in $ARGS; do [ "$x" = "$1" ] && return 0; done; return 1; }
ARGS="$*"
names=""
echo "$SCEN" | { while read name cap at before after p800 blim dump cfg act; do
    [ -z "$name" ] && continue
    if [ -n "$ARGS" ]; then case " $ARGS " in *" $name "*) ;; *) continue;; esac; fi
    echo "$name $cap $at $before $after $p800 $blim $dump $cfg $act"
done; } > $W/selected.txt

if [ -z "$CHECK_ONLY" ]; then
    while read name cap at before after p800 blim dump cfg act; do
        $PYTHON sim/gen/script_from_records.py $cap --at $at --before $before --after $after $W/$name > /dev/null
        if [ -n "$act" ]; then $PYTHON sim/gen/stretch_field.py $W/$name $act $W/$name; fi
        echo "$name $p800 $dump $cfg"
    done < $W/selected.txt | xargs -P $JOBS -L 1 sh -c \
        'pa=+CFG=$3; [ "$1" = 1 ] && pa="$pa +PANEL800"; [ "$2" = 1 ] && pa="$pa +DUMPALL"; vvp -n '"$W"'/tb_m3.vvp +SCRIPT='"$W"'/$0.txt $pa > '"$W"'/$0.log 2>&1'
fi

fail=0
while read name cap at before after p800 blim dump cfg act; do
    if [ "$p800" = 1 ]; then pa=--panel800; else pa=; fi
    $PYTHON sim/m3_check.py $W/$name.log $pa --blank-max-ms $blim --name $name || fail=1
done < $W/selected.txt
[ $fail = 0 ] && echo "RESULT: PASS" || { echo "RESULT: FAIL"; exit 1; }
