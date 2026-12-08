// -----------------------------------------------------------------------------
// lcd_raster: runs the panel's raster: the line and frame counters, the syncs, and
// when a frame starts
//
// clock: i_clk is clk_lcd
//
// latency: o_hs_n and o_vs_n are registered, one clock behind the counters
//
// how it works:
//   a frame is the VSync and back-porch lines, the active lines, then the front porch
//     (panel_pkg has the numbers). Frames are never cut: a new frame starts only in the
//     front porch, at least FRONT_PORCH_MIN lines after the last active line
//   a locked frame is a whole number of lines of one length (frame_timing): its last
//     line ends within a clock or two of the next start. When the start is less than
//     half a line away (i_start_soon) the line in progress runs on to it instead of
//     another line beginning, so no line is cut short. (A frame whose start comes at
//     another time - a mode or setting changed - ends on a line of half to one and a
//     half lines)
//   locked (the input is stable): frame_timing says when the next frame is due
//     (i_start_due). In the front porch that starts it, and the frame takes the line
//     timing computed for it. Anywhere else the start is skipped (counted in
//     o_early_starts); the frame then runs to FRONT_PORCH_MAX front-porch lines, which
//     moves the raster by up to FRONT_PORCH_MAX - FRONT_PORCH_FREE lines per frame
//     until the starts fall into the front porch (lock in 3 frames at most)
//   free-running (no stable input): FRONT_PORCH_FREE front-porch lines (525-line
//     frames) of the free-running line length, black
//   the locked line length has a fraction, rem / den of a clock: a line is one clock
//     longer whenever the running sum of rem passes den, so the frame's lines take
//     exactly the computed time
// -----------------------------------------------------------------------------

module lcd_raster (
    input  wire        i_clk,
    input  wire        i_panel800,          // 0: 640x480 at 31.5 MHz, 1: 800x480 at 36 MHz
    input  wire        i_osc_mode,          // i_clk is the 25 MHz oscillator (no VClock)
    input  wire        i_panel_changed,     // one clock: i_panel800 changed

    // ---- the next frame (window_policy, frame_timing)
    input  wire        i_start_due,         // one clock: the frame should start now
    input  wire        i_start_soon,        // ... in less than half a line (header)
    input  out_ctrl_pkg::window_t i_window,       // its lock and show flags
    input  out_ctrl_pkg::timing_t i_timing,       // its line length

    // ---- to the panel
    output wire        o_hs_n,
    output wire        o_vs_n,
    output wire        o_front_porch,       // the frame's active lines are done

    // ---- to the line mapper
    output wire        o_frame_start,       // one clock: a locked frame starts
    output wire        o_line_end,          // the last clock of a line
    output wire [11:0] o_h_count,           // clocks since the line began
    output wire        o_in_active_line,
    output wire [9:0]  o_active_line,       // 0 .. 479 on the active lines
    output wire        o_frame_locked,      // this frame was started by the schedule
    output wire        o_frame_show,        // ... and has a picture to show

    // ---- status
    output wire [15:0] o_frames,
    output wire [15:0] o_early_starts       // locked starts skipped outside the front porch
);

// ============================================================ constants
// the first active line, and the first front-porch line
localparam integer FIRST_ACTIVE_LINE = panel_pkg::FIRST_ACTIVE_LINE;
localparam integer FIRST_PORCH_LINE  = FIRST_ACTIVE_LINE + panel_pkg::ACTIVE_LINES;
// front-porch lines: the fewest before a start, a free-running frame's, and the most a
// locked frame waits for its start (header)
localparam [9:0] FRONT_PORCH_MIN  = 10'd4;
localparam [9:0] FRONT_PORCH_FREE = panel_pkg::FREE_LINES - FIRST_PORCH_LINE;
localparam [9:0] FRONT_PORCH_MAX  = 10'd200;

// ============================================================ declarations
logic [11:0] h_count     = 12'd0;
logic [9:0]  v_count     = 10'd0;
logic [11:0] line_length = panel_pkg::FREE_LINE_640;    // of the line in progress
logic [15:0] dither      = 16'd0;                       // running sum of the line length's fraction
logic        hs_n_r      = 1'b1;
logic        vs_n_r      = 1'b1;

// the frame in progress: a free-running 640x480 one until the first locked frame
logic        frame_locked      = 1'b0;
logic        frame_show        = 1'b0;
logic [11:0] frame_line_clocks = panel_pkg::FREE_LINE_640;
logic [15:0] frame_line_rem    = 16'd0;
logic [15:0] frame_line_den    = panel_pkg::LINE_DEN_640;

// status
logic [15:0] frames_r       = 16'd0;
logic [15:0] early_starts_r = 16'd0;

// ============================================================ the panel
wire [11:0] hsync_clocks = i_panel800 ? panel_pkg::HSYNC_800 : panel_pkg::HSYNC_640;

logic [11:0] free_line;
always_comb begin : free_line_length
    if (i_osc_mode) begin
        free_line = i_panel800 ? panel_pkg::OSC_LINE_800 : panel_pkg::OSC_LINE_640;
    end else begin
        free_line = i_panel800 ? panel_pkg::FREE_LINE_800 : panel_pkg::FREE_LINE_640;
    end
end

// ============================================================ the raster
wire       in_active_line  = (v_count >= FIRST_ACTIVE_LINE) && (v_count < FIRST_PORCH_LINE);
wire       front_porch     = (v_count >= FIRST_PORCH_LINE);
wire       in_start_window = (v_count >= FIRST_PORCH_LINE + FRONT_PORCH_MIN);
wire       start_frame     = i_start_due && in_start_window;
// the frame's last line runs on to the start (header)
wire       last_line_runs  = i_start_soon && in_start_window;
wire       line_end        = (h_count >= line_length - 12'd1) && !last_line_runs;
// the frame's last line, if no start comes: a locked frame waits longer for one
wire [9:0] porch_lines   = i_window.locked ? FRONT_PORCH_MAX : FRONT_PORCH_FREE;
wire [9:0] last_line     = FIRST_PORCH_LINE + porch_lines - 10'd1;
wire       frame_ran_out = line_end && (v_count >= last_line);

// the line length's fraction
wire [15:0] dither_next  = dither + frame_line_rem;
wire        dither_carry = (dither_next >= frame_line_den);

always_ff @(posedge i_clk) begin : counters
    if (start_frame) begin
        h_count <= 12'd0;
        v_count <= 10'd0;
    end else if (line_end) begin
        h_count <= 12'd0;
        if (v_count >= last_line) begin
            v_count <= 10'd0;
        end else begin
            v_count <= v_count + 10'd1;
        end
    end else begin
        h_count <= h_count + 12'd1;
    end
end

// the frame in progress: locked from a scheduled start on, free once it runs out
// without one
always_ff @(posedge i_clk) begin : frame_kind
    if (start_frame) begin
        frame_locked      <= 1'b1;
        frame_line_clocks <= i_timing.line_clocks;
        frame_line_rem    <= i_timing.line_rem;
        frame_line_den    <= i_timing.line_den;
    end else if (frame_ran_out) begin
        frame_locked <= 1'b0;
    end
end

// is there a picture: as the frame's parameters say, and not after a panel change (the
// frame in progress was set up for the other panel's clock, and the reader would fall
// behind the line store's writer), until a new frame starts
always_ff @(posedge i_clk) begin : frame_picture
    if (i_panel_changed) begin
        frame_show <= 1'b0;
    end else if (start_frame) begin
        frame_show <= i_window.show;
    end else if (frame_ran_out) begin
        frame_show <= 1'b0;
    end
end

// the length of the next line: free-running, or the locked length, one clock longer
// when the fraction carries
always_ff @(posedge i_clk) begin : line_lengths
    if (start_frame) begin
        dither      <= 16'd0;
        line_length <= i_timing.line_clocks;
    end else if (frame_ran_out) begin
        line_length <= free_line;
    end else if (line_end) begin
        if (!frame_locked) begin
            line_length <= free_line;
        end else if (dither_carry) begin
            dither      <= dither_next - frame_line_den;
            line_length <= frame_line_clocks + 12'd1;
        end else begin
            dither      <= dither_next;
            line_length <= frame_line_clocks;
        end
    end
end

always_ff @(posedge i_clk) begin : frame_counts
    if (start_frame || frame_ran_out) begin
        frames_r <= frames_r + 16'd1;
    end
    // a locked frame's start falling outside its front porch (0 in steady state)
    if (i_start_due && !in_start_window && frame_locked && frame_show) begin
        early_starts_r <= early_starts_r + 16'd1;
    end
end

// syncs, active low
always_ff @(posedge i_clk) begin : syncs
    hs_n_r <= !(h_count < hsync_clocks);
    vs_n_r <= !(v_count < panel_pkg::VSYNC_LINES);
end

// ============================================================ outputs
assign o_hs_n           = hs_n_r;
assign o_vs_n           = vs_n_r;
assign o_front_porch    = front_porch;          // combinational, from v_count
assign o_frame_start    = start_frame;          // combinational
assign o_line_end       = line_end;             // combinational
assign o_h_count        = h_count;
assign o_in_active_line = in_active_line;       // combinational, from v_count
assign o_active_line    = v_count - panel_pkg::FIRST_ACTIVE_LINE;   // combinational, from v_count
assign o_frame_locked   = frame_locked;
assign o_frame_show     = frame_show;
assign o_frames         = frames_r;
assign o_early_starts   = early_starts_r;

endmodule
