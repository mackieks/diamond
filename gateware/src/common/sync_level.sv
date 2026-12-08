// -----------------------------------------------------------------------------
// sync_level: brings a slowly changing signal into another clock domain
//
// clock: i_clk is the receiving domain; i_level comes from any other
//
// how it works: STAGES flip-flops in a row. The first one may hover between 0 and 1
// when i_level changes right at a clock edge; each one after it gives the value another
// clock to settle. o_level follows i_level STAGES clocks later
//
// use it for single bits, or for a few bits that change so rarely that one clock of a
// mixed value doesn't matter
// -----------------------------------------------------------------------------

module sync_level #(
    parameter integer     WIDTH  = 1,
    parameter integer     STAGES = 3,
    parameter [WIDTH-1:0] INIT   = {WIDTH{1'b0}}     // the power-up value of every stage
)(
    input  wire             i_clk,
    input  wire [WIDTH-1:0] i_level,
    output wire [WIDTH-1:0] o_level
);

logic [STAGES*WIDTH-1:0] stages = {STAGES{INIT}};    // the first stage in the low bits

always_ff @(posedge i_clk) begin : synchronize
    stages <= {stages[(STAGES-1)*WIDTH-1:0], i_level};
end

assign o_level = stages[STAGES*WIDTH-1 -: WIDTH];

endmodule
