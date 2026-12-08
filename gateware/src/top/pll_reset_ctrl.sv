// -----------------------------------------------------------------------------
// pll_reset_ctrl: holds the panel clock's PLL in reset when it has to restart, and
// starts an SPI panel's init at the same moments
//
// clock: i_clk is the 25 MHz oscillator
//
// how it works:
//   1. the PLL is held in reset while there's no VClock and until the settings have
//      been read from flash
//   2. from then on a reset lasts RESET_CYCLES (82 us), restarted by: the boot, VClock
//      coming back, and a panel switch (its dividers change under reset)
//   3. o_init_start pulses at the boot if the panel takes an SPI init, and at a switch
//      to a type that does
// -----------------------------------------------------------------------------

module pll_reset_ctrl #(
    parameter integer RESET_CYCLES = 2_047               // 82 us
)(
    input  wire i_clk,

    input  wire i_vclk_alive,
    input  wire i_booted,            // the settings have been read
    input  wire i_boot,              // one clock, as i_booted rises
    input  wire i_spi_type,          // the panel takes an SPI init
    input  wire i_switch_go,         // one clock: the panel type changes
    input  wire i_switch_needs_init, // ... to a type that needs its SPI init

    output wire o_pll_reset,         // active high
    output wire o_init_start         // one clock: run the panel's init
);

localparam integer COUNT_BITS = $clog2(RESET_CYCLES + 1);

logic [1:0]            alive_q      = 2'b00;    // i_vclk_alive, one and two clocks ago
logic [COUNT_BITS-1:0] reset_count  = '0;
logic                  pll_reset_r  = 1'b1;
logic                  init_start_r = 1'b0;

wire vclk_returned = (alive_q == 2'b01);
// no VClock, not booted yet, the boot itself, or VClock just back: the reset time starts over
wire restart       = !i_vclk_alive || !i_booted || i_boot || vclk_returned;

// a panel switch comes first: it restarts the reset whatever else is going on
always_ff @(posedge i_clk) begin : pll_reset_control
    init_start_r <= 1'b0;
    alive_q      <= {alive_q[0], i_vclk_alive};
    if (i_switch_go) begin
        reset_count  <= '0;
        pll_reset_r  <= 1'b1;
        init_start_r <= i_switch_needs_init;
    end else if (restart) begin
        reset_count <= '0;
        pll_reset_r <= 1'b1;
        if (i_boot) begin
            init_start_r <= i_spi_type;
        end
    end else if (pll_reset_r) begin
        reset_count <= reset_count + 1'b1;
        if (reset_count == RESET_CYCLES) begin
            pll_reset_r <= 1'b0;
        end
    end
end

assign o_pll_reset  = pll_reset_r;
assign o_init_start = init_start_r;

endmodule
