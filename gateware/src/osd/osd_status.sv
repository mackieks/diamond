// -----------------------------------------------------------------------------
// osd_status: writes the Status page's and the footer's live text.
// This file is the wiring between the three modules that do it,
// and the divider two of them share
//
// clock: i_clk is clk_lcd. It works in the renderer's idle time: i_go (osd_render's
// idle start) starts it once a frame, and it's done long before the renderer needs the
// layout RAM
//
// how it works, once a frame:
//   1. status_values takes out_ctrl's status and works the numbers out (rates, lag,
//      porches, the output size)
//   2. status_format then runs the program at FORMAT_BASE in the layout RAM (written by
//      tools/osd_gen.py), which writes the live strings back into the layout RAM as
//      glyph ids: fixed glyphs, strings, and values
//   3. status_number prints a value for it: its decimal digits, one glyph per clock
// The divider does status_values' divisions first, then status_number's divisions by 10
// -----------------------------------------------------------------------------

module osd_status (
    input  wire        i_clk,
    input  wire        i_go,            // once a frame, the renderer idle

    // status (out_ctrl and lcd_top, clk_lcd)
    input  wire        i_showing,
    input  wire        i_vclk_ok,       // VClock present (the reports are stale without it)
    input  wire        i_status_valid,
    input  wire        i_status_pal,
    input  wire        i_status_30khz,
    input  wire        i_status_interlaced,
    input  wire        i_status_cinematic,
    input  wire [9:0]  i_status_lines,
    input  wire [9:0]  i_status_prev_lines,
    input  wire [11:0] i_status_line_vclks,
    input  wire [9:0]  i_status_active,
    input  wire [9:0]  i_status_de_width,
    input  wire [9:0]  i_status_shown_lines,
    input  wire [9:0]  i_status_margin_lines,
    input  wire [9:0]  i_status_out_width,
    input  wire [9:0]  i_status_de_start,
    input  wire [9:0]  i_status_first_line,

    // the layout RAM (osd_render's port for us)
    output wire [9:0]  o_layout_addr,
    input  wire [17:0] i_layout_data,
    output wire        o_layout_we,
    output wire [9:0]  o_layout_waddr,
    output wire [17:0] o_layout_wdata
);

// a layout RAM word is waited for this many clocks after the state that set its address
localparam [1:0]  READ_CLOCKS = 2'd2;
localparam [11:0] NUMBER_BASE = 12'd10;    // status_number's digits are decimal

// ============================================================ declarations
// ---- the values
wire        values_ready;
wire [4:0]  value_id;
wire [15:0] value;
wire [3:0]  condition_id;
wire        condition;
wire        valid;
wire        interlaced;

// ---- the format program
wire        format_busy;

// ---- the number printer
wire       number_start;
wire [1:0] number_decimals;
wire       number_glyph_valid;
wire       number_last;
wire [5:0] number_glyph;

// ---- the divider
wire        values_div_start;
wire        number_div_start;
wire [33:0] values_div_num;
wire [15:0] number_div_num;
wire [11:0] values_div_den;
wire [33:0] div_quot;
wire [11:0] div_rem;
wire        div_done;

// ============================================================ the values
status_values u_values (
    .i_clk                 (i_clk),
    .i_go                  (i_go),
    .i_format_busy         (format_busy),
    .o_ready               (values_ready),
    .i_showing             (i_showing),
    .i_vclk_ok             (i_vclk_ok),
    .i_status_valid        (i_status_valid),
    .i_status_pal          (i_status_pal),
    .i_status_30khz        (i_status_30khz),
    .i_status_interlaced   (i_status_interlaced),
    .i_status_cinematic    (i_status_cinematic),
    .i_status_lines        (i_status_lines),
    .i_status_prev_lines   (i_status_prev_lines),
    .i_status_line_vclks   (i_status_line_vclks),
    .i_status_active       (i_status_active),
    .i_status_de_width     (i_status_de_width),
    .i_status_shown_lines  (i_status_shown_lines),
    .i_status_margin_lines (i_status_margin_lines),
    .i_status_out_width    (i_status_out_width),
    .i_status_de_start     (i_status_de_start),
    .i_status_first_line   (i_status_first_line),
    .o_div_start           (values_div_start),
    .o_div_num             (values_div_num),
    .o_div_den             (values_div_den),
    .i_div_done            (div_done),
    .i_div_quot            (div_quot),
    .i_value_id            (value_id),
    .o_value               (value),
    .i_condition_id        (condition_id),
    .o_condition           (condition),
    .o_valid               (valid),
    .o_interlaced          (interlaced)
);

// ============================================================ the text
status_format #(
    .READ_CLOCKS (READ_CLOCKS)
) u_format (
    .i_clk                (i_clk),
    .i_start              (values_ready),
    .o_busy               (format_busy),
    .o_value_id           (value_id),
    .i_value              (value),
    .o_condition_id       (condition_id),
    .i_condition          (condition),
    .i_valid              (valid),
    .i_interlaced         (interlaced),
    .o_number_start       (number_start),
    .o_number_decimals    (number_decimals),
    .i_number_glyph_valid (number_glyph_valid),
    .i_number_glyph       (number_glyph),
    .i_number_last        (number_last),
    .o_layout_addr        (o_layout_addr),
    .i_layout_data        (i_layout_data),
    .o_layout_we          (o_layout_we),
    .o_layout_waddr       (o_layout_waddr),
    .o_layout_wdata       (o_layout_wdata)
);

status_number u_number (
    .i_clk         (i_clk),
    .i_start       (number_start),
    .i_value       (value),
    .i_decimals    (number_decimals),
    .o_div_start   (number_div_start),
    .o_div_num     (number_div_num),
    .i_div_done    (div_done),
    .i_div_quot    (div_quot[15:0]),
    .i_div_rem     (div_rem[3:0]),
    .o_glyph_valid (number_glyph_valid),
    .o_glyph       (number_glyph),
    .o_last        (number_last)
);

// ============================================================ the divider
// status_values' while it works the values out; the number printer's while the text is
// written (status_values waits for that to end)
wire        div_start = values_div_start || number_div_start;
wire [33:0] div_num   = format_busy ? number_div_num : values_div_num;
wire [11:0] div_den   = format_busy ? NUMBER_BASE : values_div_den;

udiv #(.NUMERATOR_BITS(34), .DIVISOR_BITS(12)) u_div (
    .i_clk       (i_clk),
    .i_start     (div_start),
    .i_numerator (div_num),
    .i_divisor   (div_den),
    .o_quotient  (div_quot),
    .o_remainder (div_rem),
    .o_busy      (),
    .o_done      (div_done)
);

endmodule
