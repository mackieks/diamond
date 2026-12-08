// lcd_top: VClock 54 MHz (all SD modes), clk_lcd from the DCS (rPLL 31.5 MHz for
// 640x480, 36 MHz for 800x480, or OSC 25 MHz without VClock: constrained at 36),
// on-chip OSC 25 MHz (+5 %).
// The domains exchange only synchronised toggles / levels and bundles that
// are stable for many cycles (out_ctrl CDC, line store), so they are
// asynchronous groups.
create_clock -name VClock -period 18.519 -waveform {0 9.259} [get_ports {VClock}]
create_clock -name LCLK -period 27.778 -waveform {0 13.889} [get_pins {u_clock/g_pll.u_dcs/CLKOUT}]
create_clock -name OSC -period 38.0 -waveform {0 19.0} [get_pins {g_osc.u_osc/OSCOUT}]
set_clock_groups -asynchronous -group [get_clocks {VClock}] -group [get_clocks {LCLK}] -group [get_clocks {OSC}]
