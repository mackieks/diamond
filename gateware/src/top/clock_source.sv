// -----------------------------------------------------------------------------
// clock_source: decides whether clk_lcd comes from the VClock PLL or from the
// oscillator, and holds the LCD side in reset around every change
//
// clock: i_clk is the 25 MHz oscillator. i_pll_locked comes from the PLL
//
// how it works:
//   PLL -> oscillator: once VClock has been gone for LOSS_CYCLES (1.3 ms) the PLL is
//     in reset and its output has stopped. The LCD side is held, the DCS is forced over
//     to the oscillator (lcd_clock), and the raster restarts from oscillator timing.
//     The force stays on for as long as the oscillator is selected: without it the DCS
//     waits for an edge of the clock it last used, the stopped PLL output, and clk_lcd
//     stays dead
//   oscillator -> PLL: once VClock has been back with the PLL locked for STEADY_CYCLES
//     (84 ms), o_source_pending asks for a quiet LCD side (panel_select does the wait).
//     On i_source_go the switch back is forced with the LCD side held, and the force is
//     released inside the hold, with the PLL selected and running
//   o_lcd_rst holds the LCD side while the PLL is in reset (unless the oscillator
//     drives it) and for HOLD_CYCLES (5 us) around every source change and panel switch
//   o_output_enable: the pins may run. The clock is there (the oscillator, or the PLL
//     locked and out of reset), the LCD side isn't held, and an SPI panel has had its
//     init
// -----------------------------------------------------------------------------

module clock_source #(
    parameter integer LOSS_CYCLES    = 32_768,           // 1.3 ms without VClock
    parameter integer STEADY_CYCLES  = 2_097_151,        // 84 ms of steady VClock and lock
    parameter integer FORCE_CYCLES   = 32,               // the forced switch settles
    parameter integer FORCE_RELEASE  = 100,              // back on the PLL: the force ends then
    parameter integer HOLD_CYCLES    = 127               // 5 us of o_lcd_rst
)(
    input  wire i_clk,

    input  wire i_vclk_alive,
    input  wire i_booted,
    input  wire i_pll_locked,        // from the PLL
    input  wire i_pll_reset,
    input  wire i_switch_go,         // one clock: the panel type changes (hold the LCD side)
    input  wire i_source_go,         // one clock: the LCD side is quiet, switch back to the PLL
    input  wire i_spi_type,          // the panel takes an SPI init ...
    input  wire i_init_done,         // ... and has had it

    output wire o_use_osc,           // to lcd_clock: select the oscillator
    output wire o_force_switch,      // to lcd_clock: DCS SELFORCE
    output wire o_source_pending,    // wants a quiet LCD side, to switch back to the PLL
    output wire o_lcd_rst,           // holds the LCD side (it clears asynchronously)
    output wire o_output_enable      // the pins may run
);

typedef enum logic {
    SOURCE_WATCH,  // on the PLL or on the oscillator, watching VClock
    SOURCE_FORCE   // forcing the switch to the oscillator
} source_state_t;

localparam integer LOSS_BITS   = $clog2(LOSS_CYCLES + 1);
localparam integer STEADY_BITS = $clog2(STEADY_CYCLES + 1);
localparam integer FORCE_BITS  = $clog2(FORCE_CYCLES + 1);

source_state_t source_state  = SOURCE_WATCH;
logic          use_osc_r     = 1'b0;
logic          force_r       = 1'b0;
logic [6:0]    release_count = 7'd0;    // back on the PLL: clocks until the force is released
// three times, each counted only where it's needed, and 0 otherwise
logic [LOSS_BITS-1:0]   silence_count   = '0;    // on the PLL: clocks without VClock
logic [STEADY_BITS-1:0] steady_count    = '0;    // on the oscillator: clocks of steady VClock
logic [FORCE_BITS-1:0]  force_count     = '0;    // clocks the forced switch has had
logic                   pending_r       = 1'b0;
logic [6:0]             hold_count      = 7'd0;
logic                   lcd_rst_r       = 1'b1;
logic                   output_enable_r = 1'b0;
wire                    pll_locked;

sync_level u_lock_sync (
    .i_clk   (i_clk),
    .i_level (i_pll_locked),
    .o_level (pll_locked)
);

// the two moves, each of which holds the LCD side
wire go_to_osc   = (source_state == SOURCE_WATCH) && !use_osc_r && (silence_count == LOSS_CYCLES);
wire back_to_pll = (source_state == SOURCE_WATCH) && use_osc_r && i_source_go;
wire vclk_steady = i_vclk_alive && pll_locked && !i_pll_reset;

always_ff @(posedge i_clk) begin : source_machine
    case (source_state)
        SOURCE_WATCH: begin
            if (!use_osc_r) begin
                // on the PLL: release the force once we're settled back on it
                if (release_count != 7'd0) begin
                    release_count <= release_count - 7'd1;
                    if (release_count == 7'd1) begin
                        force_r <= 1'b0;
                    end
                end
                // VClock's silence: LOSS_CYCLES of it starts the move to the oscillator
                if (go_to_osc) begin
                    silence_count <= '0;
                    source_state  <= SOURCE_FORCE;
                end else if (i_vclk_alive || !i_booted) begin
                    silence_count <= '0;
                end else begin
                    silence_count <= silence_count + 1'b1;
                end
            end else begin
                // on the oscillator: count steady VClock with the PLL locked
                if (back_to_pll || !vclk_steady) begin
                    steady_count <= '0;
                end else begin
                    steady_count <= steady_count + 1'b1;
                end
                // STEADY_CYCLES of it asks for the switch back. The request ends when the
                // switch is made, or when VClock goes again
                if (back_to_pll || !i_vclk_alive) begin
                    pending_r <= 1'b0;
                end else if (steady_count == STEADY_CYCLES) begin
                    pending_r <= 1'b1;
                end
                if (back_to_pll) begin
                    // forced (the force is still on), with the LCD side held
                    use_osc_r     <= 1'b0;
                    release_count <= FORCE_RELEASE;
                end
            end
        end
        SOURCE_FORCE: begin
            // the PLL has stopped (it's in reset), so a forced switch is safe. The force
            // stays on while on the oscillator
            release_count <= 7'd0;
            force_r       <= 1'b1;
            use_osc_r     <= 1'b1;
            if (force_count == FORCE_CYCLES) begin
                force_count  <= '0;
                source_state <= SOURCE_WATCH;
            end else begin
                force_count <= force_count + 1'b1;
            end
        end
    endcase
end

// HOLD_CYCLES of reset around every panel switch and source change
wire hold_start = i_switch_go || go_to_osc || (source_state == SOURCE_FORCE) || back_to_pll;

always_ff @(posedge i_clk) begin : lcd_hold
    if (hold_start) begin
        hold_count <= HOLD_CYCLES;
    end else if (hold_count != 7'd0) begin
        hold_count <= hold_count - 7'd1;
    end
end

always_ff @(posedge i_clk) begin : lcd_reset
    lcd_rst_r <= (i_pll_reset && !use_osc_r) || (hold_count != 7'd0);
end

wire clock_running = use_osc_r || (pll_locked && !i_pll_reset);
wire panel_ready   = !i_spi_type || i_init_done;

always_ff @(posedge i_clk) begin : output_enable
    output_enable_r <= clock_running && !lcd_rst_r && panel_ready;
end

assign o_use_osc        = use_osc_r;
assign o_force_switch   = force_r;
assign o_source_pending = pending_r;
assign o_lcd_rst        = lcd_rst_r;
assign o_output_enable  = output_enable_r;

endmodule
