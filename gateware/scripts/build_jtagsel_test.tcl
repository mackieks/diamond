# Headless build of the JTAGSEL_N test (src/probe/jtagsel_test_top.sv).
# Run from probe_jtagsel/ (scripts/build_jtagsel_test.sh does
# that), so the outputs land in probe_jtagsel/impl/.
# The point of the build is -use_jtag_as_gpio: the four JTAG pins become the design's.
set_device GW1NR-LV9QN88PC6/I5 -device_version C
add_file ../src/probe/jtagsel_test_top.sv
add_file ../src/common/sync_level.sv
add_file ../constraints/jtagsel_test.cst
add_file ../constraints/jtagsel_test.sdc
set_option -top_module jtagsel_test_top
set_option -verilog_std sysv2017
set_option -use_jtag_as_gpio 1
set_option -use_sspi_as_gpio 1
set_option -use_mspi_as_gpio 1
set_option -timing_driven 1
set_option -output_base_name jtagsel_test
run all
