// -----------------------------------------------------------------------------
// lcd_pins: drives the panel's pins, and decides when they may carry the raster
//
// clock: i_clk is clk_lcd. i_rst clears everything here asynchronously: clk_lcd stops
// while its source changes, and when it comes back the pins must start quiet.
// i_enable and i_quiet_request come from the oscillator domain
//
// how it works:
//   1. the pins are quiet (DE low, black, syncs idle) until the raster may run
//      (i_enable), and then they start at a frame start (VSync), never mid-frame: a
//      cut frame makes a DE panel roll for about a second
//   2. i_quiet_request (a panel switch or a clock change is waiting): the pins go quiet
//      in the next front porch, so the frame in progress ends complete, and o_quiet
//      answers. The clock is then stopped with the pins quiet
//   3. every pin leaves through an ODDR (a register in the I/O cell), so data, syncs
//      and DOTCLK change at the same clk_lcd edge with matched delays. DOTCLK is
//      clk_lcd itself and runs while enabled; the panel samples on its falling edge,
//      half a clock into the bit (i_dot_invert swaps the edges)
//
// SIM = 1: the ODDRs as plain registers
// -----------------------------------------------------------------------------

module lcd_pins #(
    parameter SIM = 0
)(
    input  wire        i_clk,
    input  wire        i_rst,            // asynchronous, active high

    // control
    input  wire        i_enable,         // the clock runs and the panel is ready (oscillator side)
    input  wire        i_quiet_request,  // go quiet in the next front porch (oscillator domain)
    input  wire        i_dot_invert,     // DOTCLK = inverted clk_lcd
    output wire        o_enabled,        // i_enable in this domain
    output wire        o_quiet,          // the pins went quiet on request

    // the raster's own timing (out_ctrl)
    input  wire        i_frame_vs_n,
    input  wire        i_front_porch,

    // the picture to drive, with the OSD (osd_render)
    input  wire        i_hs_n,
    input  wire        i_vs_n,
    input  wire        i_de,
    input  wire [23:0] i_rgb,

    // the pins
    output wire        o_lcd_hs,
    output wire        o_lcd_vs,
    output wire        o_lcd_de,
    output wire        o_lcd_dotclk,
    output wire [7:0]  o_lcd_r,
    output wire [7:0]  o_lcd_g,
    output wire [7:0]  o_lcd_b
);

// the pins that carry the raster, as one bundle: each bit has an output register
typedef struct packed {
    logic        hs_n;
    logic        vs_n;
    logic        de;
    logic [23:0] rgb;
} pins_t;
localparam integer PIN_COUNT = 27;              // the width of pins_t
// the pins when quiet, in that order: syncs high (idle), DE low, black
localparam [PIN_COUNT-1:0] QUIET_PINS = {1'b1, 1'b1, 1'b0, 24'd0};

wire                 enabled;
wire                 quiet_request;
logic                quiet_r      = 1'b0;
logic                driving      = 1'b0;    // the pins carry the raster
logic                frame_vs_n_q = 1'b1;
logic                dot_rise     = 1'b0;    // DOTCLK's value after the rising clk_lcd edge ...
logic                dot_fall     = 1'b0;    // ... and after the falling one
wire pins_t          raster_pins;            // the raster, as it comes in
wire pins_t          pin_d;                  // into the output registers
wire [PIN_COUNT-1:0] pin_q_bits;             // ... and out of them, bit by bit
wire pins_t          pin_q;

sync_level_clr u_out_en_sync (
    .i_clk   (i_clk),
    .i_clr   (i_rst),
    .i_level (i_enable),
    .o_level (enabled)
);

// cleared with the clock change: clk_lcd stops with the request still in the
// synchronizer, and a stale request seen when the clock comes back (in the front porch,
// where it stopped) would make the pins quiet again for good
sync_level_clr u_quiet_request_sync (
    .i_clk   (i_clk),
    .i_clr   (i_rst),
    .i_level (i_quiet_request),
    .o_level (quiet_request)
);

wire go_quiet    = quiet_request && i_front_porch;
wire frame_start = !i_frame_vs_n && frame_vs_n_q;

always_ff @(posedge i_clk or posedge i_rst) begin : output_gate
    if (i_rst) begin
        quiet_r      <= 1'b0;
        driving      <= 1'b0;
        frame_vs_n_q <= 1'b1;
    end else begin
        frame_vs_n_q <= i_frame_vs_n;
        if (go_quiet) begin
            quiet_r <= 1'b1;
        end
        if (!enabled || quiet_r || go_quiet) begin
            driving <= 1'b0;
        end else if (frame_start) begin
            driving <= 1'b1;
        end
    end
end

// cleared with the enable, so there's no DOTCLK pulse when the clock comes back
always_ff @(posedge i_clk or posedge i_rst) begin : dotclk_enable
    if (i_rst) begin
        dot_rise <= 1'b0;
        dot_fall <= 1'b0;
    end else begin
        dot_rise <= enabled && !i_dot_invert;
        dot_fall <= enabled &&  i_dot_invert;
    end
end

assign raster_pins.hs_n = i_hs_n;
assign raster_pins.vs_n = i_vs_n;
assign raster_pins.de   = i_de;
assign raster_pins.rgb  = i_rgb;
assign pin_d            = driving ? raster_pins : QUIET_PINS;
assign pin_q            = pin_q_bits;

generate
    if (SIM) begin : g_simout
        // a model of the output registers for simulation. The dot clock's is written on
        // both clock edges, which is why these are plain "always" blocks
        logic [PIN_COUNT-1:0] pins_model   = QUIET_PINS;
        logic                 dotclk_model = 1'b0;
        always @(posedge i_clk) begin : rising_edge
            pins_model   <= pin_d;
            dotclk_model <= dot_rise;
        end
        always @(negedge i_clk) begin : falling_edge
            dotclk_model <= dot_fall;
        end
        assign pin_q_bits   = pins_model;
        assign o_lcd_dotclk = dotclk_model;
    end else begin : g_oddr
        genvar oi;
        for (oi = 0; oi < PIN_COUNT; oi = oi + 1) begin : g_pin
            ODDR u_o (
                .Q0  (pin_q_bits[oi]),
                .Q1  (),
                .D0  (pin_d[oi]),
                .D1  (pin_d[oi]),
                .TX  (1'b0),
                .CLK (i_clk)
            );
            defparam u_o.INIT = 1'b0;
            defparam u_o.TXCLK_POL = 1'b0;
        end
        ODDR u_dot (
            .Q0  (o_lcd_dotclk),
            .Q1  (),
            .D0  (dot_rise),
            .D1  (dot_fall),
            .TX  (1'b0),
            .CLK (i_clk)
        );
        defparam u_dot.INIT = 1'b0;
        defparam u_dot.TXCLK_POL = 1'b0;
    end
endgenerate

assign o_enabled = enabled;
assign o_quiet   = quiet_r;
assign o_lcd_hs  = pin_q.hs_n;
assign o_lcd_vs  = pin_q.vs_n;
assign o_lcd_de  = pin_q.de;
assign {o_lcd_r, o_lcd_g, o_lcd_b} = pin_q.rgb;

endmodule
