// -----------------------------------------------------------------------------
// sync_toggle: carries an event from one clock domain into another
//
// clock: i_clk is the receiving domain; i_toggle comes from any other
//
// how it works: the sending side flips i_toggle once per event (and holds whatever
// data goes with it still). Three flip-flops bring the level across; for the one
// clock in which the last two differ, o_pulse is high
//
// events must be further apart than three clocks of i_clk
// -----------------------------------------------------------------------------

module sync_toggle (
    input  wire i_clk,
    input  wire i_toggle,
    output wire o_pulse          // one clock per flip of i_toggle
);

logic [2:0] stages = 3'b000;     // the first stage in the low bit

always_ff @(posedge i_clk) begin : synchronize
    stages <= {stages[1:0], i_toggle};
end

// combinational, from the last two stages
assign o_pulse = (stages[2] != stages[1]);

endmodule
