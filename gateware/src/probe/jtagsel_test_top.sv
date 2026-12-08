// -----------------------------------------------------------------------------
// jtagsel_test_top: a test of JTAGSEL_N
//
// the question: with the four JTAG pins set to be ordinary I/O (the build option "JTAG as
// regular IO"), does pulling JTAGSEL_N (pin 4) low give them back to the TAP while the
// design runs, or only if it is low at power-up? A button sits on JTAGSEL_N
//
// clock: the on-chip oscillator, 25 MHz. The JTAG pins come in through synchronisers
//
// what it does:
//   RAN_LED and LED_76 blink in turn, 0.75 Hz: the design runs
//   LED_75 lights for 0.3 s whenever the design sees TCK, TMS or TDI change: a
//     Programmer trying to talk, or video on the pins if they are jumpered to the bus
// The test itself is the Programmer over the U2X cable: does it find the part?
//
// TCK, TMS and TDI are inputs only (with pull-ups): they may be wired to the VI bus.
// TDO isn't used: the cable stays on it (as an unused pin it is an input with a pull-up)
// -----------------------------------------------------------------------------

module jtagsel_test_top (
    // three of the JTAG pins, as ordinary inputs
    input  wire jtag_tck,
    input  wire jtag_tms,
    input  wire jtag_tdi,

    output wire RAN_LED,
    output wire LED_75,
    output wire LED_76
);

// ---- the blink: bit 24 of a counter at 25 MHz flips every 0.67 s
localparam integer BLINK_BIT    = 24;
// ---- how long LED_75 stays lit after a change: 2^23 clocks, 0.34 s
localparam integer STRETCH_BITS = 23;

wire osc;
OSC u_osc (.OSCOUT(osc));
defparam u_osc.FREQ_DIV = 10;           // 250 / 10 = 25 MHz (+-5 %)

logic [BLINK_BIT:0]      blink_count   = '0;
logic [2:0]              pins_q        = 3'b111;    // TCK, TMS, TDI one clock ago
logic [STRETCH_BITS-1:0] stretch_count = '0;        // not zero: LED_75 lit
wire  [2:0]              pins;

sync_level #(.WIDTH(3), .INIT(3'b111)) u_pins_sync (
    .i_clk   (osc),
    .i_level ({jtag_tck, jtag_tms, jtag_tdi}),
    .o_level (pins)
);

always_ff @(posedge osc) begin : blink
    blink_count <= blink_count + 1'b1;
end

// a change on any of the three pins starts the stretch over
always_ff @(posedge osc) begin : pin_activity
    pins_q <= pins;
    if (pins != pins_q) begin
        stretch_count <= '1;
    end else if (stretch_count != 0) begin
        stretch_count <= stretch_count - 1'b1;
    end
end

assign RAN_LED  = blink_count[BLINK_BIT];
assign LED_76   = ~blink_count[BLINK_BIT];
assign LED_75   = (stretch_count != 0);

endmodule
