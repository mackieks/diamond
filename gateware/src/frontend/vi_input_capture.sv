// -----------------------------------------------------------------------------
// vi_input_capture: captures the Wii's VData and CSel pins in the I/O blocks
//
// clock: i_vclk is the Wii's VClock (54 MHz); the outputs are in its rising-edge
// domain
//
// how it works:
//   1. every pin goes through an IODELAY (DELAY steps of about 30 ps, 0 .. 127, so up
//      to about 3.8 ns) into an IDDR clocked by the global VClock net
//   2. the IDDR samples on the rising edge (Q0) and on the following falling edge
//      (Q1), and hands both to the fabric on the next rising edge
//   3. SAMPLE_EDGE picks one: "fall" is GCVideo's sampling point, cycle for cycle;
//      "rise" samples half a VClock period earlier. With DELAY, that puts the
//      sampling point anywhere in the bit period
//   4. a cadence check flags CSel glitches: CSel toggles every 2 VClocks in 30 kHz
//      modes and every 4 in 15 kHz modes, so any other interval, or a change between
//      2 and 4, is a sampling (or mode) glitch
//
// sampling in the I/O block keeps the pin-to-flop timing fixed; clocking fabric flops
// from an inverted VClock would leave it to routing
// -----------------------------------------------------------------------------

// the defaults are the board's setting: the rising edge, 88 delay steps later
// (validated on the hardware)
module vi_input_capture #(
    parameter       SAMPLE_EDGE = "rise",   // "fall" or "rise"
    parameter [6:0] DELAY       = 7'd88     // IODELAY steps, about 30 ps each
)(
    input  wire       i_vclk,

    // pins
    input  wire [7:0] i_vdata_pad,
    input  wire       i_csel_pad,

    // captured bus (VClock)
    output wire [7:0] o_vdata,
    output wire       o_csel,
    output wire       o_cadence_error       // one clock
);

// CSel's run between edges, counted from 0: an edge every 2 VClocks is a run of 1
localparam [2:0] RUN_30K = 3'd1,            // every 2 VClocks
                 RUN_15K = 3'd3,            // every 4 VClocks
                 RUN_MAX = 3'd7;            // the counter saturates here

// ---- pins through IODELAY and IDDR
wire [8:0] pad = {i_csel_pad, i_vdata_pad};
wire [8:0] q_rise;
wire [8:0] q_fall;
wire [8:0] sampled;    // {CSel, VData}

// ---- CSel cadence check
logic       csel_q          = 1'b0;
logic [2:0] run             = 3'd0;    // clocks since the last CSel edge
logic [2:0] last_run        = 3'd2;
logic       cadence_error_r = 1'b0;

genvar i;
generate
    for (i = 0; i < 9; i = i + 1) begin : g_pin
        wire delayed;
        IODELAY #(.C_STATIC_DLY(DELAY)) u_delay (
            .DI    (pad[i]),
            .SDTAP (1'b0),
            .SETN  (1'b0),
            .VALUE (1'b0),
            .DO    (delayed),
            .DF    ()
        );
        IDDR u_iddr (
            .D   (delayed),
            .CLK (i_vclk),
            .Q0  (q_rise[i]),
            .Q1  (q_fall[i])
        );
    end
endgenerate

assign sampled = (SAMPLE_EDGE == "rise") ? q_rise : q_fall;

// a CSel edge must come 2 or 4 VClocks after the last one, and at the same interval
always_ff @(posedge i_vclk) begin : cadence_check
    csel_q          <= sampled[8];
    cadence_error_r <= 1'b0;
    if (sampled[8] != csel_q) begin
        if (!(((run == RUN_30K) || (run == RUN_15K)) && (run == last_run))) begin
            cadence_error_r <= 1'b1;
        end
        last_run <= run;
        run      <= 3'd0;
    end else if (run != RUN_MAX) begin
        run <= run + 3'd1;
    end
end

assign o_vdata         = sampled[7:0];
assign o_csel          = sampled[8];
assign o_cadence_error = cadence_error_r;

endmodule
