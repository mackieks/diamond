// -----------------------------------------------------------------------------
// panel_pkg: the two panels' rasters, and the clock each one needs
//
// every module that needs one of these takes it from here by name
// (panel_pkg::ACTIVE_LINES), so each number is written down once. The panel types
// themselves are a setting: settings_pkg::panel_type_t
// -----------------------------------------------------------------------------

package panel_pkg;

// ---- lines, the same on both panels
localparam integer VSYNC_LINES       = 2;
localparam integer V_BACK_PORCH      = 21;
localparam integer FIRST_ACTIVE_LINE = VSYNC_LINES + V_BACK_PORCH;
localparam integer ACTIVE_LINES      = 480;
localparam integer FREE_LINES        = 525;    // of a free-running frame

// ---- a line, in clk_lcd cycles
localparam [9:0]  WIDTH_640        = 10'd640;
localparam [9:0]  WIDTH_800        = 10'd800;
localparam [11:0] HSYNC_640        = 12'd20;
localparam [11:0] HSYNC_800        = 12'd10;
localparam [11:0] H_BACK_PORCH_640 = 12'd160;
localparam [11:0] H_BACK_PORCH_800 = 12'd46;
// the first active clock, counted from the start of HSync
localparam [11:0] FIRST_ACTIVE_640 = HSYNC_640 + H_BACK_PORCH_640;
localparam [11:0] FIRST_ACTIVE_800 = HSYNC_800 + H_BACK_PORCH_800;
// free-running line lengths: 1001 / 1144 give ~59.94 Hz at 31.5 / 36 MHz. From the
// 25 MHz oscillator (no VClock) 864 / 900 give 55.1 / 52.9 Hz, the longest lines that
// keep ~55 Hz
localparam [11:0] FREE_LINE_640 = 12'd1001;
localparam [11:0] FREE_LINE_800 = 12'd1144;
localparam [11:0] OSC_LINE_640  = 12'd864;
localparam [11:0] OSC_LINE_800  = 12'd900;

// ---- the panel clock is VClock x M / N (the PLL in lcd_clock.sv): 54 MHz x 7 / 12 =
// 31.5 MHz for the 640x480 panel, 54 MHz x 2 / 3 = 36 MHz for the 800x480 one
localparam integer PLL_M_640 = 7;
localparam integer PLL_N_640 = 12;
localparam integer PLL_M_800 = 2;
localparam integer PLL_N_800 = 3;
// the active lines' time in panel clocks, divided by this, is an output line's length
// (frame_timing); the raster dithers the remainder over the lines
localparam integer LINE_DEN_640 = ACTIVE_LINES * PLL_N_640;
localparam integer LINE_DEN_800 = ACTIVE_LINES * PLL_N_800;

endpackage
