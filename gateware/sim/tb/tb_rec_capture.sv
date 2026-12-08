// -----------------------------------------------------------------------------
// tb_rec_capture: the capture build (rec_capture_top) from its pins to GAO's readout
//
// The VI bus is driven onto the pins, through Gowin's models of the input delay and DDR
// cells. Every record is printed as it's taken (REC lines), and so is one GAO-style
// capture of the flight recorder's playback (GAO lines); sim/run_rec_capture.sh decodes
// both with tools/rec_decode.py and checks them against each other
//
//   +s480=<hex file> +l480=<clocks>   one 480p frame of stimulus, {CSel, VData} per VClock
//   +s240=<hex file> +l240=<clocks>   one 240p (15 kHz) frame
//   +GAO_LAT=n                        samples between GAO's trigger and its capture
//
// the scenario:
//   480p, 6 frames          the recorder arms
//   VI off for 50 ms        the bus at 0, CSel stuck: a timeout record, which triggers it
//   240p, 3 frames          with a KEY press in the middle
//   VClock stopped, 50 ms
//   480p, 3 frames          the recorder has frozen by the end
//   KEY                     re-arms it
// The top's SIM parameter makes the recorder small: a ring of 16, 12 played back, 3 kept
// from before the trigger
//
// REC lines: kind seq dt period lines active first line_min line_max de_width de_start
// vs_offset flags
//
// run: sim/run_rec_capture.sh
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_rec_capture;

localparam integer STIM_MAX    = 1_000_000;     // clocks of stimulus per frame at most
localparam integer GAO_SAMPLES = 16;            // one GAO capture: the ring's size here

// ---- VClock, 54 MHz, which the scenario can stop
logic vclk_running = 1'b1;
logic vclk = 1'b0;
always #9.259 vclk = vclk_running ? ~vclk : 1'b0;

// ---- the pins
logic [7:0] vdata = 8'h00;
logic       csel = 1'b0;
logic       key = 1'b1;                         // active low
wire        ran_led, led_75, led_76;

rec_capture_top #(
    .SIM (1)
) dut (
    .VClock  (vclk),
    .VData   (vdata),
    .CSel    (csel),
    .KEY     (key),
    .RAN_LED (ran_led),
    .LED_75  (led_75),
    .LED_76  (led_76)
);

// Gowin's primitives want a global set / reset
GSR GSR (.GSRI(1'b1));

// ---- stimulus
logic [8:0]    stim_480p [0:STIM_MAX-1];
logic [8:0]    stim_240p [0:STIM_MAX-1];
logic [1023:0] file_480p, file_240p;
integer        len_480p, len_240p, i, frame;

// ---- every record, as the flight recorder takes it
always @(posedge dut.osc) begin
    if (dut.record_valid) begin
        $display("REC %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                 dut.record.kind, dut.record.seq, dut.record.dt, dut.record.timing.period,
                 dut.record.timing.lines, dut.record.timing.active_lines, dut.record.timing.first_active,
                 dut.record.timing.line_min, dut.record.timing.line_max, dut.record.timing.de_width,
                 dut.record.timing.de_start, dut.record.timing.vs_offset, dut.record.flags);
    end
end

// ---- a model of GAO: from the rise of g_first (plus the latency), GAO_SAMPLES samples
// of {g_first, g_valid, g_ent}, once
integer gao_latency = 0, plusarg_value;
integer gao_sample = -1;                        // -1: not capturing
integer gao_wait = 0;
logic   g_first_q = 1'b0, gao_done = 1'b0;

always @(posedge dut.osc) begin
    g_first_q <= dut.g_first;
    if (!gao_done && gao_sample < 0 && dut.g_first && !g_first_q) begin
        gao_sample = 0;
        gao_wait   = gao_latency;
    end
    if (gao_sample >= 0) begin
        if (gao_wait > 0) begin
            gao_wait = gao_wait - 1;
        end else begin
            $display("GAO %0d %0d %h", dut.g_first, dut.g_valid, dut.g_ent);
            gao_sample = gao_sample + 1;
            if (gao_sample == GAO_SAMPLES) begin
                gao_sample = -1;
                gao_done   = 1'b1;
            end
        end
    end
end

initial begin
    if ($value$plusargs("GAO_LAT=%d", plusarg_value)) begin
        gao_latency = plusarg_value;
    end
end

// ---- tasks
// frames of 480p (lines = 480) or 240p (anything else)
task play(input integer lines, input integer frames);
    begin
        for (frame = 0; frame < frames; frame = frame + 1) begin
            for (i = 0; i < (lines == 480 ? len_480p : len_240p); i = i + 1) begin
                @(posedge vclk);
                #4;
                {csel, vdata} = (lines == 480) ? stim_480p[i] : stim_240p[i];
            end
        end
    end
endtask

// ---- the test
initial begin
    if (!$value$plusargs("s480=%s", file_480p) || !$value$plusargs("l480=%d", len_480p) ||
        !$value$plusargs("s240=%s", file_240p) || !$value$plusargs("l240=%d", len_240p)) begin
        $display("need +s480 +l480 +s240 +l240");
        $finish;
    end
    $readmemh(file_480p, stim_480p, 0, len_480p - 1);
    $readmemh(file_240p, stim_240p, 0, len_240p - 1);

    // enough steady fields after the start-up field for the recorder to arm
    $display("MARK 480p");
    play(480, 6);
    if (dut.recorder_state != rec_pkg::BB_ARMED) begin
        $display("ERROR recorder not armed (state %0d)", dut.recorder_state);
    end

    // CSel stays where it is
    $display("MARK VI off 50 ms");
    @(posedge vclk);
    #4;
    vdata = 8'h00;
    #50_000_000;

    $display("MARK 240p");
    fork
        play(240, 3);
        begin
            #25_000_000;
            key = 1'b0;
            #50_000;
            key = 1'b1;
        end
    join

    $display("MARK VClock stopped 50 ms");
    vclk_running = 1'b0;
    #50_000_000;
    vclk_running = 1'b1;

    $display("MARK 480p");
    play(480, 3);
    #100_000;
    if (dut.recorder_state != rec_pkg::BB_FROZEN) begin
        $display("ERROR recorder not frozen (state %0d)", dut.recorder_state);
    end
    if (!gao_done) begin
        $display("ERROR no GAO replay captured");
    end
    if (!(dut.LED_76 && !dut.LED_75)) begin
        $display("ERROR LEDs %b%b in FROZEN", dut.LED_75, dut.LED_76);
    end

    // KEY re-arms
    key = 1'b0;
    #50_000;
    key = 1'b1;
    #50_000;
    if (dut.recorder_state != rec_pkg::BB_WAIT) begin
        $display("ERROR KEY did not re-arm (state %0d)", dut.recorder_state);
    end
    $display("MARK end");
    $finish;
end

endmodule
