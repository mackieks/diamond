// -----------------------------------------------------------------------------
// toggle_on_pulse: turns a one-clock event into a level that flips, the form in which
// an event crosses to another clock domain (sync_toggle receives it there)
//
// clock: i_clk is the sending domain
// -----------------------------------------------------------------------------

module toggle_on_pulse (
    input  wire i_clk,
    input  wire i_pulse,         // one clock per event
    output wire o_toggle         // flips once per event
);

logic toggle_r = 1'b0;

always_ff @(posedge i_clk) begin : flip
    if (i_pulse) begin
        toggle_r <= ~toggle_r;
    end
end

assign o_toggle = toggle_r;

endmodule
