// -----------------------------------------------------------------------------
// status_number: prints a number for status_format: a value as decimal digits, with 0
// to 3 of them after a decimal point, one glyph per clock
//
// clock: i_clk is clk_lcd
//
// latency: a division of 34 clocks per digit, then the glyphs
//
// how it works:
//   1. divide the value by 10 until nothing is left: the remainders are the digits,
//      least significant first (the divider is osd_status's)
//   2. a number shows at least one digit before the point (0.05, not .05), so the digits
//      above the ones found are zero
//   3. the digits go out most significant first, with the point in its place. A digit's
//      glyph id is the digit itself
// -----------------------------------------------------------------------------

module status_number (
    input  wire        i_clk,
    input  wire        i_start,         // one clock: print i_value
    input  wire [15:0] i_value,
    input  wire [1:0]  i_decimals,      // digits after the point

    // ---- the divider (osd_status): the value / 10
    output wire        o_div_start,
    output wire [15:0] o_div_num,
    input  wire        i_div_done,
    input  wire [15:0] i_div_quot,
    input  wire [3:0]  i_div_rem,

    // ---- the glyphs, one per clock
    output wire        o_glyph_valid,
    output wire [5:0]  o_glyph,
    output wire        o_last           // ... and this is the last one
);

`include "osd_defs.vh"

typedef enum logic [2:0] {
    NUM_IDLE,
    NUM_DIVIDE,  // start: value / 10
    NUM_DIGIT,   // the remainder is the next digit
    NUM_PAD,     // zeros above the digits found
    NUM_EMIT     // digits out, most significant first
} number_state_t;

number_state_t number_state = NUM_IDLE;
logic [15:0]   num_value    = 16'd0;    // what's left to divide
logic [1:0]    decimals     = 2'd0;
// least significant first
logic [3:0]  digits [0:5] = '{4'd0, 4'd0, 4'd0, 4'd0, 4'd0, 4'd0};
logic [2:0]  digit_count  = 3'd0;    // digits found
logic [2:0]  digit_idx    = 3'd0;    // the digit going out
logic        point_sent   = 1'b0;    // the point went out before digit digit_idx
logic [15:0] div_num      = 16'd0;
logic        div_start    = 1'b0;

// a number shows at least decimals + 1 digits
wire [2:0] shown_digits = (digit_count > decimals) ? digit_count : decimals + 3'd1;
// the point goes out before the first digit after it
wire emitting  = (number_state == NUM_EMIT);
wire point_now = (decimals != 2'd0) && (digit_idx == decimals - 3'd1) && !point_sent;

always_ff @(posedge i_clk) begin : number_printer
    div_start <= 1'b0;
    case (number_state)
        NUM_IDLE: begin
            if (i_start) begin
                num_value    <= i_value;
                decimals     <= i_decimals;
                digit_count     <= 3'd0;
                number_state <= NUM_DIVIDE;
            end
        end
        NUM_DIVIDE: begin
            div_num      <= num_value;
            div_start    <= 1'b1;
            number_state <= NUM_DIGIT;
        end
        NUM_DIGIT: begin
            if (i_div_done) begin
                digits[digit_count] <= i_div_rem;
                digit_count         <= digit_count + 3'd1;
                num_value        <= i_div_quot;
                if (i_div_quot == 16'd0 || digit_count == 3'd5) begin
                    number_state <= NUM_PAD;
                end else begin
                    number_state <= NUM_DIVIDE;
                end
            end
        end
        NUM_PAD: begin
            for (int di = 0; di < 6; di = di + 1) begin
                if (di >= digit_count) begin
                    digits[di] <= 4'd0;
                end
            end
            digit_idx    <= shown_digits - 3'd1;
            number_state <= NUM_EMIT;
        end
        default: begin
            // NUM_EMIT (and the three values of number_state that aren't states)
            if (point_now) begin
                point_sent <= 1'b1;
            end else begin
                point_sent <= 1'b0;
                if (digit_idx == 3'd0) begin
                    number_state <= NUM_IDLE;
                end else begin
                    digit_idx <= digit_idx - 3'd1;
                end
            end
        end
    endcase
end

// ============================================================ outputs
assign o_div_start   = div_start;
assign o_div_num     = div_num;
assign o_glyph_valid = emitting;                                            // combinational
assign o_glyph       = point_now ? GLYPH_DOT : {2'd0, digits[digit_idx]};   // combinational
assign o_last        = emitting && !point_now && (digit_idx == 3'd0);       // combinational

endmodule
