// -----------------------------------------------------------------------------
// osd_compositor: follows the raster, says which window line to draw next, and shows
// the drawn lines over the video
//
// clock: i_clk is clk_lcd
//
// latency: the raster (hs / vs / de / rgb) comes out 2 clocks after it goes in
//
// how it works:
//   the line buffer is two lines of LB_HALF pixels, 2 bits each (distributed RAM): half
//     0 for the even panel lines, half 1 for the odd ones. While DE line L is shown from
//     one half, osd_draw draws line L + 1 into the other: o_line_start goes out when
//     line L starts (and at the VSync, for line 0), with which window that line is in
//   per half we keep where its window is: whether there is one, its left edge and
//     width, and whether it's the window's first or last row (those have 1 px cut
//     corners)
//   showing a line, each pixel's 2-bit class picks its colour: PX_BACKDROP the video
//     dimmed, then white, red, blue. Outside the windows the video passes through
//   from line IDLE_LINE on no window is drawn; o_idle_start marks the start of that time
//     (osd_status and the demo script then have the memories)
//
// naming: s1_ / s2_ are the two stages of the display pipeline
// -----------------------------------------------------------------------------

module osd_compositor #(
    parameter IDLE_LINE = 400,              // no window from this DE line on
    parameter [9:0] LB_HALF = 10'd352       // pixels in one line-buffer half
)(
    input  wire        i_clk,
    input  wire        i_panel800,

    // ---- raster in (scaler or test pattern) and out, 2 clocks later, with the OSD
    input  wire        i_hs_n,
    input  wire        i_vs_n,
    input  wire        i_de,
    input  wire [23:0] i_rgb,
    output wire        o_hs_n,
    output wire        o_vs_n,
    output wire        o_de,
    output wire [23:0] o_rgb,

    // ---- which windows are on (osd_menu)
    input  wire        i_menu_open,
    input  wire        i_overlay_on,

    // ---- the line to draw (to osd_draw)
    output wire        o_line_start,        // one clock: draw line o_next_line now
    output wire [9:0]  o_next_line,
    output wire        o_in_menu,           // it's in the menu window
    output wire        o_in_overlay,        // it's in the brightness overlay
    output wire        o_in_header,         // it's one of the menu's header rows

    // ---- the drawn pixels (from osd_draw), into the line buffer
    input  wire        i_lbuf_we,
    input  wire [9:0]  i_lbuf_addr,
    input  wire [1:0]  i_lbuf_data,         // pixel class

    output wire        o_idle_start         // one clock: the idle time starts
);

`include "osd_defs.vh"

// ============================================================ constants
localparam [23:0] COLOUR_WHITE = 24'hFFFFFF;
localparam [23:0] COLOUR_RED   = 24'hFF0000;
localparam [23:0] COLOUR_BLUE  = 24'h0094FF;

// the raster as it goes down the display pipeline
typedef struct packed {
    logic        hs_n;
    logic        vs_n;
    logic        de;
    logic [23:0] rgb;
} raster_t;
localparam raster_t RASTER_IDLE = {1'b1, 1'b1, 1'b0, 24'd0};       // syncs high, DE low, black

// synthesis translate_off
initial begin
    if (OSD_WIN_W > LB_HALF) begin
        $display("ERROR osd_compositor: the menu window is wider than a line-buffer half");
    end
end
// synthesis translate_on

// ============================================================ declarations
// ---- raster position
logic [10:0] out_x      = 11'd0;    // pixel within the DE line
logic [9:0]  out_line   = 10'd0;    // DE line within the frame
logic        de_q       = 1'b0;
logic        vs_n_q     = 1'b1;
logic        idle_start = 1'b0;

// ---- the line to draw
logic       line_start = 1'b0;
logic [9:0] next_line  = 10'd0;

// ---- line buffer: half 1 is at LB_HALF + x
logic [1:0]  line_buf [0:2*LB_HALF-1] /* synthesis syn_ramstyle = "distributed_ram" */;
// per half: a window on that line, cut corners (first or last window row), x0, width
logic [1:0] half_active     = 2'b00;
logic [1:0] half_corner_row = 2'b00;
logic [9:0] half0_x0        = 10'd0;
logic [9:0] half1_x0        = 10'd0;
logic [8:0] half0_width     = 9'd0;
logic [8:0] half1_width     = 9'd0;

// ---- display pipeline: line buffer read, then composite
logic       s1_in_win    = 1'b0;
logic [9:0] s1_lbuf_addr = 10'd0;
raster_t    s1_raster    = RASTER_IDLE;
logic [1:0] s2_class     = 2'd0;
logic       s2_in_win    = 1'b0;
raster_t    s2_raster    = RASTER_IDLE;

// ============================================================ raster position
wire vs_fall = !i_vs_n && vs_n_q;
wire de_rise = i_de && !de_q;
wire de_fall = !i_de && de_q;

always_ff @(posedge i_clk) begin : raster_edges
    de_q <= i_de;
    vs_n_q <= i_vs_n;
end

always_ff @(posedge i_clk) begin : pixel_count
    if (i_de) begin
        out_x <= out_x + 11'd1;
    end else begin
        out_x <= 11'd0;
    end
end

always_ff @(posedge i_clk) begin : line_count
    if (vs_fall) begin
        out_line <= 10'd0;
    end else if (de_fall) begin
        out_line <= out_line + 10'd1;
    end
end

always_ff @(posedge i_clk) begin : idle_time
    idle_start <= de_rise && (out_line == IDLE_LINE);
end

// ============================================================ the line to draw
// line L + 1 when DE line L starts, line 0 at the VSync
always_ff @(posedge i_clk) begin : line_start_detect
    line_start <= 1'b0;
    if (vs_fall) begin
        line_start <= 1'b1;
        next_line  <= 10'd0;
    end else if (de_rise) begin
        line_start <= 1'b1;
        next_line  <= out_line + 10'd1;
    end
end

wire in_menu    = i_menu_open && (next_line >= OSD_WIN_Y) && (next_line < OSD_WIN_Y + OSD_WIN_H);
wire in_overlay = i_overlay_on && (next_line >= OSD_OVERLAY_Y) &&
                  (next_line < OSD_OVERLAY_Y + OSD_OVERLAY_H);
wire in_header  = (next_line >= OSD_WIN_Y) && (next_line < OSD_WIN_Y + HEADER_ROWS);

// the window on that line, kept for when its half is shown
wire [9:0] win_x0           = i_panel800 ? OSD_WIN_X800 : OSD_WIN_X640;
wire [9:0] overlay_x0       = i_panel800 ? OSD_OVERLAY_X800 : OSD_OVERLAY_X640;
wire       draw_half        = next_line[0];
wire       menu_edge_row    = (next_line == OSD_WIN_Y) || (next_line == OSD_WIN_Y + OSD_WIN_H - 1);
wire       overlay_edge_row = (next_line == OSD_OVERLAY_Y) ||
                              (next_line == OSD_OVERLAY_Y + OSD_OVERLAY_H - 1);

always_ff @(posedge i_clk) begin : window_geometry
    if (line_start) begin
        half_active[draw_half]     <= in_menu || in_overlay;
        half_corner_row[draw_half] <= in_menu ? menu_edge_row : overlay_edge_row;
        if (draw_half) begin
            half1_x0    <= in_menu ? win_x0 : overlay_x0;
            half1_width <= in_menu ? OSD_WIN_W : OSD_OVERLAY_W;
        end else begin
            half0_x0    <= in_menu ? win_x0 : overlay_x0;
            half0_width <= in_menu ? OSD_WIN_W : OSD_OVERLAY_W;
        end
    end
end

// ============================================================ the line buffer
always_ff @(posedge i_clk) begin : line_buffer_write
    if (i_lbuf_we) begin
        line_buf[i_lbuf_addr] <= i_lbuf_data;
    end
end

// ============================================================ showing a line
// the half to show is the line's parity; the pixel's x in the window, and the corners
wire        show_half = out_line[0];
wire [9:0]  show_x0   = show_half ? half1_x0 : half0_x0;
wire [8:0]  show_w    = show_half ? half1_width : half0_width;
wire [10:0] win_x     = out_x - show_x0;
wire        in_win    = i_de && half_active[show_half] && (win_x < show_w);
wire        corner_px = half_corner_row[show_half] &&
                        ((win_x == 11'd0) || (win_x == show_w - 11'd1));

always_ff @(posedge i_clk) begin : display_pipeline
    // stage 1: where to read the line buffer
    s1_in_win      <= in_win && !corner_px;
    s1_lbuf_addr   <= show_half ? win_x[9:0] + LB_HALF : win_x[9:0];
    s1_raster.hs_n <= i_hs_n;
    s1_raster.vs_n <= i_vs_n;
    s1_raster.de   <= i_de;
    s1_raster.rgb  <= i_rgb;
    // stage 2: the pixel's class
    s2_class     <= line_buf[s1_lbuf_addr];
    s2_in_win    <= s1_in_win;
    s2_raster    <= s1_raster;
end

// the backdrop: the video at about 30 %, c / 4 + c / 64
function [7:0] dim(input [7:0] c);
    dim = c[7:2] + c[7:6];
endfunction

wire [23:0] s2_rgb = s2_raster.rgb;

logic [23:0] composite_rgb;
always_comb begin : composite
    if (!s2_in_win) begin
        composite_rgb = s2_rgb;
    end else begin
        case (s2_class)
            PX_BACKDROP: composite_rgb = {dim(s2_rgb[23:16]), dim(s2_rgb[15:8]), dim(s2_rgb[7:0])};
            PX_WHITE:    composite_rgb = COLOUR_WHITE;
            PX_RED:      composite_rgb = COLOUR_RED;
            default:     composite_rgb = COLOUR_BLUE;    // PX_BLUE
        endcase
    end
end

// ============================================================ outputs
// the raster: stage 2 of the display pipeline; the colour is combinational (composite)
assign o_hs_n       = s2_raster.hs_n;
assign o_vs_n       = s2_raster.vs_n;
assign o_de         = s2_raster.de;
assign o_rgb        = composite_rgb;
assign o_line_start = line_start;
assign o_next_line  = next_line;
assign o_in_menu    = in_menu;              // combinational, from next_line
assign o_in_overlay = in_overlay;           // combinational, from next_line
assign o_in_header  = in_header;            // combinational, from next_line
assign o_idle_start = idle_start;

endmodule
