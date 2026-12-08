// -----------------------------------------------------------------------------
// key_button: the board's KEY button as two events, a short press and a long hold
//
// clock: i_clk is the 25 MHz oscillator
//
// how it works:
//   1. KEY is active low. It's synchronized, then debounced: a new level counts only
//      after it has held for DEBOUNCE_CYCLES (10 ms)
//   2. held for LONG_CYCLES (2 s): o_long pulses once
//   3. released before that: o_short pulses at the release
// -----------------------------------------------------------------------------

module key_button #(
    parameter integer DEBOUNCE_CYCLES = 262_143,        // 10 ms
    parameter integer LONG_CYCLES     = 50_000_000      // 2 s
)(
    input  wire i_clk,
    input  wire i_key,               // the pin, low = pressed

    output wire o_short,             // one clock
    output wire o_long               // one clock
);

localparam integer DEBOUNCE_BITS = $clog2(DEBOUNCE_CYCLES + 1);
localparam integer HOLD_BITS     = $clog2(LONG_CYCLES + 1);

wire                      key_level;    // the pin in this domain, 1 = released
logic [DEBOUNCE_BITS-1:0] debounce_count = '0;
logic                     key_debounced  = 1'b1;
logic [HOLD_BITS-1:0]     hold_count     = '0;
logic                     long_fired     = 1'b0;
logic                     short_r        = 1'b0;
logic                     long_r         = 1'b0;

sync_level #(.INIT(1'b1)) u_key_sync (
    .i_clk   (i_clk),
    .i_level (i_key),
    .o_level (key_level)
);

wire debounce_done = (debounce_count == DEBOUNCE_CYCLES);

always_ff @(posedge i_clk) begin : debounce
    short_r <= 1'b0;
    if (key_level == key_debounced) begin
        debounce_count <= '0;
    end else begin
        debounce_count <= debounce_count + 1'b1;
        if (debounce_done) begin
            key_debounced <= key_level;
            // a release that wasn't a long hold
            if (key_level && !long_fired) begin
                short_r <= 1'b1;
            end
        end
    end
end

always_ff @(posedge i_clk) begin : long_hold
    long_r <= 1'b0;
    if (key_debounced) begin
        hold_count <= '0;
        long_fired <= 1'b0;
    end else if (!long_fired) begin
        hold_count <= hold_count + 1'b1;
        if (hold_count == LONG_CYCLES) begin
            long_r     <= 1'b1;
            long_fired <= 1'b1;
        end
    end
end

assign o_short = short_r;
assign o_long  = long_r;

endmodule
