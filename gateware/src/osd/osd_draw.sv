// -----------------------------------------------------------------------------
// osd_draw: draws one line of an OSD window into the line buffer, from the window's
// element list in the layout RAM
//
// clock: i_clk is clk_lcd
//
// latency: a pixel is in the line buffer 3 clocks after its request (the request pipe).
// A line has to be drawn within one panel line; o_overrun says it wasn't (never, by
// design; checked in sim)
//
// how it works, from i_line_start:
//   1. the scan machine walks the window's element list (osd_memory's header has the
//      formats), sorted by x. For each element on this row it fills the backdrop up to
//      the element's x, then starts one of the drawing machines and waits for it:
//        osd_text: strings, enum values and icons, all drawn as glyph ROM columns
//        osd_bar:  a setting's level as filled and empty cells
//        osd_logo: the DIAMOND logo's dot columns
//        osd_fill: a white rule
//      After the last element it fills the backdrop to the window's right edge
//   2. whichever machine is drawing issues at most one pixel request per clock. Requests
//      go through a 2-clock pipe (the glyph ROM's read latency) into the line buffer
//   3. the memories are ours from i_line_start (o_render_busy) until the line is done
//
// naming: p1 / p2 are the request pipe's stages; el_ is the list element in the
// layout RAM's output, elem_ the element being drawn
// -----------------------------------------------------------------------------

module osd_draw #(
    parameter [9:0] LB_HALF = 10'd352,      // pixels in one line-buffer half
    parameter [1:0] READ_CLOCKS = 2'd2      // i_layout_data follows the address by this many clocks
)(
    input  wire        i_clk,

    // ---- the line to draw (osd_compositor)
    input  wire        i_line_start,        // one clock: draw line i_next_line now
    input  wire [9:0]  i_next_line,
    input  wire        i_in_menu,
    input  wire        i_in_overlay,
    input  wire        i_in_header,

    // ---- menu state (osd_menu)
    input  wire [2:0]  i_page,
    input  wire [2:0]  i_row,
    input  wire        i_grid,
    input  wire [2:0]  i_grid_cell,
    input  wire        i_confirm,
    input  wire [63:0] i_setting_values,    // display value of setting s at [4s +: 4]
    input  wire [5:0]  i_scan_modes,
    input  wire [9:0]  i_tests,             // self-test: 1 = heart

    // ---- the memories (osd_memory)
    output wire        o_render_busy,       // we're drawing: the addresses below count
    output wire [9:0]  o_glyph_addr,
    output wire [9:0]  o_layout_addr,
    input  wire [15:0] i_glyph_data,        // 1 clock after the address
    input  wire [17:0] i_layout_data_early, // 1 clock after the address
    input  wire [17:0] i_layout_data,       // 2 clocks after the address

    // ---- the drawn pixels, into the line buffer (osd_compositor)
    output wire        o_lbuf_we,
    output wire [9:0]  o_lbuf_addr,
    output wire [1:0]  o_lbuf_data,         // pixel class

    output wire        o_overrun            // a line wasn't finished in time (sticky)
);

`include "osd_defs.vh"

// ============================================================ constants
// ---- pixel requests
typedef enum logic [1:0] {REQ_BACKDROP, REQ_COLUMN, REQ_WHITE} request_kind_t;
// a pixel request, as it goes down the pipe
typedef struct packed {
    logic          valid;
    request_kind_t kind;        // what the pixel is
    logic [1:0]    px_class;    // REQ_COLUMN: the class of the column's set pixels
    logic [8:0]    x;           // window x
    logic [3:0]    row;         // pixel row within a glyph or icon column
    logic          half;        // the line-buffer half being drawn
} request_t;

// ---- the scan machine, per line
//   read the next element (word 0, then word 1 when it covers this row); KIND_END -> tail
//   gap: backdrop up to the element's x
//   start the element's drawing machine and wait until it's done (or hit the edge)
//   tail: backdrop to the window's right edge, then let the request pipe drain
// Reading the layout RAM: the state that sets the address also sets scan_wait, and the
// machine sits out that many clocks before the next state uses the data
typedef enum logic [3:0] {
    SCAN_IDLE,
    SCAN_READ,     // read the element's word 0
    SCAN_WORD0,    // row, height, kind: on this row?
    SCAN_WORD1,    // x and argument
    SCAN_GAP,      // backdrop up to the element's x
    SCAN_START,    // start the element's drawing machine
    SCAN_DRAWING,  // wait for it
    SCAN_TAIL,     // backdrop to the right edge
    SCAN_DRAIN,    // the request pipe drains (the glyph ROM stays ours)
    SCAN_DONE
} scan_state_t;

// ============================================================ declarations
logic       render_busy = 1'b0;     // the memories are ours
logic       overrun     = 1'b0;
logic [9:0] glyph_addr  = 10'd0;    // the column being requested (column_fetch)

// ---- pixel requests: one per clock, through a 2-clock pipe into the line buffer
request_t   request;                     // this clock's (pixel_request)
request_t   p1         = '0;             // ... one clock later
request_t   p2         = '0;             // ... two clocks later
logic [8:0] req_x      = 9'd0;           // window x of the next request
logic       write_half = 1'b0;           // the line-buffer half being drawn
logic [3:0] req_row    = 4'd0;           // pixel row within a glyph or icon column
logic       lbuf_we    = 1'b0;
logic [9:0] lbuf_addr  = 10'd0;
logic [1:0] lbuf_data  = 2'd0;

// ---- scan machine: walks the element list
scan_state_t scan_state       = SCAN_IDLE;
logic [1:0]  scan_wait        = 2'd0;     // clocks until i_layout_data is the word addressed
logic [9:0]  scan_layout_addr = 10'd0;
logic [9:0]  elem_ptr         = 10'd0;    // word 0 of the element being read
logic [8:0]  win_row          = 9'd0;     // row within the window being drawn
logic [8:0]  win_width        = 9'd0;
logic [3:0]  elem_kind        = 4'd0;
logic [5:0]  elem_row         = 6'd0;     // row within the element
logic [8:0]  elem_x           = 9'd0;
logic [8:0]  elem_arg         = 9'd0;

// ---- the drawing machines
wire text_busy;
wire bar_busy;
wire logo_busy;
wire fill_busy;
// a pixel this clock
wire       text_req;
wire       bar_req;
wire       logo_req;
wire       fill_req;
wire [9:0] text_layout_addr;
wire [9:0] logo_layout_addr;
// glyph ROM column of the request
wire [9:0] text_col_addr;
wire [9:0] bar_col_addr;
wire [1:0] text_class;
wire       bar_gap;
wire       logo_dot;

// ============================================================ request pipe
// a request issued in clock t has its glyph ROM address in glyph_addr during t + 1; the
// column word is in i_glyph_data during t + 2, when stage p2 writes the pixel
always_ff @(posedge i_clk) begin : request_pipe
    p1 <= request;
    p2 <= p1;

    lbuf_we   <= p2.valid;
    lbuf_addr <= p2.half ? p2.x + LB_HALF : p2.x;
    case (p2.kind)
        REQ_COLUMN: lbuf_data <= i_glyph_data[p2.row] ? p2.px_class : PX_BACKDROP;
        REQ_WHITE:  lbuf_data <= PX_WHITE;
        default:    lbuf_data <= PX_BACKDROP;
    endcase
end

// ============================================================ the element list's words
// word 0 of a list element: the row it starts on, its height and its kind
wire [8:0] el_row    = i_layout_data[8:0];
wire [4:0] el_height = i_layout_data[13:9];
wire [3:0] el_kind   = i_layout_data[17:14];
// the logo is taller than the 5-bit height field allows, so its height is fixed
wire [9:0] el_rows   = (el_kind == KIND_LOGO) ? LOGO_HEIGHT : el_height;
wire       el_on_row = (win_row >= el_row) && (win_row < el_row + el_rows);
// word 1: x and argument
wire [8:0] el_x   = i_layout_data[8:0];
wire [8:0] el_arg = i_layout_data[17:9];

// ============================================================ the element being drawn
// the display value of setting id: its 4 bits in the settings bus
function [3:0] setting_value(input [63:0] values, input [3:0] id);
    setting_value = values[4 * id +: 4];
endfunction

// what an element's argument is depends on its kind
wire [2:0] arg_row     = elem_arg[2:0];    // a cursor: the menu row it marks
wire [2:0] arg_cell    = elem_arg[2:0];    // a circle or a check box: its scan-mode grid cell
wire [3:0] arg_setting = elem_arg[3:0];    // a bar: its setting
wire [3:0] arg_test    = elem_arg[3:0];    // a self-test heart: its test

// a bar's setting is its argument; an enum's is named by its table's first word, which
// osd_text reads
wire [3:0] elem_setting = setting_value(i_setting_values, arg_setting);
wire [3:0] enum_value   = setting_value(i_setting_values, i_layout_data[3:0]);

// is it visible right now?
logic       elem_visible;
always_comb begin : element_visibility
    case (elem_kind)
        KIND_CURSOR:  elem_visible = !i_grid && (i_row == arg_row);
        KIND_CIRCLE:  elem_visible = i_grid && (i_grid_cell == arg_cell);
        KIND_CONFIRM: elem_visible = i_confirm;
        KIND_ICON:    elem_visible = 1'b0;
        default:      elem_visible = 1'b1;
    endcase
end

// first column, width and colour class of the icon-like kinds
logic [9:0] icon_start;
logic [4:0] icon_width;
logic [1:0] icon_class;
always_comb begin : icon_select
    icon_start = ICON_CURSOR_START;
    icon_width = ICON_CURSOR_WIDTH;
    icon_class = ICON_CURSOR_CLASS;
    case (elem_kind)
        KIND_CIRCLE: begin
            icon_start = ICON_CIRCLE_START;
            icon_width = ICON_CIRCLE_WIDTH;
            icon_class = ICON_CIRCLE_CLASS;
        end
        KIND_CHECK: begin
            if (i_scan_modes[arg_cell]) begin
                icon_start = ICON_CHECK_START;
                icon_width = ICON_CHECK_WIDTH;
                icon_class = ICON_CHECK_CLASS;
            end else begin
                icon_start = ICON_CROSS_START;
                icon_width = ICON_CROSS_WIDTH;
                icon_class = ICON_CROSS_CLASS;
            end
        end
        KIND_TEST: begin
            if (i_tests[arg_test]) begin
                icon_start = ICON_HEART_START;
                icon_width = ICON_HEART_WIDTH;
                icon_class = ICON_HEART_CLASS;
            end else begin
                icon_start = ICON_XBLUE_START;
                icon_width = ICON_XBLUE_WIDTH;
                icon_class = ICON_XBLUE_CLASS;
            end
        end
        default: begin
            // the cursor, set above
        end
    endcase
end

// ============================================================ the drawing machines
// the scan machine starts one by entering SCAN_START with a visible element: that
// machine leaves its idle state in the same clock the scan machine moves on to
// SCAN_DRAWING, which then waits until every drawing machine is idle again
wire starting     = (scan_state == SCAN_START) && elem_visible;
wire start_string     = starting && ((elem_kind == KIND_TEXT_VERDANA) ||
                                     (elem_kind == KIND_CONFIRM) ||
                                     (elem_kind == KIND_TEXT_PUREPROG));
wire elem_is_pureprog = (elem_kind == KIND_TEXT_PUREPROG);    // or Verdana
wire start_enum       = starting && (elem_kind == KIND_ENUM);
wire start_icon       = starting && ((elem_kind == KIND_CURSOR) || (elem_kind == KIND_CIRCLE) ||
                                     (elem_kind == KIND_CHECK) || (elem_kind == KIND_TEST));
wire start_bar        = starting && (elem_kind == KIND_BAR);
wire start_logo       = starting && (elem_kind == KIND_LOGO);
wire start_fill       = starting && (elem_kind == KIND_RULE);
wire start_any        = start_string || start_enum || start_icon || start_bar || start_logo ||
                        start_fill;
wire drawing_busy = text_busy || bar_busy || logo_busy || fill_busy;

wire room = (req_x < win_width);       // still inside the window

osd_text #(
    .READ_CLOCKS (READ_CLOCKS)
) u_text (
    .i_clk          (i_clk),
    .i_line_start   (i_line_start),
    .i_start_string (start_string),
    .i_start_enum   (start_enum),
    .i_start_icon   (start_icon),
    .i_pureprog     (elem_is_pureprog),
    .i_elem_arg     (elem_arg),
    .i_icon_start   (icon_start),
    .i_icon_width   (icon_width),
    .i_icon_class   (icon_class),
    .i_enum_value   (enum_value),
    .o_layout_addr  (text_layout_addr),
    .i_layout_data  (i_layout_data),
    .i_room         (room),
    .o_busy         (text_busy),
    .o_req          (text_req),
    .o_col_addr     (text_col_addr),
    .o_class        (text_class)
);

osd_bar u_bar (
    .i_clk        (i_clk),
    .i_line_start (i_line_start),
    .i_start      (start_bar),
    .i_level      (elem_setting),
    .i_room       (room),
    .o_busy       (bar_busy),
    .o_req        (bar_req),
    .o_gap        (bar_gap),
    .o_col_addr   (bar_col_addr)
);

osd_logo #(
    .READ_CLOCKS (READ_CLOCKS)
) u_logo (
    .i_clk               (i_clk),
    .i_line_start        (i_line_start),
    .i_start             (start_logo),
    .i_elem_row          (elem_row),
    .o_layout_addr       (logo_layout_addr),
    .i_layout_data_early (i_layout_data_early),
    .i_room              (room),
    .o_busy              (logo_busy),
    .o_req               (logo_req),
    .o_dot               (logo_dot)
);

osd_fill u_fill (
    .i_clk        (i_clk),
    .i_line_start (i_line_start),
    .i_start      (start_fill),
    .i_length     (elem_arg),
    .i_room       (room),
    .o_busy       (fill_busy),
    .o_req        (fill_req)
);

// the layout RAM's address comes from whichever machine is reading it
wire [9:0] layout_addr = text_busy ? text_layout_addr :
                         logo_busy ? logo_layout_addr : scan_layout_addr;

// ============================================================ pixel requests
// the scan machine's own: the backdrop before an element and after the last one
wire scan_req = ((scan_state == SCAN_GAP) && room && (req_x < elem_x)) ||
                ((scan_state == SCAN_TAIL) && room);

// this clock's request (only one machine is ever drawing)
always_comb begin : pixel_request
    request.valid    = scan_req || text_req || bar_req || logo_req || fill_req;
    request.kind     = REQ_BACKDROP;
    request.px_class = PX_WHITE;
    request.x        = req_x;
    request.row      = req_row;
    request.half     = write_half;
    if (text_req) begin
        request.kind     = REQ_COLUMN;
        request.px_class = text_class;
    end else if (bar_req) begin
        if (!bar_gap) begin
            request.kind = REQ_COLUMN;
        end
    end else if (logo_req) begin
        if (logo_dot) begin
            request.kind = REQ_WHITE;
        end
    end else if (fill_req) begin
        request.kind = REQ_WHITE;
    end
end

// the next request's x; a new line starts at the window's left edge, in the half that
// isn't being shown
always_ff @(posedge i_clk) begin : request_position
    if (i_line_start) begin
        req_x      <= 9'd0;
        write_half <= i_next_line[0];
    end else if (request.valid) begin
        req_x <= req_x + 9'd1;
    end
end

// the glyph ROM address of the column being requested: its word arrives with the
// request in stage p2
always_ff @(posedge i_clk) begin : column_fetch
    if (text_req) begin
        glyph_addr <= text_col_addr;
    end else if (bar_req) begin
        glyph_addr <= bar_col_addr;
    end
end

// ============================================================ scan machine
// read a word of the element list, for next_state to use
task automatic read_layout(input [9:0] addr, input scan_state_t next_state);
    begin
        scan_layout_addr <= addr;
        scan_wait        <= READ_CLOCKS;
        scan_state       <= next_state;
    end
endtask

always_ff @(posedge i_clk) begin : scan_machine
    if (i_line_start) begin
        // a new line: pick the window and its list, or idle if it has no window
        scan_wait <= 2'd0;
        if (i_in_menu || i_in_overlay) begin
            render_busy <= 1'b1;
            if (!i_in_menu) begin
                elem_ptr <= LIST_OVERLAY;
            end else if (i_in_header) begin
                elem_ptr <= LIST_HEADER;
            end else begin
                elem_ptr <= page_list(i_page);
            end
            win_row    <= i_in_menu ? i_next_line - OSD_WIN_Y : i_next_line - OSD_OVERLAY_Y;
            win_width  <= i_in_menu ? OSD_WIN_W : OSD_OVERLAY_W;
            scan_state <= SCAN_READ;
        end else begin
            render_busy <= 1'b0;
            scan_state  <= SCAN_IDLE;
        end
    end else if (scan_wait != 2'd0) begin
        scan_wait <= scan_wait - 2'd1;
    end else begin
        case (scan_state)
            SCAN_IDLE: ;

            // the element list: 3 clocks for each element off this row
            SCAN_READ: begin
                read_layout(elem_ptr, SCAN_WORD0);
            end
            SCAN_WORD0: begin
                elem_kind <= el_kind;
                elem_row  <= win_row[5:0] - el_row[5:0];
                if (el_kind == KIND_END) begin
                    scan_state <= SCAN_TAIL;
                end else if (el_kind == KIND_FOOTER) begin
                    // the end of a page's own list: the footer's list is next
                    elem_ptr <= LIST_FOOTER;
                    read_layout(LIST_FOOTER, SCAN_WORD0);
                end else if (el_on_row) begin
                    read_layout(elem_ptr + 10'd1, SCAN_WORD1);
                end else begin
                    elem_ptr <= elem_ptr + 10'd2;
                    read_layout(elem_ptr + 10'd2, SCAN_WORD0);
                end
            end
            SCAN_WORD1: begin
                elem_x     <= el_x;
                elem_arg   <= el_arg;
                req_row    <= elem_row[3:0];
                elem_ptr   <= elem_ptr + 10'd2;
                scan_state <= SCAN_GAP;
            end
            SCAN_GAP: begin
                if (!scan_req) begin
                    if (room) begin
                        scan_state <= SCAN_START;
                    end else begin
                        scan_state <= SCAN_TAIL;
                    end
                end
            end
            SCAN_START: begin
                // an invisible element (a cursor on another row, say) draws nothing
                if (start_any) begin
                    scan_state <= SCAN_DRAWING;
                end else begin
                    scan_state <= SCAN_READ;
                end
            end
            SCAN_DRAWING: begin
                // a drawing machine that ran into the right edge leaves the rest to the tail
                if (!drawing_busy) begin
                    if (room) begin
                        scan_state <= SCAN_READ;
                    end else begin
                        scan_state <= SCAN_TAIL;
                    end
                end
            end

            // the end of the line
            SCAN_TAIL: begin
                if (!room) begin
                    scan_state <= SCAN_DRAIN;
                end
            end
            SCAN_DRAIN: begin
                scan_state <= SCAN_DONE;
            end
            SCAN_DONE: begin
                render_busy <= 1'b0;
                scan_state  <= SCAN_IDLE;
            end
            default: begin
                scan_state <= SCAN_IDLE;
            end
        endcase
    end
end

// a line that starts while the one before is still being drawn: that one wasn't finished
always_ff @(posedge i_clk) begin : overrun_flag
    if (i_line_start && render_busy) begin
        overrun <= 1'b1;
    end
end

// ============================================================ outputs
assign o_render_busy = render_busy;
assign o_glyph_addr  = glyph_addr;
assign o_layout_addr = layout_addr;         // combinational: the reading machine's address
assign o_lbuf_we     = lbuf_we;
assign o_lbuf_addr   = lbuf_addr;
assign o_lbuf_data   = lbuf_data;
assign o_overrun     = overrun;

endmodule
