// -----------------------------------------------------------------------------
// osd_fill: one of osd_draw's drawing machines. Draws a white rule: i_length white
// pixels, one request per clock, stopping at the window's right edge (!i_room)
//
// clock: i_clk is clk_lcd
// -----------------------------------------------------------------------------

module osd_fill (
    input  wire        i_clk,
    input  wire        i_line_start,        // one clock: a new line, stop

    input  wire        i_start,             // one clock (osd_draw's scan machine)
    input  wire [8:0]  i_length,            // pixels

    // ---- pixel requests (to osd_draw)
    input  wire        i_room,              // still inside the window
    output wire        o_busy,
    output wire        o_req                // one white pixel this clock
);

typedef enum logic {FILL_IDLE, FILL_DRAW} fill_state_t;

fill_state_t fill_state = FILL_IDLE;
logic [8:0]  fill_left  = 9'd0;    // pixels still to draw

wire fill_req = (fill_state == FILL_DRAW) && i_room && (fill_left != 9'd0);
// the last pixel goes out in this clock, or already has
wire last_out = (fill_left == 9'd0) || (fill_left == 9'd1 && fill_req);

always_ff @(posedge i_clk) begin : fill_machine
    if (i_line_start) begin
        // a new line ends whatever was being drawn
        fill_state <= FILL_IDLE;
    end else if (fill_state == FILL_IDLE) begin
        if (i_start) begin
            fill_left  <= i_length;
            fill_state <= FILL_DRAW;
        end
    end else begin
        if (fill_req) begin
            fill_left <= fill_left - 9'd1;
        end
        if (!i_room || last_out) begin
            fill_state <= FILL_IDLE;
        end
    end
end

// ============================================================ outputs
assign o_busy = (fill_state != FILL_IDLE);
assign o_req  = fill_req;                   // combinational

endmodule
