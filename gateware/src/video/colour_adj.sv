// -----------------------------------------------------------------------------
// colour_adj: Picture Adjustment (gamma, contrast, saturation) on the scaler's YCbCr
// (the gains come from colour_ctl)
//
// clock: i_clk is clk_lcd
//
// latency: 3 clocks from i_ to o_
//
// how it works, per pixel (C is Cb or Cr; colour_pkg has the gains' units):
//   stage 1: y = Y above black, held to 0 .. 219, and the gamma bend's shape
//            y x (219 - y): zero at black and white, largest at mid grey
//            chroma: (C - 128) x saturation
//   stage 2: bend = (shape / 64) x gamma, signed: > 0 lifts the mid-tones, < 0 lowers
//            them
//            chroma: / GAIN_ONE
//   stage 3: the bent luma = Y above black + bend / 512, held to -16 .. 255, times
//            contrast
//   out:     Y = bent luma x contrast / GAIN_ONE, back above black;
//            C = (C - 128) x saturation / GAIN_ONE (centred on 0)
// with contrast = saturation = GAIN_ONE and gamma = 0 the pixel passes exactly.
// Five multipliers (MULT9X9)
// -----------------------------------------------------------------------------

module colour_adj (
    input  wire               i_clk,

    // pixels from the scaler
    input  wire               i_de,
    input  wire               i_black,        // a black pixel (blanked line or border)
    input  wire [7:0]         i_y,
    input  wire [7:0]         i_cb,
    input  wire [7:0]         i_cr,
    input  wire               i_kill,         // frame start: drop the line in flight

    // gains (colour_ctl)
    input  wire [8:0]         i_contrast,     // luma gain about black
    input  wire [8:0]         i_saturation,   // chroma gain
    input  wire signed [8:0]  i_gamma,        // bend size, 0 = straight

    // adjusted pixels, 3 clocks later
    output wire               o_de,
    output wire               o_black,
    output wire signed [17:0] o_y,
    output wire signed [17:0] o_cb,           // Cb - 128, adjusted
    output wire signed [17:0] o_cr
);

// ---- constants
localparam [7:0]        Y_BLACK     = 8'd16;                // video black and white levels
localparam [7:0]        Y_WHITE     = 8'd235;
localparam [7:0]        Y_RANGE     = Y_WHITE - Y_BLACK;    // 219
localparam signed [8:0] CHROMA_ZERO = 9'sd128;              // Cb and Cr are centred on this
// the bent luma is held to this range, which is what the contrast multiplier takes
localparam signed [10:0] BENT_MIN   = -11'sd16;    // Y = 0
localparam signed [10:0] BENT_MAX   = 11'sd255;
localparam integer       GAIN_SHIFT = colour_pkg::GAIN_SHIFT;
// the bend: the shape goes into its multiplier / 64, and the product is / 512
// (colour_ctl's gamma table has the sum)
localparam integer SHAPE_SHIFT = 6;
localparam integer BEND_SHIFT  = 9;

// ---- stage 1
logic               s1_de    = 1'b0;
logic               s1_black = 1'b0;
logic [7:0]         s1_y     = 8'd0;
logic [15:0]        s1_shape = 16'd0;    // y x (219 - y), <= 11990
logic signed [17:0] s1_cb    = 18'sd0;
logic signed [17:0] s1_cr    = 18'sd0;

// ---- stage 2
logic               s2_de    = 1'b0;
logic               s2_black = 1'b0;
logic [7:0]         s2_y     = 8'd0;
logic signed [17:0] s2_bend  = 18'sd0;
logic signed [9:0]  s2_cb    = 10'sd0;
logic signed [9:0]  s2_cr    = 10'sd0;

// ---- stage 3
logic               s3_de     = 1'b0;
logic               s3_black  = 1'b0;
logic signed [17:0] s3_y_gain = 18'sd0;    // the bent luma x contrast
logic signed [9:0]  s3_cb     = 10'sd0;
logic signed [9:0]  s3_cr     = 10'sd0;

// Y above black, held to the video range
function [7:0] luma_above_black(input [7:0] y);
    begin
        if (y < Y_BLACK) begin
            luma_above_black = 8'd0;
        end else if (y > Y_WHITE) begin
            luma_above_black = Y_RANGE;
        end else begin
            luma_above_black = y - Y_BLACK;
        end
    end
endfunction

// the bent luma, held to what the contrast stage takes
function signed [8:0] clamp_bent(input signed [10:0] y);
    begin
        if (y < BENT_MIN) begin
            clamp_bent = BENT_MIN;
        end else if (y > BENT_MAX) begin
            clamp_bent = BENT_MAX;
        end else begin
            clamp_bent = y[8:0];
        end
    end
endfunction

// an unsigned value as a signed number that's never negative: the extra 0 is its sign
// bit. The multipliers below take signed numbers
function signed [8:0] signed8(input [7:0] x);
    signed8 = $signed({1'b0, x});
endfunction

function signed [9:0] signed9(input [8:0] x);
    signed9 = $signed({1'b0, x});
endfunction

wire [7:0]         y_above_black = luma_above_black(i_y);
wire [7:0]         shape_scaled  = s1_shape >> SHAPE_SHIFT;
wire signed [10:0] y_bent        = signed8(s2_y) - signed8(Y_BLACK) + (s2_bend >>> BEND_SHIFT);

always_ff @(posedge i_clk) begin : adjust_pipeline
    // stage 1: the bend's shape; chroma times saturation
    s1_de    <= i_de && !i_kill;
    s1_black <= i_black;
    s1_y     <= i_y;
    s1_shape <= y_above_black * (Y_RANGE - y_above_black);
    s1_cb    <= (signed8(i_cb) - CHROMA_ZERO) * signed9(i_saturation);
    s1_cr    <= (signed8(i_cr) - CHROMA_ZERO) * signed9(i_saturation);

    // stage 2: the bend; chroma / GAIN_ONE
    s2_de    <= s1_de && !i_kill;
    s2_black <= s1_black;
    s2_y     <= s1_y;
    s2_bend  <= signed8(shape_scaled) * i_gamma;
    s2_cb    <= s1_cb >>> GAIN_SHIFT;
    s2_cr    <= s1_cr >>> GAIN_SHIFT;

    // stage 3: bent luma times contrast
    s3_de     <= s2_de && !i_kill;
    s3_black  <= s2_black;
    s3_y_gain <= clamp_bent(y_bent) * signed9(i_contrast);
    s3_cb     <= s2_cb;
    s3_cr     <= s2_cr;
end

assign o_de    = s3_de;
assign o_black = s3_black;
// combinational: / GAIN_ONE and back above black
assign o_y  = (s3_y_gain >>> GAIN_SHIFT) + signed8(Y_BLACK);
assign o_cb = s3_cb;
assign o_cr = s3_cr;

endmodule
