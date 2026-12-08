// xfb_capture_top: VClock 54 MHz (SD modes), on-chip OSC 25 MHz (+5 % margin).
// The domains exchange an arm toggle, the frozen level and registers that hold still
// while frozen, so they are asynchronous groups.
create_clock -name VClock -period 18.519 -waveform {0 9.259} [get_ports {VClock}]
create_clock -name OSC -period 38.0 -waveform {0 19.0} [get_pins {g_osc.u_osc/OSCOUT}]
set_clock_groups -asynchronous -group [get_clocks {VClock}] -group [get_clocks {OSC}]
