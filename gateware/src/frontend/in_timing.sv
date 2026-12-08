// -----------------------------------------------------------------------------
// in_timing: measures the decoded video's raster, field by field, and classifies it
//
// clock: i_vclk is the Wii's VClock; everything here runs on it
//
// latency: o_field_start pulses the clock after the VSync starts, with the o_report_
// values; o_report_valid and the classification follow 2 clocks after o_field_start
//
// how it works:
//   1. a field runs from one VSync start to the next. While it runs, the measurement
//      counts its lines and active lines, line lengths, the first active line and the
//      DE window
//   2. at the VSync that ends it, the field's report goes out (o_report_*; the ports
//      say what each value is), and the measurement starts over for the next field
//   3. two clocks later the field is classified (o_report_valid):
//        blank       no active line (the Wii's load and fade screens)
//        interlaced  not progressive, and the VSync alternates between line start and
//                    mid-line from field to field
//        stable      the timing key {line length, lines, VSync mid-line, 30 kHz, prog,
//                    PAL} equals that of the field two back (period 2 covers interlace)
//                    for STABLE_N fields in a row, with no mixed line lengths, no CSel
//                    cadence fault, and a plausible SD raster (below). The window
//                    (first line / active / DE start / width) isn't part of the key: a
//                    window change is a geometry change, not a mode change
//   4. live values describe the field in progress (o_live_*), and o_live_ok says it
//      still matches the field before
//
// per pixel, for the line store: o_src_line is the index of the current active line
// within the field (valid while DE); o_field_id counts fields
// -----------------------------------------------------------------------------

module in_timing #(
    parameter STABLE_N = 4
)(
    input  wire        i_vclk,

    // pixels from the decoder
    input  wire        i_pix_ce,
    input  wire        i_pix_de,
    input  wire        i_pix_hs,
    input  wire        i_pix_vs,
    input  wire [7:0]  i_pix_flags,        // the raw flag byte
    input  wire        i_is_30khz,
    input  wire        i_cadence_error,    // vi_input_capture

    // for the line store
    output wire [9:0]  o_src_line,         // index of the current active line (valid while DE)
    output wire [2:0]  o_field_id,
    output wire        o_field_start,      // one clock, at the VSync start

    // the report of the field that just ended
    output wire        o_report_valid,          // one clock, 2 clocks after o_field_start
    // HSync starts in the field (one on the VSync pixel counts for the field that starts
    // there)
    output wire [9:0]  o_report_lines,
    output wire [11:0] o_report_line_vclks,     // longest complete line, in VClocks
    output wire        o_report_mixed,          // lines of different lengths (a transition field)
    output wire [11:0] o_report_vs_offset,      // VClocks from the last HSync to the ending VSync
    output wire        o_report_vs_mid,         // the VSync that started this field was mid-line
    // HSync count of the first active line, from 1 (in_timing_pkg::NO_LINE if none)
    output wire [9:0]  o_report_first_line,
    output wire [9:0]  o_report_active,         // active lines
    // DE start: pixels after the HSync pixel, minus one (as vi_field_stats counts)
    output wire [9:0]  o_report_de_start,
    output wire [9:0]  o_report_de_width,       // the widest DE run
    output wire        o_report_30khz,          // 30 kHz bus (2 VClocks per pixel) at its end
    // the flag bits as latched at the VSync that started the field, so they describe it
    output wire        o_report_prog,
    output wire        o_report_pal,
    output wire        o_report_field_bit,
    output wire        o_report_cadence_fault,  // a CSel cadence fault in the field

    // the field in progress: HSync count, first active line (HSync count, NO_LINE if none
    // yet), DE start and widest DE run so far, and whether its VSync was mid-line (valid
    // from 2 clocks after o_field_start)
    output wire [9:0]  o_live_lines,
    output wire [9:0]  o_live_first_line,
    output wire [9:0]  o_live_de_start,
    output wire [9:0]  o_live_de_width,
    output wire        o_live_vs_mid,
    output wire        o_live_event,            // one clock: the live values just changed
    // the field in progress still matches the last: the same prog / PAL flags (at its
    // VSync and on every line since), every line as long as the last field's longest, no
    // more lines
    output wire        o_live_ok,

    // the classification, valid with o_report_valid and held until the next
    output wire        o_blank,
    output wire        o_interlaced,
    output wire        o_stable
);

// ---- constants
// the counters stop at these (their largest values)
localparam [11:0] CLOCKS_MAX       = 12'd4095;
localparam [9:0]  COUNT_MAX        = 10'd1023;
localparam [3:0]  STABLE_COUNT_MAX = 4'd15;
// a plausible SD raster; rules out, say, the half frames of a VSync phase shift. A frame
// has 525 or 625 lines, which is a field on the 30 kHz bus (480p, 576p) and two on the
// 15 kHz one. A line is 858 or 864 pixels, of 2 VClocks each at 30 kHz and 4 at 15 kHz:
// 1716 or 1728 VClocks, and 3432 or 3456
localparam [9:0]  LINES_30K_MIN      = 10'd500;
localparam [9:0]  LINES_30K_MAX      = 10'd650;
localparam [11:0] LINE_VCLKS_30K_MIN = 12'd1700;
localparam [11:0] LINE_VCLKS_30K_MAX = 12'd1740;
localparam [9:0]  LINES_15K_MIN      = 10'd250;
localparam [9:0]  LINES_15K_MAX      = 10'd330;
localparam [11:0] LINE_VCLKS_15K_MIN = 12'd3400;
localparam [11:0] LINE_VCLKS_15K_MAX = 12'd3480;
// flag byte bits
localparam integer FLAG_PROG  = 0;
localparam integer FLAG_PAL   = 1;
localparam integer FLAG_FIELD = 6;

// the timing key: what two fields have to share to be fields of the same mode
typedef struct packed {
    logic [11:0] line_vclks;
    logic [9:0]  lines;
    logic        vs_mid;    // the field's ending VSync was mid-line
    logic        bus_30khz;
    logic        prog;
    logic        pal;
} timing_key_t;

// ---- sync edges
logic hs_q = 1'b0;
logic vs_q = 1'b0;

// ---- measurement of the field in progress
logic [11:0] line_clocks     = 12'd0;    // VClocks since the HSync start
logic        line_length_off = 1'b0;     // this line's length differs from the last field's
logic [9:0]  line_pixels     = 10'd0;    // pixels since the HSync start
logic [9:0]  lines           = 10'd0;
logic [9:0]  active_lines    = 10'd0;
logic [9:0]  first_line      = in_timing_pkg::NO_LINE;
logic [11:0] line_vclks_min  = CLOCKS_MAX;
logic [11:0] line_vclks_max  = 12'd0;
logic        have_line       = 1'b0;
logic        line_de         = 1'b0;     // this line had DE
logic [9:0]  de_width_now    = 10'd0;
logic [9:0]  de_width_max    = 10'd0;
logic [9:0]  de_start        = in_timing_pkg::NO_LINE;
logic        cadence_fault   = 1'b0;

// ---- the field before, and the field in progress's flags
logic        field_prog     = 1'b0;
logic        field_pal      = 1'b0;
logic        field_bit      = 1'b0;
logic        field_vs_mid   = 1'b0;
logic [11:0] ref_line_vclks = 12'd0;
logic [9:0]  ref_lines      = 10'd0;
logic        live_ok_r      = 1'b0;
logic        live_event_r   = 1'b0;

// ---- the report
logic [2:0]  field_id_r           = 3'd0;
logic        field_start_r        = 1'b0;
logic [9:0]  report_lines         = 10'd0;
logic [11:0] report_line_vclks    = 12'd0;
logic        report_mixed         = 1'b0;
logic [11:0] report_vs_offset     = 12'd0;
logic        report_vs_mid        = 1'b0;
logic [9:0]  report_first_line    = in_timing_pkg::NO_LINE;
logic [9:0]  report_active        = 10'd0;
logic [9:0]  report_de_start      = in_timing_pkg::NO_LINE;
logic [9:0]  report_de_width      = 10'd0;
logic        report_30khz         = 1'b0;
logic        report_prog          = 1'b0;
logic        report_pal           = 1'b0;
logic        report_field_bit     = 1'b0;
logic        report_cadence_fault = 1'b0;

// ---- classification, the two clocks after a report
logic        take_key        = 1'b0;    // the clock after the report: its timing key
logic        take_class      = 1'b0;    // ... and the clock after that: the classification
logic        class_vs_mid    = 1'b0;
logic        class_plausible = 1'b0;
timing_key_t class_key       = '0;      // this report's
timing_key_t key_prev1       = '0;      // the report before's
timing_key_t key_prev2       = '0;      // ... and the one before that
logic [1:0]  keys_held       = 2'd0;    // how many of those two there are
logic [3:0]  stable_count    = 4'd0;
logic        prev_vs_mid     = 1'b0;
logic        report_valid_r  = 1'b0;
logic        blank_r         = 1'b1;
logic        interlaced_r    = 1'b0;
logic        stable_r        = 1'b0;

// a VSync that comes offset clocks into a line is mid-line when it's in the line's
// middle half: past a quarter of its length and before three quarters
function mid_line(input [11:0] offset, input [11:0] length);
    mid_line = (offset > length / 4) && (offset < length - length / 4);
endfunction

wire hs_rise       = i_pix_ce && i_pix_hs && !hs_q;
wire vs_rise       = i_pix_ce && i_pix_vs && !vs_q;
wire mixed_now     = have_line && (line_vclks_min != line_vclks_max);
wire flags_changed = (i_pix_flags[FLAG_PROG] != field_prog) || (i_pix_flags[FLAG_PAL] != field_pal);

always_ff @(posedge i_vclk) begin : sync_edges
    if (i_pix_ce) begin
        hs_q <= i_pix_hs;
        vs_q <= i_pix_vs;
    end
end

// ============================================================ measurement
// the line in progress: its length so far, and its DE
always_ff @(posedge i_vclk) begin : measure_line
    // is this line more than one clock shorter or longer than the last field's lines?
    // live_check asks in the HSync clock, where line_clocks is the line's length. For
    // timing the answer is worked out the clock before, when line_clocks is one less:
    // "+ 2 <" there is "length + 1 <" at the HSync, and ">" is "length - 1 >"
    line_length_off <= (line_clocks + 12'd2 < ref_line_vclks) || (line_clocks > ref_line_vclks);

    if (hs_rise) begin
        // a line starts
        have_line    <= 1'b1;
        line_de      <= 1'b0;
        de_width_now <= 10'd0;
        line_clocks  <= 12'd1;
        line_pixels  <= 10'd0;
    end else begin
        if (line_clocks != CLOCKS_MAX) begin
            line_clocks <= line_clocks + 12'd1;
        end
        if (i_pix_ce) begin
            if (line_pixels != COUNT_MAX) begin
                line_pixels <= line_pixels + 10'd1;
            end
            if (i_pix_de) begin
                line_de <= 1'b1;
                if (de_width_now != COUNT_MAX) begin
                    de_width_now <= de_width_now + 10'd1;
                end
            end
        end
    end
end

// the field in progress: what its lines add up to
always_ff @(posedge i_vclk) begin : measure_field
    if (vs_rise) begin
        // a field starts
        lines          <= hs_rise ? 10'd1 : 10'd0;
        active_lines   <= 10'd0;
        first_line          <= in_timing_pkg::NO_LINE;
        line_vclks_min <= CLOCKS_MAX;
        line_vclks_max <= 12'd0;
        de_width_max   <= 10'd0;
        de_start       <= in_timing_pkg::NO_LINE;
        cadence_fault  <= 1'b0;
    end else begin
        if (i_cadence_error) begin
            cadence_fault <= 1'b1;
        end
        // the field's first active pixel: its line and where its DE starts
        if (i_pix_ce && i_pix_de && !line_de && first_line == in_timing_pkg::NO_LINE) begin
            first_line    <= lines;
            de_start <= line_pixels;
        end
        // a line ends: count it
        if (hs_rise) begin
            if (have_line) begin
                if (line_clocks < line_vclks_min) begin
                    line_vclks_min <= line_clocks;
                end
                if (line_clocks > line_vclks_max) begin
                    line_vclks_max <= line_clocks;
                end
            end
            if (line_de && active_lines != COUNT_MAX) begin
                active_lines <= active_lines + 10'd1;
            end
            if (de_width_now > de_width_max) begin
                de_width_max <= de_width_now;
            end
            if (lines != COUNT_MAX) begin
                lines <= lines + 10'd1;
            end
        end
    end
end

// does the field in progress still match the last one?
always_ff @(posedge i_vclk) begin : live_check
    live_event_r <= hs_rise || vs_rise;
    if (vs_rise) begin
        // a field starts
        live_ok_r <= !flags_changed && !mixed_now;
    end else if (hs_rise) begin
        if (have_line && line_length_off) begin
            live_ok_r <= 1'b0;
        end
        if (lines > ref_lines) begin
            live_ok_r <= 1'b0;
        end
        // the flag byte comes on every line: a prog / PAL change inside the field is a
        // mode change already under way. Going 240p -> 480i, the Wii sends one more
        // 240p-timed field from the re-configured VI, and the flags latched at its
        // ending VSync already say 480i
        if (flags_changed) begin
            live_ok_r <= 1'b0;
        end
    end
end

// ============================================================ the report
always_ff @(posedge i_vclk) begin : field_report
    field_start_r <= 1'b0;
    if (vs_rise) begin
        // the field that just ended
        field_start_r        <= 1'b1;
        report_lines         <= lines;
        report_line_vclks    <= line_vclks_max;
        report_mixed         <= mixed_now;
        report_vs_offset     <= line_clocks;
        report_vs_mid        <= field_vs_mid;
        report_first_line         <= first_line;
        report_active        <= active_lines;
        report_de_start      <= de_start;
        report_de_width      <= de_width_max;
        report_30khz         <= i_is_30khz;
        report_prog          <= field_prog;
        report_pal           <= field_pal;
        report_field_bit     <= field_bit;
        report_cadence_fault <= cadence_fault;

        // the next field, which the flags at this VSync describe
        ref_line_vclks <= line_vclks_max;
        ref_lines      <= lines;
        field_prog     <= i_pix_flags[FLAG_PROG];
        field_pal      <= i_pix_flags[FLAG_PAL];
        field_bit      <= i_pix_flags[FLAG_FIELD];
        field_id_r     <= field_id_r + 3'd1;
    end
end

// ============================================================ classification
wire ending_vs_mid = mid_line(report_vs_offset, report_line_vclks);
// an SD raster: the field's lines and its line length are in range for the bus rate
wire lines_30khz      = (report_lines >= LINES_30K_MIN) && (report_lines <= LINES_30K_MAX);
wire length_30khz     = (report_line_vclks >= LINE_VCLKS_30K_MIN) &&
                        (report_line_vclks <= LINE_VCLKS_30K_MAX);
wire lines_15khz      = (report_lines >= LINES_15K_MIN) && (report_lines <= LINES_15K_MAX);
wire length_15khz     = (report_line_vclks >= LINE_VCLKS_15K_MIN) &&
                        (report_line_vclks <= LINE_VCLKS_15K_MAX);
wire plausible_30khz  = lines_30khz && length_30khz;
wire plausible_15khz  = lines_15khz && length_15khz;
wire raster_plausible = report_30khz ? plausible_30khz : plausible_15khz;
wire same_as_two_back = (keys_held == 2'd2) && (class_key == key_prev2);

always_ff @(posedge i_vclk) begin : classify
    report_valid_r <= 1'b0;
    take_key       <= vs_rise;
    take_class     <= take_key;

    // clock 1: the report's VSync position and timing key
    if (take_key) begin
        class_vs_mid    <= ending_vs_mid;
        class_key.line_vclks <= report_line_vclks;
        class_key.lines      <= report_lines;
        class_key.vs_mid     <= ending_vs_mid;
        class_key.bus_30khz  <= report_30khz;
        class_key.prog       <= report_prog;
        class_key.pal        <= report_pal;
        field_vs_mid    <= ending_vs_mid;          // describes the field now running
        class_plausible <= raster_plausible;
    end

    // clock 2: the classification
    if (take_class) begin
        report_valid_r <= 1'b1;
        blank_r        <= (report_active == 10'd0);
        interlaced_r   <= !report_prog && (class_vs_mid != prev_vs_mid);
        if (same_as_two_back && !report_mixed && !report_cadence_fault && class_plausible) begin
            if (stable_count != STABLE_COUNT_MAX) begin
                stable_count <= stable_count + 4'd1;
            end
            stable_r <= (stable_count + 4'd1 >= STABLE_N);
        end else begin
            stable_count <= 4'd0;
            stable_r     <= 1'b0;
        end
        key_prev2 <= key_prev1;
        key_prev1 <= class_key;
        if (keys_held != 2'd2) begin
            keys_held <= keys_held + 2'd1;
        end
        prev_vs_mid <= class_vs_mid;
    end
end

// active lines completed so far in this field = the index of the current active line
assign o_src_line             = active_lines;
assign o_field_id             = field_id_r;
assign o_field_start          = field_start_r;
assign o_report_valid         = report_valid_r;
assign o_report_lines         = report_lines;
assign o_report_line_vclks    = report_line_vclks;
assign o_report_mixed         = report_mixed;
assign o_report_vs_offset     = report_vs_offset;
assign o_report_vs_mid        = report_vs_mid;
assign o_report_first_line    = report_first_line;
assign o_report_active        = report_active;
assign o_report_de_start      = report_de_start;
assign o_report_de_width      = report_de_width;
assign o_report_30khz         = report_30khz;
assign o_report_prog          = report_prog;
assign o_report_pal           = report_pal;
assign o_report_field_bit     = report_field_bit;
assign o_report_cadence_fault = report_cadence_fault;
assign o_live_lines           = lines;
assign o_live_first_line      = first_line;
assign o_live_de_start        = de_start;
// combinational: the widest DE run, including the line in progress
assign o_live_de_width = (de_width_now > de_width_max) ? de_width_now : de_width_max;
assign o_live_vs_mid   = field_vs_mid;
assign o_live_event    = live_event_r;
assign o_live_ok       = live_ok_r;
assign o_blank         = blank_r;
assign o_interlaced    = interlaced_r;
assign o_stable        = stable_r;

endmodule
