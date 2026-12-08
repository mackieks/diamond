// -----------------------------------------------------------------------------
// math_pkg: a multiply by a constant that doesn't take a DSP block
//
// written as x * 23, GowinSynthesis puts a multiply by a constant into a DSP block
// (even with syn_dspstyle = "logic"), and this design has none to spare. These add one
// shifted copy of x for each set bit of the factor: with a constant factor that's a few
// adders, and unlike hand-written shifts it follows the constant when that changes
//
// the result is 32 bits; the assignment that takes it keeps the bits it has room for
// -----------------------------------------------------------------------------

package math_pkg;

// x * factor, both unsigned
function automatic [31:0] times_const(input [31:0] x, input [15:0] factor);
    times_const = 32'd0;
    for (int b = 0; b < 16; b = b + 1) begin
        if (factor[b]) begin
            times_const = times_const + (x << b);
        end
    end
endfunction

// x * factor for a signed x; the factor is never negative
function automatic signed [31:0] times_const_signed(input signed [31:0] x, input [15:0] factor);
    times_const_signed = 32'sd0;
    for (int b = 0; b < 16; b = b + 1) begin
        if (factor[b]) begin
            times_const_signed = times_const_signed + (x <<< b);
        end
    end
endfunction

endpackage
