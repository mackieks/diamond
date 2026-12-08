// jtagsel_self_top: the on-chip OSC, 25 MHz (+5 % margin)
create_clock -name OSC -period 38.0 -waveform {0 19.0} [get_pins {u_leds/u_osc/OSCOUT}]
