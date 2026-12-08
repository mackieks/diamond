# Headless build of the frame-buffer capture (src/probe/xfb_capture_top.sv).
# Run from probe_xfb/ (scripts/build_xfb_capture.sh does that),
# so the outputs land in probe_xfb/impl/, the same place as for the IDE project
# probe_xfb/xfb_capture.gprj that the Gowin Analyzer Oscilloscope opens.
set_device GW1NR-LV9QN88PC6/I5 -device_version C
add_file ../src/probe/xfb_capture_top.sv
add_file ../src/probe/joybus_sniff.sv
add_file ../src/common/sync_toggle.sv
add_file ../src/common/sync_level.sv
add_file ../src/frontend/vi_input_capture.sv
add_file ../src/frontend/gc_decoder.sv
add_file ../constraints/board.cst
add_file ../constraints/xfb_capture.sdc
add_file -type gao ../src/probe/xfb_capture.rao
set_option -top_module xfb_capture_top
set_option -verilog_std sysv2017
set_option -use_sspi_as_gpio 1
set_option -use_mspi_as_gpio 1
set_option -timing_driven 1
set_option -output_base_name xfb_capture
run all
