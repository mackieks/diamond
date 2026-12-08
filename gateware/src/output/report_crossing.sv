// -----------------------------------------------------------------------------
// report_crossing: brings in_timing's measurements of the input from VClock to the
// panel clock, for the rest of out_ctrl
//
// clocks: i_vclk (VClock) on the input side, i_clk (clk_lcd) on the output side
//
// two bundles cross:
//   the report: the field that just ended, once per field, just after its VSync
//   the live values: the field in progress, updated every line, with the final values
//     of the field before it. An output frame can still be showing a field just after
//     the next one has begun (480i), so the line mapper gets both
// each bundle is one wide register (a packed struct of out_ctrl_pkg: the fields have
// names) and a toggle that flips when the register changes. The toggle crosses through
// a synchronizer (sync_toggle); the register was loaded before the toggle flipped and
// stays put for many clocks, so the LCD side copies it as it is
//
// latency: o_report_event is one clock, the clock after o_report changes
// -----------------------------------------------------------------------------

module report_crossing (
    // ---- VClock side: the field that ended (in_timing)
    input  wire        i_vclk,
    input  wire        i_report_valid,          // one clock: the i_report_ values are new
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

    // ---- VClock side: the field in progress (in_timing), and the line store's writer
    input  wire        i_live_event,            // one clock: the i_live_ values changed
    input  wire [9:0]  i_live_lines,
    input  wire [9:0]  i_live_first_line,
    input  wire [9:0]  i_live_de_start,
    input  wire [9:0]  i_live_de_width,
    input  wire        i_live_vs_mid,
    input  wire        i_live_ok,
    input  wire        i_field_start,           // one clock: a field begins
    input  wire        i_line_done,             // one clock: a line was written to the store

    // ---- LCD side: the report
    input  wire        i_clk,
    output wire        o_report_event,          // one clock: a new report (header)
    output out_ctrl_pkg::report_t o_report,     // the field that ended

    // ---- LCD side: the fields in the line store
    output out_ctrl_pkg::live_t   o_live        // the one in progress and the one before it
);

// ============================================================ constants
// the two bundles are out_ctrl_pkg's report_t and live_t: each is one wide register
// whose fields have names
// ============================================================ declarations
// ---- VClock side
logic [9:0] vclk_lines_written = 10'd0;    // lines of this field written to the store
logic [2:0] vclk_field_seq     = 3'd0;     // field number
// the field before: its final values
logic [9:0] vclk_prev_first_line = in_timing_pkg::NO_LINE;
logic [9:0] vclk_prev_written    = 10'd0;
logic [9:0] vclk_prev_de_start   = 10'd0;
logic [9:0] vclk_prev_de_width   = 10'd0;
logic       vclk_prev_ok         = 1'b0;
// the live values one clock ago
logic [9:0] live_first_line_q = in_timing_pkg::NO_LINE;
logic [9:0] live_de_start_q   = 10'd0;
logic [9:0] live_de_width_q   = 10'd0;
logic       live_ok_q         = 1'b0;
logic       live_ev_q         = 1'b0;
// the bundles, held for the crossing
out_ctrl_pkg::report_t report_hold   = '0;
logic                  report_toggle = 1'b0;    // flips when report_hold changes
out_ctrl_pkg::live_t   live_hold     = '0;
logic                  live_toggle   = 1'b0;

// ---- LCD side
// one clock: the bundle changed
wire                   report_arrived;
wire                   live_arrived;
logic                  report_event = 1'b0;
out_ctrl_pkg::report_t report       = '0;
out_ctrl_pkg::live_t   live         = '0;

// ============================================================ VClock side
always_ff @(posedge i_vclk) begin : written_count
    if (i_field_start) begin
        vclk_lines_written <= 10'd0;
    end else if (i_line_done) begin
        vclk_lines_written <= vclk_lines_written + 10'd1;
    end
end

// the final values of a field, kept when the next one starts. i_field_start comes the
// clock after in_timing reset its live values, so we keep a one-clock-old copy (_q) and
// take that
always_ff @(posedge i_vclk) begin : field_before
    live_first_line_q    <= i_live_first_line;
    live_de_start_q <= i_live_de_start;
    live_de_width_q <= i_live_de_width;
    live_ok_q       <= i_live_ok;
    if (i_field_start) begin
        vclk_field_seq     <= vclk_field_seq + 3'd1;
        vclk_prev_first_line    <= live_first_line_q;
        vclk_prev_written  <= vclk_lines_written;     // reset by i_field_start in this clock
        vclk_prev_de_start <= live_de_start_q;
        vclk_prev_de_width <= live_de_width_q;
        vclk_prev_ok       <= live_ok_q;
    end
end

// each bundle is loaded into its register and announced by flipping its toggle
always_ff @(posedge i_vclk) begin : vclk_bundles
    if (i_report_valid) begin
        report_hold.lines      <= i_report_lines;
        report_hold.line_vclks <= i_report_line_vclks;
        report_hold.first_line <= i_report_first_line;
        report_hold.active     <= i_report_active;
        report_hold.de_start   <= i_report_de_start;
        report_hold.de_width   <= i_report_de_width;
        report_hold.bus_30khz  <= i_report_30khz;
        report_hold.pal        <= i_report_pal;
        report_hold.blank      <= i_blank;
        report_hold.interlaced <= i_interlaced;
        report_hold.stable     <= i_stable;
        report_toggle          <= ~report_toggle;
    end
    live_ev_q <= i_live_event;              // vclk_lines_written follows i_line_done by a clock
    if (live_ev_q) begin
        live_hold.lines         <= i_live_lines;
        live_hold.first_line    <= i_live_first_line;
        live_hold.de_start      <= i_live_de_start;
        live_hold.de_width      <= i_live_de_width;
        live_hold.written       <= vclk_lines_written;
        live_hold.vs_mid        <= i_live_vs_mid;
        live_hold.ok            <= i_live_ok;
        live_hold.seq           <= vclk_field_seq;
        live_hold.prev_first_line <= vclk_prev_first_line;
        live_hold.prev_written  <= vclk_prev_written;
        live_hold.prev_de_start <= vclk_prev_de_start;
        live_hold.prev_de_width <= vclk_prev_de_width;
        live_hold.prev_ok       <= vclk_prev_ok;
        live_toggle             <= ~live_toggle;
    end
end

// ============================================================ LCD side
sync_toggle u_report_sync (
    .i_clk    (i_clk),
    .i_toggle (report_toggle),
    .o_pulse  (report_arrived)
);

sync_toggle u_live_sync (
    .i_clk    (i_clk),
    .i_toggle (live_toggle),
    .o_pulse  (live_arrived)
);

always_ff @(posedge i_clk) begin : take_bundles
    report_event <= report_arrived;
    if (report_arrived) begin
        report <= report_hold;
    end
    if (live_arrived) begin
        live <= live_hold;
    end
end

// ============================================================ outputs
assign o_report_event = report_event;
assign o_report       = report;
assign o_live         = live;

endmodule
