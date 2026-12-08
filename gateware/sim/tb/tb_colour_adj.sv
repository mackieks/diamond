// -----------------------------------------------------------------------------
// tb_colour_adj: colour_adj against its formulas
//
// 20 000 random pixels with random contrast, saturation and gamma settings. Each set is
// held for 4 clocks (in the design the settings don't change within a line), and the
// output is written to sim/work/cadj/out.txt once the module's 3 clocks of latency have
// passed. sim/colour_adj_check.py recomputes every line of that file from the formulas
//
// run: sim/run_units.sh colour_adj
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_colour_adj;

localparam integer VECTORS = 20000;

// ---- clock
logic clk = 1'b0;
always #10 clk = ~clk;

// ---- the module under test
logic [7:0]        y = 8'd0, cb = 8'd0, cr = 8'd0;
logic [8:0]        contrast = 9'd128, saturation = 9'd128;      // 128 = 1.0
logic signed [8:0] gamma = 9'sd0;
wire               out_de, out_blank;
wire signed [17:0] out_y, out_cb, out_cr;

colour_adj dut (
    .i_clk        (clk),
    .i_kill       (1'b0),
    .i_de         (1'b1),
    .i_black        (1'b0),
    .i_y          (y),
    .i_cb         (cb),
    .i_cr         (cr),
    .i_contrast   (contrast),
    .i_saturation (saturation),
    .i_gamma      (gamma),
    .o_de         (out_de),
    .o_black        (out_blank),
    .o_y          (out_y),
    .o_cb         (out_cb),
    .o_cr         (out_cr)
);

// ---- the vectors
integer i, file;

initial begin
    file = $fopen("sim/work/cadj/out.txt", "w");
    for (i = 0; i < VECTORS; i = i + 1) begin
        y  = $random;
        cb = $random;
        cr = $random;
        // every few vectors a setting sits at its neutral value, so that some vectors have
        // all three neutral: there the output must be the input exactly
        contrast   = (i % 7 == 0) ? 9'd128 : ($random & 9'h0FF);
        // saturation up to 3.99 (the design uses up to 3.0); gamma -149 .. 149 (the design:
        // -149 .. 124)
        saturation = (i % 5 == 0) ? 9'd128 : ($random & 9'h1FF);
        gamma      = (i % 3 == 0) ? 9'sd0 : ($random % 150);
        repeat (4) @(posedge clk);
        #1;
        $fwrite(file, "%0d %0d %0d %0d %0d %0d %0d %0d %0d\n", y, cb, cr, contrast, saturation, gamma,
                out_y, out_cb, out_cr);
    end
    $fclose(file);
    $finish;
end

endmodule
