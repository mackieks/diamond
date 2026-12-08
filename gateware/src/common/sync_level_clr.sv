// -----------------------------------------------------------------------------
// sync_level_clr: sync_level with an asynchronous clear
//
// clock: i_clk is the receiving domain; i_level comes from any other
//
// how it works: as sync_level, but i_clr forces every stage to 0 at once, without a
// clock. It's for a domain whose clock stops: the stages mustn't keep a stale 1 that
// would come out when the clock starts again
// -----------------------------------------------------------------------------

module sync_level_clr #(
    parameter integer STAGES = 3
)(
    input  wire i_clk,
    input  wire i_clr,           // asynchronous, active high
    input  wire i_level,
    output wire o_level
);

logic [STAGES-1:0] stages = {STAGES{1'b0}};          // the first stage in the low bit

always_ff @(posedge i_clk or posedge i_clr) begin : synchronize
    if (i_clr) begin
        stages <= {STAGES{1'b0}};
    end else begin
        stages <= {stages[STAGES-2:0], i_level};
    end
end

assign o_level = stages[STAGES-1];

endmodule
