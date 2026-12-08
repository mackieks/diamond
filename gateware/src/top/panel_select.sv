// -----------------------------------------------------------------------------
// panel_select: holds the panel type and carries out requests to change it
//
// clock: i_clk is the 25 MHz oscillator. The menu's request and the LCD side's "quiet"
// come from clk_lcd
//
// the panel types are settings_pkg's. The type is kept the way the settings store it:
// whether it's the 800x480 panel, and for the 640x480 raster which of its three types
//
// how it works:
//   1. at power-up the type is the default (settings_pkg::DEFAULT_PANEL), until the
//      stored settings arrive (i_boot_load). A fresh flash has none, so it stays
//   2. a request arrives from KEY or from the menu's Panel row. A short KEY press only
//      ever picks a type without SPI init (800x480 <-> 640x480 no SPI); held, it picks
//      640x480 SPI
//   3. the switch waits until the LCD side has gone quiet in a front porch (so the
//      frame in progress ends complete), or for QUIET_TIMEOUT if no raster is running.
//      The clock source's switch back to the PLL (i_source_pending) uses the same wait
//   4. o_switch_go pulses: the type changes here, and the PLL and panel init restart
//      elsewhere
//   5. a switch from KEY is stored KEY_SAVE_DELAY later; by then clk_lcd runs again and
//      the menu's settings vector carries the new type
// -----------------------------------------------------------------------------

module panel_select #(
    parameter integer QUIET_TIMEOUT  = 2_097_151,      // 84 ms
    parameter integer KEY_SAVE_DELAY = 1_250_000       // 50 ms
)(
    input  wire       i_clk,

    // power-up: the stored type
    input  wire       i_boot_load,
    input  wire       i_stored_panel800,
    input  wire settings_pkg::panel_variant_t i_stored_variant,

    // requests
    input  wire       i_key_short,
    input  wire       i_key_long,
    input  wire       i_menu_toggle,          // flips per request (clk_lcd)
    input  wire [1:0] i_menu_type,            // the type asked for, stable from the flip on

    // the wait for a quiet LCD side
    input  wire       i_source_pending,       // the clock source also wants quiet
    input  wire       i_quiet,                // the LCD side has gone quiet (clk_lcd)
    output wire       o_quiet_request,
    output wire       o_switch_go,            // one clock: the panel type changes
    output wire       o_switch_needs_init,    // ... to a type that needs its SPI init
    output wire       o_source_go,            // one clock: the clock source may switch

    // the panel type
    output wire       o_panel800,
    output wire settings_pkg::panel_variant_t o_variant,       // which 640x480 type
    output wire settings_pkg::panel_type_t    o_panel_type,
    output wire       o_spi_type,             // it takes an SPI init

    output wire       o_key_save              // one clock: store the type KEY picked
);

localparam integer QUIET_BITS = $clog2(QUIET_TIMEOUT + 1);
localparam integer SAVE_BITS  = $clog2(KEY_SAVE_DELAY + 1);

// ---- the panel type, which starts as the default
logic panel800_r = (settings_pkg::DEFAULT_PANEL == settings_pkg::PANEL_800);
logic turned_r   = (settings_pkg::DEFAULT_PANEL == settings_pkg::PANEL_640_TURNED);
logic no_spi_r   = (settings_pkg::DEFAULT_PANEL == settings_pkg::PANEL_640_NO_SPI);

// ---- a pending switch
logic                      switch_pending  = 1'b0;
settings_pkg::panel_type_t switch_target   = settings_pkg::PANEL_800;
logic [QUIET_BITS-1:0]     quiet_wait      = '0;      // time waited for the LCD side
logic                      key_save_wanted = 1'b0;    // the pending switch came from KEY
logic [SAVE_BITS-1:0]      key_save_timer  = '0;
logic                      key_save_r      = 1'b0;

// ---- from clk_lcd
wire       quiet;
wire       menu_request;
wire [1:0] menu_type;

sync_level u_quiet_sync (
    .i_clk   (i_clk),
    .i_level (i_quiet),
    .o_level (quiet)
);

sync_toggle u_panel_request_sync (
    .i_clk    (i_clk),
    .i_toggle (i_menu_toggle),
    .o_pulse  (menu_request)
);

// the type is stable from the toggle on: two stages here against the toggle's three
sync_level #(.WIDTH(2), .STAGES(2), .INIT(settings_pkg::DEFAULT_PANEL)) u_panel_request_type_sync (
    .i_clk   (i_clk),
    .i_level (i_menu_type),
    .o_level (menu_type)
);

settings_pkg::panel_type_t panel_type;
always_comb begin : type_of_panel
    if (panel800_r) begin
        panel_type = settings_pkg::PANEL_800;
    end else if (no_spi_r) begin
        panel_type = settings_pkg::PANEL_640_NO_SPI;
    end else if (turned_r) begin
        panel_type = settings_pkg::PANEL_640_TURNED;
    end else begin
        panel_type = settings_pkg::PANEL_640_SPI;
    end
end

// the wait for quiet
wire quiet_request = switch_pending || i_source_pending;
wire quiet_done    = quiet_request && (quiet || (quiet_wait == QUIET_TIMEOUT));
wire switch_go     = switch_pending && quiet_done;
wire source_go     = i_source_pending && !switch_pending && quiet_done;

always_ff @(posedge i_clk) begin : panel_type_register
    if (i_boot_load) begin
        panel800_r <= i_stored_panel800;
        // a 640x480 type only counts on a 640x480 panel; turned and without SPI at
        // once isn't a type
        if (i_stored_panel800 || (i_stored_variant.turned && i_stored_variant.no_spi)) begin
            turned_r <= 1'b0;
            no_spi_r <= 1'b0;
        end else begin
            turned_r <= i_stored_variant.turned;
            no_spi_r <= i_stored_variant.no_spi;
        end
    end
    // a switch, which wins over the stored type if both come in one clock
    if (switch_go) begin
        panel800_r <= (switch_target == settings_pkg::PANEL_800);
        no_spi_r   <= (switch_target == settings_pkg::PANEL_640_NO_SPI);
        turned_r   <= (switch_target == settings_pkg::PANEL_640_TURNED);
    end
end

// requests for a switch. If two come in the same clock the later one below wins: a
// long press over a short one, the menu over KEY. The switch itself ends the request
always_ff @(posedge i_clk) begin : switch_request
    if (i_key_short && !switch_pending) begin
        // a short press swaps between the two types that never get an SPI init
        switch_pending  <= 1'b1;
        key_save_wanted <= 1'b1;
        if (panel_type == settings_pkg::PANEL_640_NO_SPI) begin
            switch_target <= settings_pkg::PANEL_800;
        end else begin
            switch_target <= settings_pkg::PANEL_640_NO_SPI;
        end
    end
    if (i_key_long && !switch_pending) begin
        switch_pending  <= 1'b1;
        switch_target   <= settings_pkg::PANEL_640_SPI;
        key_save_wanted <= 1'b1;
    end
    if (menu_request) begin
        switch_pending <= 1'b1;
        switch_target  <= settings_pkg::panel_type_t'(menu_type);
    end
    if (switch_go) begin
        switch_pending <= 1'b0;
        if (key_save_wanted) begin
            key_save_wanted <= 1'b0;
        end
    end
end

// a switch from KEY is stored KEY_SAVE_DELAY after it happens
always_ff @(posedge i_clk) begin : key_save_delay
    key_save_r <= 1'b0;
    if (switch_go && key_save_wanted) begin
        key_save_timer <= 1'b1;
    end else if (key_save_timer != 0) begin
        if (key_save_timer == KEY_SAVE_DELAY) begin
            key_save_timer <= '0;
            key_save_r     <= 1'b1;
        end else begin
            key_save_timer <= key_save_timer + 1'b1;
        end
    end
end

// how long we've waited for the LCD side to go quiet
always_ff @(posedge i_clk) begin : quiet_timer
    if (quiet_request) begin
        quiet_wait <= quiet_wait + 1'b1;
    end else begin
        quiet_wait <= '0;
    end
end

assign o_quiet_request     = quiet_request;            // combinational
assign o_switch_go         = switch_go;                // combinational
assign o_switch_needs_init = (switch_target == settings_pkg::PANEL_640_SPI) ||
                             (switch_target == settings_pkg::PANEL_640_TURNED);
assign o_source_go         = source_go;                // combinational
assign o_panel800          = panel800_r;
assign o_variant.turned    = turned_r;
assign o_variant.no_spi    = no_spi_r;
assign o_panel_type        = panel_type;               // combinational, from the three registers
assign o_spi_type          = !panel800_r && !no_spi_r;
assign o_key_save          = key_save_r;

endmodule
