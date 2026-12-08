// -----------------------------------------------------------------------------
// lcd_top: the board top (GW1NR-LV9QN88): Wii
// digital video in, a 640x480 or 800x480 LCD panel out, with the OSD
//
// clocks:
//   VClock (54 MHz, the Wii's): vi_input_capture -> gc_decoder -> in_timing ->
//     line_store (write)
//   clk_lcd (clk): out_ctrl -> scaler (line_store read) -> osd_render -> the LCD pins.
//     It comes from a PLL on VClock (31.5 MHz for 640x480, 36 MHz for 800x480), or from
//     the oscillator while there's no VClock (lcd_clock)
//   osc (25 MHz, on-chip): the panel's SPI init, KEY, the PLL reset and clock-source
//     sequencing, the VClock watchdog, the backlight, the settings flash, the controller
//
// how it works:
//   1. start-up: settings_boot has the settings read from flash first, so the stored
//      panel type applies from the first frame. The LCD pins stay quiet (DE low, black,
//      syncs idle) until the clock runs (PLL locked, or the oscillator) and an SPI
//      panel's init has finished; then the raster runs, black until the input is stable
//   2. a panel switch (KEY or the OSD's Panel row, panel_select): the pins go quiet at
//      the next front porch, so the frame in progress ends complete, then the PLL
//      dividers change under reset (pll_reset_ctrl), and a switch to an SPI-initialised
//      type re-runs its init. A switch from KEY is saved to flash
//   3. without VClock (vclk_watchdog) the raster runs from the oscillator
//      (clock_source), and after 10 s the OSD opens on Status
//   4. the pins leave through lcd_pins; DOTCLK is clk_lcd itself, inverted for the
//      800x480 panel if DOT_INV_800
//
// this module only wires the others together. The probe registers at the end are the
// one exception: they're for the GAO probe build (PROBE = 1) and stay here so that its
// signal names don't change
//
// LEDs: RAN_LED = VClock present, LED_75 = video shown, LED_76 = 800x480 panel
// -----------------------------------------------------------------------------

`include "lcd_variant.vh"
`ifndef LCD_OSD_DEMO
`define LCD_OSD_DEMO 0
`endif

module lcd_top #(
    parameter SIM = 0,
    parameter DOT_INV_800 = 0,
    parameter TESTPAT = `LCD_TESTPAT,   // 1: a test pattern in place of the video (diagnostic)
    parameter PROBE   = `LCD_PROBE,     // 1: dbg_* registers for the GAO probe build (diagnostic)
    parameter OSD_DEMO = `LCD_OSD_DEMO, // 1: the demo script drives the OSD (osddemo build)
    // the scaling choices a fresh flash has, one bit each (settings_pkg::SCALE_*):
    // settings_pkg's defaults, unless the build variant changes one
    parameter SCALE_CFG = `LCD_SCALE_CFG
)(
    // the Wii's digital video
    input  wire       VClock,
    input  wire [7:0] VData,
    input  wire       CSel,

    // the board
    input  wire       KEY,
    output wire       RAN_LED,
    output wire       LED_75,
    output wire       LED_76,
    inout  wire       GC_DATA,         // GameCube controller data (open drain, 3.3 V)

    // the panel
    output wire       LCD_HS,
    output wire       LCD_VS,
    output wire       LCD_DE,
    output wire       LCD_DOTCLK,
    output wire [7:0] LCD_R,
    output wire [7:0] LCD_G,
    output wire [7:0] LCD_B,
    output wire       spi_res,
    output wire       spi_cs,
    output wire       spi_clk,
    output wire       spi_di,
    output wire       LCD_PWM          // backlight: AP3019A CTRL (pulled up on the board)
);


// ============================================================ constants
// ---- durations that are shorter in simulation, in oscillator cycles (25 MHz)
localparam integer KEY_DEBOUNCE_CYCLES = SIM ? 15 : 262_143;             // 10 ms
localparam integer KEY_LONG_CYCLES     = SIM ? 125_000 : 50_000_000;     // 2 s
localparam integer KEY_SAVE_DELAY      = SIM ? 25_000 : 1_250_000;       // 50 ms
localparam integer VCLK_GONE_CYCLES    = SIM ? 131_071 : 250_000_000;    // 10 s
localparam integer GC_CONSOLE_GONE     = SIM ? 50_000 : 2_500_000;       // 100 ms
localparam integer GC_POLL_PERIOD      = SIM ? 20_000 : 416_667;         // 16.7 ms
localparam integer GC_HOLD             = SIM ? 25_000 : 25_000_000;      // 1 s
localparam integer GC_REPEAT_FIRST     = SIM ? 10_000 : 10_000_000;      // 400 ms
localparam integer GC_REPEAT           = SIM ? 2_500 : 2_500_000;        // 100 ms
localparam integer GC_STALE            = SIM ? 50_000 : 2_500_000;       // 100 ms
// the self-test's window, and the heartbeats it may hold (osd_selftest has the sum)
localparam integer SELFTEST_WIN_LOG2 = SIM ? 12 : 23;                 // 0.34 s windows
localparam [19:0]  SELFTEST_HB_MIN   = SIM ? 20'd200 : 20'd509600;    // 54 MHz - 10 %
localparam [19:0]  SELFTEST_HB_MAX   = SIM ? 20'd400 : 20'd622900;    // 54 MHz + 10 %
localparam integer INIT_MS_DIV       = SIM ? 1000 : 1;                // the init's delays

// ---- the NV3052C's MADCTL
localparam [7:0] MADCTL_VENDOR = 8'h0A;    // BGR + SS (source scan right to left)
localparam [7:0] MADCTL_TURNED = 8'h09;    // BGR + GS (gate scan bottom to top): 180 degrees

// ============================================================ declarations
// ---- VClock side: the captured bus, the decoded pixels, the field reports
wire [7:0]  capture_vdata;
wire        capture_csel;
wire        capture_cadence_error;
wire        pix_ce;
wire        pix_is_cb;
wire        pix_de;
wire        pix_hs;
wire        pix_vs;
wire [7:0]  pix_y;
wire [7:0]  pix_c;
wire [7:0]  pix_flags;
wire        bus_30khz;
wire [9:0]  src_line;
wire        field_start;
wire        line_done;
wire        report_valid;
wire        report_30khz;
wire        report_pal;
wire        report_blank;
wire        report_interlaced;
wire        report_stable;
wire [9:0]  report_lines;
wire [9:0]  report_first_line;
wire [9:0]  report_active;
wire [9:0]  report_de_start;
wire [9:0]  report_de_width;
wire [11:0] report_line_vclks;
wire [9:0]  live_lines;
wire [9:0]  live_first_line;
wire [9:0]  live_de_start;
wire [9:0]  live_de_width;
wire        live_vs_mid;
wire        live_event;
wire        live_ok;

// ---- oscillator side: VClock watchdog, KEY, the controller, the self-test
wire        osc;
wire        vclk_heartbeat;
wire        vclk_alive;
wire        vclk_gone;
wire        key_short;
wire        key_long;
wire        gc_pad_low;
wire        gc_update;
wire        gc_event_toggle;
wire [15:0] gc_buttons;
wire [3:0]  gc_event;
wire        menu_open_osc;
wire        ctrl_poll_osc;
wire [9:0]  selftest_results;

// ---- oscillator side: settings, panel type, PLL reset, clock source
wire                               flash_start;
wire                               flash_ready;
wire                               flash_valid;
wire                               flash_save;
wire settings_pkg::settings_t      stored_settings;    // what the flash holds
wire settings_pkg::settings_t      settings;           // what Save & Exit stores
wire                               booted;
wire                               boot;
wire                               boot_load;
wire                               load_toggle;
wire                               save_toggle;
wire                               panel800;
wire                               spi_type;
wire settings_pkg::panel_variant_t panel_variant;      // which 640x480 type
wire settings_pkg::panel_type_t    panel_type;
wire                               quiet_request;
wire                               switch_go;
wire                               switch_needs_init;
wire                               source_go;
wire                               source_pending;
wire                               key_save;
wire                               pll_reset;
wire                               pll_locked;
wire                               init_start;
wire                               init_done;
wire                               use_osc;
wire                               force_switch;
wire                               lcd_rst;
wire                               output_enable;
wire [7:0]                         init_addr;
wire [17:0]                        init_data;
wire                               led_showing;

// ---- LCD side: the same state in this domain, the pins
wire        clk;                             // clk_lcd
wire        pins_enabled;                    // for the benches (sim/tb/tb_top.sv reads it)
wire       pins_quiet;
wire       panel800_lcd;
wire       use_osc_lcd;
wire       vclk_gone_lcd;
wire       vclk_alive_lcd;
wire [1:0] panel_type_lcd;
wire [9:0] selftest_results_lcd;
wire [3:0] gc_event_lcd;

// ---- LCD side: the raster, the scaler's line, the picture
wire               hs_n;
wire               vs_n;
wire               front_porch;
wire               showing;
wire [15:0]        underruns;    // for the benches
wire               scaler_go;
wire               scaler_kill;
wire               scaler_black;
wire               scaler_top_in_b;
wire               scaler_nearest;
wire               scaler_dark;
wire [3:0]         scaler_slot_a;
wire [3:0]         scaler_slot_b;
wire [4:0]         scaler_weight;
wire [6:0]         scaler_hsharp;
wire signed [27:0] scaler_pos0;
wire [17:0]        scaler_step;
wire [10:0]        scaler_src_width;
wire [9:0]         out_width;
wire [3:0]         store_a_slot;
wire [3:0]         store_b_slot;
wire [8:0]         store_a_pair;
wire [8:0]         store_b_pair;
wire [31:0]        store_a_data;
wire [31:0]        store_b_data;
wire               de;
wire [23:0]        rgb;
wire [23:0]        test_rgb;
wire [23:0]        picture_rgb;
wire [10:0]        out_x;
wire [9:0]         out_y;
wire               frame_start;
wire               line_start;
wire [8:0]         luma_bright;
wire [8:0]         luma_dark;
wire [8:0]         chroma_bright;
wire [8:0]         chroma_dark;
wire signed [8:0]  gamma_bend;
wire [8:0]         temp_red;
wire [8:0]         temp_green;
wire [8:0]         temp_blue;

// ---- LCD side: the status for the Status page
wire        status_valid;
wire        status_pal;
wire        status_30khz;
wire        status_interlaced;
wire        status_cinematic;
wire [9:0]  status_lines;
wire [9:0]  status_prev_lines;
wire [9:0]  status_active;
wire [9:0]  status_de_width;
wire [9:0]  status_shown_lines;
wire [9:0]  status_margin_lines;
wire [9:0]  status_out_width;
wire [9:0]  status_de_start;
wire [9:0]  status_first_line;
wire [11:0] status_line_vclks;

// ---- LCD side: the OSD
wire                                menu_open;
wire                                menu_grid;
wire                                menu_confirm;
wire                                overlay_on;
wire                                menu_save;
wire                                chroma_on;
wire                                ctrl_poll;
wire [2:0]                          menu_page;
wire [2:0]                          menu_row;
wire [2:0]                          menu_grid_cell;
wire [63:0]                         setting_values;
wire [5:0]                          scan_modes;
wire [settings_pkg::SCALE_BITS-2:0] menu_scaling;    // the menu's six scaling choices
wire [settings_pkg::SCALE_BITS-1:0] scale;    // ... and the build's "no interpolation" above them
wire [3:0]                          backlight_level;
wire [3:0]                          contrast_level;
wire [3:0]                          saturation_level;
wire [3:0]                          gamma_level;
wire [3:0]                          scan_level;
wire [3:0]                          colour_temp_level;
wire                                panel_request_toggle;
wire [1:0]                          panel_request_type;
wire                                osd_idle_start;
wire                                osd_overrun;    // for the benches
wire [9:0]                          status_layout_addr;
wire [9:0]                          status_layout_waddr;
wire [9:0]                          demo_addr;
wire                                status_layout_we;
wire [17:0]                         layout_data;
wire [17:0]                         status_layout_wdata;
wire [15:0]                         glyph_data;
wire                                osd_hs_n;
wire                                osd_vs_n;
wire                                osd_de;
wire [23:0]                         osd_rgb;

// ============================================================ VClock side
vi_input_capture u_capture (
    .i_vclk          (VClock),
    .i_vdata_pad     (VData),
    .i_csel_pad      (CSel),
    .o_vdata         (capture_vdata),
    .o_csel          (capture_csel),
    .o_cadence_error (capture_cadence_error)
);

gc_decoder u_decoder (
    .i_vclk           (VClock),
    .i_vdata          (capture_vdata),
    .i_csel           (capture_csel),
    .o_pix_ce         (pix_ce),
    .o_pix_y          (pix_y),
    .o_pix_c          (pix_c),
    .o_pix_is_cb      (pix_is_cb),
    .o_pix_de         (pix_de),
    .o_pix_hs         (pix_hs),
    .o_pix_vs         (pix_vs),
    .o_pix_field      (),
    .o_pix_flags      (pix_flags),
    .o_is_progressive (),
    .o_is_30khz       (bus_30khz),
    .o_is_pal         ()
);

in_timing u_in_timing (
    .i_vclk                 (VClock),
    .i_pix_ce               (pix_ce),
    .i_pix_de               (pix_de),
    .i_pix_hs               (pix_hs),
    .i_pix_vs               (pix_vs),
    .i_pix_flags            (pix_flags),
    .i_is_30khz             (bus_30khz),
    .i_cadence_error        (capture_cadence_error),
    .o_src_line             (src_line),
    .o_field_id             (),
    .o_field_start          (field_start),
    .o_report_valid         (report_valid),
    .o_report_lines         (report_lines),
    .o_report_line_vclks    (report_line_vclks),
    .o_report_mixed         (),
    .o_report_vs_offset     (),
    .o_report_vs_mid        (),
    .o_report_first_line    (report_first_line),
    .o_report_active        (report_active),
    .o_report_de_start      (report_de_start),
    .o_report_de_width      (report_de_width),
    .o_report_30khz         (report_30khz),
    .o_report_prog          (),
    .o_report_pal           (report_pal),
    .o_report_field_bit     (),
    .o_report_cadence_fault (),
    .o_live_lines           (live_lines),
    .o_live_first_line      (live_first_line),
    .o_live_de_start        (live_de_start),
    .o_live_de_width        (live_de_width),
    .o_live_vs_mid          (live_vs_mid),
    .o_live_event           (live_event),
    .o_live_ok              (live_ok),
    .o_blank                (report_blank),
    .o_interlaced           (report_interlaced),
    .o_stable               (report_stable)
);

line_store u_line_store (
    .i_vclk       (VClock),
    .i_pix_ce     (pix_ce),
    .i_pix_de     (pix_de),
    .i_pix_is_cb  (pix_is_cb),
    .i_pix_y      (pix_y),
    .i_pix_c      (pix_c),
    .i_src_line   (src_line),
    .o_line_done  (line_done),
    .o_done_slot  (),
    .o_done_line  (),
    .o_done_pairs (),
    .o_dropped_px (),
    .i_rclk       (clk),
    .i_a_slot     (store_a_slot),
    .i_a_pair     (store_a_pair),
    .o_a_data     (store_a_data),
    .i_b_slot     (store_b_slot),
    .i_b_pair     (store_b_pair),
    .o_b_data     (store_b_data)
);

// ============================================================ oscillator side
generate
    if (SIM) begin : g_simosc
        // a model of the oscillator: 25 MHz
        logic osc_model = 1'b0;
        always begin : oscillator
            #20 osc_model = ~osc_model;
        end
        assign osc = osc_model;
    end else begin : g_osc
        OSC u_osc (.OSCOUT(osc));
        defparam u_osc.FREQ_DIV = 10;     // 250 / 10 = 25 MHz (+-5 %)
        defparam u_osc.DEVICE = "GW1NR-9C";
    end
endgenerate

vclk_watchdog #(
    .GONE_CYCLES (VCLK_GONE_CYCLES)
) u_watchdog (
    .i_vclk      (VClock),
    .i_osc       (osc),
    .o_heartbeat (vclk_heartbeat),
    .o_alive     (vclk_alive),
    .o_gone      (vclk_gone)
);

key_button #(
    .DEBOUNCE_CYCLES (KEY_DEBOUNCE_CYCLES),
    .LONG_CYCLES     (KEY_LONG_CYCLES)
) u_key (
    .i_clk   (osc),
    .i_key   (KEY),
    .o_short (key_short),
    .o_long  (key_long)
);

backlight_pwm u_backlight (
    .i_clk   (osc),
    .i_level (backlight_level),
    .o_pwm   (LCD_PWM)
);

// ---- the GameCube controller: sniff the console's polls, optionally poll it ourselves
// (OSD Options > Controller); buttons become OSD events
sync_level u_menu_open_sync (
    .i_clk   (osc),
    .i_level (menu_open),
    .o_level (menu_open_osc)
);

sync_level u_ctrl_poll_sync (
    .i_clk   (osc),
    .i_level (ctrl_poll),
    .o_level (ctrl_poll_osc)
);

assign GC_DATA = gc_pad_low ? 1'b0 : 1'bz;       // open drain

gc_joybus #(
    .CONSOLE_GONE (GC_CONSOLE_GONE),
    .POLL_PERIOD  (GC_POLL_PERIOD)
) u_joybus (
    .i_clk     (osc),
    .i_pad     (GC_DATA),
    .o_pad_low (gc_pad_low),
    .i_poll_en (ctrl_poll_osc),
    .o_buttons (gc_buttons),
    .o_update  (gc_update),
    .o_polling ()
);

gc_events #(
    .HOLD         (GC_HOLD),
    .REPEAT_FIRST (GC_REPEAT_FIRST),
    .REPEAT       (GC_REPEAT),
    .STALE        (GC_STALE)
) u_gc_events (
    .i_clk          (osc),
    .i_buttons      (gc_buttons),
    .i_update       (gc_update),
    .i_menu_open    (menu_open_osc),
    .o_event        (gc_event),
    .o_event_toggle (gc_event_toggle)
);

// ---- the Status page's self-test
osd_selftest #(
    .WIN_LOG2 (SELFTEST_WIN_LOG2),
    .HB_MIN   (SELFTEST_HB_MIN),
    .HB_MAX   (SELFTEST_HB_MAX)
) u_selftest (
    .i_vclk       (VClock),
    .i_vdata      (capture_vdata),
    .i_csel       (capture_csel),
    .i_osc        (osc),
    .i_heartbeat  (vclk_heartbeat),
    .i_vclk_alive (vclk_alive),
    .o_tests      (selftest_results)
);

// ---- settings in user flash: read at power-up, before the PLL and the panel's init
// start; Save & Exit stores the menu's settings (not in the osddemo build)
settings_flash #(
    .SIM          (SIM),
    .ENABLE_WRITE (OSD_DEMO == 0)
) u_flash (
    .i_clk           (osc),
    .i_start         (flash_start),
    .o_ready         (flash_ready),
    .o_valid         (flash_valid),
    .o_settings      (stored_settings),
    .i_save          (flash_save),
    .i_save_settings (settings),
    .o_busy          ()
);

settings_boot u_boot (
    .i_clk         (osc),
    .o_flash_start (flash_start),
    .i_flash_ready (flash_ready),
    .i_flash_valid (flash_valid),
    .o_flash_save  (flash_save),
    .o_booted      (booted),
    .o_boot        (boot),
    .o_boot_load   (boot_load),
    .o_load_toggle (load_toggle),
    .i_save_toggle (save_toggle),
    .i_key_save    (key_save)
);

// ---- the panel type, the PLL reset, the clock source
panel_select #(
    .KEY_SAVE_DELAY (KEY_SAVE_DELAY)
) u_panel (
    .i_clk               (osc),
    .i_boot_load         (boot_load),
    .i_stored_panel800   (stored_settings.panel800),
    .i_stored_variant    (stored_settings.panel_variant),
    .i_key_short         (key_short),
    .i_key_long          (key_long),
    .i_menu_toggle       (panel_request_toggle),
    .i_menu_type         (panel_request_type),
    .i_source_pending    (source_pending),
    .i_quiet             (pins_quiet),
    .o_quiet_request     (quiet_request),
    .o_switch_go         (switch_go),
    .o_switch_needs_init (switch_needs_init),
    .o_source_go         (source_go),
    .o_panel800          (panel800),
    .o_variant           (panel_variant),
    .o_panel_type        (panel_type),
    .o_spi_type          (spi_type),
    .o_key_save          (key_save)
);

pll_reset_ctrl u_pll_reset (
    .i_clk               (osc),
    .i_vclk_alive        (vclk_alive),
    .i_booted            (booted),
    .i_boot              (boot),
    .i_spi_type          (spi_type),
    .i_switch_go         (switch_go),
    .i_switch_needs_init (switch_needs_init),
    .o_pll_reset         (pll_reset),
    .o_init_start        (init_start)
);

clock_source u_source (
    .i_clk            (osc),
    .i_vclk_alive     (vclk_alive),
    .i_booted         (booted),
    .i_pll_locked     (pll_locked),
    .i_pll_reset      (pll_reset),
    .i_switch_go      (switch_go),
    .i_source_go      (source_go),
    .i_spi_type       (spi_type),
    .i_init_done      (init_done),
    .o_use_osc        (use_osc),
    .o_force_switch   (force_switch),
    .o_source_pending (source_pending),
    .o_lcd_rst        (lcd_rst),
    .o_output_enable  (output_enable)
);

lcd_clock #(
    .SIM (SIM)
) u_clock (
    .i_vclk         (VClock),
    .i_osc          (osc),
    .i_panel800     (panel800),
    .i_pll_reset    (pll_reset),
    .i_use_osc      (use_osc),
    .i_force_switch (force_switch),
    .o_clk          (clk),
    .o_locked       (pll_locked)
);

// ---- the NV3052C's init (640x480 SPI panels): DE mode, with the vendor's own porch
// and gate-voltage values, read from the layout RAM. The raster still drives HSync and
// VSync; the panel places the picture by DE
lcd_spi_init #(
    .CLK_FREQ (25_000_000),
    .MS_DIV   (INIT_MS_DIV)
) u_panel_init (
    .i_clk      (osc),
    .i_start    (init_start),
    .i_madctl   (panel_variant.turned ? MADCTL_TURNED : MADCTL_VENDOR),
    .o_rom_addr (init_addr),
    .i_rom_data (init_data),
    .o_spi_res  (spi_res),
    .o_spi_cs   (spi_cs),
    .o_spi_clk  (spi_clk),
    .o_spi_di   (spi_di),
    .o_done     (init_done)
);

sync_level #(.STAGES(2)) u_led_sync (
    .i_clk   (osc),
    .i_level (showing),
    .o_level (led_showing)
);

// ============================================================ LCD side
// ---- state from the oscillator side; it changes rarely, the panel type only while the
// LCD side is held. The panel type starts as the default on this side too
sync_level #(
    .INIT (settings_pkg::DEFAULT_PANEL == settings_pkg::PANEL_800)
) u_panel800_sync (
    .i_clk   (clk),
    .i_level (panel800),
    .o_level (panel800_lcd)
);

sync_level #(.WIDTH(2), .STAGES(2), .INIT(settings_pkg::DEFAULT_PANEL)) u_panel_type_sync (
    .i_clk   (clk),
    .i_level (panel_type),
    .o_level (panel_type_lcd)
);

sync_level u_use_osc_sync (
    .i_clk   (clk),
    .i_level (use_osc),
    .o_level (use_osc_lcd)
);

sync_level u_vclk_gone_sync (
    .i_clk   (clk),
    .i_level (vclk_gone),
    .o_level (vclk_gone_lcd)
);

sync_level u_vclk_alive_sync (
    .i_clk   (clk),
    .i_level (vclk_alive),
    .o_level (vclk_alive_lcd)
);

sync_level #(.WIDTH(10), .STAGES(2)) u_selftest_sync (
    .i_clk   (clk),
    .i_level (selftest_results),
    .o_level (selftest_results_lcd)
);

// controller events: a code plus a toggle
sync_event #(.WIDTH(4)) u_gc_event_sync (
    .i_clk    (clk),
    .i_toggle (gc_event_toggle),
    .i_code   (gc_event),
    .o_code   (gc_event_lcd)
);

// ---- the picture
colour_ctl u_colour_ctl (
    .i_clk           (clk),
    .i_contrast      (contrast_level),
    .i_saturation    (saturation_level),
    .i_gamma         (gamma_level),
    .i_scan_level    (scan_level),
    .i_colour_temp   (colour_temp_level),
    .o_luma_bright   (luma_bright),
    .o_luma_dark     (luma_dark),
    .o_chroma_bright (chroma_bright),
    .o_chroma_dark   (chroma_dark),
    .o_gamma         (gamma_bend),
    .o_temp_red      (temp_red),
    .o_temp_green    (temp_green),
    .o_temp_blue     (temp_blue)
);

// the scaling choices: the menu's, and the build's "no interpolation" switch
assign scale[settings_pkg::SCALE_NEAREST]     = SCALE_CFG[settings_pkg::SCALE_NEAREST];
assign scale[settings_pkg::SCALE_NEAREST-1:0] = menu_scaling;

out_ctrl u_out_ctrl (
    .i_vclk                (VClock),
    .i_report_valid        (report_valid),
    .i_report_lines        (report_lines),
    .i_report_line_vclks   (report_line_vclks),
    .i_report_first_line   (report_first_line),
    .i_report_active       (report_active),
    .i_report_de_start     (report_de_start),
    .i_report_de_width     (report_de_width),
    .i_report_30khz        (report_30khz),
    .i_report_pal          (report_pal),
    .i_blank               (report_blank),
    .i_interlaced          (report_interlaced),
    .i_stable              (report_stable),
    .i_live_event          (live_event),
    .i_live_lines          (live_lines),
    .i_live_first_line     (live_first_line),
    .i_live_de_start       (live_de_start),
    .i_live_de_width       (live_de_width),
    .i_live_vs_mid         (live_vs_mid),
    .i_live_ok             (live_ok),
    .i_field_start         (field_start),
    .i_line_done           (line_done),
    .i_clk                 (clk),
    .i_panel800            (panel800_lcd),
    .i_scale               (scale),
    .i_scan_en             (scan_modes),
    .i_osc_mode            (use_osc_lcd),
    .o_hs_n                (hs_n),
    .o_vs_n                (vs_n),
    .o_front_porch         (front_porch),
    .o_scaler_go           (scaler_go),
    .o_scaler_kill         (scaler_kill),
    .o_scaler_black        (scaler_black),
    .o_scaler_top_in_b     (scaler_top_in_b),
    .o_scaler_slot_a       (scaler_slot_a),
    .o_scaler_slot_b       (scaler_slot_b),
    .o_scaler_weight       (scaler_weight),
    .o_scaler_hsharp       (scaler_hsharp),
    .o_scaler_nearest      (scaler_nearest),
    .o_scaler_dark         (scaler_dark),
    .o_scaler_pos0         (scaler_pos0),
    .o_scaler_step         (scaler_step),
    .o_scaler_src_width    (scaler_src_width),
    .o_out_width           (out_width),
    .o_locked              (),
    .o_showing             (showing),
    .o_frames              (),
    .o_underruns           (underruns),
    .o_early_starts        (),
    .o_status_valid        (status_valid),
    .o_status_pal          (status_pal),
    .o_status_30khz        (status_30khz),
    .o_status_interlaced   (status_interlaced),
    .o_status_cinematic    (status_cinematic),
    .o_status_lines        (status_lines),
    .o_status_prev_lines   (status_prev_lines),
    .o_status_line_vclks   (status_line_vclks),
    .o_status_active       (status_active),
    .o_status_de_width     (status_de_width),
    .o_status_shown_lines  (status_shown_lines),
    .o_status_margin_lines (status_margin_lines),
    .o_status_out_width    (status_out_width),
    .o_status_de_start     (status_de_start),
    .o_status_first_line   (status_first_line)
);

scaler u_scaler (
    .i_clk           (clk),
    .i_go            (scaler_go),
    .i_kill          (scaler_kill),
    .i_black         (scaler_black),
    .i_top_in_b      (scaler_top_in_b),
    .i_slot_a        (scaler_slot_a),
    .i_slot_b        (scaler_slot_b),
    .i_weight        (scaler_weight),
    .i_pos0          (scaler_pos0),
    .i_step          (scaler_step),
    .i_hsharp        (scaler_hsharp),
    .i_nearest       (scaler_nearest),
    .i_src_width     (scaler_src_width),
    .i_out_width     (out_width),
    .i_dark          (scaler_dark),
    .i_chroma_on     (chroma_on),
    .i_luma_bright   (luma_bright),
    .i_luma_dark     (luma_dark),
    .i_chroma_bright (chroma_bright),
    .i_chroma_dark   (chroma_dark),
    .i_gamma         (gamma_bend),
    .i_temp_red      (temp_red),
    .i_temp_green    (temp_green),
    .i_temp_blue     (temp_blue),
    .o_a_slot        (store_a_slot),
    .o_a_pair        (store_a_pair),
    .i_a_data        (store_a_data),
    .o_b_slot        (store_b_slot),
    .o_b_pair        (store_b_pair),
    .i_b_data        (store_b_data),
    .o_de            (de),
    .o_rgb           (rgb)
);

// where the scaler's picture is in the frame. The menu times itself by the frame's start;
// the pixel and line counts are for the test pattern and the probe, and synthesis leaves
// them out of a build that has neither
raster_position u_position (
    .i_clk         (clk),
    .i_vs_n        (vs_n),
    .i_de          (de),
    .o_x           (out_x),
    .o_y           (out_y),
    .o_frame_start (frame_start),
    .o_line_start  (line_start)
);

// the internal test pattern instead of the video (TESTPAT builds, diagnostic)
test_pattern u_test_pattern (
    .i_clk         (clk),
    .i_panel800    (panel800_lcd),
    .i_out_width   (out_width),
    .i_hs_n        (hs_n),
    .i_de          (de),
    .i_frame_start (frame_start),
    .i_x           (out_x),
    .i_y           (out_y),
    .o_rgb         (test_rgb)
);

assign picture_rgb = (TESTPAT != 0) ? test_rgb : rgb;

// ---- the OSD
osd_menu #(
    .DEMO          (OSD_DEMO),
    .SCALE_DEFAULT (SCALE_CFG)
) u_menu (
    .i_clk            (clk),
    .i_panel_type     (panel_type_lcd),
    .i_frame          (frame_start),
    .i_idle_start     (osd_idle_start),
    .i_showing        (showing),
    .i_event          (gc_event_lcd),
    .i_auto_status    (vclk_gone_lcd),
    .o_demo_addr      (demo_addr),
    .i_demo_data      (glyph_data),
    .o_menu_open      (menu_open),
    .o_page           (menu_page),
    .o_row            (menu_row),
    .o_grid           (menu_grid),
    .o_grid_cell      (menu_grid_cell),
    .o_confirm        (menu_confirm),
    .o_overlay_on     (overlay_on),
    .o_setting_values (setting_values),
    .o_scan_modes     (scan_modes),
    .o_scaling        (menu_scaling),
    .o_panel_toggle   (panel_request_toggle),
    .o_panel_req      (panel_request_type),
    .o_bright         (backlight_level),
    .o_chroma_on      (chroma_on),
    .o_contrast       (contrast_level),
    .o_saturation     (saturation_level),
    .o_gamma          (gamma_level),
    .o_scan_level     (scan_level),
    .o_colour_temp    (colour_temp_level),
    .o_ctrl_poll      (ctrl_poll),
    .o_save_req       (menu_save),
    .o_settings       (settings),
    .i_stored         (stored_settings),
    .i_load_toggle    (load_toggle)
);

// Save & Exit into the oscillator domain, as a toggle
toggle_on_pulse u_save_toggle (
    .i_clk    (clk),
    .i_pulse  (menu_save),
    .o_toggle (save_toggle)
);

osd_status u_status (
    .i_clk                 (clk),
    .i_go                  (osd_idle_start),
    .i_showing             (showing),
    .i_vclk_ok             (vclk_alive_lcd),
    .i_status_valid        (status_valid),
    .i_status_pal          (status_pal),
    .i_status_30khz        (status_30khz),
    .i_status_interlaced   (status_interlaced),
    .i_status_cinematic    (status_cinematic),
    .i_status_lines        (status_lines),
    .i_status_prev_lines   (status_prev_lines),
    .i_status_line_vclks   (status_line_vclks),
    .i_status_active       (status_active),
    .i_status_de_width     (status_de_width),
    .i_status_shown_lines  (status_shown_lines),
    .i_status_margin_lines (status_margin_lines),
    .i_status_out_width    (status_out_width),
    .i_status_de_start     (status_de_start),
    .i_status_first_line   (status_first_line),
    .o_layout_addr         (status_layout_addr),
    .i_layout_data         (layout_data),
    .o_layout_we           (status_layout_we),
    .o_layout_waddr        (status_layout_waddr),
    .o_layout_wdata        (status_layout_wdata)
);

osd_render #(
    .DEMO (OSD_DEMO)
) u_osd (
    .i_clk            (clk),
    .i_panel800       (panel800_lcd),
    .i_hs_n           (hs_n),
    .i_vs_n           (vs_n),
    .i_de             (de),
    .i_rgb            (picture_rgb),
    .o_hs_n           (osd_hs_n),
    .o_vs_n           (osd_vs_n),
    .o_de             (osd_de),
    .o_rgb            (osd_rgb),
    .i_menu_open      (menu_open),
    .i_page           (menu_page),
    .i_row            (menu_row),
    .i_grid           (menu_grid),
    .i_grid_cell      (menu_grid_cell),
    .i_confirm        (menu_confirm),
    .i_overlay_on     (overlay_on),
    .i_setting_values (setting_values),
    .i_scan_modes     (scan_modes),
    .i_tests          (selftest_results_lcd),
    .o_idle_start     (osd_idle_start),
    .i_status_addr    (status_layout_addr),
    .o_layout_data    (layout_data),
    .i_status_we      (status_layout_we),
    .i_status_waddr   (status_layout_waddr),
    .i_status_wdata   (status_layout_wdata),
    .i_demo_addr      (demo_addr),
    .o_glyph_data     (glyph_data),
    .i_init_clk       (osc),
    .i_init_addr      (init_addr),
    .o_init_data      (init_data),
    .o_overrun        (osd_overrun)
);

// ---- the pins
lcd_pins #(
    .SIM (SIM)
) u_pins (
    .i_clk           (clk),
    .i_rst           (lcd_rst),
    .i_enable        (output_enable),
    .i_quiet_request (quiet_request),
    .i_dot_invert    (panel800_lcd && (DOT_INV_800 != 0)),
    .o_enabled       (pins_enabled),
    .o_quiet         (pins_quiet),
    .i_frame_vs_n    (vs_n),
    .i_front_porch   (front_porch),
    .i_hs_n          (osd_hs_n),
    .i_vs_n          (osd_vs_n),
    .i_de            (osd_de),
    .i_rgb           (osd_rgb),
    .o_lcd_hs        (LCD_HS),
    .o_lcd_vs        (LCD_VS),
    .o_lcd_de        (LCD_DE),
    .o_lcd_dotclk    (LCD_DOTCLK),
    .o_lcd_r         (LCD_R),
    .o_lcd_g         (LCD_G),
    .o_lcd_b         (LCD_B)
);

assign RAN_LED = vclk_alive;
assign LED_75  = led_showing;
assign LED_76  = panel800;

// ============================================================ probe registers (diagnostic)
// for the GAO probe build (PROBE = 1); they stay 0 otherwise
// clk_lcd: output line 240 of a shown frame, with its scaler parameters
logic        dbg_trig  /* synthesis syn_keep=1 */ = 1'b0;
logic        dbg_de    /* synthesis syn_keep=1 */ = 1'b0;
logic [23:0] dbg_rgb   /* synthesis syn_keep=1 */ = 24'd0;
logic [27:0] dbg_pos0  /* synthesis syn_keep=1 */ = 28'd0;
logic [17:0] dbg_step  /* synthesis syn_keep=1 */ = 18'd0;
logic [10:0] dbg_xlim  /* synthesis syn_keep=1 */ = 11'd0;
logic [4:0]  dbg_wv    /* synthesis syn_keep=1 */ = 5'd0;
logic        dbg_black /* synthesis syn_keep=1 */ = 1'b0;
always_ff @(posedge clk) begin : probe_lcd
    if (PROBE != 0) begin
        dbg_trig <= line_start && (out_y == 10'd240) && showing;
        dbg_de   <= de;
        dbg_rgb  <= rgb;
        if (scaler_go) begin
            dbg_pos0  <= scaler_pos0;
            dbg_step  <= scaler_step;
            dbg_xlim  <= scaler_src_width;
            dbg_wv    <= scaler_weight;
            dbg_black <= scaler_black;
        end
    end
end
// VClock: the decoded pixels of input active line 240
logic       dbg_vtrig /* synthesis syn_keep=1 */ = 1'b0;
logic       dbg_vce   /* synthesis syn_keep=1 */ = 1'b0;
logic       dbg_vde   /* synthesis syn_keep=1 */ = 1'b0;
logic       dbg_vcb   /* synthesis syn_keep=1 */ = 1'b0;
logic [7:0] dbg_vy    /* synthesis syn_keep=1 */ = 8'd0;
logic [7:0] dbg_vc    /* synthesis syn_keep=1 */ = 8'd0;
logic       vde_q = 1'b0;
always_ff @(posedge VClock) begin : probe_vclk
    if (PROBE != 0) begin
        if (pix_ce) begin
            vde_q <= pix_de;
        end
        dbg_vtrig <= pix_ce && pix_de && !vde_q && (src_line == 10'd240);
        dbg_vce   <= pix_ce;
        dbg_vde   <= pix_de;
        dbg_vcb   <= pix_is_cb;
        dbg_vy    <= pix_y;
        dbg_vc    <= pix_c;
    end
end

endmodule
