// -----------------------------------------------------------------------------
// tb_line_store: lines that end on an unpaired Cb pixel
//
// The Wii's 670-pixel anamorphic mode starts DE on a Cr pixel, so a line can begin or
// end with half a chroma pair. Each line here is written into a slot that was first
// filled with a marker; afterwards every pair the scaler can read (pairs 0 to
// ceil(width / 2) - 1) must hold this line's pixels, never the marker
//
//   line 0: Cb first, 670 pixels   335 pairs (the ordinary case)
//   line 1: Cr first, 670 pixels   the first pixel is dropped; 334 pairs and the last Cb
//   line 2: Cb first, 671 pixels   335 pairs and the last Cb
//
// run: sim/run_units.sh line_store
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_line_store;

localparam [31:0] MARKER      = 32'hDEADBEEF;   // what a slot holds before its line is written
localparam [7:0]  CB_VALUE    = 8'd100;         // the chroma the lines carry
localparam [7:0]  CR_VALUE    = 8'd150;
localparam integer SLOT_PAIRS = 384;            // pairs per slot (line_store.sv)
localparam integer MEM_WORDS  = 2048;           // words in one of its memories

// ---- clocks: VClock for writing, the panel clock for reading
logic vclk = 1'b0, rclk = 1'b0;
always #9 vclk = ~vclk;
always #16 rclk = ~rclk;

// ---- the module under test
logic        pix_ce = 1'b0, pix_de = 1'b0, pix_is_cb = 1'b0;
logic [7:0]  pix_y = 8'd0, pix_c = 8'd0;
logic [9:0]  src_line = 10'd0;
wire         line_done;
wire [4:0]   done_slot;
wire [9:0]   done_line;
wire [8:0]   done_pairs;
wire [7:0]   dropped_px;
logic [3:0]  a_slot = 4'd0, b_slot = 4'd0;
logic [8:0]  a_pair = 9'd0, b_pair = 9'd0;
wire [31:0]  a_data, b_data;

line_store dut (
    .i_vclk       (vclk),
    .i_pix_ce     (pix_ce),
    .i_pix_de     (pix_de),
    .i_pix_is_cb  (pix_is_cb),
    .i_pix_y      (pix_y),
    .i_pix_c      (pix_c),
    .i_src_line   (src_line),
    .o_line_done  (line_done),
    .o_done_slot  (done_slot),
    .o_done_line  (done_line),
    .o_done_pairs (done_pairs),
    .o_dropped_px (dropped_px),
    .i_rclk       (rclk),
    .i_a_slot     (a_slot),
    .i_a_pair     (a_pair),
    .o_a_data     (a_data),
    .i_b_slot     (b_slot),
    .i_b_pair     (b_pair),
    .o_b_data     (b_data)
);

integer     errors = 0, i, k;
logic [8:0] pairs_written;                      // of the line that just ended

always @(posedge vclk) begin
    if (line_done) begin
        pairs_written <= done_pairs;
    end
end

// ---- tasks
// one pixel every 2 VClocks (a 30 kHz bus), the chroma alternating from first_cb
task send_line(input integer line, input integer width, input first_cb);
    begin
        src_line = line;
        for (i = 0; i < width + 8; i = i + 1) begin
            @(posedge vclk);
            pix_ce    <= 1'b1;
            pix_de    <= (i < width);
            pix_is_cb <= ((i % 2) == 0) ? first_cb : !first_cb;
            pix_y     <= 8'd16 + (i % 200);                             // 16 + the pixel's index
            pix_c     <= ((i % 2) == 0) ^ !first_cb ? CB_VALUE : CR_VALUE;
            @(posedge vclk);
            pix_ce    <= 1'b0;
        end
    end
endtask

// even lines go to bank A, odd lines to bank B; a line's slot is line / 2
task fill_marker(input integer line);
    begin
        for (k = 0; k < SLOT_PAIRS; k = k + 1) begin
            if (line % 2 == 0) begin
                if (line / 2 * SLOT_PAIRS + k < MEM_WORDS) begin
                    dut.mem_a0[line / 2 * SLOT_PAIRS + k] = MARKER;
                end
            end else begin
                if (line / 2 * SLOT_PAIRS + k < MEM_WORDS) begin
                    dut.mem_b0[line / 2 * SLOT_PAIRS + k] = MARKER;
                end
            end
        end
    end
endtask

task check_line(input integer line, input integer width, input integer expected_pairs,
                input [8*24-1:0] what);
    integer      readable, pair;
    logic [31:0] word;
    begin
        readable = (width + 1) / 2;             // the pairs the scaler can read
        if (pairs_written != expected_pairs) begin
            errors = errors + 1;
            $display("ERROR %0s: %0d pairs written, expected %0d", what, pairs_written, expected_pairs);
        end
        for (pair = 0; pair < readable; pair = pair + 1) begin
            @(posedge rclk);
            if (line % 2 == 0) begin
                a_slot <= line / 2;
                a_pair <= pair;
            end else begin
                b_slot <= line / 2;
                b_pair <= pair;
            end
            @(posedge rclk);
            @(posedge rclk);
            #1;
            word = (line % 2 == 0) ? a_data : b_data;
            if (word == MARKER || word[15:8] != CB_VALUE || word[7:0] != CR_VALUE) begin
                errors = errors + 1;
                $display("ERROR %0s: pair %0d of %0d = %h (stale or wrong chroma)", what, pair, readable,
                         word);
            end
        end
        $display("%0s %0s: %0d pairs written, %0d readable pairs checked (last %h)",
                 errors ? "--" : "ok", what, pairs_written, readable, word);
    end
endtask

// ---- the test
initial begin
    fill_marker(0);
    fill_marker(1);
    fill_marker(2);
    repeat (4) @(posedge vclk);

    send_line(0, 670, 1'b1);
    check_line(0, 670, 335, "Cb first, 670");

    send_line(1, 670, 1'b0);
    check_line(1, 670, 335, "Cr first, 670");

    send_line(2, 671, 1'b1);
    check_line(2, 671, 336, "Cb first, 671");

    $display("dropped_px %0d (the Cr-first line's first pixel)", dropped_px);
    $display("RESULT: %0s", errors ? "FAIL" : "PASS");
    $finish;
end

endmodule
