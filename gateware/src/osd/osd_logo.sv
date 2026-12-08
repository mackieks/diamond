// -----------------------------------------------------------------------------
// osd_logo: one of osd_draw's drawing machines. Draws one row of the DIAMOND logo,
// which is made of dots
//
// clock: i_clk is clk_lcd
//
// how it works: the logo is LOGO_COLUMNS columns of dots. A dot is 2 pixels wide and 2
// rows high; dot rows are LOGO_DOT_PITCH rows apart. Each column has a word in the layout
// RAM: which of its 12 dot rows are lit, and how wide the gap to the next column is. Per
// column we issue 2 requests for the dot (white if this row has a lit dot, else
// backdrop) and then the gap's (backdrop), while the next column's word is read. We stop
// at the window's right edge (!i_room)
//
// reading the layout RAM: the first column's word is waited for (wait_left); the others
// are addressed with a column's first pixel and are there by its last
// -----------------------------------------------------------------------------

module osd_logo #(
    parameter [1:0] READ_CLOCKS = 2'd2      // clocks to wait for a layout RAM word
)(
    input  wire        i_clk,
    input  wire        i_line_start,        // one clock: a new line, stop

    input  wire        i_start,             // one clock (osd_draw's scan machine)
    input  wire [5:0]  i_elem_row,          // the row of the logo to draw

    // ---- the layout RAM (osd_memory)
    output wire [9:0]  o_layout_addr,
    input  wire [17:0] i_layout_data_early, // 1 clock after the address

    // ---- pixel requests (to osd_draw)
    input  wire        i_room,              // still inside the window
    output wire        o_busy,
    output wire        o_req,               // one pixel this clock
    output wire        o_dot                // ... and it's white
);

`include "osd_defs.vh"

// ============================================================ constants
typedef enum logic [1:0] {
    LOGO_IDLE,
    LOGO_MASK,  // the first column's word
    LOGO_DOTS
} logo_state_t;

// ============================================================ declarations
logo_state_t logo_state       = LOGO_IDLE;
logic [1:0]  wait_left        = 2'd0;    // clocks until the first column's word is there
logic [9:0]  logo_layout_addr = 10'd0;
logic [5:0]  logo_col         = 6'd0;    // dot column
logic [2:0]  logo_px          = 3'd0;    // pixel within the dot column and its gap
logic [2:0]  logo_gap         = 3'd0;
logic [11:0] logo_mask        = 12'd0;

// ============================================================ functions
// the gap after a logo dot column, in pixels, from its 2-bit code
function [2:0] logo_gap_px(input [1:0] code);
    case (code)
        2'd0:    logo_gap_px = 3'd1;
        2'd1:    logo_gap_px = 3'd3;
        2'd2:    logo_gap_px = 3'd4;
        default: logo_gap_px = 3'd0;
    endcase
endfunction

// ============================================================ the machine
// a column's word: which of the 12 dot rows are lit, and the gap after the column
wire [11:0] logo_mask_word = i_layout_data_early[11:0];
wire [1:0]  logo_gap_code  = i_layout_data_early[13:12];

// the dot row this row of the logo is in, and whether it's one of the dot's two rows:
// dot rows are LOGO_DOT_PITCH rows apart, and a dot covers the first two of them
logic       row_lit;
logic [3:0] dot_row;
always_comb begin : logo_row
    row_lit = 1'b0;
    dot_row = 4'd0;
    for (int k = 0; k < LOGO_DOT_ROWS; k = k + 1) begin
        if (i_elem_row == LOGO_DOT_PITCH * k || i_elem_row == LOGO_DOT_PITCH * k + 1) begin
            row_lit = 1'b1;
            dot_row = k[3:0];
        end
    end
end

wire       logo_req = (logo_state == LOGO_DOTS) && i_room;
// a dot is the first two pixels of its column, on a lit row
wire       logo_dot = (logo_px < 3'd2) && row_lit && logo_mask[dot_row];

always_ff @(posedge i_clk) begin : logo_machine
    if (i_line_start) begin
        // a new line ends whatever was being drawn
        logo_state <= LOGO_IDLE;
        wait_left  <= 2'd0;
    end else if (wait_left != 2'd0) begin
        wait_left <= wait_left - 2'd1;
    end else begin
        case (logo_state)
            LOGO_IDLE: begin
                if (i_start) begin
                    logo_layout_addr <= LOGO_BASE;
                    logo_col         <= 6'd0;
                    wait_left        <= READ_CLOCKS;
                    logo_state       <= LOGO_MASK;
                end
            end
            LOGO_MASK: begin
                logo_mask  <= logo_mask_word;
                logo_gap   <= logo_gap_px(logo_gap_code);
                logo_px    <= 3'd0;
                logo_state <= LOGO_DOTS;
            end
            LOGO_DOTS: begin
                if (logo_req) begin
                    logo_px <= logo_px + 3'd1;
                    if (logo_px == 3'd0) begin
                        // the next column's word
                        logo_layout_addr <= LOGO_BASE + logo_col + 10'd1;
                    end
                    if (logo_px == 3'd1 + logo_gap) begin
                        if (logo_col == LOGO_COLUMNS - 6'd1) begin
                            logo_state <= LOGO_IDLE;
                        end else begin
                            logo_col  <= logo_col + 6'd1;
                            logo_px   <= 3'd0;
                            logo_mask <= logo_mask_word;
                            logo_gap  <= logo_gap_px(logo_gap_code);
                        end
                    end
                end else begin
                    logo_state <= LOGO_IDLE;         // the right edge: the scan machine's tail
                end
            end
            default: begin
                logo_state <= LOGO_IDLE;
            end
        endcase
    end
end

// ============================================================ outputs
assign o_layout_addr = logo_layout_addr;
assign o_busy        = (logo_state != LOGO_IDLE);
assign o_req         = logo_req;            // combinational
assign o_dot         = logo_dot;            // combinational

endmodule
