// -----------------------------------------------------------------------------
// tb_flash: settings_flash with Gowin's model of the user flash (FLASH608K)
//
// what it checks, in order:
//   1. a blank flash scans as "ready, nothing stored"
//   2. a record in the old format (from before the 640x480 panel variant was stored)
//      reads back with variant 0 and the neutral colour temperature
//   3. the first save: erase, program, and a rescan finds it
//   4. saving the same settings again is skipped
//   5. 130 more saves cross into the other page (an erase), and the newest record wins
//      after a rescan
//   6. a slot after the newest record that isn't erased makes the next save use the
//      other page
//
// the settings vector's fields are in src/osd/settings_layout.vh
//
// run: sim/run_units.sh flash
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_flash;

localparam integer FIRST_ROW  = 288;            // the first flash row of the settings pages
localparam integer LAST_ROW   = 304;            // one past their last row
localparam integer ROW_WORDS  = 64;
localparam [15:0]  MAGIC      = 16'hA55A;       // a record's first half word
localparam [31:0]  CHECK_SEED = 32'h5A5A5A5A;   // its check word is the other three, xor this
localparam [26:0]  OLD_FILLER = 27'h2F0FFEE;    // what the old format had above the settings

// ---- clock: the 25 MHz oscillator
logic clk = 1'b0;
always #20 clk = ~clk;

// ---- the module under test
logic        start = 1'b0, save = 1'b0;
logic [42:0] save_vec = 43'd0;
wire         ready, valid, busy;
wire [42:0]  vec;

settings_flash #(
    .SIM (1)
) dut (
    .i_clk           (clk),
    .i_start         (start),
    .o_ready         (ready),
    .o_valid         (valid),
    .o_settings      (vec),
    .i_save          (save),
    .i_save_settings (save_vec),
    .o_busy          (busy)
);

integer      errors = 0, i, row, word;
logic [42:0] old_vec;

// ---- tasks
// a valid settings vector that differs for every n
function [42:0] test_vector(input integer n);
    logic [3:0] contrast, bright, colour_temp;
    logic [5:0] scale;
    logic [1:0] variant;
    begin
        contrast    = n % 11;
        bright      = 1 + n % 10;
        scale       = n;
        colour_temp = n % 11;
        case (n % 3)
            1:       variant = 2'b01;
            2:       variant = 2'b10;
            default: variant = 2'b00;
        endcase
        // from the top: colour temperature, panel variant, controller, scanline modes,
        // scanlines, gamma, saturation, contrast, brightness, timeout, chroma, 800 panel,
        // scale
        test_vector = {colour_temp, variant, scale[1], 6'd3, 4'd5, 4'd5, 4'd5, contrast, bright, 2'd2,
                       1'b0, scale[0], scale};
    end
endfunction

// scan the flash again, as at power-on
task rescan;
    begin
        @(posedge clk);
        start <= 1'b1;
        @(posedge clk);
        start <= 1'b0;
        @(posedge clk);
        wait (!busy);
    end
endtask

task save_settings(input [42:0] v);
    begin
        @(posedge clk);
        save_vec <= v;
        save     <= 1'b1;
        @(posedge clk);
        save     <= 1'b0;
        @(posedge clk);
        wait (!busy);
    end
endtask

task check(input [42:0] expected, input [8*40-1:0] what);
    begin
        if (!valid || vec !== expected) begin
            errors = errors + 1;
            $display("ERROR %0s: valid %0d vec %h expected %h", what, valid, vec, expected);
        end else begin
            $display("ok %0s: %h", what, vec);
        end
    end
endtask

// ---- the test
initial begin
    // 1. a blank flash (the model starts unknown: make it erased)
    for (row = FIRST_ROW; row < LAST_ROW; row = row + 1) begin
        for (word = 0; word < ROW_WORDS; word = word + 1) begin
            dut.u_flash.MEM_DATA[row][word] = 32'd0;
        end
    end
    rescan;
    if (!ready || valid) begin
        errors = errors + 1;
        $display("ERROR blank scan: ready %0d valid %0d", ready, valid);
    end else begin
        $display("ok blank scan");
    end

    // 2. an old-format record in slot 0. Its variant bits (01 here) weren't stored
    old_vec = test_vector(4);
    dut.u_flash.MEM_DATA[FIRST_ROW][0] = {MAGIC, 16'd7};
    dut.u_flash.MEM_DATA[FIRST_ROW][1] = old_vec[31:0];
    dut.u_flash.MEM_DATA[FIRST_ROW][2] = {OLD_FILLER, old_vec[36:32]};
    dut.u_flash.MEM_DATA[FIRST_ROW][3] = {MAGIC, 16'd7} ^ old_vec[31:0] ^ {OLD_FILLER, old_vec[36:32]} ^
                                         CHECK_SEED;
    rescan;
    check({4'd5, 2'b00, old_vec[36:0]}, "old-format record: variant 0, temp 5");

    // 3. the first save
    for (word = 0; word < ROW_WORDS; word = word + 1) begin
        dut.u_flash.MEM_DATA[FIRST_ROW][word] = 32'd0;
    end
    rescan;
    save_settings(test_vector(1));
    rescan;
    check(test_vector(1), "first save");

    // 4. unchanged settings: no save, so never busy
    @(posedge clk);
    save_vec <= test_vector(1);
    save     <= 1'b1;
    @(posedge clk);
    save     <= 1'b0;
    @(posedge clk);
    if (busy) begin
        errors = errors + 1;
        $display("ERROR unchanged save not skipped");
    end else begin
        $display("ok unchanged save skipped");
    end

    // 5. enough saves to fill the page and move to the other one
    for (i = 2; i < 132; i = i + 1) begin
        save_settings(test_vector(i));
    end
    $display("best slot %0d", dut.best_slot);
    rescan;
    check(test_vector(131), "130 saves, page switch");
    if (dut.best_slot[7] != 1'b1) begin
        errors = errors + 1;
        $display("ERROR newest not in page 1");
    end

    // 6. spoil the slot after the newest record: the next save must go to page 0
    row  = FIRST_ROW + {dut.best_slot[7], dut.best_slot[6:4]};
    word = {dut.best_slot[3:0], 2'd0} + 4;
    if (word < ROW_WORDS) begin
        dut.u_flash.MEM_DATA[row][word] = 32'h12345678;
    end else begin
        dut.u_flash.MEM_DATA[row + 1][0] = 32'h12345678;
    end
    rescan;
    check(test_vector(131), "rescan with a dirty next slot");
    save_settings(test_vector(200));
    rescan;
    check(test_vector(200), "save after the dirty slot");
    if (dut.best_slot[7] != 1'b0) begin
        errors = errors + 1;
        $display("ERROR dirty slot: save not in the other page");
    end

    $display("RESULT: %0s", errors ? "FAIL" : "PASS");
    $finish;
end

endmodule
