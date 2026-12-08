// -----------------------------------------------------------------------------
// tb_rec_blackbox: the flight recorder on its own, with a long made-up record stream
//
// the stream:
//   1. a chaotic start: every record different, so the ring fills and wraps and the
//      recorder never arms
//   2. a steady stretch: it arms
//   3. random modes until it freezes: progressive runs (A A A), interlaced runs
//      (A B A B), single odd records (timeouts) and KEY markers
//
// Every record is printed as it goes in (REC lines), and so is one GAO-style capture of
// the playback (GAO lines). sim/run_rec_blackbox.sh expands the playback with
// tools/rec_decode.py and compares it with the records it should hold
//
//   +SEED=n      random seed
//   +GAO_LAT=n   samples between GAO's trigger and the start of its capture
//
// run: sim/run_rec_blackbox.sh
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_rec_blackbox;

// the recorder's sizes here: REPLAY_MAX must leave room for 2 x LEAD in the ring
localparam integer ADDR_BITS = 6, REPLAY_MAX = 48, PRE = 16, LEAD = 8, ARM_RECORDS = 4;
localparam integer GAO_SAMPLES = 1 << ADDR_BITS;    // what one GAO capture holds

// ---- clock: the 25 MHz oscillator
logic clk = 1'b0;
always #20 clk = ~clk;

// ---- the module under test
logic             record_valid = 1'b0;
rec_pkg::record_t record = '0;
logic             rearm = 1'b0;
wire [1:0]        state;
wire              g_first, g_valid;
wire [176:0]      g_ent;

rec_blackbox #(
    .ADDR_BITS    (ADDR_BITS),
    .REPLAY_MAX   (REPLAY_MAX),
    .PRE          (PRE),
    .LEAD         (LEAD),
    .ARM_RECORDS  (ARM_RECORDS),
    .POST_RECORDS (4095)
) dut (
    .i_clk          (clk),
    .i_record_valid (record_valid),
    .i_record       (record),
    .i_ext          (16'd0),
    .i_rearm        (rearm),
    .o_state        (state),
    .o_first        (g_first),
    .o_valid        (g_valid),
    .o_entry        (g_ent)
);

integer     seed = 1, gao_latency = 0, n, runs, mode, run_length;
logic [5:0] seq = 6'd0;

// ---- one record
// A record of the given mode (0 to 7) and interlace phase. The mode sets the timing and
// three flags; KEY held and the field bit are random, and the recorder must ignore them
task send(input rec_pkg::record_kind_t kind, input integer mode_number, input integer phase);
    logic key_held, field;
    begin
        key_held = $random(seed) & 1;
        field    = $random(seed) & 1;

        record.kind                = kind;
        record.seq                 = seq;
        record.dt                  = 20'd400000 + ($random(seed) & 255);
        record.timing.period       = 900000 + mode_number * 1000 + phase;
        record.timing.lines        = 262 + phase;
        record.timing.active_lines = 240 + mode_number;
        record.timing.first_active = 10'd19;
        record.timing.line_min     = 12'd3432;
        record.timing.line_max     = 3432 + mode_number;
        record.timing.de_width     = 10'd640;
        record.timing.de_start     = 10'd161;
        record.timing.vs_offset    = phase ? 12'd1716 : 12'd3432;
        record.flags.vclk_alive    = 1'b1;
        record.flags.key_held      = key_held;
        record.flags.csel_stalled  = 1'b0;
        record.flags.cadence_fault = 1'b0;
        record.flags.bus_30khz     = mode_number[0];
        record.flags.field         = field;
        record.flags.pal           = mode_number[1];
        record.flags.progressive   = mode_number[2];

        @(posedge clk);
        record_valid <= 1'b1;
        @(posedge clk);
        record_valid <= 1'b0;
        $display("REC %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                 record.kind, record.seq, record.dt, record.timing.period, record.timing.lines,
                 record.timing.active_lines, record.timing.first_active, record.timing.line_min,
                 record.timing.line_max, record.timing.de_width, record.timing.de_start,
                 record.timing.vs_offset, record.flags);
        seq = seq + 6'd1;
        repeat (150) @(posedge clk);
    end
endtask

// ---- a model of GAO: from the rise of g_first (plus the latency), GAO_SAMPLES samples,
// once
integer gao_sample = -1;                    // -1: not capturing
integer gao_wait = 0;
logic   g_first_q = 1'b0, gao_done = 1'b0;

always @(posedge clk) begin
    g_first_q <= g_first;
    if (!gao_done && gao_sample < 0 && g_first && !g_first_q) begin
        gao_sample = 0;
        gao_wait   = gao_latency;
    end
    if (gao_sample >= 0) begin
        if (gao_wait > 0) begin
            gao_wait = gao_wait - 1;
        end else begin
            $display("GAO %0d %0d %h", g_first, g_valid, g_ent);
            gao_sample = gao_sample + 1;
            if (gao_sample == GAO_SAMPLES) begin
                gao_sample = -1;
                gao_done   = 1'b1;
            end
        end
    end
end

// ---- the test
initial begin
    if ($value$plusargs("SEED=%d", n)) begin
        seed = n;
    end
    if ($value$plusargs("GAO_LAT=%d", n)) begin
        gao_latency = n;
    end

    // 1. a chaotic start
    for (n = 0; n < 90; n = n + 1) begin
        send(rec_pkg::REC_VSYNC, n % 8, n % 3);
    end
    if (state != rec_pkg::BB_WAIT) begin
        $display("ERROR armed during chaos (state %0d)", state);
    end

    // 2. steady progressive video
    for (n = 0; n < ARM_RECORDS + 3; n = n + 1) begin
        send(rec_pkg::REC_VSYNC, 5, 0);
    end
    if (state != rec_pkg::BB_ARMED) begin
        $display("ERROR not armed (state %0d)", state);
    end

    // 3. random runs until it freezes
    runs = 0;
    while (state != rec_pkg::BB_FROZEN && runs < 400) begin
        mode       = $random(seed) & 7;
        run_length = 1 + (($random(seed) & 32'h7fffffff) % 12);
        case (($random(seed) & 32'h7fffffff) % 6)
            0: begin
                send(rec_pkg::REC_KEY, 0, 0);
            end
            1: begin
                send(rec_pkg::REC_TIMEOUT, 7, 0);
            end
            2, 3: begin
                // a progressive run
                for (n = 0; n < run_length; n = n + 1) begin
                    send(rec_pkg::REC_VSYNC, mode, 0);
                end
            end
            default: begin
                // an interlaced run
                for (n = 0; n < 2 * run_length; n = n + 1) begin
                    send(rec_pkg::REC_VSYNC, mode, n & 1);
                end
            end
        endcase
        runs = runs + 1;
    end
    if (state != rec_pkg::BB_FROZEN) begin
        $display("ERROR never froze");
    end

    repeat (400) @(posedge clk);
    if (!gao_done) begin
        $display("ERROR no GAO capture");
    end

    // re-arm
    rearm <= 1'b1;
    @(posedge clk);
    rearm <= 1'b0;
    @(posedge clk);
    @(posedge clk);
    if (state != rec_pkg::BB_WAIT) begin
        $display("ERROR rearm (state %0d)", state);
    end
    $display("MARK end");
    $finish;
end

endmodule
