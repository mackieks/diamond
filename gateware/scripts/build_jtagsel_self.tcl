# Headless build of the second JTAGSEL_N test (src/probe/jtagsel_self_top.sv):
# the design drives JTAGSEL_N (pin 4) itself. Run from
# probe_jtagsel_self/ (scripts/build_jtagsel_test.sh does that).
set_device GW1NR-LV9QN88PC6/I5 -device_version C
add_file ../src/probe/jtagsel_self_top.sv
add_file ../src/probe/jtagsel_test_top.sv
add_file ../src/common/sync_level.sv
add_file ../constraints/jtagsel_self.cst
add_file ../constraints/jtagsel_self.sdc
set_option -top_module jtagsel_self_top
set_option -verilog_std sysv2017
set_option -use_jtag_as_gpio 1
set_option -use_sspi_as_gpio 1
set_option -use_mspi_as_gpio 1
set_option -timing_driven 1
set_option -output_base_name jtagsel_self
run all
