// -----------------------------------------------------------------------------
// osd_settings: holds the OSD's settings, and changes them when the menu says so
//
// clock: i_clk is clk_lcd
//
// how it works: one register per setting, named as in settings_pkg::settings_t. Each
// clock the changes below are applied in this order, a later one winning over an
// earlier one on the same setting:
//   1. the stored settings arrive (i_load, once after power-up)
//   2. the controller's brightness chord, menu open or not
//   3. Reset to Defaults. The panel type is hardware, not a preference, so it isn't
//      among the settings here
//   4. the menu's cursor row takes a new value (i_edit), or a scanline mode flips
// A setting takes effect at once; Save & Exit stores o_settings
// -----------------------------------------------------------------------------

module osd_settings #(
    // the scaling choices a fresh flash has, one bit each (settings_pkg::SCALE_*):
    // settings_pkg's defaults, unless the build variant changes one
    parameter [settings_pkg::SCALE_BITS-1:0] SCALE_DEFAULT = settings_pkg::DEFAULT_SCALING
)(
    input  wire        i_clk,

    // the panel in use: stored with the settings, but chosen elsewhere (panel_select)
    input  wire        i_panel800,
    input  wire [1:0]  i_panel_variant,     // which 640x480 type

    // the changes, each for one clock (osd_menu)
    input  wire        i_backlight_up,
    input  wire        i_backlight_down,
    input  wire        i_reset,
    input  wire        i_edit,              // setting i_edit_setting takes i_edit_value
    input  wire [3:0]  i_edit_setting,      // its number (SET_* in osd_defs.vh)
    input  wire [3:0]  i_edit_value,
    input  wire        i_mode_toggle,       // scanline mode i_mode_cell flips
    input  wire [2:0]  i_mode_cell,

    // the stored settings (settings_flash)
    input  wire        i_load,              // one clock: take i_stored
    input  wire settings_pkg::settings_t i_stored,
    output wire settings_pkg::settings_t o_settings,

    // every setting's value by its number: setting s at [4 s +: 4]. The Panel row's
    // isn't here (osd_menu has it)
    output wire [63:0] o_values,

    // to the design
    output wire [settings_pkg::SCALE_BITS-2:0] o_scaling,   // the six scaling choices
    output wire [3:0]  o_backlight,         // levels are 0 .. 10
    output wire        o_chroma_soft,
    output wire [1:0]  o_osd_timeout,
    output wire [3:0]  o_contrast,
    output wire [3:0]  o_saturation,
    output wire [3:0]  o_gamma,
    output wire [3:0]  o_scanline_level,
    output wire [5:0]  o_scanline_modes,
    output wire [3:0]  o_colour_temp,
    output wire        o_controller_poll
);

`include "osd_defs.vh"

// ---- the settings. Each starts at its default (settings_pkg), which is what a fresh
// flash gives
logic       ntsc_stretch       = SCALE_DEFAULT[settings_pkg::SCALE_NTSC_STRETCH];
logic       pal_crop           = SCALE_DEFAULT[settings_pkg::SCALE_PAL_CROP];
logic       ntsc_crop_640      = SCALE_DEFAULT[settings_pkg::SCALE_NTSC_CROP_640];
logic       pal_crop_640       = SCALE_DEFAULT[settings_pkg::SCALE_PAL_CROP_640];
logic       ntsc_pillarbox_800 = SCALE_DEFAULT[settings_pkg::SCALE_NTSC_PILLARBOX_800];
logic       pal_pillarbox_800  = SCALE_DEFAULT[settings_pkg::SCALE_PAL_PILLARBOX_800];
logic [3:0] backlight          = settings_pkg::DEFAULT_BACKLIGHT;
logic       chroma_soft        = settings_pkg::DEFAULT_CHROMA_SOFT;
logic [1:0] osd_timeout        = settings_pkg::DEFAULT_OSD_TIMEOUT;
logic [3:0] contrast           = settings_pkg::DEFAULT_CONTRAST;
logic [3:0] saturation         = settings_pkg::DEFAULT_SATURATION;
logic [3:0] gamma              = settings_pkg::DEFAULT_GAMMA;
logic [3:0] scanline_level     = settings_pkg::DEFAULT_SCANLINE_LEVEL;
logic [3:0] colour_temp        = settings_pkg::DEFAULT_COLOUR_TEMP;
logic [5:0] scanline_modes     = settings_pkg::DEFAULT_SCANLINE_MODES;
logic       controller_poll    = settings_pkg::DEFAULT_CONTROLLER_POLL;

// synthesis translate_off
initial begin
    if (settings_pkg::DEFAULT_BACKLIGHT > settings_pkg::LEVEL_MAX ||
        settings_pkg::DEFAULT_CONTRAST > settings_pkg::LEVEL_MAX ||
        settings_pkg::DEFAULT_SATURATION > settings_pkg::LEVEL_MAX ||
        settings_pkg::DEFAULT_GAMMA > settings_pkg::LEVEL_MAX ||
        settings_pkg::DEFAULT_SCANLINE_LEVEL > settings_pkg::LEVEL_MAX ||
        settings_pkg::DEFAULT_COLOUR_TEMP > settings_pkg::LEVEL_MAX) begin
        $display("ERROR osd_settings: a default level in settings_pkg is above LEVEL_MAX");
    end
end
// synthesis translate_on

always_ff @(posedge i_clk) begin : settings
    // 1. the stored settings (lcd_top applies the panel type itself)
    if (i_load) begin
        ntsc_stretch       <= i_stored.ntsc_stretch;
        pal_crop           <= i_stored.pal_crop;
        ntsc_crop_640      <= i_stored.ntsc_crop_640;
        pal_crop_640       <= i_stored.pal_crop_640;
        ntsc_pillarbox_800 <= i_stored.ntsc_pillarbox_800;
        pal_pillarbox_800  <= i_stored.pal_pillarbox_800;
        chroma_soft        <= i_stored.chroma_soft;
        osd_timeout        <= i_stored.osd_timeout;
        backlight          <= i_stored.backlight;
        contrast           <= i_stored.contrast;
        saturation         <= i_stored.saturation;
        gamma              <= i_stored.gamma;
        scanline_level     <= i_stored.scanline_level;
        scanline_modes     <= i_stored.scanline_modes;
        controller_poll    <= i_stored.controller_poll;
        // a record from before this setting existed reads back the middle already;
        // this only guards against a value the menu can't show
        if (i_stored.colour_temp > settings_pkg::LEVEL_MAX) begin
            colour_temp <= settings_pkg::DEFAULT_COLOUR_TEMP;
        end else begin
            colour_temp <= i_stored.colour_temp;
        end
    end

    // 2. brightness from the controller chord
    if (i_backlight_up && backlight < settings_pkg::LEVEL_MAX) begin
        backlight <= backlight + 4'd1;
    end
    if (i_backlight_down && backlight > 4'd0) begin
        backlight <= backlight - 4'd1;
    end

    // 3. Reset to Defaults: live now, Save & Exit stores them
    if (i_reset) begin
        ntsc_stretch       <= SCALE_DEFAULT[settings_pkg::SCALE_NTSC_STRETCH];
        pal_crop           <= SCALE_DEFAULT[settings_pkg::SCALE_PAL_CROP];
        ntsc_crop_640      <= SCALE_DEFAULT[settings_pkg::SCALE_NTSC_CROP_640];
        pal_crop_640       <= SCALE_DEFAULT[settings_pkg::SCALE_PAL_CROP_640];
        ntsc_pillarbox_800 <= SCALE_DEFAULT[settings_pkg::SCALE_NTSC_PILLARBOX_800];
        pal_pillarbox_800  <= SCALE_DEFAULT[settings_pkg::SCALE_PAL_PILLARBOX_800];
        backlight          <= settings_pkg::DEFAULT_BACKLIGHT;
        chroma_soft        <= settings_pkg::DEFAULT_CHROMA_SOFT;
        osd_timeout        <= settings_pkg::DEFAULT_OSD_TIMEOUT;
        contrast           <= settings_pkg::DEFAULT_CONTRAST;
        saturation         <= settings_pkg::DEFAULT_SATURATION;
        gamma              <= settings_pkg::DEFAULT_GAMMA;
        scanline_level     <= settings_pkg::DEFAULT_SCANLINE_LEVEL;
        scanline_modes     <= settings_pkg::DEFAULT_SCANLINE_MODES;
        controller_poll    <= settings_pkg::DEFAULT_CONTROLLER_POLL;
        colour_temp        <= settings_pkg::DEFAULT_COLOUR_TEMP;
    end

    // 4. the cursor row's new value. The two horizontal rows set the choice of the panel
    // in use; the Panel row isn't a setting here
    if (i_edit) begin
        case (i_edit_setting)
            SET_NTSC_V: begin
                ntsc_stretch <= i_edit_value[0];
            end
            SET_PAL_V: begin
                pal_crop <= i_edit_value[0];
            end
            SET_NTSC_H: begin
                if (i_panel800) begin
                    ntsc_pillarbox_800 <= i_edit_value[0];
                end else begin
                    ntsc_crop_640 <= i_edit_value[0];
                end
            end
            SET_PAL_H: begin
                if (i_panel800) begin
                    pal_pillarbox_800 <= i_edit_value[0];
                end else begin
                    pal_crop_640 <= i_edit_value[0];
                end
            end
            SET_BRIGHT:   backlight       <= i_edit_value;
            SET_CHROMA:   chroma_soft     <= i_edit_value[0];
            SET_TIMEOUT:  osd_timeout     <= i_edit_value[1:0];
            SET_CONTRAST: contrast        <= i_edit_value;
            SET_SAT:      saturation      <= i_edit_value;
            SET_GAMMA:    gamma           <= i_edit_value;
            SET_SCAN:     scanline_level  <= i_edit_value;
            SET_CTEMP:    colour_temp     <= i_edit_value;
            SET_CTRL:     controller_poll <= i_edit_value[0];
            default: begin
                // a row whose setting lives elsewhere (the Panel row), or none
            end
        endcase
    end
    if (i_mode_toggle) begin
        scanline_modes[i_mode_cell] <= ~scanline_modes[i_mode_cell];
    end
end

// ============================================================ outputs
// what Save & Exit stores, field by field
assign o_settings.colour_temp        = colour_temp;
assign o_settings.panel_variant      = i_panel_variant;
assign o_settings.controller_poll    = controller_poll;
assign o_settings.scanline_modes     = scanline_modes;
assign o_settings.scanline_level     = scanline_level;
assign o_settings.gamma              = gamma;
assign o_settings.saturation         = saturation;
assign o_settings.contrast           = contrast;
assign o_settings.backlight          = backlight;
assign o_settings.osd_timeout        = osd_timeout;
assign o_settings.chroma_soft        = chroma_soft;
assign o_settings.panel800           = i_panel800;
assign o_settings.pal_pillarbox_800  = pal_pillarbox_800;
assign o_settings.ntsc_pillarbox_800 = ntsc_pillarbox_800;
assign o_settings.pal_crop_640       = pal_crop_640;
assign o_settings.ntsc_crop_640      = ntsc_crop_640;
assign o_settings.pal_crop           = pal_crop;
assign o_settings.ntsc_stretch       = ntsc_stretch;

// each setting's value by its number. The two horizontal rows show the choice of the
// panel in use; numbers that no setting here has read 0
wire [3:0] value [0:15];
assign value[SET_NTSC_V]   = ntsc_stretch;
assign value[SET_PAL_V]    = pal_crop;
assign value[SET_NTSC_H]   = i_panel800 ? ntsc_pillarbox_800 : ntsc_crop_640;
assign value[SET_PAL_H]    = i_panel800 ? pal_pillarbox_800 : pal_crop_640;
assign value[SET_PANEL]    = 4'd0;
assign value[SET_BRIGHT]   = backlight;
assign value[SET_CHROMA]   = chroma_soft;
assign value[SET_TIMEOUT]  = osd_timeout;
assign value[SET_CONTRAST] = contrast;
assign value[SET_SAT]      = saturation;
assign value[SET_GAMMA]    = gamma;
assign value[SET_SCAN]     = scanline_level;
assign value[12]           = 4'd0;
assign value[SET_CTRL]     = controller_poll;
assign value[SET_CTEMP]    = colour_temp;
assign value[15]           = 4'd0;

genvar gs;
generate
    for (gs = 0; gs < 16; gs = gs + 1) begin : g_values
        assign o_values[4 * gs +: 4] = value[gs];
    end
endgenerate

// the scaling choices as one word (settings_pkg::SCALE_*)
assign o_scaling[settings_pkg::SCALE_NTSC_STRETCH]       = ntsc_stretch;
assign o_scaling[settings_pkg::SCALE_PAL_CROP]           = pal_crop;
assign o_scaling[settings_pkg::SCALE_NTSC_CROP_640]      = ntsc_crop_640;
assign o_scaling[settings_pkg::SCALE_PAL_CROP_640]       = pal_crop_640;
assign o_scaling[settings_pkg::SCALE_NTSC_PILLARBOX_800] = ntsc_pillarbox_800;
assign o_scaling[settings_pkg::SCALE_PAL_PILLARBOX_800]  = pal_pillarbox_800;

assign o_backlight       = backlight;
assign o_chroma_soft     = chroma_soft;
assign o_osd_timeout     = osd_timeout;
assign o_contrast        = contrast;
assign o_saturation      = saturation;
assign o_gamma           = gamma;
assign o_scanline_level  = scanline_level;
assign o_scanline_modes  = scanline_modes;
assign o_colour_temp     = colour_temp;
assign o_controller_poll = controller_poll;

endmodule
