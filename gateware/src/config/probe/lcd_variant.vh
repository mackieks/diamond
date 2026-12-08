// build variant "probe" (selected by the include path: scripts/build_lcd.sh VARIANT)
`define LCD_TESTPAT 0
`define LCD_PROBE 1
// the scaling choices a fresh flash has: settings_pkg's defaults
`define LCD_SCALE_CFG settings_pkg::DEFAULT_SCALING
