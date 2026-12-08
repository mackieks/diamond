// build variant "osddemo" (selected by the include path: scripts/build_lcd.sh VARIANT):
// the main design with the OSD driven by the demo script
`define LCD_TESTPAT 0
`define LCD_PROBE 0
`define LCD_OSD_DEMO 1
// the scaling choices a fresh flash has: settings_pkg's defaults
`define LCD_SCALE_CFG settings_pkg::DEFAULT_SCALING
