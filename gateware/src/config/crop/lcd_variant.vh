// build variant "crop" (selected by the include path: scripts/build_lcd.sh VARIANT):
// the design with PAL vertical Crop (middle 480 frame lines, line-doubled) instead of Squash
`define LCD_TESTPAT 0
`define LCD_PROBE 0
// the scaling choices a fresh flash has: settings_pkg's defaults, with PAL vertical Crop
`define LCD_SCALE_CFG (settings_pkg::DEFAULT_SCALING | (7'd1 << settings_pkg::SCALE_PAL_CROP))
