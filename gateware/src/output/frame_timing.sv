// -----------------------------------------------------------------------------
// frame_timing: from the window window_policy chose, works out the next frame's
// numbers: how long its lines are, the scaler's steps and sharpness, and when the frame
// has to start. Then says when that moment has come
//
// clock: i_clk is clk_lcd
//
// latency: o_timing's values are ready about 220 clocks after i_start (a sequencer, one
// step per clock, with an 11-clock multiply and six divisions of 32 clocks each);
// o_start_due follows at the scheduled time, and o_start_soon is high for half a line
// before it
//
// how it works:
//   line timing: a frame lasts one input field and is a whole number of lines, all of
//     one length. (A panel's driver counts its own lines through the vertical blanking;
//     the 7" 800x480 panel's ST7277 corrupts the whole picture when the next frame
//     doesn't begin where one of those lines does.)
//       the panel's active lines should take as long as the window's shown lines plus
//         the margin lines of the input (the span), which would make the frame
//         480 x the field's lines / the span's lines long. We take the whole lines of
//         that. The field's lines are counted over two fields, because interlaced
//         fields are a half line apart (262 + 263): 240 x two fields' lines / span
//       the line length is the field's time / the frame's lines. In panel clocks: two
//         fields' lines x the input line's VClocks x M / (2 x N x the frame's lines),
//         where the panel clock is VClock x M / N (panel_pkg). The remainder is left
//         for the raster to dither over the frame's lines
//       rounding the frame's lines down makes its lines a little longer than the span
//         asks, never shorter: the active lines trail the input by the margin and up to
//         one input line more, and the reader never catches up with the line store's
//         writer
//   frame lock: the frame's first active line begins LEAD_LINES input lines after the
//     window's first line, counted from the field's VSync (the lead). The frame itself
//     starts its VSync and back-porch lines before that. o_start_due comes when the
//     time since the report reaches that. The frame before ends there within a clock or
//     two; o_start_soon (the start is less than half a line away) tells the raster to
//     let its last line run on to the start instead of beginning another
//   scaling: the vertical step is shown lines / active lines, in source lines per
//     output line; the horizontal one is source width / panel width, or 1 or 1/2 when
//     the picture is centred at a whole-number scale. The sharpness is the larger of 1
//     and output / source (scaler_pkg has the formats)
// -----------------------------------------------------------------------------

module frame_timing (
    input  wire        i_clk,
    input  wire        i_panel800,          // 0: 640x480 at 31.5 MHz, 1: 800x480 at 36 MHz

    // ---- the report (report_crossing)
    input  wire        i_report_event,      // one clock: a new report; time counts from here
    input  out_ctrl_pkg::report_t i_report,       // its line length and active width

    // ---- the window (window_policy), valid from i_start
    input  wire        i_start,             // one clock
    input  out_ctrl_pkg::window_t i_window,       // its lock, first line and height
    input  wire [9:0]  i_margin_lines,
    input  wire        i_centred,           // horizontally centred at 1x or 2x, not filling
    input  wire        i_fits_2x,
    input  wire [9:0]  i_prev_lines,        // lines of the field before the report's

    // ---- the next frame
    output wire        o_start_due,         // one clock: the frame should start now
    output wire        o_start_soon,        // the start is less than half a line away (header)
    output out_ctrl_pkg::timing_t o_timing,       // line length and scaling steps

    // ---- the panel
    output wire [9:0]  o_out_width,         // pixels per line
    output wire        o_panel_changed,     // one clock: i_panel800 changed

    // ---- the OSD Status page
    output wire [9:0]  o_status_out_width   // picture width on the panel
);

// ============================================================ constants
localparam integer LINES_BITS = 11;                     // of a count of input lines (two fields' too)
// the frame's lines = HALF_ACTIVE_LINES x two fields' lines / the span's lines (header)
localparam [15:0]  HALF_ACTIVE_LINES = panel_pkg::ACTIVE_LINES / 2;
localparam [9:0]   FRAME_LINES_MAX   = 10'd1023;        // the most their 10 bits hold
// the time since a report stops counting here: the most its 22 bits hold
localparam [21:0]  SINCE_REPORT_MAX = 22'h3FFFFF;

// ---- the sequencer: one step per state, sharing one divider
typedef enum logic [3:0] {
    FT_IDLE,
    FT_MUL_SETUP,
    FT_MUL,             // line times, one bit per clock
    FT_PLL_RATIO,
    FT_DIV_LINES,       // start: the frame's lines
    FT_GET_LINES,       // collect them
    FT_DIV_LINE,        // start: output line length
    FT_GET_LINE,        // collect it, start: frame start delay
    FT_GET_DELAY,       // collect it, start: vertical step
    FT_GET_VSTEP,       // collect it, start: horizontal step
    FT_GET_HSTEP,       // collect it, start: vertical sharpness
    FT_GET_VSHARP,      // collect it, start: horizontal sharpness
    FT_GET_HSHARP,
    FT_HORIZONTAL_FIT,  // fill, or whole-number and centred
    FT_PORCH_TIME,
    FT_SCHEDULE         // the frame start; everything is ready
} timing_state_t;

// ============================================================ declarations
// ---- panel change
logic          panel800_q = 1'b0;

// ---- the next frame's numbers: a free-running 640x480 frame's until the first report
logic [11:0]        next_line_clocks = panel_pkg::FREE_LINE_640;
logic [15:0]        next_line_rem    = 16'd0;
logic [15:0]        next_line_den    = panel_pkg::LINE_DEN_640;
logic [17:0]        next_vstep       = 18'd0;
logic [17:0]        next_hstep       = scaler_pkg::STEP_ONE;
logic [6:0]         next_vsharp      = scaler_pkg::SHARPNESS_ONE;
logic [6:0]         next_hsharp      = scaler_pkg::SHARPNESS_ONE;
logic signed [27:0] next_x0          = 28'sd0;
logic [21:0]        next_start_time  = 22'd0;    // the frame start, clocks after the report
logic [21:0]        next_soon_time   = 22'd0;    // ... and half an output line before it
logic               next_ready       = 1'b0;

// ---- working values
timing_state_t         timing_state     = FT_IDLE;
logic [LINES_BITS-1:0] span_lines       = 11'd0;    // shown lines + margin lines
logic [LINES_BITS-1:0] lead_lines       = 11'd0;    // the window's first line + LEAD_LINES
logic [LINES_BITS-1:0] field2_lines     = 11'd0;    // the lines of the last two fields
logic [9:0]            frame_lines      = panel_pkg::FREE_LINES;    // lines per frame
logic [3:0]            mul_bit          = 4'd0;     // bit of the sequential multiply
logic [23:0]           field2_vclks     = 24'd0;    // two fields and the lead, as VClocks
logic [23:0]           lead_vclks       = 24'd0;
logic [26:0]           field2_scaled    = 27'd0;    // ... times M
logic [26:0]           lead_scaled      = 27'd0;
logic [21:0]           lead_clocks      = 22'd0;    // the lead, panel clocks
logic [21:0]           porch_clocks     = 22'd0;    // VSync and back porch at the new line length
logic [21:0]           soon_clocks      = 22'd0;    // ... and half a line more
logic [21:0]           since_report     = 22'd0;
logic [9:0]            status_out_width = 10'd0;

// ---- the divider
logic        div_start = 1'b0;
logic [31:0] div_num   = 32'd0;
logic [15:0] div_den   = 16'd1;
wire [31:0]  div_quot;
wire [15:0]  div_rem;
wire         div_done;

// ---- the schedule
logic start_due    = 1'b0;
logic start_issued = 1'b0;
logic start_soon   = 1'b0;

// ============================================================ functions
// a divider result held to the sharpness range
function [6:0] clamp_sharpness(input [31:0] quotient);
    begin
        if (quotient < scaler_pkg::SHARPNESS_ONE) begin
            clamp_sharpness = scaler_pkg::SHARPNESS_ONE;
        end else if (quotient > scaler_pkg::SHARPNESS_MAX) begin
            clamp_sharpness = scaler_pkg::SHARPNESS_MAX;
        end else begin
            clamp_sharpness = quotient[6:0];
        end
    end
endfunction

// ============================================================ the panel
wire [9:0]  out_width = i_panel800 ? panel_pkg::WIDTH_800 : panel_pkg::WIDTH_640;
wire [3:0]  pll_n     = i_panel800 ? panel_pkg::PLL_N_800 : panel_pkg::PLL_N_640;
// what the line length is divided by: 2 x N x the frame's lines (header)
wire [31:0] line_den_full = i_panel800 ? math_pkg::times_const(frame_lines, 2 * panel_pkg::PLL_N_800)
                                       : math_pkg::times_const(frame_lines, 2 * panel_pkg::PLL_N_640);
wire [15:0] line_den      = line_den_full[15:0];

// a panel change: the numbers and the frame in progress were for the other panel's clock
wire panel_changed = (i_panel800 != panel800_q);
always_ff @(posedge i_clk) begin : panel_change
    panel800_q <= i_panel800;
end

// ============================================================ the arithmetic
// a picture centred at a whole-number scale (1x, or 2x where that fits): where the first
// output pixel lies in the source. Its centre is half an output pixel in from the
// picture's edge, less half a source pixel: 0 at 1x, - 1/4 at 2x. The source pixels
// that the panel has no room for are left off in equal parts on both sides
wire signed [27:0] first_centre  = i_fits_2x ? -(scaler_pkg::POSITION_ONE / 4) : 28'sd0;
wire signed [27:0] source_width  = scaler_pkg::whole_position(i_report.de_width);
wire signed [27:0] panel_width   = scaler_pkg::whole_position(out_width);
wire signed [27:0] covered_width = i_fits_2x ? (panel_width >>> 1) : panel_width;
wire signed [27:0] centred_x0    = first_centre + ((source_width - covered_width) >>> 1);
// ... and how wide it comes out on the panel, for the Status page
wire [9:0] twice_source_width = i_report.de_width + i_report.de_width;
wire       source_fits        = (i_report.de_width <= out_width);
// a picture that fills the panel: the first output pixel's centre is (step - 1) / 2
// source pixels in
wire signed [27:0] hstep_now = scaler_pkg::step_position(next_hstep);
wire signed [27:0] filled_x0 = (hstep_now - scaler_pkg::POSITION_ONE) >>> 1;

// the frame's lines, before the division by the span's lines (header)
wire [31:0] frame_lines_num = math_pkg::times_const(field2_lines, HALF_ACTIVE_LINES);
// VClock cycles to panel cycles: x M (the / N happens in the divisions)
wire [26:0] field2_times_m = i_panel800 ? math_pkg::times_const(field2_vclks, panel_pkg::PLL_M_800)
                                        : math_pkg::times_const(field2_vclks, panel_pkg::PLL_M_640);
wire [26:0] lead_times_m = i_panel800 ? math_pkg::times_const(lead_vclks, panel_pkg::PLL_M_800)
                                      : math_pkg::times_const(lead_vclks, panel_pkg::PLL_M_640);
// the frame starts its VSync and back-porch lines (of next_line_clocks each) before its
// first active line
wire [26:0] porch_full = math_pkg::times_const(next_line_clocks, panel_pkg::FIRST_ACTIVE_LINE);
wire [21:0] porch_time = porch_full[21:0];
// ... and "soon" is half a line before the start: the last line of a frame ends within a
// clock or two of the start, and the line before it mustn't be taken for it
wire [21:0] soon_time  = porch_time + next_line_clocks[11:1];

udiv #(.NUMERATOR_BITS(32), .DIVISOR_BITS(16)) u_div (
    .i_clk       (i_clk),
    .i_start     (div_start),
    .i_numerator (div_num),
    .i_divisor   (div_den),
    .o_quotient  (div_quot),
    .o_remainder (div_rem),
    .o_busy      (),
    .o_done      (div_done)
);

always_ff @(posedge i_clk) begin : timing_steps
    div_start <= 1'b0;
    if (i_report_event) begin
        next_ready   <= 1'b0;
        timing_state <= FT_IDLE;
    end else begin
        case (timing_state)
            FT_IDLE: begin
                if (i_start) begin
                    timing_state <= FT_MUL_SETUP;
                end
            end
            FT_MUL_SETUP: begin
                // the input lines the active lines span, from VSync to the first of them,
                // and of two fields
                span_lines   <= i_window.height + i_margin_lines;
                lead_lines   <= i_window.first_line + out_ctrl_pkg::LEAD_LINES;
                field2_lines <= i_report.lines + i_prev_lines;
                field2_vclks <= 24'd0;
                lead_vclks   <= 24'd0;
                mul_bit      <= 4'd0;
                timing_state <= FT_MUL;
            end
            FT_MUL: begin
                // field2_vclks = field2_lines x the line length, lead_vclks = lead_lines x
                // the line length: one bit of the line counts per clock
                if (field2_lines[mul_bit]) begin
                    field2_vclks <= field2_vclks + (i_report.line_vclks << mul_bit);
                end
                if (lead_lines[mul_bit]) begin
                    lead_vclks <= lead_vclks + (i_report.line_vclks << mul_bit);
                end
                mul_bit <= mul_bit + 4'd1;
                if (mul_bit == LINES_BITS - 1) begin
                    timing_state <= FT_PLL_RATIO;
                end
            end
            FT_PLL_RATIO: begin
                // VClocks to panel clocks: x M here, / N in the divisions
                field2_scaled <= field2_times_m;
                lead_scaled   <= lead_times_m;
                timing_state  <= FT_DIV_LINES;
            end
            FT_DIV_LINES: begin
                // the frame's lines = 240 x two fields' lines / the span's lines, rounded
                // down (header)
                div_num      <= frame_lines_num;
                div_den      <= (span_lines == 11'd0) ? 16'd1 : span_lines;
                div_start    <= 1'b1;
                timing_state <= FT_GET_LINES;
            end
            FT_GET_LINES: begin
                if (div_done) begin
                    if (div_quot > FRAME_LINES_MAX) begin
                        frame_lines <= FRAME_LINES_MAX;
                    end else if (div_quot == 32'd0) begin
                        frame_lines <= 10'd1;
                    end else begin
                        frame_lines <= div_quot[9:0];
                    end
                    timing_state <= FT_DIV_LINE;
                end
            end
            FT_DIV_LINE: begin
                // output line length = field2_vclks x M / (2 x N x the frame's lines): its
                // whole part, and the fraction as a remainder over next_line_den that the
                // raster dithers over the frame's lines
                div_num       <= field2_scaled;
                div_den       <= line_den;
                next_line_den <= line_den;
                div_start     <= 1'b1;
                timing_state  <= FT_GET_LINE;
            end
            FT_GET_LINE: begin
                if (div_done) begin
                    next_line_clocks <= div_quot[11:0];
                    next_line_rem    <= div_rem;
                    // the lead in panel clocks = lead_vclks x M / N
                    div_num      <= lead_scaled;
                    div_den      <= pll_n;
                    div_start    <= 1'b1;
                    timing_state <= FT_GET_DELAY;
                end
            end
            FT_GET_DELAY: begin
                if (div_done) begin
                    lead_clocks  <= div_quot[21:0];
                    // vertical step = shown lines / active lines, with a step's 16
                    // fraction bits
                    div_num      <= i_window.height << scaler_pkg::FRACTION_BITS;
                    div_den      <= panel_pkg::ACTIVE_LINES;
                    div_start    <= 1'b1;
                    timing_state <= FT_GET_VSTEP;
                end
            end
            FT_GET_VSTEP: begin
                if (div_done) begin
                    next_vstep   <= div_quot[17:0];
                    // horizontal step = source width / panel width
                    div_num      <= i_report.de_width << scaler_pkg::FRACTION_BITS;
                    div_den      <= out_width;
                    div_start    <= 1'b1;
                    timing_state <= FT_GET_HSTEP;
                end
            end
            FT_GET_HSTEP: begin
                if (div_done) begin
                    next_hstep   <= div_quot[17:0];
                    // vertical sharpness = active lines / shown lines, in 32nds
                    div_num      <= scaler_pkg::SHARPNESS_ONE * panel_pkg::ACTIVE_LINES;
                    div_den      <= (i_window.height == 10'd0) ? 16'd1 : i_window.height;
                    div_start    <= 1'b1;
                    timing_state <= FT_GET_VSHARP;
                end
            end
            FT_GET_VSHARP: begin
                if (div_done) begin
                    next_vsharp  <= clamp_sharpness(div_quot);
                    // horizontal sharpness = panel width / source width, in 32nds
                    div_num      <= math_pkg::times_const(out_width, scaler_pkg::SHARPNESS_ONE);
                    div_den      <= (i_report.de_width == 10'd0) ? 16'd1 : i_report.de_width;
                    div_start    <= 1'b1;
                    timing_state <= FT_GET_HSHARP;
                end
            end
            FT_GET_HSHARP: begin
                if (div_done) begin
                    next_hsharp  <= clamp_sharpness(div_quot);
                    timing_state <= FT_HORIZONTAL_FIT;
                end
            end
            FT_HORIZONTAL_FIT: begin
                // horizontal: fill (the steps computed above), or a whole-number scale of 1
                // or 2, centred
                if (!i_centred) begin
                    status_out_width <= out_width;
                end else if (i_fits_2x) begin
                    status_out_width <= twice_source_width;
                end else begin
                    status_out_width <= source_fits ? i_report.de_width : out_width;
                end
                if (i_centred) begin
                    next_hstep  <= i_fits_2x ? scaler_pkg::STEP_HALF : scaler_pkg::STEP_ONE;
                    next_hsharp <= i_fits_2x ? scaler_pkg::SHARPNESS_2X : scaler_pkg::SHARPNESS_ONE;
                    next_x0     <= centred_x0;
                end else begin
                    next_x0     <= filled_x0;
                end
                timing_state <= FT_PORCH_TIME;
            end
            FT_PORCH_TIME: begin
                porch_clocks <= porch_time;
                soon_clocks  <= soon_time;
                timing_state <= FT_SCHEDULE;
            end
            FT_SCHEDULE: begin
                // the frame (VSync line 0) starts its VSync and back-porch lines before the
                // first active line
                next_start_time <= (lead_clocks > porch_clocks) ? lead_clocks - porch_clocks
                                                                : 22'd0;
                next_soon_time  <= (lead_clocks > soon_clocks) ? lead_clocks - soon_clocks
                                                               : 22'd0;
                next_ready      <= 1'b1;
                timing_state    <= FT_IDLE;
            end
            default: begin
                // the two values of timing_state that aren't states
                timing_state <= FT_IDLE;
            end
        endcase
    end
    // panel change: the numbers were worked out for the other panel's clock (its lines
    // would run 14 % long or short), so drop them until the next report. Last in the
    // block, so it wins
    if (panel_changed && !i_report_event) begin
        next_ready   <= 1'b0;
        timing_state <= FT_IDLE;
    end
end

// ============================================================ the schedule
// the time since the report
always_ff @(posedge i_clk) begin : report_age
    if (i_report_event) begin
        since_report <= 22'd1;
    end else if (since_report != SINCE_REPORT_MAX) begin
        since_report <= since_report + 22'd1;
    end
end

// a locked frame's start: once per report, when that time reaches the start time worked
// out for it
always_ff @(posedge i_clk) begin : frame_schedule
    start_due <= 1'b0;
    if (i_report_event) begin
        start_issued <= 1'b0;
    end
    if (next_ready && i_window.locked && !start_issued && since_report >= next_start_time) begin
        start_due    <= 1'b1;
        start_issued <= 1'b1;
    end
    // the last line's length before that start, and until it has been issued
    start_soon <= next_ready && i_window.locked && !start_issued &&
                  (since_report >= next_soon_time);
end

// ============================================================ outputs
assign o_start_due          = start_due;
assign o_start_soon         = start_soon;
assign o_timing.line_clocks = next_line_clocks;
assign o_timing.line_rem    = next_line_rem;
assign o_timing.line_den    = next_line_den;
assign o_timing.vstep       = next_vstep;
assign o_timing.hstep       = next_hstep;
assign o_timing.vsharp      = next_vsharp;
assign o_timing.hsharp      = next_hsharp;
assign o_timing.x0          = next_x0;
assign o_out_width          = out_width;                    // combinational, from i_panel800
assign o_panel_changed      = panel_changed;                // combinational
assign o_status_out_width   = status_out_width;

endmodule
