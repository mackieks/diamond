// -----------------------------------------------------------------------------
// vclk_watchdog: tells whether the Wii's VClock is there, and how long it's been gone
//
// clocks: i_vclk is the clock being watched; everything else runs on i_osc (25 MHz)
//
// how it works:
//   1. VClock divides itself by 64. Each edge of that heartbeat (one per 32 VClocks)
//      becomes a one-clock pulse on the oscillator side
//   2. the pulses are counted in windows of 1024 oscillator clocks (41 us). VClock
//      counts as alive when a window holds ALIVE_MIN .. ALIVE_MAX of them
//   3. after GONE_CYCLES without it, o_gone goes high until VClock is back
//
// why a rate and not "any edge": a dead VClock pin (Wii off, cable unplugged; nothing
// pulls it) still sees stray edges, bursts of chatter, or a clock coupled in from DOTCLK
// or the oscillator (25 - 36 MHz). Counting any edge as alive kept the 10 s timer and
// the switch to the oscillator from ever running out
// -----------------------------------------------------------------------------

module vclk_watchdog #(
    parameter integer GONE_CYCLES = 250_000_000      // 10 s
)(
    input  wire i_vclk,
    input  wire i_osc,

    output wire o_heartbeat,         // one clock per 32 VClocks
    output wire o_alive,
    output wire o_gone               // no VClock for GONE_CYCLES
);

// heartbeats in a window: VClock's MHz x 1024 / 25 MHz / 32, which is 1.28 per MHz.
// 54 MHz gives 69. The limits are 37.5 MHz and 70.3 MHz: well clear of 54 MHz with the
// oscillator 5 % off, and above the 25 - 36 MHz of the clocks that can couple in
localparam [6:0]   ALIVE_MIN      = 7'd48;
localparam [6:0]   ALIVE_MAX      = 7'd90;
localparam [6:0]   EDGE_COUNT_MAX = 7'd127;      // the edge count stops here
localparam [9:0]   WINDOW_LAST    = 10'd1023;    // a window is 1024 oscillator clocks
localparam integer GONE_BITS      = $clog2(GONE_CYCLES + 1);

// ---- VClock side
logic [5:0]  vclk_div = 6'd0;                        // bit 5 flips every 32 VClocks

// ---- oscillator side
wire                  heartbeat;
logic [9:0]           window_count = 10'd0;
logic [6:0]           edge_count   = 7'd0;
logic                 alive_r      = 1'b0;
logic [GONE_BITS-1:0] gone_count   = {GONE_BITS{1'b0}};
logic                 gone_r       = 1'b0;

always_ff @(posedge i_vclk) begin : heartbeat_divider
    vclk_div <= vclk_div + 6'd1;
end

sync_toggle u_heartbeat_sync (
    .i_clk    (i_osc),
    .i_toggle (vclk_div[5]),
    .o_pulse  (heartbeat)
);

// heartbeats per window: a VClock-like rate, or not
always_ff @(posedge i_osc) begin : rate_check
    window_count <= window_count + 10'd1;
    if (window_count == WINDOW_LAST) begin
        alive_r    <= (edge_count >= ALIVE_MIN) && (edge_count <= ALIVE_MAX);
        // the next window's count starts with this clock's heartbeat, if there is one
        edge_count <= heartbeat;
    end else if (heartbeat && edge_count != EDGE_COUNT_MAX) begin
        edge_count <= edge_count + 7'd1;
    end
end

always_ff @(posedge i_osc) begin : gone_timer
    if (alive_r) begin
        gone_count <= {GONE_BITS{1'b0}};
        gone_r     <= 1'b0;
    end else if (gone_count == GONE_CYCLES) begin
        gone_r <= 1'b1;
    end else begin
        gone_count <= gone_count + 1'b1;
    end
end

assign o_heartbeat = heartbeat;          // the synchronizer's pulse
assign o_alive     = alive_r;
assign o_gone      = gone_r;

endmodule
