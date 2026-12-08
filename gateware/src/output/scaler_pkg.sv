// -----------------------------------------------------------------------------
// scaler_pkg: the number formats of the scaling path, and the "sharp" weight
//
// frame_timing works the numbers out, line_mapper uses them down the frame and the
// scaler along each line. All three take the formats from here
//
//   position    where an output line or pixel lies in the source, in source lines or
//               pixels: signed, with 16 fraction bits (12.16)
//   step        how far the position moves per output line or pixel: 2.16
//   weight      the share of the second of two source values (the lower line, the right
//               pixel) in a blend, in 16ths: 0 .. 16
//   sharpness   how many output lines or pixels one source line or pixel covers, in
//               32nds: 32 .. 127. At 32 the blend is plain linear interpolation; above
//               it, less and less of each output pixel is a blend
// -----------------------------------------------------------------------------

package scaler_pkg;

localparam integer FRACTION_BITS = 16;                  // of a position and of a step

localparam signed [27:0] POSITION_ONE  = 28'sd65536;    // one source line or pixel
localparam signed [27:0] POSITION_HALF = 28'sd32768;
localparam [17:0]        STEP_ONE      = 18'd65536;
localparam [17:0]        STEP_HALF     = 18'd32768;

localparam [4:0] WEIGHT_ONE  = 5'd16;    // all of the second value
localparam [4:0] HALF_WEIGHT = 5'd8;

localparam [6:0] SHARPNESS_ONE = 7'd32;
localparam [6:0] SHARPNESS_2X  = 7'd64;
localparam [6:0] SHARPNESS_MAX = 7'd127;    // the most its 7 bits hold

// ---- reading a position
// its whole lines or pixels (of a position that isn't negative)
function automatic [10:0] whole_part(input signed [27:0] position);
    whole_part = position[FRACTION_BITS +: 11];
endfunction

// its fraction, in 64ths
function automatic [5:0] fraction64(input signed [27:0] position);
    fraction64 = position[FRACTION_BITS-1 -: 6];
endfunction

// is it in the second half of its line or pixel?
function automatic past_half(input signed [27:0] position);
    past_half = position[FRACTION_BITS-1];
endfunction

// a step, or a count of whole lines or pixels, as a position. Both are unsigned; the
// position is signed and never negative
function automatic signed [27:0] step_position(input [17:0] step);
    step_position = $signed({10'd0, step});
endfunction

function automatic signed [27:0] whole_position(input [10:0] count);
    whole_position = $signed({1'b0, count, 16'd0});
endfunction

// ---- the sharp weight
// an output pixel covers 1 / g source pixels (g is the sharpness as a number, at least
// 1), and it blends two source values only by the share of it that lies on each side of
// their boundary:
//     weight = (fraction - 1/2) x g + 1/2, held to 0 .. 1
// g = 1 is plain linear interpolation; at a whole-number scale with aligned positions
// the weights are 0 and 1 only, so pixels repeat exactly.
// In the units above: ((fraction64 - 32) x sharpness + 1024 + 64) / 128 is the weight
// in 16ths; the 1024 is the + 1/2 and the 64 rounds to the nearest 16th
localparam signed [14:0] SHARP_OFFSET    = 15'sd1024 + 15'sd64;
localparam integer       SHARP_SUM_SHIFT = 7;    // the sum is in 128ths of a 16th

function automatic [4:0] sharp_weight(input [5:0] fraction, input [6:0] sharpness);
    logic signed [6:0]  from_half;                      // (fraction - 1/2) x 64
    logic signed [14:0] sum;
    logic signed [14:0] sixteenths;
    begin
        from_half  = $signed({1'b0, fraction}) - 7'sd32;
        sum        = from_half * $signed({1'b0, sharpness}) + SHARP_OFFSET;
        sixteenths = sum >>> SHARP_SUM_SHIFT;
        if (sum < 0) begin
            sharp_weight = 5'd0;
        end else if (sixteenths >= WEIGHT_ONE) begin
            sharp_weight = WEIGHT_ONE;
        end else begin
            sharp_weight = sixteenths[4:0];
        end
    end
endfunction

// without interpolation: all of the nearer value
function automatic [4:0] nearest_weight(input [5:0] fraction);
    nearest_weight = (fraction >= 6'd32) ? WEIGHT_ONE : 5'd0;
endfunction

endpackage
