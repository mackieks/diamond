// -----------------------------------------------------------------------------
// osd_text: one of osd_draw's drawing machines. Draws a string, an enum setting's
// value, or an icon, as columns of the glyph ROM
//
// clock: i_clk is clk_lcd
//
// latency: one request per clock while a glyph's columns go out; between glyphs the
// lookups take a few clocks (a layout RAM read is READ_CLOCKS clocks)
//
// how it works:
//   a string is words of three 6-bit glyph ids in the layout RAM, ended by GLYPH_END.
//     Verdana glyphs have different widths: the glyph's first column and width come from
//     an index in the layout RAM. PureProg glyphs all have PUREPROG_ADVANCE columns, at
//     id * PUREPROG_ADVANCE
//   an enum's table in the layout RAM names its setting, then has one string address per
//     value: we read the setting's id, osd_draw gives that setting's value
//     (i_enum_value), and we read that value's string address and draw the string
//   an icon is columns straight from the glyph ROM: osd_draw says where and how many
//   every column is one request (o_req) with its glyph ROM address (o_col_addr); osd_draw
//     turns it into a pixel. We stop at the window's right edge (!i_room)
//   reading the layout RAM: the state that sets the address also sets wait_left, and
//     the machine sits out that many clocks before the next state uses the data
// -----------------------------------------------------------------------------

module osd_text #(
    parameter [1:0] READ_CLOCKS = 2'd2      // i_layout_data follows the address by this many clocks
)(
    input  wire        i_clk,
    input  wire        i_line_start,        // one clock: a new line, stop

    // ---- start (one clock, from osd_draw's scan machine), and what to draw
    input  wire        i_start_string,
    input  wire        i_start_enum,
    input  wire        i_start_icon,
    input  wire        i_pureprog,          // the string is in PureProg, not Verdana
    input  wire [8:0]  i_elem_arg,          // string or enum table, as an offset
    input  wire [9:0]  i_icon_start,        // the icon's first glyph ROM column
    input  wire [4:0]  i_icon_width,
    input  wire [1:0]  i_icon_class,        // its pixel class
    input  wire [3:0]  i_enum_value,        // the value of the setting i_layout_data[3:0] names

    // ---- the layout RAM (osd_memory)
    output wire [9:0]  o_layout_addr,
    input  wire [17:0] i_layout_data,       // READ_CLOCKS after the address

    // ---- pixel requests (to osd_draw)
    input  wire        i_room,              // still inside the window
    output wire        o_busy,
    output wire        o_req,               // one column this clock
    output wire [9:0]  o_col_addr,          // its glyph ROM address
    output wire [1:0]  o_class              // its pixel class
);

`include "osd_defs.vh"

// ============================================================ constants
typedef enum logic [2:0] {
    TEXT_IDLE,
    TEXT_STR_READ,      // read a string word
    TEXT_STR_WORD,      // three glyph ids: start the first
    TEXT_VGLYPH_INDEX,  // a Verdana glyph's first column and width
    TEXT_COLUMNS,       // glyph or icon columns from the glyph ROM
    TEXT_ENUM_SETTING,  // which setting: read its value's string address
    TEXT_ENUM_STRING    // the string address: draw the string
} text_state_t;

// ============================================================ declarations
text_state_t text_state       = TEXT_IDLE;
logic [1:0]  wait_left        = 2'd0;     // clocks until i_layout_data is the word addressed
logic [9:0]  text_layout_addr = 10'd0;
logic [9:0]  str_ptr          = 10'd0;    // string word
logic [11:0] str_rest         = 12'd0;    // glyph ids 1 and 2 of that word
logic [1:0]  glyph_idx        = 2'd0;     // glyph of the word being drawn
logic        font_verdana     = 1'b0;     // Verdana (index in the layout RAM) or PureProg (mono)
logic        is_icon          = 1'b0;
logic [9:0]  text_col_addr    = 10'd0;    // the next glyph ROM column
logic [4:0]  cols_left        = 5'd0;
logic [1:0]  col_class        = 2'd1;

// ============================================================ the layout RAM's words
// a string word: three glyph ids
wire [5:0] str_glyph0   = i_layout_data[5:0];
// a Verdana index word: first column and width
wire [9:0] vglyph_start = i_layout_data[9:0];
wire [4:0] vglyph_width = i_layout_data[14:10];
// an enum table: its first word names the setting, one string address per value follows
wire [9:0] enum_table   = ENUM_TABLES_BASE + i_elem_arg;

// ============================================================ the machine
wire text_req = (text_state == TEXT_COLUMNS) && i_room && (cols_left != 5'd0);
// the string word's next glyph id
wire [5:0] next_glyph = (glyph_idx == 2'd0) ? str_rest[5:0] : str_rest[11:6];
// the glyph's last column goes out in this clock, or already has
wire last_column_out = (cols_left == 5'd0) || (cols_left == 5'd1 && text_req);

// read a layout RAM word, for next_state to use
task automatic read_layout(input [9:0] addr, input text_state_t next_state);
    begin
        text_layout_addr <= addr;
        wait_left        <= READ_CLOCKS;
        text_state       <= next_state;
    end
endtask

// start drawing a glyph: Verdana looks up its columns in the layout RAM, PureProg has
// PUREPROG_ADVANCE columns per glyph, one glyph after the other (math_pkg says why the
// multiply isn't written with a *)
task automatic start_glyph(input [8:0] id);
    begin
        if (font_verdana) begin
            read_layout(VERDANA_INDEX_BASE + id, TEXT_VGLYPH_INDEX);
        end else begin
            text_col_addr <= PUREPROG_BASE + math_pkg::times_const(id, PUREPROG_ADVANCE);
            cols_left     <= PUREPROG_ADVANCE;
            col_class     <= PX_WHITE;
            text_state    <= TEXT_COLUMNS;
        end
    end
endtask

always_ff @(posedge i_clk) begin : text_machine
    if (i_line_start) begin
        // a new line ends whatever was being drawn
        text_state <= TEXT_IDLE;
        wait_left  <= 2'd0;
    end else if (wait_left != 2'd0) begin
        wait_left <= wait_left - 2'd1;
    end else begin
        case (text_state)
            TEXT_IDLE: begin
                if (i_start_string) begin
                    font_verdana <= !i_pureprog;
                    is_icon      <= 1'b0;
                    str_ptr      <= STRINGS_BASE + i_elem_arg;
                    text_state   <= TEXT_STR_READ;
                end else if (i_start_enum) begin
                    is_icon <= 1'b0;
                    read_layout(enum_table, TEXT_ENUM_SETTING);
                end else if (i_start_icon) begin
                    is_icon       <= 1'b1;
                    text_col_addr <= i_icon_start;
                    cols_left     <= i_icon_width;
                    col_class     <= i_icon_class;
                    text_state    <= TEXT_COLUMNS;
                end
            end

            // ---- strings: a word of three glyph ids at a time
            TEXT_STR_READ: begin
                read_layout(str_ptr, TEXT_STR_WORD);
            end
            TEXT_STR_WORD: begin
                str_rest  <= i_layout_data[17:6];
                glyph_idx <= 2'd0;
                if (str_glyph0 == GLYPH_END) begin
                    text_state <= TEXT_IDLE;
                end else begin
                    start_glyph(str_glyph0);
                end
            end
            TEXT_VGLYPH_INDEX: begin
                text_col_addr <= vglyph_start;
                cols_left     <= vglyph_width;
                col_class     <= PX_WHITE;
                text_state    <= TEXT_COLUMNS;
            end
            TEXT_COLUMNS: begin
                if (text_req) begin
                    text_col_addr <= text_col_addr + 10'd1;
                    cols_left     <= cols_left - 5'd1;
                end
                if (!i_room) begin
                    text_state <= TEXT_IDLE;        // the right edge: the scan machine's tail
                end else if (last_column_out) begin
                    // next glyph, next string word, or done
                    if (is_icon) begin
                        text_state <= TEXT_IDLE;
                    end else if (glyph_idx == 2'd2) begin
                        str_ptr    <= str_ptr + 10'd1;
                        text_state <= TEXT_STR_READ;
                    end else begin
                        glyph_idx <= glyph_idx + 2'd1;
                        if (next_glyph == GLYPH_END) begin
                            text_state <= TEXT_IDLE;
                        end else begin
                            start_glyph(next_glyph);
                        end
                    end
                end
            end

            // ---- enum: the table's first word names the setting; its value picks the string
            TEXT_ENUM_SETTING: begin
                // i_layout_data = the setting's id; its values' string addresses follow that word
                read_layout(enum_table + 10'd1 + i_enum_value, TEXT_ENUM_STRING);
            end
            TEXT_ENUM_STRING: begin
                font_verdana <= 1'b1;
                str_ptr      <= STRINGS_BASE + i_layout_data[9:0];
                text_state   <= TEXT_STR_READ;
            end
            default: begin
                text_state <= TEXT_IDLE;
            end
        endcase
    end
end

// ============================================================ outputs
assign o_layout_addr = text_layout_addr;
assign o_busy        = (text_state != TEXT_IDLE);
assign o_req         = text_req;            // combinational
assign o_col_addr    = text_col_addr;
assign o_class       = col_class;

endmodule
