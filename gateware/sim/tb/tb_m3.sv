// -----------------------------------------------------------------------------
// tb_m3: the whole video path, from the VI bus to the panel's signals
//
//   vi_script_gen -> gc_decoder -> in_timing -> line_store -> out_ctrl + scaler
//
// The VI bus comes from a raster script made from a hardware capture
// (sim/gen/script_from_records.py). The panel clock is exactly VClock x 7/12 (the
// 640x480 panel) or x 2/3 (+PANEL800), as the PLL makes it
//
// what it prints, for sim/run_m3.sh and sim/m3_check.py:
//   REP ...   every report of in_timing (as M2's FLD lines)
//   FS  ...   every locked frame start: the frame's window and timing
//   LN  ...   every active line's mapping to source lines, when the scaler starts
//   DK  ...   every shown line: is it a dark scanline, and which source line it shows
//   PX  ...   every 16th active line of a showing frame: its 640 or 800 RGB pixels
//   FRM ...   every output frame: clocks, lines, DE lines and pixels, blanking, sync to DE,
//             and its shortest and longest line (HSync to HSync)
//   END ...   frame, underrun and early-start counts
//
//   +SCRIPT=<script.txt>   the raster script
//   +PANEL800              the 800x480 panel
//   +CFG=<n>               out_ctrl's scale
//   +CFG2=<n> +CFGAT=<f>   ... changed to n when the script reaches field f (+CFGNS=<ns>
//                          into that field)
//   +DUMPALL               PX for every line, not every 16th
//
// The FS, LN and DK lines read registers inside out_ctrl (u_out_ctrl.u_policy,
// .u_timing, .u_raster, .u_mapper): the checker needs the line mapping's own view
//
// run: sim/run_m3.sh
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_m3;

localparam integer NEVER = 99999;               // start value for a running minimum

// ---- options
logic       panel800 = 1'b0, dump_all = 1'b0;
logic [6:0] scale = 7'd0;
integer     cfg_arg;

initial begin
    if ($test$plusargs("PANEL800")) begin
        panel800 = 1'b1;
    end
end

initial begin
    if ($value$plusargs("CFG=%d", cfg_arg)) begin
        scale = cfg_arg;
    end
end

initial begin
    if ($test$plusargs("DUMPALL")) begin
        dump_all = 1'b1;
    end
end

// ---- clocks. VClock is 53.95 MHz (a period of 18.536 ns = 28 x 662 ps), so that both
// panel clocks come out exact
logic vclk = 1'b0;
always #9.268 vclk = ~vclk;

logic clk = 1'b0;
initial begin
    #1;
    forever begin
        if (panel800) begin
            #13.902 clk = ~clk;                 // x 2/3
        end else begin
            #15.888 clk = ~clk;                 // x 7/12
        end
    end
end

// ============================================================ the chain under test
wire [7:0]  vdata;
wire        csel, script_done;
wire [15:0] script_field;                       // the field the generator is sending

vi_script_gen u_script (
    .i_vclk  (vclk),
    .o_vdata (vdata),
    .o_csel  (csel),
    .o_done  (script_done),
    .o_field (script_field)
);

// a change of the scale setting while the picture runs, as the OSD makes it: +CFG2=<n>
// from the script's field +CFGAT=<field> on, at a moment in that field given by
// +CFGNS=<ns after the field begins> (default 0)
integer cfg2_arg = -1, cfg_at_arg = -1, cfg_ns_arg = 0;
initial begin
    if ($value$plusargs("CFG2=%d", cfg2_arg) && $value$plusargs("CFGAT=%d", cfg_at_arg)) begin
        void'($value$plusargs("CFGNS=%d", cfg_ns_arg));
        wait (script_field == cfg_at_arg);
        #(cfg_ns_arg);
        @(posedge clk);
        scale <= cfg2_arg;
        $display("CFG %0d at field %0d", cfg2_arg, cfg_at_arg);
    end
end

wire        pix_ce, pix_is_cb, pix_de, pix_hs, pix_vs, pix_field;
wire        is_progressive, is_30khz, is_pal;
wire [7:0]  pix_y, pix_c, pix_flags;

gc_decoder u_decoder (
    .i_vclk           (vclk),
    .i_vdata          (vdata),
    .i_csel           (csel),
    .o_pix_ce         (pix_ce),
    .o_pix_y          (pix_y),
    .o_pix_c          (pix_c),
    .o_pix_is_cb      (pix_is_cb),
    .o_pix_de         (pix_de),
    .o_pix_hs         (pix_hs),
    .o_pix_vs         (pix_vs),
    .o_pix_field      (pix_field),
    .o_pix_flags      (pix_flags),
    .o_is_progressive (is_progressive),
    .o_is_30khz       (is_30khz),
    .o_is_pal         (is_pal)
);

wire [9:0]  src_line;
wire [2:0]  field_id;
wire        field_start;
wire        report_valid, report_mixed, report_vs_mid, report_30khz, report_prog, report_pal;
wire        report_field_bit, report_cadence_fault;
wire [9:0]  report_lines, report_first_line, report_active, report_de_start, report_de_width;
wire [11:0] report_line_vclks, report_vs_offset;
wire [9:0]  live_lines, live_first_line, live_de_start, live_de_width;
wire        live_vs_mid, live_event, live_ok;
wire        blank, interlaced, stable;

in_timing u_in_timing (
    .i_vclk                 (vclk),
    .i_pix_ce               (pix_ce),
    .i_pix_de               (pix_de),
    .i_pix_hs               (pix_hs),
    .i_pix_vs               (pix_vs),
    .i_pix_flags            (pix_flags),
    .i_is_30khz             (is_30khz),
    .i_cadence_error        (1'b0),
    .o_src_line             (src_line),
    .o_field_id             (field_id),
    .o_field_start          (field_start),
    .o_report_valid         (report_valid),
    .o_report_lines         (report_lines),
    .o_report_line_vclks    (report_line_vclks),
    .o_report_mixed         (report_mixed),
    .o_report_vs_offset     (report_vs_offset),
    .o_report_vs_mid        (report_vs_mid),
    .o_report_first_line    (report_first_line),
    .o_report_active        (report_active),
    .o_report_de_start      (report_de_start),
    .o_report_de_width      (report_de_width),
    .o_report_30khz         (report_30khz),
    .o_report_prog          (report_prog),
    .o_report_pal           (report_pal),
    .o_report_field_bit     (report_field_bit),
    .o_report_cadence_fault (report_cadence_fault),
    .o_live_lines           (live_lines),
    .o_live_first_line      (live_first_line),
    .o_live_de_start        (live_de_start),
    .o_live_de_width        (live_de_width),
    .o_live_vs_mid          (live_vs_mid),
    .o_live_event           (live_event),
    .o_live_ok              (live_ok),
    .o_blank                (blank),
    .o_interlaced           (interlaced),
    .o_stable               (stable)
);

wire        line_done;
wire [4:0]  done_slot;
wire [9:0]  done_line;
wire [8:0]  done_pairs;
wire [7:0]  dropped_px;
wire [3:0]  a_slot, b_slot;
wire [8:0]  a_pair, b_pair;
wire [31:0] a_data, b_data;

line_store u_line_store (
    .i_vclk       (vclk),
    .i_pix_ce     (pix_ce),
    .i_pix_de     (pix_de),
    .i_pix_is_cb  (pix_is_cb),
    .i_pix_y      (pix_y),
    .i_pix_c      (pix_c),
    .i_src_line   (src_line),
    .o_line_done  (line_done),
    .o_done_slot  (done_slot),
    .o_done_line  (done_line),
    .o_done_pairs (done_pairs),
    .o_dropped_px (dropped_px),
    .i_rclk       (clk),
    .i_a_slot     (a_slot),
    .i_a_pair     (a_pair),
    .o_a_data     (a_data),
    .i_b_slot     (b_slot),
    .i_b_pair     (b_pair),
    .o_b_data     (b_data)
);

wire        hs_n, vs_n, locked, showing;
wire        scaler_go, scaler_kill, scaler_black, scaler_top_in_b, scaler_nearest, scaler_dark;
wire [3:0]  scaler_slot_a, scaler_slot_b;
wire [4:0]  scaler_weight;
wire [6:0]  scaler_hsharp;
wire signed [27:0] scaler_pos0;
wire [17:0] scaler_step;
wire [10:0] scaler_src_width;
wire [9:0]  out_width;
wire [15:0] frames, underruns, early_starts;

out_ctrl u_out_ctrl (
    .i_vclk              (vclk),
    .i_report_valid      (report_valid),
    .i_report_lines      (report_lines),
    .i_report_line_vclks (report_line_vclks),
    .i_report_first_line (report_first_line),
    .i_report_active     (report_active),
    .i_report_de_start   (report_de_start),
    .i_report_de_width   (report_de_width),
    .i_report_30khz      (report_30khz),
    .i_report_pal        (report_pal),
    .i_blank             (blank),
    .i_interlaced        (interlaced),
    .i_stable            (stable),
    .i_live_event        (live_event),
    .i_live_lines        (live_lines),
    .i_live_first_line   (live_first_line),
    .i_live_de_start     (live_de_start),
    .i_live_de_width     (live_de_width),
    .i_live_vs_mid       (live_vs_mid),
    .i_live_ok           (live_ok),
    .i_field_start       (field_start),
    .i_line_done         (line_done),
    .i_clk               (clk),
    .i_panel800          (panel800),
    .i_scan_en           (6'b111111),
    .i_osc_mode          (1'b0),
    .i_scale             (scale),
    .o_hs_n              (hs_n),
    .o_vs_n              (vs_n),
    .o_scaler_go         (scaler_go),
    .o_scaler_kill       (scaler_kill),
    .o_scaler_black      (scaler_black),
    .o_scaler_top_in_b   (scaler_top_in_b),
    .o_scaler_slot_a     (scaler_slot_a),
    .o_scaler_slot_b     (scaler_slot_b),
    .o_scaler_weight     (scaler_weight),
    .o_scaler_hsharp     (scaler_hsharp),
    .o_scaler_nearest    (scaler_nearest),
    .o_scaler_dark       (scaler_dark),
    .o_scaler_pos0       (scaler_pos0),
    .o_scaler_step       (scaler_step),
    .o_scaler_src_width  (scaler_src_width),
    .o_out_width         (out_width),
    .o_locked            (locked),
    .o_showing           (showing),
    .o_frames            (frames),
    .o_underruns         (underruns),
    .o_early_starts      (early_starts)
);

// the colour controls are neutral, and the scaler isn't told about dark lines: the
// pixels it gives are the picture alone
wire        de;
wire [23:0] rgb;

scaler u_scaler (
    .i_clk           (clk),
    .i_go            (scaler_go),
    .i_kill          (scaler_kill),
    .i_black         (scaler_black),
    .i_top_in_b      (scaler_top_in_b),
    .i_slot_a        (scaler_slot_a),
    .i_slot_b        (scaler_slot_b),
    .i_weight        (scaler_weight),
    .i_pos0          (scaler_pos0),
    .i_step          (scaler_step),
    .i_hsharp        (scaler_hsharp),
    .i_nearest       (scaler_nearest),
    .i_dark          (1'b0),
    .i_chroma_on     (1'b0),
    .i_luma_bright   (9'd128),
    .i_luma_dark     (9'd128),
    .i_chroma_bright (9'd128),
    .i_chroma_dark   (9'd128),
    .i_gamma         (9'sd0),
    .i_temp_red      (9'd256),
    .i_temp_green    (9'd256),
    .i_temp_blue     (9'd256),
    .i_src_width     (scaler_src_width),
    .i_out_width     (out_width),
    .o_a_slot        (a_slot),
    .o_a_pair        (a_pair),
    .i_a_data        (a_data),
    .o_b_slot        (b_slot),
    .o_b_pair        (b_pair),
    .i_b_data        (b_data),
    .o_de            (de),
    .o_rgb           (rgb)
);

// ============================================================ REP: in_timing's reports
// its report outputs are registers: they hold the report the clock after o_report_valid
logic report_valid_q = 1'b0;

always @(posedge vclk) begin
    report_valid_q <= report_valid;
    if (report_valid_q) begin
        $display("REP %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                 report_lines, report_line_vclks, report_mixed, report_vs_offset, report_vs_mid,
                 report_first_line, report_active, report_de_start, report_de_width, report_30khz,
                 report_prog, report_pal, report_field_bit, report_cadence_fault, blank, interlaced,
                 stable, script_field);
    end
end

// ============================================================ FS: a locked frame starts
always @(posedge clk) begin
    if (u_out_ctrl.u_raster.start_frame) begin
        $write("FS %0d %0d %0d %0d %0d %0d %0d %0d",
               frames + 1, script_field, u_out_ctrl.next_window.show,
               u_out_ctrl.next_window.interlaced, u_out_ctrl.live.vs_mid, u_out_ctrl.next_window.first_line,
               u_out_ctrl.next_window.height, u_out_ctrl.next_window.de_start);
        $write(" %0d %0d %0d %0d %0d %0d %0d %0d",
               u_out_ctrl.next_timing.line_clocks, u_out_ctrl.next_timing.line_rem,
               u_out_ctrl.next_timing.line_den, u_out_ctrl.next_timing.vstep,
               u_out_ctrl.next_timing.hstep, u_out_ctrl.u_policy.margin_lines,
               u_out_ctrl.u_timing.since_report, u_out_ctrl.u_timing.next_start_time);
        $write(" %0d %0d %0d %0d %0d %0d %0d",
               u_out_ctrl.next_timing.vsharp, u_out_ctrl.next_timing.hsharp,
               u_out_ctrl.u_policy.window_sel, scale, u_out_ctrl.u_policy.window_lines,
               u_out_ctrl.u_policy.window_first[u_out_ctrl.u_policy.window_sel],
               u_out_ctrl.report.de_width);
        $display(" %0d %0d",
                 u_out_ctrl.next_timing.x0,
                 u_out_ctrl.u_policy.window_normal[u_out_ctrl.u_policy.window_sel]);
    end
end

// ============================================================ LN: an active line's mapping
always @(posedge clk) begin
    if (scaler_go) begin
        $write("LN %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
               frames, u_out_ctrl.u_raster.v_count - panel_pkg::FIRST_ACTIVE_LINE, scaler_black, scaler_top_in_b, scaler_slot_a,
               scaler_slot_b, scaler_weight, scaler_pos0, scaler_step, scaler_src_width);
        $display(" %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                 u_out_ctrl.u_mapper.store_line, u_out_ctrl.u_mapper.top_stored,
                 u_out_ctrl.u_mapper.bottom_stored, u_out_ctrl.u_mapper.writer_behind,
                 u_out_ctrl.u_mapper.src_line, u_out_ctrl.u_mapper.shown_first,
                 u_out_ctrl.u_mapper.shown_written, u_out_ctrl.u_mapper.shown_ok, scaler_hsharp,
                 u_out_ctrl.u_mapper.writer_lapped);
    end
end

// ============================================================ DK: scanlines
// (every mode's scanlines are on here.) Per shown line: the frame, the active line, is it
// dark, the source line it shows (a field line), the vertical step, and whether the
// frame shows the field whose VSync came mid-line
logic frame_vs_mid = 1'b0;

always @(posedge clk) begin
    if (u_out_ctrl.u_raster.start_frame) begin
        frame_vs_mid <= u_out_ctrl.live.vs_mid;
    end
end

// the line shown is the bottom one of the two when it has the larger weight, or when the
// top one isn't in the store
wire shows_bottom = (scaler_weight >= 5'd8) || !u_out_ctrl.u_mapper.top_stored;

always @(posedge clk) begin
    if (scaler_go && !scaler_black) begin
        $display("DK %0d %0d %0d %0d %0d %0d",
                 frames, u_out_ctrl.u_raster.v_count - panel_pkg::FIRST_ACTIVE_LINE, scaler_dark,
                 $signed(u_out_ctrl.u_mapper.store_line) + (shows_bottom ? 1 : 0),
                 u_out_ctrl.u_mapper.frame_vstep, frame_vs_mid);
    end
end

// ============================================================ PX and FRM: the panel's side
// ---- this frame
integer clock_count = 0;                        // panel clocks since the start
integer clocks = 0, lines = 0, de_lines = 0, nonblack_pixels = 0;
integer de_pixels = 0, de_pixels_min = NEVER, de_pixels_max = 0;    // per DE line
integer blanking_clocks = 0, last_de_end = 0;   // from the last DE of a frame to the next's first
integer frame_number = 0;
logic   frame_locked = 1'b0, frame_showing = 1'b0;
// ---- sync to DE: clocks from the HSync edge to the first DE pixel, lines from VSync to
// the first DE line
integer hs_time = 0, hs_to_de_min = NEVER, hs_to_de_max = 0;
integer hs_period_min = NEVER, hs_period_max = 0;       // HSync to HSync, the frame's lines
integer lines_since_vs = 0, vs_to_de_lines = -1;
logic   de_q = 1'b0, hs_n_q = 1'b1, vs_n_q = 1'b1, dumping = 1'b0;

always @(posedge clk) begin
    clock_count = clock_count + 1;
    clocks      = clocks + 1;

    // an HSync starts
    if (!hs_n && hs_n_q) begin
        // the line that ends here belongs to the frame that is ending
        if (lines > 0) begin
            if (clock_count - hs_time < hs_period_min) begin
                hs_period_min = clock_count - hs_time;
            end
            if (clock_count - hs_time > hs_period_max) begin
                hs_period_max = clock_count - hs_time;
            end
        end
        lines          = lines + 1;
        hs_time        = clock_count;
        lines_since_vs = lines_since_vs + 1;
    end
    if (!vs_n && vs_n_q) begin
        lines_since_vs = 0;
    end
    hs_n_q <= hs_n;

    if (de) begin
        if (!de_q) begin
            // a DE line starts
            de_pixels = 0;
            if (clock_count - hs_time < hs_to_de_min) begin
                hs_to_de_min = clock_count - hs_time;
            end
            if (clock_count - hs_time > hs_to_de_max) begin
                hs_to_de_max = clock_count - hs_time;
            end
            if (de_lines == 0) begin
                // ... the frame's first
                vs_to_de_lines  = lines_since_vs;
                blanking_clocks = clock_count - last_de_end;
                frame_locked    = locked;
                frame_showing   = showing;
                frame_number    = frames;
            end
            dumping = showing && (dump_all || (de_lines % 16 == 0));
            if (dumping) begin
                $write("PX %0d %0d", frames, de_lines);
            end
        end
        de_pixels = de_pixels + 1;
        if (rgb != 24'd0) begin
            nonblack_pixels = nonblack_pixels + 1;
        end
        if (dumping) begin
            $write(" %h", rgb);
        end
    end else if (de_q) begin
        // a DE line ended
        if (dumping) begin
            $write("\n");
        end
        dumping  = 1'b0;
        de_lines = de_lines + 1;
        if (de_pixels < de_pixels_min) begin
            de_pixels_min = de_pixels;
        end
        if (de_pixels > de_pixels_max) begin
            de_pixels_max = de_pixels;
        end
        last_de_end = clock_count;
    end
    de_q <= de;

    // a VSync starts: the frame's line, and start over
    if (!vs_n && vs_n_q) begin
        $display("FRM %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                 frame_number, clocks, lines, de_lines, de_pixels_min, de_pixels_max, blanking_clocks,
                 frame_locked, frame_showing, underruns, early_starts, nonblack_pixels, hs_to_de_min,
                 hs_to_de_max, vs_to_de_lines, hs_period_min, hs_period_max);
        clocks          = 0;
        lines           = 0;
        de_lines        = 0;
        de_pixels_min   = NEVER;
        de_pixels_max   = 0;
        nonblack_pixels = 0;
        hs_to_de_min    = NEVER;
        hs_to_de_max    = 0;
        vs_to_de_lines  = -1;
        hs_period_min   = NEVER;
        hs_period_max   = 0;
    end
    vs_n_q <= vs_n;
end

// ============================================================ the end
initial begin
    wait (script_done);
    #200_000;
    $display("END frames %0d underruns %0d early %0d", frames, underruns, early_starts);
    $finish;
end

endmodule
