# Headless build of the LCD design (src/top/lcd_top.sv), run from the build
# folder by scripts/build_lcd.sh. LCD_VARIANT (main / crop / testpat / probe) picks
# src/config/<variant>/lcd_variant.vh; the probe variant adds the GAO config.
if {[info exists ::env(LCD_VARIANT)] && $::env(LCD_VARIANT) ne ""} { set v $::env(LCD_VARIANT) } else { set v main }
if {$v eq "main"} { set outname lcd } else { set outname lcd_$v }
set_device GW1NR-LV9QN88PC6/I5 -device_version C
add_file ../src/common/math_pkg.sv
add_file ../src/output/panel_pkg.sv
add_file ../src/frontend/in_timing_pkg.sv
add_file ../src/linestore/line_store_pkg.sv
add_file ../src/osd/settings_pkg.sv
add_file ../src/output/scaler_pkg.sv
add_file ../src/video/colour_pkg.sv
add_file ../src/output/out_ctrl_pkg.sv
add_file ../src/top/lcd_top.sv
add_file ../src/top/lcd_clock.sv
add_file ../src/common/sync_level.sv
add_file ../src/common/sync_level_clr.sv
add_file ../src/common/sync_toggle.sv
add_file ../src/top/vclk_watchdog.sv
add_file ../src/top/key_button.sv
add_file ../src/top/settings_boot.sv
add_file ../src/top/panel_select.sv
add_file ../src/top/pll_reset_ctrl.sv
add_file ../src/top/clock_source.sv
add_file ../src/top/lcd_pins.sv
add_file ../src/output/raster_position.sv
add_file ../src/output/test_pattern.sv
add_file ../src/common/toggle_on_pulse.sv
add_file ../src/common/sync_event.sv
add_file ../src/frontend/vi_input_capture.sv
add_file ../src/frontend/gc_decoder.sv
add_file ../src/frontend/in_timing.sv
add_file ../src/linestore/line_store.sv
add_file ../src/output/udiv.sv
add_file ../src/output/out_ctrl.sv
add_file ../src/output/report_crossing.sv
add_file ../src/output/window_policy.sv
add_file ../src/output/frame_timing.sv
add_file ../src/output/lcd_raster.sv
add_file ../src/output/line_mapper.sv
add_file ../src/output/scaler.sv
add_file ../src/video/colour_ctl.sv
add_file ../src/video/colour_adj.sv
add_file ../src/output/lcd_spi_init.sv
add_file ../src/output/backlight_pwm.sv
add_file ../src/osd/osd_render.sv
add_file ../src/osd/osd_memory.sv
add_file ../src/osd/osd_compositor.sv
add_file ../src/osd/osd_draw.sv
add_file ../src/osd/osd_text.sv
add_file ../src/osd/osd_bar.sv
add_file ../src/osd/osd_logo.sv
add_file ../src/osd/osd_fill.sv
add_file ../src/osd/osd_menu.sv
add_file ../src/osd/osd_settings.sv
add_file ../src/osd/osd_demo.sv
add_file ../src/osd/osd_status.sv
add_file ../src/osd/status_values.sv
add_file ../src/osd/status_format.sv
add_file ../src/osd/status_number.sv
add_file ../src/osd/osd_selftest.sv
add_file ../src/osd/settings_flash.sv
add_file ../src/osd/flash_read.sv
add_file ../src/osd/flash_erase.sv
add_file ../src/osd/flash_program.sv
add_file ../src/ctrl/gc_joybus.sv
add_file ../src/ctrl/gc_events.sv
add_file ../constraints/board.cst
add_file ../constraints/lcd.sdc
if {$v eq "probe"} { add_file -type gao ../src/probe/lcd_probe.rao }
set_option -top_module lcd_top
set_option -include_path "{../src/output;../src/osd;../src/osd/gen;../src/config/$v}"
set_option -verilog_std sysv2017
set_option -use_sspi_as_gpio 1
set_option -use_mspi_as_gpio 1
set_option -timing_driven 1
set_option -output_base_name $outname
run all
