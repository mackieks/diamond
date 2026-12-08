// -----------------------------------------------------------------------------
// frame_start: a pulse as each output frame begins
//
// clock: i_clk is clk_lcd
//
// latency: o_frame_start is combinational, with the first clock of VSync
// -----------------------------------------------------------------------------

module frame_start (
    input  wire i_clk,
    input  wire i_vs_n,             // the raster's VSync, active low

    output wire o_frame_start       // one clock, as VSync begins
);

logic vs_n_q = 1'b1;

always_ff @(posedge i_clk) begin : vsync_delay
    vs_n_q <= i_vs_n;
end

assign o_frame_start = !i_vs_n && vs_n_q;    // combinational

endmodule
