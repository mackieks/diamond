// -----------------------------------------------------------------------------
// osd_render: draws the OSD (menu window and brightness overlay) over the video.
// This file is the wiring between the three modules that do it
//
// clock: i_clk is clk_lcd. i_init_clk (the 25 MHz oscillator) only reads the layout
// RAM's second port for the panel's init sequence
//
// latency: the raster (hs / vs / de / rgb) comes out 2 clocks after it goes in
//
// how it works, per panel line:
//   1. when DE line L starts, osd_compositor asks for line L + 1: osd_draw draws it
//      into one half of a two-line buffer while line L is shown from the other
//   2. osd_draw walks the window's element list in the layout RAM and writes one pixel
//      class per pixel: backdrop, white, red or blue. The lists, strings and glyph
//      columns are in osd_memory
//   3. showing a line, osd_compositor turns each class into a colour: the backdrop is
//      the video dimmed. Outside the windows the video passes through
//   4. from line IDLE_LINE on (no window there) osd_draw is idle, and osd_status and the
//      demo script have the memories; o_idle_start marks the start of that time
// -----------------------------------------------------------------------------

module osd_render #(
    parameter IDLE_LINE = 400,
    parameter DEMO      = 0                 // 1: the demo script reads the glyph ROM too
)(
    input  wire        i_clk,
    input  wire        i_panel800,

    // raster in (scaler or test pattern)
    input  wire        i_hs_n,
    input  wire        i_vs_n,
    input  wire        i_de,
    input  wire [23:0] i_rgb,
    // raster out, 2 clocks later, OSD composited
    output wire        o_hs_n,
    output wire        o_vs_n,
    output wire        o_de,
    output wire [23:0] o_rgb,

    // menu state (osd_menu)
    input  wire        i_menu_open,
    input  wire [2:0]  i_page,
    input  wire [2:0]  i_row,
    input  wire        i_grid,
    input  wire [2:0]  i_grid_cell,
    input  wire        i_confirm,
    input  wire        i_overlay_on,
    input  wire [63:0] i_setting_values,    // display value of setting s at [4s +: 4]
    input  wire [5:0]  i_scan_modes,
    input  wire [9:0]  i_tests,             // self-test: 1 = heart

    // memory access for osd_status and the demo script while the renderer is idle
    output wire        o_idle_start,        // one clock: the idle time starts
    input  wire [9:0]  i_status_addr,
    output wire [17:0] o_layout_data,       // 1 clock after i_status_addr
    input  wire        i_status_we,
    input  wire [9:0]  i_status_waddr,
    input  wire [17:0] i_status_wdata,
    input  wire [9:0]  i_demo_addr,
    output wire [15:0] o_glyph_data,        // 1 clock after i_demo_addr

    // the layout RAM's second port for the NV3052C init sequence (i_init_clk)
    input  wire        i_init_clk,
    input  wire [7:0]  i_init_addr,         // word within the init region
    output wire [17:0] o_init_data,

    output wire        o_overrun            // a line wasn't finished in time (sticky; for benches)
);

localparam [9:0] LB_HALF            = 10'd352;    // one line-buffer half, >= the widest window
// osd_memory: o_layout_data follows the address by 2 clocks
localparam [1:0] LAYOUT_READ_CLOCKS = 2'd2;

// ============================================================ declarations
// ---- the line to draw
wire       line_start;
wire [9:0] next_line;
wire       in_menu;
wire       in_overlay;
wire       in_header;

// ---- the memories
wire        render_busy;
wire [9:0]  draw_glyph_addr;
wire [9:0]  draw_layout_addr;
wire [15:0] glyph_data;
wire [17:0] layout_data_early;
wire [17:0] layout_data;

// ---- the drawn pixels
wire       lbuf_we;
wire [9:0] lbuf_addr;
wire [1:0] lbuf_data;

// ============================================================ the raster and the windows
osd_compositor #(
    .IDLE_LINE (IDLE_LINE),
    .LB_HALF   (LB_HALF)
) u_compositor (
    .i_clk        (i_clk),
    .i_panel800   (i_panel800),
    .i_hs_n       (i_hs_n),
    .i_vs_n       (i_vs_n),
    .i_de         (i_de),
    .i_rgb        (i_rgb),
    .o_hs_n       (o_hs_n),
    .o_vs_n       (o_vs_n),
    .o_de         (o_de),
    .o_rgb        (o_rgb),
    .i_menu_open  (i_menu_open),
    .i_overlay_on (i_overlay_on),
    .o_line_start (line_start),
    .o_next_line  (next_line),
    .o_in_menu    (in_menu),
    .o_in_overlay (in_overlay),
    .o_in_header  (in_header),
    .i_lbuf_we    (lbuf_we),
    .i_lbuf_addr  (lbuf_addr),
    .i_lbuf_data  (lbuf_data),
    .o_idle_start (o_idle_start)
);

// ============================================================ drawing a line
osd_draw #(
    .LB_HALF     (LB_HALF),
    .READ_CLOCKS (LAYOUT_READ_CLOCKS)
) u_draw (
    .i_clk               (i_clk),
    .i_line_start        (line_start),
    .i_next_line         (next_line),
    .i_in_menu           (in_menu),
    .i_in_overlay        (in_overlay),
    .i_in_header         (in_header),
    .i_page              (i_page),
    .i_row               (i_row),
    .i_grid              (i_grid),
    .i_grid_cell         (i_grid_cell),
    .i_confirm           (i_confirm),
    .i_setting_values    (i_setting_values),
    .i_scan_modes        (i_scan_modes),
    .i_tests             (i_tests),
    .o_render_busy       (render_busy),
    .o_glyph_addr        (draw_glyph_addr),
    .o_layout_addr       (draw_layout_addr),
    .i_glyph_data        (glyph_data),
    .i_layout_data_early (layout_data_early),
    .i_layout_data       (layout_data),
    .o_lbuf_we           (lbuf_we),
    .o_lbuf_addr         (lbuf_addr),
    .o_lbuf_data         (lbuf_data),
    .o_overrun           (o_overrun)
);

// ============================================================ the memories
osd_memory #(
    .DEMO (DEMO)
) u_memory (
    .i_clk               (i_clk),
    .i_render_busy       (render_busy),
    .i_draw_glyph_addr   (draw_glyph_addr),
    .i_draw_layout_addr  (draw_layout_addr),
    .i_status_addr       (i_status_addr),
    .i_status_we         (i_status_we),
    .i_status_waddr      (i_status_waddr),
    .i_status_wdata      (i_status_wdata),
    .i_demo_addr         (i_demo_addr),
    .o_glyph_data        (glyph_data),
    .o_layout_data_early (layout_data_early),
    .o_layout_data       (layout_data),
    .i_init_clk          (i_init_clk),
    .i_init_addr         (i_init_addr),
    .o_init_data         (o_init_data)
);

// ============================================================ outputs
// osd_status and the demo script read the same data
assign o_layout_data = layout_data_early;
assign o_glyph_data  = glyph_data;

endmodule
