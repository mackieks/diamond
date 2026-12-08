// -----------------------------------------------------------------------------
// line_mapper: for every output line, works out which two source lines the scaler
// blends, with what weight, and where in the line store they are
//
// clock: i_clk is clk_lcd
//
// latency: each active line's settings go to the scaler (o_scaler_go, one clock) LEAD
// clocks before the line's first active clock. The scaler's latency then puts the first
// pixel exactly on that clock
//
// how it works:
//   at a frame start we keep the picture's geometry (window_policy, frame_timing) and
//     which input field the frame shows (frame_seq)
//   the source position of an output line is the first line's position plus one step
//     per line, in window lines (scaler_pkg has the formats). For interlaced input the
//     field with the mid-line VSync sits half a field line lower (bob)
//   in the first clocks of each active line, one step per clock:
//     1. this line's position, held at 0 above the window
//     2. the window line above it and the weight of the line below (the "sharp" weight
//        of scaler_pkg: whole-number scales repeat lines exactly)
//     3. that line as a line of the field, and as a line in the store
//     4. are it and the line below in the store? Has the writer fallen behind, or
//        lapped the reader?
//   a line is black when there's no picture, when a source line it needs doesn't exist
//     (letterbox bars, window edges), or when the line store couldn't keep up (counted
//     in o_underruns; zero by design)
//
// naming: frame_ is what's kept for the frame on screen, shown_ the field it shows
// (live_ while that field is still coming in, prev_ once the next one has begun)
// -----------------------------------------------------------------------------

`include "scaler_latency.vh"

module line_mapper #(
    parameter LEAD = `SCALER_LATENCY        // clocks from o_scaler_go to the first active clock
)(
    input  wire        i_clk,
    input  wire        i_panel800,
    input  wire [settings_pkg::SCALE_BITS-1:0] i_scale,     // SCALE_NEAREST: no interpolation
    input  wire [5:0]  i_scan_en,           // scanlines per mode: 240p 288p 480i 576i 480p 576p

    // ---- the raster (lcd_raster)
    input  wire        i_frame_start,       // one clock: a locked frame starts
    input  wire        i_line_end,          // the last clock of a line
    input  wire [11:0] i_h_count,           // clocks since the line began
    input  wire        i_in_active_line,
    input  wire [9:0]  i_active_line,       // 0 .. 479 on the active lines
    input  wire        i_frame_locked,
    input  wire        i_frame_show,

    // ---- the frame that starts (window_policy, frame_timing, report_crossing)
    input  out_ctrl_pkg::window_t i_window,
    input  out_ctrl_pkg::timing_t i_timing,
    input  out_ctrl_pkg::report_t i_report,       // its standard and bus rate

    // ---- the fields in the line store (report_crossing): the one in progress and the
    // one before it
    input  out_ctrl_pkg::live_t   i_live,

    // ---- to the scaler, valid from o_scaler_go
    output wire        o_scaler_go,         // one clock (header)
    output wire        o_scaler_black,
    output wire        o_scaler_top_in_b,   // the top source line is in bank B
    output wire [3:0]  o_scaler_slot_a,
    output wire [3:0]  o_scaler_slot_b,
    output wire [4:0]  o_scaler_weight,     // weight of the bottom line
    output wire [6:0]  o_scaler_hsharp,     // horizontal sharpness
    output wire        o_scaler_nearest,    // no interpolation
    output wire        o_scaler_dark,       // scanline: a dark line
    output wire signed [27:0] o_scaler_pos0,    // the first pixel's position, in store pixels
    output wire [17:0] o_scaler_step,
    output wire [10:0] o_scaler_src_width,  // pixels in the source line

    // ---- status
    output wire [15:0] o_underruns
);

// ============================================================ constants
// the steps at the start of each active line, by the clock of the line they're in
localparam [11:0] STEP_POSITION = 12'd1;    // this line's source position
localparam [11:0] STEP_LINE     = 12'd2;    // the window line and the weight
localparam [11:0] STEP_PLACE    = 12'd3;    // where that line is in the field, and in the store
localparam [11:0] STEP_STORED   = 12'd4;    // are it and the line below in the store?
// the store's lines, as a line number (below)
localparam signed [11:0] STORE_LINES = line_store_pkg::STORE_LINES;
// the Scanlines checkbox per mode (i_scan_en bits)
localparam [2:0] SL_240P = 3'd0;
localparam [2:0] SL_288P = 3'd1;
localparam [2:0] SL_480I = 3'd2;
localparam [2:0] SL_576I = 3'd3;
localparam [2:0] SL_480P = 3'd4;
localparam [2:0] SL_576P = 3'd5;

// ============================================================ declarations
// ---- the frame on screen
logic               frame_interlaced = 1'b0;
logic               frame_pal        = 1'b0;
logic               frame_30khz      = 1'b0;
logic [9:0]         frame_first      = 10'd0;
logic [9:0]         frame_height     = 10'd0;
logic [9:0]         frame_de_start   = 10'd0;
logic [17:0]        frame_vstep      = 18'd0;
logic [17:0]        frame_hstep      = scaler_pkg::STEP_ONE;
logic [6:0]         frame_vsharp     = scaler_pkg::SHARPNESS_ONE;
logic [6:0]         frame_hsharp     = scaler_pkg::SHARPNESS_ONE;
logic signed [27:0] frame_x0         = 28'sd0;
logic [2:0]         frame_seq        = 3'd0;      // the input field this frame shows
logic signed [27:0] src_y            = 28'sd0;    // the output line's source position

// ---- this line
logic signed [27:0] src_y_line    = 28'sd0;    // src_y, held at 0 above the window
logic               second_copy   = 1'b0;      // the line shows its source line a second time (2x)
logic [9:0]         src_line      = 10'd0;     // the window line above the output line
logic [4:0]         weight        = 5'd0;      // of the line below it
logic [10:0]        field_line    = 11'd0;     // src_line as a line of the field
logic signed [11:0] store_line    = 12'sd0;    // ... and as a line written to the store
logic               top_stored    = 1'b0;      // src_line is in the store
logic               bottom_stored = 1'b0;      // the line below it is
logic               writer_behind = 1'b0;      // the store's writer hasn't got there yet
logic               writer_lapped = 1'b0;      // ... or has overwritten it

// ---- to the scaler
logic               scaler_go_r        = 1'b0;
logic               scaler_black_r     = 1'b1;
logic               scaler_top_in_b_r  = 1'b0;
logic [3:0]         scaler_slot_a_r    = 4'd0;
logic [3:0]         scaler_slot_b_r    = 4'd0;
logic [4:0]         scaler_weight_r    = 5'd0;
logic [6:0]         scaler_hsharp_r    = scaler_pkg::SHARPNESS_ONE;
logic               scaler_nearest_r   = 1'b0;
logic               scaler_dark_r      = 1'b0;
logic signed [27:0] scaler_pos0_r      = 28'sd0;
logic [17:0]        scaler_step_r      = scaler_pkg::STEP_ONE;
logic [10:0]        scaler_src_width_r = 11'd0;
logic [15:0]        underruns_r        = 16'd0;

// ============================================================ functions
// a line count as a signed number, for differences that can go below zero
function signed [11:0] line_number(input [9:0] line);
    line_number = $signed({2'b00, line});
endfunction

// where a store line is: its slot is the line mod STORE_LINES (32);
// even slots are in bank A, odd ones in bank B, and a bank numbers its slots 0 .. 15
function in_bank_b(input signed [11:0] line);
    in_bank_b = line[0];
endfunction

function [3:0] bank_slot(input signed [11:0] line);
    bank_slot = line[4:1];
endfunction

// ============================================================ the frame on screen
wire        nearest            = i_scale[settings_pkg::SCALE_NEAREST];
wire [11:0] first_active_clock = i_panel800 ? panel_pkg::FIRST_ACTIVE_800
                                            : panel_pkg::FIRST_ACTIVE_640;

// the first output line's centre, in source lines: (step - 1) / 2
wire signed [27:0] vstep_now = scaler_pkg::step_position(i_timing.vstep);
wire signed [27:0] y0_frame  = (vstep_now - scaler_pkg::POSITION_ONE) >>> 1;

always_ff @(posedge i_clk) begin : frame_latch
    if (i_frame_start) begin
        frame_interlaced <= i_window.interlaced;
        frame_pal        <= i_report.pal;
        frame_30khz      <= i_report.bus_30khz;
        frame_seq        <= i_live.seq;
        frame_first      <= i_window.first_line;
        frame_height     <= i_window.height;
        frame_de_start   <= i_window.de_start;
        frame_vstep      <= i_timing.vstep;
        frame_hstep      <= i_timing.hstep;
        frame_vsharp     <= i_timing.vsharp;
        frame_hsharp     <= i_timing.hsharp;
        frame_x0         <= i_timing.x0;
    end
end

// bob: the field with the mid-line VSync starts half a field line lower (one output
// line when line-doubled, with weights of none or all only)
always_ff @(posedge i_clk) begin : source_position
    if (i_frame_start) begin
        if (i_window.interlaced && i_live.vs_mid) begin
            src_y <= y0_frame - scaler_pkg::POSITION_HALF;
        end else begin
            src_y <= y0_frame;
        end
    end else if (i_line_end && i_in_active_line && i_frame_locked) begin
        src_y <= src_y + scaler_pkg::step_position(frame_vstep);
    end
end

// ============================================================ this line
// scanlines: with an exact 2x vertical scale the second copy of
// each source line is dark: the line whose position, not yet held at 0 and moved down by
// half a line, is past the half. That alternates with the bob field (the mid-line field
// sits half a field line lower). Otherwise the odd active lines (0-based) are dark
wire signed [27:0] src_y_half = src_y + scaler_pkg::POSITION_HALF;
// which of the six modes the frame is, for the Scanlines checkboxes
logic [2:0] scan_mode;
always_comb begin : scanline_mode
    casez ({frame_30khz, frame_interlaced, frame_pal})
        3'b1?0:  scan_mode = SL_480P;     // 30 kHz bus: always progressive
        3'b1?1:  scan_mode = SL_576P;
        3'b010:  scan_mode = SL_480I;
        3'b011:  scan_mode = SL_576I;
        3'b000:  scan_mode = SL_240P;
        default: scan_mode = SL_288P;
    endcase
end
wire exact_2x  = (frame_vstep == scaler_pkg::STEP_HALF);
wire line_dark = i_scan_en[scan_mode] && (exact_2x ? second_copy : i_active_line[0]);

// the weight of the line below (scaler_pkg)
wire [5:0] line_fraction = scaler_pkg::fraction64(src_y_line);
wire [4:0] weight_now    = nearest ? scaler_pkg::nearest_weight(line_fraction)
                                   : scaler_pkg::sharp_weight(line_fraction, frame_vsharp);

// the values of the field this frame shows: still in progress, or just finished
wire       shown_is_live  = (i_live.seq == frame_seq);
wire       shown_is_prev  = (i_live.seq == frame_seq + 3'd1);
wire [9:0] shown_first    = shown_is_live ? i_live.first_line : i_live.prev_first_line;
wire [9:0] shown_written  = shown_is_live ? i_live.written    : i_live.prev_written;
wire [9:0] shown_de_start = shown_is_live ? i_live.de_start   : i_live.prev_de_start;
wire [9:0] shown_de_width = shown_is_live ? i_live.de_width   : i_live.prev_de_width;
wire       shown_ok       = shown_is_live ? i_live.ok         : (shown_is_prev && i_live.prev_ok);
wire       shown_known    = (shown_is_live || shown_is_prev) &&
                            (shown_first != in_timing_pkg::NO_LINE);

// step 4's questions. Store lines count from the field's first active line; the store
// holds the last STORE_LINES of them
wire signed [11:0] store_line_below = store_line + 12'sd1;
wire signed [11:0] written_shown    = line_number(shown_written);
wire signed [11:0] written_live     = line_number(i_live.written);
wire               top_in_store     = (store_line >= 0) && (store_line < written_shown);
wire               bottom_in_store  = (store_line_below >= 0) && (store_line_below < written_shown);
wire               bottom_in_window = (src_line + 10'd1 < frame_height);
// a window line that is still to come in this field: the field hasn't got that far, and
// the line below isn't written yet
wire window_goes_on  = (field_line + 11'd1 < frame_first + frame_height);
wire field_not_there = (i_live.lines <= field_line + 11'd2);
wire below_written   = (i_live.first_line != in_timing_pkg::NO_LINE) && (store_line_below >= 0) &&
                       (store_line_below < written_live);
// the top tap: store_line, or the line below at the top edge
wire signed [11:0] top_tap = (store_line >= 0) ? store_line : store_line_below;

always_ff @(posedge i_clk) begin : line_steps
    if (i_in_active_line) begin
        if (i_h_count == STEP_POSITION) begin
            src_y_line  <= (src_y < 0) ? 28'sd0 : src_y;
            second_copy <= scaler_pkg::past_half(src_y_half);
        end
        if (i_h_count == STEP_LINE) begin
            src_line <= scaler_pkg::whole_part(src_y_line);
            weight   <= weight_now;
        end
        if (i_h_count == STEP_PLACE) begin
            field_line <= frame_first + src_line;
            store_line <= line_number(frame_first) + line_number(src_line) -
                          line_number(shown_first);
        end
        if (i_h_count == STEP_STORED) begin
            top_stored    <= shown_known && top_in_store;
            bottom_stored <= shown_known && bottom_in_store && bottom_in_window;
            writer_behind <= shown_is_live && window_goes_on && field_not_there && !below_written;
            // the writer has reached the line STORE_LINES after the top tap, which
            // reuses the top line's slot; the reader sweeps a line faster than the
            // writer, so a read that starts first stays ahead (only for a line that is
            // shown: the top tap)
            writer_lapped <= shown_is_live && (shown_first != in_timing_pkg::NO_LINE) &&
                             (store_line_below >= 0) &&
                             (written_live >= top_tap + STORE_LINES);
        end
    end
end

// ============================================================ the handover
// a line goes black when there's no picture to show, when the line store couldn't keep
// up (counted as an underrun), or when the source lines it needs don't exist
wire no_picture = !i_frame_locked || !i_frame_show || !shown_ok;
wire store_late = writer_behind || (writer_lapped && (top_stored || bottom_stored));
wire no_source  = !top_stored && !bottom_stored;
// next to a missing line (letterbox bar, window edge) a line is shown only where it has
// the larger weight: the missing one wins and the line is black
wire missing_wins = (top_stored && !bottom_stored && weight >= scaler_pkg::HALF_WEIGHT) ||
                    (!top_stored && bottom_stored && weight < scaler_pkg::HALF_WEIGHT);
wire black    = no_picture || store_late || no_source || missing_wins;
wire handover = i_in_active_line && (i_h_count == first_active_clock - LEAD);

// the first pixel's position in the store: its place in the window, plus the window's
// DE start less this field's
wire signed [27:0] de_start_shift = scaler_pkg::whole_position(frame_de_start) -
                                    scaler_pkg::whole_position(shown_de_start);

always_ff @(posedge i_clk) begin : to_scaler
    scaler_go_r <= handover;
    if (handover) begin
        scaler_black_r     <= black;
        scaler_dark_r      <= line_dark;
        scaler_step_r      <= frame_hstep;
        scaler_hsharp_r    <= frame_hsharp;
        scaler_nearest_r   <= nearest;
        scaler_src_width_r <= shown_de_width;
        scaler_pos0_r      <= frame_x0 + de_start_shift;
        if (!black) begin
            if (top_stored) begin
                // top = src_line, bottom = the line below (or src_line again at the bottom
                // edge). One of the two is in bank A, the other in bank B
                scaler_top_in_b_r <= in_bank_b(store_line);
                scaler_slot_a_r   <= in_bank_b(store_line) ? bank_slot(store_line_below)
                                                           : bank_slot(store_line);
                scaler_slot_b_r   <= in_bank_b(store_line) ? bank_slot(store_line)
                                                           : bank_slot(store_line_below);
                scaler_weight_r   <= bottom_stored ? weight : 5'd0;
            end else begin
                // the top edge of the active area: the line below only
                scaler_top_in_b_r <= in_bank_b(store_line_below);
                scaler_slot_a_r   <= bank_slot(store_line_below);
                scaler_slot_b_r   <= bank_slot(store_line_below);
                scaler_weight_r   <= 5'd0;
            end
        end
    end
end

always_ff @(posedge i_clk) begin : underrun_count
    if (handover && !no_picture && store_late) begin
        underruns_r <= underruns_r + 16'd1;
    end
end

// ============================================================ outputs
assign o_scaler_go        = scaler_go_r;
assign o_scaler_black     = scaler_black_r;
assign o_scaler_top_in_b  = scaler_top_in_b_r;
assign o_scaler_slot_a    = scaler_slot_a_r;
assign o_scaler_slot_b    = scaler_slot_b_r;
assign o_scaler_weight    = scaler_weight_r;
assign o_scaler_hsharp    = scaler_hsharp_r;
assign o_scaler_nearest   = scaler_nearest_r;
assign o_scaler_dark      = scaler_dark_r;
assign o_scaler_pos0      = scaler_pos0_r;
assign o_scaler_step      = scaler_step_r;
assign o_scaler_src_width = scaler_src_width_r;
assign o_underruns        = underruns_r;

endmodule
