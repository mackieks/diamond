// -----------------------------------------------------------------------------
// colour_pkg: the units of the picture adjustments' gains, for colour_ctl (which looks
// them up), colour_adj and the scaler (which multiply by them)
// -----------------------------------------------------------------------------

package colour_pkg;

// contrast and saturation gains are in 128ths, so a product is divided by 128: shifted
// right by 7
localparam integer GAIN_SHIFT = 7;
localparam [8:0]   GAIN_ONE   = 9'd128;    // 1: the pixel passes unchanged

// the colour temperature's red, green and blue gains are in 256ths, and never above 1
localparam integer TEMP_SHIFT = 8;
localparam [8:0]   TEMP_ONE   = 9'd256;

endpackage
