// -----------------------------------------------------------------------------
// test_pattern: an internal picture for bring-up, in place of the video (diagnostic;
// used when lcd_top's TESTPAT is 1)
//
// clock: i_clk is clk_lcd. Combinational from the raster's position to o_rgb
//
// the picture:
//   a 1-pixel border: top row red, bottom row blue, the sides white
//   four quadrants: 1-px checkerboard, 2-px checkerboard, 1-px vertical stripes, 1-px
//     horizontal stripes
//   green ticks on the left: every 8 lines, longer every 32 and every 128
//   above the picture, a staircase: the lines between VSync and the first DE line
//     carry, in the panel's sample window (from the first active clock on), line n's
//     n segments of 16 pixels, alternating yellow and cyan. A panel that samples those
//     lines shows the staircase at the top, and the number of segments in its top row is
//     the line it starts on
// -----------------------------------------------------------------------------

module test_pattern (
    input  wire        i_clk,
    input  wire        i_panel800,
    input  wire [9:0]  i_out_width,      // pixels per line

    // the raster (lcd_raster) and its position (raster_position)
    input  wire        i_hs_n,
    input  wire        i_de,
    input  wire        i_frame_start,
    input  wire [10:0] i_x,
    input  wire [9:0]  i_y,

    output wire [23:0] o_rgb
);

localparam [9:0]   LAST_LINE       = panel_pkg::ACTIVE_LINES - 1;
localparam [9:0]   HALF_HEIGHT     = panel_pkg::ACTIVE_LINES / 2;
localparam integer STAIR_STEP_BITS = 4;    // a staircase segment is 16 pixels
// the green ticks: how long, and on which lines
localparam [10:0] TICK_LONG   = 11'd24;    // every 128 lines
localparam [10:0] TICK_MEDIUM = 11'd16;    // every 32
localparam [10:0] TICK_SHORT  = 11'd8;     // every 8
localparam [23:0] RED         = 24'hFF0000;
localparam [23:0] GREEN       = 24'h00FF00;
localparam [23:0] BLUE        = 24'h0000FF;
localparam [23:0] YELLOW      = 24'hFFFF00;
localparam [23:0] CYAN        = 24'h00FFFF;
localparam [23:0] WHITE       = 24'hFFFFFF;
localparam [23:0] BLACK       = 24'h000000;

// ---- position within the whole line and frame, counted from the syncs
logic [11:0] h_count    = 12'd0;    // clocks since HSync
logic [9:0]  line_count = 10'd0;    // lines since VSync
logic        hs_n_q     = 1'b1;

wire        hs_start = !i_hs_n && hs_n_q;
wire [11:0] h_now    = hs_start ? 12'd0 : h_count + 12'd1;

logic [9:0]  line_now;
always_comb begin : line_counter
    if (i_frame_start) begin
        line_now = 10'd0;
    end else if (hs_start) begin
        line_now = line_count + 10'd1;
    end else begin
        line_now = line_count;
    end
end

always_ff @(posedge i_clk) begin : sync_position
    hs_n_q     <= i_hs_n;
    h_count    <= h_now;
    line_count <= line_now;
end

// ---- the staircase above the picture
wire [11:0] first_active  = i_panel800 ? panel_pkg::FIRST_ACTIVE_800 : panel_pkg::FIRST_ACTIVE_640;
wire [11:0] window_x      = h_now - first_active;           // x in the panel's sample window
wire        in_window     = (h_now >= first_active) && (window_x < i_out_width);
wire [7:0]  stair_segment = window_x >> STAIR_STEP_BITS;    // which 16-pixel segment
wire        stair         = !i_de && (line_now < panel_pkg::FIRST_ACTIVE_LINE) && in_window &&
                            (stair_segment < line_now);

// ---- the picture
wire [10:0] half_width = i_out_width[9:1];
wire        left_half  = (i_x < half_width);
wire        side       = (i_x == 11'd0) || (i_x == i_out_width - 11'd1);

// how long this line's tick is: every 128th, 32nd and 8th line has one
function [10:0] tick_length(input [9:0] y);
    begin
        if (y % 128 == 0) begin
            tick_length = TICK_LONG;
        end else if (y % 32 == 0) begin
            tick_length = TICK_MEDIUM;
        end else if (y % 8 == 0) begin
            tick_length = TICK_SHORT;
        end else begin
            tick_length = 11'd0;
        end
    end
endfunction

wire [10:0] tick = tick_length(i_y);

// the quadrants: white where this is 1
logic white_on;
always_comb begin : quadrants
    if (i_y < HALF_HEIGHT) begin
        white_on = left_half ? (i_x[0] ^ i_y[0]) : (i_x[1] ^ i_y[1]);
    end else begin
        white_on = left_half ? i_x[0] : i_y[0];
    end
end

logic [23:0] rgb;
always_comb begin : pixel
    if (!i_de) begin
        if (stair) begin
            rgb = stair_segment[0] ? CYAN : YELLOW;
        end else begin
            rgb = BLACK;
        end
    end else if (i_y == 10'd0) begin
        rgb = RED;
    end else if (i_y == LAST_LINE) begin
        rgb = BLUE;
    end else if (side) begin
        rgb = WHITE;
    end else if (i_x < tick) begin
        rgb = GREEN;
    end else begin
        rgb = white_on ? WHITE : BLACK;
    end
end

// combinational
assign o_rgb = rgb;

endmodule
