// -----------------------------------------------------------------------------
// vi_field_stats: measures each field of the decoded VI stream, for the timing-record
// capture (rec_capture_top.sv). Diagnostic: not part of the LCD design
//
// clock: i_vclk (VClock). o_stats is read in the oscillator's domain
//
// a field here is the interval from one VSync start to the next (the decoder's VSync
// rising). All through the interval the counters below run; at the VSync start that ends
// it they are copied into o_stats, o_stats_toggle flips, and they start again.
// o_stats then holds still for a whole field, so the other domain can take it as it is
// once it has seen the toggle
//
// what is measured (rec_pkg.sv has the fields):
//   the field's length in VClocks, its lines, its shortest and longest line
//   the active window: lines with DE, the first of them, DE's start and widest run
//   where in the line the VSync came
//   whether the flag byte's mode bits changed inside the field, and on which line
//   whether CSel stalled or lost its cadence
// -----------------------------------------------------------------------------

module vi_field_stats (
    input  wire        i_vclk,

    // ---- the decoded stream (gc_decoder)
    input  wire        i_pix_ce,
    input  wire        i_pix_de,
    input  wire        i_pix_hs,
    input  wire        i_pix_vs,
    input  wire        i_pix_field,
    input  wire [7:0]  i_pix_flags,         // the raw flag byte, new in every line's blanking
    input  wire        i_is_progressive,
    input  wire        i_is_pal,
    input  wire        i_is_30khz,

    // ---- the capture's health (vi_input_capture)
    input  wire        i_csel,              // CSel as captured
    input  wire        i_cadence_error,     // one clock: CSel broke its cadence

    // ---- the field that just ended
    output rec_pkg::field_stats_t o_stats,
    output wire        o_stats_toggle       // flips when o_stats changes
);

// ============================================================ constants
localparam [21:0] FIELD_CLOCKS_MAX = 22'h3FFFFF;    // the counters stop at their top value
localparam [11:0] LINE_CLOCKS_MAX  = 12'hFFF;
localparam [9:0]  COUNT_MAX        = 10'd1023;
localparam [9:0]  NO_LINE          = 10'h3FF;       // "none yet" for a line or pixel number
localparam [5:0]  STALL_CLOCKS     = 6'd32;         // CSel standing still this long is a stall

// ---- flag byte bits
localparam integer FLAG_PROGRESSIVE = 0;
localparam integer FLAG_PAL         = 1;
localparam integer FLAG_FIELD       = 6;

// ============================================================ declarations
// ---- the syncs' edges
logic hs_q = 1'b0;
logic vs_q = 1'b0;

// ---- CSel
logic       csel_q        = 1'b0;
logic [5:0] csel_still    = 6'd0;    // VClocks since CSel last changed
logic       csel_stalled  = 1'b0;    // ... reached STALL_CLOCKS in this field
logic       cadence_fault = 1'b0;

// ---- the field and its lines
logic [21:0] field_clocks = 22'd0;    // VClocks since the VSync start
logic [9:0]  lines        = 10'd0;    // HSync starts since then
logic [11:0] line_clocks  = 12'd0;    // VClocks since the HSync start
logic        line_started = 1'b0;     // an HSync start was seen: the line ending is whole
logic [11:0] line_min     = LINE_CLOCKS_MAX;
logic [11:0] line_max     = 12'd0;

// ---- the active window
logic [9:0] line_pixels  = 10'd0;    // pixels since the HSync start
logic       line_had_de  = 1'b0;
logic [9:0] active_lines = 10'd0;
logic [9:0] first_active = NO_LINE;
logic [9:0] de_start     = NO_LINE;
logic [9:0] de_run       = 10'd0;    // DE pixels in this line so far
logic [9:0] de_width     = 10'd0;

// ---- flag changes inside the field
logic [7:0] flags_at_vsync    = 8'd0;    // the flag byte at the VSync that started the field
logic [9:0] change_line       = NO_LINE;
logic [4:0] change_flags      = 5'd0;
logic       field_bit_changed = 1'b0;

// ---- the snapshot
rec_pkg::field_stats_t stats_r        = '0;
logic                  stats_toggle_r = 1'b0;

// ============================================================ events
// edges are taken on pixel enables, like the rest of the pipeline
wire hs_rise = i_pix_ce && i_pix_hs && !hs_q;
wire vs_rise = i_pix_ce && i_pix_vs && !vs_q;    // a field ends and the next begins

always_ff @(posedge i_vclk) begin : sync_edges
    if (i_pix_ce) begin
        hs_q <= i_pix_hs;
        vs_q <= i_pix_vs;
    end
end

// ============================================================ CSel
wire csel_stuck = (csel_still >= STALL_CLOCKS);

always_ff @(posedge i_vclk) begin : csel_watch
    csel_q <= i_csel;
    if (i_csel != csel_q) begin
        csel_still <= 6'd0;
    end else if (!csel_stuck) begin
        csel_still <= csel_still + 6'd1;
    end
end

always_ff @(posedge i_vclk) begin : health
    if (vs_rise) begin
        csel_stalled  <= 1'b0;
        cadence_fault <= 1'b0;
    end else begin
        if (csel_stuck) begin
            csel_stalled <= 1'b1;
        end
        if (i_cadence_error) begin
            cadence_fault <= 1'b1;
        end
    end
end

// ============================================================ the field and its lines
always_ff @(posedge i_vclk) begin : field_period
    if (vs_rise) begin
        field_clocks <= 22'd1;
    end else if (field_clocks != FIELD_CLOCKS_MAX) begin
        field_clocks <= field_clocks + 22'd1;
    end
end

// an HSync start on the VSync's own pixel belongs to the new field
always_ff @(posedge i_vclk) begin : line_count
    if (vs_rise) begin
        lines <= hs_rise ? 10'd1 : 10'd0;
    end else if (hs_rise && lines != COUNT_MAX) begin
        lines <= lines + 10'd1;
    end
end

always_ff @(posedge i_vclk) begin : line_length
    if (hs_rise) begin
        line_clocks  <= 12'd1;
        line_started <= 1'b1;
    end else if (line_clocks != LINE_CLOCKS_MAX) begin
        line_clocks <= line_clocks + 12'd1;
    end

    // the shortest and the longest whole line of the field
    if (vs_rise) begin
        line_min <= LINE_CLOCKS_MAX;
        line_max <= 12'd0;
    end else if (hs_rise && line_started) begin
        if (line_clocks < line_min) begin
            line_min <= line_clocks;
        end
        if (line_clocks > line_max) begin
            line_max <= line_clocks;
        end
    end
end

// ============================================================ the active window
wire de_pixel       = i_pix_ce && i_pix_de;
wire first_de_pixel = de_pixel && !line_had_de;                       // of this line
wire first_de_line  = first_de_pixel && (first_active == NO_LINE);    // of this field

// within a line
always_ff @(posedge i_vclk) begin : line_pixels_count
    if (hs_rise) begin
        line_pixels <= 10'd0;
        line_had_de <= 1'b0;
        de_run      <= 10'd0;
    end else begin
        if (i_pix_ce && line_pixels != COUNT_MAX) begin
            line_pixels <= line_pixels + 10'd1;
        end
        if (first_de_pixel) begin
            line_had_de <= 1'b1;
        end
        if (de_pixel && de_run != COUNT_MAX) begin
            de_run <= de_run + 10'd1;
        end
    end
end

// within the field
always_ff @(posedge i_vclk) begin : active_window
    if (vs_rise) begin
        active_lines <= 10'd0;
        first_active <= NO_LINE;
        de_start     <= NO_LINE;
        de_width     <= 10'd0;
    end else begin
        if (first_de_line) begin
            first_active <= lines;
            de_start     <= line_pixels;
        end
        // a line ends: count it if it had DE, and keep the widest DE run
        if (hs_rise && line_had_de && active_lines != COUNT_MAX) begin
            active_lines <= active_lines + 10'd1;
        end
        if (hs_rise && de_run > de_width) begin
            de_width <= de_run;
        end
    end
end

// ============================================================ flag changes
// only the mode bits count: the other bits change within every field
wire mode_changed = (i_pix_flags[FLAG_PAL] != flags_at_vsync[FLAG_PAL]) ||
                    (i_pix_flags[FLAG_PROGRESSIVE] != flags_at_vsync[FLAG_PROGRESSIVE]);
wire first_change = i_pix_ce && mode_changed && (change_line == NO_LINE);

always_ff @(posedge i_vclk) begin : flag_changes
    if (vs_rise) begin
        flags_at_vsync    <= i_pix_flags;
        change_line       <= NO_LINE;
        change_flags      <= 5'd0;
        field_bit_changed <= 1'b0;
    end else begin
        if (first_change) begin
            change_line  <= lines;
            change_flags <= {i_pix_flags[FLAG_FIELD], i_pix_flags[3:0]};
        end
        if (i_pix_ce && i_pix_flags[FLAG_FIELD] != flags_at_vsync[FLAG_FIELD]) begin
            field_bit_changed <= 1'b1;
        end
    end
end

// ============================================================ the snapshot
always_ff @(posedge i_vclk) begin : snapshot
    if (vs_rise) begin
        stats_r.timing.period         <= field_clocks;
        stats_r.timing.lines          <= lines;
        stats_r.timing.active_lines   <= active_lines;
        stats_r.timing.first_active   <= first_active;
        stats_r.timing.line_min       <= line_min;
        stats_r.timing.line_max       <= line_max;
        stats_r.timing.de_width       <= de_width;
        stats_r.timing.de_start       <= de_start;
        stats_r.timing.vs_offset      <= line_clocks;
        stats_r.ext.change_line       <= change_line;
        stats_r.ext.change_flags      <= change_flags;
        stats_r.ext.field_bit_changed <= field_bit_changed;
        stats_r.csel_stalled          <= csel_stalled;
        stats_r.cadence_fault         <= cadence_fault;
        stats_r.bus_30khz             <= i_is_30khz;
        stats_r.field                 <= i_pix_field;
        stats_r.pal                   <= i_is_pal;
        stats_r.progressive           <= i_is_progressive;
        stats_toggle_r                <= ~stats_toggle_r;
    end
end

// ============================================================ outputs
assign o_stats        = stats_r;
assign o_stats_toggle = stats_toggle_r;

endmodule
