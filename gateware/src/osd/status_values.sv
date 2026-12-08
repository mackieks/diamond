// -----------------------------------------------------------------------------
// status_values: the numbers the Status page shows. Once a frame it takes out_ctrl's
// status and works the derived values out; status_format then asks for them by id
//
// clock: i_clk is clk_lcd
//
// latency: o_ready is 180 to 250 clocks after i_go (five divisions of 34 clocks each,
// and a multiply by repeated addition that takes up to 60)
//
// the derived values, each rounded. The rates come from the line length in VClocks
// (54 MHz, the Wii's crystal):
//   hSync, kHz x 100  = 5 400 000 / line_vclks
//   vSync, Hz x 100   = A / lines (progressive), 2 A / (lines + the field before's)
//                       (interlaced), with A = 5 400 000 000 / line_vclks
//   lag               = B + 4 input lines, averaged over the last two fields (PAL fields
//                       alternate 312 / 313 lines, which would make it flicker between
//                       two values)
//   lag, us           = lag x line_vclks / 54
//   output height     = min(480, active lines x 480 / H)
// The divider is osd_status's, shared with the number printer
// -----------------------------------------------------------------------------

module status_values (
    input  wire        i_clk,
    input  wire        i_go,            // one clock, once a frame: take the status
    input  wire        i_format_busy,   // ... unless the last frame's is still being printed
    output wire        o_ready,         // one clock: the values are this frame's

    // ---- status (out_ctrl and lcd_top)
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

    // ---- the divider (osd_status)
    output wire        o_div_start,
    output wire [33:0] o_div_num,
    output wire [11:0] o_div_den,
    input  wire        i_div_done,
    input  wire [33:0] i_div_quot,

    // ---- for status_format: a value and a condition by their ids (osd_defs.vh)
    input  wire [4:0]  i_value_id,      // VALUE_*
    output wire [15:0] o_value,
    input  wire [3:0]  i_condition_id,  // COND_*
    output wire        o_condition,
    output wire        o_valid,         // there is a valid input
    output wire        o_interlaced
);

`include "osd_defs.vh"

// ============================================================ constants
localparam [33:0] VCLK_HZ     = 34'd54_000_000;
localparam [33:0] HSYNC_SCALE = VCLK_HZ / 10;     // rate in kHz x 100
localparam [33:0] FIELD_SCALE = VCLK_HZ * 100;    // rate in Hz x 100
// the lag is counted in half lines of VClocks; in microseconds it's that / 54 (VClocks
// per microsecond), and the half makes it / 108
localparam [11:0] HALF_LINES_US = 2 * (VCLK_HZ / 1_000_000);
localparam [9:0]  PANEL_LINES   = panel_pkg::ACTIVE_LINES;
// the output starts LEAD_LINES input lines behind; that's part of the lag of both fields
localparam [5:0]  LEAD_HALF_LINES = 2 * out_ctrl_pkg::LEAD_LINES;

typedef enum logic [2:0] {
    CALC_IDLE,
    CALC_HSYNC,       // start: hSync
    CALC_GET_HSYNC,   // collect it, start: A
    CALC_GET_A,       // collect it, start: vSync
    CALC_GET_VSYNC,
    CALC_LAG_MUL,     // lag x line_vclks, then start: lag in us
    CALC_GET_LAG_US,  // collect it, start: output height
    CALC_GET_OUT_H    // collect it: ready
} calc_state_t;

// ============================================================ declarations
calc_state_t calc_state     = CALC_IDLE;
logic        ready_r        = 1'b0;
logic [33:0] calc_div_num   = 34'd0;
logic [11:0] calc_div_den   = 12'd1;
logic        calc_div_start = 1'b0;

// ---- held from i_go on, so that a page's values belong together
logic        held_valid      = 1'b0;
logic        held_pal        = 1'b0;
logic        held_interlaced = 1'b0;
logic        held_cinematic  = 1'b0;
logic        held_showing    = 1'b0;
logic [11:0] line_vclks      = 12'd0;
logic [9:0]  shown_lines     = 10'd0;
logic [9:0]  active_lines    = 10'd0;
logic [9:0]  margin_last     = 10'd0;    // the margin lines of the frame before
// this frame's margin, the one before's and the lead twice: the two fields' lag, in
// half lines
logic [5:0]  lag_half_lines  = 6'd0;

// ---- the values. 12 bits hold every one but the sync rates (x 100: up to 6000)
logic [11:0] h_total      = 12'd0;
logic [11:0] h_active     = 12'd0;
logic [11:0] v_total      = 12'd0;
logic [11:0] v_active     = 12'd0;
logic [11:0] h_back_porch = 12'd0;
logic [11:0] v_back_porch = 12'd0;
logic [11:0] out_width    = 12'd0;
logic [11:0] out_height   = 12'd0;
logic [11:0] lag_us       = 12'd0;
logic [15:0] hsync_rate   = 16'd0;
logic [15:0] vsync_rate   = 16'd0;

// ---- the lag's multiply
logic [17:0] lag_product = 18'd0;
logic [5:0]  mul_count   = 6'd0;

// ============================================================ functions
// what's left of a line or field after the active part and the back porch (0 if
// nothing is). The result is 12 bits like its inputs
function [11:0] front_porch(input [11:0] total, input [11:0] active, input [11:0] back_porch);
    begin
        if (total > active + back_porch) begin
            front_porch = total - active - back_porch;
        end else begin
            front_porch = 12'd0;
        end
    end
endfunction

// ============================================================ working the values out
// a line's pixels: 2 VClocks each on the 30 kHz bus, 4 on the 15 kHz one
wire [11:0] line_pixels = i_status_30khz ? i_status_line_vclks / 2 : i_status_line_vclks / 4;
// the field had no active line, so there's no back porch to give
wire no_first_line = (i_status_first_line == in_timing_pkg::NO_LINE) ||
                     (i_status_first_line == 10'd0);

always_ff @(posedge i_clk) begin : value_machine
    calc_div_start <= 1'b0;
    ready_r        <= 1'b0;
    case (calc_state)
        CALC_IDLE: begin
            if (i_go && !i_format_busy) begin
                held_valid       <= i_status_valid && i_vclk_ok;
                held_pal         <= i_status_pal;
                held_interlaced  <= i_status_interlaced;
                held_cinematic   <= i_status_cinematic;
                held_showing     <= i_showing;
                line_vclks     <= (i_status_line_vclks == 12'd0) ? 12'd1 : i_status_line_vclks;
                shown_lines    <= (i_status_shown_lines == 10'd0) ? PANEL_LINES
                                                                  : i_status_shown_lines;
                active_lines   <= i_status_active;
                h_total        <= line_pixels;
                h_active       <= i_status_de_width;
                // an interlaced frame is this field and the one before
                v_total        <= i_status_interlaced ? i_status_lines + i_status_prev_lines
                                                      : i_status_lines;
                v_active       <= i_status_interlaced ? (i_status_active << 1) : i_status_active;
                margin_last    <= i_status_margin_lines;
                lag_half_lines <= i_status_margin_lines[5:0] + margin_last[5:0] + LEAD_HALF_LINES;
                out_width      <= i_status_out_width;
                h_back_porch   <= i_status_de_start + 12'd1;
                // the bus has no sync-width field, so the back porch includes the sync
                if (no_first_line) begin
                    v_back_porch <= 12'd0;
                end else if (i_status_interlaced) begin
                    v_back_porch <= (i_status_first_line - 10'd1) << 1;
                end else begin
                    v_back_porch <= (i_status_first_line - 10'd1);
                end
                calc_state <= CALC_HSYNC;
            end
        end
        // each division is rounded: + divisor / 2
        CALC_HSYNC: begin
            calc_div_num   <= HSYNC_SCALE + line_vclks / 2;
            calc_div_den   <= line_vclks;
            calc_div_start <= 1'b1;
            calc_state     <= CALC_GET_HSYNC;
        end
        CALC_GET_HSYNC: begin
            if (i_div_done) begin
                hsync_rate     <= i_div_quot[15:0];
                calc_div_num   <= FIELD_SCALE + line_vclks / 2;
                calc_div_den   <= line_vclks;
                calc_div_start <= 1'b1;
                calc_state     <= CALC_GET_A;
            end
        end
        CALC_GET_A: begin
            if (i_div_done) begin
                // the vSync rate is that quotient / the lines, or twice it over the two
                // fields' lines
                calc_div_num   <= (held_interlaced ? (i_div_quot[23:0] << 1) : i_div_quot[23:0]) +
                                  v_total / 2;
                calc_div_den   <= (v_total == 12'd0) ? 12'd1 : v_total;
                calc_div_start <= 1'b1;
                lag_product    <= 18'd0;
                mul_count      <= 6'd0;
                calc_state     <= CALC_GET_VSYNC;
            end
        end
        CALC_GET_VSYNC: begin
            if (i_div_done) begin
                vsync_rate <= i_div_quot[15:0];
                calc_state <= CALC_LAG_MUL;
            end
        end
        CALC_LAG_MUL: begin
            // the lag in half lines x line_vclks by repeated addition (it's 60 at most),
            // then / HALF_LINES_US for microseconds
            if (mul_count != lag_half_lines) begin
                lag_product <= lag_product + line_vclks;
                mul_count   <= mul_count + 6'd1;
            end else begin
                calc_div_num   <= lag_product + HALF_LINES_US / 2;
                calc_div_den   <= HALF_LINES_US;
                calc_div_start <= 1'b1;
                calc_state     <= CALC_GET_LAG_US;
            end
        end
        CALC_GET_LAG_US: begin
            if (i_div_done) begin
                lag_us         <= i_div_quot[11:0];
                calc_div_num   <= math_pkg::times_const(active_lines, panel_pkg::ACTIVE_LINES);
                calc_div_den   <= shown_lines;
                calc_div_start <= 1'b1;
                calc_state     <= CALC_GET_OUT_H;
            end
        end
        CALC_GET_OUT_H: begin
            if (i_div_done) begin
                out_height <= (i_div_quot > PANEL_LINES) ? PANEL_LINES : i_div_quot[11:0];
                ready_r    <= 1'b1;
                calc_state <= CALC_IDLE;
            end
        end
    endcase
end

// ============================================================ a value, a condition
// the lag in tenths of a line: half a line is five tenths
wire [11:0] lag_tenths = math_pkg::times_const(lag_half_lines, 5);

logic [15:0] value;
always_comb begin : value_by_id
    case (i_value_id)
        VALUE_HTOT:  value = h_total;
        VALUE_HACT:  value = h_active;
        VALUE_VTOT:  value = v_total;
        VALUE_VACT:  value = v_active;
        VALUE_HSYNC: value = hsync_rate;
        VALUE_VSYNC: value = vsync_rate;
        VALUE_LAG:   value = lag_tenths;
        VALUE_LAGUS: value = lag_us;
        VALUE_OUTW:  value = out_width;
        VALUE_OUTH:  value = out_height;
        VALUE_HBP:   value = h_back_porch;
        VALUE_HFP:   value = front_porch(h_total, h_active, h_back_porch);
        VALUE_VBP:   value = v_back_porch;
        VALUE_VFP:   value = front_porch(v_total, v_active, v_back_porch);
        default:     value = 16'd0;
    endcase
end

logic condition;
always_comb begin : condition_by_id
    case (i_condition_id)
        COND_VALID: condition = held_valid;
        COND_PAL:   condition = held_pal;
        COND_INTER: condition = held_interlaced;
        COND_CIN:   condition = held_cinematic;
        COND_SHOW:  condition = held_showing;
        default:    condition = 1'b0;
    endcase
end

// ============================================================ outputs
assign o_ready      = ready_r;
assign o_div_start  = calc_div_start;
assign o_div_num    = calc_div_num;
assign o_div_den    = calc_div_den;
assign o_value      = value;            // combinational
assign o_condition  = condition;        // combinational
assign o_valid      = held_valid;
assign o_interlaced = held_interlaced;

endmodule
