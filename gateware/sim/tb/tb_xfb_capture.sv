// -----------------------------------------------------------------------------
// tb_xfb_capture: the frame-buffer capture build (xfb_capture_top) from its pins to
// GAO's readout
//
// a small made-up 30 kHz raster goes onto the VI pins (through Gowin's models of the
// input delay and DDR cells), and a model of the Wii's Joybus host onto GC_DATA. Every
// byte put on the bus is kept, so the capture GAO would read can be checked byte for
// byte against it
//
// the raster: 88 pixels a line (24 blanking, 64 active), 12 lines a frame (3 blanking),
// two VClocks a pixel: Y, then Cb or Cr. Blanking pixels are Y 0x00 and a flag byte
//
// the scenario:
//   1. plain frames; a normal controller poll (40 03 00) goes by
//   2. the "get ready" packet (7E 44 4C 43 ...): LED_75 (armed)
//   3. pattern frames, as wii/xfbtest draws them: line 3 is the signature (Y 0x20, but
//      0xD0 for pixels 16 .. 31; C 0x80), the active lines after it pattern: byte b of
//      line 3 + k is (b + 7 k) mod 256, a Y of 0x00 sent as 0x01
//   4. LED_76 (frozen). A model of GAO reads every window; the ring is put back
//      together and compared with the bytes sent; the header is checked
//   5. KEY arms again, without a signature: the timeout triggers
//
// run: sim/run_xfb_capture.sh
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_xfb_capture;

localparam integer SENT_MAX     = 200_000;
localparam integer LINE_PIXELS  = 88;
localparam integer BLANK_PIXELS = 24;
localparam integer FRAME_LINES  = 12;
localparam integer BLANK_LINES  = 3;
localparam integer HSYNC_PIXELS = 8;
localparam integer VSYNC_LINES  = 2;
localparam integer SIGNATURE_LINE = 3;

// ---- the pins
logic vclk = 1'b0;
always #9.259 vclk = ~vclk;
logic [7:0] vdata = 8'h00;
logic       csel  = 1'b0;
logic       key   = 1'b1;
logic       jb_low = 1'b0;                  // the console model pulls the line low
wire        gc_data;
assign gc_data = jb_low ? 1'b0 : 1'bz;
pullup (gc_data);
wire ran_led, led_75, led_76;

xfb_capture_top #(
    .SIM (1)
) dut (
    .VClock  (vclk),
    .VData   (vdata),
    .CSel    (csel),
    .KEY     (key),
    .RAN_LED (ran_led),
    .LED_75  (led_75),
    .LED_76  (led_76),
    .GC_DATA (gc_data)
);

GSR GSR (.GSRI(1'b1));

// ---- every sample put on the bus, {CSel, VData}
logic [8:0] sent [0:SENT_MAX-1];
integer     sent_count = 0;
integer     signature_sample = -1;          // where the signature line's active part began
logic       pattern_on = 1'b0;

// one pixel: two VClocks, Y then C; CSel flips with every pixel
task automatic pixel(input [7:0] y, input [7:0] c);
    begin
        @(posedge vclk); #4;
        csel  = !csel;
        vdata = y;
        sent[sent_count] = {csel, y};
        sent_count = sent_count + 1;
        @(posedge vclk); #4;
        vdata = c;
        sent[sent_count] = {csel, c};
        sent_count = sent_count + 1;
    end
endtask

// the flag byte: progressive, NTSC, HSync and VSync active low, CSync both
function automatic [7:0] flags(input hsync, input vsync);
    flags = {!(hsync || vsync), 1'b0, !vsync, !hsync, 2'b00, 1'b0, 1'b1};
endfunction

task automatic frame;
    integer l, p, b, k;
    logic [7:0] y, c;
    begin
        for (l = 0; l < FRAME_LINES; l = l + 1) begin
            for (p = 0; p < LINE_PIXELS; p = p + 1) begin
                if (p < BLANK_PIXELS || l < BLANK_LINES) begin
                    pixel(8'h00, flags(p < HSYNC_PIXELS, l < VSYNC_LINES));
                end else begin
                    b = 2 * (p - BLANK_PIXELS);
                    k = l - SIGNATURE_LINE;
                    if (!pattern_on) begin
                        y = 8'h60 + p[3:0];
                        c = 8'h80;
                    end else if (l == SIGNATURE_LINE) begin
                        if (p == BLANK_PIXELS && signature_sample < 0) begin
                            signature_sample = sent_count;
                        end
                        y = ((p - BLANK_PIXELS) / 16 == 1) ? 8'hD0 : 8'h20;
                        c = 8'h80;
                    end else begin
                        // pattern row k = l - SIGNATURE_LINE (xfbtest has two signature rows,
                        // this raster one)
                        y = (b + 7 * k) & 8'hFF;
                        c = (b + 1 + 7 * k) & 8'hFF;
                        // keep Y off 0x00: on the bus that marks blanking
                        if (y == 8'h00) begin
                            y = 8'h01;
                        end
                    end
                    pixel(y, c);
                end
            end
        end
    end
endtask

// ---- the Wii's Joybus host: 202.5 kHz, a 1 is a quarter low, a 0 three quarters
localparam real BIT_NS = 1.0e9 / 202_500.0;
task automatic jb_bit(input value);
    begin
        jb_low = 1'b1;
        #(value ? BIT_NS / 4 : 3 * BIT_NS / 4);
        jb_low = 1'b0;
        #(value ? 3 * BIT_NS / 4 : BIT_NS / 4);
    end
endtask

task automatic jb_send(input [63:0] bytes, input integer count);
    integer i;
    begin
        for (i = 0; i < 8 * count; i = i + 1) begin
            jb_bit(bytes[63 - i]);
        end
        jb_bit(1'b1);                           // the stop bit
        #100_000;                               // 100 us: the transaction is over
    end
endtask

// ---- GAO: every pass after LED_76, until each window has been seen
logic [17:0] ring_copy [0:1023];
logic [17:0] header [0:15];
integer      windows_seen = 0, seen_mask = 0, window_now, entries = 0;
integer      errors = 0;
integer      pass_min = 1 << 30, pass_max = 0;    // pass lengths seen, in clocks

// +GAOLOG: every GAO sample of the first read, for tools/xfb_decode.py (GAO lines)
logic gao_log = 1'b0;
always @(posedge dut.osc) begin
    if (gao_log) begin
        $display("GAO %0d %0d %h", dut.g_first, dut.g_valid, dut.g_ent);
    end
end

// as tools/xfb_decode.py does it: the places follow from the order within a pass
task automatic read_passes;
    integer w, n_windows, samples, header_count, data_count, measured;
    begin
        seen_mask = 0;
        n_windows = 31;
        @(posedge dut.g_first);
        measured = 0;      // the first pass's count starts a clock late: not measured
        while (seen_mask != (1 << n_windows) - 1) begin
            // a pass from its g_first: until the next one, which starts the next pass
            samples = 0;
            header_count = 0;
            data_count = 0;
            while (samples < 4096) begin
                @(posedge dut.osc);
                samples = samples + 1;
                if (dut.g_valid) begin
                    if (dut.g_ent[18]) begin
                        header[header_count] = dut.g_ent[17:0];
                        header_count = header_count + 1;
                    end else begin
                        ring_copy[header[12] * header[15] + data_count] = dut.g_ent[17:0];
                        data_count = data_count + 1;
                        entries = entries + 1;
                    end
                end
                // the next pass began (at the first clock, g_first is still this pass's)
                if (dut.g_first && samples > 1) begin
                    if (measured) begin
                        if (samples < pass_min) pass_min = samples;
                        if (samples > pass_max) pass_max = samples;
                    end
                    measured = 1;
                    samples = 4096;
                end
                if (samples == 4095) begin
                    @(posedge dut.g_first);      // a pass longer than GAO keeps: wait
                end
            end
            n_windows = header[13];
            seen_mask = seen_mask | (1 << header[12]);
        end
    end
endtask

task automatic check(input integer value, input integer wanted, input [8*64-1:0] what);
    begin
        if (value !== wanted) begin
            $display("FAIL %0s: %0d, wanted %0d", what, value, wanted);
            errors = errors + 1;
        end else begin
            $display("ok   %0s: %0d", what, value);
        end
    end
endtask

// the captured samples: are they the bytes sent, in order? Returns the offset into
// sent[] of the first captured sample, or -1
function automatic integer find_capture(input integer count);
    integer start, i, good;
    begin
        find_capture = -1;
        for (start = 0; start + count <= sent_count && find_capture < 0; start = start + 1) begin
            good = 1;
            for (i = 0; i < count && good; i = i + 1) begin
                if ((i % 2 == 0 ? ring_copy[i / 2][17:9] : ring_copy[i / 2][8:0]) !== sent[start + i]) begin
                    good = 0;
                end
            end
            if (good) begin
                find_capture = start;
            end
        end
    end
endfunction

integer ring_entries, pre_entries, found, trigger_sample;

initial begin : time_limit
    #200_000_000;
    $display("FAIL: time limit (sent %0d samples, armed %0d frozen %0d)", sent_count, led_75, led_76);
    $display("RESULT: FAIL");
    $finish;
end

initial begin
    #2_000;
    // 1. plain frames, and a controller poll
    repeat (3) frame;
    fork
        jb_send(64'h4003000000000000, 3);
        repeat (2) frame;
    join
    // 2. the packet
    fork
        jb_send(64'h7E444C4302050000, 8);
        frame;
    join
    check(led_75, 1, "armed after the packet (LED_75)");
    $display("     packet sent at %0t, transactions %0d", $time, dut.transactions);
    // 3. pattern frames until frozen
    pattern_on = 1'b1;
    while (!led_76) begin
        frame;
    end
    pattern_on = 1'b0;
    check(led_76, 1, "frozen (LED_76)");
    // 4. GAO
    gao_log = $test$plusargs("GAOLOG");
    fork
        read_passes;
        repeat (40) frame;
    join_any
    disable fork;
    gao_log = 1'b0;
    ring_entries = 1 << dut.RING_BITS;
    pre_entries  = header[14];
    check(header[0], 'h0A5C1, "header: format");
    check({header[1][15:0], header[2][15:0]}, 'h7E444C43, "header: packet bytes 0-3");
    check({header[3][15:0], header[4][15:0]}, 'h02050000, "header: packet bytes 4-7");
    check(header[5] >> 8, 65, "header: packet bits");
    check(header[5] & 'hFF, 1, "header: packets");
    check(header[6], 2, "header: transactions");
    check(header[7], 'h4019, "header: the other transaction (40, 25 bits)");
    check(header[8] & 3, 1, "header: cause (signature)");
    check(header[8] >> 2, 1, "header: arms");
    check(header[10], SIGNATURE_LINE, "header: line of the trigger (HSyncs since VSync)");
    check(header[11] >> 8, 3'b101, "header: mode (30 kHz, progressive)");
    check(entries >= ring_entries, 1, "every ring entry read");
    check(pass_min, dut.PASS_CLOCKS, "every pass as long as PASS_CLOCKS (shortest)");
    check(pass_max, dut.PASS_CLOCKS, "every pass as long as PASS_CLOCKS (longest)");
    found = find_capture(2 * ring_entries);
    check(found >= 0, 1, "the capture is the bus, sample for sample");
    // the trigger is the third run's 12th pixel, pixel 43 of the signature line: its Y is
    // sample 86 of the line, plus the input's and the decoder's latency. The capture keeps
    // PRE entries before it
    trigger_sample = found + 2 * pre_entries;
    check((trigger_sample - signature_sample) >= 86 && (trigger_sample - signature_sample) <= 86 + 16, 1,
          "the trigger point: pixel 43 of the signature line, plus latency");
    $display("     (capture starts at sample %0d, signature line at %0d, trigger at %0d)", found,
             signature_sample, trigger_sample);
    // 5. KEY, no signature: the timeout
    key = 1'b0;
    repeat (2) frame;
    key = 1'b1;
    check(led_75, 1, "armed by KEY");
    while (!led_76) begin
        frame;
    end
    fork
        read_passes;
        repeat (40) frame;
    join_any
    disable fork;
    check(header[8] & 3, 2, "header: cause (timeout)");
    check(header[8] >> 2, 2, "header: arms");
    check(header[9] >= 6, 1, "header: fields before the timeout");
    if (errors == 0) begin
        $display("RESULT: PASS");
    end else begin
        $display("RESULT: FAIL (%0d)", errors);
    end
    $finish;
end

endmodule
