# The packages, in the order they have to be compiled: ahead of every module. Each bench
# script reads this file (". sim/pkgs.sh") and puts $PKGS first in its file list;
# scripts/build_lcd.tcl has the same list.
PKGS="src/common/math_pkg.sv src/output/panel_pkg.sv src/frontend/in_timing_pkg.sv
      src/linestore/line_store_pkg.sv src/osd/settings_pkg.sv src/output/scaler_pkg.sv
      src/video/colour_pkg.sv src/output/out_ctrl_pkg.sv"
