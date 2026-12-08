// -----------------------------------------------------------------------------
// lcd_clock: the panel clock, frequency-locked to the Wii's VClock (rPLL), or the
// on-chip oscillator when there's no VClock
//
// clocks: i_vclk in, o_clk out; i_osc is the 25 MHz oscillator
//
// the PLL ratios:
//   640x480: 54 x 7 / 12 = 31.5 MHz   IDIV 12, FBDIV 7, ODIV 16, VCO 504 MHz, PFD 4.5 MHz
//   800x480: 54 x 2 / 3  = 36 MHz     IDIV 3,  FBDIV 2, ODIV 16, VCO 576 MHz, PFD 18 MHz
// IDIV and FBDIV are set at run time (IDSEL / FBDSEL = ~(divider - 1), UG286 tables
// 5-4 and 5-5); ODIV 16 is fixed. After a change the caller holds the PLL in reset
// (i_pll_reset) until the new setting applies. The static parameters are the 640
// panel's, FCLKIN "54" included: PnR picks PLL settings from the input frequency
//
// the clock source: a DCS picks CLK0 = the PLL or CLK1 = the oscillator (i_use_osc).
// The caller forces every switch (SELFORCE) and keeps the force on for as long as the
// oscillator is selected. On the way to the oscillator the PLL output stops (held in
// reset), and without the force the DCS's glitchless logic may wait for an edge of
// the clock it last used, which never comes. On the way back the caller holds the
// LCD side while the forced switch happens
//
// SIM = 1: a behavioural model. The output clock follows the measured VClock period
// (x 12 / 7 or x 3 / 2), stops in reset and locks 20 us after reset is released. Its
// DCS is pessimistic on purpose: unforced, it hands over only on a rising edge of the
// clock it's using, and forcing doesn't update that state
// -----------------------------------------------------------------------------

module lcd_clock #(
    parameter SIM = 0
)(
    input  wire i_vclk,
    input  wire i_osc,

    // control (oscillator domain)
    input  wire i_panel800,             // 1: the 36 MHz ratio
    input  wire i_pll_reset,            // active high
    input  wire i_use_osc,
    input  wire i_force_switch,         // DCS SELFORCE

    output wire o_clk,
    output wire o_locked
);

// the PLL dividers per panel: the output is VClock x FBDIV / IDIV, panel_pkg's M / N
localparam integer IDIV_640  = panel_pkg::PLL_N_640;
localparam integer FBDIV_640 = panel_pkg::PLL_M_640;
localparam integer IDIV_800  = panel_pkg::PLL_N_800;
localparam integer FBDIV_800 = panel_pkg::PLL_M_800;
localparam integer ODIV      = 16;
// as the PLL's run-time inputs take them (header)
localparam [5:0] IDSEL_640  = ~(IDIV_640 - 1);
localparam [5:0] IDSEL_800  = ~(IDIV_800 - 1);
localparam [5:0] FBDSEL_640 = ~(FBDIV_640 - 1);
localparam [5:0] FBDSEL_800 = ~(FBDIV_800 - 1);

generate if (SIM) begin : g_sim
    // synthesis translate_off
    realtime t_prev = 0, vclk_period = 0;
    logic clk_model  = 1'b0;
    logic lock_model = 1'b0;
    logic dcs_on_osc = 1'b0;    // the DCS's glitchless state: 0 PLL, 1 oscillator

    always @(posedge i_vclk) begin : measure_vclk
        if (t_prev != 0) begin
            vclk_period = $realtime - t_prev;
        end
        t_prev = $realtime;
    end

    initial begin : pll_output
        forever begin
            if (i_pll_reset || vclk_period == 0) begin
                clk_model = 1'b0;
                #50;
            end else begin
                // a clk_lcd period is IDIV / FBDIV VClock periods
                if (i_panel800) begin
                    #(vclk_period * IDIV_800 / FBDIV_800 / 2.0) clk_model = ~clk_model;
                end else begin
                    #(vclk_period * IDIV_640 / FBDIV_640 / 2.0) clk_model = ~clk_model;
                end
            end
        end
    end

    always @(posedge i_pll_reset) begin : lock_lost
        lock_model = 1'b0;
    end
    always @(negedge i_pll_reset) begin : lock_after_reset
        #20000;
        if (!i_pll_reset) begin
            lock_model = 1'b1;
        end
    end
    initial begin : lock_at_start
        if (!i_pll_reset) begin
            #20000 lock_model = 1'b1;
        end
    end

    // the DCS state moves only on an edge of the clock it's on
    always @(posedge clk_model) begin : dcs_to_osc
        if (!dcs_on_osc && i_use_osc) begin
            dcs_on_osc <= 1'b1;
        end
    end
    always @(posedge i_osc) begin : dcs_to_pll
        if (dcs_on_osc && !i_use_osc) begin
            dcs_on_osc <= 1'b0;
        end
    end

    assign o_clk = i_force_switch ? (i_use_osc ? i_osc : clk_model)
                                     : (dcs_on_osc ? i_osc : clk_model);
    assign o_locked = lock_model;
    // synthesis translate_on
end else begin : g_pll
    wire [5:0] idsel  = i_panel800 ? IDSEL_800 : IDSEL_640;
    wire [5:0] fbdsel = i_panel800 ? FBDSEL_800 : FBDSEL_640;
    wire       pll_out;
    wire       pll_lock;

    rPLL u_pll (
        .CLKOUT   (pll_out),
        .LOCK     (pll_lock),
        .CLKOUTP  (),
        .CLKOUTD  (),
        .CLKOUTD3 (),
        .RESET    (i_pll_reset),
        .RESET_P  (1'b0),
        .CLKIN    (i_vclk),
        .CLKFB    (1'b0),
        .FBDSEL   (fbdsel),
        .IDSEL    (idsel),
        .ODSEL    (6'd0),
        .PSDA     (4'd0),
        .DUTYDA   (4'd0),
        .FDLY     (4'd0)
    );
    defparam u_pll.FCLKIN           = "54";
    defparam u_pll.DYN_IDIV_SEL     = "true";
    defparam u_pll.IDIV_SEL         = IDIV_640 - 1;     // static, for the tools
    defparam u_pll.DYN_FBDIV_SEL    = "true";
    defparam u_pll.FBDIV_SEL        = FBDIV_640 - 1;
    defparam u_pll.DYN_ODIV_SEL     = "false";
    defparam u_pll.ODIV_SEL         = ODIV;
    defparam u_pll.PSDA_SEL         = "0000";
    defparam u_pll.DYN_DA_EN        = "true";
    defparam u_pll.DUTYDA_SEL       = "1000";
    defparam u_pll.CLKOUT_FT_DIR    = 1'b1;
    defparam u_pll.CLKOUTP_FT_DIR   = 1'b1;
    defparam u_pll.CLKOUT_DLY_STEP  = 0;
    defparam u_pll.CLKOUTP_DLY_STEP = 0;
    defparam u_pll.CLKFB_SEL        = "internal";
    defparam u_pll.CLKOUT_BYPASS    = "false";
    defparam u_pll.CLKOUTP_BYPASS   = "false";
    defparam u_pll.CLKOUTD_BYPASS   = "false";
    defparam u_pll.DYN_SDIV_SEL     = 2;
    defparam u_pll.CLKOUTD_SRC      = "CLKOUT";
    defparam u_pll.CLKOUTD3_SRC     = "CLKOUT";
    defparam u_pll.DEVICE           = "GW1NR-9C";

    DCS u_dcs (
        .CLK0     (pll_out),
        .CLK1     (i_osc),
        .CLK2     (1'b0),
        .CLK3     (1'b0),
        .CLKSEL   (i_use_osc ? 4'b0010 : 4'b0001),
        .SELFORCE (i_force_switch),
        .CLKOUT   (o_clk)
    );
    defparam u_dcs.DCS_MODE = "RISING";

    assign o_locked = pll_lock;
end endgenerate

endmodule
