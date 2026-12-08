// -----------------------------------------------------------------------------
// settings_pkg: the OSD's settings: what each one can be, what it starts at, and how
// they travel between modules and into the flash
//
//   DEFAULT_*      every setting's default, in one block below. To change what a
//                  fresh flash (and Reset to Defaults) gives, change it there
//   panel_type_t   the panel types the Panel row offers
//   settings_t     every setting Save & Exit stores. osd_menu fills it and loads from
//                  it, settings_flash stores it (and range-checks the levels), lcd_top
//                  reads the panel type out of it at power-up
//   SCALE_*        the scaling choices as out_ctrl gets them, one bit each
// -----------------------------------------------------------------------------

package settings_pkg;

// ============================================================ what a setting can be
// ---- the panel types, in the order of the menu's Panel row
typedef enum logic [1:0] {
    PANEL_800,              // 800x480
    PANEL_640_SPI,          // 640x480, set up over SPI (NV3052C)
    PANEL_640_NO_SPI,       // 640x480 without SPI (the 4" panel, which breaks if it ever gets one)
    PANEL_640_TURNED        // 640x480, set up over SPI and turned by 180 degrees
} panel_type_t;

// which 640x480 type, as the settings store it
typedef struct packed {
    logic turned;    // by 180 degrees
    logic no_spi;    // takes no SPI init
} panel_variant_t;

// ---- the bars: Brightness, Contrast, Saturation, Gamma, Color Temp, Scanlines
localparam [3:0] LEVEL_MAX    = 4'd10;    // the highest level of every bar
// the middle of a bar: contrast, saturation, gamma and colour temperature are neutral
// there, and scanlines are at half strength
localparam [3:0] LEVEL_MIDDLE = 4'd5;

// ============================================================ the defaults
// every setting's default: what a fresh flash gives, and what Reset to Defaults sets
// (but for the panel type, which is hardware: Reset to Defaults leaves it alone).
// This is the one place to change a default; nothing else in the design holds one.
// A build variant may start from other scaling choices (src/config/crop does)

// ---- Scaling page
localparam DEFAULT_NTSC_STRETCH       = 1'b0;    // NTSC Vertical Mode: 0 Letterbox / 1 Stretch
localparam DEFAULT_PAL_CROP           = 1'b0;    // PAL Vertical Mode: 0 Squash / 1 Crop
// the two Horizontal Mode rows keep a choice for each panel
localparam DEFAULT_NTSC_CROP_640      = 1'b0;    // NTSC on 640x480: 0 Squash / 1 Crop
localparam DEFAULT_PAL_CROP_640       = 1'b0;    // PAL on 640x480: 0 Squash / 1 Crop
localparam DEFAULT_NTSC_PILLARBOX_800 = 1'b0;    // NTSC on 800x480: 0 Stretch / 1 Pillarbox
localparam DEFAULT_PAL_PILLARBOX_800  = 1'b0;    // PAL on 800x480: 0 Stretch / 1 Pillarbox

// ---- Picture page: levels 0 .. LEVEL_MAX
localparam [3:0] DEFAULT_CONTRAST       = LEVEL_MIDDLE;    // 100 %
localparam [3:0] DEFAULT_SATURATION     = LEVEL_MIDDLE;    // 100 %
localparam [3:0] DEFAULT_GAMMA          = LEVEL_MIDDLE;    // 1.0
localparam [3:0] DEFAULT_COLOUR_TEMP    = LEVEL_MIDDLE;    // 6500 K
localparam [3:0] DEFAULT_SCANLINE_LEVEL = LEVEL_MIDDLE;    // 50 %
// scanlines on or off for each mode: bit 0 is 240p, then 288p, 480i, 576i, 480p, 576p
localparam [5:0] DEFAULT_SCANLINE_MODES = 6'b000011;       // on for 240p and 288p

// ---- Options page
// Panel: one of the panel types above
localparam panel_type_t DEFAULT_PANEL = PANEL_640_SPI;
// the other rows
localparam [3:0] DEFAULT_BACKLIGHT       = LEVEL_MAX;    // Brightness
localparam       DEFAULT_CHROMA_SOFT     = 1'b0;         // Chroma Interpolation: 0 Sharp / 1 Soft
localparam [1:0] DEFAULT_OSD_TIMEOUT     = 2'd2;         // OSD Timeout: 0 Off, 10 s, 30 s, 60 s
localparam       DEFAULT_CONTROLLER_POLL = 1'b1;         // Controller: 0 Sniff / 1 Sniff + Poll

// ============================================================ the stored settings
// the first field is the top bits; the order is the flash record's, so a field can be
// added at the top only
typedef struct packed {
    logic [3:0]     colour_temp;           // level 0 .. 10, 5 = 6500 K
    panel_variant_t panel_variant;         // which 640x480 type
    logic           controller_poll;       // controller: 0 Sniff / 1 Sniff + Poll
    logic [5:0]     scanline_modes;        // scanlines on for 240p 288p 480i 576i 480p 576p
    logic [3:0]     scanline_level;        // strength 0 .. 10
    logic [3:0]     gamma;                 // level 0 .. 10, 5 = neutral
    logic [3:0]     saturation;            // level 0 .. 10, 5 = neutral
    logic [3:0]     contrast;              // level 0 .. 10, 5 = neutral
    logic [3:0]     backlight;             // level 0 .. 10
    logic [1:0]     osd_timeout;           // Off / 10 s / 30 s / 60 s
    logic           chroma_soft;           // chroma interpolation: 0 Sharp / 1 Soft
    logic           panel800;              // the 800x480 panel (else one of the 640x480 types)
    logic           pal_pillarbox_800;     // PAL horizontal, 800 panel: 0 Stretch / 1 Pillarbox
    logic           ntsc_pillarbox_800;    // NTSC horizontal, 800 panel
    logic           pal_crop_640;          // PAL horizontal, 640 panel: 0 Squash / 1 Crop
    logic           ntsc_crop_640;         // NTSC horizontal, 640 panel
    logic           pal_crop;              // PAL vertical: 0 Squash / 1 Crop
    logic           ntsc_stretch;          // NTSC vertical: 0 Letterbox / 1 Stretch
} settings_t;

localparam integer SETTINGS_BITS = 43;      // the width of settings_t

// ============================================================ the scaling word
// the scaling choices as one word, for out_ctrl: the six choices above in the same
// order, and above them the build's "no interpolation" switch
localparam integer SCALE_NTSC_STRETCH       = 0;
localparam integer SCALE_PAL_CROP           = 1;
localparam integer SCALE_NTSC_CROP_640      = 2;
localparam integer SCALE_PAL_CROP_640       = 3;
localparam integer SCALE_NTSC_PILLARBOX_800 = 4;
localparam integer SCALE_PAL_PILLARBOX_800  = 5;
localparam integer SCALE_NEAREST            = 6;    // no interpolation: the nearest source pixel
localparam integer SCALE_BITS               = 7;

// the defaults above as that word, with interpolation on: what a build starts from
// (lcd_top's SCALE_CFG) unless its variant says otherwise
localparam [SCALE_BITS-1:0] DEFAULT_SCALING =
    (DEFAULT_NTSC_STRETCH       << SCALE_NTSC_STRETCH)       |
    (DEFAULT_PAL_CROP           << SCALE_PAL_CROP)           |
    (DEFAULT_NTSC_CROP_640      << SCALE_NTSC_CROP_640)      |
    (DEFAULT_PAL_CROP_640       << SCALE_PAL_CROP_640)       |
    (DEFAULT_NTSC_PILLARBOX_800 << SCALE_NTSC_PILLARBOX_800) |
    (DEFAULT_PAL_PILLARBOX_800  << SCALE_PAL_PILLARBOX_800);

endpackage
