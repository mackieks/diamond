// -----------------------------------------------------------------------------
// tb_gc: gc_joybus and gc_events against models of a console and a controller on one
// open-drain line
//
// timing after libjoybus: the console (host) at 202.5 kHz, the controller at 250 kHz
//
// what it checks, in order:
//   1. sniffing: the console polls, the FPGA decodes the buttons and never drives
//   2. events: L + R + Start held gives OPEN; D-pad Down gives DOWN and repeats; A gives A
//   3. brightness: L + R + Up gives BRIGHT_UP
//   4. the console stops: with polling on, the FPGA identifies the controller, reads its
//      origin, then polls, and the controller's buttons come through
//   5. the console comes back: the FPGA stops polling at once
//
// times are in ns; the durations are shortened by the modules' parameters
//
// run: sim/run_units.sh gc
// -----------------------------------------------------------------------------
`timescale 1ns/1ps

module tb_gc;

`include "osd_defs.vh"

// ---- buttons, as {reply byte 0, byte 1}:
//   byte 0 = {err, latch, origin, Start, Y, X, B, A}
//   byte 1 = {use origin, L, R, Z, Up, Down, Right, Left}
localparam [15:0] BTN_A = 16'h0100, BTN_START = 16'h1000, BTN_L = 16'h0040, BTN_R = 16'h0020;
localparam [15:0] BTN_UP = 16'h0008, BTN_DOWN = 16'h0004, BTN_RIGHT = 16'h0002;

// ---- bit times, ns
localparam real    CONSOLE_QUARTER    = 1234.6;     // a quarter bit at 202.5 kHz
localparam integer CONTROLLER_QUARTER = 1000;       // ... at 250 kHz
localparam integer CONSOLE_POLL_GAP   = 1_000_000;  // the console polls every 1 ms

// ---- clock: the 25 MHz oscillator
logic clk = 1'b0;
always #20 clk = ~clk;

// ---- the line: pulled up, anyone may pull it low
tri1  line;
logic console_low = 1'b0, controller_low = 1'b0;
wire  fpga_low;
assign line = (console_low || controller_low || fpga_low) ? 1'b0 : 1'bz;

// ---- the modules under test
logic       poll_en = 1'b0, menu_open = 1'b0;
wire [15:0] buttons;
wire        update, polling;
wire [3:0]  event_code;
wire        event_toggle;

gc_joybus #(
    .CONSOLE_GONE (50_000),
    .POLL_PERIOD  (20_000)
) dut (
    .i_clk     (clk),
    .i_pad     (line),
    .o_pad_low (fpga_low),
    .i_poll_en (poll_en),
    .o_buttons (buttons),
    .o_update  (update),
    .o_polling (polling)
);

gc_events #(
    .HOLD         (25_000),
    .REPEAT_FIRST (10_000),
    .REPEAT       (2_500),
    .STALE        (50_000)
) u_events (
    .i_clk          (clk),
    .i_buttons      (buttons),
    .i_update       (update),
    .i_menu_open    (menu_open),
    .o_event        (event_code),
    .o_event_toggle (event_toggle)
);

// ============================================================ the controller's model
logic [15:0] controller_buttons = 16'd0;

task controller_byte(input [7:0] b);
    integer i;
    begin
        for (i = 7; i >= 0; i = i - 1) begin
            controller_low = 1'b1;
            #(b[i] ? CONTROLLER_QUARTER : 3 * CONTROLLER_QUARTER);
            controller_low = 1'b0;
            #(b[i] ? 3 * CONTROLLER_QUARTER : CONTROLLER_QUARTER);
        end
    end
endtask

task controller_stop;
    begin
        controller_low = 1'b1;
        #(2 * CONTROLLER_QUARTER);
        controller_low = 1'b0;
    end
endtask

// receiving: each bit is sampled 2 us after its falling edge; a command has ended when
// the line has been idle for 6 us
logic [7:0] command = 8'd0;                 // the first byte received
integer     bits_received = 0, polls_answered = 0;
realtime    last_bit_time = 0;
logic       controller_busy = 1'b0;

always @(negedge line) begin
    if (!controller_busy && !controller_low) begin
        #2000;
        if (bits_received < 8) begin
            command = {command[6:0], line};
        end
        bits_received = bits_received + 1;
        last_bit_time = $realtime;
    end
end

always begin
    #500;
    if (!controller_busy && bits_received > 0 && line && ($realtime - last_bit_time) > 6000) begin
        controller_busy = 1'b1;
        #2000;
        if (command == 8'h00 && bits_received >= 9) begin
            // identify
            controller_byte(8'h09);
            controller_byte(8'h00);
            controller_byte(8'h03);
            controller_stop;
        end else if (command == 8'h41 && bits_received >= 9) begin
            // origin: 10 bytes
            controller_byte(8'h00);
            controller_byte(8'h80);
            controller_byte(8'h80);
            controller_byte(8'h80);
            controller_byte(8'h80);
            controller_byte(8'h80);
            controller_byte(8'h00);
            controller_byte(8'h00);
            controller_byte(8'h00);
            controller_byte(8'h00);
            controller_stop;
        end else if (command == 8'h40 && bits_received >= 25) begin
            // read: the buttons, then the sticks and triggers
            controller_byte(controller_buttons[15:8]);
            controller_byte(controller_buttons[7:0]);
            controller_byte(8'h80);
            controller_byte(8'h80);
            controller_byte(8'h80);
            controller_byte(8'h80);
            controller_byte(8'h00);
            controller_byte(8'h00);
            controller_stop;
            polls_answered = polls_answered + 1;
        end
        bits_received = 0;
        #1000;
        controller_busy = 1'b0;
    end
end

// ============================================================ the console's model
logic console_on = 1'b1;

task console_byte(input [7:0] b);
    integer i;
    begin
        for (i = 7; i >= 0; i = i - 1) begin
            console_low = 1'b1;
            #(b[i] ? CONSOLE_QUARTER : 3 * CONSOLE_QUARTER);
            console_low = 1'b0;
            #(b[i] ? 3 * CONSOLE_QUARTER : CONSOLE_QUARTER);
        end
    end
endtask

// a read (0x40 03 00) and the host's stop bit, every CONSOLE_POLL_GAP
always begin
    #(CONSOLE_POLL_GAP);
    if (console_on) begin
        console_byte(8'h40);
        console_byte(8'h03);
        console_byte(8'h00);
        console_low = 1'b1;
        #(CONSOLE_QUARTER);
        console_low = 1'b0;
    end
end

// ============================================================ checks
integer     errors = 0, events_seen = 0, downs_seen = 0, driven_without_polling = 0;
logic       event_toggle_q = 1'b0;
logic [3:0] last_event = 4'd0;

always @(posedge clk) begin
    event_toggle_q <= event_toggle;
    if (event_toggle != event_toggle_q) begin
        events_seen = events_seen + 1;
        last_event  = event_code;
        if (event_code == EVENT_DOWN) begin
            downs_seen = downs_seen + 1;
        end
        $display("t=%0t EV %0d", $time, event_code);
    end
    if (fpga_low && !poll_en) begin
        driven_without_polling = driven_without_polling + 1;
    end
end

task need(input condition, input [8*48-1:0] what);
    begin
        if (!condition) begin
            errors = errors + 1;
            $display("ERROR %0s", what);
        end else begin
            $display("ok %0s", what);
        end
    end
endtask

// ============================================================ the test
initial begin
    // 1. sniffing
    controller_buttons = BTN_A;
    #5_000_000;
    need(buttons == BTN_A, "sniff: buttons from the console's poll");
    need(!polling && driven_without_polling == 0, "sniff: the FPGA never drives the line");

    // 2. events
    controller_buttons = BTN_L | BTN_R | BTN_START;
    #3_000_000;
    need(last_event == EVENT_OPEN, "chord L + R + Start held -> OPEN");
    menu_open = 1'b1;
    controller_buttons = 16'd0;
    #3_000_000;
    // held: the first event and repeats (after 400 us, then every 100 us; a poll a ms)
    controller_buttons = BTN_DOWN;
    #1_500_000;
    need(downs_seen >= 2, "D-pad Down -> DOWN with auto-repeat");
    controller_buttons = 16'd0;
    #2_000_000;
    controller_buttons = BTN_A;
    #2_000_000;
    need(last_event == EVENT_A, "A -> A");

    // 3. brightness
    controller_buttons = BTN_L | BTN_R;
    #2_000_000;
    controller_buttons = BTN_L | BTN_R | BTN_UP;
    #2_000_000;
    need(last_event == EVENT_BRIGHT_UP, "L + R + Up -> BRIGHT_UP");

    // 4. the console stops, with polling on
    controller_buttons = BTN_A | BTN_RIGHT;
    console_on = 1'b0;
    poll_en = 1'b1;
    polls_answered = 0;
    #12_000_000;
    need(polling, "console silent: the FPGA polls");
    need(polls_answered >= 2 && buttons == (BTN_A | BTN_RIGHT), "polled buttons come through");

    // 5. the console comes back
    console_on = 1'b1;
    #3_000_000;
    need(!polling, "console back: the FPGA stopped polling");

    $display("RESULT: %0s", errors ? "FAIL" : "PASS");
    $finish;
end

endmodule
