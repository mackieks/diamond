// -----------------------------------------------------------------------------
// backlight_pwm: dims the LCD backlight through the AP3019A's CTRL pin
//
// clock: i_clk is the 25 MHz oscillator. i_level comes from clk_lcd
//
// the AP3019A only takes PWM up to about 2 kHz, so we run at 1 kHz. Its LEDs don't
// light below roughly 25 % duty (10 % and 20 % stay black, 30 % lights), so we model
// the light as duty - 25 % and space the levels by equal ratios of light: 30 % at
// level 1 to 100 % at level 10, with level 0 one more ratio down
// -----------------------------------------------------------------------------

module backlight_pwm #(
    parameter integer CLK_HZ = 25_000_000,
    parameter integer PWM_HZ = 1_000
)(
    input  wire       i_clk,

    // brightness from the OSD (clk_lcd, changes rarely)
    input  wire [3:0] i_level,          // 0 = dimmest .. 10 = full

    // to the board
    output wire       o_pwm             // AP3019A CTRL, high = on
);

localparam integer PERIOD = CLK_HZ / PWM_HZ;     // clocks per PWM period

// synthesis translate_off
initial begin
    if (PERIOD != 25_000) begin
        $display("ERROR backlight_pwm: the duty table is in clocks of a 25 000-clock period");
    end
end
// synthesis translate_on

// ---- level from the OSD
wire [3:0]  level;                    // i_level in this clock domain

// ---- PWM
logic [14:0] on_cycles      = PERIOD;
logic [14:0] period_counter = 15'd0;
logic        pwm_r          = 1'b1;

// the level comes from clk_lcd. It changes so rarely that a mixed value for one period
// on the way through doesn't matter
sync_level #(.WIDTH(4), .STAGES(2), .INIT(4'd10)) u_level_sync (
    .i_clk   (i_clk),
    .i_level (i_level),
    .o_level (level)
);

// on-time for each level, in clocks of the 25 000-clock period. The light is taken as
// duty - 25 %: 5 % at level 1, and r times more with every level, up to 75 % (always
// on) at level 10:
//     on = 25 000 x (25 % + 5 % x r^(level - 1)),   r = 15^(1/9) = 1.351
// `py -3 tools/number_tables.py` recomputes the table and compares
always_ff @(posedge i_clk) begin : duty_table
    case (level)
        4'd0:    on_cycles <= 15'd7175;     // 28.7 %
        4'd1:    on_cycles <= 15'd7500;     // 30.0 %, the dimmest that lit on the bench
        4'd2:    on_cycles <= 15'd7939;     // 31.8 %
        4'd3:    on_cycles <= 15'd8532;     // 34.1 %
        4'd4:    on_cycles <= 15'd9333;     // 37.3 %
        4'd5:    on_cycles <= 15'd10415;    // 41.7 %
        4'd6:    on_cycles <= 15'd11877;    // 47.5 %
        4'd7:    on_cycles <= 15'd13853;    // 55.4 %
        4'd8:    on_cycles <= 15'd16522;    // 66.1 %
        4'd9:    on_cycles <= 15'd20128;    // 80.5 %
        default: on_cycles <= PERIOD;       // level 10: always on
    endcase
end

// on for on_cycles, then off until the period ends
always_ff @(posedge i_clk) begin : pwm_counter
    if (period_counter == PERIOD - 1) begin
        period_counter <= 15'd0;
    end else begin
        period_counter <= period_counter + 15'd1;
    end
    pwm_r <= (period_counter < on_cycles);
end

assign o_pwm = pwm_r;

endmodule
