// -----------------------------------------------------------------------------
// out_ctrl: runs the panel's raster, locks it to the Wii's fields, decides how the
// picture is scaled and placed, and tells the scaler which source lines and weights to
// use on every output line. This file is the wiring between the five modules that do it
//
// clocks: i_clk is clk_lcd (the panel clock); in_timing's values arrive on i_vclk and
// cross in report_crossing
//
// latency: each active line's settings go to the scaler LEAD clocks before the line's
// first pixel, so that pixel lands exactly on the line's first active clock
//
// how it works:
//   1. frame lock: one output frame per input field. After each field's report (just
//      after its VSync) frame_timing schedules the next output frame, so that its first
//      active line starts a few input lines after the window's first line has begun to
//      arrive. Without a stable input lcd_raster free-runs at ~60 Hz and the picture is
//      black
//   2. line timing: a frame is a whole number of lines of one length, the field's time
//      / the frame's lines, the fraction of a clock dithered over the lines
//      (frame_timing, lcd_raster). The lines are chosen so that the panel's active lines
//      take about as long as the window's shown lines plus a few margin lines of the
//      input; the margin keeps the vertical blanking under about 2.8 ms
//   3. picking the window (window_policy): which lines and
//      pixels of the input are shown, from the standard, the picture's size and the
//      OSD's Scaling settings
//   4. per output line (line_mapper): the source position moves on by shown lines /
//      active lines. The scaler gets the two source lines around it and the weight
//      between them
//   5. black lines (line_mapper): when the input isn't stable, a source line isn't there
//      (letterbox bars, window edges), or the line store couldn't keep up (counted as
//      underruns, zero by design)
//
// naming: report_ is the field report being processed, live_ the field in progress and
// prev_ the one before it, next_ what's computed for the next frame
// -----------------------------------------------------------------------------

`include "scaler_latency.vh"

module out_ctrl #(
    parameter LEAD = `SCALER_LATENCY    // clocks from o_scaler_go to the line's first active clock
)(
    // ---- from in_timing and the line store (VClock)
    input  wire        i_vclk,
    input  wire        i_report_valid,
    input  wire [9:0]  i_report_lines,
    input  wire [11:0] i_report_line_vclks,
    input  wire [9:0]  i_report_first_line,
    input  wire [9:0]  i_report_active,
    input  wire [9:0]  i_report_de_start,
    input  wire [9:0]  i_report_de_width,
    input  wire        i_report_30khz,
    input  wire        i_report_pal,
    input  wire        i_blank,
    input  wire        i_interlaced,
    input  wire        i_stable,
    input  wire        i_live_event,
    input  wire [9:0]  i_live_lines,
    input  wire [9:0]  i_live_first_line,
    input  wire [9:0]  i_live_de_start,
    input  wire [9:0]  i_live_de_width,
    input  wire        i_live_vs_mid,
    input  wire        i_live_ok,
    input  wire        i_field_start,
    input  wire        i_line_done,

    // ---- settings (clk_lcd)
    input  wire        i_clk,
    input  wire        i_panel800,      // 0: 640x480 at 31.5 MHz, 1: 800x480 at 36 MHz
    input  wire [settings_pkg::SCALE_BITS-1:0] i_scale,     // the scaling choices (SCALE_*)
    input  wire [5:0]  i_scan_en,       // scanlines per mode: 240p 288p 480i 576i 480p 576p (OSD)
    input  wire        i_osc_mode,      // i_clk is the 25 MHz oscillator (no VClock)

    // ---- the raster (clk_lcd)
    output wire        o_hs_n,
    output wire        o_vs_n,
    output wire        o_front_porch,   // front porch: the frame's active lines are done

    // ---- to the scaler: o_scaler_go one clock, LEAD clocks before the line's first pixel
    output wire        o_scaler_go,
    output wire        o_scaler_kill,       // frame start: the scaler drops a line in flight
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
    output wire [9:0]  o_out_width,     // output pixels per line

    // ---- status
    output wire        o_locked,
    output wire        o_showing,
    output wire [15:0] o_frames,
    output wire [15:0] o_underruns,
    output wire [15:0] o_early_starts,  // locked starts missed outside the front porch

    // ---- the OSD Status page
    output wire        o_status_valid,          // stable, not blank
    output wire        o_status_pal,
    output wire        o_status_30khz,
    output wire        o_status_interlaced,
    output wire        o_status_cinematic,      // a cinematic window, at the normal window's scale
    output wire [9:0]  o_status_lines,          // lines of the field (report)
    output wire [9:0]  o_status_prev_lines,     // lines of the report before
    output wire [11:0] o_status_line_vclks,     // line length, VClocks
    output wire [9:0]  o_status_active,         // active lines of the field
    output wire [9:0]  o_status_de_width,       // active width, pixels
    output wire [9:0]  o_status_shown_lines,    // window lines shown on the panel's active lines
    output wire [9:0]  o_status_margin_lines,   // extra input lines the output trails by
    output wire [9:0]  o_status_out_width,      // picture width on the panel
    output wire [9:0]  o_status_de_start,       // DE start, pixels after the HSync pixel - 1
    output wire [9:0]  o_status_first_line      // HSync count of the first active line
);

// ============================================================ declarations
// ---- the report of the field that ended, and the fields in the line store (clk_lcd)
wire                   report_event;
out_ctrl_pkg::report_t report;
out_ctrl_pkg::live_t   live;

// ---- the next frame
wire                   start_due;
wire                   start_soon;      // the next frame starts in less than half a line
out_ctrl_pkg::window_t next_window;     // which lines and pixels of the field it shows
out_ctrl_pkg::timing_t next_timing;     // its line length and scaling steps
wire                   policy_done;     // one clock: window_policy has decided
wire [9:0]             margin_lines;    // input lines the output trails by
wire                   centred;         // horizontally: centred at 1x or 2x, not filling
wire                   fits_2x;         // ... and 2x fits
wire [9:0]             out_width;       // the panel's pixels per line
wire                   panel_changed;

// ---- the raster
wire        frame_start;
wire        line_end;
wire [11:0] h_count;
wire        in_active_line;
wire [9:0]  active_line;
wire        frame_locked;
wire        frame_show;

// ============================================================ from VClock
report_crossing u_crossing (
    .i_vclk              (i_vclk),
    .i_report_valid      (i_report_valid),
    .i_report_lines      (i_report_lines),
    .i_report_line_vclks (i_report_line_vclks),
    .i_report_first_line (i_report_first_line),
    .i_report_active     (i_report_active),
    .i_report_de_start   (i_report_de_start),
    .i_report_de_width   (i_report_de_width),
    .i_report_30khz      (i_report_30khz),
    .i_report_pal        (i_report_pal),
    .i_blank             (i_blank),
    .i_interlaced        (i_interlaced),
    .i_stable            (i_stable),
    .i_live_event        (i_live_event),
    .i_live_lines        (i_live_lines),
    .i_live_first_line   (i_live_first_line),
    .i_live_de_start     (i_live_de_start),
    .i_live_de_width     (i_live_de_width),
    .i_live_vs_mid       (i_live_vs_mid),
    .i_live_ok           (i_live_ok),
    .i_field_start       (i_field_start),
    .i_line_done         (i_line_done),
    .i_clk               (i_clk),
    .o_report_event      (report_event),
    .o_report            (report),
    .o_live              (live)
);

// ============================================================ the next frame
// what it shows ...
window_policy u_policy (
    .i_clk                (i_clk),
    .i_panel800           (i_panel800),
    .i_out_width          (out_width),
    .i_panel_changed      (panel_changed),
    .i_scale              (i_scale),
    .i_report_event       (report_event),
    .i_report             (report),
    .o_done               (policy_done),
    .o_window             (next_window),
    .o_margin_lines       (margin_lines),
    .o_centred            (centred),
    .o_fits_2x            (fits_2x),
    .o_status_valid       (o_status_valid),
    .o_status_cinematic   (o_status_cinematic),
    .o_status_prev_lines  (o_status_prev_lines),
    .o_status_shown_lines (o_status_shown_lines)
);

// ... and its line length, steps and start time
frame_timing u_timing (
    .i_clk              (i_clk),
    .i_panel800         (i_panel800),
    .i_report_event     (report_event),
    .i_report           (report),
    .i_start            (policy_done),
    .i_window           (next_window),
    .i_margin_lines     (margin_lines),
    .i_centred          (centred),
    .i_fits_2x          (fits_2x),
    .i_prev_lines       (o_status_prev_lines),
    .o_start_due        (start_due),
    .o_start_soon       (start_soon),
    .o_timing           (next_timing),
    .o_out_width        (out_width),
    .o_panel_changed    (panel_changed),
    .o_status_out_width (o_status_out_width)
);

// ============================================================ the raster
lcd_raster u_raster (
    .i_clk            (i_clk),
    .i_panel800       (i_panel800),
    .i_osc_mode       (i_osc_mode),
    .i_panel_changed  (panel_changed),
    .i_start_due      (start_due),
    .i_start_soon     (start_soon),
    .i_window         (next_window),
    .i_timing         (next_timing),
    .o_hs_n           (o_hs_n),
    .o_vs_n           (o_vs_n),
    .o_front_porch    (o_front_porch),
    .o_frame_start    (frame_start),
    .o_line_end       (line_end),
    .o_h_count        (h_count),
    .o_in_active_line (in_active_line),
    .o_active_line    (active_line),
    .o_frame_locked   (frame_locked),
    .o_frame_show     (frame_show),
    .o_frames         (o_frames),
    .o_early_starts   (o_early_starts)
);

// ============================================================ each output line
line_mapper #(
    .LEAD (LEAD)
) u_mapper (
    .i_clk              (i_clk),
    .i_panel800         (i_panel800),
    .i_scale            (i_scale),
    .i_scan_en          (i_scan_en),
    .i_frame_start      (frame_start),
    .i_line_end         (line_end),
    .i_h_count          (h_count),
    .i_in_active_line   (in_active_line),
    .i_active_line      (active_line),
    .i_frame_locked     (frame_locked),
    .i_frame_show       (frame_show),
    .i_window           (next_window),
    .i_timing           (next_timing),
    .i_report           (report),
    .i_live             (live),
    .o_scaler_go        (o_scaler_go),
    .o_scaler_black     (o_scaler_black),
    .o_scaler_top_in_b  (o_scaler_top_in_b),
    .o_scaler_slot_a    (o_scaler_slot_a),
    .o_scaler_slot_b    (o_scaler_slot_b),
    .o_scaler_weight    (o_scaler_weight),
    .o_scaler_hsharp    (o_scaler_hsharp),
    .o_scaler_nearest   (o_scaler_nearest),
    .o_scaler_dark      (o_scaler_dark),
    .o_scaler_pos0      (o_scaler_pos0),
    .o_scaler_step      (o_scaler_step),
    .o_scaler_src_width (o_scaler_src_width),
    .o_underruns        (o_underruns)
);

// ============================================================ outputs
assign o_scaler_kill = frame_start;
assign o_out_width   = out_width;
assign o_locked      = frame_locked;
assign o_showing     = frame_show;

// the Status page's copy of the report
assign o_status_pal          = report.pal;
assign o_status_30khz        = report.bus_30khz;
assign o_status_interlaced   = report.interlaced;
assign o_status_lines        = report.lines;
assign o_status_line_vclks   = report.line_vclks;
assign o_status_active       = report.active;
assign o_status_de_width     = report.de_width;
assign o_status_de_start     = report.de_start;
assign o_status_first_line   = report.first_line;
assign o_status_margin_lines = margin_lines;

endmodule
