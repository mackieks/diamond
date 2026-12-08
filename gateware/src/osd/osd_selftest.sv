// -----------------------------------------------------------------------------
// osd_selftest: the Status page's self-test of the video bus
//
// clocks: i_vclk (the Wii's VClock) watches the captured bus; i_osc (25 MHz) times the
// windows and owns o_tests. One toggle crosses each way per window (below)
//
// how it works, per window of 2^WIN_LOG2 oscillator cycles (0.34 s at 25 MHz):
//   1. the oscillator side flips win_toggle. The VClock side sees it, snapshots for
//      each of D0-D7 and CSel whether it toggled at least 64 times and which other
//      lines it ever differed from, starts counting again and flips snap_toggle
//   2. at the next window the oscillator side checks the snapshot: a line passes
//      (heart) when it toggled enough and differed from every other line at some
//      sample, so it isn't shorted to one
//   3. VCLK passes when VClock is alive and its heartbeat (one oscillator-domain event
//      per 32 VClocks, from lcd_top) counted 54 MHz +- 10 % over the window; the
//      oscillator itself is only +- 5 %, so a tighter check would mean nothing
// without VClock no snapshot arrives, and every data line shows the X
//
// o_tests = {VCLK, CSEL, D7 .. D0}, 1 = pass; oscillator domain, changes once a window
// -----------------------------------------------------------------------------

module osd_selftest #(
    parameter        WIN_LOG2 = 23,
    // the limits for the heartbeats in a window. At 54 MHz a window holds
    //     54 MHz / 32 x 2^23 / 25 MHz = 566 231
    // and the limits are that - 10 % (509 608) and + 10 % (622 854), each rounded
    // outwards to a hundred (`py -3 tools/number_tables.py` recomputes them)
    parameter [19:0] HB_MIN   = 20'd509600,
    parameter [19:0] HB_MAX   = 20'd622900
)(
    // captured bus (VClock)
    input  wire       i_vclk,
    input  wire [7:0] i_vdata,
    input  wire       i_csel,

    // oscillator side
    input  wire       i_osc,
    input  wire       i_heartbeat,           // one per 32 VClocks
    input  wire       i_vclk_alive,
    output wire [9:0] o_tests
);

localparam integer LINES          = 9;            // D0-D7 and CSel
localparam [19:0]  HEARTBEATS_MAX = 20'hFFFFF;    // the heartbeat count stops here

// ---- VClock side: per line, toggles and the lines it differed from
logic [8:0] line_now  = 9'd0;    // {CSel, D7 .. D0}
logic [8:0] line_prev = 9'd0;
// bit 6 set: 64 reached, the count stops
logic [6:0]  toggles [0:8] = '{7'd0, 7'd0, 7'd0, 7'd0, 7'd0, 7'd0, 7'd0, 7'd0, 7'd0};
// differs[i][j], j > i: lines i and j were seen at different levels. A pair is kept once,
// in the lower-numbered line's row; the other bits of a row stay 0
logic [8:0] differs [0:8]      = '{9'd0, 9'd0, 9'd0, 9'd0, 9'd0, 9'd0, 9'd0, 9'd0, 9'd0};
wire        new_window;    // one clock: the oscillator side started a window
logic [8:0] snap_toggled       = 9'd0;
logic [8:0] snap_differs [0:8] = '{9'd0, 9'd0, 9'd0, 9'd0, 9'd0, 9'd0, 9'd0, 9'd0, 9'd0};
logic       snap_toggle        = 1'b0;

// ---- oscillator side: windows, the VClock rate, the results
logic [WIN_LOG2-1:0] win_counter = {WIN_LOG2{1'b0}};
logic [19:0]         heartbeats  = 20'd0;
wire                 snapshot_arrived;    // one clock: the VClock side took its snapshot
logic                snap_seen   = 1'b0;
logic                win_toggle  = 1'b0;
logic [8:0]          line_ok;             // per line: it passes
logic [9:0]          tests_r     = 10'd0;

// ============================================================ VClock side
sync_toggle u_window_sync (
    .i_clk    (i_vclk),
    .i_toggle (win_toggle),
    .o_pulse  (new_window)
);

always_ff @(posedge i_vclk) begin : watch_lines
    line_now        <= {i_csel, i_vdata};
    line_prev       <= line_now;

    if (new_window) begin
        // snapshot the window that ended, then start the next
        for (int i = 0; i < LINES; i = i + 1) begin
            snap_toggled[i] <= toggles[i][6];
            toggles[i]      <= 7'd0;
            snap_differs[i] <= differs[i];
            differs[i]      <= 9'd0;
        end
        snap_toggle <= ~snap_toggle;
    end else begin
        for (int i = 0; i < LINES; i = i + 1) begin
            if (line_now[i] != line_prev[i] && !toggles[i][6]) begin
                toggles[i] <= toggles[i] + 7'd1;
            end
            // the lines after line i whose level isn't line i's right now. A pair is
            // kept once, in the lower-numbered line's row
            for (int j = 0; j < LINES; j = j + 1) begin
                if (j > i && line_now[j] != line_now[i]) begin
                    differs[i][j] <= 1'b1;
                end
            end
        end
    end
end

// ============================================================ oscillator side
// the snapshot is read here directly: it was registered before snap_toggle flipped,
// and it stays put until the next window
// a line passes when it toggled enough and differed from all eight others. Line a
// against line b: the pair's bit is in the lower-numbered line's row
always_comb begin : lines_pass
    for (int a = 0; a < LINES; a = a + 1) begin
        line_ok[a] = snap_toggled[a];
        for (int b = 0; b < LINES; b = b + 1) begin
            if (b > a && !snap_differs[a][b]) begin
                line_ok[a] = 1'b0;
            end
            if (b < a && !snap_differs[b][a]) begin
                line_ok[a] = 1'b0;
            end
        end
    end
end

wire window_end   = &win_counter;
wire vclk_rate_ok = i_vclk_alive && (heartbeats >= HB_MIN) && (heartbeats <= HB_MAX);

sync_toggle u_snapshot_sync (
    .i_clk    (i_osc),
    .i_toggle (snap_toggle),
    .o_pulse  (snapshot_arrived)
);

always_ff @(posedge i_osc) begin : windows
    win_counter      <= win_counter + 1'b1;

    if (window_end) begin
        // report the snapshot of the window before (it arrived some clocks after that
        // window's toggle), and start the next window
        win_toggle   <= ~win_toggle;
        tests_r[8:0] <= snap_seen ? line_ok : 9'd0;
        tests_r[9]   <= vclk_rate_ok;
        snap_seen    <= 1'b0;
        heartbeats   <= 20'd0;
    end else begin
        if (snapshot_arrived) begin
            snap_seen <= 1'b1;
        end
        if (i_heartbeat && heartbeats != HEARTBEATS_MAX) begin
            heartbeats <= heartbeats + 20'd1;
        end
    end
end

assign o_tests = tests_r;

endmodule
