// -----------------------------------------------------------------------------
// window_policy: after each field's report, decides which part of the input the next
// frame shows: which lines (the window), whether there's a picture at all, and how many
// lines the output may trail the input by
//
// clock: i_clk is clk_lcd
//
// latency: o_done is 7 clocks after i_report_event (one step per clock); the outputs are
// this report's from then on. frame_timing starts from o_done
//
// how it works:
//   the window: per standard and bus rate we keep the last "normal" window (at least
//     NORMAL_MIN_LINES frame lines), so letterboxed cinematic scenes keep the scale and
//     position of the gameplay around them. From the window's lines per field we get
//     the lines shown:
//       480 / 240 / 160 window lines: all of them, at a whole-number scale, whatever
//         the settings
//       taller: PAL Stretch shows all of it; PAL Crop and NTSC show the middle 240 lines
//         (480 at 30 kHz)
//       shorter: NTSC Letterbox shows the largest whole-number scale that fits; NTSC
//         Stretch and PAL show all of it
//     the lines shown are centred on the normal window
//   the margin: the panel's active lines take as long as the shown lines plus the
//     margin lines of the input. The margin adds a few lines so the vertical blanking
//     stays under about 2.8 ms (the panel shows faint lines with more); it's at most
//     STORE_MARGIN_MAX, because the line store has to hold the lines we still read.
//     The field's lines are the mean of the last two fields', so that interlaced fields
//     (312 and 313 lines) get one margin and every frame the same timing
//   horizontally the picture either fills the panel or sits centred at a whole-number
//     scale (Crop, Pillarbox, and any width that fits the 640 panel)
//
// i_scale is the OSD's Scaling page, one bit per choice (settings_pkg::SCALE_*)
// -----------------------------------------------------------------------------

module window_policy (
    input  wire        i_clk,
    input  wire        i_panel800,          // 0: the 640x480 panel, 1: the 800x480 one
    input  wire [9:0]  i_out_width,         // its pixels per line
    input  wire        i_panel_changed,     // one clock: i_panel800 changed (stop)
    input  wire [settings_pkg::SCALE_BITS-1:0] i_scale,     // the scaling choices (header)

    // ---- the report of the field that ended (report_crossing)
    input  wire        i_report_event,      // one clock: the values below are new
    input  out_ctrl_pkg::report_t i_report,

    // ---- the next frame
    output wire        o_done,              // one clock: decided (header)
    output out_ctrl_pkg::window_t o_window,       // the window: which lines and pixels it shows
    output wire [9:0]  o_margin_lines,      // lines the output trails the input by (header)
    output wire        o_centred,           // horizontally centred at 1x or 2x, not filling
    output wire        o_fits_2x,           // ... and 2x fits

    // ---- the OSD Status page
    output wire        o_status_valid,      // the report is of a stable picture, not blank
    output wire        o_status_cinematic,  // a cinematic window, at the normal window's scale
    output wire [9:0]  o_status_prev_lines, // lines of the report before
    output wire [9:0]  o_status_shown_lines // window lines shown on the panel's active lines
);

// ============================================================ constants
// a normal picture is at least this many frame lines tall; anything shorter is a
// letterboxed (cinematic) window, shown at the normal window's scale
localparam [9:0] NORMAL_MIN_LINES = 10'd438;
// window heights that fill the panel by a whole number: 1x, 2x, 3x
localparam [9:0] LINES_1X = panel_pkg::ACTIVE_LINES;
localparam [9:0] LINES_2X = panel_pkg::ACTIVE_LINES / 2;
localparam [9:0] LINES_3X = panel_pkg::ACTIVE_LINES / 3;
// the vertical blanking we aim for, in input lines: 2.8 ms is ~87 lines on the 30 kHz
// bus, ~43 on the 15 kHz one (the panel shows faint lines with much more)
localparam [9:0] BLANK_LINES_30K = 10'd87;
localparam [9:0] BLANK_LINES_15K = 10'd43;
// the most margin lines: the line store's lines, less the lead, the line being written,
// the line below the one being read, and the line frame_timing may add when it makes the
// frame a whole number of lines
localparam [9:0] STORE_MARGIN_MAX = line_store_pkg::STORE_LINES - out_ctrl_pkg::LEAD_LINES - 3;

// one step per state
typedef enum logic [2:0] {
    WP_IDLE,
    WP_REMEMBER,       // keep a normal window, flag cinematic ones
    WP_PICK,           // take this standard's window
    WP_HEIGHT,         // the window lines shown
    WP_CENTRE,         // their offset from the normal window
    WP_FIRST,          // the window's first line
    WP_MARGIN_TARGET,
    WP_MARGIN          // the margin lines
} policy_state_t;

// ============================================================ declarations
// ---- normal windows, one per standard and bus rate [pal * 2 + 30khz]
logic [9:0] window_first [0:3]    = '{10'd0, 10'd0, 10'd0, 10'd0};
logic [9:0] window_active [0:3]   = '{10'd0, 10'd0, 10'd0, 10'd0};
logic [9:0] window_de_start [0:3] = '{10'd0, 10'd0, 10'd0, 10'd0};
logic       window_known [0:3]    = '{1'b0, 1'b0, 1'b0, 1'b0};
// it's a normal frame's (cinematic modes keep it)
logic          window_normal   [0:3] = '{1'b0, 1'b0, 1'b0, 1'b0};

// ---- the next frame
logic       next_locked     = 1'b0;
logic       next_show       = 1'b0;
logic       next_interlaced = 1'b0;
logic [9:0] next_first      = 10'd0;
logic [9:0] next_height     = 10'd0;
logic [9:0] next_de_start   = 10'd0;

// ---- working values
policy_state_t      policy_state      = WP_IDLE;
logic [1:0]         window_sel        = 2'd0;     // the normal window in use
logic [9:0]         window_lines      = 10'd0;    // lines per field of the normal window
logic [9:0]         shown_lines       = 10'd0;    // ... and how many of them are shown
logic [9:0]         margin_lines      = 10'd0;
logic [9:0]         blank_lines       = 10'd0;
logic [10:0]        shown_and_blank   = 11'd0;
logic signed [10:0] first_adjust      = 11'sd0;
logic [9:0]         prev_report_lines = 10'd0;
logic               cinematic         = 1'b0;
logic [9:0]         status_prev_lines = 10'd0;

// ============================================================ the report, as a frame
wire [1:0] report_slot        = {i_report.pal, i_report.bus_30khz};   // its normal window's slot
// 15 kHz fields count double
wire [9:0] report_frame_lines = i_report.bus_30khz ? i_report.active : {i_report.active[8:0], 1'b0};
wire       report_is_normal   = (report_frame_lines >= NORMAL_MIN_LINES);
wire       report_usable      = i_report.stable && !i_report.blank &&
                                (i_report.de_width != 10'd0) && (i_report.active != 10'd0);

// the field's lines: the mean of the last two fields', rounded down (header)
wire [10:0] two_fields_lines = i_report.lines + status_prev_lines;
wire [9:0]  field_lines      = two_fields_lines[10:1];

// the normal window against the heights that fill the panel by a whole number
wire window_fills  = (window_lines == LINES_1X) || (window_lines == LINES_2X) ||
                     (window_lines == LINES_3X);
wire window_taller = i_report.bus_30khz ? (window_lines > LINES_1X) : (window_lines > LINES_2X);

// the Scaling page's choices for this report's standard
wire pal_crop      = i_scale[settings_pkg::SCALE_PAL_CROP];
wire ntsc_stretch  = i_scale[settings_pkg::SCALE_NTSC_STRETCH];
wire crop_640      = i_report.pal ? i_scale[settings_pkg::SCALE_PAL_CROP_640]
                                  : i_scale[settings_pkg::SCALE_NTSC_CROP_640];
wire pillarbox_800 = i_report.pal ? i_scale[settings_pkg::SCALE_PAL_PILLARBOX_800]
                                  : i_scale[settings_pkg::SCALE_NTSC_PILLARBOX_800];

// horizontal: centred at a whole-number scale, or filling the panel. On the 640 panel
// any width that fits is centred
logic centred;
always_comb begin : centred_horizontal
    if (i_panel800) begin
        centred = pillarbox_800;
    end else if (i_report.de_width > panel_pkg::WIDTH_640) begin
        centred = crop_640;
    end else begin
        centred = 1'b1;
    end
end
wire fits_2x = ({i_report.de_width, 1'b0} <= i_out_width);      // a 2x horizontal scale fits

// ============================================================ the steps
always_ff @(posedge i_clk) begin : policy_steps
    if (i_report_event) begin
        policy_state <= WP_REMEMBER;
    end else begin
        case (policy_state)
            WP_IDLE: begin
                // nothing until the next report
            end
            WP_REMEMBER: begin
                // remember a normal window per standard and bus rate; a shorter one while a
                // normal one is known is cinematic (the Status page says so)
                window_sel        <= report_slot;
                cinematic         <= !report_is_normal && window_normal[report_slot];
                status_prev_lines <= prev_report_lines;
                prev_report_lines <= i_report.lines;
                if (report_usable && (report_is_normal || !window_normal[report_slot])) begin
                    window_first[report_slot]    <= i_report.first_line;
                    window_active[report_slot]   <= i_report.active;
                    window_de_start[report_slot] <= i_report.de_start;
                    window_known[report_slot]    <= 1'b1;
                    window_normal[report_slot]   <= report_is_normal;
                end
                policy_state <= WP_PICK;
            end
            WP_PICK: begin
                next_locked     <= i_report.stable;
                next_show       <= i_report.stable && !i_report.blank && window_known[window_sel];
                next_interlaced <= i_report.interlaced;
                next_de_start   <= window_de_start[window_sel];
                window_lines    <= window_active[window_sel];
                blank_lines     <= i_report.bus_30khz ? BLANK_LINES_30K : BLANK_LINES_15K;
                policy_state    <= WP_HEIGHT;
            end
            WP_HEIGHT: begin
                // the lines shown (header): heights that fill the panel stay, taller ones
                // are stretched (PAL Stretch) or cropped, shorter ones letterboxed (NTSC)
                // or stretched
                if (window_fills) begin
                    shown_lines <= window_lines;
                end else if (window_taller) begin
                    if (i_report.pal && !pal_crop) begin
                        shown_lines <= window_lines;
                    end else begin
                        shown_lines <= i_report.bus_30khz ? LINES_1X : LINES_2X;
                    end
                end else if (!i_report.pal && !ntsc_stretch) begin
                    if (window_lines <= LINES_3X) begin
                        shown_lines <= LINES_3X;
                    end else if (window_lines <= LINES_2X) begin
                        shown_lines <= LINES_2X;
                    end else begin
                        shown_lines <= LINES_1X;
                    end
                end else begin
                    shown_lines <= window_lines;
                end
                policy_state <= WP_CENTRE;
            end
            WP_CENTRE: begin
                // centred on the normal window: its first line + half of the lines not
                // shown, rounded down. $signed({1'b0, x}) reads an unsigned value as a
                // signed number that's never negative: the extra 0 is its sign bit
                next_height  <= shown_lines;
                first_adjust <= ($signed({1'b0, window_lines}) - $signed({1'b0, shown_lines}))
                                >>> 1;
                policy_state <= WP_FIRST;
            end
            WP_FIRST: begin
                if ($signed({1'b0, window_first[window_sel]}) + first_adjust < 0) begin
                    next_first <= 10'd0;
                end else begin
                    next_first <= window_first[window_sel] + first_adjust[9:0];
                end
                policy_state <= WP_MARGIN_TARGET;
            end
            WP_MARGIN_TARGET: begin
                shown_and_blank <= shown_lines + blank_lines;
                policy_state    <= WP_MARGIN;
            end
            WP_MARGIN: begin
                // the margin: the field's lines - the lines shown - the blanking lines,
                // held to 0 .. STORE_MARGIN_MAX
                if (field_lines <= shown_and_blank) begin
                    margin_lines <= 10'd0;
                end else if (field_lines - shown_and_blank >= STORE_MARGIN_MAX) begin
                    margin_lines <= STORE_MARGIN_MAX;
                end else begin
                    margin_lines <= field_lines - shown_and_blank[9:0];
                end
                policy_state <= WP_IDLE;
            end
        endcase
    end
    // panel change: what's being worked out is for the other panel, so the sequence ends
    // here (the step above still ran). Last in the block, so it wins
    if (i_panel_changed && !i_report_event) begin
        policy_state <= WP_IDLE;
    end
end

// ============================================================ outputs
assign o_done               = (policy_state == WP_MARGIN);      // combinational
assign o_window.locked      = next_locked;
assign o_window.show        = next_show;
assign o_window.interlaced  = next_interlaced;
assign o_window.first_line  = next_first;
assign o_window.height      = next_height;
assign o_window.de_start    = next_de_start;
assign o_margin_lines       = margin_lines;
assign o_centred            = centred;                              // combinational
assign o_fits_2x            = fits_2x;                              // combinational
assign o_status_valid       = i_report.stable && !i_report.blank;   // combinational
assign o_status_cinematic   = cinematic;
assign o_status_prev_lines  = status_prev_lines;
assign o_status_shown_lines = shown_lines;

endmodule
