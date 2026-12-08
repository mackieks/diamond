// -----------------------------------------------------------------------------
// scaler: makes one output line from two source lines of the line store, one pixel per
// clock, and converts it from YCbCr 4:2:2 to RGB
//
// clock: i_clk is clk_lcd
//
// latency: the first pixel (o_de = 1) comes out `SCALER_LATENCY (12) clocks after the
// clock in which i_go is high: 8 to the vertical blend, 3 in colour_adj, 1 for the
// colour temperature. out_ctrl starts each line that early (its LEAD), so a stage added
// here goes into scaler_latency.vh too
//
// how it works, per line (scaler_pkg has the number formats):
//   1. i_go latches the line's settings. Two reads of the line store follow, then
//      i_out_width pixels
//   2. output pixel n comes from the source position i_pos0 + n x i_step, in store
//      pixels. Both banks are read at the same pair address every clock: word 0 is the
//      pair the position is in (held in a register), word 1 is the pair after it (this
//      clock's read data). i_top_in_b says which bank holds the top line
//   3. the pipeline, per output pixel (each stage's section has the details):
//        stage 1: the taps, the pixel at the position and the one after it, on each of
//                 the two lines, and the horizontal weight
//        stage 2: horizontal blend of the two taps, on the top and the bottom line
//        stage 3: vertical blend of the two lines (i_weight)
//        colour_adj (3 stages): gamma, contrast, saturation, with the dark gains on the
//                 lines out_ctrl marks dark (scanlines)
//        stages 4 and 5: YCbCr to RGB, held to 0 .. 255
//        stage 6: colour temperature, red, green and blue times a gain of at most 1
//
// a blend of a and b with weight w is (a x (16 - w) + b x w + 8) / 16: w = 0 is all a,
// w = 16 all b
//
// positions left of 0, or at or past i_src_width, are black; the last pixel has no right
// neighbour, and the last pair no pair after it, so those get weight 0
// -----------------------------------------------------------------------------

module scaler (
    input  wire               i_clk,

    // the line (from out_ctrl, latched at i_go)
    input  wire               i_go,             // one clock: start a line
    input  wire               i_kill,           // frame start: drop a line in flight
    input  wire               i_black,
    input  wire               i_top_in_b,       // the top line is in bank B
    input  wire [3:0]         i_slot_a,
    input  wire [3:0]         i_slot_b,
    input  wire [4:0]         i_weight,         // weight of the bottom line
    input  wire signed [27:0] i_pos0,           // the first pixel's position
    input  wire [17:0]        i_step,           // source pixels per output pixel
    input  wire [6:0]         i_hsharp,         // horizontal sharpness
    input  wire               i_nearest,        // no interpolation: the nearest source pixel
    input  wire [10:0]        i_src_width,      // source pixels on the line
    input  wire [9:0]         i_out_width,      // output pixels
    input  wire               i_dark,           // scanline: this line uses the dark gains

    // picture settings (colour_ctl, change between frames)
    input  wire               i_chroma_on,
    input  wire [8:0]         i_luma_bright,
    input  wire [8:0]         i_luma_dark,
    input  wire [8:0]         i_chroma_bright,
    input  wire [8:0]         i_chroma_dark,
    input  wire signed [8:0]  i_gamma,
    input  wire [8:0]         i_temp_red,       // colour temperature gains (colour_pkg)
    input  wire [8:0]         i_temp_green,
    input  wire [8:0]         i_temp_blue,

    // line store read ports
    output wire [3:0]         o_a_slot,
    output wire [8:0]         o_a_pair,
    input  wire line_store_pkg::pair_t i_a_data,
    output wire [3:0]         o_b_slot,
    output wire [8:0]         o_b_pair,
    input  wire line_store_pkg::pair_t i_b_data,

    // pixels out
    output wire               o_de,
    output wire [23:0]        o_rgb
);

// ============================================================ constants
localparam [8:0] LAST_PAIR = 9'd511;            // the highest pair address

// YCbCr to RGB, GCVideo's BT.601 integer maths, in 64ths (Cb' = Cb - 128, Cr' = Cr - 128):
//   R = (75 Y + 102 Cr' - 1224) / 64
//   G = (75 Y - 51 Cr' - 25 Cb' - 1224) / 64
//   B = (75 Y + 129 Cb' - 1224) / 64
localparam [7:0]         Y_TO_RGB    = 8'd75;
localparam [7:0]         CR_TO_R     = 8'd102;
localparam [7:0]         CR_TO_G     = 8'd51;
localparam [7:0]         CB_TO_G     = 8'd25;
localparam [7:0]         CB_TO_B     = 8'd129;
localparam signed [17:0] RGB_OFFSET  = 18'sd1224;
localparam integer       COEFF_SHIFT = 6;    // / 64

// ============================================================ declarations
// ---- the line, latched at i_go
logic        line_black     = 1'b1;
logic        line_top_in_b  = 1'b0;
logic [3:0]  line_slot_a    = 4'd0;
logic [3:0]  line_slot_b    = 4'd0;
logic [4:0]  line_weight    = 5'd0;
logic [6:0]  line_hsharp    = scaler_pkg::SHARPNESS_ONE;
logic        line_nearest   = 1'b0;
logic        line_dark      = 1'b0;
logic [17:0] line_step      = 18'd0;
logic [10:0] line_src_width = 11'd0;

// ---- walking the line
typedef enum logic [1:0] {
    WALK_IDLE,
    WALK_READ_FIRST,    // the read of the position's pair is under way
    WALK_READ_SECOND,   // ... and of the pair after it; the first arrives
    WALK_PIXELS         // one output pixel per clock
} walk_state_t;

walk_state_t           walk_state  = WALK_IDLE;
logic signed [27:0]    pos         = 28'sd0;
logic signed [27:0]    pos_next    = 28'sd0;    // pos + step, in a register (read-address timing)
logic [9:0]            pixel_count = 10'd0;
line_store_pkg::pair_t hold_a      = '0;        // word 0 of each bank
line_store_pkg::pair_t hold_b      = '0;

// ---- stage 1: taps and weights
logic       s1_de    = 1'b0;
logic       s1_black = 1'b0;
logic [7:0] s1_top_y0;
logic [7:0] s1_top_y1;
logic [7:0] s1_top_cb0;
logic [7:0] s1_top_cb1;
logic [7:0] s1_top_cr0;
logic [7:0] s1_top_cr1;
logic [7:0] s1_bot_y0;
logic [7:0] s1_bot_y1;
logic [7:0] s1_bot_cb0;
logic [7:0] s1_bot_cb1;
logic [7:0] s1_bot_cr0;
logic [7:0] s1_bot_cr1;
logic [4:0] s1_hweight;
logic [4:0] s1_vweight;

// ---- stage 2: horizontal blend
logic       s2_de    = 1'b0;
logic       s2_black = 1'b0;
logic [7:0] s2_top_y;
logic [7:0] s2_top_cb;
logic [7:0] s2_top_cr;
logic [7:0] s2_bot_y;
logic [7:0] s2_bot_cb;
logic [7:0] s2_bot_cr;
logic [4:0] s2_vweight;

// ---- stage 3: vertical blend
logic       s3_de    = 1'b0;
logic       s3_black = 1'b0;
logic [7:0] s3_y;
logic [7:0] s3_cb;
logic [7:0] s3_cr;

// ---- colour_adj out
wire               adj_de;
wire               adj_black;
wire signed [17:0] adj_y;
wire signed [17:0] adj_cb;
wire signed [17:0] adj_cr;

// ---- stage 4: colour products, in 64ths
logic               s4_de      = 1'b0;
logic               s4_black   = 1'b0;
logic signed [17:0] s4_y_term  = 18'sd0;    // the Y part of all three colours
logic signed [17:0] s4_cr_to_r = 18'sd0;
logic signed [17:0] s4_cr_to_g = 18'sd0;
logic signed [17:0] s4_cb_to_g = 18'sd0;
logic signed [17:0] s4_cb_to_b = 18'sd0;

// ---- stage 5: sums, clipped
logic        s5_de  = 1'b0;
logic [23:0] s5_rgb = 24'd0;

// ---- stage 6: colour temperature
logic        s6_de  = 1'b0;
logic [23:0] s6_rgb = 24'd0;

// ============================================================ functions
// the pair a position is in (its pixel / 2), held to the store's addresses
function [8:0] pair_of(input signed [27:0] position);
    logic [10:0] pair;
    begin
        pair = scaler_pkg::whole_part(position) / 2;
        if (position < 0) begin
            pair_of = 9'd0;
        end else if (pair > LAST_PAIR) begin
            pair_of = LAST_PAIR;
        end else begin
            pair_of = pair[8:0];
        end
    end
endfunction

// the mean of two values, rounded up
function [7:0] mean(input [7:0] a, input [7:0] b);
    logic [8:0] sum;                  // one bit more, for the carry
    begin
        sum  = a + b + 1'b1;
        mean = sum / 2;
    end
endfunction

// the two taps are the pixel at the position (tap 0) and the one after it (tap 1). Word
// 0 is the pair tap 0 is in, word 1 the pair after it; an odd pixel is its pair's second
// the luma of tap 0 and of tap 1
function [7:0] luma_tap0(input line_store_pkg::pair_t word0, input odd);
    luma_tap0 = odd ? word0.y1 : word0.y0;
endfunction

function [7:0] luma_tap1(input line_store_pkg::pair_t word0, input line_store_pkg::pair_t word1,
                         input odd);
    luma_tap1 = odd ? word1.y0 : word0.y1;
endfunction

// chroma, from word 0's (chroma0) and word 1's (chroma1). A pair's second pixel takes
// the mean of the two when interpolating
function [7:0] second_chroma(input [7:0] chroma0, input [7:0] chroma1, input interpolate);
    second_chroma = interpolate ? mean(chroma0, chroma1) : chroma0;
endfunction

function [7:0] chroma_tap0(input [7:0] chroma0, input [7:0] chroma1, input odd, input interpolate);
    chroma_tap0 = odd ? second_chroma(chroma0, chroma1, interpolate) : chroma0;
endfunction

function [7:0] chroma_tap1(input [7:0] chroma0, input [7:0] chroma1, input odd, input interpolate);
    chroma_tap1 = odd ? chroma1 : second_chroma(chroma0, chroma1, interpolate);
endfunction

// the blend of a and b (header) with one multiplier: a + ((b - a) x weight + 8) / 16,
// rounded down, is the same value. $signed({1'b0, x}) reads an unsigned value as a
// signed number that's never negative, so that the difference can be
function [7:0] blend(input [7:0] a, input [7:0] b, input [4:0] weight);
    logic signed [13:0] change;       // 16 x (the result - a), at most 4088 either way
    begin
        change = ($signed({1'b0, b}) - $signed({1'b0, a})) * $signed({1'b0, weight}) + 14'sd8;
        // weight 0: b may be a neighbour that was never written
        blend = (weight == 5'd0) ? a : a + (change >>> 4);
    end
endfunction

// a colour sum held to 0 .. 255
function [7:0] clip(input signed [17:0] x);
    begin
        if (x < 0) begin
            clip = 8'd0;
        end else if (x > 255) begin
            clip = 8'd255;
        end else begin
            clip = x[7:0];
        end
    end
endfunction

// ============================================================ walking the line
wire [8:0]  pair_now        = pair_of(pos);
wire [8:0]  pair_next       = pair_of(pos_next);
wire [8:0]  pair_after_next = (pair_next == LAST_PAIR) ? LAST_PAIR : pair_next + 9'd1;
logic [8:0] read_pair;

// the first read is of the position's pair, the second of the pair after it; then each
// clock reads the pair after the next position's
always_comb begin : read_address
    case (walk_state)
        WALK_READ_FIRST:  read_pair = pair_now;
        WALK_READ_SECOND: read_pair = pair_now + 9'd1;
        WALK_PIXELS:      read_pair = pair_after_next;
        WALK_IDLE:        read_pair = pair_after_next;      // nothing uses this read
    endcase
end

always_ff @(posedge i_clk) begin : latch_line
    if (i_go && !i_kill) begin
        line_black     <= i_black;
        line_top_in_b  <= i_top_in_b;
        line_slot_a    <= i_slot_a;
        line_slot_b    <= i_slot_b;
        line_weight    <= i_weight;
        line_step      <= i_step;
        line_src_width <= i_src_width;
        line_hsharp    <= i_hsharp;
        line_nearest   <= i_nearest;
        line_dark      <= i_dark;
    end
end

always_ff @(posedge i_clk) begin : line_walk
    if (i_kill) begin
        walk_state <= WALK_IDLE;
    end else if (i_go) begin
        pos         <= i_pos0;
        pos_next    <= i_pos0 + scaler_pkg::step_position(i_step);
        pixel_count <= 10'd0;
        walk_state  <= WALK_READ_FIRST;
    end else begin
        case (walk_state)
            WALK_IDLE: begin
                // nothing until the next line
            end
            WALK_READ_FIRST: begin
                walk_state <= WALK_READ_SECOND;
            end
            WALK_READ_SECOND: begin
                // the position's pair arrived
                hold_a     <= i_a_data;
                hold_b     <= i_b_data;
                walk_state <= WALK_PIXELS;
            end
            WALK_PIXELS: begin
                // moving into the next pair: the pair after becomes word 0
                if (pair_next != pair_now) begin
                    hold_a <= i_a_data;
                    hold_b <= i_b_data;
                end
                pos         <= pos_next;
                pos_next    <= pos_next + scaler_pkg::step_position(line_step);
                pixel_count <= pixel_count + 10'd1;
                if (pixel_count == i_out_width - 10'd1) begin
                    walk_state <= WALK_IDLE;
                end
            end
        endcase
    end
end

// ============================================================ stage 1: taps
// the top and bottom lines' words 0 and 1
wire line_store_pkg::pair_t top0 = line_top_in_b ? hold_b   : hold_a;
wire line_store_pkg::pair_t top1 = line_top_in_b ? i_b_data : i_a_data;
wire line_store_pkg::pair_t bot0 = line_top_in_b ? hold_a   : hold_b;
wire line_store_pkg::pair_t bot1 = line_top_in_b ? i_a_data : i_b_data;

// the position: its pixel (of a position that isn't negative) and how far past it
wire [10:0] pixel      = scaler_pkg::whole_part(pos);
wire [5:0]  fraction   = scaler_pkg::fraction64(pos);
wire        odd        = pixel[0];
wire        off_line   = (pos < 0) || (pixel >= line_src_width);
wire        last_pixel = (pixel + 11'd1 >= line_src_width);
// chroma is shared by a pair, so each pixel takes its own pair's Cb and Cr. With
// i_chroma_on the second pixel of a pair takes the mean of its pair's and the next
// pair's (4:2:2 chroma belongs to the pair's first pixel), where the next pair exists
wire [10:0] pair_first_pixel   = pixel - odd;
wire        next_pair_exists   = (pair_first_pixel + 11'd2 < line_src_width);
wire        interpolate_chroma = i_chroma_on && next_pair_exists;

// the horizontal weight, of the pixel after the position (scaler_pkg has the sharp
// weight)
logic [4:0] hweight;
always_comb begin : horizontal_weight
    if (last_pixel) begin
        hweight = 5'd0;
    end else if (line_nearest) begin
        hweight = scaler_pkg::nearest_weight(fraction);
    end else begin
        hweight = scaler_pkg::sharp_weight(fraction, line_hsharp);
    end
end

always_ff @(posedge i_clk) begin : stage1_taps
    s1_de      <= (walk_state == WALK_PIXELS) && !i_kill;
    s1_black   <= line_black || off_line;
    s1_top_y0  <= luma_tap0(top0, odd);
    s1_top_y1  <= luma_tap1(top0, top1, odd);
    s1_top_cb0 <= chroma_tap0(top0.cb, top1.cb, odd, interpolate_chroma);
    s1_top_cb1 <= chroma_tap1(top0.cb, top1.cb, odd, interpolate_chroma);
    s1_top_cr0 <= chroma_tap0(top0.cr, top1.cr, odd, interpolate_chroma);
    s1_top_cr1 <= chroma_tap1(top0.cr, top1.cr, odd, interpolate_chroma);
    s1_bot_y0  <= luma_tap0(bot0, odd);
    s1_bot_y1  <= luma_tap1(bot0, bot1, odd);
    s1_bot_cb0 <= chroma_tap0(bot0.cb, bot1.cb, odd, interpolate_chroma);
    s1_bot_cb1 <= chroma_tap1(bot0.cb, bot1.cb, odd, interpolate_chroma);
    s1_bot_cr0 <= chroma_tap0(bot0.cr, bot1.cr, odd, interpolate_chroma);
    s1_bot_cr1 <= chroma_tap1(bot0.cr, bot1.cr, odd, interpolate_chroma);
    s1_hweight <= hweight;
    s1_vweight <= line_weight;
end

// ============================================================ stage 2: horizontal blend
always_ff @(posedge i_clk) begin : stage2_horizontal
    s2_de      <= s1_de && !i_kill;
    s2_black   <= s1_black;
    s2_top_y   <= blend(s1_top_y0,  s1_top_y1,  s1_hweight);
    s2_top_cb  <= blend(s1_top_cb0, s1_top_cb1, s1_hweight);
    s2_top_cr  <= blend(s1_top_cr0, s1_top_cr1, s1_hweight);
    s2_bot_y   <= blend(s1_bot_y0,  s1_bot_y1,  s1_hweight);
    s2_bot_cb  <= blend(s1_bot_cb0, s1_bot_cb1, s1_hweight);
    s2_bot_cr  <= blend(s1_bot_cr0, s1_bot_cr1, s1_hweight);
    s2_vweight <= s1_vweight;
end

// ============================================================ stage 3: vertical blend
always_ff @(posedge i_clk) begin : stage3_vertical
    s3_de    <= s2_de && !i_kill;
    s3_black <= s2_black;
    s3_y     <= blend(s2_top_y,  s2_bot_y,  s2_vweight);
    s3_cb    <= blend(s2_top_cb, s2_bot_cb, s2_vweight);
    s3_cr    <= blend(s2_top_cr, s2_bot_cr, s2_vweight);
end

// ============================================================ colour adjust, 3 stages
colour_adj u_colour_adj (
    .i_clk        (i_clk),
    .i_de         (s3_de),
    .i_black      (s3_black),
    .i_y          (s3_y),
    .i_cb         (s3_cb),
    .i_cr         (s3_cr),
    .i_kill       (i_kill),
    .i_contrast   (line_dark ? i_luma_dark : i_luma_bright),
    .i_saturation (line_dark ? i_chroma_dark : i_chroma_bright),
    .i_gamma      (i_gamma),
    .o_de         (adj_de),
    .o_black      (adj_black),
    .o_y          (adj_y),
    .o_cb         (adj_cb),
    .o_cr         (adj_cr)
);

// ============================================================ stage 4: colour products
always_ff @(posedge i_clk) begin : stage4_products
    s4_de      <= adj_de && !i_kill;
    s4_black   <= adj_black;
    s4_y_term  <= math_pkg::times_const_signed(adj_y, Y_TO_RGB) - RGB_OFFSET;
    s4_cr_to_r <= math_pkg::times_const_signed(adj_cr, CR_TO_R);
    s4_cr_to_g <= math_pkg::times_const_signed(adj_cr, CR_TO_G);
    s4_cb_to_g <= math_pkg::times_const_signed(adj_cb, CB_TO_G);
    s4_cb_to_b <= math_pkg::times_const_signed(adj_cb, CB_TO_B);
end

// ============================================================ stage 5: sums, clipped
wire signed [17:0] red_sum   = (s4_y_term + s4_cr_to_r) >>> COEFF_SHIFT;
wire signed [17:0] green_sum = (s4_y_term - s4_cr_to_g - s4_cb_to_g) >>> COEFF_SHIFT;
wire signed [17:0] blue_sum  = (s4_y_term + s4_cb_to_b) >>> COEFF_SHIFT;

always_ff @(posedge i_clk) begin : stage5_rgb
    s5_de  <= s4_de && !i_kill;
    s5_rgb <= s4_black ? 24'd0 : {clip(red_sum), clip(green_sum), clip(blue_sum)};
end

// ============================================================ stage 6: colour temperature
// the gains are at most 1, so nothing clips; a gain of 1 passes the picture bit for bit
wire [7:0] s5_red   = s5_rgb[23:16];
wire [7:0] s5_green = s5_rgb[15:8];
wire [7:0] s5_blue  = s5_rgb[7:0];
// each product in its full width, then back from 256ths
wire [16:0] red_product   = s5_red   * i_temp_red;
wire [16:0] green_product = s5_green * i_temp_green;
wire [16:0] blue_product  = s5_blue  * i_temp_blue;
wire [7:0]  s6_red        = red_product   >> colour_pkg::TEMP_SHIFT;
wire [7:0]  s6_green      = green_product >> colour_pkg::TEMP_SHIFT;
wire [7:0]  s6_blue       = blue_product  >> colour_pkg::TEMP_SHIFT;

always_ff @(posedge i_clk) begin : stage6_colour_temp
    s6_de  <= s5_de && !i_kill;
    s6_rgb <= {s6_red, s6_green, s6_blue};
end

// combinational: the read address
assign o_a_slot = line_slot_a;
assign o_b_slot = line_slot_b;
assign o_a_pair = read_pair;
assign o_b_pair = read_pair;
assign o_de     = s6_de;
assign o_rgb    = s6_rgb;

endmodule
