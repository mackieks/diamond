// -----------------------------------------------------------------------------
// tb_m2: the input side, from the VI bus to the line store
//
//   vi_script_gen -> gc_decoder -> in_timing -> line_store
//
// The VI bus comes from a raster script made from a hardware capture
// (sim/gen/script_from_records.py), so the fields are real ones: mode changes, phase
// shifts, cinematic modes
//
// what it prints, for sim/run_m2.sh to check:
//   FLD ...     every field report of in_timing, compared there with the capture's
//               record of the same field and with a model of in_timing's classification
//   LINE ...    a stored pair that differs from the generator's pattern (the first 10)
//   LINES ...   how many stored lines were read back and how many pairs were wrong
// Every stored line is read back through the line store's read port on the panel's clock
//
//   +SCRIPT=<script.txt>
//
// run: sim/run_m2.sh
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_m2;

localparam integer QUEUE_DEPTH = 64;            // lines waiting to be read back, at most

// ---- clocks: VClock 54 MHz, the panel's read clock 31.5 MHz
logic vclk = 1'b0;
always #9.259 vclk = ~vclk;
logic rclk = 1'b0;
always #15.873 rclk = ~rclk;

// ============================================================ the chain under test
wire [7:0]  vdata;
wire        csel, script_done;
wire [15:0] script_field;                       // the field the generator is sending

vi_script_gen u_script (
    .i_vclk  (vclk),
    .o_vdata (vdata),
    .o_csel  (csel),
    .o_done  (script_done),
    .o_field (script_field)
);

wire        pix_ce, pix_is_cb, pix_de, pix_hs, pix_vs, pix_field;
wire        is_progressive, is_30khz, is_pal;
wire [7:0]  pix_y, pix_c, pix_flags;

gc_decoder u_decoder (
    .i_vclk           (vclk),
    .i_vdata          (vdata),
    .i_csel           (csel),
    .o_pix_ce         (pix_ce),
    .o_pix_y          (pix_y),
    .o_pix_c          (pix_c),
    .o_pix_is_cb      (pix_is_cb),
    .o_pix_de         (pix_de),
    .o_pix_hs         (pix_hs),
    .o_pix_vs         (pix_vs),
    .o_pix_field      (pix_field),
    .o_pix_flags      (pix_flags),
    .o_is_progressive (is_progressive),
    .o_is_30khz       (is_30khz),
    .o_is_pal         (is_pal)
);

wire [9:0]  src_line;
wire [2:0]  field_id;
wire        field_start;
wire        report_valid, report_mixed, report_vs_mid, report_30khz, report_prog, report_pal;
wire        report_field_bit, report_cadence_fault;
wire [9:0]  report_lines, report_first_line, report_active, report_de_start, report_de_width;
wire [11:0] report_line_vclks, report_vs_offset;
wire        blank, interlaced, stable;

in_timing u_in_timing (
    .i_vclk                 (vclk),
    .i_pix_ce               (pix_ce),
    .i_pix_de               (pix_de),
    .i_pix_hs               (pix_hs),
    .i_pix_vs               (pix_vs),
    .i_pix_flags            (pix_flags),
    .i_is_30khz             (is_30khz),
    .i_cadence_error        (1'b0),
    .o_src_line             (src_line),
    .o_field_id             (field_id),
    .o_field_start          (field_start),
    .o_report_valid         (report_valid),
    .o_report_lines         (report_lines),
    .o_report_line_vclks    (report_line_vclks),
    .o_report_mixed         (report_mixed),
    .o_report_vs_offset     (report_vs_offset),
    .o_report_vs_mid        (report_vs_mid),
    .o_report_first_line    (report_first_line),
    .o_report_active        (report_active),
    .o_report_de_start      (report_de_start),
    .o_report_de_width      (report_de_width),
    .o_report_30khz         (report_30khz),
    .o_report_prog          (report_prog),
    .o_report_pal           (report_pal),
    .o_report_field_bit     (report_field_bit),
    .o_report_cadence_fault (report_cadence_fault),
    .o_blank                (blank),
    .o_interlaced           (interlaced),
    .o_stable               (stable)
);

wire        line_done;
wire [4:0]  done_slot;
wire [9:0]  done_line;
wire [8:0]  done_pairs;
wire [7:0]  dropped_px;
logic [3:0] a_slot = 4'd0, b_slot = 4'd0;
logic [8:0] a_pair = 9'd0, b_pair = 9'd0;
wire [31:0] a_data, b_data;

line_store u_line_store (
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

// ============================================================ field reports
// in_timing's report outputs are registers: they hold the report the clock after
// o_report_valid
logic report_valid_q = 1'b0;

always @(posedge vclk) begin
    report_valid_q <= report_valid;
    if (report_valid_q) begin
        $display("FLD %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                 report_lines, report_line_vclks, report_mixed, report_vs_offset, report_vs_mid,
                 report_first_line, report_active, report_de_start, report_de_width, report_30khz,
                 report_prog, report_pal, report_field_bit, report_cadence_fault, blank, interlaced,
                 stable, script_field);
    end
end

// ============================================================ reading the lines back
// each written line goes into a queue on VClock and is read and checked on the read clock
integer      queue_written = 0, queue_read = 0, lines_checked = 0, pair_errors = 0, pair, field;
logic [4:0]  queue_slot  [0:QUEUE_DEPTH-1];
logic [9:0]  queue_line  [0:QUEUE_DEPTH-1];
logic [8:0]  queue_pairs [0:QUEUE_DEPTH-1];
logic [15:0] queue_field [0:QUEUE_DEPTH-1];
logic [31:0] got, want;
logic [4:0]  slot;
logic [9:0]  line;

// Lines from before the script's first field aren't checked: the decoder's start-up can
// give a one-pixel DE fragment, which the line store keeps as a pair of its own. The
// capture's field numbers wrap, so a later field may be number 0: once started, stay
// started
logic script_started = 1'b0;

always @(posedge vclk) begin
    if (script_field != 16'd0) begin
        script_started <= 1'b1;
    end
end

always @(posedge vclk) begin
    if (line_done && script_started) begin
        queue_slot[queue_written % QUEUE_DEPTH]  = done_slot;
        queue_line[queue_written % QUEUE_DEPTH]  = done_line;
        queue_pairs[queue_written % QUEUE_DEPTH] = done_pairs;
        queue_field[queue_written % QUEUE_DEPTH] = script_field;
        queue_written = queue_written + 1;
    end
end

// a slot's low bit is its bank (0: A, 1: B), the rest its number in the bank
initial begin
    forever begin
        @(posedge rclk);
        if (queue_read < queue_written) begin
            if (queue_written - queue_read > 8) begin
                $display("ERROR read-back fell behind");
                $finish;
            end
            field = queue_field[queue_read % QUEUE_DEPTH];
            slot  = queue_slot[queue_read % QUEUE_DEPTH];
            line  = queue_line[queue_read % QUEUE_DEPTH];
            for (pair = 0; pair < queue_pairs[queue_read % QUEUE_DEPTH]; pair = pair + 1) begin
                #1;
                if (slot[0]) begin
                    b_slot = slot[4:1];
                    b_pair = pair;
                end else begin
                    a_slot = slot[4:1];
                    a_pair = pair;
                end
                @(posedge rclk);
                #1;
                got  = slot[0] ? b_data : a_data;
                // a pair is two pixels' Y, then their Cb and Cr
                want = {u_script.pattern_y(field, line, 2 * pair),
                        u_script.pattern_y(field, line, 2 * pair + 1),
                        u_script.pattern_c(field, line, 2 * pair),
                        u_script.pattern_c(field, line, 2 * pair + 1)};
                if (got !== want) begin
                    pair_errors = pair_errors + 1;
                    if (pair_errors <= 10) begin
                        $display("LINE field %0d line %0d slot %0d pair %0d: got %h want %h",
                                 field, line, slot, pair, got, want);
                    end
                end
            end
            lines_checked = lines_checked + 1;
            queue_read    = queue_read + 1;
        end
    end
end

// ============================================================ the end
initial begin
    wait (script_done);
    #100_000;
    $display("LINES %0d checked, %0d pair errors, %0d dropped pixels", lines_checked, pair_errors,
             dropped_px);
    $finish;
end

endmodule
