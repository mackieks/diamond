// -----------------------------------------------------------------------------
// udiv: unsigned divider, one quotient bit per clock
//
// clock: i_clk, whichever domain instances it (out_ctrl and osd_status: clk_lcd)
//
// latency: o_done pulses NUMERATOR_BITS clocks after i_start; o_quotient and
// o_remainder then hold until the next i_start
//
// how it works: long division in binary, the way it's done on paper. Each clock shifts
// the next numerator bit into the partial remainder and subtracts the divisor if it
// fits; whether it fit is the next quotient bit, which moves into the place the
// numerator bit left. A divisor of 0 gives a quotient of all ones
// -----------------------------------------------------------------------------

module udiv #(
    parameter NUMERATOR_BITS = 32,      // of the numerator and the quotient
    parameter DIVISOR_BITS   = 16       // of the divisor and the remainder
)(
    input  wire                      i_clk,

    input  wire                      i_start,       // loads i_numerator and i_divisor
    input  wire [NUMERATOR_BITS-1:0] i_numerator,
    input  wire [DIVISOR_BITS-1:0]   i_divisor,

    // valid from the o_done pulse until the next i_start
    output wire [NUMERATOR_BITS-1:0] o_quotient,
    output wire [DIVISOR_BITS-1:0]   o_remainder,
    output wire                      o_busy,
    output wire                      o_done         // one clock
);

// ---- division state
// the numerator bits still to use, then the quotient
logic [NUMERATOR_BITS-1:0] num_quot  = {NUMERATOR_BITS{1'b0}};
logic [DIVISOR_BITS:0]     remainder = {(DIVISOR_BITS+1){1'b0}};
logic [DIVISOR_BITS-1:0]   divisor   = {DIVISOR_BITS{1'b0}};
logic [6:0]                bits_left = 7'd0;
logic                      busy_r    = 1'b0;
logic                      done_r    = 1'b0;

// one step: bring down the next numerator bit, then try the subtraction
wire [DIVISOR_BITS:0] shifted = {remainder[DIVISOR_BITS-1:0], num_quot[NUMERATOR_BITS-1]};
wire [DIVISOR_BITS:0] diff    = shifted - divisor;
wire                  fits    = !diff[DIVISOR_BITS];    // no borrow

always_ff @(posedge i_clk) begin : divide
    done_r <= 1'b0;
    if (i_start) begin
        num_quot  <= i_numerator;
        divisor   <= i_divisor;
        remainder <= {(DIVISOR_BITS+1){1'b0}};
        bits_left <= NUMERATOR_BITS;
        busy_r    <= 1'b1;
    end else if (busy_r) begin
        if (fits) begin
            remainder <= diff;
            num_quot  <= {num_quot[NUMERATOR_BITS-2:0], 1'b1};
        end else begin
            remainder <= shifted;
            num_quot  <= {num_quot[NUMERATOR_BITS-2:0], 1'b0};
        end
        bits_left <= bits_left - 7'd1;
        if (bits_left == 7'd1) begin
            busy_r <= 1'b0;
            done_r <= 1'b1;
        end
    end
end

assign o_quotient  = num_quot;
assign o_remainder = remainder[DIVISOR_BITS-1:0];
assign o_busy      = busy_r;
assign o_done      = done_r;

endmodule
