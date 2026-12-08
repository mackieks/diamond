// -----------------------------------------------------------------------------
// osd_menu: the OSD's menu engine: where the cursor is, what an event does there, and
// the menu's timers. The settings themselves are in
// osd_settings, which is instanced here
//
// clock: i_clk is clk_lcd. i_load_toggle may come from any domain
//
// how it works:
//   1. events (one clock, EVENT_* in osd_defs.vh) come from the GameCube controller
//      (i_event)
//   2. the menu's structure (each page's rows: type, setting, target) is in the
//      generated osd_defs.vh (row_type_at, page_last_row, parent_row ...)
//   3. settings take effect at once. Save & Exit raises o_save_req for settings_flash;
//      CLOSE (the controller chord) and the timeout close without saving. The page,
//      row and grid cell are remembered across closing, but not saved
//   4. the Panel row: LEFT / RIGHT only browse, and A asks for a switch to the browsed
//      type (o_panel_req, o_panel_toggle into the oscillator domain). Leaving the row
//      drops the browsed value, so scrolling past an SPI type never sends the panel an
//      init (the 4" panel breaks on any SPI init). Reset to Defaults keeps the panel
//      type (settings_pkg has the types)
//   5. timers count frames: the menu's timeout, the brightness overlay (2 s each time
//      the menu opens or the brightness changes)
// -----------------------------------------------------------------------------

module osd_menu (
    input  wire        i_clk,

    // state from the rest of the design
    input  wire [1:0]  i_panel_type,        // the panel in use (settings_pkg::panel_type_t)
    input  wire        i_frame,             // one clock per output frame (VSync)
    input  wire [3:0]  i_event,             // from the controller
    input  wire        i_auto_status,       // no VClock for 10 s: open on Status, without a timeout

    // to the renderer
    output wire        o_menu_open,
    output wire [2:0]  o_page,
    output wire [2:0]  o_row,
    output wire        o_grid,              // the cursor is on the scan-mode grid (follows o_row)
    output wire [2:0]  o_grid_cell,
    output wire        o_confirm,           // Reset to Defaults asks for confirmation
    output wire        o_overlay_on,        // the brightness overlay
    output wire [63:0] o_setting_values,    // the display value of setting s at [4 s +: 4]
    output wire [5:0]  o_scan_modes,

    // settings
    output wire [settings_pkg::SCALE_BITS-2:0] o_scaling,   // the six scaling choices (SCALE_*)
    output wire        o_panel_toggle,      // flips once per requested panel switch
    output wire [1:0]  o_panel_req,         // the panel type asked for (stable at the toggle)
    output wire [3:0]  o_bright,            // levels are 0 .. 10
    output wire        o_chroma_on,
    output wire [3:0]  o_contrast,
    output wire [3:0]  o_saturation,
    output wire [3:0]  o_gamma,
    output wire [3:0]  o_scan_level,
    output wire [3:0]  o_colour_temp,
    output wire        o_ctrl_poll,         // the Controller setting is Sniff + Poll

    // the stored settings (settings_flash)
    output wire        o_save_req,          // one clock
    output wire settings_pkg::settings_t o_settings,
    input  wire settings_pkg::settings_t i_stored,      // stable
    input  wire        i_load_toggle        // flips when i_stored is to be applied
);

`include "osd_defs.vh"

// ============================================================ constants
// ---- timing, in frames
localparam integer FRAMES_PER_SECOND = 60;
localparam [7:0]   OVERLAY_FRAMES    = 2 * FRAMES_PER_SECOND;
localparam [11:0]  FRAMES_10S        = 10 * FRAMES_PER_SECOND;
localparam [11:0]  FRAMES_30S        = 30 * FRAMES_PER_SECOND;
localparam [11:0]  FRAMES_60S        = 60 * FRAMES_PER_SECOND;
localparam [11:0]  IDLE_MAX          = 12'd4095;    // the idle counter stops here
// ---- the OSD Timeout setting's values
localparam [1:0] TIMEOUT_OFF = 2'd0;
localparam [1:0] TIMEOUT_10S = 2'd1;
localparam [1:0] TIMEOUT_30S = 2'd2;
// ---- the scan-mode grid has three rows of two cells
localparam [1:0]   GRID_LAST_ROW = 2'd2;

// ============================================================ declarations
// ---- the settings (osd_settings)
wire        load_now;           // one clock: take i_stored
wire [63:0] settings_values;    // each setting's value by its number
wire [1:0]  osd_timeout;

// ---- the Panel row
logic [1:0] panel_browsed  = settings_pkg::DEFAULT_PANEL;    // the browsed type
logic       panel_browsing = 1'b0;                           // ... and it's being browsed
logic [1:0] panel_req      = settings_pkg::DEFAULT_PANEL;
logic       panel_toggle   = 1'b0;

// ---- navigation
logic       menu_open = 1'b0;
logic [2:0] page      = 3'd0;
logic [2:0] row       = 3'd0;
logic [1:0] grid_row  = 2'd0;    // the grid cell: row 0 .. 2, column 0 .. 1
logic       grid_col  = 1'b0;
logic       confirm   = 1'b0;
// the cursor's row and its neighbours in the generated tables (row_lookup)
logic [2:0] row_type    = 3'd0;
logic [2:0] type_above  = 3'd0;
logic [2:0] type_below  = 3'd0;
logic [3:0] row_setting = 4'd0;
logic [2:0] row_target  = 3'd0;
logic       save_req    = 1'b0;

// ---- timers
logic [11:0] idle_frames    = 12'd0;    // frames since the last event
logic [7:0]  overlay_frames = 8'd0;
logic        auto_q         = 1'b0;
logic        menu_open_q    = 1'b0;

// ============================================================ the panel type
wire panel800 = (i_panel_type == settings_pkg::PANEL_800);
// which 640x480 type, as the settings store it
wire settings_pkg::panel_variant_t panel_variant;
assign panel_variant.turned = (i_panel_type == settings_pkg::PANEL_640_TURNED);
assign panel_variant.no_spi = (i_panel_type == settings_pkg::PANEL_640_NO_SPI);

// ============================================================ setting values
// the value of each setting, by its number (SET_*). The Panel row's is the type being
// browsed, or else the panel in use
wire [3:0] raw_value [0:15];
// what the menu shows for it: the horizontal modes show the current panel's names,
// which are two further on in the 800 panel's case
localparam [3:0] NAMES_800_OFFSET = 4'd2;

genvar gs;
generate
    for (gs = 0; gs < 16; gs = gs + 1) begin : g_values
        if (gs == SET_PANEL) begin : g_panel
            assign raw_value[gs] = panel_browsing ? panel_browsed : i_panel_type;
        end else begin : g_setting
            assign raw_value[gs] = settings_values[4 * gs +: 4];
        end
        if (gs == SET_NTSC_H || gs == SET_PAL_H) begin : g_horizontal
            assign o_setting_values[4 * gs +: 4] = panel800 ? raw_value[gs] + NAMES_800_OFFSET
                                                            : raw_value[gs];
        end else begin : g_other
            assign o_setting_values[4 * gs +: 4] = raw_value[gs];
        end
    end
endgenerate

// ============================================================ the cursor's row
wire [2:0] grid_cell = {grid_row, grid_col};        // row x 2 + column

wire [2:0] last_row  = page_last_row(page);
wire [2:0] row_above = (row == 3'd0) ? last_row : row - 3'd1;
wire [2:0] row_below = (row == last_row) ? 3'd0 : row + 3'd1;

// what the cursor's row is, and the rows above and below it, from the generated tables.
// Registered: everything an event does starts from these (and the renderer's cursor,
// through o_grid), and with the lookup in front those were the panel clock's longest
// paths. They follow page and row by one clock. Page and row only change on an event,
// or when the Status page opens by itself after 10 s without VClock, and the next event
// is milliseconds later (the controller)
always_ff @(posedge i_clk) begin : row_lookup
    row_type    <= row_type_at(page, row);
    row_setting <= row_setting_at(page, row);
    row_target  <= row_target_at(page, row);
    type_above  <= row_type_at(page, row_above);
    type_below  <= row_type_at(page, row_below);
end

// ============================================================ events
wire in_confirm = menu_open && confirm;    // Reset to Defaults: A resets, B cancels
wire in_menu    = menu_open && !confirm;
// Back: B anywhere, or A on a Back row; on Main there's nowhere to go back to
wire back_asked = (i_event == EVENT_B) || (i_event == EVENT_A && row_type == ROW_BACK);
wire go_back    = in_menu && back_asked && (page != PAGE_MAIN);
wire auto_rise  = i_auto_status && !auto_q;

// changing the value on the cursor's row: LEFT / RIGHT on an enum (wraps) or a bar
// (stops at its ends), A on an enum (steps forward; on the Panel row A applies instead)
wire [3:0] row_value = raw_value[row_setting];
wire [3:0] row_max   = setting_max(row_setting);
wire       on_enum   = in_menu && (row_type == ROW_ENUM);
wire       on_bar    = in_menu && (row_type == ROW_BAR);
wire       enum_up   = on_enum && ((i_event == EVENT_RIGHT) ||
                                   (i_event == EVENT_A && row_setting != SET_PANEL));
wire enum_down = on_enum && (i_event == EVENT_LEFT);
wire bar_up    = on_bar && (i_event == EVENT_RIGHT);
wire bar_down  = on_bar && (i_event == EVENT_LEFT);
wire edit_en   = enum_up || enum_down || bar_up || bar_down;
// the new value: an enum wraps round, a bar stops at its ends
wire [3:0] wrapped_up   = (row_value == row_max) ? 4'd0 : row_value + 4'd1;
wire [3:0] wrapped_down = (row_value == 4'd0) ? row_max : row_value - 4'd1;
wire [3:0] stopped_up   = (row_value >= row_max) ? row_max : row_value + 4'd1;
wire [3:0] stopped_down = (row_value == 4'd0) ? 4'd0 : row_value - 4'd1;
wire [3:0] enum_value   = enum_up ? wrapped_up : wrapped_down;
wire [3:0] bar_value    = bar_up ? stopped_up : stopped_down;
wire [3:0] new_value    = on_enum ? enum_value : bar_value;    // while edit_en

// the brightness changed: by the controller chord, or on its row
wire bright_changed = (i_event == EVENT_BRIGHT_UP) || (i_event == EVENT_BRIGHT_DN) ||
                      (edit_en && row_setting == SET_BRIGHT);

// the menu's timeout
logic [11:0] timeout_limit;
always_comb begin : timeout_of_setting
    case (osd_timeout)
        TIMEOUT_10S: timeout_limit = FRAMES_10S;
        TIMEOUT_30S: timeout_limit = FRAMES_30S;
        default:     timeout_limit = FRAMES_60S;        // 60 s (and Off, which never times out)
    endcase
end
wire timed_out = i_frame && menu_open && (osd_timeout != TIMEOUT_OFF) &&
                 (idle_frames >= timeout_limit) && !i_auto_status;

// ============================================================ the settings
sync_toggle u_load_sync (
    .i_clk    (i_clk),
    .i_toggle (i_load_toggle),
    .o_pulse  (load_now)
);

osd_settings u_settings (
    .i_clk             (i_clk),
    .i_panel800        (panel800),
    .i_panel_variant   (panel_variant),
    .i_backlight_up    (i_event == EVENT_BRIGHT_UP),
    .i_backlight_down  (i_event == EVENT_BRIGHT_DN),
    .i_reset           (in_confirm && i_event == EVENT_A),
    .i_edit            (edit_en),
    .i_edit_setting    (row_setting),
    .i_edit_value      (new_value),
    .i_mode_toggle     (in_menu && i_event == EVENT_A && row_type == ROW_GRID),
    .i_mode_cell       (grid_cell),
    .i_load            (load_now),
    .i_stored          (i_stored),
    .o_settings        (o_settings),
    .o_values          (settings_values),
    .o_scaling         (o_scaling),
    .o_backlight       (o_bright),
    .o_chroma_soft     (o_chroma_on),
    .o_osd_timeout     (osd_timeout),
    .o_contrast        (o_contrast),
    .o_saturation      (o_saturation),
    .o_gamma           (o_gamma),
    .o_scanline_level  (o_scan_level),
    .o_scanline_modes  (o_scan_modes),
    .o_colour_temp     (o_colour_temp),
    .o_controller_poll (o_ctrl_poll)
);

// ============================================================ the Panel row
// browse with LEFT / RIGHT, apply with A. Browsing ends with A, or when the cursor
// leaves the row or the menu closes, which drops the browsed type
wire on_panel_row = menu_open && (row_type == ROW_ENUM) && (row_setting == SET_PANEL);
wire panel_browse = edit_en && (row_setting == SET_PANEL);
wire panel_apply  = in_menu && (i_event == EVENT_A) && on_panel_row;

always_ff @(posedge i_clk) begin : panel_choice
    if (panel_browse) begin
        panel_browsed <= new_value[1:0];
    end
    if (panel_apply && panel_browsing && panel_browsed != i_panel_type) begin
        panel_req    <= panel_browsed;
        panel_toggle <= ~panel_toggle;
    end

    if (!on_panel_row || panel_apply) begin
        panel_browsing <= 1'b0;
    end else if (panel_browse) begin
        panel_browsing <= 1'b1;
    end
end

// ============================================================ navigation
// A on the Save row asks the flash to save (one clock)
always_ff @(posedge i_clk) begin : save_request
    save_req <= in_menu && (i_event == EVENT_A) && (row_type == ROW_SAVE);
end

// where the cursor is. 10 s without VClock comes first; below it, each step can undo the
// one before it in the same clock: the timeout, the controller's open and close, then
// what the event does on the page
always_ff @(posedge i_clk) begin : navigation
    // 10 s without VClock (at power-on or later): the menu opens on Status, whatever
    // else happens in this clock. When VClock is back it stays open and the normal
    // timeout starts
    if (auto_rise) begin
        menu_open <= 1'b1;
        page      <= PAGE_STATUS;
        row       <= 3'd0;
        confirm   <= 1'b0;
    end else begin
        if (timed_out) begin
            menu_open <= 1'b0;
            confirm   <= 1'b0;
        end

        // open and close (the controller chord)
        if (i_event == EVENT_OPEN) begin
            menu_open <= 1'b1;
        end
        if (i_event == EVENT_CLOSE) begin
            menu_open <= 1'b0;
            confirm   <= 1'b0;
        end

        if (in_confirm) begin
            if (i_event == EVENT_A || i_event == EVENT_B) begin
                confirm <= 1'b0;
            end
        end else if (in_menu) begin
            case (i_event)
                EVENT_UP: begin
                    if (row_type == ROW_GRID && grid_row != 2'd0) begin
                        grid_row <= grid_row - 2'd1;
                    end else begin
                        row <= row_above;
                        if (type_above == ROW_GRID) begin
                            grid_row <= GRID_LAST_ROW;      // entering the grid from below
                        end
                    end
                end
                EVENT_DOWN: begin
                    if (row_type == ROW_GRID && grid_row != GRID_LAST_ROW) begin
                        grid_row <= grid_row + 2'd1;
                    end else begin
                        row <= row_below;
                        if (type_below == ROW_GRID) begin
                            grid_row <= 2'd0;               // from above
                        end
                    end
                end
                EVENT_LEFT, EVENT_RIGHT: begin
                    if (row_type == ROW_GRID) begin
                        grid_col <= (i_event == EVENT_RIGHT);
                    end
                end
                EVENT_A: begin
                    case (row_type)
                        ROW_SUB: begin
                            page <= row_target;
                            row  <= 3'd0;
                        end
                        ROW_SAVE: begin
                            menu_open <= 1'b0;
                        end
                        ROW_RESET: begin
                            confirm <= 1'b1;
                        end
                        default: begin
                            // A changes a value (above), or does nothing on this row
                        end
                    endcase
                end
                default: begin
                    // B is go_back, below; the other events don't move the cursor
                end
            endcase
            // Back, or B: up to the parent row (on Main, nothing)
            if (go_back) begin
                page <= PARENT_PAGE;
                row  <= parent_row(page);
            end
        end
    end
end

// ============================================================ timers (frames)
// the idle time counts frames while the menu is open and stops at IDLE_MAX; an event,
// or VClock coming back, starts it again, whatever the frame count did in that clock
always_ff @(posedge i_clk) begin : timers
    auto_q      <= i_auto_status;
    menu_open_q <= menu_open;

    if (i_frame) begin
        if (overlay_frames != 8'd0) begin
            overlay_frames <= overlay_frames - 8'd1;
        end
        if (menu_open && idle_frames != IDLE_MAX && !i_auto_status) begin
            idle_frames <= idle_frames + 12'd1;
        end
    end
    if (i_event != EVENT_NONE) begin
        idle_frames <= 12'd0;
    end
    if (!i_auto_status && auto_q) begin
        idle_frames <= 12'd0;
    end

    // the brightness overlay: 2 s after a brightness change, and each time the menu
    // opens (this wins over the countdown above)
    if (bright_changed || (menu_open && !menu_open_q)) begin
        overlay_frames <= OVERLAY_FRAMES;
    end
end

// ============================================================ outputs
assign o_menu_open    = menu_open;
assign o_page         = page;
assign o_row          = row;
assign o_grid         = menu_open && (row_type == ROW_GRID);    // combinational
assign o_grid_cell    = grid_cell;
assign o_confirm      = confirm;
assign o_overlay_on   = (overlay_frames != 8'd0);               // combinational
assign o_panel_toggle = panel_toggle;
assign o_panel_req    = panel_req;
assign o_save_req     = save_req;

endmodule
