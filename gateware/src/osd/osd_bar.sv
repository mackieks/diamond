// -----------------------------------------------------------------------------
// osd_bar: one of osd_draw's drawing machines. Draws a setting's level as a row of
// cells, the ones below the level filled
//
// clock: i_clk is clk_lcd
//
// how it works: BAR_CELLS cells of BAR_PITCH columns each. A cell's columns come from
// the glyph ROM (a filled cell or an empty one); its last column is the gap to the next
// cell and is backdrop (o_gap). One request per clock; we stop at the window's right
// edge (!i_room)
// -----------------------------------------------------------------------------

module osd_bar (
    input  wire        i_clk,
    input  wire        i_line_start,        // one clock: a new line, stop

    input  wire        i_start,             // one clock (osd_draw's scan machine)
    input  wire [3:0]  i_level,             // the setting's value: cells to fill

    // ---- pixel requests (to osd_draw)
    input  wire        i_room,              // still inside the window
    output wire        o_busy,
    output wire        o_req,               // one column this clock
    output wire        o_gap,               // ... and it's the gap between two cells
    output wire [9:0]  o_col_addr           // its glyph ROM address
);

`include "osd_defs.vh"

typedef enum logic {BAR_IDLE, BAR_DRAW} bar_state_t;

bar_state_t bar_state    = BAR_IDLE;
logic [3:0] bar_cell     = 4'd0;     // the cell being drawn
logic [3:0] bar_col      = 4'd0;     // the column within it
logic [3:0] bar_level    = 4'd0;
logic [9:0] bar_col_addr = 10'd0;    // the next glyph ROM column

wire       bar_req   = (bar_state == BAR_DRAW) && i_room;
wire       bar_gap   = (bar_col == BAR_PITCH - 4'd1);    // the cell's last column
wire [3:0] next_cell = bar_cell + 4'd1;

always_ff @(posedge i_clk) begin : bar_machine
    if (i_line_start) begin
        // a new line ends whatever was being drawn
        bar_state <= BAR_IDLE;
    end else if (bar_state == BAR_IDLE) begin
        if (i_start) begin
            bar_level    <= i_level;
            bar_cell     <= 4'd0;
            bar_col      <= 4'd0;
            bar_col_addr <= (i_level != 4'd0) ? ICON_CELL_ON_START : ICON_CELL_OFF_START;
            bar_state    <= BAR_DRAW;
        end
    end else if (!bar_req) begin
        bar_state <= BAR_IDLE;                       // the right edge: the scan machine's tail
    end else if (bar_gap) begin
        // the cell is done: the next one, or the bar is done
        bar_col      <= 4'd0;
        bar_cell     <= next_cell;
        bar_col_addr <= (next_cell < bar_level) ? ICON_CELL_ON_START : ICON_CELL_OFF_START;
        if (bar_cell == BAR_CELLS - 4'd1) begin
            bar_state <= BAR_IDLE;
        end
    end else begin
        bar_col      <= bar_col + 4'd1;
        bar_col_addr <= bar_col_addr + 10'd1;
    end
end

// ============================================================ outputs
assign o_busy     = (bar_state != BAR_IDLE);
assign o_req      = bar_req;                // combinational
assign o_gap      = bar_gap;                // combinational
assign o_col_addr = bar_col_addr;

endmodule
