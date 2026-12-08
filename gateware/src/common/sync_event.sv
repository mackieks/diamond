// -----------------------------------------------------------------------------
// sync_event: carries a coded event from one clock domain into another
//
// clock: i_clk is the receiving domain; i_toggle and i_code come from any other
//
// how it works: the sending side sets i_code and then flips i_toggle. The toggle
// crosses through three flip-flops; the code has held still since before the flip, so
// it's taken as it is. o_code shows the code for one clock per event, and IDLE the rest
// of the time
// -----------------------------------------------------------------------------

module sync_event #(
    parameter integer     WIDTH = 4,
    parameter [WIDTH-1:0] IDLE  = {WIDTH{1'b0}}
)(
    input  wire             i_clk,
    input  wire             i_toggle,
    input  wire [WIDTH-1:0] i_code,
    output wire [WIDTH-1:0] o_code
);

logic [2:0]       stages = 3'b000;    // the first stage in the low bit
logic [WIDTH-1:0] code_r = IDLE;

wire arrived = (stages[2] != stages[1]);

always_ff @(posedge i_clk) begin : synchronize
    stages <= {stages[1:0], i_toggle};
    code_r <= arrived ? i_code : IDLE;
end

assign o_code = code_r;

endmodule
