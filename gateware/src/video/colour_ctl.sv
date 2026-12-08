// -----------------------------------------------------------------------------
// colour_ctl: turns the OSD's Picture Adjustment levels into the scaler's gains
//
// clock: i_clk is clk_lcd. The levels change rarely, so the gains follow a few
// clocks later
//
// the levels (0 .. 10) and what they set; gains are 128 = 1 unless noted. Each table
// below has its formula beside it:
//   contrast     luma gain about black (Y 16): 0.5 .. 1.5 in 0.1 steps
//   saturation   chroma gain: 0 .. 1 in 0.2 steps (0 .. 5), then 1.4 .. 3.0 in 0.4
//                steps (6 .. 10)
//   gamma        g = 0.5 .. 1.0 in 0.1 steps (0 .. 5), then 1.2 .. 2.0 in 0.2 steps
//                (6 .. 10). colour_adj bends the luma so that mid grey lands where a
//                gamma of g puts it; g = 2.0 is the most its curve can do
//   scanlines    a dark line multiplies the luma and chroma gains by
//                1 - 0.1 x level; those products come from a small shift-and-add
//                multiplier that runs all the time
//   colour temp  red, green and blue gains on the RGB output, 256 = 1, all <= 1 so
//                nothing clips. Level 5 is 6500 K (neutral, exact); 0 .. 4 warmer and
//                6 .. 10 cooler, evenly spaced in mired: about 3500 3850 4300 4850
//                5550 | 6500 | 7000 7550 8200 9000 10000 K
// -----------------------------------------------------------------------------

module colour_ctl (
    input  wire              i_clk,

    // levels from the OSD, 0 .. 10
    input  wire [3:0]        i_contrast,
    input  wire [3:0]        i_saturation,
    input  wire [3:0]        i_gamma,
    input  wire [3:0]        i_scan_level,
    input  wire [3:0]        i_colour_temp,

    // gains to the scaler
    output wire [8:0]        o_luma_bright,      // luma gain on a bright line
    output wire [8:0]        o_luma_dark,        // ... on a dark (scan) line
    output wire [8:0]        o_chroma_bright,
    output wire [8:0]        o_chroma_dark,
    output wire signed [8:0] o_gamma,            // colour_adj's bend size
    output wire [8:0]        o_temp_red,         // colour temperature, 256 = 1
    output wire [8:0]        o_temp_green,
    output wire [8:0]        o_temp_blue
);

// ---- gains
logic [8:0]        luma_bright_r   = colour_pkg::GAIN_ONE;
logic [8:0]        luma_dark_r     = 9'd64;
logic [8:0]        chroma_bright_r = colour_pkg::GAIN_ONE;
logic [8:0]        chroma_dark_r   = 9'd64;
logic signed [8:0] gamma_r         = 9'sd0;
logic [8:0]        temp_red_r      = colour_pkg::TEMP_ONE;
logic [8:0]        temp_green_r    = colour_pkg::TEMP_ONE;
logic [8:0]        temp_blue_r     = colour_pkg::TEMP_ONE;

// ---- dark-line multiplier: product = gain * factor / 128
// its steps: load, then the factor's bits 0 .. 7 in steps 1 .. 8, then store
localparam [3:0] MULT_LOAD   = 4'd0;
localparam [3:0] MULT_BIT0   = 4'd1;
localparam [3:0] MULT_STORE  = 4'd9;
logic [3:0]      mult_step   = MULT_LOAD;
logic            mult_chroma = 1'b0;    // this turn's gain: 0 luma, 1 chroma
logic [16:0]     product     = 17'd0;
logic [8:0]      mult_gain   = 9'd0;
logic [7:0]      mult_factor = 8'd0;

// ============================================================ tables
// one entry per level. Each entry is its formula, rounded to the nearest whole number;
// `py -3 tools/number_tables.py` recomputes every table here and compares

// contrast: 128 x (0.5 + 0.1 x level)
function [8:0] contrast_gain(input [3:0] level);
    case (level)
        4'd0:    contrast_gain = 9'd64;
        4'd1:    contrast_gain = 9'd77;
        4'd2:    contrast_gain = 9'd90;
        4'd3:    contrast_gain = 9'd102;
        4'd4:    contrast_gain = 9'd115;
        4'd5:    contrast_gain = 9'd128;
        4'd6:    contrast_gain = 9'd141;
        4'd7:    contrast_gain = 9'd154;
        4'd8:    contrast_gain = 9'd166;
        4'd9:    contrast_gain = 9'd179;
        default: contrast_gain = 9'd192;
    endcase
endfunction

// saturation: 128 x 0.2 x level up to level 5, then 128 x (1.4 + 0.4 x (level - 6))
function [8:0] saturation_gain(input [3:0] level);
    case (level)
        4'd0:    saturation_gain = 9'd0;
        4'd1:    saturation_gain = 9'd26;
        4'd2:    saturation_gain = 9'd51;
        4'd3:    saturation_gain = 9'd77;
        4'd4:    saturation_gain = 9'd102;
        4'd5:    saturation_gain = 9'd128;
        4'd6:    saturation_gain = 9'd179;
        4'd7:    saturation_gain = 9'd230;
        4'd8:    saturation_gain = 9'd282;
        4'd9:    saturation_gain = 9'd333;
        default: saturation_gain = 9'd384;
    endcase
endfunction

// a dark line's gain factor, 128 = 1: 128 x (1 - 0.1 x level)
function [7:0] scanline_factor(input [3:0] level);
    case (level)
        4'd0:    scanline_factor = 8'd128;
        4'd1:    scanline_factor = 8'd115;
        4'd2:    scanline_factor = 8'd102;
        4'd3:    scanline_factor = 8'd90;
        4'd4:    scanline_factor = 8'd77;
        4'd5:    scanline_factor = 8'd64;
        4'd6:    scanline_factor = 8'd51;
        4'd7:    scanline_factor = 8'd38;
        4'd8:    scanline_factor = 8'd26;
        4'd9:    scanline_factor = 8'd13;
        default: scanline_factor = 8'd0;
    endcase
endfunction

// gamma: the size of colour_adj's bend. With y = Y - 16 (0 .. 219), colour_adj makes
//     y + bend x y (219 - y) / 32768
// which moves mid grey (y = 109.5) the most. For mid grey to land on 219 x 0.5^g:
//     bend = 4 x (0.5^g - 0.5) x 32768 / 219 = 598.5 x (0.5^g - 0.5)
//     g    = 0.5 + 0.1 x level up to level 5, then 1.2 + 0.2 x (level - 6)
// The curve has to keep rising. Its slope at black is 1 + 219 x bend / 32768, which
// is zero at bend = -149.6. Level 10 (g = 2.0) computes to just that, and is held
// at -149
function signed [8:0] gamma_bend(input [3:0] level);
    case (level)
        4'd0:    gamma_bend = 9'sd124;
        4'd1:    gamma_bend = 9'sd96;
        4'd2:    gamma_bend = 9'sd69;
        4'd3:    gamma_bend = 9'sd44;
        4'd4:    gamma_bend = 9'sd21;
        4'd5:    gamma_bend = 9'sd0;
        4'd6:    gamma_bend = -9'sd39;
        4'd7:    gamma_bend = -9'sd72;
        4'd8:    gamma_bend = -9'sd102;
        4'd9:    gamma_bend = -9'sd127;
        default: gamma_bend = -9'sd149;
    endcase
endfunction

// colour temperature: red, green and blue gains, 256 = 1. For each level:
//   1. its temperature. The levels are evenly spaced in mired (10^6 / kelvin):
//      3500 K at level 0, 6500 K at level 5, 10000 K at level 10
//   2. the red, green and blue of a black body at that temperature, from Tanner
//      Helland's fit (its constants are in tools/number_tables.py)
//   3. each divided by its own value at 6500 K, which makes level 5 neutral
//   4. all three divided by the largest of them, so that no gain is above 1
//   5. times 256
// One exception, green at levels 6 .. 9: the fit has a kink at 6600 K that would drop
// green from 256 to 239 in a single level. Those four go by equal ratios from 256 at
// level 5 to the fit's 215 at level 10
function [8:0] temp_red(input [3:0] level);
    case (level)
        4'd0:    temp_red = 9'd256;              // warmer and neutral: full red
        4'd1:    temp_red = 9'd256;
        4'd2:    temp_red = 9'd256;
        4'd3:    temp_red = 9'd256;
        4'd4:    temp_red = 9'd256;
        4'd5:    temp_red = 9'd256;
        4'd6:    temp_red = 9'd239;
        4'd7:    temp_red = 9'd225;
        4'd8:    temp_red = 9'd215;
        4'd9:    temp_red = 9'd206;
        default: temp_red = 9'd199;
    endcase
endfunction

function [8:0] temp_green(input [3:0] level);
    case (level)
        4'd0:    temp_green = 9'd194;
        4'd1:    temp_green = 9'd204;
        4'd2:    temp_green = 9'd214;
        4'd3:    temp_green = 9'd226;
        4'd4:    temp_green = 9'd240;
        4'd5:    temp_green = 9'd256;
        4'd6:    temp_green = 9'd247;
        4'd7:    temp_green = 9'd239;
        4'd8:    temp_green = 9'd231;
        4'd9:    temp_green = 9'd223;
        default: temp_green = 9'd215;
    endcase
endfunction

function [8:0] temp_blue(input [3:0] level);
    case (level)
        4'd0:    temp_blue = 9'd144;
        4'd1:    temp_blue = 9'd163;
        4'd2:    temp_blue = 9'd183;
        4'd3:    temp_blue = 9'd205;
        4'd4:    temp_blue = 9'd229;
        default: temp_blue = 9'd256;             // neutral and cooler: full blue (5 .. 10)
    endcase
endfunction

// ============================================================ gains
always_ff @(posedge i_clk) begin : table_lookup
    luma_bright_r   <= contrast_gain(i_contrast);
    chroma_bright_r <= saturation_gain(i_saturation);
    gamma_r         <= gamma_bend(i_gamma);
    temp_red_r      <= temp_red(i_colour_temp);
    temp_green_r    <= temp_green(i_colour_temp);
    temp_blue_r     <= temp_blue(i_colour_temp);
end

// the dark-line gains, by shifts and adds: one bit of the factor per clock, luma and
// chroma taking turns (10 clocks each)
wire [3:0] factor_bit = mult_step - MULT_BIT0;      // the factor bit this step adds

always_ff @(posedge i_clk) begin : dark_line_gains
    if (mult_step == MULT_LOAD) begin
        mult_gain   <= mult_chroma ? saturation_gain(i_saturation) : contrast_gain(i_contrast);
        mult_factor <= scanline_factor(i_scan_level);
        product     <= 17'd0;
        mult_step   <= MULT_BIT0;
    end else if (mult_step != MULT_STORE) begin
        // a factor bit: add the gain, shifted to its place
        if (mult_factor[factor_bit]) begin
            product <= product + (mult_gain << factor_bit);
        end
        mult_step <= mult_step + 4'd1;
    end else begin
        // back to 128ths, and store
        if (mult_chroma) begin
            chroma_dark_r <= product >> colour_pkg::GAIN_SHIFT;
        end else begin
            luma_dark_r <= product >> colour_pkg::GAIN_SHIFT;
        end
        mult_chroma <= ~mult_chroma;
        mult_step   <= MULT_LOAD;
    end
end

assign o_luma_bright   = luma_bright_r;
assign o_luma_dark     = luma_dark_r;
assign o_chroma_bright = chroma_bright_r;
assign o_chroma_dark   = chroma_dark_r;
assign o_gamma         = gamma_r;
assign o_temp_red      = temp_red_r;
assign o_temp_green    = temp_green_r;
assign o_temp_blue     = temp_blue_r;

endmodule
