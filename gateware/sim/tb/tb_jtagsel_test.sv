// -----------------------------------------------------------------------------
// tb_jtagsel_test: the JTAGSEL_N test build's LEDs (src/probe/jtagsel_test_top.sv)
//
// checks:
//   RAN_LED and LED_76 are always opposite, and RAN_LED changes every 2^24 clocks
//   LED_75 is dark while TCK, TMS and TDI stand still, lights within a few clocks of a
//     change on any of them, and stays lit 2^23 clocks after the last one
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module tb_jtagsel_test;

logic tck = 1'b1, tms = 1'b1, tdi = 1'b1;
wire  ran_led, led_75, led_76;

jtagsel_test_top dut (
    .jtag_tck (tck),
    .jtag_tms (tms),
    .jtag_tdi (tdi),
    .RAN_LED  (ran_led),
    .LED_75   (led_75),
    .LED_76   (led_76)
);

wire osc = dut.osc;
integer errors = 0;
integer clocks = 0;
integer last_blink_edge = -1;
integer blink_edges = 0;
integer lit_since = -1;
integer lit_clocks = 0;
logic   ran_q = 1'b0;
logic   led_q = 1'b0;

always @(posedge osc) begin
    clocks <= clocks + 1;
    ran_q  <= ran_led;
    led_q  <= led_75;
    if (ran_led === led_76) begin
        errors = errors + 1;
        if (errors < 5) $display("ERROR t=%0t RAN_LED and LED_76 are the same", $time);
    end
    if (ran_led !== ran_q) begin
        if (last_blink_edge >= 0 && clocks - last_blink_edge != (1 << 24)) begin
            errors = errors + 1;
            $display("ERROR t=%0t RAN_LED changed after %0d clocks", $time, clocks - last_blink_edge);
        end
        last_blink_edge = clocks;
        blink_edges = blink_edges + 1;
    end
    if (led_75 && !led_q) lit_since = clocks;
    if (!led_75 && led_q) begin
        lit_clocks = clocks - lit_since;
        $display("LED_75 lit for %0d clocks", lit_clocks);
    end
end

// one pin changes; LED_75 has to follow within 8 clocks
task automatic poke(input integer which);
    begin
        @(negedge osc);
        case (which)
            0: tck = ~tck;
            1: tms = ~tms;
            default: tdi = ~tdi;
        endcase
        repeat (8) @(posedge osc);
        if (!led_75) begin
            errors = errors + 1;
            $display("ERROR t=%0t LED_75 dark after a change on pin %0d", $time, which);
        end
    end
endtask

initial begin
    // still pins: dark
    repeat (1000) @(posedge osc);
    if (led_75) begin
        errors = errors + 1;
        $display("ERROR LED_75 lit with nothing happening");
    end
    // each pin lights it; changes 1000 clocks apart keep it lit, and it goes dark
    // 2^23 clocks after the last
    poke(0);
    repeat (1000) @(posedge osc);
    poke(1);
    repeat (1000) @(posedge osc);
    poke(2);
    repeat ((1 << 23) + 100) @(posedge osc);
    if (led_75) begin
        errors = errors + 1;
        $display("ERROR LED_75 still lit 2^23 clocks after the last change");
    end
    // 2^23 clocks from the last change, and the 2000-odd before it (a few clocks of
    // synchroniser either way)
    if (lit_clocks < (1 << 23) + 2000 || lit_clocks > (1 << 23) + 2040) begin
        errors = errors + 1;
        $display("ERROR LED_75 was lit %0d clocks", lit_clocks);
    end
    // two more blinks of RAN_LED
    wait (blink_edges >= 3);
    $display("END errors %0d blink edges %0d", errors, blink_edges);
    $display("RESULT: %s", (errors == 0) ? "PASS" : "FAIL");
    $finish;
end

endmodule
