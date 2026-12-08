// -----------------------------------------------------------------------------
// jtagsel_self_top: the second JTAGSEL_N test: can the design
// give the JTAG pins back to the TAP itself?
//
// the first test (jtagsel_test_top) showed that a button on JTAGSEL_N (pin 4) does it
// while the design runs. DS117 says a low JTAGSEL_N does "(input or output)": so here
// pin 4 is the design's own output, and it holds it low all the time. If that counts,
// the Programmer finds the part whenever this design runs, with no button pressed
//
// the pin is open drain, so a button to ground on it can stay
//
// the LEDs are jtagsel_test_top's: RAN_LED and LED_76 blink in turn, LED_75 shows
// changes on TCK, TMS and TDI as the design sees them
// -----------------------------------------------------------------------------

module jtagsel_self_top (
    output wire jtagsel_n,      // pin 4, open drain: held low

    input  wire jtag_tck,
    input  wire jtag_tms,
    input  wire jtag_tdi,

    output wire RAN_LED,
    output wire LED_75,
    output wire LED_76
);

jtagsel_test_top u_leds (
    .jtag_tck (jtag_tck),
    .jtag_tms (jtag_tms),
    .jtag_tdi (jtag_tdi),
    .RAN_LED  (RAN_LED),
    .LED_75   (LED_75),
    .LED_76   (LED_76)
);

assign jtagsel_n = 1'b0;

endmodule
