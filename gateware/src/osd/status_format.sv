// -----------------------------------------------------------------------------
// status_format: writes the Status page's and the footer's live text. It runs a small
// program from the layout RAM (written by tools/osd_gen.py at FORMAT_BASE) that says
// what goes into each live string
//
// clock: i_clk is clk_lcd. It runs once a frame in the renderer's idle time, from
// i_start, and is done long before the renderer needs the layout RAM again
//
// the program's operations, one word each:
//   ORG   start writing at a live string
//   LIT   one glyph (optionally only with a valid input; optionally an i / p letter: one
//         glyph when interlaced, another when not)
//   NUM   a value as decimal digits (status_number prints it; status_values has it)
//   STR   copy a string
//   END   end the live string
//   JZ    jump if a condition is false; JMP; STOP
//
// how it works:
//   fetch a word, execute it, fetch the next. Glyph ids are collected three to a word
//     and written to the live string (put_glyph)
//   reading the layout RAM: the state that sets the address also sets wait_left, and
//     the machine sits out that many clocks before the next state uses the data
// -----------------------------------------------------------------------------

module status_format #(
    parameter [1:0] READ_CLOCKS = 2'd2      // i_layout_data follows the address by this many clocks
)(
    input  wire        i_clk,
    input  wire        i_start,             // one clock: the values are ready, write the text
    output wire        o_busy,

    // ---- the values (status_values)
    output wire [4:0]  o_value_id,          // the value NUM asks for ...
    input  wire [15:0] i_value,             // ... and that value
    output wire [3:0]  o_condition_id,      // the condition JZ asks for ...
    input  wire        i_condition,         // ... and whether it holds
    input  wire        i_valid,             // there is a valid input
    input  wire        i_interlaced,

    // ---- the number printer (status_number)
    output wire        o_number_start,      // one clock: print i_value
    output wire [1:0]  o_number_decimals,
    input  wire        i_number_glyph_valid,
    input  wire [5:0]  i_number_glyph,
    input  wire        i_number_last,

    // ---- the layout RAM (osd_render's port for osd_status)
    output wire [9:0]  o_layout_addr,
    input  wire [17:0] i_layout_data,       // READ_CLOCKS after the address
    output wire        o_layout_we,
    output wire [9:0]  o_layout_waddr,
    output wire [17:0] o_layout_wdata
);

`include "osd_defs.vh"

// ============================================================ constants
typedef enum logic [2:0] {
    FMT_IDLE,
    FMT_FETCH,      // read the next operation
    FMT_EXEC,       // do it
    FMT_NUMBER,     // NUM: the number printer's glyphs
    FMT_STR_FIRST,  // STR: a string word's first glyph
    FMT_STR_REST    // ... and its other two
} fmt_state_t;

// ============================================================ declarations
fmt_state_t  fmt_state      = FMT_IDLE;
logic [1:0]  wait_left      = 2'd0;     // clocks until i_layout_data is the word addressed
logic [9:0]  layout_addr_r  = 10'd0;
logic [9:0]  prog_ptr       = 10'd0;    // the next operation
logic [9:0]  live_ptr       = 10'd0;    // the live string word being written
logic [1:0]  glyphs_held    = 2'd0;     // glyph ids waiting in glyph_buf (three per word)
logic [11:0] glyph_buf      = 12'd0;
logic [17:0] str_word       = 18'd0;    // STR: the word being copied
logic [1:0]  str_glyph      = 2'd0;     // ... and its glyph
logic        layout_we_r    = 1'b0;
logic [9:0]  layout_waddr_r = 10'd0;
logic [17:0] layout_wdata_r = 18'd0;

// ============================================================ an operation word
// the operation, and an argument whose fields depend on it
wire [3:0]  op_code             = i_layout_data[17:14];
wire [13:0] op_arg              = i_layout_data[13:0];
wire        op_needs_valid      = op_arg[13];      // LIT, NUM, STR: only with a valid input
wire        op_interlace_letter = op_arg[12];      // LIT: one of two glyphs, by interlace
wire [5:0]  op_glyph            = op_arg[5:0];     // LIT: the glyph (the interlaced one)
wire [5:0]  op_glyph_prog       = op_arg[11:6];    // LIT: the progressive one
wire [4:0]  op_value            = op_arg[4:0];     // NUM: which value
wire [1:0]  op_decimals         = op_arg[6:5];     // NUM: digits after the point
wire [9:0]  op_string           = op_arg[9:0];     // ORG, STR: a string, as a word offset
wire [3:0]  op_condition        = op_arg[3:0];     // JZ: the condition
wire [9:0]  op_jz_target        = op_arg[13:4];    // JZ: where to go if it's false
wire [9:0]  op_jmp_target       = op_arg[9:0];     // JMP
wire        op_allowed          = !op_needs_valid || i_valid;

wire       executing    = (fmt_state == FMT_EXEC) && (wait_left == 2'd0);
wire       start_number = executing && (op_code == OP_NUM) && op_allowed;
wire [5:0] lit_glyph    = (op_interlace_letter && !i_interlaced) ? op_glyph_prog : op_glyph;
// STR: the word's second or third glyph
wire [5:0] str_next  = (str_glyph == 2'd1) ? str_word[11:6] : str_word[17:12];

// the live string's last word: the glyphs held, then GLYPH_ENDs
logic [17:0] end_word;
always_comb begin : last_word
    case (glyphs_held)
        2'd2:    end_word = {GLYPH_END, glyph_buf};
        2'd1:    end_word = {GLYPH_END, GLYPH_END, glyph_buf[5:0]};
        default: end_word = {GLYPH_END, GLYPH_END, GLYPH_END};
    endcase
end

// ============================================================ tasks
// put a glyph id: three make a word, which goes to the live string
task automatic put_glyph(input [5:0] g);
    begin
        case (glyphs_held)
            2'd0: begin
                glyph_buf[5:0] <= g;
                glyphs_held    <= 2'd1;
            end
            2'd1: begin
                glyph_buf[11:6] <= g;
                glyphs_held     <= 2'd2;
            end
            default: begin
                layout_we_r    <= 1'b1;
                layout_waddr_r <= live_ptr;
                layout_wdata_r <= {g, glyph_buf};
                live_ptr       <= live_ptr + 10'd1;
                glyphs_held    <= 2'd0;
            end
        endcase
    end
endtask

// read a layout RAM word, for next_state to use
task automatic read_layout(input [9:0] addr, input fmt_state_t next_state);
    begin
        layout_addr_r <= addr;
        wait_left     <= READ_CLOCKS;
        fmt_state     <= next_state;
    end
endtask

// ============================================================ the machine
always_ff @(posedge i_clk) begin : formatter
    layout_we_r <= 1'b0;
    if (wait_left != 2'd0) begin
        wait_left <= wait_left - 2'd1;
    end else begin
        case (fmt_state)
            FMT_IDLE: begin
                if (i_start) begin
                    prog_ptr    <= FORMAT_BASE;
                    glyphs_held <= 2'd0;
                    fmt_state   <= FMT_FETCH;
                end
            end

            // ---- the program
            FMT_FETCH: begin
                read_layout(prog_ptr, FMT_EXEC);
            end
            FMT_EXEC: begin
                prog_ptr  <= prog_ptr + 10'd1;
                fmt_state <= FMT_FETCH;
                case (op_code)
                    OP_STOP: begin
                        fmt_state <= FMT_IDLE;
                    end
                    OP_ORG: begin
                        live_ptr    <= STRINGS_BASE + op_string;
                        glyphs_held <= 2'd0;
                    end
                    OP_LIT: begin
                        if (op_allowed) begin
                            put_glyph(lit_glyph);
                        end
                    end
                    OP_END: begin
                        layout_we_r    <= 1'b1;
                        layout_waddr_r <= live_ptr;
                        layout_wdata_r <= end_word;
                        live_ptr       <= live_ptr + 10'd1;
                        glyphs_held    <= 2'd0;
                    end
                    OP_JZ: begin
                        if (!i_condition) begin
                            prog_ptr <= FORMAT_BASE + op_jz_target;
                        end
                    end
                    OP_JMP: begin
                        prog_ptr <= FORMAT_BASE + op_jmp_target;
                    end
                    OP_NUM: begin
                        if (op_allowed) begin
                            fmt_state <= FMT_NUMBER;        // status_number starts (start_number)
                        end
                    end
                    OP_STR: begin
                        if (op_allowed) begin
                            read_layout(STRINGS_BASE + op_string, FMT_STR_FIRST);
                        end
                    end
                    default: begin
                        // the eight codes that aren't operations
                    end
                endcase
            end

            // ---- NUM: the number printer's glyphs, as they come
            FMT_NUMBER: begin
                if (i_number_glyph_valid) begin
                    put_glyph(i_number_glyph);
                    if (i_number_last) begin
                        fmt_state <= FMT_FETCH;
                    end
                end
            end

            // ---- STR: copy glyph by glyph until GLYPH_END
            FMT_STR_FIRST: begin
                str_word  <= i_layout_data;
                str_glyph <= 2'd1;
                if (i_layout_data[5:0] == GLYPH_END) begin
                    fmt_state <= FMT_FETCH;
                end else begin
                    put_glyph(i_layout_data[5:0]);
                    fmt_state <= FMT_STR_REST;
                end
            end
            FMT_STR_REST: begin
                if (str_next == GLYPH_END) begin
                    fmt_state <= FMT_FETCH;
                end else begin
                    put_glyph(str_next);
                    str_glyph <= str_glyph + 2'd1;
                    if (str_glyph == 2'd2) begin
                        // the string's next word
                        read_layout(layout_addr_r + 10'd1, FMT_STR_FIRST);
                    end
                end
            end
            default: begin
                fmt_state <= FMT_IDLE;
            end
        endcase
    end
end

// ============================================================ outputs
assign o_busy            = (fmt_state != FMT_IDLE);
assign o_value_id        = op_value;                // combinational, from the operation word
assign o_condition_id    = op_condition;            // combinational
assign o_number_start    = start_number;            // combinational
assign o_number_decimals = op_decimals;             // combinational
assign o_layout_addr     = layout_addr_r;
assign o_layout_we       = layout_we_r;
assign o_layout_waddr    = layout_waddr_r;
assign o_layout_wdata    = layout_wdata_r;

endmodule
